#!/usr/bin/env python3
"""
Patch Googlebook OS (quartz / HP Googlebook 14) super.img -> vendor_a EROFS
in-place for the Lenovo ThinkPad X13s (Qualcomm Snapdragon 8cx Gen 3 / sc8280xp).

Design:
  - Leaves system_a, product_a, system_ext_a, system_dlkm_a, vendor_dlkm_a
    100% untouched byte-for-byte.
  - Appends ONLY our ThinkPad X13s overlay to vendor_a via
    `mkfs.erofs --incremental=data --tar=f` with exact PAX SELinux labels
    (`SCHILY.xattr.security.selinux`), preserving all existing vendor files and
    SELinux contexts.
  - Restores the root inode shared-xattr reference and recomputes EROFS CRC32C,
    validates with `fsck.erofs` and `dump.erofs` readback.
  - Relocates the grown vendor_a.erofs into the unused space inside super.img
    and updates every AOSP LP metadata slot + SHA-256 digest cleanly.
"""

from __future__ import annotations

import argparse
import hashlib
import io
import json
import os
import re
import shutil
import struct
import subprocess
import sys
import tarfile
from pathlib import Path
from typing import Dict, List, Tuple

LP_GEOMETRY_MAGIC = 0x616C4467
LP_METADATA_MAGIC = 0x414C5030
EROFS_SUPER_MAGIC = bytes.fromhex("e2e1f5e0")


def u32(buf: bytes, off: int) -> int:
    return struct.unpack_from("<I", buf, off)[0]


def find_vendor_in_super(super_path: Path) -> Tuple[int, int]:
    """Return (byte_offset, byte_size) of vendor_a inside a raw super.img."""
    with super_path.open("rb") as f:
        f.seek(4096)
        g = f.read(4096)
        assert u32(g, 0) == LP_GEOMETRY_MAGIC, "Invalid LP geometry magic in super.img"
        meta_size = u32(g, 40)
        f.seek(12288)
        m = f.read(meta_size)
        assert u32(m, 0) == LP_METADATA_MAGIC, "Invalid LP metadata magic in super.img"
        hs = u32(m, 8)
        tables = m[hs : hs + u32(m, 44)]
        assert hashlib.sha256(tables).digest() == m[48:80], "LP table SHA-256 mismatch"

        def tbl(o: int) -> List[bytes]:
            st, cnt, sz = struct.unpack_from("<III", m, o)
            return [tables[st + i * sz : st + (i + 1) * sz] for i in range(cnt)]

        extents = [struct.unpack_from("<QIQI", e) for e in tbl(92)]
        for p in tbl(80):
            name = p[:36].split(b"\x00", 1)[0].decode()
            if name == "vendor_a":
                _attrs, est, ecnt, _gidx = struct.unpack_from("<IIII", p, 36)
                assert ecnt == 1, f"Expected single extent for vendor_a, got {ecnt}"
                num_sectors, _ttype, target_sector, _tsrc = extents[est]
                return target_sector * 512, num_sectors * 512
    raise RuntimeError("vendor_a not found in super.img LP metadata")


def erofs_inode_meta(image: Path, path: str, dump_erofs: str, offset: int = 0) -> Dict[str, object]:
    """Read mode/uid/gid/mtime/xattrs of an inode inside an EROFS image."""
    text = subprocess.check_output(
        [dump_erofs, f"--offset={offset}", f"--path={path}", str(image)],
        text=True,
    )
    m = re.search(r"NID:\s*(\d+)", text)
    assert m, f"Could not parse NID for {path}"
    nid = int(m.group(1))
    with image.open("rb") as f:
        def rd(pos: int, n: int) -> bytes:
            f.seek(offset + pos)
            return f.read(n)

        sb = rd(1024, 128)
        assert sb[:4] == EROFS_SUPER_MAGIC
        bs = 1 << sb[12]
        meta_blk, xattr_blk = struct.unpack_from("<II", sb, 40)
        pos = meta_blk * bs + nid * 32
        inode = rd(pos, 64)
        fmt, ic, mode = struct.unpack_from("<HHH", inode, 0)
        uid, gid = struct.unpack_from("<II" if (fmt & 1) else "<HH", inode, 24)
        epoch = struct.unpack_from("<Q", sb, 24)[0]
        mtime = struct.unpack_from("<Q", inode, 32)[0] if (fmt & 1) else epoch + struct.unpack_from("<I", inode, 12)[0]
        xattrs: Dict[str, bytes] = {}

        def parse_entry(epos: int) -> int:
            nl, idx, vl = struct.unpack("<BBH", rd(epos, 4))
            b = rd(epos + 4, nl + vl)
            prefix = {1: "user.", 4: "trusted.", 6: "security."}.get(idx)
            assert prefix is not None, f"Unsupported EROFS xattr index {idx} on {path}"
            xattrs[prefix + b[:nl].decode()] = b[nl:]
            return (4 + nl + vl + 3) & ~3

        if ic:
            p = pos + (64 if (fmt & 1) else 32)
            xh = rd(p, 12)
            shared_count = xh[4]
            for j in range(shared_count):
                sidx = struct.unpack("<I", rd(p + 12 + j * 4, 4))[0]
                parse_entry(xattr_blk * bs + 4 * sidx)
            end = p + 12 + (ic - 1) * 4
            p += 12 + shared_count * 4
            while p < end:
                p += parse_entry(p)
    return {"mode": mode, "uid": uid, "gid": gid, "mtime": mtime, "xattrs": xattrs}


def relocate_vendor_in_super(super_path: Path, vendor_erofs: Path) -> Dict[str, int]:
    """
    Write vendor_erofs into free 1 MiB-aligned space inside super.img (or in-place if it fits)
    and update every AOSP LP metadata slot + SHA-256 digest.
    """
    super_size = super_path.stat().st_size
    vendor_size = vendor_erofs.stat().st_size
    records = []
    used_ranges: List[Tuple[int, int]] = []
    orig_vendor_range = None

    with super_path.open("r+b") as f:
        f.seek(4096)
        g = f.read(4096)
        assert u32(g, 0) == LP_GEOMETRY_MAGIC
        gg = bytearray(g[: u32(g, 4)])
        gg[8:40] = bytes(32)
        assert hashlib.sha256(gg).digest() == g[8:40], "LP geometry SHA-256 mismatch"
        meta_size, slot_count, block_size = struct.unpack_from("<III", g, 40)

        for slot in range(slot_count * 2):
            pos = 12288 + slot * meta_size
            f.seek(pos)
            m = bytearray(f.read(meta_size))
            assert u32(m, 0) == LP_METADATA_MAGIC
            hs = u32(m, 8)
            h = bytearray(m[:hs])
            h[12:44] = bytes(32)
            assert hashlib.sha256(h).digest() == m[12:44], f"LP header SHA-256 mismatch slot {slot}"
            assert hashlib.sha256(m[hs : hs + u32(m, 44)]).digest() == m[48:80]

            po, pc, ps = struct.unpack_from("<III", m, 80)
            eo, ec, es = struct.unpack_from("<III", m, 92)
            found = []
            vendor_ext_idx = None
            for i in range(pc):
                p = hs + po + i * ps
                pname = m[p : p + 36].split(b"\x00", 1)[0]
                if pname == b"vendor_a":
                    first, num = struct.unpack_from("<II", m, p + 40)
                    assert num == 1
                    vendor_ext_idx = first
                    found.append(hs + eo + first * es)
            assert len(found) == 1
            if slot == 0:
                for i in range(ec):
                    n_sec, kind, t_sec, t_src = struct.unpack_from("<QIQI", m, hs + eo + i * es)
                    assert kind == 0 and t_src == 0
                    if n_sec:
                        rng = (t_sec * 512, (t_sec + n_sec) * 512)
                        if i == vendor_ext_idx:
                            orig_vendor_range = rng
                        else:
                            used_ranges.append(rng)
            records.append((pos, m, hs, found[0]))

        aligned_len = ((vendor_size + block_size - 1) // block_size) * block_size
        assert orig_vendor_range is not None
        if aligned_len <= (orig_vendor_range[1] - orig_vendor_range[0]):
            dest_start = orig_vendor_range[0]
        else:
            # Place after highest occupied extent (aligned to 1 MiB)
            align = 1024 * 1024
            max_end = max(e for _s, e in used_ranges + [orig_vendor_range])
            dest_start = ((max_end + align - 1) // align) * align

        assert dest_start + aligned_len <= super_size, (
            f"Patched vendor_a ({aligned_len} B) does not fit in super.img ({super_size} B) at {dest_start}"
        )
        for s, e in used_ranges:
            assert dest_start >= e or dest_start + aligned_len <= s, "Overlap with existing LP extent"

        # Write vendor_a bytes first (zero-copy when supported)
        with vendor_erofs.open("rb") as vsrc:
            copied = 0
            if hasattr(os, "copy_file_range"):
                sfd, dfd = vsrc.fileno(), f.fileno()
                try:
                    while copied < vendor_size:
                        n = os.copy_file_range(
                            sfd, dfd, min(1 << 30, vendor_size - copied),
                            offset_src=copied, offset_dst=dest_start + copied,
                        )
                        if n == 0:
                            break
                        copied += n
                except OSError:
                    pass
            if copied < vendor_size:
                vsrc.seek(copied)
                f.seek(dest_start + copied)
                while chunk := vsrc.read(8 << 20):
                    f.write(chunk)
        pad = aligned_len - vendor_size
        if pad > 0:
            f.seek(dest_start + vendor_size)
            f.write(bytes(pad))

        # Update all LP metadata slots and backups atomically
        for pos, m, hs, ext_off in records:
            struct.pack_into("<QIQI", m, ext_off, aligned_len // 512, 0, dest_start // 512, 0)
            m[48:80] = hashlib.sha256(m[hs : hs + u32(m, 44)]).digest()
            m[12:44] = bytes(32)
            m[12:44] = hashlib.sha256(m[:hs]).digest()
            f.seek(pos)
            f.write(m)
            f.flush()

    return {
        "vendor_offset": dest_start,
        "vendor_size": vendor_size,
        "vendor_allocated": aligned_len,
        "metadata_slots_updated": len(records),
    }


def fix_erofs_root_and_crc(orig_super: Path, orig_off: int, vendor_img: Path) -> None:
    """
    `mkfs.erofs --incremental=data --tar=f` clears root inode xattrs; restore the
    original root inode shared-xattr table reference and recompute the EROFS superblock CRC32C.
    """
    with orig_super.open("rb") as f:
        f.seek(orig_off + 1024)
        sb = f.read(128)
        assert sb[:4] == EROFS_SUPER_MAGIC
        bs = 1 << sb[12]
        meta_blk = struct.unpack_from("<I", sb, 40)[0]
        root_nid = struct.unpack_from("<H", sb, 14)[0]
        root_pos = meta_blk * bs + root_nid * 32
        f.seek(orig_off + root_pos)
        old_root = f.read(48)

    with vendor_img.open("r+b") as f:
        f.seek(root_pos)
        new_root = f.read(48)
        if old_root[2:4] == new_root[2:4] and not (old_root[0] & 1 or new_root[0] & 1):
            f.seek(root_pos + 32)
            f.write(old_root[32:48])
        # Recompute EROFS CRC32C (Castagnoli) over bytes 1024..4095 with crc field zeroed
        f.seek(1024)
        blk = bytearray(f.read(3072))
        blk[4:8] = bytes(4)
        crc = 0xFFFFFFFF
        for byte in blk:
            crc ^= byte
            for _ in range(8):
                crc = (crc >> 1) ^ (0x82F63B78 if (crc & 1) else 0)
        f.seek(1028)
        f.write(struct.pack("<I", crc))


def patch_quartz_super(
    super_path: Path,
    cuttlefish_dir: Path,
    fstab_path: Path,
    init_x13s_rc: Path,
    erofs_bin_dir: Path,
    work_dir: Path,
    firmware_dir: Path | None = None,
    vendor_overlay_dir: Path | None = None,
    fingerprint_hal: Path | None = None,
    face_hal: Path | None = None,
    face_ort_so: Path | None = None,
    face_yunet: Path | None = None,
    face_sface: Path | None = None,
    cam_isp_bin: Path | None = None,
    updater_apk: Path | None = None,
) -> Dict[str, object]:
    dump_erofs = str(erofs_bin_dir / "dump.erofs")
    mkfs_erofs = str(erofs_bin_dir / "mkfs.erofs")
    fsck_erofs = str(erofs_bin_dir / "fsck.erofs")

    v_off, v_part_size = find_vendor_in_super(super_path)
    print(f"[patch_vendor] Located vendor_a in super.img: offset={v_off}, allocated={v_part_size}")

    def orig_cat(rel_path: str) -> bytes:
        return subprocess.check_output(
            [dump_erofs, f"--offset={v_off}", f"--path=/{rel_path}", "--cat", str(super_path)]
        )

    files: Dict[str, Tuple[bytes, str, int]] = {}

    def add(rel_path: str, data: bytes, se_type: str, mode: int = 0o644) -> None:
        files[rel_path.lstrip("/")] = (data, se_type, mode)

    # ------------------------------------------------------------------
    # 1. vendor/build.prop: X13s graphics, software KeyMint/Audio APEX selection, DPI
    # ------------------------------------------------------------------
    prop_overrides = {
        # Disable absent hardware vendor APEXes (ChromeOS StrongBox, ARPAL audio, CrOS FP)
        "ro.vendor.apex.com.android.hardware.keymint.strongbox.desktop": "none",
        "ro.vendor.apex.com.android.hardware.audio.desktop": "none",
        "ro.vendor.apex.com.android.hardware.fingerprint.crosfp": "none",
        # Mainline DRM/KMS + minigbm + ANGLE (SkiaGL) over SwiftShader Vulkan (pastel)
        # Note: SwiftShader reports queueCount=1; direct HWUI Vulkan aborts with
        # queueCount < kRequestedQueueCount, so route HWUI & RenderEngine via SkiaGL/ANGLE.
        "ro.hardware.egl": "angle",
        "ro.gfx.angle.supported": "true",
        "ro.hardware.vulkan": "pastel",
        "ro.hwui.use_vulkan": "false",
        "debug.renderengine.backend": "skiaglthreaded",
        "debug.renderengine.graphite": "false",
        "debug.renderengine.graphite_desktop_optin": "false",
        "debug.renderengine.vulkan": "false",
        "ro.surface_flinger.default_composition_pixel_format": "2",
        "ro.surface_flinger.supports_background_blur": "1",
        "persist.sys.sf.disable_blurs": "0",
        "ro.hwui.render_ahead": "0",
        "ro.surface_flinger.max_frame_buffer_acquired_buffers": "2",
        "debug.sf.enable_gl_backpressure": "0",
        "debug.sf.rounded_corner_opaque_optimization": "true",
        "ro.vendor.hwc.drop_drm_master": "0",
        "ro.vendor.hwc.use_overlay_planes": "false",
        "vendor.hwc.drm.use_overlay_planes": "0",
        "vendor.hwc.drm.scale_with_gpu": "1",
        "vendor.hwc.drm.enable_color_pipeline": "false",
        "ro.vendor.hwcomposer.mode": "client",
        "ro.surface_flinger.has_wide_color_display": "false",
        "ro.surface_flinger.has_HDR_display": "false",
        "vendor.gralloc.enable_snapalloc": "0",
        # Software Gatekeeper/KeyMint properties
        "ro.hardware.keystore": "software",
        "ro.hardware.gatekeeper": "software",
        # Audio: force ALSA StreamPrimary (never Cuttlefish silent MMAP/offload stubs) and
        # configure tinyalsa period_count=14 (4096/14 = 292 -> q6apm 480-frame 10ms period,
        # 6720-frame / 140ms ring) to eliminate capture overruns and playback drift.
        "aaudio.mmap_policy": "1",
        "aaudio.mmap_exclusive_policy": "1",
        "vendor.audio.offload.track.enable": "false",
        "audio.offload.disable": "true",
        "ro.hardware.audio.tinyalsa.period_count": "14",
        "ro.hardware.audio.tinyalsa.period_size_multiplier": "1",
        # ThinkPad X13s 13.3" 1920x1200 WUXGA display scale
        "ro.sf.lcd_density": "200",
    }
    orig_props = orig_cat("build.prop").decode("utf-8", errors="replace").splitlines()
    filtered_props = [l for l in orig_props if l.split("=", 1)[0] not in prop_overrides]
    filtered_props.append("")
    filtered_props.append("# --- ThinkPad X13s (sc8280xp) Googlebook OS overrides ---")
    for k, v in prop_overrides.items():
        filtered_props.append(f"{k}={v}")
    add("build.prop", ("\n".join(filtered_props) + "\n").encode(), "vendor_file", 0o600)

    # ------------------------------------------------------------------
    # 2. Software KeyMint (Cuttlefish 16373615 rust_nonsecure)
    # ------------------------------------------------------------------
    add(
        "bin/hw/android.hardware.security.keymint-service",
        (cuttlefish_dir / "keymint/android.hardware.security.keymint-service").read_bytes(),
        "hal_keymint_default_exec",
        0o755,
    )
    add(
        "lib64/x13s_keymint/libcrypto.so",
        (cuttlefish_dir / "keymint/libcrypto.so").read_bytes(),
        "vendor_file",
        0o644,
    )
    add(
        "etc/init/x13s-software-keymint.rc",
        b"""# AOSP software KeyMint for ThinkPad X13s (replaces absent GSC StrongBox/Trusty)
service vendor.keymint-default /vendor/bin/hw/android.hardware.security.keymint-service
    class early_hal
    user nobody
    setenv LD_LIBRARY_PATH /vendor/lib64/x13s_keymint:/vendor/lib64
""",
        "vendor_configs_file",
    )
    for xml_name in (
        "android.hardware.security.keymint-service.xml",
        "android.hardware.security.sharedsecret-service.xml",
        "android.hardware.security.secureclock-service.xml",
    ):
        xml_path = cuttlefish_dir / "keymint/vintf" / xml_name
        if xml_path.exists():
            add(f"etc/vintf/manifest/x13s-{xml_name}", xml_path.read_bytes(), "vendor_configs_file")

    # ------------------------------------------------------------------
    # 3. Software Gatekeeper & Neutralizing Absent Weaver / Trusty / CrOS Flashers
    # ------------------------------------------------------------------
    add(
        "apex/com.android.hardware.gatekeeper.nonsecure.apex",
        (cuttlefish_dir / "com.android.hardware.gatekeeper.nonsecure.apex").read_bytes(),
        "vendor_apex_file",
    )
    add("etc/init/android.hardware.gatekeeper-service.trusty.rc", b"# Replaced by nonsecure Gatekeeper APEX\n", "vendor_configs_file")
    add("etc/vintf/manifest/android.hardware.gatekeeper-service.trusty.xml", b'<manifest version="9.0" type="device"/>\n', "vendor_configs_file")
    add("etc/init/android.hardware.weaver-service.android-desktop.rc", b"# No Weaver hardware on ThinkPad X13s\n", "vendor_configs_file")
    add("etc/vintf/manifest/android.hardware.weaver-service.android-desktop.xml", b'<manifest version="9.0" type="device"/>\n', "vendor_configs_file")

    # Generic A/B Boot Control (no ChromeOS firmware calls)
    add(
        "bin/hw/android.hardware.boot-service.android-desktop",
        (cuttlefish_dir / "boot/android.hardware.boot-service.android-desktop").read_bytes(),
        "hal_bootctl_default_exec",
        0o755,
    )

    # Neutralize ChromeOS firmware flashers & x1e80100 module loaders for ThinkPad X13s safety
    for rc_disable in (
        "etc/init/fwupd.rc",
        "etc/init/flashrom.rc",
        "etc/init/ota_recovery_updater.rc",
        "etc/init/futility-executor.rc",
        "etc/init/desktop_kernel_max_rollforward_boot.rc",
        "etc/init/init.insmod.bluey.rc",
        "etc/init/init.insmod.rc",
    ):
        add(rc_disable, f"# Disabled on ThinkPad X13s ({rc_disable})\n".encode(), "vendor_configs_file")

    # Prevent init.qti.kernel.rc from hanging on x1e80100 start-subsys / modprobe
    qti_rc = orig_cat("etc/init/hw/init.qti.kernel.rc").decode("utf-8", errors="replace")
    qti_rc = qti_rc.replace("    exec_start gki.modprobe", "    # exec_start gki.modprobe (disabled on X13s)")
    qti_rc = qti_rc.replace("    start vendor.modprobe", "    # start vendor.modprobe (disabled on X13s)")
    qti_rc = qti_rc.replace("    restart start-subsys", "    # restart start-subsys (disabled on X13s)")
    qti_rc = qti_rc.replace("    start start-subsys", "    # start start-subsys (disabled on X13s)")
    add("etc/init/hw/init.qti.kernel.rc", qti_rc.encode(), "vendor_configs_file")

    # ------------------------------------------------------------------
    # 4. Mainline DRM/KMS Graphics Stack: drm_hwcomposer + minigbm + SwiftShader Vulkan
    # ------------------------------------------------------------------
    gfx_dir = cuttlefish_dir / "graphics"
    add("bin/hw/android.hardware.composer.hwc3-service.drm", (gfx_dir / "android.hardware.composer.hwc3-service.drm").read_bytes(), "hal_graphics_composer_default_exec", 0o755)
    add("lib64/drm_hwcomposer_atom_reporter.so", (gfx_dir / "drm_hwcomposer_atom_reporter.so").read_bytes(), "same_process_hal_file")
    add("bin/hw/android.hardware.graphics.allocator-service.minigbm", (gfx_dir / "android.hardware.graphics.allocator-service.minigbm").read_bytes(), "hal_graphics_allocator_default_exec", 0o755)
    for lib_name in (
        "libminigbm_gralloc.so",
        "libminigbm_gralloc4_utils.so",
        "android.hardware.graphics.allocator-V3-ndk.so",
        "android.hardware.graphics.common-V7-ndk.so",
    ):
        add(f"lib64/{lib_name}", (gfx_dir / lib_name).read_bytes(), "same_process_hal_file")
    add("lib64/hw/mapper.minigbm.so", (gfx_dir / "mapper.minigbm.so").read_bytes(), "same_process_hal_file")
    add("lib64/hw/gralloc.default.so", (gfx_dir / "gralloc.default.so").read_bytes(), "same_process_hal_file")
    add("lib64/hw/vulkan.pastel.so", (gfx_dir / "vulkan.pastel.so").read_bytes(), "same_process_hal_file")

    add(
        "etc/init/vendor.qti.hardware.display.allocator-service.rc",
        b"""# Generic minigbm allocator for ThinkPad X13s mainline DRM/KMS
service vendor.graphics.allocator /vendor/bin/hw/android.hardware.graphics.allocator-service.minigbm
    class hal animation
    user system
    group graphics drmrpc
    capabilities SYS_NICE
    onrestart restart surfaceflinger
    task_profiles ServiceCapacityLow
""",
        "vendor_configs_file",
    )
    add(
        "etc/vintf/manifest/vendor.qti.hardware.display.allocator-service.xml",
        b'<manifest version="9.0" type="device"><hal format="aidl"><name>android.hardware.graphics.allocator</name><version>3</version><fqname>IAllocator/default</fqname></hal></manifest>\n',
        "vendor_configs_file",
    )
    add(
        "etc/vintf/manifest/mapper.qti.xml",
        b'<manifest version="9.0" type="device"><hal format="native"><name>mapper</name><fqname>@5.0/minigbm</fqname></hal></manifest>\n',
        "vendor_configs_file",
    )

    # ------------------------------------------------------------------
    # 5. Safe Generic Audio APEX (prevents X1E ARPAL / SoundTrigger watchdog hang)
    # ------------------------------------------------------------------
    add("apex/com.android.hardware.audio.apex", (cuttlefish_dir / "com.android.hardware.audio.apex").read_bytes(), "vendor_apex_file")
    add("etc/vintf/manifest/bluetooth_audio.xml", b'<manifest version="1.0" type="device"/>\n', "vendor_configs_file")
    add("etc/vintf/manifest/soundtrigger.qti.xml", b'<manifest version="1.0" type="device"/>\n', "vendor_configs_file")
    audio_cfg_dir = cuttlefish_dir / "audio-config"
    if audio_cfg_dir.is_dir():
        for xml_file in sorted(audio_cfg_dir.glob("*.xml")):
            if xml_file.name in ("primary_audio_policy_configuration.xml", "default_volume_tables.xml"):
                continue
            raw = xml_file.read_bytes()
            if xml_file.name == "audio_effects_config.xml":
                old_pre = (
                    b'    <preprocess>\n'
                    b'        <stream type="voice_communication">\n'
                    b'            <apply effect="acoustic_echo_canceler"/>\n'
                    b'            <apply effect="noise_suppression"/>\n'
                    b'        </stream>\n'
                    b'    </preprocess>'
                )
                new_pre = (
                    b'    <preprocess>\n'
                    b'        <stream type="voice_communication">\n'
                    b'            <apply effect="acoustic_echo_canceler"/>\n'
                    b'            <apply effect="noise_suppression"/>\n'
                    b'            <apply effect="automatic_gain_control_v2"/>\n'
                    b'        </stream>\n'
                    b'        <stream type="mic">\n'
                    b'            <apply effect="noise_suppression"/>\n'
                    b'            <apply effect="automatic_gain_control_v2"/>\n'
                    b'        </stream>\n'
                    b'        <stream type="voice_recognition">\n'
                    b'            <apply effect="noise_suppression"/>\n'
                    b'            <apply effect="automatic_gain_control_v2"/>\n'
                    b'        </stream>\n'
                    b'        <stream type="camcorder">\n'
                    b'            <apply effect="noise_suppression"/>\n'
                    b'            <apply effect="automatic_gain_control_v2"/>\n'
                    b'        </stream>\n'
                    b'    </preprocess>'
                )
                if old_pre in raw:
                    raw = raw.replace(old_pre, new_pre, 1)
            add(f"etc/{xml_file.name}", raw, "vendor_configs_file")
    # Override primary_audio_policy_configuration.xml for ThinkPad X13s AudioReach:
    # remove silent MMAP/offload stub mixPorts, match q6apm 48kHz S16_LE stereo constraints,
    # and map Built-In Mic to CARD_0_DEV_3 (pcmC0D3c = MultiMedia4 Capture <- VA DMICs).
    x13s_primary_audio_xml = b"""<?xml version="1.0" encoding="UTF-8"?>
<!-- ThinkPad X13s (sc8280xp / AudioReach) Primary Audio HAL Policy Configuration -->
<module name="primary" halVersion="3.0">
    <attachedDevices>
        <item>Speaker</item>
        <item>Built-In Mic</item>
        <item>Telephony Tx</item>
        <item>Telephony Rx</item>
    </attachedDevices>
    <defaultOutputDevice>Speaker</defaultOutputDevice>
    <mixPorts>
        <mixPort name="primary output" role="source" flags="AUDIO_OUTPUT_FLAG_PRIMARY">
            <profile name="" format="AUDIO_FORMAT_PCM_16_BIT"
                     samplingRates="48000"
                     channelMasks="AUDIO_CHANNEL_OUT_STEREO"/>
        </mixPort>
        <mixPort name="primary input" role="sink">
            <profile name="" format="AUDIO_FORMAT_PCM_16_BIT"
                     samplingRates="48000"
                     channelMasks="AUDIO_CHANNEL_IN_STEREO"/>
        </mixPort>
        <mixPort name="telephony_tx" role="source">
            <profile name="" format="AUDIO_FORMAT_PCM_16_BIT"
                     samplingRates="48000"
                     channelMasks="AUDIO_CHANNEL_OUT_STEREO"/>
        </mixPort>
        <mixPort name="telephony_rx" role="sink">
            <profile name="" format="AUDIO_FORMAT_PCM_16_BIT"
                     samplingRates="48000"
                     channelMasks="AUDIO_CHANNEL_IN_STEREO"/>
        </mixPort>
    </mixPorts>
    <devicePorts>
        <devicePort tagName="Speaker" type="AUDIO_DEVICE_OUT_SPEAKER" role="sink">
            <profile name="" format="AUDIO_FORMAT_PCM_16_BIT"
                     samplingRates="48000"
                     channelMasks="AUDIO_CHANNEL_OUT_STEREO"/>
        </devicePort>
        <devicePort tagName="Wired Headset" type="AUDIO_DEVICE_OUT_WIRED_HEADSET" address="CARD_0_DEV_1" role="sink">
            <profile name="" format="AUDIO_FORMAT_PCM_16_BIT"
                     samplingRates="48000"
                     channelMasks="AUDIO_CHANNEL_OUT_STEREO"/>
        </devicePort>
        <devicePort tagName="Wired Headphones" type="AUDIO_DEVICE_OUT_WIRED_HEADPHONE" address="CARD_0_DEV_1" role="sink">
            <profile name="" format="AUDIO_FORMAT_PCM_16_BIT"
                     samplingRates="48000"
                     channelMasks="AUDIO_CHANNEL_OUT_STEREO"/>
        </devicePort>
        <devicePort tagName="Telephony Tx" type="AUDIO_DEVICE_OUT_TELEPHONY_TX" role="sink">
            <profile name="" format="AUDIO_FORMAT_PCM_16_BIT"
                     samplingRates="48000"
                     channelMasks="AUDIO_CHANNEL_OUT_STEREO"/>
            <gains>
                <gain defaultValueMB="0" maxValueMB="4000" minValueMB="-8800" mode="AUDIO_GAIN_MODE_JOINT" name="" stepValueMB="100" useForVolume="false" />
            </gains>
        </devicePort>
        <devicePort tagName="Built-In Mic" type="AUDIO_DEVICE_IN_BUILTIN_MIC" role="source">
            <profile name="" format="AUDIO_FORMAT_PCM_16_BIT"
                     samplingRates="48000"
                     channelMasks="AUDIO_CHANNEL_IN_STEREO"/>
        </devicePort>
        <devicePort tagName="Wired Headset Mic" type="AUDIO_DEVICE_IN_WIRED_HEADSET" address="CARD_0_DEV_2" role="source">
            <profile name="" format="AUDIO_FORMAT_PCM_16_BIT"
                     samplingRates="48000"
                     channelMasks="AUDIO_CHANNEL_IN_STEREO"/>
        </devicePort>
        <devicePort tagName="Telephony Rx" type="AUDIO_DEVICE_IN_TELEPHONY_RX" role="source">
            <profile name="" format="AUDIO_FORMAT_PCM_16_BIT"
                     samplingRates="48000"
                     channelMasks="AUDIO_CHANNEL_IN_STEREO"/>
        </devicePort>
    </devicePorts>
    <routes>
        <route type="mix" sink="Speaker"
               sources="primary output"/>
        <route type="mix" sink="Wired Headset"
               sources="primary output"/>
        <route type="mix" sink="Wired Headphones"
               sources="primary output"/>
        <route type="mix" sink="primary input"
               sources="Built-In Mic,Wired Headset Mic"/>
        <route type="mix" sink="telephony_rx"
               sources="Telephony Rx"/>
        <route type="mix" sink="Telephony Tx"
               sources="telephony_tx"/>
    </routes>
</module>
"""
    add("etc/primary_audio_policy_configuration.xml", x13s_primary_audio_xml, "vendor_configs_file")
    # Safe laptop-tuned speaker volume curve (keeps 0% mute and 100% strictly at 0 dB inside kernel caps)
    x13s_default_vol_xml = b"""<?xml version="1.0" encoding="UTF-8"?>
<!-- ThinkPad X13s (sc8280xp / WSA8835) Safe Laptop Volume Tables -->
<volumes>
    <reference name="FULL_SCALE_VOLUME_CURVE">
        <point>0,0</point>
        <point>100,0</point>
    </reference>
    <reference name="SILENT_VOLUME_CURVE">
        <point>0,-9600</point>
        <point>100,-9600</point>
    </reference>
    <reference name="DEFAULT_SYSTEM_VOLUME_CURVE">
        <point>1,-2400</point>
        <point>33,-1800</point>
        <point>66,-1200</point>
        <point>100,-600</point>
    </reference>
    <reference name="DEFAULT_MEDIA_VOLUME_CURVE">
        <point>1,-5800</point>
        <point>20,-4000</point>
        <point>60,-1700</point>
        <point>100,0</point>
    </reference>
    <reference name="DEFAULT_DEVICE_CATEGORY_HEADSET_VOLUME_CURVE">
        <point>1,-4950</point>
        <point>33,-3350</point>
        <point>66,-1700</point>
        <point>100,0</point>
    </reference>
    <reference name="DEFAULT_DEVICE_CATEGORY_SPEAKER_VOLUME_CURVE">
        <point>1,-3400</point>
        <point>20,-2200</point>
        <point>50,-1100</point>
        <point>75,-450</point>
        <point>100,0</point>
    </reference>
    <reference name="DEFAULT_DEVICE_CATEGORY_EARPIECE_VOLUME_CURVE">
        <point>1,-4950</point>
        <point>33,-3350</point>
        <point>66,-1700</point>
        <point>100,0</point>
    </reference>
    <reference name="DEFAULT_DEVICE_CATEGORY_EXT_MEDIA_VOLUME_CURVE">
        <point>1,-5800</point>
        <point>20,-4000</point>
        <point>60,-2100</point>
        <point>100,-1000</point>
    </reference>
    <reference name="DEFAULT_HEARING_AID_VOLUME_CURVE">
        <point>1,-12700</point>
        <point>20,-8000</point>
        <point>60,-4000</point>
        <point>100,0</point>
    </reference>
    <reference name="DEFAULT_NON_MUTABLE_VOLUME_CURVE">
        <point>0,-5800</point>
        <point>20,-4000</point>
        <point>60,-1700</point>
        <point>100,0</point>
    </reference>
    <reference name="DEFAULT_NON_MUTABLE_HEADSET_VOLUME_CURVE">
        <point>0,-4950</point>
        <point>33,-3350</point>
        <point>66,-1700</point>
        <point>100,0</point>
    </reference>
    <reference name="DEFAULT_NON_MUTABLE_SPEAKER_VOLUME_CURVE">
        <point>0,-3400</point>
        <point>20,-2200</point>
        <point>50,-1100</point>
        <point>75,-450</point>
        <point>100,0</point>
    </reference>
    <reference name="DEFAULT_NON_MUTABLE_EARPIECE_VOLUME_CURVE">
        <point>0,-4950</point>
        <point>33,-3350</point>
        <point>66,-1700</point>
        <point>100,0</point>
    </reference>
    <reference name="DEFAULT_NON_MUTABLE_EXT_VOLUME_CURVE">
        <point>0,-5800</point>
        <point>20,-4000</point>
        <point>60,-2100</point>
        <point>100,-1000</point>
    </reference>
    <reference name="DEFAULT_NON_MUTABLE_HEARING_AID_VOLUME_CURVE">
        <point>0,-12700</point>
        <point>20,-8000</point>
        <point>60,-4000</point>
        <point>100,0</point>
    </reference>
    <reference name="DEFAULT_ASSISTANT_VOLUME_CURVE">
        <point>1,-3200</point>
        <point>20,-2100</point>
        <point>50,-1100</point>
        <point>75,-450</point>
        <point>100,0</point>
    </reference>
    <reference name="DEFAULT_DEVICE_CATEGORY_HEADSET_ASSISTANT_VOLUME_CURVE">
        <point>1,-5000</point>
        <point>20,-3500</point>
        <point>60,-1500</point>
        <point>100,0</point>
    </reference>
</volumes>
"""
    add("etc/default_volume_tables.xml", x13s_default_vol_xml, "vendor_configs_file")

    # ------------------------------------------------------------------
    # 5b. ThinkPad X13s Synaptics Prometheus Fingerprint AIDL V5 HAL
    # ------------------------------------------------------------------
    if fingerprint_hal and fingerprint_hal.is_file():
        add(
            "bin/hw/android.hardware.biometrics.fingerprint-service.x13s",
            fingerprint_hal.read_bytes(),
            "hal_fingerprint_default_exec",
            0o755,
        )
        add(
            "etc/vintf/manifest/android.hardware.biometrics.fingerprint.x13s.xml",
            b"""<manifest version="9.0" type="device">
    <hal format="aidl">
        <name>android.hardware.biometrics.fingerprint</name>
        <version>5</version>
        <fqname>IFingerprint/default</fqname>
    </hal>
</manifest>
""",
            "vendor_configs_file",
        )
        add(
            "etc/permissions/android.hardware.fingerprint.xml",
            b"""<?xml version="1.0" encoding="utf-8"?>
<permissions>
    <feature name="android.hardware.fingerprint" />
</permissions>
""",
            "vendor_configs_file",
        )
        add(
            "etc/init/android.hardware.biometrics.fingerprint.x13s.rc",
            b"""# ThinkPad X13s Synaptics Prometheus Fingerprint AIDL V5 HAL
service vendor.fingerprint-x13s /vendor/bin/hw/android.hardware.biometrics.fingerprint-service.x13s
    interface aidl android.hardware.biometrics.fingerprint.IFingerprint/default
    class hal
    user root
    group root system usb
    seclabel u:r:hal_fingerprint_default:s0
    task_profiles ServiceCapacityLow

on post-fs-data
    mkdir /data/vendor/x13s_fp 0770 root system
""",
            "vendor_configs_file",
        )
        print(f"[patch_vendor] Staged X13s Synaptics Fingerprint AIDL V5 HAL ({fingerprint_hal})")

    # ------------------------------------------------------------------
    # 5b2. ThinkPad X13s Windows Hello IR Face Unlock AIDL V4 HAL (Class 2)
    # ------------------------------------------------------------------
    if face_hal and face_hal.is_file():
        add(
            "bin/hw/android.hardware.biometrics.face-service.x13s",
            face_hal.read_bytes(),
            "hal_face_default_exec",
            0o755,
        )
        if face_ort_so and face_ort_so.is_file():
            add("lib64/libonnxruntime.so", face_ort_so.read_bytes(), "vendor_file", 0o644)
        if face_yunet and face_yunet.is_file():
            add(
                "etc/face/face_detection_yunet_2023mar.onnx",
                face_yunet.read_bytes(),
                "vendor_configs_file",
                0o644,
            )
        if face_sface and face_sface.is_file():
            add(
                "etc/face/face_recognition_sface_2021dec.onnx",
                face_sface.read_bytes(),
                "vendor_configs_file",
                0o644,
            )
        add(
            "etc/vintf/manifest/android.hardware.biometrics.face.x13s.xml",
            b"""<manifest version="9.0" type="device">
    <hal format="aidl">
        <name>android.hardware.biometrics.face</name>
        <version>4</version>
        <fqname>IFace/default</fqname>
    </hal>
</manifest>
""",
            "vendor_configs_file",
        )
        add(
            "etc/permissions/android.hardware.biometrics.face.xml",
            b"""<?xml version="1.0" encoding="utf-8"?>
<permissions>
    <feature name="android.hardware.biometrics.face" />
</permissions>
""",
            "vendor_configs_file",
        )
        add(
            "etc/init/android.hardware.biometrics.face.x13s.rc",
            b"""# ThinkPad X13s Windows Hello IR Face Unlock AIDL V4 HAL (Class 2 / WEAK)
service vendor.face-x13s /vendor/bin/hw/android.hardware.biometrics.face-service.x13s
    interface aidl android.hardware.biometrics.face.IFace/default
    class hal
    user root
    group root system camera video
    seclabel u:r:hal_face_default:s0
    task_profiles ServiceCapacityLow

on post-fs-data
    mkdir /data/vendor/face 0770 root system
""",
            "vendor_configs_file",
        )
        print(f"[patch_vendor] Staged X13s IR Face Unlock AIDL V4 HAL ({face_hal})")

    # ------------------------------------------------------------------
    # 5c. ThinkPad X13s Internal Camera (OV5675 Soft-ISP + V4L2 External Camera APEX)
    # ------------------------------------------------------------------
    v4l2_cam_apex = cuttlefish_dir / "com.google.emulated.camera.provider.hal.v4l2.apex"
    if v4l2_cam_apex.is_file():
        add(
            "apex/com.google.emulated.camera.provider.hal.v4l2.apex",
            v4l2_cam_apex.read_bytes(),
            "vendor_apex_file",
        )
        add(
            "etc/external_camera_config.xml",
            b"""<ExternalCamera>
    <Provider>
        <ignore>
        </ignore>
    </Provider>
    <Device>
        <MaxJpegBufferSize bytes="3145728"/>
        <NumVideoBuffers count="4"/>
        <NumStillBuffers count="2"/>
        <FpsList>
            <Limit width="640" height="480" fpsBound="30.0"/>
            <Limit width="1280" height="720" fpsBound="30.0"/>
        </FpsList>
        <Orientation degree="0"/>
    </Device>
</ExternalCamera>
""",
            "vendor_configs_file",
        )
        add(
            "etc/permissions/android.hardware.camera.external.xml",
            b"""<?xml version="1.0" encoding="utf-8"?>
<permissions>
    <feature name="android.hardware.camera.external" />
</permissions>
""",
            "vendor_configs_file",
        )
        # Strip quartz's android.hardware.camera.front from features.xml so CameraX
        # CameraValidator accepts the V4L2 External Camera HAL (LENS_FACING_EXTERNAL).
        try:
            orig_feats = orig_cat("etc/permissions/features.xml").decode("utf-8", errors="replace")
            if "android.hardware.camera.front" in orig_feats:
                new_feats = "\n".join(
                    line for line in orig_feats.splitlines()
                    if "android.hardware.camera.front" not in line
                ) + "\n"
                add("etc/permissions/features.xml", new_feats.encode(), "vendor_configs_file")
        except Exception:
            pass
        print(f"[patch_vendor] Staged V4L2 External Camera Provider APEX ({v4l2_cam_apex})")

    if cam_isp_bin and cam_isp_bin.is_file():
        add("bin/x13s_cam_isp", cam_isp_bin.read_bytes(), "vendor_file", 0o755)
        add(
            "etc/init/x13s_cam_isp.rc",
            b"""# ThinkPad X13s OV5675 qcom-camss -> x13s_vcam Soft-ISP daemon
service vendor.x13s_cam_isp /vendor/bin/x13s_cam_isp
    class hal
    user root
    group root camera video
    seclabel u:r:shell:s0
    task_profiles CameraServiceCapacity
""",
            "vendor_configs_file",
        )
        print(f"[patch_vendor] Staged X13s OV5675 Soft-ISP daemon ({cam_isp_bin})")

    # ------------------------------------------------------------------
    # 6. ThinkPad X13s fstab, init.x13s.rc, Qualcomm Firmware & User Overlay
    # ------------------------------------------------------------------
    add("etc/fstab.android-desktop", fstab_path.read_bytes(), "vendor_configs_file")
    add("etc/init/init.x13s.rc", init_x13s_rc.read_bytes(), "vendor_configs_file")

    # Add ThinkPad X13s Qualcomm firmware under /vendor/firmware
    extra_new_dirs = set()
    if firmware_dir and firmware_dir.is_dir():
        fw_count = 0
        for fp in sorted(firmware_dir.rglob("*")):
            if fp.is_file():
                rel = "firmware/" + fp.relative_to(firmware_dir).as_posix()
                add(rel, fp.read_bytes(), "firmware_file", 0o644)
                p = Path(rel).parent
                while str(p) not in (".", ""):
                    extra_new_dirs.add(p.as_posix())
                    p = p.parent
                fw_count += 1
        print(f"[patch_vendor] Staged {fw_count} ThinkPad X13s firmware blobs into /vendor/firmware")

    if vendor_overlay_dir and vendor_overlay_dir.is_dir():
        ov_count = 0
        for fp in sorted(vendor_overlay_dir.rglob("*")):
            if fp.is_file():
                rel = fp.relative_to(vendor_overlay_dir).as_posix()
                mode = 0o755 if os.access(fp, os.X_OK) else 0o644
                se = "vendor_file"
                if rel.startswith("etc/"):
                    se = "vendor_configs_file"
                elif rel.startswith("bin/"):
                    se = "vendor_shell_exec"
                elif rel.startswith("lib64/"):
                    se = "same_process_hal_file"
                add(rel, fp.read_bytes(), se, mode)
                p = Path(rel).parent
                while str(p) not in (".", ""):
                    extra_new_dirs.add(p.as_posix())
                    p = p.parent
                ov_count += 1
        print(f"[patch_vendor] Staged {ov_count} custom overlay files from {vendor_overlay_dir}")

    if updater_apk and updater_apk.is_file():
        add("app/GbosUpdater/GbosUpdater.apk", updater_apk.read_bytes(), "vendor_app_file", 0o644)
        extra_new_dirs.add("app")
        extra_new_dirs.add("app/GbosUpdater")
        print(f"[patch_vendor] Staged preinstalled system app -> /vendor/app/GbosUpdater/GbosUpdater.apk ({updater_apk.stat().st_size} bytes)")

    # ------------------------------------------------------------------
    # 7. Build PAX overlay tar with preserved existing directory metadata & SELinux labels
    # ------------------------------------------------------------------
    base_existing_dirs = [
        ".", "apex", "bin", "bin/hw", "etc", "etc/init", "etc/init/hw",
        "etc/permissions", "etc/vintf", "etc/vintf/manifest", "lib64", "lib64/hw",
    ]
    # Check which extra dirs already exist in quartz vendor_a (cache metadata to avoid duplicate dump.erofs calls)
    meta_cache: Dict[str, Dict[str, object]] = {}
    existing_dir_set = set(base_existing_dirs)
    for d in list(extra_new_dirs):
        try:
            meta_cache[d] = erofs_inode_meta(super_path, "/" + d, dump_erofs, v_off)
            existing_dir_set.add(d)
        except Exception:
            pass

    all_new_dirs = sorted((extra_new_dirs | {"lib64/x13s_keymint"}) - existing_dir_set)
    all_existing_dirs = sorted(existing_dir_set, key=lambda s: (0 if s == "." else s.count("/") + 1, s))

    work_dir.mkdir(parents=True, exist_ok=True)
    overlay_tar = work_dir / "x13s_vendor_overlay.tar"
    with tarfile.open(overlay_tar, "w", format=tarfile.PAX_FORMAT) as tf:
        for d in all_existing_dirs:
            m = meta_cache.get(d) or erofs_inode_meta(super_path, "/" if d == "." else "/" + d, dump_erofs, v_off)
            ti = tarfile.TarInfo(d)
            ti.type = tarfile.DIRTYPE
            ti.mode = int(m["mode"]) & 0o7777
            ti.uid = int(m["uid"])
            ti.gid = int(m["gid"])
            ti.mtime = int(m["mtime"])
            if d != ".":
                ti.pax_headers = {
                    "SCHILY.xattr." + k: v.decode() for k, v in m["xattrs"].items()
                }
            tf.addfile(ti)

        for d in all_new_dirs:
            ti = tarfile.TarInfo(d)
            ti.type = tarfile.DIRTYPE
            ti.mode = 0o755
            ti.uid = 0
            ti.gid = 2000
            ti.mtime = 1230768000
            se = "firmware_file" if d.startswith("firmware") else ("vendor_app_file" if d.startswith("app/") or d == "app" else "vendor_file")
            ti.pax_headers = {"SCHILY.xattr.security.selinux": f"u:object_r:{se}:s0"}
            tf.addfile(ti)

        for rel_path, (data, se_type, mode) in sorted(files.items()):
            ti = tarfile.TarInfo(rel_path)
            ti.size = len(data)
            ti.mode = mode
            ti.uid = 0
            ti.gid = 0
            ti.mtime = 1230768000
            ti.pax_headers = {"SCHILY.xattr.security.selinux": f"u:object_r:{se_type}:s0"}
            tf.addfile(ti, io.BytesIO(data))

    # Extract original vendor_a EROFS exact filesystem length from its EROFS superblock
    vendor_out = work_dir / "vendor_a_x13s.erofs"
    with super_path.open("rb") as f:
        f.seek(v_off + 1024)
        sb = f.read(128)
        assert sb[:4] == EROFS_SUPER_MAGIC
        blocks = u32(sb, 36)
        bs = 1 << sb[12]
        erofs_len = blocks * bs
        f.seek(v_off)
        with vendor_out.open("wb") as dst:
            copied = 0
            if hasattr(os, "copy_file_range"):
                sfd, dfd = f.fileno(), dst.fileno()
                try:
                    while copied < erofs_len:
                        n = os.copy_file_range(
                            sfd, dfd, min(1 << 30, erofs_len - copied),
                            offset_src=v_off + copied, offset_dst=copied,
                        )
                        if n == 0:
                            break
                        copied += n
                except OSError:
                    pass
            if copied < erofs_len:
                f.seek(v_off + copied)
                dst.seek(copied)
                rem = erofs_len - copied
                while rem > 0:
                    buf = f.read(min(8 << 20, rem))
                    dst.write(buf)
                    rem -= len(buf)

    print(f"[patch_vendor] Applying incremental EROFS overlay ({len(files)} files)...")
    subprocess.run(
        [
            mkfs_erofs,
            "--incremental=data",
            "--tar=f",
            "-x0",
            "-b4096",
            "-T1230768000",
            "-zlz4hc",
            str(vendor_out),
            str(overlay_tar),
        ],
        check=True,
    )
    fix_erofs_root_and_crc(super_path, v_off, vendor_out)

    print("[patch_vendor] Verifying patched vendor_a EROFS integrity with fsck.erofs...")
    subprocess.run([fsck_erofs, str(vendor_out)], check=True)

    # Readback sanity check on critical patched config files
    for check_path in (
        "build.prop",
        "etc/fstab.android-desktop",
        "etc/init/init.x13s.rc",
    ):
        got = subprocess.check_output([dump_erofs, f"--path=/{check_path}", "--cat", str(vendor_out)])
        assert got == files[check_path][0], f"Readback mismatch for /{check_path}"

    print("[patch_vendor] Relocating patched vendor_a into super.img...")
    reloc = relocate_vendor_in_super(super_path, vendor_out)
    print(f"[patch_vendor] Done: {json.dumps(reloc)}")
    return reloc


def main() -> int:
    ap = argparse.ArgumentParser(description="Patch quartz super.img vendor_a for ThinkPad X13s")
    ap.add_argument("--super", required=True, help="Path to writable raw super.img")
    ap.add_argument("--cuttlefish-dir", required=True, help="Directory with extracted Cuttlefish ARM64 HALs")
    ap.add_argument("--fstab", required=True, help="Path to fstab.x13s")
    ap.add_argument("--init-rc", required=True, help="Path to init.x13s.rc")
    ap.add_argument("--erofs-bin-dir", required=True, help="Directory containing mkfs.erofs, dump.erofs, fsck.erofs")
    ap.add_argument("--work-dir", required=True, help="Temp work directory")
    ap.add_argument("--firmware-dir", default=None, help="Optional decompressed ThinkPad X13s firmware dir")
    ap.add_argument("--vendor-overlay", default=None, help="Optional extra vendor overlay dir")
    ap.add_argument("--fingerprint-hal", default=None, help="Optional X13s Fingerprint AIDL V5 HAL binary")
    ap.add_argument("--face-hal", default=None, help="Optional X13s IR Face Unlock AIDL V4 HAL binary")
    ap.add_argument("--face-ort-so", default=None, help="Optional ARM64 libonnxruntime.so for Face HAL")
    ap.add_argument("--face-yunet", default=None, help="Optional YuNet ONNX model for Face HAL")
    ap.add_argument("--face-sface", default=None, help="Optional SFace ONNX model for Face HAL")
    ap.add_argument("--cam-isp", default=None, help="Optional X13s OV5675 Soft-ISP daemon binary")
    ap.add_argument("--updater-apk", default=None, help="Optional preinstalled GbosUpdater.apk for /vendor/app/GbosUpdater")
    args = ap.parse_args()

    patch_quartz_super(
        super_path=Path(args.super),
        cuttlefish_dir=Path(args.cuttlefish_dir),
        fstab_path=Path(args.fstab),
        init_x13s_rc=Path(args.init_rc),
        erofs_bin_dir=Path(args.erofs_bin_dir),
        work_dir=Path(args.work_dir),
        firmware_dir=Path(args.firmware_dir) if args.firmware_dir else None,
        vendor_overlay_dir=Path(args.vendor_overlay) if args.vendor_overlay else None,
        fingerprint_hal=Path(args.fingerprint_hal) if args.fingerprint_hal else None,
        face_hal=Path(args.face_hal) if args.face_hal else None,
        face_ort_so=Path(args.face_ort_so) if args.face_ort_so else None,
        face_yunet=Path(args.face_yunet) if args.face_yunet else None,
        face_sface=Path(args.face_sface) if args.face_sface else None,
        cam_isp_bin=Path(args.cam_isp) if args.cam_isp else None,
        updater_apk=Path(args.updater_apk) if args.updater_apk else None,
    )
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
