#!/usr/bin/env python3
"""
Selectively fetch Qualcomm QNN HTP V68 (Hexagon v68 / SC8280XP / SM8350)
runtime libraries from the public Qualcomm AI Runtime (QAIRT) Community SDK
using HTTP Range requests (avoids downloading the full ~2.3 GB archive).
"""

import argparse
import io
import os
import pathlib
import sys
import urllib.request
import zipfile

DEFAULT_QAIRT_URLS = [
    (
        "2.47.0.260601",
        "https://softwarecenter.qualcomm.com/api/download/software/sdks/Qualcomm_AI_Runtime_Community/All/2.47.0.260601/v2.47.0.260601.zip",
    ),
    (
        "2.40.0.251030",
        "https://softwarecenter.qualcomm.com/api/download/software/sdks/Qualcomm_AI_Runtime_Community/All/2.40.0.251030/v2.40.0.251030.zip",
    ),
]

WANTED_PATTERNS = [
    ("lib/aarch64-android/libQnnHtp.so", "libQnnHtp.so"),
    ("lib/aarch64-android/libQnnHtpPrepare.so", "libQnnHtpPrepare.so"),
    ("lib/aarch64-android/libQnnSystem.so", "libQnnSystem.so"),
    ("lib/aarch64-android/libQnnHtpV68Stub.so", "libQnnHtpV68Stub.so"),
    ("lib/hexagon-v68/unsigned/libQnnHtpV68Skel.so", "libQnnHtpV68Skel.so"),
    ("lib/hexagon-v68/unsigned/libQnnHtpV68.so", "libQnnHtpV68.so"),
    ("bin/aarch64-android/qnn-net-run", "qnn-net-run"),
    ("LICENSE.pdf", "QAIRT_LICENSE.pdf"),
]


class HTTPRangeFile(io.RawIOBase):
    """Read-only seekable file backed by HTTP Range requests."""

    def __init__(self, url: str):
        self._orig_url = url
        self._pos = 0
        self._size = 0
        self._url = url
        # Resolve redirects and obtain total size via a 1-byte Range GET
        req = urllib.request.Request(url, headers={"Range": "bytes=0-0"})
        with urllib.request.urlopen(req, timeout=30) as resp:
            self._url = resp.geturl()
            cr = resp.headers.get("Content-Range", "")
            if "/" not in cr:
                raise RuntimeError(f"Server did not return Content-Range for {url}: {cr!r}")
            self._size = int(cr.rsplit("/", 1)[1])
            resp.read()

    def readable(self) -> bool:
        return True

    def seekable(self) -> bool:
        return True

    def seek(self, offset: int, whence: int = io.SEEK_SET) -> int:
        if whence == io.SEEK_SET:
            self._pos = offset
        elif whence == io.SEEK_CUR:
            self._pos += offset
        elif whence == io.SEEK_END:
            self._pos = self._size + offset
        else:
            raise ValueError(f"Invalid whence: {whence}")
        if self._pos < 0:
            self._pos = 0
        return self._pos

    def tell(self) -> int:
        return self._pos

    def read(self, size: int = -1) -> bytes:
        if self._pos >= self._size:
            return b""
        if size is None or size < 0:
            end = self._size - 1
        else:
            end = min(self._size - 1, self._pos + size - 1)
        if end < self._pos:
            return b""
        req = urllib.request.Request(
            self._url, headers={"Range": f"bytes={self._pos}-{end}"}
        )
        with urllib.request.urlopen(req, timeout=120) as resp:
            data = resp.read()
        self._pos += len(data)
        return data

    def readinto(self, b) -> int:
        data = self.read(len(b))
        n = len(data)
        b[:n] = data
        return n


def fetch_from_url(version: str, url: str, out_dir: pathlib.Path) -> bool:
    print(f"[fetch_qnn_v68] Inspecting QAIRT {version} central directory via HTTP Range...")
    rf = HTTPRangeFile(url)
    bf = io.BufferedReader(rf, buffer_size=256 * 1024)
    with zipfile.ZipFile(bf, "r") as zf:
        names = zf.namelist()
        # Verify hexagon-v68 skel exists in this version
        has_v68_skel = any(n.endswith("lib/hexagon-v68/unsigned/libQnnHtpV68Skel.so") for n in names)
        has_v68_stub = any(n.endswith("lib/aarch64-android/libQnnHtpV68Stub.so") for n in names)
        if not (has_v68_skel and has_v68_stub):
            print(f"[fetch_qnn_v68] QAIRT {version} missing v68 stub/skel (stub={has_v68_stub}, skel={has_v68_skel}); skipping.")
            return False

        out_dir.mkdir(parents=True, exist_ok=True)
        extracted = []
        for suffix, dest_name in WANTED_PATTERNS:
            matches = [n for n in names if n.endswith("/" + suffix) or n == suffix]
            if not matches:
                continue
            member = matches[0]
            info = zf.getinfo(member)
            dest = out_dir / dest_name
            print(f"  Extracting {member} ({info.compress_size / 1048576:.1f} MiB compressed) -> {dest_name}")
            with zf.open(member, "r") as src, open(dest, "wb") as dst:
                while True:
                    chunk = src.read(1024 * 1024)
                    if not chunk:
                        break
                    dst.write(chunk)
            if dest_name == "qnn-net-run":
                os.chmod(dest, 0o755)
            else:
                os.chmod(dest, 0o644)
            extracted.append(dest_name)

        (out_dir / "QAIRT_VERSION").write_text(f"{version}\n")
        print(f"[fetch_qnn_v68] Successfully extracted {len(extracted)} files from QAIRT {version} into {out_dir}")
        return True


def main() -> int:
    ap = argparse.ArgumentParser()
    ap.add_argument("--out-dir", required=True, help="Output directory for QNN HTP V68 libraries")
    ap.add_argument("--url", default="", help="Optional explicit QAIRT zip URL")
    ap.add_argument("--version", default="custom", help="Version label when --url is given")
    args = ap.parse_args()

    out_dir = pathlib.Path(args.out_dir)
    required = [
        "libQnnHtp.so",
        "libQnnHtpPrepare.so",
        "libQnnSystem.so",
        "libQnnHtpV68Stub.so",
        "libQnnHtpV68Skel.so",
    ]
    if all((out_dir / f).is_file() for f in required):
        print(f"[fetch_qnn_v68] Cached QNN HTP V68 libraries already present in {out_dir}")
        return 0

    candidates = [(args.version, args.url)] if args.url else DEFAULT_QAIRT_URLS
    for ver, url in candidates:
        try:
            if fetch_from_url(ver, url, out_dir):
                return 0
        except Exception as e:
            print(f"[fetch_qnn_v68] Failed for QAIRT {ver}: {e}", file=sys.stderr)

    print("[fetch_qnn_v68] ERROR: Could not fetch QNN HTP V68 libraries from any QAIRT URL.", file=sys.stderr)
    return 1


if __name__ == "__main__":
    raise SystemExit(main())
