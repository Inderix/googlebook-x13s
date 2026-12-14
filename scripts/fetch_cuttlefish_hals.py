#!/usr/bin/env python3
"""
Download (from public Android CI) and extract the ARM64 Android 17 software HALs
from Cuttlefish build 16373615 needed to run Googlebook OS (quartz) on ThinkPad X13s:
  - Software KeyMint (nonsecure Rust APEX -> binary + private libcrypto + VINTF XMLs)
  - Software Gatekeeper (nonsecure APEX)
  - Generic A/B Boot Control HAL (no ChromeOS firmware dependency)
  - Generic DRM HWComposer (hwc3-service.drm) + minigbm allocator/mapper
  - SwiftShader Vulkan 1.3 (vulkan.pastel.so) fallback for mainline DRM/KMS
  - Generic Audio APEX + XML policies (prevents X1E ARPAL/SoundTrigger watchdog hang)
  - Mainline-compatible Wi-Fi (nl80211) & Bluetooth (H4 PTY) HAL binaries
"""

from __future__ import annotations

import argparse
import hashlib
import io
import json
import os
import re
import struct
import subprocess
import tempfile
import urllib.request
import zipfile
from pathlib import Path

CUTTLEFISH_BUILD = "16373615"
CUTTLEFISH_ZIP = f"aosp_cf_arm64_only_phone-img-{CUTTLEFISH_BUILD}.zip"
CUTTLEFISH_CI_PAGE = (
    f"https://ci.android.com/builds/submitted/{CUTTLEFISH_BUILD}/"
    f"aosp_cf_arm64_only_phone-userdebug/latest/{CUTTLEFISH_ZIP}"
)
CUTTLEFISH_SHA256 = "051caf8072ba9fb417e05999de2984752e44e13ce70b6c49c669f0a73db85c18"

REQUIRED_OUTPUTS = [
    "com.android.hardware.gatekeeper.nonsecure.apex",
    "com.android.hardware.audio.apex",
    "com.google.emulated.camera.provider.hal.v4l2.apex",
    "keymint/android.hardware.security.keymint-service",
    "keymint/libcrypto.so",
    "keymint/vintf/android.hardware.security.keymint-service.xml",
    "boot/android.hardware.boot-service.android-desktop",
    "graphics/android.hardware.composer.hwc3-service.drm",
    "graphics/drm_hwcomposer_atom_reporter.so",
    "graphics/android.hardware.graphics.allocator-service.minigbm",
    "graphics/libminigbm_gralloc.so",
    "graphics/libminigbm_gralloc4_utils.so",
    "graphics/android.hardware.graphics.allocator-V3-ndk.so",
    "graphics/android.hardware.graphics.common-V7-ndk.so",
    "graphics/mapper.minigbm.so",
    "graphics/gralloc.default.so",
    "graphics/vulkan.pastel.so",
    "audio-config/audio_policy_configuration.xml",
    "wireless/android.hardware.wifi-service",
    "wireless/libwifi-hal.so",
    "wireless/android.hardware.bluetooth-service.cuttlefish",
]


def sha256_file(path: Path) -> str:
    h = hashlib.sha256()
    with path.open("rb") as f:
        while chunk := f.read(8 << 20):
            h.update(chunk)
    return h.hexdigest()


def ensure_downloaded(zip_path: Path) -> None:
    if zip_path.exists():
        got = sha256_file(zip_path)
        if got == CUTTLEFISH_SHA256:
            print(f"[cuttlefish] Verified cached {zip_path}")
            return
        print(f"[cuttlefish] Checksum mismatch ({got}); re-downloading...")

    zip_path.parent.mkdir(parents=True, exist_ok=True)
    print(f"[cuttlefish] Resolving Android CI download URL for build {CUTTLEFISH_BUILD}...")
    html = urllib.request.urlopen(CUTTLEFISH_CI_PAGE, timeout=30).read(1 << 20).decode("utf-8", errors="ignore")
    m = re.search(r"var JSVariables = (\{.*?\});", html)
    if not m:
        raise RuntimeError(f"Could not parse artifactUrl from {CUTTLEFISH_CI_PAGE}")
    artifact_url = json.loads(m.group(1))["artifactUrl"]
    print(f"[cuttlefish] Downloading {CUTTLEFISH_ZIP} (~1.1 GB)...")
    part_path = zip_path.with_suffix(zip_path.suffix + ".part")
    subprocess.run(
        [
            "curl", "-fL", "-C", "-",
            "--retry", "3", "--retry-delay", "2", "--connect-timeout", "15",
            "--progress-bar", "-o", str(part_path), artifact_url,
        ],
        check=True,
    )
    got = sha256_file(part_path)
    if got != CUTTLEFISH_SHA256:
        part_path.unlink(missing_ok=True)
        raise RuntimeError(f"Cuttlefish ZIP SHA-256 mismatch: expected {CUTTLEFISH_SHA256}, got {got}")
    part_path.replace(zip_path)
    print(f"[cuttlefish] Verified SHA-256: {got}")


def is_already_extracted(out_dir: Path) -> bool:
    return all((out_dir / rel).is_file() and (out_dir / rel).stat().st_size > 0 for rel in REQUIRED_OUTPUTS)


def unsparse_image(src_path: Path, dst_path: Path) -> None:
    """Pure-Python Android sparse image (0xed26ff3a) -> raw image converter."""
    SPARSE_MAGIC = 0xED26FF3A
    CHUNK_RAW = 0xCAC1
    CHUNK_FILL = 0xCAC2
    CHUNK_DONT_CARE = 0xCAC3
    CHUNK_CRC32 = 0xCAC4

    with src_path.open("rb") as src:
        hdr = src.read(28)
        if len(hdr) < 28:
            raise RuntimeError(f"Truncated image: {src_path}")
        (
            magic,
            major,
            minor,
            file_hdr_sz,
            chunk_hdr_sz,
            blk_sz,
            total_blks,
            total_chunks,
            _checksum,
        ) = struct.unpack("<IHHHHIIII", hdr)
        if magic != SPARSE_MAGIC:
            # Already raw
            src.seek(0)
            with dst_path.open("wb") as dst:
                while buf := src.read(8 << 20):
                    dst.write(buf)
            return
        if major != 1:
            raise RuntimeError(f"Unsupported Android sparse major version: {major}.{minor}")
        if file_hdr_sz > 28:
            src.seek(file_hdr_sz)

        total_bytes = total_blks * blk_sz
        with dst_path.open("wb") as dst:
            dst.truncate(total_bytes)
            out_off = 0
            for _ in range(total_chunks):
                ch = src.read(chunk_hdr_sz)
                if len(ch) < 12:
                    raise RuntimeError("Truncated sparse chunk header")
                ctype, _res, chunk_blks, total_sz = struct.unpack_from("<HHII", ch, 0)
                data_sz = total_sz - chunk_hdr_sz
                out_sz = chunk_blks * blk_sz
                if ctype == CHUNK_RAW:
                    if data_sz != out_sz:
                        raise RuntimeError(f"Sparse RAW size mismatch: {data_sz} != {out_sz}")
                    dst.seek(out_off)
                    rem = data_sz
                    while rem > 0:
                        buf = src.read(min(8 << 20, rem))
                        if not buf:
                            raise RuntimeError("Unexpected EOF in sparse RAW chunk")
                        dst.write(buf)
                        rem -= len(buf)
                    out_off += out_sz
                elif ctype == CHUNK_FILL:
                    if data_sz != 4:
                        raise RuntimeError(f"Sparse FILL expected 4 bytes, got {data_sz}")
                    val = src.read(4)
                    if val == b"\x00\x00\x00\x00":
                        out_off += out_sz
                    else:
                        dst.seek(out_off)
                        pat = val * (min(out_sz, 1 << 20) // 4)
                        rem = out_sz
                        while rem > 0:
                            n = min(len(pat), rem)
                            dst.write(pat[:n])
                            rem -= n
                        out_off += out_sz
                elif ctype == CHUNK_DONT_CARE:
                    if data_sz > 0:
                        src.seek(data_sz, os.SEEK_CUR)
                    out_off += out_sz
                elif ctype == CHUNK_CRC32:
                    if data_sz > 0:
                        src.seek(data_sz, os.SEEK_CUR)
                else:
                    raise RuntimeError(f"Unknown Android sparse chunk type: 0x{ctype:04x}")


def extract_lp_partition(super_path: Path, part_name: str, out_path: Path) -> None:
    """Pure-Python Android LP metadata reader & linear partition extractor (replaces lpunpack)."""
    LP_GEO_MAGIC = 0x616C4467
    LP_HDR_MAGIC = 0x414C5030
    with super_path.open("rb") as f:
        geo_ok = False
        for off in (4096, 8192):
            f.seek(off)
            g = f.read(52)
            if len(g) == 52 and struct.unpack_from("<I", g, 0)[0] == LP_GEO_MAGIC:
                geo_ok = True
                break
        if not geo_ok:
            raise RuntimeError(f"LP geometry magic not found in {super_path}")

        f.seek(12288)
        hdr = f.read(256)
        magic, _maj, _min, hdr_sz, _hcsum, tables_sz, _tcsum = struct.unpack_from("<IHHI32sI32s", hdr, 0)
        if magic != LP_HDR_MAGIC:
            raise RuntimeError(f"LP header magic mismatch: 0x{magic:08x}")
        p_off, p_num, p_esize = struct.unpack_from("<III", hdr, 80)
        e_off, _e_num, e_esize = struct.unpack_from("<III", hdr, 92)
        f.seek(12288 + hdr_sz)
        tables = f.read(tables_sz)

        extents: list[tuple[int, int]] = []
        found = False
        for idx in range(p_num):
            po = p_off + idx * p_esize
            name = tables[po : po + 36].split(b"\x00", 1)[0].decode("ascii", errors="ignore")
            if name != part_name:
                continue
            _attrs, first_ext, num_ext, _grp = struct.unpack_from("<IIII", tables, po + 36)
            found = True
            for eidx in range(num_ext):
                eo = e_off + (first_ext + eidx) * e_esize
                num_sec, target_type, target_data, _target_src = struct.unpack_from("<QIQI", tables, eo)
                extents.append((target_type, target_data, num_sec))
            break

        if not found:
            raise RuntimeError(f"Partition '{part_name}' not found in LP metadata of {super_path}")

        with out_path.open("wb") as dst:
            for target_type, target_data, num_sec in extents:
                byte_len = num_sec * 512
                if target_type == 0:  # LP_TARGET_TYPE_LINEAR
                    f.seek(target_data * 512)
                    rem = byte_len
                    while rem > 0:
                        buf = f.read(min(8 << 20, rem))
                        if not buf:
                            raise RuntimeError(f"Unexpected EOF extracting {part_name}")
                        dst.write(buf)
                        rem -= len(buf)
                elif target_type == 1:  # LP_TARGET_TYPE_ZERO
                    dst.seek(byte_len, os.SEEK_CUR)
                    dst.truncate(dst.tell())
                else:
                    raise RuntimeError(f"Unsupported LP extent target_type={target_type}")


def extract_hals(zip_path: Path, out_dir: Path, dump_erofs: str) -> None:
    out_dir.mkdir(parents=True, exist_ok=True)
    with zipfile.ZipFile(zip_path) as zf, tempfile.TemporaryDirectory() as td_str:
        td = Path(td_str)
        sparse_super = td / "super.sparse.img"
        raw_super = td / "super.raw.img"
        print("[cuttlefish] Extracting super.img...")
        with zf.open("super.img") as src, sparse_super.open("wb") as dst:
            while buf := src.read(8 << 20):
                dst.write(buf)
        unsparse_image(sparse_super, raw_super)
        sparse_super.unlink()

        vendor_img = td / "vendor_a.img"
        extract_lp_partition(raw_super, "vendor_a", vendor_img)
        raw_super.unlink()

        def dump_cat(vpath: str) -> bytes:
            return subprocess.check_output([dump_erofs, f"--path={vpath}", "--cat", str(vendor_img)])

        def extract_apex_files(apex_name: str, mapping: dict[str, Path]) -> None:
            apx_bytes = dump_cat(f"/apex/{apex_name}")
            with zipfile.ZipFile(io.BytesIO(apx_bytes)) as az:
                pimg = td / f"{apex_name}.payload.img"
                pimg.write_bytes(az.read("apex_payload.img"))
            for inner, dest in mapping.items():
                dest.parent.mkdir(parents=True, exist_ok=True)
                data = subprocess.check_output(
                    ["debugfs", "-R", f"cat {inner}", str(pimg)],
                    stderr=subprocess.DEVNULL,
                )
                assert data, f"Failed extracting {inner} from {apex_name}"
                dest.write_bytes(data)

        print("[cuttlefish] Extracting Gatekeeper, Audio, V4L2 Camera, KeyMint, Boot, DRM HWC, minigbm & SwiftShader HALs...")
        for name in (
            "com.android.hardware.gatekeeper.nonsecure.apex",
            "com.android.hardware.audio.apex",
            "com.google.emulated.camera.provider.hal.v4l2.apex",
        ):
            (out_dir / name).write_bytes(dump_cat(f"/apex/{name}"))

        extract_apex_files(
            "com.android.hardware.keymint.rust_nonsecure.apex",
            {
                "/bin/hw/android.hardware.security.keymint-service.nonsecure": out_dir / "keymint/android.hardware.security.keymint-service",
                "/lib64/libcrypto.so": out_dir / "keymint/libcrypto.so",
                "/etc/vintf/android.hardware.security.keymint-service.xml": out_dir / "keymint/vintf/android.hardware.security.keymint-service.xml",
                "/etc/vintf/android.hardware.security.sharedsecret-service.xml": out_dir / "keymint/vintf/android.hardware.security.sharedsecret-service.xml",
                "/etc/vintf/android.hardware.security.secureclock-service.xml": out_dir / "keymint/vintf/android.hardware.security.secureclock-service.xml",
            },
        )
        extract_apex_files(
            "com.android.hardware.boot.apex",
            {
                "/bin/hw/android.hardware.boot-service.default": out_dir / "boot/android.hardware.boot-service.android-desktop",
            },
        )
        extract_apex_files(
            "com.google.cf.gralloc.apex",
            {
                "/bin/hw/android.hardware.graphics.allocator-service.minigbm": out_dir / "graphics/android.hardware.graphics.allocator-service.minigbm",
                "/lib64/libminigbm_gralloc.so": out_dir / "graphics/libminigbm_gralloc.so",
                "/lib64/libminigbm_gralloc4_utils.so": out_dir / "graphics/libminigbm_gralloc4_utils.so",
                "/lib64/android.hardware.graphics.allocator-V3-ndk.so": out_dir / "graphics/android.hardware.graphics.allocator-V3-ndk.so",
                "/lib64/android.hardware.graphics.common-V7-ndk.so": out_dir / "graphics/android.hardware.graphics.common-V7-ndk.so",
            },
        )
        extract_apex_files(
            "com.android.hardware.graphics.composer.drm_hwcomposer.apex",
            {
                "/bin/hw/android.hardware.composer.hwc3-service.drm": out_dir / "graphics/android.hardware.composer.hwc3-service.drm",
                "/lib64/drm_hwcomposer_atom_reporter.so": out_dir / "graphics/drm_hwcomposer_atom_reporter.so",
            },
        )
        extract_apex_files(
            "com.google.cf.vulkan.apex",
            {
                "/lib64/hw/vulkan.pastel.so": out_dir / "graphics/vulkan.pastel.so",
            },
        )
        # Mainline-compatible AOSP Wi-Fi HAL (ath11k nl80211) & Bluetooth H4 HAL
        extract_apex_files(
            "com.android.hardware.wifi.apex",
            {
                "/bin/hw/android.hardware.wifi-service": out_dir / "wireless/android.hardware.wifi-service",
                "/lib64/libwifi-hal.so": out_dir / "wireless/libwifi-hal.so",
            },
        )
        extract_apex_files(
            "com.google.cf.bt.apex",
            {
                "/bin/hw/android.hardware.bluetooth-service.cuttlefish": out_dir / "wireless/android.hardware.bluetooth-service.cuttlefish",
            },
        )

        for vpath, rel in (
            ("/lib64/hw/mapper.minigbm.so", "graphics/mapper.minigbm.so"),
            ("/lib64/hw/gralloc.default.so", "graphics/gralloc.default.so"),
        ):
            dest = out_dir / rel
            dest.parent.mkdir(parents=True, exist_ok=True)
            dest.write_bytes(dump_cat(vpath))

        aud_dir = out_dir / "audio-config"
        aud_dir.mkdir(parents=True, exist_ok=True)
        for xml_name in (
            "audio_effects.xml",
            "audio_effects_config.xml",
            "audio_policy_configuration.xml",
            "audio_policy_volumes.xml",
            "default_volume_tables.xml",
            "bluetooth_with_le_audio_policy_configuration_7_0.xml",
            "primary_audio_policy_configuration.xml",
            "r_submix_audio_policy_configuration.xml",
            "surround_sound_configuration_5_0.xml",
            "usb_audio_policy_configuration.xml",
        ):
            (aud_dir / xml_name).write_bytes(dump_cat(f"/etc/{xml_name}"))

    assert is_already_extracted(out_dir), "Missing expected Cuttlefish HAL outputs!"
    print(f"[cuttlefish] Extracted all ARM64 Android 17 HALs into {out_dir}")


def main() -> int:
    ap = argparse.ArgumentParser(description="Fetch & extract Cuttlefish ARM64 HALs for ThinkPad X13s")
    ap.add_argument("--zip", required=True, help="Path to Cuttlefish zip (downloaded if absent)")
    ap.add_argument("--out-dir", required=True, help="Output directory for extracted HALs")
    ap.add_argument("--dump-erofs", required=True, help="Path to dump.erofs binary")
    ap.add_argument("--no-download", action="store_true", help="Fail instead of downloading if zip missing")
    args = ap.parse_args()

    out_dir = Path(args.out_dir)
    if is_already_extracted(out_dir):
        print(f"[cuttlefish] Reusing already-extracted HALs in {out_dir}")
        return 0

    zip_path = Path(args.zip)
    if not args.no_download:
        ensure_downloaded(zip_path)
    elif not zip_path.exists():
        raise FileNotFoundError(f"Cuttlefish ZIP not found: {zip_path}")

    extract_hals(zip_path, out_dir, args.dump_erofs)
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
