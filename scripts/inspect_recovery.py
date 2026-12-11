#!/usr/bin/env python3
"""
Inspect, fetch metadata for, and extract partitions from Googlebook OS
(Aluminium / Android Desktop) recovery images.

Uses only the Python 3 standard library so it works out of the box on any
Linux host without requiring sgdisk or Android unpack_bootimg.
"""

from __future__ import annotations

import argparse
import hashlib
import json
import os
import struct
import sys
import urllib.request
import zipfile
from pathlib import Path
from typing import Dict, List, Optional

RECOVERY_MANIFEST_URL = (
    "https://dl.google.com/dl/edgedl/device/recovery/production_recovery.json"
)
SECTOR_SIZE = 512
GPT_HEADER_MAGIC = b"EFI PART"
ANDROID_BOOT_MAGIC = b"ANDROID!"
VENDOR_BOOT_MAGIC = b"VNDRBOOT"
SPARSE_MAGIC = 0xED26FF3A


def fetch_manifest(url: str = RECOVERY_MANIFEST_URL) -> list:
    req = urllib.request.Request(url, headers={"User-Agent": "gbos-x13s/2.0"})
    with urllib.request.urlopen(req, timeout=30) as resp:
        data = json.loads(resp.read().decode("utf-8"))
    if isinstance(data, list):
        return data
    if isinstance(data, dict):
        for key in ("devices", "builds", "recoveries", "images"):
            if isinstance(data.get(key), list):
                return data[key]
    raise ValueError(f"Unexpected manifest structure from {url}")


def find_board_entries(manifest: list, board: Optional[str] = None) -> list:
    if not board:
        return manifest
    target = board.lower()
    matches = []
    for entry in manifest:
        fields = [
            str(entry.get(k, "")).lower()
            for k in ("device", "board", "codename", "model", "name", "file")
        ]
        url = str(entry.get("url", "")).lower()
        if any(target == f or target in f for f in fields) or f"/{target}-" in url:
            matches.append(entry)
    return matches


def cmd_manifest(args: argparse.Namespace) -> int:
    manifest = fetch_manifest(args.manifest_url)
    entries = find_board_entries(manifest, args.board)
    if args.json:
        print(json.dumps(entries, indent=2))
        return 0
    if not entries:
        print(f"No entries matching board '{args.board}' found.", file=sys.stderr)
        return 1
    for entry in entries:
        device = entry.get("device") or entry.get("board") or entry.get("codename") or "?"
        model = entry.get("model") or entry.get("name") or "?"
        build = entry.get("buildidentifier") or entry.get("version") or "?"
        url = entry.get("url") or "?"
        md5 = entry.get("md5") or entry.get("sha256") or "?"
        size = entry.get("filesize") or "?"
        print(f"device={device}\tmodel={model}\tbuild={build}\tsize={size}\tmd5={md5}\turl={url}")
    return 0


def format_guid(b: bytes) -> str:
    d1, d2, d3 = struct.unpack("<IHH", b[0:8])
    d4 = b[8:10].hex()
    d5 = b[10:16].hex()
    return f"{d1:08x}-{d2:04x}-{d3:04x}-{d4}-{d5}"


def parse_gpt(image_path: Path) -> List[Dict[str, object]]:
    """Parse primary GPT table from a raw disk image (.bin/.raw/.img)."""
    with image_path.open("rb") as f:
        f.seek(SECTOR_SIZE)
        header = f.read(92)
        if len(header) < 92 or header[0:8] != GPT_HEADER_MAGIC:
            raise ValueError(
                f"{image_path}: No valid GPT header at LBA 1 (got {header[0:8]!r})"
            )
        (
            _sig,
            _rev,
            _hdr_size,
            _hdr_crc,
            _res,
            _cur_lba,
            _bak_lba,
            _first_usable,
            _last_usable,
            _disk_guid,
            part_entry_lba,
            num_entries,
            entry_size,
            _entries_crc,
        ) = struct.unpack("<8sIIIIQQQQ16sQIII", header)

        f.seek(part_entry_lba * SECTOR_SIZE)
        raw_entries = f.read(num_entries * entry_size)

    partitions: List[Dict[str, object]] = []
    for idx in range(num_entries):
        off = idx * entry_size
        entry = raw_entries[off : off + entry_size]
        if len(entry) < 128:
            break
        type_guid = entry[0:16]
        if type_guid == b"\x00" * 16:
            continue
        unique_guid = entry[16:32]
        first_lba, last_lba, attrs = struct.unpack("<QQQ", entry[32:56])
        raw_name = entry[56:128]
        name = raw_name.decode("utf-16le", errors="replace").split("\x00", 1)[0]
        size_bytes = (last_lba - first_lba + 1) * SECTOR_SIZE
        partitions.append(
            {
                "index": idx + 1,
                "name": name,
                "first_lba": first_lba,
                "last_lba": last_lba,
                "offset_bytes": first_lba * SECTOR_SIZE,
                "size_bytes": size_bytes,
                "attributes": attrs,
                "type_guid": format_guid(type_guid),
                "unique_guid": format_guid(unique_guid),
            }
        )
    return partitions


def is_android_sparse(path: Path) -> bool:
    with path.open("rb") as f:
        hdr = f.read(4)
    if len(hdr) < 4:
        return False
    return struct.unpack("<I", hdr)[0] == SPARSE_MAGIC


def _align(val: int, ps: int) -> int:
    return ((val + ps - 1) // ps) * ps


def inspect_boot_header(path: Path) -> Dict[str, object]:
    """Inspect Android boot.img, init_boot.img, or vendor_boot.img headers (v3/v4)."""
    data = path.read_bytes()
    if data[:8] == ANDROID_BOOT_MAGIC:
        kernel_size, ramdisk_size, os_ver, hdr_size = struct.unpack("<IIII", data[8:24])
        hdr_ver = struct.unpack("<I", data[40:44])[0]
        cmdline = data[44 : 44 + 1536].split(b"\x00", 1)[0].decode("utf-8", errors="replace")
        os_patch = os_ver & 0x7FF
        os_v = os_ver >> 11
        major = (os_v >> 14) & 0x7F
        minor = (os_v >> 7) & 0x7F
        patch = os_v & 0x7F
        return {
            "type": "android_boot",
            "header_version": hdr_ver,
            "header_size": hdr_size,
            "kernel_size": kernel_size,
            "ramdisk_size": ramdisk_size,
            "os_version": f"{major}.{minor}.{patch}",
            "patch_level_raw": os_patch,
            "cmdline": cmdline,
        }
    if data[:8] == VENDOR_BOOT_MAGIC:
        # Exact Android vendor_boot_img_hdr_v4 layout:
        #   0..8     magic ("VNDRBOOT")
        #   8..28    header_version, page_size, kernel_addr, ramdisk_addr, vendor_ramdisk_size
        #   28..2076 cmdline[2048]
        #   2076..2080 tags_addr (u32)
        #   2080..2096 name[16]
        #   2096..2104 header_size (u32), dtb_size (u32)
        #   2104..2112 dtb_addr (u64)
        #   2112..2128 vendor_ramdisk_table_size, entry_num, entry_size, bootconfig_size (4x u32)
        hdr_ver, page_size, _ka, _ra, vendor_ramdisk_size = struct.unpack("<IIIII", data[8:28])
        cmdline = data[28:2076].split(b"\x00", 1)[0].decode("utf-8", errors="replace")
        name = data[2080:2096].split(b"\x00", 1)[0].decode("utf-8", errors="replace")
        hdr_size, dtb_size = struct.unpack("<II", data[2096:2104])
        info: Dict[str, object] = {
            "type": "vendor_boot",
            "header_version": hdr_ver,
            "page_size": page_size,
            "header_size": hdr_size,
            "vendor_ramdisk_size": vendor_ramdisk_size,
            "dtb_size": dtb_size,
            "name": name,
            "cmdline": cmdline,
        }
        if hdr_ver >= 4 and len(data) >= 2128:
            vr_table_size, vr_entry_num, vr_entry_size, bootconfig_size = struct.unpack(
                "<IIII", data[2112:2128]
            )
            info["vendor_ramdisk_table_entries"] = vr_entry_num
            info["bootconfig_size"] = bootconfig_size
            start = _align(hdr_size, page_size)
            table_off = start + _align(vendor_ramdisk_size, page_size) + _align(dtb_size, page_size)
            fragments = []
            for j in range(vr_entry_num):
                e = data[table_off + j * vr_entry_size : table_off + (j + 1) * vr_entry_size]
                if len(e) < 44:
                    break
                fsize, foff, fkind = struct.unpack_from("<III", e, 0)
                fname = e[12:44].split(b"\x00", 1)[0].decode("utf-8", errors="replace") or "platform"
                fragments.append({"index": j, "name": fname, "kind": fkind, "size": fsize})
            info["fragments"] = fragments
            bc_off = table_off + _align(vr_table_size, page_size)
            if bootconfig_size > 0 and bc_off + bootconfig_size <= len(data):
                info["bootconfig"] = (
                    data[bc_off : bc_off + bootconfig_size]
                    .split(b"\x00", 1)[0]
                    .decode("utf-8", errors="replace")
                )
        return info
    return {"type": "unknown", "magic": data[:16].hex()}


def unpack_boot_ramdisk(
    path: Path, out_dir: Path, normal_only: bool = True
) -> Dict[str, object]:
    """
    Extract kernel, ramdisk(s), and bootconfig from boot_a, init_boot_a, or vendor_boot_a.
    For vendor_boot v4, when normal_only=True, extracts only non-recovery ramdisk fragments
    (kind != 2, e.g. kind 1 = platform, kind 3 = dlkm) so the device boots normal Android.
    """
    out_dir.mkdir(parents=True, exist_ok=True)
    data = path.read_bytes()
    outputs: Dict[str, object] = {}

    if data[:8] == ANDROID_BOOT_MAGIC:
        page_size = 4096
        kernel_size, ramdisk_size, _os_ver, hdr_size = struct.unpack("<IIII", data[8:24])
        off = _align(hdr_size, page_size)
        if kernel_size > 0:
            kpath = out_dir / "stock_kernel"
            kpath.write_bytes(data[off : off + kernel_size])
            outputs["kernel"] = str(kpath)
        off += _align(kernel_size, page_size)
        if ramdisk_size > 0:
            rpath = out_dir / "boot_ramdisk.bin"
            rpath.write_bytes(data[off : off + ramdisk_size])
            outputs["ramdisk"] = str(rpath)
        return outputs

    if data[:8] == VENDOR_BOOT_MAGIC:
        hdr_ver, page_size, _ka, _ra, vendor_ramdisk_size = struct.unpack("<IIIII", data[8:28])
        hdr_size, dtb_size = struct.unpack("<II", data[2096:2104])
        start = _align(hdr_size, page_size)
        if hdr_ver >= 4 and len(data) >= 2128:
            vr_table_size, vr_entry_num, vr_entry_size, bootconfig_size = struct.unpack(
                "<IIII", data[2112:2128]
            )
            table_off = start + _align(vendor_ramdisk_size, page_size) + _align(dtb_size, page_size)
            ramdisks = []
            for j in range(vr_entry_num):
                e = data[table_off + j * vr_entry_size : table_off + (j + 1) * vr_entry_size]
                fsize, foff, fkind = struct.unpack_from("<III", e, 0)
                fname = e[12:44].split(b"\x00", 1)[0].decode("utf-8", errors="replace") or "platform"
                if normal_only and fkind == 2:  # VENDOR_RAMDISK_TYPE_RECOVERY
                    continue
                if fsize > 0:
                    rpath = out_dir / f"vendor_ramdisk_{j}_{fname}.bin"
                    rpath.write_bytes(data[start + foff : start + foff + fsize])
                    ramdisks.append(str(rpath))
            if not ramdisks and vendor_ramdisk_size > 0:
                rpath = out_dir / "vendor_ramdisk.bin"
                rpath.write_bytes(data[start : start + vendor_ramdisk_size])
                ramdisks.append(str(rpath))
            outputs["vendor_ramdisks"] = ramdisks
            bc_off = table_off + _align(vr_table_size, page_size)
            if bootconfig_size > 0 and bc_off + bootconfig_size <= len(data):
                bpath = out_dir / "vendor_bootconfig.txt"
                bpath.write_bytes(data[bc_off : bc_off + bootconfig_size])
                outputs["bootconfig"] = str(bpath)
        elif vendor_ramdisk_size > 0:
            rpath = out_dir / "vendor_ramdisk.bin"
            rpath.write_bytes(data[start : start + vendor_ramdisk_size])
            outputs["vendor_ramdisks"] = [str(rpath)]
        return outputs

    raise ValueError(f"{path}: unrecognized Android boot image magic")


def extract_partition(
    image_path: Path, part: Dict[str, object], dest_path: Path, chunk_size: int = 16 * 1024 * 1024
) -> None:
    offset = int(part["offset_bytes"])
    remaining = int(part["size_bytes"])
    dest_path.parent.mkdir(parents=True, exist_ok=True)
    with image_path.open("rb") as src, dest_path.open("wb") as dst:
        src.seek(offset)
        while remaining > 0:
            buf = src.read(min(chunk_size, remaining))
            if not buf:
                break
            dst.write(buf)
            remaining -= len(buf)


def find_image_in_zip(zip_path: Path) -> str:
    with zipfile.ZipFile(zip_path, "r") as zf:
        candidates = [
            info
            for info in zf.infolist()
            if not info.is_dir() and info.filename.endswith((".bin", ".img", ".raw"))
        ]
        if not candidates:
            names = [i.filename for i in zf.infolist()]
            raise ValueError(f"No .bin/.img/.raw disk image found in {zip_path}. Contents: {names}")
        candidates.sort(key=lambda i: i.file_size, reverse=True)
        return candidates[0].filename


def cmd_inspect(args: argparse.Namespace) -> int:
    target = Path(args.image)
    if target.suffix == ".zip":
        with zipfile.ZipFile(target, "r") as zf:
            print(f"ZIP archive: {target}")
            for info in zf.infolist():
                print(f"  {info.file_size:>14d}  {info.filename}")
        return 0

    parts = parse_gpt(target)
    if args.json:
        print(json.dumps(parts, indent=2))
        return 0

    print(f"GPT Partitions in {target} ({len(parts)} entries):")
    print(f"{'#':>3}  {'Name':<26} {'Start LBA':>12} {'End LBA':>12} {'Size (MiB)':>12}  Type GUID")
    for p in parts:
        mib = int(p["size_bytes"]) / (1024 * 1024)
        print(
            f"{p['index']:>3}  {p['name']:<26} {p['first_lba']:>12} "
            f"{p['last_lba']:>12} {mib:>12.2f}  {p['type_guid']}"
        )
    return 0


def cmd_extract(args: argparse.Namespace) -> int:
    image_path = Path(args.image)
    out_dir = Path(args.out_dir)
    out_dir.mkdir(parents=True, exist_ok=True)
    parts = parse_gpt(image_path)
    wanted = set(args.partitions) if args.partitions else {
        "boot_a",
        "init_boot_a",
        "vendor_boot_a",
        "vbmeta_a",
        "super",
    }
    extracted = []
    for p in parts:
        name = str(p["name"])
        if name in wanted:
            dest = out_dir / f"{name}.img"
            if args.reuse and dest.exists() and dest.stat().st_size == int(p["size_bytes"]):
                print(f"Reusing existing {dest}", file=sys.stderr)
            else:
                print(
                    f"Extracting {name} ({int(p['size_bytes']) / (1024*1024):.1f} MiB) -> {dest}",
                    file=sys.stderr,
                )
                extract_partition(image_path, p, dest)
            extracted.append((name, dest))

    if not extracted:
        available = [str(p["name"]) for p in parts]
        print(
            f"None of requested partitions {sorted(wanted)} found. Available: {available}",
            file=sys.stderr,
        )
        return 1

    for name, dest in extracted:
        if "boot" in name:
            info = inspect_boot_header(dest)
            print(f"  [{name}] {json.dumps(info)}", file=sys.stderr)
        elif name == "super":
            print(
                f"  [super] sparse={is_android_sparse(dest)} size={dest.stat().st_size}",
                file=sys.stderr,
            )
    return 0


def cmd_unpack_boot(args: argparse.Namespace) -> int:
    path = Path(args.boot_img)
    info = inspect_boot_header(path)
    print(json.dumps(info, indent=2))
    if args.out_dir:
        outputs = unpack_boot_ramdisk(path, Path(args.out_dir), normal_only=not args.include_recovery)
        print(json.dumps({"extracted": outputs}, indent=2))
    return 0


def cmd_zip_find(args: argparse.Namespace) -> int:
    print(find_image_in_zip(Path(args.zip_file)))
    return 0


def cmd_md5(args: argparse.Namespace) -> int:
    h = hashlib.md5()
    with Path(args.file).open("rb") as f:
        while True:
            chunk = f.read(8 * 1024 * 1024)
            if not chunk:
                break
            h.update(chunk)
    print(h.hexdigest())
    return 0


def main() -> int:
    parser = argparse.ArgumentParser(description="Googlebook OS recovery image helper")
    sub = parser.add_subparsers(dest="cmd", required=True)

    p_man = sub.add_parser("manifest", help="Fetch and filter Googlebook recovery manifest")
    p_man.add_argument("--board", default=None, help="Filter by board codename (e.g. quartz, mica)")
    p_man.add_argument("--manifest-url", default=RECOVERY_MANIFEST_URL)
    p_man.add_argument("--json", action="store_true")
    p_man.set_defaults(func=cmd_manifest)

    p_ins = sub.add_parser("inspect", help="Inspect GPT partitions in a recovery .bin or .zip")
    p_ins.add_argument("image")
    p_ins.add_argument("--json", action="store_true")
    p_ins.set_defaults(func=cmd_inspect)

    p_ext = sub.add_parser("extract", help="Extract GPT partitions from a recovery .bin")
    p_ext.add_argument("image")
    p_ext.add_argument("--out-dir", required=True)
    p_ext.add_argument("--partitions", nargs="*", help="Partition names to extract")
    p_ext.add_argument("--reuse", action="store_true", help="Reuse existing extracted file if size matches")
    p_ext.set_defaults(func=cmd_extract)

    p_boot = sub.add_parser("unpack-boot", help="Inspect/unpack boot_a, init_boot_a, or vendor_boot_a")
    p_boot.add_argument("boot_img")
    p_boot.add_argument("--out-dir", default=None)
    p_boot.add_argument("--include-recovery", action="store_true")
    p_boot.set_defaults(func=cmd_unpack_boot)

    p_zip = sub.add_parser("zip-find", help="Find the largest .bin/.img inside recovery.zip")
    p_zip.add_argument("zip_file")
    p_zip.set_defaults(func=cmd_zip_find)

    p_md5 = sub.add_parser("md5", help="Compute MD5 checksum of a file")
    p_md5.add_argument("file")
    p_md5.set_defaults(func=cmd_md5)

    args = parser.parse_args()
    return args.func(args)


if __name__ == "__main__":
    raise SystemExit(main())
