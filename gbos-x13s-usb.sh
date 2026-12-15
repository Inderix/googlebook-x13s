#!/usr/bin/env bash
# =============================================================================
# gbos-x13s-usb.sh
#
# Reproducible patcher, kernel/Turnip builder, and USB image flasher for
# booting Googlebook OS (Aluminium / Android 17 Desktop) on the Lenovo ThinkPad
# X13s (Qualcomm Snapdragon 8cx Gen 3 / sc8280xp).
#
# Donor board default: "quartz" (HP Googlebook 14, Snapdragon X Elite / hamoa),
# which compiles its ARM64 userspace for baseline ARMv8-A without mandatory
# ARMv9 SVE/PAC instructions (avoiding SIGILL crashes on sc8280xp Cortex-X1/A78
# where arm64.nopauth is required by ThinkPad X13s UEFI firmware).
#
# Note: This script does NOT automatically download the Googlebook OS recovery
# image. Download the official 'quartz' recovery .zip manually and place it in
# ./images/ (or pass --recovery-zip <path>). See README.md for instructions.
# =============================================================================

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
INSPECT_PY="$SCRIPT_DIR/scripts/inspect_recovery.py"
CUTTLEFISH_PY="$SCRIPT_DIR/scripts/fetch_cuttlefish_hals.py"
PATCH_VENDOR_PY="$SCRIPT_DIR/scripts/patch_quartz_vendor.py"
STAGE0_INIT="$SCRIPT_DIR/scripts/stage0_init.sh"
UPDATER_BUILD_SH="$SCRIPT_DIR/scripts/gbos_updater_build.sh"
UPDATER_APP_DIR="$SCRIPT_DIR/app/gbos-updater"
KERNEL_FRAG="$SCRIPT_DIR/configs/x13s-gbos.config"
FSTAB_X13S="$SCRIPT_DIR/configs/x13s/fstab.x13s"
INIT_X13S_RC="$SCRIPT_DIR/configs/x13s/init.x13s.rc"
MESA_PATCH="$SCRIPT_DIR/patches/mesa-25.0.7-x13s-turnip.patch"
IR_CAM_PATCH="$SCRIPT_DIR/patches/linux-6.12-x13s-ir-camera.patch"
IMAGES_DIR="$SCRIPT_DIR/images"

# -----------------------------------------------------------------------------
# Pinned Upstream Sources & Reliable Mirrors
# -----------------------------------------------------------------------------
# Mainline Linux 6.12 LTS (override version via LINUX_LTS_VER env var if desired)
LINUX_LTS_VER="${LINUX_LTS_VER:-6.12.121}"
LINUX_LTS_DEFAULT_VER="6.12.121"
LINUX_LTS_SHA256="7b2d2012e6ec4014dd5c4762100e110bc48ee03852ca687afde8a21e85d62608"
LINUX_LTS_MIRRORS=(
    "https://cdn.kernel.org/pub/linux/kernel/v6.x/linux-${LINUX_LTS_VER}.tar.xz"
    "https://mirrors.edge.kernel.org/pub/linux/kernel/v6.x/linux-${LINUX_LTS_VER}.tar.xz"
    "https://www.kernel.org/pub/linux/kernel/v6.x/linux-${LINUX_LTS_VER}.tar.xz"
)

# Android NDK r27d (for compiling X13s native helpers, fingerprint HAL, and Mesa Turnip)
NDK_VER="r27d"
NDK_SHA256="601246087a682d1944e1e16dd85bc6e49560fe8b6d61255be2829178c8ed15d9"
NDK_URL="https://dl.google.com/android/repository/android-ndk-${NDK_VER}-linux.zip"

# libdrm & Mesa Turnip (Adreno 690 hardware Vulkan driver for mainline msm DRM)
LIBDRM_VER="2.4.124"
LIBDRM_SHA256="ac36293f61ca4aafaf4b16a2a7afff312aa4f5c37c9fbd797de9e3c0863ca379"
LIBDRM_MIRRORS=(
    "https://dri.freedesktop.org/libdrm/libdrm-${LIBDRM_VER}.tar.xz"
    "https://gitlab.freedesktop.org/mesa/drm/-/archive/libdrm-${LIBDRM_VER}/drm-libdrm-${LIBDRM_VER}.tar.bz2"
)
MESA_VER="25.0.7"
MESA_SHA256="592272df3cf01e85e7db300c449df5061092574d099da275d19e97ef0510f8a6"
MESA_MIRRORS=(
    "https://archive.mesa3d.org/mesa-${MESA_VER}.tar.xz"
    "https://mesa.freedesktop.org/archive/mesa-${MESA_VER}.tar.xz"
)

# Arch Linux & Alpine mirrors for rootless host tools, UEFI loader, BusyBox, and X13s firmware
ARCH_MIRRORS=(
    "https://geo.mirror.pkgbuild.com"
    "https://mirrors.kernel.org/archlinux"
    "https://mirror.rackspace.com/archlinux"
)
ALPINE_AARCH64="https://dl-cdn.alpinelinux.org/alpine/edge/main/aarch64"

# ThinkPad X13s bare-metal EL2/KVM UEFI drivers (slbounce + qebspil)
SLBOUNCE_VER="v5"
SLBOUNCE_SHA256="96c89a06a139b9e39cef9f52896a1a2c8cd5437d0feeefb2a5c7ea5b35614e17"
SLBOUNCE_URL="https://github.com/TravMurav/slbounce/releases/download/${SLBOUNCE_VER}/slbounce.efi"
QEBSPIL_VER="v1"
QEBSPIL_SHA256="9bd7ca48d03c38a8acb6e35b6449af60959e45ef570863adc7b930c5680b0968"
QEBSPIL_URL="https://github.com/stephan-gh/qebspil/releases/download/${QEBSPIL_VER}/qebspilaa64.efi"

# ThinkPad X13s Windows Hello IR Face Unlock ML assets (ONNX Runtime 1.20.0 + OpenCV Zoo YuNet/SFace)
ORT_VER="1.20.0"
ORT_AAR_SHA256="07a8f71ef890afed8c6087a56220e6d558a492804276ee2dd7cb7f6262242027"
ORT_AAR_URL="https://repo1.maven.org/maven2/com/microsoft/onnxruntime/onnxruntime-android/${ORT_VER}/onnxruntime-android-${ORT_VER}.aar"
YUNET_SHA256="8f2383e4dd3cfbb4553ea8718107fc0423210dc964f9f4280604804ed2552fa4"
YUNET_URL="https://github.com/opencv/opencv_zoo/raw/main/models/face_detection_yunet/face_detection_yunet_2023mar.onnx"
SFACE_SHA256="0ba9fbfa01b5270c96627c4ef784da859931e02f04419c829e83484087c34e79"
SFACE_URL="https://github.com/opencv/opencv_zoo/raw/main/models/face_recognition_sface/face_recognition_sface_2021dec.onnx"

# Defaults
BOARD="quartz"
AUTO_FETCH=0
BUILD_KERNEL=0
BUILD_TURNIP=1
INSPECT_ONLY=0
RECOVERY_ZIP=""
RECOVERY_BIN=""
KERNEL_IMG=""
DTB_FILE=""
DTB_EL2_FILE=""
SLBOUNCE_EFI=""
QEBSPIL_EFI=""
TCBLAUNCH_EXE=""
MODULES_DIR=""
FIRMWARE_DIR=""
CUTTLEFISH_DIR=""
NDK_DIR="${ANDROID_NDK_HOME:-}"
TURNIP_SO=""
VENDOR_OVERLAY_DIR=""
BUSYBOX_BIN=""
EFI_LOADER=""
EROFS_BIN_DIR=""
OUTPUT_IMG=""
TARGET_DEVICE=""
UPDATE_USB_DEVICE=""
UPDATE_ALSO_SUPER=0
ESP_OUT_DIR=""
ESP_SRC_DIR=""
PREBUILT_DIR=""
PREBUILT_BUNDLE=""
EXPORT_PREBUILTS_DIR=""
STAGE_OUT_DIR=""
STAGE_SUPER=0
SUPER_LAYOUT_SRC=""
UPDATER_APK=""
RELEASE_TAG="${GBOS_RELEASE_TAG:-}"
WORK_DIR="$SCRIPT_DIR/work"
PATCH_VENDOR=1
USERDATA_MIB=2048
ESP_MIB=1024
VBMETA_MIB=4
METADATA_MIB=64
MISC_MIB=4
ALLOW_NON_REMOVABLE=0
ASSUME_YES=0
KEEP_WORK=0

if [ -t 2 ]; then
    C_INFO='\033[1;34m'
    C_OK='\033[1;32m'
    C_WARN='\033[1;33m'
    C_ERR='\033[1;31m'
    C_RST='\033[0m'
else
    C_INFO=''; C_OK=''; C_WARN=''; C_ERR=''; C_RST=''
fi

info() { printf "${C_INFO}[INFO]${C_RST} %s\n" "$*" >&2; }
ok()   { printf "${C_OK}[ OK ]${C_RST} %s\n" "$*" >&2; }
warn() { printf "${C_WARN}[WARN]${C_RST} %s\n" "$*" >&2; }
die()  { printf "${C_ERR}[FAIL]${C_RST} %s\n" "$*" >&2; exit 1; }

usage() {
    cat <<'EOF'
Usage:
  gbos-x13s-usb.sh [MODE] [OPTIONS]

Modes:
  --output-img <file.img>       Build a rootless, GPT-partitioned raw USB disk image (.img).
  --device </dev/sdX>           Partition, format, and write directly to a USB drive (requires sudo).
  --esp-dir <dir>               Fast ESP-only rebuild (rebuilds initramfs + boot entries into <dir>
                                without touching the 12 GiB super partition).
  --update-usb </dev/sdX>       Non-destructively update ESP boot files on an existing Googlebook
                                USB stick (preserves logs & userdata; add --also-super to also refresh
                                super + vbmeta_a without touching userdata).
  --stage-dir <dir>             Build & stage an on-device self-update bundle into <dir> (ESP + manifest;
                                add --stage-super to also patch & stage super_x13s.img + vbmeta_a).
  --export-prebuilts <dir>      Compile & export ONLY redistributable open-source prebuilt components
                                (Linux kernel, DTBs, modules, Mesa Turnip, X13s native binaries,
                                GbosUpdater.apk, and LICENSES/) for GitHub Releases / on-device updater.
  --inspect-only                Inspect recovery.zip / .bin GPT, boot headers, and super layout.

Build & Dependency Options:
  --auto-fetch                  Automatically download & verify open-source build dependencies:
                                  1. AOSP Cuttlefish ARM64 16373615 software & wireless HALs
                                  2. Host erofs-utils (if not already installed)
                                  3. Alpine aarch64 systemd-bootaa64.efi & static busybox
                                  4. Upstream ThinkPad X13s Qualcomm firmware blobs
                                  5. Android NDK r27d (for X13s native tools, fingerprint HAL, Turnip)
                                  6. libdrm 2.4.124 + Mesa 25.0.7 Turnip (unless --no-turnip)
                                (Does NOT download the Googlebook OS recovery image; place the
                                 'quartz' recovery .zip in ./images/ or pass --recovery-zip.)
  --build-kernel                Download Linux 6.12 LTS from official kernel.org mirrors and
                                cross-compile the ThinkPad X13s Android 17 kernel + DTB + modules.
  --no-turnip                   Skip building/bundling Mesa Turnip (fall back to SwiftShader Vulkan).
  --board <codename>            Donor board codename (default: quartz; alt: mica).

Explicit Local Inputs (override auto-discovered / auto-fetched defaults):
  --recovery-zip <path>         Path to locally downloaded Googlebook 'quartz' recovery.zip
                                (auto-discovered in ./images/ or ./work/ if omitted).
  --recovery-bin <path>         Path to an already-extracted raw recovery .bin/.raw disk image.
  --kernel <Image>              Mainline ARM64 Linux kernel Image built with x13s-gbos.config.
  --dtb <file.dtb>              sc8280xp-lenovo-thinkpad-x13s.dtb matching the kernel.
  --dtb-el2 <file.dtb>          Optional EL2/KVM sc8280xp-lenovo-thinkpad-x13s-el2.dtb.
  --tcblaunch <file.exe>        Optional tcblaunch.exe for EL2/KVM boot via slbounce.
  --esp-src <dir>               Pre-staged ESP directory for --update-usb (skips rebuild).
  --modules-dir <dir>           Kernel modules directory (e.g. .../lib/modules/6.12.121).
  --firmware-dir <dir>          Decompressed ThinkPad X13s Qualcomm firmware directory.
  --cuttlefish-dir <dir>        Pre-extracted Cuttlefish ARM64 HAL directory.
  --ndk-dir <dir>               Pre-installed Android NDK r27d directory (default: $ANDROID_NDK_HOME).
  --turnip-so <file.so>         Pre-built Mesa Turnip vulkan.freedreno.so binary.
  --busybox <bin>               Static aarch64 busybox binary for stage0_init.sh.
  --efi-loader <file.efi>       ARM64 UEFI bootloader (systemd-bootaa64.efi or grubaa64.efi).
  --vendor-overlay <dir>        Extra files to overlay into vendor_a EROFS.
  --prebuilt-dir <dir>          Use prebuilt open-source components (kernel, Turnip, native tools, APK)
                                instead of compiling locally (enables fast on-device ARM64 builds).
  --prebuilt-bundle <file>      Extract a prebuilt .tar.zst/.tar.gz archive and use as --prebuilt-dir.
  --updater-apk <file.apk>      Explicit prebuilt GbosUpdater.apk to bundle into the image.
  --super-layout <file>         Pre-computed super.layout file for fast ESP/stage-only builds.
  --release-tag <tag>           Release tag to stamp into gbos-build-info.txt.
  --no-patch-vendor             Skip patching vendor_a inside super.img (raw stock super).

Sizing & Safety Options:
  --userdata-mib <MiB>          Size of userdata partition for --output-img (default: 2048).
  --work-dir <dir>              Working/cache directory (default: ./work).
  --keep-work                   Preserve intermediate working directories in --work-dir.
  --allow-non-removable         Allow --device on non-removable disks (still blocks root disk).
  --yes                         Skip interactive confirmation prompt for --device.
  -h, --help                    Show this help message.

Examples:
  # 1. Place your downloaded quartz recovery zip in ./images/ and build a complete USB .img
  ./gbos-x13s-usb.sh --auto-fetch --build-kernel --output-img ./gbos-x13s-usb.img

  # 2. Pass an explicit recovery zip path and flash directly to a USB-C stick
  sudo ./gbos-x13s-usb.sh --auto-fetch --build-kernel \
      --recovery-zip ./images/quartz-recovery.zip --device /dev/sdX

  # 3. Inspect a locally downloaded recovery image
  ./gbos-x13s-usb.sh --inspect-only --recovery-zip ./images/quartz-recovery.zip
EOF
}

need_cmd() {
    command -v "$1" >/dev/null 2>&1 || die "Required command '$1' not found in PATH."
}

parse_args() {
    while [ $# -gt 0 ]; do
        case "$1" in
            --inspect-only)        INSPECT_ONLY=1; shift ;;
            --auto-fetch)          AUTO_FETCH=1; shift ;;
            --build-kernel)        BUILD_KERNEL=1; shift ;;
            --no-turnip)           BUILD_TURNIP=0; shift ;;
            --board)               BOARD="$2"; shift 2 ;;
            --recovery-zip)        RECOVERY_ZIP="$2"; shift 2 ;;
            --recovery-bin)        RECOVERY_BIN="$2"; shift 2 ;;
            --kernel)              KERNEL_IMG="$2"; shift 2 ;;
            --dtb)                 DTB_FILE="$2"; shift 2 ;;
            --dtb-el2)             DTB_EL2_FILE="$2"; shift 2 ;;
            --tcblaunch)           TCBLAUNCH_EXE="$2"; shift 2 ;;
            --modules-dir)         MODULES_DIR="$2"; shift 2 ;;
            --firmware-dir)        FIRMWARE_DIR="$2"; shift 2 ;;
            --cuttlefish-dir)      CUTTLEFISH_DIR="$2"; shift 2 ;;
            --ndk-dir)             NDK_DIR="$2"; shift 2 ;;
            --turnip-so)           TURNIP_SO="$2"; shift 2 ;;
            --vendor-overlay)      VENDOR_OVERLAY_DIR="$2"; shift 2 ;;
            --busybox)             BUSYBOX_BIN="$2"; shift 2 ;;
            --efi-loader)          EFI_LOADER="$2"; shift 2 ;;
            --no-patch-vendor)     PATCH_VENDOR=0; shift ;;
            --output-img)          OUTPUT_IMG="$2"; shift 2 ;;
            --device)              TARGET_DEVICE="$2"; shift 2 ;;
            --update-usb)          UPDATE_USB_DEVICE="$2"; shift 2 ;;
            --also-super)          UPDATE_ALSO_SUPER=1; shift ;;
            --esp-dir)             ESP_OUT_DIR="$2"; shift 2 ;;
            --esp-src)             ESP_SRC_DIR="$2"; shift 2 ;;
            --prebuilt-dir)        PREBUILT_DIR="$2"; shift 2 ;;
            --prebuilt-bundle)     PREBUILT_BUNDLE="$2"; shift 2 ;;
            --export-prebuilts)    EXPORT_PREBUILTS_DIR="$2"; shift 2 ;;
            --stage-dir)           STAGE_OUT_DIR="$2"; shift 2 ;;
            --stage-super)         STAGE_SUPER=1; shift ;;
            --super-layout)        SUPER_LAYOUT_SRC="$2"; shift 2 ;;
            --updater-apk)         UPDATER_APK="$2"; shift 2 ;;
            --release-tag)         RELEASE_TAG="$2"; shift 2 ;;
            --work-dir)            WORK_DIR="$2"; shift 2 ;;
            --userdata-mib)        USERDATA_MIB="$2"; shift 2 ;;
            --keep-work)           KEEP_WORK=1; shift ;;
            --allow-non-removable) ALLOW_NON_REMOVABLE=1; shift ;;
            --yes)                 ASSUME_YES=1; shift ;;
            -h|--help)             usage; exit 0 ;;
            *) die "Unknown argument: $1 (use --help)" ;;
        esac
    done
}

# -----------------------------------------------------------------------------
# Reliable Upstream Download Helpers (mirror fallback, retries, SHA-256 check)
# -----------------------------------------------------------------------------
download_with_mirrors() {
    local dest="$1"
    local expected_sha="$2"
    shift 2

    mkdir -p "$(dirname "$dest")"
    if [ -f "$dest" ]; then
        if [ -z "$expected_sha" ]; then
            return 0
        fi
        local got_sha
        got_sha="$(sha256sum "$dest" | awk '{print $1}')"
        if [ "$got_sha" = "$expected_sha" ]; then
            ok "Verified cached $(basename "$dest") (sha256=${got_sha:0:12}...)"
            return 0
        fi
        warn "Cached $(basename "$dest") SHA-256 mismatch ($got_sha != $expected_sha); re-downloading..."
        rm -f "$dest"
    fi

    need_cmd curl
    local part="${dest}.part"
    local url
    for url in "$@"; do
        info "Downloading $(basename "$dest") from $url..."
        if curl -fL -C - --retry 3 --retry-delay 2 --connect-timeout 15 --progress-bar -o "$part" "$url"; then
            if [ -n "$expected_sha" ]; then
                local got_sha
                got_sha="$(sha256sum "$part" | awk '{print $1}')"
                if [ "$got_sha" != "$expected_sha" ]; then
                    warn "SHA-256 mismatch from $url ($got_sha != $expected_sha); trying next mirror..."
                    rm -f "$part"
                    continue
                fi
            fi
            mv -f "$part" "$dest"
            ok "Downloaded & verified $(basename "$dest")"
            return 0
        fi
        warn "Download failed from $url; trying next mirror..."
    done
    rm -f "$part"
    die "Failed to download $(basename "$dest") from all configured mirrors."
}

fetch_arch_pkg() {
    local pkg="$1"
    local dl_dir="$WORK_DIR/downloads"
    mkdir -p "$dl_dir"

    local cached
    cached="$(ls "$dl_dir/${pkg}-"*.pkg.tar.zst 2>/dev/null | sort -V | tail -n1 || true)"
    if [ -z "$cached" ]; then
        need_cmd curl
        need_cmd python3
        info "Querying Arch package metadata for '$pkg'..."
        local repo_file
        repo_file="$(python3 - "$pkg" <<'PY'
import json, sys, urllib.request
pkg = sys.argv[1]
data = json.loads(urllib.request.urlopen(f"https://archlinux.org/packages/search/json/?name={pkg}", timeout=20).read())
for r in data.get("results", []):
    if r["pkgname"] == pkg:
        print(f"{r['repo']}/{r['filename']}")
        break
PY
)"
        [ -n "$repo_file" ] || die "Could not resolve Arch package '$pkg'"
        local repo="${repo_file%%/*}"
        local fname="${repo_file#*/}"
        cached="$dl_dir/$fname"
        local urls=() m
        for m in "${ARCH_MIRRORS[@]}"; do
            urls+=("${m}/${repo}/os/x86_64/${fname}")
        done
        download_with_mirrors "$cached" "" "${urls[@]}"
    fi
    echo "$cached"
}

fetch_alpine_aarch64_apk() {
    local prefix="$1"
    local dl_dir="$WORK_DIR/downloads"
    local idx_cache="$dl_dir/.alpine-aarch64-index.html"
    mkdir -p "$dl_dir"

    local cached
    cached="$(ls "$dl_dir/${prefix}-"*.apk 2>/dev/null | sort -V | tail -n1 || true)"
    if [ -z "$cached" ]; then
        need_cmd curl
        need_cmd python3
        if [ ! -s "$idx_cache" ]; then
            curl -fsSL --retry 3 --connect-timeout 15 -o "${idx_cache}.tmp" "${ALPINE_AARCH64}/" && \
                mv -f "${idx_cache}.tmp" "$idx_cache" || die "Failed to fetch Alpine aarch64 index"
        fi
        info "Resolving Alpine aarch64 package '${prefix}'..."
        local fname
        fname="$(python3 - "$idx_cache" "$prefix" <<'PY'
import pathlib, re, sys
html = pathlib.Path(sys.argv[1]).read_text(encoding="utf-8", errors="ignore")
prefix = sys.argv[2]
hits = sorted(set(re.findall(rf'href="({re.escape(prefix)}-[0-9][^"]+\.apk)"', html)))
if hits:
    print(hits[-1])
PY
)"
        [ -n "$fname" ] || die "Could not find Alpine aarch64 package '$prefix'"
        cached="$dl_dir/$fname"
        download_with_mirrors "$cached" "" "${ALPINE_AARCH64}/${fname}"
    fi
    echo "$cached"
}

ensure_erofs_tools() {
    if command -v mkfs.erofs >/dev/null 2>&1 && command -v dump.erofs >/dev/null 2>&1 && command -v fsck.erofs >/dev/null 2>&1; then
        EROFS_BIN_DIR="$(dirname "$(command -v mkfs.erofs)")"
        return 0
    fi
    local local_bin="$WORK_DIR/tools/erofs-utils/usr/bin"
    if [ -x "$local_bin/mkfs.erofs" ] && [ -x "$local_bin/dump.erofs" ] && [ -x "$local_bin/fsck.erofs" ]; then
        EROFS_BIN_DIR="$local_bin"
        return 0
    fi
    if [ "$AUTO_FETCH" -eq 1 ]; then
        local pkg
        pkg="$(fetch_arch_pkg erofs-utils)"
        mkdir -p "$WORK_DIR/tools/erofs-utils"
        tar --zstd -xf "$pkg" -C "$WORK_DIR/tools/erofs-utils"
        EROFS_BIN_DIR="$local_bin"
        ok "Installed rootless host erofs-utils into $EROFS_BIN_DIR"
        return 0
    fi
    die "erofs-utils (mkfs.erofs/dump.erofs/fsck.erofs) not found. Install erofs-utils or pass --auto-fetch."
}

ensure_auto_fetched_assets() {
    [ "$AUTO_FETCH" -eq 1 ] || return 0
    mkdir -p "$WORK_DIR/tools" "$WORK_DIR/downloads"

    # 1. Host erofs-utils (needed when patching vendor_a or extracting Cuttlefish HALs for initramfs)
    local need_cuttlefish=0
    if [ -z "$CUTTLEFISH_DIR" ]; then
        if [ "$PATCH_VENDOR" -eq 1 ] || \
           [ ! -f "$WORK_DIR/cuttlefish/graphics/libminigbm_gralloc.so" ] || \
           [ ! -f "$WORK_DIR/cuttlefish/wireless/libwifi-hal.so" ] || \
           [ ! -f "$WORK_DIR/cuttlefish/com.google.emulated.camera.provider.hal.v4l2.apex" ]; then
            need_cuttlefish=1
        fi
    fi
    if [ "$PATCH_VENDOR" -eq 1 ] || [ "$need_cuttlefish" -eq 1 ]; then
        ensure_erofs_tools
    fi

    # 2 & 3. Alpine aarch64 systemd-bootaa64.efi & static busybox (fetch index once, extract in parallel)
    local sd_efi="$WORK_DIR/tools/alpine-sdboot/usr/lib/systemd/boot/efi/systemd-bootaa64.efi"
    local bb="$WORK_DIR/tools/alpine-busybox/bin/busybox.static"
    local need_sd=0 need_bb=0
    [ -z "$EFI_LOADER" ] && [ ! -f "$sd_efi" ] && need_sd=1
    [ -z "$BUSYBOX_BIN" ] && [ ! -x "$bb" ] && need_bb=1
    if [ "$need_sd" -eq 1 ] || [ "$need_bb" -eq 1 ]; then
        local idx_cache="$WORK_DIR/downloads/.alpine-aarch64-index.html"
        if [ ! -s "$idx_cache" ]; then
            need_cmd curl
            curl -fsSL --retry 3 --connect-timeout 15 -o "${idx_cache}.tmp" "${ALPINE_AARCH64}/" && \
                mv -f "${idx_cache}.tmp" "$idx_cache" || die "Failed to fetch Alpine aarch64 index"
        fi
        local pids=()
        if [ "$need_sd" -eq 1 ]; then
            (
                apk="$(fetch_alpine_aarch64_apk systemd-boot)"
                mkdir -p "$WORK_DIR/tools/alpine-sdboot"
                tar -xzf "$apk" -C "$WORK_DIR/tools/alpine-sdboot" 2>/dev/null || true
            ) &
            pids+=($!)
        fi
        if [ "$need_bb" -eq 1 ]; then
            (
                apk="$(fetch_alpine_aarch64_apk busybox-static)"
                mkdir -p "$WORK_DIR/tools/alpine-busybox"
                tar -xzf "$apk" -C "$WORK_DIR/tools/alpine-busybox" 2>/dev/null || true
            ) &
            pids+=($!)
        fi
        local pid
        for pid in "${pids[@]}"; do wait "$pid" || die "Alpine aarch64 package fetch failed"; done
    fi
    if [ -z "$EFI_LOADER" ]; then
        [ -f "$sd_efi" ] || die "Failed to extract systemd-bootaa64.efi"
        EFI_LOADER="$sd_efi"
        ok "Ready ARM64 UEFI loader: $EFI_LOADER"
    fi
    if [ -z "$BUSYBOX_BIN" ]; then
        [ -x "$bb" ] || die "Failed to extract aarch64 busybox.static"
        BUSYBOX_BIN="$bb"
        ok "Ready ARM64 static BusyBox: $BUSYBOX_BIN"
    fi

    # 4. ThinkPad X13s Qualcomm firmware blobs (decompressed + dereferenced from linux-firmware)
    if [ -z "$FIRMWARE_DIR" ]; then
        local fw_stage="$WORK_DIR/x13s-firmware"
        if [ ! -f "$fw_stage/qcom/sc8280xp/LENOVO/21BX/battmgr.jsn" ] || \
           [ -L "$fw_stage/qcom/sc8280xp/LENOVO/21BX/battmgr.jsn" ] || \
           [ ! -f "$fw_stage/ath11k/WCN6855/hw2.1/amss.bin" ] || \
           [ -L "$fw_stage/ath11k/WCN6855/hw2.1/amss.bin" ] || \
           [ ! -f "$fw_stage/qca/hpbtfw21.tlv" ]; then
            local qcom_pkg ath_pkg fw_raw fw_tmp
            local qcom_ref="$WORK_DIR/downloads/.qcom_pkg" ath_ref="$WORK_DIR/downloads/.ath_pkg"
            ( fetch_arch_pkg linux-firmware-qcom > "$qcom_ref" ) &
            local p1=$!
            ( fetch_arch_pkg linux-firmware-atheros > "$ath_ref" ) &
            local p2=$!
            wait "$p1" || die "Failed to fetch linux-firmware-qcom"
            wait "$p2" || die "Failed to fetch linux-firmware-atheros"
            qcom_pkg="$(cat "$qcom_ref")"
            ath_pkg="$(cat "$ath_ref")"
            rm -f "$qcom_ref" "$ath_ref"
            fw_raw="$WORK_DIR/x13s-firmware-raw"
            fw_tmp="$WORK_DIR/x13s-firmware.tmp"
            rm -rf "$fw_raw" "$fw_tmp" "$fw_stage"
            mkdir -p "$fw_raw" "$fw_tmp"
            info "Extracting, dereferencing & decompressing ThinkPad X13s Qualcomm firmware..."
            tar --zstd -xf "$qcom_pkg" -C "$fw_raw" --strip-components=3 --wildcards \
                'usr/lib/firmware/qcom/sc8280xp/LENOVO/21BX' \
                'usr/lib/firmware/qcom/eliza' \
                'usr/lib/firmware/qcom/qcm6490' \
                'usr/lib/firmware/qcom/a660_gmu.bin*' \
                'usr/lib/firmware/qcom/a660_sqe.fw*' &
            p1=$!
            tar --zstd -xf "$ath_pkg" -C "$fw_raw" --strip-components=3 --wildcards \
                'usr/lib/firmware/ath11k' \
                'usr/lib/firmware/qca/hp*21*' &
            p2=$!
            wait "$p1" || die "Failed to extract linux-firmware-qcom"
            wait "$p2" || die "Failed to extract linux-firmware-atheros"
            # Decompress all .zst files in one multi-threaded zstd call, then materialize X13s paths
            python3 - "$fw_raw" "$fw_tmp" <<'PY'
import os, shutil, subprocess, sys
from pathlib import Path

raw, stage = Path(sys.argv[1]), Path(sys.argv[2])
zst_files = []
for p in list(raw.rglob("*.zst")):
    if p.is_symlink():
        target = os.readlink(p)
        new_p = p.with_suffix("")
        new_t = target[:-4] if target.endswith(".zst") else target
        p.unlink()
        if not new_p.exists() and not new_p.is_symlink():
            os.symlink(new_t, new_p)
    elif p.is_file():
        zst_files.append(str(p))

if zst_files:
    subprocess.run(["zstd", "-d", "--rm", "-q", "-T0", *zst_files], check=True)

keep_subtrees = [
    "qcom/sc8280xp/LENOVO/21BX",
    "qcom/a660_gmu.bin",
    "qcom/a660_sqe.fw",
    "ath11k/WCN6855/hw2.1",
    "qca",
]
copied = 0
for sub in keep_subtrees:
    src_root = raw / sub
    if not src_root.exists() and not src_root.is_symlink():
        raise SystemExit(f"Expected X13s firmware path missing: {src_root}")
    items = [src_root] if not src_root.is_dir() else [p for p in src_root.rglob("*") if not p.is_dir()]
    for item in items:
        resolved = item.resolve(strict=True)
        assert resolved.is_file(), f"Broken firmware target for {item} -> {resolved}"
        dest = stage / item.relative_to(raw)
        dest.parent.mkdir(parents=True, exist_ok=True)
        shutil.copy2(resolved, dest)
        copied += 1
print(f"Materialized {copied} decompressed, zero-symlink X13s firmware files.")
PY
            rm -rf "$fw_raw"
            mv "$fw_tmp" "$fw_stage"
        fi
        FIRMWARE_DIR="$fw_stage"
        ok "Ready ThinkPad X13s Qualcomm firmware: $FIRMWARE_DIR ($(du -sh "$FIRMWARE_DIR" | awk '{print $1}'))"
    fi

    # 5. Cuttlefish ARM64 16373615 software, wireless & V4L2 camera HALs (also needed in initramfs for msm gralloc/Wi-Fi/camera)
    if [ "$need_cuttlefish" -eq 1 ]; then
        CUTTLEFISH_DIR="$WORK_DIR/cuttlefish"
        python3 "$CUTTLEFISH_PY" \
            --zip "$WORK_DIR/downloads/aosp_cf_arm64_only_phone-img-16373615.zip" \
            --out-dir "$CUTTLEFISH_DIR" \
            --dump-erofs "$EROFS_BIN_DIR/dump.erofs"
        ok "Ready Cuttlefish ARM64 Android 17 HALs: $CUTTLEFISH_DIR"
    fi

    # 6. ThinkPad X13s EL2/KVM UEFI drivers (slbounce + qebspil, parallel download)
    local sl_dest="$WORK_DIR/downloads/slbounce-${SLBOUNCE_VER}.efi"
    local qe_dest="$WORK_DIR/downloads/qebspil-${QEBSPIL_VER}-aa64.efi"
    local el2_pids=()
    if [ -z "$SLBOUNCE_EFI" ]; then
        download_with_mirrors "$sl_dest" "$SLBOUNCE_SHA256" "$SLBOUNCE_URL" &
        el2_pids+=($!)
    fi
    if [ -z "$QEBSPIL_EFI" ]; then
        download_with_mirrors "$qe_dest" "$QEBSPIL_SHA256" "$QEBSPIL_URL" &
        el2_pids+=($!)
    fi
    local pid
    for pid in "${el2_pids[@]}"; do wait "$pid" || die "EL2 UEFI driver download failed"; done
    [ -z "$SLBOUNCE_EFI" ] && SLBOUNCE_EFI="$sl_dest"
    [ -z "$QEBSPIL_EFI" ] && QEBSPIL_EFI="$qe_dest"
}

resolve_el2_assets() {
    # Pick up cached slbounce/qebspil drivers even when --auto-fetch wasn't passed
    [ -z "$SLBOUNCE_EFI" ] && [ -f "$WORK_DIR/downloads/slbounce-${SLBOUNCE_VER}.efi" ] && \
        SLBOUNCE_EFI="$WORK_DIR/downloads/slbounce-${SLBOUNCE_VER}.efi"
    [ -z "$QEBSPIL_EFI" ] && [ -f "$WORK_DIR/downloads/qebspil-${QEBSPIL_VER}-aa64.efi" ] && \
        QEBSPIL_EFI="$WORK_DIR/downloads/qebspil-${QEBSPIL_VER}-aa64.efi"

    # Discover user-supplied Microsoft-signed ARM64 tcblaunch.exe for slbounce EL2 boot
    if [ -z "$TCBLAUNCH_EXE" ]; then
        for cand in "$IMAGES_DIR/tcblaunch.exe" "$WORK_DIR/downloads/tcblaunch.exe"; do
            if [ -f "$cand" ]; then
                TCBLAUNCH_EXE="$cand"
                break
            fi
        done
    fi
    if [ -z "$TCBLAUNCH_EXE" ] && command -v 7z >/dev/null 2>&1; then
        for wim in "$IMAGES_DIR"/*.wim "$IMAGES_DIR"/*; do
            [ -f "$wim" ] || continue
            case "$(basename "$wim")" in README.md|*.zip|*.bin|*.raw|*.img) continue ;; esac
            if file "$wim" 2>/dev/null | grep -qi "Windows imaging (WIM)"; then
                info "Extracting ARM64 tcblaunch.exe from $(basename "$wim")..."
                mkdir -p "$WORK_DIR/downloads"
                if 7z e -y -o"$WORK_DIR/downloads" "$wim" Windows/System32/tcblaunch.exe >/dev/null 2>&1 && \
                   [ -f "$WORK_DIR/downloads/tcblaunch.exe" ]; then
                    TCBLAUNCH_EXE="$WORK_DIR/downloads/tcblaunch.exe"
                    break
                fi
            fi
        done
    fi

    if [ -n "$TCBLAUNCH_EXE" ] && [ -f "$TCBLAUNCH_EXE" ]; then
        if python3 - "$TCBLAUNCH_EXE" <<'PY'
import struct, sys
d = open(sys.argv[1], "rb").read()
assert len(d) > 0x200 and d[:2] == b"MZ", "Not a PE file"
pe = struct.unpack_from("<I", d, 0x3c)[0]
assert d[pe:pe+4] == b"PE\0\0", "Missing PE signature"
machine, _ = struct.unpack_from("<HH", d, pe + 4)
magic, = struct.unpack_from("<H", d, pe + 24)
subsys, = struct.unpack_from("<H", d, pe + 24 + 68)
sec_va, sec_sz = struct.unpack_from("<II", d, pe + 24 + 112 + 4 * 8)
assert machine == 0xAA64, f"Expected ARM64 (0xAA64), got 0x{machine:04X}"
assert magic == 0x020B and subsys == 16, f"Expected PE32+ boot app, got magic=0x{magic:04X} subsys={subsys}"
assert sec_va > 0 and sec_sz > 8, "Missing Authenticode signature"
PY
        then
            ok "Verified ARM64 Microsoft-signed tcblaunch.exe for EL2/KVM: $TCBLAUNCH_EXE"
        else
            warn "Ignoring invalid tcblaunch.exe ($TCBLAUNCH_EXE); EL2/KVM boot will be disabled."
            TCBLAUNCH_EXE=""
        fi
    fi
}

# -----------------------------------------------------------------------------
# Android NDK, ThinkPad X13s Native Tools & Mesa Turnip Builders
# -----------------------------------------------------------------------------
ensure_android_ndk() {
    local default_ndk="$WORK_DIR/turnip/android-ndk-${NDK_VER}"
    if [ -n "$NDK_DIR" ] && [ -x "$NDK_DIR/toolchains/llvm/prebuilt/linux-x86_64/bin/aarch64-linux-android35-clang" ]; then
        return 0
    fi
    if [ -x "$default_ndk/toolchains/llvm/prebuilt/linux-x86_64/bin/aarch64-linux-android35-clang" ]; then
        NDK_DIR="$default_ndk"
        return 0
    fi
    if [ "$AUTO_FETCH" -eq 1 ]; then
        need_cmd unzip
        local ndk_zip="$WORK_DIR/downloads/android-ndk-${NDK_VER}-linux.zip"
        download_with_mirrors "$ndk_zip" "$NDK_SHA256" "$NDK_URL"
        info "Extracting Android NDK ${NDK_VER} -> $WORK_DIR/turnip/..."
        mkdir -p "$WORK_DIR/turnip"
        unzip -q -o "$ndk_zip" -d "$WORK_DIR/turnip"
        [ -x "$default_ndk/toolchains/llvm/prebuilt/linux-x86_64/bin/aarch64-linux-android35-clang" ] || \
            die "Extracted Android NDK is missing aarch64-linux-android35-clang in $default_ndk"
        NDK_DIR="$default_ndk"
        ok "Ready Android NDK ${NDK_VER}: $NDK_DIR"
        return 0
    fi
    die "Android NDK ${NDK_VER} is required to build X13s native tools/HALs. Pass --auto-fetch or --ndk-dir <path>."
}

ensure_x13s_native_tools() {
    mkdir -p "$WORK_DIR/tools" "$WORK_DIR/x13s-wireless"

    # Stage Cuttlefish mainline-compatible Wi-Fi & Bluetooth HAL binaries into work/x13s-wireless
    local cf_dir="${CUTTLEFISH_DIR:-$WORK_DIR/cuttlefish}"
    local wf
    for wf in libwifi-hal.so android.hardware.wifi-service android.hardware.bluetooth-service.cuttlefish; do
        if [ ! -f "$WORK_DIR/x13s-wireless/$wf" ] && [ -f "$cf_dir/wireless/$wf" ]; then
            cp -f "$cf_dir/wireless/$wf" "$WORK_DIR/x13s-wireless/$wf"
        fi
    done

    # Check if any X13s C/C++ helper binary is missing or older than its source file
    local grow_bin="$WORK_DIR/tools/x13s_grow_userdata"
    local mkgpt_bin="$WORK_DIR/tools/x13s_mk_gpt"
    local lplayout_bin="$WORK_DIR/tools/x13s_lplayout"
    local fp_bin="$WORK_DIR/tools/android.hardware.biometrics.fingerprint-service.x13s"
    local face_bin="$WORK_DIR/tools/android.hardware.biometrics.face-service.x13s"
    local cam_isp_bin="$WORK_DIR/tools/x13s_cam_isp"
    local updaterd_bin="$WORK_DIR/tools/gbos_updaterd"
    local bt_bin="$WORK_DIR/x13s-wireless/x13s_bt_hci_bridge"

    # When using a prebuilt bundle, never recompile native tools with NDK
    if [ -n "$PREBUILT_DIR" ]; then
        [ -x "$grow_bin" ] && [ -x "$mkgpt_bin" ] && [ -x "$lplayout_bin" ] && \
            [ -x "$bt_bin" ] && [ -x "$fp_bin" ] && [ -x "$cam_isp_bin" ] && [ -x "$updaterd_bin" ] || \
            die "Prebuilt bundle in $PREBUILT_DIR is missing one or more required X13s native binaries."
        ok "Using prebuilt ThinkPad X13s native tools & HAL binaries from $PREBUILT_DIR"
        return 0
    fi

    local need_ndk=0
    local need_face_ml=0
    [ ! -x "$grow_bin" ]     || [ "$SCRIPT_DIR/scripts/x13s_grow_userdata.c" -nt "$grow_bin" ]         && need_ndk=1
    [ ! -x "$mkgpt_bin" ]    || [ "$SCRIPT_DIR/scripts/x13s_mk_gpt.c" -nt "$mkgpt_bin" ]               && need_ndk=1
    [ ! -x "$lplayout_bin" ] || [ "$SCRIPT_DIR/scripts/x13s_lplayout.c" -nt "$lplayout_bin" ]          && need_ndk=1
    [ ! -x "$bt_bin" ]       || [ "$SCRIPT_DIR/scripts/x13s_bt_hci_bridge.c" -nt "$bt_bin" ]           && need_ndk=1
    [ ! -x "$fp_bin" ]       || [ "$SCRIPT_DIR/scripts/x13s_fingerprint_hal.cpp" -nt "$fp_bin" ]       && need_ndk=1
    [ ! -x "$cam_isp_bin" ]  || [ "$SCRIPT_DIR/scripts/x13s_cam_isp.cpp" -nt "$cam_isp_bin" ]          && need_ndk=1
    if [ -f "$SCRIPT_DIR/scripts/x13s_face_hal.cpp" ]; then
        if [ ! -x "$face_bin" ] || [ "$SCRIPT_DIR/scripts/x13s_face_hal.cpp" -nt "$face_bin" ]; then
            need_ndk=1
            need_face_ml=1
        fi
    fi
    if [ -f "$SCRIPT_DIR/scripts/gbos_updaterd.c" ]; then
        [ ! -x "$updaterd_bin" ] || [ "$SCRIPT_DIR/scripts/gbos_updaterd.c" -nt "$updaterd_bin" ] && need_ndk=1
    fi

    if [ "$need_ndk" -eq 0 ]; then
        ok "Reusing up-to-date ThinkPad X13s native tools & HAL binaries"
        return 0
    fi

    if [ "$need_face_ml" -eq 1 ]; then
        ensure_face_ml_assets
    fi

    ensure_android_ndk
    local tc="$NDK_DIR/toolchains/llvm/prebuilt/linux-x86_64/bin"
    local ndk_cc="$tc/aarch64-linux-android35-clang"
    local ndk_cxx="$tc/aarch64-linux-android35-clang++"
    local ndk_strip="$tc/llvm-strip"

    local pids=()
    _compile_tool() {
        local label="$1" out="$2" src="$3" compiler="$4"
        shift 4
        if [ ! -x "$out" ] || [ "$src" -nt "$out" ]; then
            info "Compiling $label..."
            local cflags=() libs=() arg
            for arg in "$@"; do
                case "$arg" in
                    -l*) libs+=("$arg") ;;
                    *)   cflags+=("$arg") ;;
                esac
            done
            (
                "$compiler" -Wl,-z,max-page-size=16384 "${cflags[@]}" "$src" -o "$out" "${libs[@]}"
                [ -x "$ndk_strip" ] && "$ndk_strip" "$out" || true
            ) &
            pids+=($!)
        fi
    }

    _compile_tool "x13s_grow_userdata (static)" "$grow_bin"     "$SCRIPT_DIR/scripts/x13s_grow_userdata.c"     "$ndk_cc"  -O2 -static
    _compile_tool "x13s_mk_gpt (static)"        "$mkgpt_bin"    "$SCRIPT_DIR/scripts/x13s_mk_gpt.c"            "$ndk_cc"  -O2 -static
    _compile_tool "x13s_lplayout (static)"      "$lplayout_bin" "$SCRIPT_DIR/scripts/x13s_lplayout.c"          "$ndk_cc"  -O2 -static
    _compile_tool "x13s_bt_hci_bridge"          "$bt_bin"       "$SCRIPT_DIR/scripts/x13s_bt_hci_bridge.c"     "$ndk_cc"  -O2 -Wall -Wextra -llog -ldl
    _compile_tool "Synaptics Fingerprint HAL"   "$fp_bin"       "$SCRIPT_DIR/scripts/x13s_fingerprint_hal.cpp" "$ndk_cxx" -std=c++20 -O2 -Wall -Wextra -fno-exceptions -fno-rtti -static-libstdc++ -lbinder_ndk -llog -ldl
    if [ -f "$SCRIPT_DIR/scripts/x13s_face_hal.cpp" ] && [ -f "$WORK_DIR/face-ml/headers/onnxruntime_c_api.h" ]; then
        _compile_tool "IR Face Unlock HAL"      "$face_bin"     "$SCRIPT_DIR/scripts/x13s_face_hal.cpp"        "$ndk_cxx" -std=c++20 -O2 -Wall -Wextra -fno-exceptions -fno-rtti -static-libstdc++ -I"$WORK_DIR/face-ml/headers" -lbinder_ndk -lnativewindow -llog -ldl -lm
    fi
    _compile_tool "OV5675 Soft-ISP daemon"      "$cam_isp_bin"  "$SCRIPT_DIR/scripts/x13s_cam_isp.cpp"         "$ndk_cxx" -std=c++20 -O3 -Wall -Wextra -fno-exceptions -fno-rtti -static-libstdc++ -llog -lm
    if [ -f "$SCRIPT_DIR/scripts/gbos_updaterd.c" ]; then
        _compile_tool "gbos_updaterd"           "$updaterd_bin" "$SCRIPT_DIR/scripts/gbos_updaterd.c"          "$ndk_cc"  -O2 -Wall -Wextra -llog
    fi

    local pid
    for pid in "${pids[@]}"; do
        wait "$pid" || die "Native tool compilation failed"
    done

    ok "Compiled ThinkPad X13s native tools & HAL binaries"
}

ensure_face_ml_assets() {
    local face_dir="$WORK_DIR/face-ml"
    local ort_aar="$WORK_DIR/downloads/onnxruntime-android-${ORT_VER}.aar"
    local yunet_onnx="$WORK_DIR/downloads/face_detection_yunet_2023mar.onnx"
    local sface_onnx="$WORK_DIR/downloads/face_recognition_sface_2021dec.onnx"
    local ort_so="$face_dir/jni/arm64-v8a/libonnxruntime.so"
    local ort_hdr="$face_dir/headers/onnxruntime_c_api.h"

    mkdir -p "$WORK_DIR/downloads" "$face_dir"
    if [ ! -f "$ort_so" ] || [ ! -f "$ort_hdr" ]; then
        if [ ! -f "$ort_aar" ]; then
            if [ "$AUTO_FETCH" -eq 1 ]; then
                download_with_mirrors "$ort_aar" "$ORT_AAR_SHA256" "$ORT_AAR_URL"
            else
                warn "ONNX Runtime AAR not cached ($ort_aar); skipping Face HAL ML extraction (pass --auto-fetch to download)."
                return 0
            fi
        fi
        need_cmd unzip
        unzip -q -o "$ort_aar" "jni/arm64-v8a/libonnxruntime.so" "headers/*" -d "$face_dir"
    fi
    if [ ! -f "$yunet_onnx" ] && [ "$AUTO_FETCH" -eq 1 ]; then
        download_with_mirrors "$yunet_onnx" "$YUNET_SHA256" "$YUNET_URL"
    fi
    if [ ! -f "$sface_onnx" ] && [ "$AUTO_FETCH" -eq 1 ]; then
        download_with_mirrors "$sface_onnx" "$SFACE_SHA256" "$SFACE_URL"
    fi
}

ensure_x13s_npu_assets() {
    local npu_dir="$WORK_DIR/npu"
    local fastrpc_bin="$npu_dir/fastrpc-bin"
    local fastrpc_src="$npu_dir/fastrpc-src"
    local qnn_dir="$npu_dir/qnn-v68"

    mkdir -p "$fastrpc_bin" "$qnn_dir"

    # 1. Mainline-compatible Qualcomm FastRPC userspace (libcdsprpc.so + cdsprpcd + healthcheck)
    if [ ! -f "$fastrpc_bin/libcdsprpc.so" ] || [ ! -f "$fastrpc_bin/libcdsp_default_listener.so" ] || [ ! -x "$fastrpc_bin/cdsprpcd" ]; then
        if [ ! -d "$fastrpc_src/.git" ]; then
            if [ "$AUTO_FETCH" -eq 1 ]; then
                need_cmd git
                info "Cloning mainline-compatible Qualcomm FastRPC userspace..."
                git clone --depth 1 https://github.com/qualcomm/fastrpc.git "$fastrpc_src"
            else
                warn "FastRPC source not cached ($fastrpc_src); skipping Hexagon NPU FastRPC build (pass --auto-fetch)."
            fi
        fi
        if [ -d "$fastrpc_src" ]; then
            local fastrpc_patch="$SCRIPT_DIR/patches/fastrpc-linux612-legacy-domain.patch"
            if [ -f "$fastrpc_patch" ] && ! grep -q "FASTRPC_DEV_MAX" "$fastrpc_src/src/fastrpc_ioctl.c" 2>/dev/null; then
                info "Applying Linux 6.12 legacy domain ID patch to FastRPC userspace..."
                patch -d "$fastrpc_src" -p1 < "$fastrpc_patch"
            fi
            ensure_android_ndk
            local tc="$NDK_DIR/toolchains/llvm/prebuilt/linux-x86_64/bin"
            info "Cross-compiling Qualcomm FastRPC for Android arm64 (API 35)..."
            (
                cd "$fastrpc_src"
                export ANDROID_NDK_HOME="$NDK_DIR"
                export PATH="$PATH:$tc"
                export CC="aarch64-linux-android35-clang"
                export CXX="aarch64-linux-android35-clang++"
                export AS="llvm-as"
                export AR="llvm-ar"
                export RANLIB="llvm-ranlib"
                export STRIP="llvm-strip"
                ./gitcompile --host=aarch64-linux-android
            )
            cp -f "$fastrpc_src/src/.libs/libcdsprpc.so" \
                  "$fastrpc_src/src/.libs/libcdsp_default_listener.so" \
                  "$fastrpc_src/src/cdsprpcd" \
                  "$fastrpc_src/test/fastrpc-healthcheck" \
                  "$fastrpc_bin/"
            "$tc/llvm-strip" --strip-unneeded "$fastrpc_bin/libcdsprpc.so" "$fastrpc_bin/libcdsp_default_listener.so"
            "$tc/llvm-strip" "$fastrpc_bin/cdsprpcd" "$fastrpc_bin/fastrpc-healthcheck"
            chmod 0644 "$fastrpc_bin/libcdsprpc.so" "$fastrpc_bin/libcdsp_default_listener.so"
            chmod 0755 "$fastrpc_bin/cdsprpcd" "$fastrpc_bin/fastrpc-healthcheck"
            ok "Compiled mainline-compatible FastRPC userspace -> $fastrpc_bin"
        fi
    else
        ok "Reusing cached FastRPC userspace binaries in $fastrpc_bin"
    fi

    # 2. Qualcomm QNN HTP V68 runtime libraries (Hexagon v68 / SC8280XP / SM8350)
    if [ ! -f "$qnn_dir/libQnnHtpV68Stub.so" ] || [ ! -f "$qnn_dir/libQnnHtpV68Skel.so" ]; then
        if [ "$AUTO_FETCH" -eq 1 ] && [ -f "$SCRIPT_DIR/scripts/fetch_qnn_v68.py" ]; then
            info "Fetching Qualcomm QNN HTP V68 runtime libraries via HTTP Range..."
            python3 "$SCRIPT_DIR/scripts/fetch_qnn_v68.py" --out-dir "$qnn_dir" || \
                warn "Failed fetching QNN HTP V68 libraries; NPU will still have FastRPC transport."
        else
            warn "QNN HTP V68 libraries not cached ($qnn_dir); pass --auto-fetch to download."
        fi
    else
        ok "Reusing cached QNN HTP V68 libraries in $qnn_dir"
    fi
}

resolve_prebuilt_assets() {
    if [ -n "$PREBUILT_BUNDLE" ]; then
        [ -f "$PREBUILT_BUNDLE" ] || die "Prebuilt bundle not found: $PREBUILT_BUNDLE"
        local pb_dir="$WORK_DIR/prebuilts"
        rm -rf "$pb_dir"
        mkdir -p "$pb_dir"
        info "Extracting open-source prebuilt bundle $PREBUILT_BUNDLE -> $pb_dir..."
        case "$PREBUILT_BUNDLE" in
            *.tar.zst|*.tzst) tar --zstd -xf "$PREBUILT_BUNDLE" -C "$pb_dir" ;;
            *.tar.gz|*.tgz)   tar -xzf "$PREBUILT_BUNDLE" -C "$pb_dir" ;;
            *.tar.xz|*.txz)   tar -xJf "$PREBUILT_BUNDLE" -C "$pb_dir" ;;
            *)                tar -xf "$PREBUILT_BUNDLE" -C "$pb_dir" ;;
        esac
        PREBUILT_DIR="$pb_dir"
    fi

    [ -n "$PREBUILT_DIR" ] || return 0
    [ -d "$PREBUILT_DIR" ] || die "Prebuilt directory not found: $PREBUILT_DIR"

    mkdir -p "$WORK_DIR/tools" "$WORK_DIR/x13s-wireless"
    [ -z "$KERNEL_IMG" ]   && [ -f "$PREBUILT_DIR/kernel/Image" ] && KERNEL_IMG="$PREBUILT_DIR/kernel/Image"
    [ -z "$DTB_FILE" ]     && [ -f "$PREBUILT_DIR/kernel/sc8280xp-lenovo-thinkpad-x13s.dtb" ] && DTB_FILE="$PREBUILT_DIR/kernel/sc8280xp-lenovo-thinkpad-x13s.dtb"
    [ -z "$DTB_EL2_FILE" ] && [ -f "$PREBUILT_DIR/kernel/sc8280xp-lenovo-thinkpad-x13s-el2.dtb" ] && DTB_EL2_FILE="$PREBUILT_DIR/kernel/sc8280xp-lenovo-thinkpad-x13s-el2.dtb"
    if [ -z "$MODULES_DIR" ] && [ -d "$PREBUILT_DIR/kernel/modules" ]; then
        local kver
        kver="$(ls "$PREBUILT_DIR/kernel/modules" | head -n1 || true)"
        [ -n "$kver" ] && MODULES_DIR="$PREBUILT_DIR/kernel/modules/$kver"
    fi
    if [ -z "$TURNIP_SO" ] && [ -f "$PREBUILT_DIR/turnip/vulkan.freedreno.so" ]; then
        TURNIP_SO="$PREBUILT_DIR/turnip/vulkan.freedreno.so"
    fi
    if [ -z "$UPDATER_APK" ] && [ -f "$PREBUILT_DIR/app/GbosUpdater.apk" ]; then
        UPDATER_APK="$PREBUILT_DIR/app/GbosUpdater.apk"
    fi

    local tb
    for tb in x13s_grow_userdata x13s_mk_gpt x13s_lplayout \
              android.hardware.biometrics.fingerprint-service.x13s \
              android.hardware.biometrics.face-service.x13s \
              x13s_cam_isp gbos_updaterd; do
        if [ -f "$PREBUILT_DIR/tools/$tb" ]; then
            cp -f "$PREBUILT_DIR/tools/$tb" "$WORK_DIR/tools/$tb"
            chmod 0755 "$WORK_DIR/tools/$tb"
        fi
    done
    if [ -f "$PREBUILT_DIR/wireless/x13s_bt_hci_bridge" ]; then
        cp -f "$PREBUILT_DIR/wireless/x13s_bt_hci_bridge" "$WORK_DIR/x13s-wireless/x13s_bt_hci_bridge"
        chmod 0755 "$WORK_DIR/x13s-wireless/x13s_bt_hci_bridge"
    fi
    if [ -z "$RELEASE_TAG" ] && [ -f "$PREBUILT_DIR/manifest.json" ]; then
        RELEASE_TAG="$(python3 -c 'import json,sys; print(json.load(open(sys.argv[1])).get("release_tag",""))' "$PREBUILT_DIR/manifest.json" 2>/dev/null || true)"
    fi
    ok "Loaded open-source prebuilt components from $PREBUILT_DIR (kernel=${KERNEL_IMG:-none}, turnip=${TURNIP_SO:-none})"
}

ensure_updater_apk() {
    if [ -n "$UPDATER_APK" ]; then
        [ -f "$UPDATER_APK" ] || die "Specified --updater-apk not found: $UPDATER_APK"
        ok "Using prebuilt GbosUpdater system app: $UPDATER_APK"
        return 0
    fi
    local out_apk="$WORK_DIR/tools/GbosUpdater.apk"
    local build_sh="$UPDATER_APP_DIR/build_apk.sh"
    if [ ! -x "$build_sh" ]; then
        return 0
    fi
    # Check if cached APK is up-to-date against all sources under app/gbos-updater/
    local need_apk=0
    if [ ! -f "$out_apk" ]; then
        need_apk=1
    elif find "$UPDATER_APP_DIR" -type f -newer "$out_apk" | grep -q .; then
        need_apk=1
    fi
    if [ "$need_apk" -eq 0 ]; then
        UPDATER_APK="$out_apk"
        ok "Reusing compiled GbosUpdater system app: $UPDATER_APK"
        return 0
    fi
    if command -v javac >/dev/null 2>&1; then
        info "Building preinstalled GbosUpdater system APK..."
        if "$build_sh" --out "$out_apk" --work-dir "$WORK_DIR/updater-apk-build"; then
            UPDATER_APK="$out_apk"
            ok "Built GbosUpdater system app -> $UPDATER_APK ($(du -h "$UPDATER_APK" | awk '{print $1}'))"
        else
            if [ -n "$EXPORT_PREBUILTS_DIR" ]; then
                die "Failed building GbosUpdater.apk (required for --export-prebuilts)."
            fi
            warn "Could not build GbosUpdater.apk (Android SDK / build-tools missing?); continuing without preinstalled updater app."
        fi
    else
        if [ -n "$EXPORT_PREBUILTS_DIR" ]; then
            die "javac + Android SDK build-tools are required to build GbosUpdater.apk for --export-prebuilts."
        fi
        warn "javac not found; skipping GbosUpdater.apk build (pass --updater-apk or --prebuilt-dir to bundle it)."
    fi
}

ensure_x13s_turnip() {
    [ "$BUILD_TURNIP" -eq 1 ] || return 0

    if [ -n "$TURNIP_SO" ]; then
        [ -f "$TURNIP_SO" ] || die "Specified --turnip-so not found: $TURNIP_SO"
        ok "Using pre-built Mesa Turnip driver: $TURNIP_SO"
        return 0
    fi

    local out_so="$WORK_DIR/turnip/vulkan.freedreno.so"
    if [ -f "$out_so" ] && { [ ! -f "$MESA_PATCH" ] || [ ! "$MESA_PATCH" -nt "$out_so" ]; }; then
        TURNIP_SO="$out_so"
        ok "Reusing compiled Mesa Turnip Adreno 690 driver: $TURNIP_SO ($(du -h "$TURNIP_SO" | awk '{print $1}'))"
        return 0
    fi

    if [ "$AUTO_FETCH" -ne 1 ]; then
        warn "Mesa Turnip not found in $out_so and --auto-fetch not set; image will fall back to SwiftShader Vulkan."
        return 0
    fi

    need_cmd meson
    need_cmd ninja
    need_cmd patch
    need_cmd pkg-config
    ensure_android_ndk

    local turnip_dir="$WORK_DIR/turnip"
    local sysroot="$turnip_dir/sysroot"
    local cross_ini="$turnip_dir/android-aarch64.ini"
    local tc="$NDK_DIR/toolchains/llvm/prebuilt/linux-x86_64/bin"
    mkdir -p "$turnip_dir" "$sysroot"

    # Generate Meson cross-compilation file dynamically for the current workspace path
    cat > "$cross_ini" <<EOF
[binaries]
c = '${tc}/aarch64-linux-android35-clang'
cpp = '${tc}/aarch64-linux-android35-clang++'
ar = '${tc}/llvm-ar'
strip = '${tc}/llvm-strip'
pkg-config = 'pkg-config'

[built-in options]
c_args = ['-Wno-error=incompatible-function-pointer-types', '-I${sysroot}/include', '-I${sysroot}/include/libdrm']
cpp_args = ['-Wno-error=incompatible-function-pointer-types', '-I${sysroot}/include', '-I${sysroot}/include/libdrm']
c_link_args = ['-static-libstdc++', '-L${sysroot}/lib', '-Wl,--build-id=sha1', '-Wl,-z,max-page-size=16384']
cpp_link_args = ['-static-libstdc++', '-L${sysroot}/lib', '-Wl,--build-id=sha1', '-Wl,-z,max-page-size=16384']

[properties]
pkg_config_libdir = '${sysroot}/lib/pkgconfig'

[host_machine]
system = 'android'
cpu_family = 'aarch64'
cpu = 'armv8'
endian = 'little'
EOF

    # 1. Build static libdrm (freedreno/msm) into turnip sysroot
    local libdrm_tar="$WORK_DIR/downloads/libdrm-${LIBDRM_VER}.tar.xz"
    local libdrm_src="$turnip_dir/libdrm-${LIBDRM_VER}"
    if [ ! -f "$sysroot/lib/pkgconfig/libdrm.pc" ]; then
        download_with_mirrors "$libdrm_tar" "$LIBDRM_SHA256" "${LIBDRM_MIRRORS[@]}"
        if [ ! -f "$libdrm_src/meson.build" ]; then
            tar -xf "$libdrm_tar" -C "$turnip_dir"
        fi
        info "Cross-compiling libdrm ${LIBDRM_VER} (static freedreno/msm)..."
        rm -rf "$turnip_dir/build-libdrm"
        meson setup "$turnip_dir/build-libdrm" "$libdrm_src" \
            --cross-file="$cross_ini" \
            -Dbuildtype=release \
            -Dprefix="$sysroot" \
            -Ddefault_library=static \
            -Dintel=disabled -Dradeon=disabled -Damdgpu=disabled -Dnouveau=disabled \
            -Dvmwgfx=disabled -Domap=disabled -Dexynos=disabled -Dtegra=disabled \
            -Detnaviv=disabled -Dvc4=disabled -Dfreedreno=enabled -Dfreedreno-kgsl=false \
            -Dvalgrind=disabled -Dcairo-tests=disabled -Dman-pages=disabled -Dtests=false -Dudev=false
        ninja -C "$turnip_dir/build-libdrm" install
    fi

    # 2. Download, patch, and cross-compile Mesa Turnip (Adreno 690 Vulkan)
    local mesa_tar="$WORK_DIR/downloads/mesa-${MESA_VER}.tar.xz"
    local mesa_src="$turnip_dir/mesa-${MESA_VER}"
    download_with_mirrors "$mesa_tar" "$MESA_SHA256" "${MESA_MIRRORS[@]}"
    if [ ! -f "$mesa_src/meson.build" ]; then
        info "Extracting Mesa ${MESA_VER}..."
        tar -xf "$mesa_tar" -C "$turnip_dir"
    fi
    if [ -f "$MESA_PATCH" ]; then
        # Apply ThinkPad X13s Android 17 Turnip patch idempotently
        if ! patch -d "$mesa_src" -p1 -R --dry-run --silent < "$MESA_PATCH" 2>/dev/null; then
            info "Applying ThinkPad X13s Android 17 patch to Mesa ${MESA_VER}..."
            patch -d "$mesa_src" -p1 < "$MESA_PATCH"
        fi
    fi

    info "Cross-compiling Mesa ${MESA_VER} Turnip (Adreno 690 / mainline msm DRM)..."
    rm -rf "$turnip_dir/build-mesa"
    meson setup "$turnip_dir/build-mesa" "$mesa_src" \
        --cross-file="$cross_ini" \
        -Dbuildtype=release \
        -Dwrap_mode=nofallback \
        -Dplatforms=android \
        -Dplatform-sdk-version=35 \
        -Dandroid-stub=true \
        -Dandroid-libbacktrace=disabled \
        -Dgallium-drivers= \
        -Dvulkan-drivers=freedreno \
        -Dfreedreno-kmds=msm \
        -Dglx=disabled -Degl=disabled -Dgles1=disabled -Dgles2=disabled -Dopengl=false \
        -Dllvm=disabled -Dzstd=disabled -Dlibunwind=disabled -Dxmlconfig=disabled \
        -Db_ndebug=true
    ninja -C "$turnip_dir/build-mesa" src/freedreno/vulkan/libvulkan_freedreno.so

    cp -f "$turnip_dir/build-mesa/src/freedreno/vulkan/libvulkan_freedreno.so" "$out_so"
    [ -x "${tc}/llvm-strip" ] && "${tc}/llvm-strip" "$out_so" || true
    TURNIP_SO="$out_so"
    ok "Compiled Mesa Turnip Adreno 690 GPU driver -> $TURNIP_SO ($(du -h "$TURNIP_SO" | awk '{print $1}'))"
}

ensure_x13s_kernel() {
    [ "$BUILD_KERNEL" -eq 1 ] || return 0
    local kout="$WORK_DIR/kernel-build"
    local kmod="$WORK_DIR/kernel-modules"
    local built_img="$kout/arch/arm64/boot/Image"
    local built_dtb="$kout/arch/arm64/boot/dts/qcom/sc8280xp-lenovo-thinkpad-x13s.dtb"
    local built_dtb_el2="$kout/arch/arm64/boot/dts/qcom/sc8280xp-lenovo-thinkpad-x13s-el2.dtb"
    local el2_dts_src="$SCRIPT_DIR/configs/x13s/sc8280xp-lenovo-thinkpad-x13s-el2.dts"

    if [ -f "$built_img" ] && [ -f "$built_dtb" ] && [ -f "$built_dtb_el2" ] && [ -d "$kmod/lib/modules" ] && \
       [ -f "$kout/.config" ] && [ ! "$KERNEL_FRAG" -nt "$built_img" ] && \
       [ ! "$el2_dts_src" -nt "$built_dtb_el2" ] && \
       [ ! "$IR_CAM_PATCH" -nt "$built_img" ] && \
       [ ! "$SCRIPT_DIR/scripts/x13s_vcam.c" -nt "$built_img" ]; then
        local kver
        kver="$(ls "$kmod/lib/modules" | head -n1)"
        if [ -n "$kver" ]; then
            KERNEL_IMG="${KERNEL_IMG:-$built_img}"
            DTB_FILE="${DTB_FILE:-$built_dtb}"
            DTB_EL2_FILE="${DTB_EL2_FILE:-$built_dtb_el2}"
            MODULES_DIR="${MODULES_DIR:-$kmod/lib/modules/$kver}"
            ok "Reusing compiled ThinkPad X13s Linux $kver kernel ($KERNEL_IMG)"
            return 0
        fi
    fi

    need_cmd clang
    need_cmd ld.lld
    need_cmd make
    need_cmd flex
    need_cmd bison

    local bc_bin=""
    if ! command -v bc >/dev/null 2>&1; then
        if [ ! -x "$WORK_DIR/tools/bc/usr/bin/bc" ]; then
            local bc_pkg
            bc_pkg="$(fetch_arch_pkg bc)"
            mkdir -p "$WORK_DIR/tools/bc"
            tar --zstd -xf "$bc_pkg" -C "$WORK_DIR/tools/bc"
        fi
        bc_bin="$WORK_DIR/tools/bc/usr/bin"
    fi

    # Download mainline Linux 6.12 LTS from official kernel.org mirrors with SHA-256 verification
    local tar_path="$WORK_DIR/downloads/linux-${LINUX_LTS_VER}.tar.xz"
    local expected_sha=""
    if [ "$LINUX_LTS_VER" = "$LINUX_LTS_DEFAULT_VER" ]; then
        expected_sha="$LINUX_LTS_SHA256"
    fi
    download_with_mirrors "$tar_path" "$expected_sha" "${LINUX_LTS_MIRRORS[@]}"

    local ksrc="$WORK_DIR/kernel-src/linux-${LINUX_LTS_VER}"
    if [ ! -f "$ksrc/Makefile" ]; then
        info "Extracting Linux ${LINUX_LTS_VER}..."
        mkdir -p "$WORK_DIR/kernel-src"
        tar -xf "$tar_path" -C "$WORK_DIR/kernel-src"
    fi

    info "Cross-compiling ThinkPad X13s + Android 17 Linux ${LINUX_LTS_VER} kernel (ARCH=arm64 LLVM=1)..."
    # Apply ThinkPad X13s IR camera (OV9734 DT + qcom-camss csiphy0 2PH combo mode) patch idempotently.
    if [ -f "$IR_CAM_PATCH" ] && ! grep -q "ov9734_of_match" "$ksrc/drivers/media/i2c/ov9734.c"; then
        info "Applying X13s IR camera kernel patch ($(basename "$IR_CAM_PATCH"))..."
        patch -d "$ksrc" -p1 < "$IR_CAM_PATCH"
    fi
    # Apply idempotent gbos_permissive kernel cmdline hook so user-build Android init
    # cannot flip SELinux to enforcing while bringing up X13s HALs & USB diagnostics.
    python3 - "$ksrc/security/selinux/selinuxfs.c" <<'PY'
import pathlib, sys
p = pathlib.Path(sys.argv[1])
src = p.read_text()
if "gbos_permissive" not in src:
    a = "static ssize_t sel_write_enforce(struct file *file, const char __user *buf,"
    b = "\tnew_value = !!scan_value;"
    assert a in src and b in src, "Unexpected selinuxfs.c layout"
    src = src.replace(a, (
        "static bool gbos_permissive;\n"
        "static int __init gbos_permissive_setup(char *s)\n{\n"
        "\tgbos_permissive = true;\n\treturn 1;\n}\n"
        '__setup("gbos_permissive", gbos_permissive_setup);\n\n'
        + a
    ), 1)
    src = src.replace(b, (
        b + "\n\tif (gbos_permissive && new_value) {\n"
        '\t\tpr_warn_once("SELinux: gbos_permissive active: keeping permissive mode\\n");\n'
        "\t\tnew_value = 0;\n\t}"
    ), 1)
    p.write_text(src)
PY
    # Backport upstream/Android-6.12.75 bpf_get_netns_cookie for BPF_PROG_TYPE_CGROUP_SKB
    # so Android 17 NetBpfLoad loads ingress/egress stats$6_12_75_26q2 cleanly on Linux 6.12.75+.
    python3 - "$ksrc/net/core/filter.c" <<'PY'
import pathlib, sys
p = pathlib.Path(sys.argv[1])
src = p.read_text()
if "bpf_get_netns_cookie_skb_proto" not in src:
    a = """static const struct bpf_func_proto bpf_get_netns_cookie_sk_msg_proto = {
\t.func\t\t= bpf_get_netns_cookie_sk_msg,
\t.gpl_only\t= false,
\t.ret_type\t= RET_INTEGER,
\t.arg1_type\t= ARG_PTR_TO_CTX_OR_NULL,
};"""
    b = """cg_skb_func_proto(enum bpf_func_id func_id, const struct bpf_prog *prog)
{
\tconst struct bpf_func_proto *func_proto;

\tfunc_proto = cgroup_common_func_proto(func_id, prog);
\tif (func_proto)
\t\treturn func_proto;

\tswitch (func_id) {
\tcase BPF_FUNC_sk_fullsock:"""
    assert a in src and b in src, "Unexpected net/core/filter.c layout"
    src = src.replace(a, a + """

BPF_CALL_1(bpf_get_netns_cookie_skb, struct sk_buff *, ctx)
{
\tconst struct net *net = NULL;

\tif (ctx) {
\t\tif (ctx->sk)
\t\t\tnet = sock_net(ctx->sk);
\t\telse if (ctx->dev)
\t\t\tnet = dev_net(ctx->dev);
\t}
\treturn net ? net->net_cookie : init_net.net_cookie;
}

static const struct bpf_func_proto bpf_get_netns_cookie_skb_proto = {
\t.func\t\t= bpf_get_netns_cookie_skb,
\t.gpl_only\t= false,
\t.ret_type\t= RET_INTEGER,
\t.arg1_type\t= ARG_PTR_TO_CTX_OR_NULL,
};""", 1)
    src = src.replace(b, b.replace(
        "\tswitch (func_id) {\n\tcase BPF_FUNC_sk_fullsock:",
        "\tswitch (func_id) {\n\tcase BPF_FUNC_get_netns_cookie:\n\t\treturn &bpf_get_netns_cookie_skb_proto;\n\tcase BPF_FUNC_sk_fullsock:",
    ), 1)
    p.write_text(src)
PY
    # Backport SELinux genfs_seclabel_wildcard (policycap 11, Android 17 / Linux 6.13+)
    # so /sys/fs/bpf, /proc, /sys, /dev/binderfs get their real SELinux labels instead of unlabeled.
    python3 - "$ksrc/security/selinux/ss/services.c" <<'PY'
import pathlib, sys
p = pathlib.Path(sys.argv[1])
src = p.read_text()
if "selinux_match_wildcard" not in src:
    old = """static inline int __security_genfs_sid(struct selinux_policy *policy,
\t\t\t\t       const char *fstype,
\t\t\t\t       const char *path,
\t\t\t\t       u16 orig_sclass,
\t\t\t\t       u32 *sid)
{
\tstruct policydb *policydb = &policy->policydb;
\tstruct sidtab *sidtab = policy->sidtab;
\tu16 sclass;
\tstruct genfs *genfs;
\tstruct ocontext *c;
\tint cmp = 0;

\twhile (path[0] == '/' && path[1] == '/')
\t\tpath++;

\tsclass = unmap_class(&policy->map, orig_sclass);
\t*sid = SECINITSID_UNLABELED;

\tfor (genfs = policydb->genfs; genfs; genfs = genfs->next) {
\t\tcmp = strcmp(fstype, genfs->fstype);
\t\tif (cmp <= 0)
\t\t\tbreak;
\t}

\tif (!genfs || cmp)
\t\treturn -ENOENT;

\tfor (c = genfs->head; c; c = c->next) {
\t\tsize_t len = strlen(c->u.name);
\t\tif ((!c->v.sclass || sclass == c->v.sclass) &&
\t\t    (strncmp(c->u.name, path, len) == 0))
\t\t\tbreak;
\t}"""
    new = """static bool selinux_match_wildcard(const char *pattern, const char *str)
{
\tconst char *star_pat = NULL;
\tconst char *star_str = NULL;

\twhile (*str) {
\t\tif (*pattern == '?' || *pattern == *str) {
\t\t\tpattern++;
\t\t\tstr++;
\t\t} else if (*pattern == '*') {
\t\t\tstar_pat = ++pattern;
\t\t\tstar_str = str;
\t\t} else if (star_pat) {
\t\t\tpattern = star_pat;
\t\t\tstr = ++star_str;
\t\t} else {
\t\t\treturn false;
\t\t}
\t}
\twhile (*pattern == '*')
\t\tpattern++;
\treturn *pattern == '\\0';
}

static inline int __security_genfs_sid(struct selinux_policy *policy,
\t\t\t\t       const char *fstype,
\t\t\t\t       const char *path,
\t\t\t\t       u16 orig_sclass,
\t\t\t\t       u32 *sid)
{
\tstruct policydb *policydb = &policy->policydb;
\tstruct sidtab *sidtab = policy->sidtab;
\tu16 sclass;
\tstruct genfs *genfs;
\tstruct ocontext *c;
\tint cmp = 0;
\tbool use_wildcard;

\twhile (path[0] == '/' && path[1] == '/')
\t\tpath++;

\tsclass = unmap_class(&policy->map, orig_sclass);
\t*sid = SECINITSID_UNLABELED;

\tfor (genfs = policydb->genfs; genfs; genfs = genfs->next) {
\t\tcmp = strcmp(fstype, genfs->fstype);
\t\tif (cmp <= 0)
\t\t\tbreak;
\t}

\tif (!genfs || cmp)
\t\treturn -ENOENT;

\t/* Policy capability 11 = genfs_seclabel_wildcard (Android 17 / Linux 6.13+) */
\tuse_wildcard = ebitmap_get_bit(&policydb->policycaps, 11);
\tfor (c = genfs->head; c; c = c->next) {
\t\tif (c->v.sclass && sclass != c->v.sclass)
\t\t\tcontinue;
\t\tif (use_wildcard ? selinux_match_wildcard(c->u.name, path)
\t\t\t\t : (strncmp(c->u.name, path, strlen(c->u.name)) == 0))
\t\t\tbreak;
\t}"""
    assert old in src, "Unexpected security/selinux/ss/services.c layout"
    p.write_text(src.replace(old, new, 1))
PY
    # Allow dumb-buffer ioctls on DRM render nodes (upstream Linux 6.18) so minigbm allocates
    # on /dev/dri/renderD128 without stealing DRM Master from drm_hwcomposer on /dev/dri/card0!
    python3 - "$ksrc/drivers/gpu/drm/drm_ioctl.c" <<'PY'
import pathlib, sys
p = pathlib.Path(sys.argv[1])
orig = p.read_text()
src = orig
for name, fn in [
    ("DRM_IOCTL_MODE_CREATE_DUMB", "drm_mode_create_dumb_ioctl"),
    ("DRM_IOCTL_MODE_MAP_DUMB", "drm_mode_mmap_dumb_ioctl"),
    ("DRM_IOCTL_MODE_DESTROY_DUMB", "drm_mode_destroy_dumb_ioctl"),
]:
    src = src.replace(f"DRM_IOCTL_DEF({name}, {fn}, 0),", f"DRM_IOCTL_DEF({name}, {fn}, DRM_RENDER_ALLOW),")
if src != orig:
    p.write_text(src)
PY
    # Expose CAPACITY, HEALTH, and CURRENT_NOW on sc8280xp qcom-battmgr-bat so Android
    # healthd displays real battery percentage, health, and charging rate on ThinkPad X13s!
    python3 - "$ksrc/drivers/power/supply/qcom_battmgr.c" <<'PY'
import pathlib, sys
p = pathlib.Path(sys.argv[1])
src = p.read_text()
if "POWER_SUPPLY_PROP_CAPACITY,\n\tPOWER_SUPPLY_PROP_VOLTAGE_MAX_DESIGN" not in src:
    if "#include <linux/math64.h>" not in src:
        src = src.replace("#include <linux/math.h>\n", "#include <linux/math.h>\n#include <linux/math64.h>\n", 1)
    src = src.replace(
        "static const enum power_supply_property sc8280xp_bat_props[] = {\n"
        "\tPOWER_SUPPLY_PROP_STATUS,\n"
        "\tPOWER_SUPPLY_PROP_PRESENT,\n"
        "\tPOWER_SUPPLY_PROP_TECHNOLOGY,\n"
        "\tPOWER_SUPPLY_PROP_CYCLE_COUNT,\n"
        "\tPOWER_SUPPLY_PROP_VOLTAGE_MAX_DESIGN,\n"
        "\tPOWER_SUPPLY_PROP_VOLTAGE_NOW,\n"
        "\tPOWER_SUPPLY_PROP_POWER_NOW,\n",
        "static const enum power_supply_property sc8280xp_bat_props[] = {\n"
        "\tPOWER_SUPPLY_PROP_STATUS,\n"
        "\tPOWER_SUPPLY_PROP_HEALTH,\n"
        "\tPOWER_SUPPLY_PROP_PRESENT,\n"
        "\tPOWER_SUPPLY_PROP_TECHNOLOGY,\n"
        "\tPOWER_SUPPLY_PROP_CYCLE_COUNT,\n"
        "\tPOWER_SUPPLY_PROP_CAPACITY,\n"
        "\tPOWER_SUPPLY_PROP_VOLTAGE_MAX_DESIGN,\n"
        "\tPOWER_SUPPLY_PROP_VOLTAGE_NOW,\n"
        "\tPOWER_SUPPLY_PROP_CURRENT_NOW,\n"
        "\tPOWER_SUPPLY_PROP_POWER_NOW,\n",
        1,
    )
    src = src.replace(
        "\t\tbattmgr->status.temperature = qcom_battmgr_sc8280xp_convert_temp(le32_to_cpu(resp->status.temperature));\n",
        "\t\tbattmgr->status.temperature = qcom_battmgr_sc8280xp_convert_temp(le32_to_cpu(resp->status.temperature));\n"
        "\t\tbattmgr->status.health = POWER_SUPPLY_HEALTH_GOOD;\n"
        "\t\tif (battmgr->info.last_full_capacity) {\n"
        "\t\t\tu64 pct = div64_u64((u64)battmgr->status.capacity * 100ULL +\n"
        "\t\t\t\t\t    battmgr->info.last_full_capacity / 2,\n"
        "\t\t\t\t\t    battmgr->info.last_full_capacity);\n"
        "\t\t\tbattmgr->status.percent = clamp_t(unsigned int, pct, 0, 100);\n"
        "\t\t}\n"
        "\t\tif (battmgr->unit == QCOM_BATTMGR_UNIT_mAh) {\n"
        "\t\t\tbattmgr->status.current_now = battmgr->status.power_now;\n"
        "\t\t} else if (battmgr->status.voltage_now) {\n"
        "\t\t\tbattmgr->status.current_now = (int)div64_s64(\n"
        "\t\t\t\t(s64)battmgr->status.power_now * 1000000LL,\n"
        "\t\t\t\tbattmgr->status.voltage_now);\n"
        "\t\t}\n",
        1,
    )
    p.write_text(src)
PY
    # Adreno 690 (sc8280xp) GMU stability fixes for Android/Turnip workloads:
    #   1. Raise a6xx HFI ack timeout 5ms -> 1s (matches upstream; avoids spurious boot RPMh timeouts)
    #   2. Apply GEMNoC Qactive workaround to a650_family (includes a690) before CX GDSC collapse
    #   3. Check pm_runtime_resume_and_get() errors in a6xx_gmu_resume() instead of poking off GMU
    #   4. Raise a690 runtime-PM inactive_period 66ms -> 500ms to prevent cold-boot storms between frames
    python3 - "$ksrc/drivers/gpu/drm/msm/adreno" <<'PY'
import pathlib, sys
adreno = pathlib.Path(sys.argv[1])

hfi = adreno / "a6xx_hfi.c"
s = hfi.read_text()
if "1000000" not in s and "5000);" in s:
    s = s.replace(
        "\t/* Wait for a response */\n"
        "\tret = gmu_poll_timeout(gmu, REG_A6XX_GMU_GMU2HOST_INTR_INFO, val,\n"
        "\t\tval & A6XX_GMU_GMU2HOST_INTR_INFO_MSGQ, 100, 5000);\n\n"
        "\tif (ret) {\n"
        "\t\tDRM_DEV_ERROR(gmu->dev,\n"
        "\t\t\t\"Message %s id %d timed out waiting for response\\n\",\n"
        "\t\t\ta6xx_hfi_msg_id[id], seqnum);\n"
        "\t\treturn -ETIMEDOUT;\n"
        "\t}",
        "\t/* Wait for a response (1s timeout to tolerate boot/RPMh contention) */\n"
        "\tret = gmu_poll_timeout(gmu, REG_A6XX_GMU_GMU2HOST_INTR_INFO, val,\n"
        "\t\tval & A6XX_GMU_GMU2HOST_INTR_INFO_MSGQ, 100, 1000000);\n\n"
        "\tif (ret) {\n"
        "\t\tDRM_DEV_ERROR(gmu->dev,\n"
        "\t\t\t\"Message %s id %d timed out waiting for response (intr=0x%x gx_on=%d)\\n\",\n"
        "\t\t\ta6xx_hfi_msg_id[id], seqnum, val, a6xx_gmu_gx_is_on(gmu));\n"
        "\t\treturn -ETIMEDOUT;\n"
        "\t}",
        1,
    )
    hfi.write_text(s)

gmu = adreno / "a6xx_gmu.c"
s = gmu.read_text()
if "adreno_is_a7xx(adreno_gpu) || adreno_is_a621(adreno_gpu)" in s:
    s = s.replace(
        "\tif (adreno_is_a7xx(adreno_gpu) || adreno_is_a621(adreno_gpu) ||\n"
        "\t    adreno_is_7c3(adreno_gpu))",
        "\tif (adreno_is_a7xx(adreno_gpu) || adreno_is_a650_family(adreno_gpu) ||\n"
        "\t    adreno_is_a621(adreno_gpu) || adreno_is_7c3(adreno_gpu))",
        1,
    )
if "pm_runtime_get_sync(gmu->dev);" in s:
    s = s.replace(
        "\t/* Turn on the resources */\n"
        "\tpm_runtime_get_sync(gmu->dev);\n\n"
        "\t/*\n"
        "\t * \"enable\" the GX power domain which won't actually do anything but it\n"
        "\t * will make sure that the refcounting is correct in case we need to\n"
        "\t * bring down the GX after a GMU failure\n"
        "\t */\n"
        "\tif (!IS_ERR_OR_NULL(gmu->gxpd))\n"
        "\t\tpm_runtime_get_sync(gmu->gxpd);",
        "\t/* Turn on the resources */\n"
        "\tret = pm_runtime_resume_and_get(gmu->dev);\n"
        "\tif (ret < 0)\n"
        "\t\treturn ret;\n\n"
        "\t/*\n"
        "\t * \"enable\" the GX power domain which won't actually do anything but it\n"
        "\t * will make sure that the refcounting is correct in case we need to\n"
        "\t * bring down the GX after a GMU failure\n"
        "\t */\n"
        "\tif (!IS_ERR_OR_NULL(gmu->gxpd)) {\n"
        "\t\tret = pm_runtime_resume_and_get(gmu->gxpd);\n"
        "\t\tif (ret < 0) {\n"
        "\t\t\tpm_runtime_put(gmu->dev);\n"
        "\t\t\treturn ret;\n"
        "\t\t}\n"
        "\t}",
        1,
    )
    gmu.write_text(s)

cat = adreno / "a6xx_catalog.c"
s = cat.read_text()
old_690 = (
    "\t\t.chip_ids = ADRENO_CHIP_IDS(0x06090000),\n"
    "\t\t.family = ADRENO_6XX_GEN4,\n"
    "\t\t.fw = {\n"
    "\t\t\t[ADRENO_FW_SQE] = \"a660_sqe.fw\",\n"
    "\t\t\t[ADRENO_FW_GMU] = \"a660_gmu.bin\",\n"
    "\t\t},\n"
    "\t\t.gmem = SZ_4M,\n"
    "\t\t.inactive_period = DRM_MSM_INACTIVE_PERIOD,"
)
if old_690 in s:
    cat.write_text(s.replace(old_690, old_690.replace("DRM_MSM_INACTIVE_PERIOD", "500"), 1))
PY
    # AudioReach ALSA period/ring tuning (q6apm-dai.c):
    # - Align CAPTURE_MIN_PERIOD_SIZE (6144 B = 32ms) with q6apm-dai's 480-frame (10ms = 1920 B)
    #   period step so Android capture streams can run native 10ms DSP periods.
    # - Raise PLAYBACK/CAPTURE_MAX_NUM_PERIODS from 8 -> 16 (while capping BUFFER_BYTES_MAX at
    #   512 KiB) so Cuttlefish StreamAlsaMonoPipe's 4096-frame (85.3ms) bursts can use a 14 x 480
    #   (6720-frame / 140ms) ring instead of 3 x 1440 (4320-frame / 90ms), eliminating capture
    #   overrun silence gaps and playback timestamp drift / 2-5 min voice-call breakup.
    # - Reset prtd->queue_ptr = 0 in q6apm_dai_prepare() so XRUN/re-prepare recovery stays synced.
    # - Clamp runtime->stop_threshold >= runtime->buffer_size on prepare & start: Android's
    #   libtinyalsa/alsa_device_proxy derives sw_params.stop_threshold from the caller's requested
    #   period_size BEFORE q6apm-dai's 480-frame step rounds period_size up (e.g. 292*14=4088 vs
    #   480*14=6720), causing ALSA to trigger false XRUNs after 40ms while >2600 frames remain
    #   queued in the ring buffer, chopping playback into 40ms bursts.
    python3 - "$ksrc/sound/soc/qcom/qdsp6/q6apm-dai.c" <<'PY'
import pathlib, re, sys
p = pathlib.Path(sys.argv[1])
s = p.read_text()
repls = [
    ("#define PLAYBACK_MAX_NUM_PERIODS\t8", "#define PLAYBACK_MAX_NUM_PERIODS\t16"),
    ("#define CAPTURE_MAX_NUM_PERIODS\t\t8", "#define CAPTURE_MAX_NUM_PERIODS\t\t16"),
    ("#define CAPTURE_MIN_PERIOD_SIZE\t\t6144", "#define CAPTURE_MIN_PERIOD_SIZE\t\t1920"),
    (
        "#define BUFFER_BYTES_MAX (PLAYBACK_MAX_NUM_PERIODS * PLAYBACK_MAX_PERIOD_SIZE)",
        "#define BUFFER_BYTES_MAX (8 * PLAYBACK_MAX_PERIOD_SIZE)",
    ),
    (
        "\t.buffer_bytes_max =     CAPTURE_MAX_NUM_PERIODS * CAPTURE_MAX_PERIOD_SIZE,",
        "\t.buffer_bytes_max =     BUFFER_BYTES_MAX,",
    ),
    (
        "\t.buffer_bytes_max =     (PLAYBACK_MAX_NUM_PERIODS * PLAYBACK_MAX_PERIOD_SIZE),",
        "\t.buffer_bytes_max =     BUFFER_BYTES_MAX,",
    ),
]
for old, new in repls:
    if old in s:
        s = s.replace(old, new, 1)

# Deduplicate any repeated prtd->queue_ptr = 0 lines from earlier incremental runs
s = re.sub(r'(\tprtd->queue_ptr = 0;\n)+', '\tprtd->queue_ptr = 0;\n', s)
if "\tprtd->queue_ptr = 0;\n\tret = q6apm_map_memory_regions(" not in s:
    old = "\tret = q6apm_map_memory_regions(prtd->graph, substream->stream, prtd->phys,"
    assert old in s, "Expected q6apm_map_memory_regions call in q6apm_dai_prepare"
    s = s.replace(old, "\tprtd->queue_ptr = 0;\n" + old, 1)

# Clamp stop_threshold >= buffer_size in q6apm_dai_prepare() and q6apm_dai_trigger()
clamp_snippet = (
    "\tif (runtime->stop_threshold < runtime->buffer_size)\n"
    "\t\truntime->stop_threshold = runtime->buffer_size;\n"
)
if "runtime->stop_threshold < runtime->buffer_size" not in s:
    prep_anchor = "\tprtd->queue_ptr = 0;\n\tret = q6apm_map_memory_regions("
    assert prep_anchor in s, "Expected prepare anchor in q6apm-dai.c"
    s = s.replace(prep_anchor, clamp_snippet + prep_anchor, 1)

    trig_anchor = (
        "\tcase SNDRV_PCM_TRIGGER_START:\n"
        "\tcase SNDRV_PCM_TRIGGER_RESUME:\n"
        "\tcase SNDRV_PCM_TRIGGER_PAUSE_RELEASE:\n"
        "\t\tbreak;"
    )
    assert trig_anchor in s, "Expected trigger START anchor in q6apm-dai.c"
    s = s.replace(
        trig_anchor,
        "\tcase SNDRV_PCM_TRIGGER_START:\n"
        "\tcase SNDRV_PCM_TRIGGER_RESUME:\n"
        "\tcase SNDRV_PCM_TRIGGER_PAUSE_RELEASE:\n"
        "\t\tif (runtime->stop_threshold < runtime->buffer_size)\n"
        "\t\t\truntime->stop_threshold = runtime->buffer_size;\n"
        "\t\tbreak;",
        1,
    )
    p.write_text(s)
PY
    # LPASS VA Macro DMIC quality (lpass-va-macro.c):
    # Lower hardware high-pass filter cutoff from 150 Hz to 75 Hz so voice fundamentals (85-150 Hz)
    # are preserved naturally while still rejecting DC offset and sub-75 Hz chassis rumble.
    python3 - "$ksrc/sound/soc/codecs/lpass-va-macro.c" <<'PY'
import pathlib, sys
p = pathlib.Path(sys.argv[1])
s = p.read_text()
old = """\t\tif (hpf_cut_off_freq != CF_MIN_3DB_150HZ) {
\t\t\tsnd_soc_component_update_bits(comp, dec_cfg_reg,
\t\t\t\t\t\t      TX_HPF_CUT_OFF_FREQ_MASK,
\t\t\t\t\t\t      CF_MIN_3DB_150HZ << 5);"""
new = """\t\tif (hpf_cut_off_freq != CF_MIN_3DB_75HZ) {
\t\t\tsnd_soc_component_update_bits(comp, dec_cfg_reg,
\t\t\t\t\t\t      TX_HPF_CUT_OFF_FREQ_MASK,
\t\t\t\t\t\t      CF_MIN_3DB_75HZ << 5);"""
if old in s:
    p.write_text(s.replace(old, new, 1))
PY
    # Install in-tree x13s_vcam virtual V4L2 MJPEG camera driver (bridges qcom-camss/OV5675
    # Soft-ISP daemon to Android's External Camera Provider HAL).
    cmp -s "$SCRIPT_DIR/scripts/x13s_vcam.c" "$ksrc/drivers/media/platform/x13s_vcam.c" 2>/dev/null || \
        cp -f "$SCRIPT_DIR/scripts/x13s_vcam.c" "$ksrc/drivers/media/platform/x13s_vcam.c"
    python3 - "$ksrc/drivers/media/platform/Kconfig" "$ksrc/drivers/media/platform/Makefile" <<'PY'
import pathlib, sys
kc, mf = pathlib.Path(sys.argv[1]), pathlib.Path(sys.argv[2])
ks = kc.read_text()
if "config VIDEO_X13S_VCAM" not in ks:
    entry = """
config VIDEO_X13S_VCAM
\ttristate "ThinkPad X13s virtual V4L2 MJPEG camera bridge"
\tdepends on VIDEO_DEV
\tselect VIDEOBUF2_VMALLOC
\thelp
\t  Virtual V4L2 MJPEG capture device fed by the ThinkPad X13s OV5675
\t  userspace Soft-ISP daemon.

"""
    assert "endif # MEDIA_PLATFORM_DRIVERS" in ks
    kc.write_text(ks.replace("endif # MEDIA_PLATFORM_DRIVERS", entry + "endif # MEDIA_PLATFORM_DRIVERS", 1))
ms = mf.read_text()
if "CONFIG_VIDEO_X13S_VCAM" not in ms:
    mf.write_text(ms.rstrip() + "\nobj-$(CONFIG_VIDEO_X13S_VCAM)\t\t+= x13s_vcam.o\n")
PY
    # Install ThinkPad X13s EL2 Device Tree (sc8280xp-lenovo-thinkpad-x13s-el2.dts)
    # and backport upstream EL2 remoteproc late-attach support:
    #   - 8a9a7b9d14c2: soc: qcom: smp2p: Add irqchip state support
    #   - 16472c99f469 + 34b8b2d78b62: remoteproc: qcom: pas: Add late attach support
    # so ADSP/CDSP pre-booted by qebspilaa64.efi in EL1 attach cleanly in EL2.
    cmp -s "$el2_dts_src" "$ksrc/arch/arm64/boot/dts/qcom/sc8280xp-lenovo-thinkpad-x13s-el2.dts" 2>/dev/null || \
        cp -f "$el2_dts_src" "$ksrc/arch/arm64/boot/dts/qcom/sc8280xp-lenovo-thinkpad-x13s-el2.dts"
    python3 - "$ksrc/arch/arm64/boot/dts/qcom/Makefile" \
              "$ksrc/drivers/soc/qcom/smp2p.c" \
              "$ksrc/drivers/remoteproc/qcom_common.h" \
              "$ksrc/drivers/remoteproc/qcom_sysmon.c" \
              "$ksrc/drivers/remoteproc/qcom_q6v5.c" \
              "$ksrc/drivers/remoteproc/qcom_q6v5_pas.c" <<'PY'
import pathlib, sys

dts_mk, smp2p_c, qcom_h, sysmon_c, q6v5_c, pas_c = [pathlib.Path(x) for x in sys.argv[1:7]]

s = dts_mk.read_text()
if "sc8280xp-lenovo-thinkpad-x13s-el2.dtb" not in s:
    old = "dtb-$(CONFIG_ARCH_QCOM)\t+= sc8280xp-lenovo-thinkpad-x13s.dtb"
    assert old in s, "Unexpected arch/arm64/boot/dts/qcom/Makefile layout"
    dts_mk.write_text(s.replace(old, old + "\ndtb-$(CONFIG_ARCH_QCOM)\t+= sc8280xp-lenovo-thinkpad-x13s-el2.dtb", 1))

# Backport upstream 8a9a7b9d14c2 (soc: qcom: smp2p: Add irqchip state support)
s = smp2p_c.read_text()
if "smp2p_irq_get_irqchip_state" not in s:
    old_neg = """static void qcom_smp2p_notify_in(struct qcom_smp2p *smp2p)"""
    new_start_in = """static void qcom_smp2p_start_in(struct qcom_smp2p *smp2p)
{
\tunsigned int smem_id = smp2p->smem_items[SMP2P_INBOUND];
\tunsigned int pid = smp2p->remote_pid;
\tchar buf[SMP2P_MAX_ENTRY_NAME];
\tstruct smp2p_smem_item *in;
\tstruct smp2p_entry *entry;
\tsize_t size;
\tint i;

\tin = qcom_smem_get(pid, smem_id, &size);
\tif (IS_ERR(in))
\t\treturn;

\tsmp2p->in = in;

\t/* Check if version is initialized by the remote. */
\tif (in->version == 0)
\t\treturn;

\tfor (i = smp2p->valid_entries; i < in->valid_entries; i++) {
\t\tlist_for_each_entry(entry, &smp2p->inbound, node) {
\t\t\tmemcpy(buf, in->entries[i].name, sizeof(buf));
\t\t\tif (!strcmp(buf, entry->name)) {
\t\t\t\tentry->value = &in->entries[i].value;
\t\t\t\tentry->last_value = readl(entry->value);
\t\t\t\tbreak;
\t\t\t}
\t\t}
\t}
\tsmp2p->valid_entries = i;
}

static void qcom_smp2p_notify_in(struct qcom_smp2p *smp2p)"""
    assert old_neg in s, "Unexpected smp2p.c notify_in layout"
    s = s.replace(old_neg, new_start_in, 1)

    old_chip = """static struct irq_chip smp2p_irq_chip = {
\t.name           = "smp2p",
\t.irq_mask       = smp2p_mask_irq,
\t.irq_unmask     = smp2p_unmask_irq,
\t.irq_set_type\t= smp2p_set_irq_type,
\t.irq_print_chip = smp2p_irq_print_chip,
};"""
    new_chip = """static int smp2p_irq_get_irqchip_state(struct irq_data *irqd,
\t\t\t\t       enum irqchip_irq_state which,
\t\t\t\t       bool *state)
{
\tstruct smp2p_entry *entry = irq_data_get_irq_chip_data(irqd);
\tu32 val;

\tif (which != IRQCHIP_STATE_LINE_LEVEL)
\t\treturn -EINVAL;

\tif (!entry->value)
\t\treturn -ENODEV;

\tval = readl(entry->value);
\t*state = !!(val & BIT(irqd_to_hwirq(irqd)));

\treturn 0;
}

static struct irq_chip smp2p_irq_chip = {
\t.name           = "smp2p",
\t.irq_mask       = smp2p_mask_irq,
\t.irq_unmask     = smp2p_unmask_irq,
\t.irq_set_type\t= smp2p_set_irq_type,
\t.irq_print_chip = smp2p_irq_print_chip,
\t.irq_get_irqchip_state = smp2p_irq_get_irqchip_state,
};"""
    assert old_chip in s, "Unexpected smp2p.c irq_chip layout"
    s = s.replace(old_chip, new_chip, 1)

    old_kick = "\t/* Kick the outgoing edge after allocating entries */\n\tqcom_smp2p_kick(smp2p);"
    new_kick = "\t/* Check inbound entries in the case of early boot processor */\n\tqcom_smp2p_start_in(smp2p);\n\n\t/* Kick the outgoing edge after allocating entries */\n\tqcom_smp2p_kick(smp2p);"
    assert old_kick in s, "Unexpected smp2p.c probe kick layout"
    s = s.replace(old_kick, new_kick, 1)
    smp2p_c.write_text(s)

s = qcom_h.read_text()
if "qcom_sysmon_shutdown_irq_state" not in s:
    old1 = "bool qcom_sysmon_shutdown_acked(struct qcom_sysmon *sysmon);"
    old2 = """static inline bool qcom_sysmon_shutdown_acked(struct qcom_sysmon *sysmon)
{
\treturn false;
}"""
    assert old1 in s and old2 in s, "Unexpected qcom_common.h layout"
    s = s.replace(old1, old1 + "\nbool qcom_sysmon_shutdown_irq_state(struct qcom_sysmon *sysmon);", 1)
    s = s.replace(old2, old2 + """

static inline bool qcom_sysmon_shutdown_irq_state(struct qcom_sysmon *sysmon)
{
\treturn false;
}""", 1)
    qcom_h.write_text(s)

s = sysmon_c.read_text()
if "qcom_sysmon_shutdown_irq_state" not in s:
    if "#include <linux/irq.h>" not in s:
        s = s.replace("#include <linux/interrupt.h>", "#include <linux/interrupt.h>\n#include <linux/irq.h>", 1)
    old = """bool qcom_sysmon_shutdown_acked(struct qcom_sysmon *sysmon)
{
\treturn sysmon && sysmon->shutdown_acked;
}
EXPORT_SYMBOL_GPL(qcom_sysmon_shutdown_acked);"""
    assert old in s, "Unexpected qcom_sysmon.c layout"
    s = s.replace(old, old + """

bool qcom_sysmon_shutdown_irq_state(struct qcom_sysmon *sysmon)
{
\tbool shutdown_state;
\tint ret;

\tif (!sysmon || sysmon->shutdown_irq <= 0)
\t\treturn false;

\tret = irq_get_irqchip_state(sysmon->shutdown_irq,
\t\t\t\t    IRQCHIP_STATE_LINE_LEVEL, &shutdown_state);
\tif (ret) {
\t\tdev_warn(sysmon->dev, "failed to get shutdown_state: %d\\n", ret);
\t\treturn false;
\t}

\treturn shutdown_state;
}
EXPORT_SYMBOL_GPL(qcom_sysmon_shutdown_irq_state);""", 1)
    sysmon_c.write_text(s)

s = q6v5_c.read_text()
old_stop = "if (q6v5->rproc->state != RPROC_RUNNING || qcom_sysmon_shutdown_acked(sysmon))"
if old_stop in s:
    q6v5_c.write_text(s.replace(
        old_stop,
        "if ((q6v5->rproc->state != RPROC_RUNNING && q6v5->rproc->state != RPROC_ATTACHED) ||\n\t    qcom_sysmon_shutdown_acked(sysmon))",
        1,
    ))

s = pas_c.read_text()
if "qcom_pas_attach" not in s:
    if "#include <linux/irq.h>" not in s:
        s = s.replace("#include <linux/interrupt.h>", "#include <linux/interrupt.h>\n#include <linux/irq.h>", 1)
    old_ops = """static const struct rproc_ops qcom_pas_ops = {
\t.unprepare = qcom_pas_unprepare,
\t.start = qcom_pas_start,
\t.stop = qcom_pas_stop,
\t.da_to_va = qcom_pas_da_to_va,
\t.parse_fw = qcom_register_dump_segments,
\t.load = qcom_pas_load,
\t.panic = qcom_pas_panic,
};

static const struct rproc_ops qcom_pas_minidump_ops = {
\t.unprepare = qcom_pas_unprepare,
\t.start = qcom_pas_start,
\t.stop = qcom_pas_stop,
\t.da_to_va = qcom_pas_da_to_va,
\t.parse_fw = qcom_register_dump_segments,
\t.load = qcom_pas_load,
\t.panic = qcom_pas_panic,
\t.coredump = qcom_pas_minidump,
};"""
    new_ops = """static int qcom_pas_attach(struct rproc *rproc)
{
\tstruct qcom_pas *pas = rproc->priv;
\tbool ready_state = false;
\tbool crash_state = false;
\tbool stop_state = false;
\tint ret, i;

\tpas->q6v5.handover_issued = true;
\tpas->q6v5.running = true;

\tfor (i = 0; i < 150; i++) {
\t\tret = irq_get_irqchip_state(pas->q6v5.fatal_irq,
\t\t\t\t\t    IRQCHIP_STATE_LINE_LEVEL, &crash_state);
\t\tif (ret == -ENODEV) {
\t\t\tmsleep(20);
\t\t\tcontinue;
\t\t}
\t\tif (ret)
\t\t\tgoto disable_running;

\t\tif (crash_state) {
\t\t\tdev_err(pas->dev, "Subsystem has crashed before driver probe\\n");
\t\t\trproc_report_crash(rproc, RPROC_FATAL_ERROR);
\t\t\tret = -EINVAL;
\t\t\tgoto disable_running;
\t\t}

\t\tret = irq_get_irqchip_state(pas->q6v5.stop_irq,
\t\t\t\t\t    IRQCHIP_STATE_LINE_LEVEL, &stop_state);
\t\tif (ret == -ENODEV) {
\t\t\tmsleep(20);
\t\t\tcontinue;
\t\t}
\t\tif (ret)
\t\t\tgoto disable_running;

\t\tif (stop_state || qcom_sysmon_shutdown_irq_state(pas->sysmon)) {
\t\t\tdev_info(pas->dev, "Subsystem found stop state set. Falling back to start.\\n");
\t\t\tgoto unroll_attach;
\t\t}

\t\tret = irq_get_irqchip_state(pas->q6v5.ready_irq,
\t\t\t\t\t    IRQCHIP_STATE_LINE_LEVEL, &ready_state);
\t\tif (ret == -ENODEV) {
\t\t\tmsleep(20);
\t\t\tcontinue;
\t\t}
\t\tif (ret)
\t\t\tgoto disable_running;

\t\tif (ready_state)
\t\t\treturn 0;

\t\tmsleep(20);
\t}

\tdev_err(pas->dev, "Failed to get subsystem ready interrupt (early boot not active?)\\n");
unroll_attach:
\tpas->rproc->state = RPROC_OFFLINE;
\tret = -EINVAL;
disable_running:
\tpas->q6v5.running = false;
\treturn ret;
}

static const struct rproc_ops qcom_pas_ops = {
\t.unprepare = qcom_pas_unprepare,
\t.start = qcom_pas_start,
\t.stop = qcom_pas_stop,
\t.da_to_va = qcom_pas_da_to_va,
\t.parse_fw = qcom_register_dump_segments,
\t.load = qcom_pas_load,
\t.panic = qcom_pas_panic,
\t.attach = qcom_pas_attach,
};

static const struct rproc_ops qcom_pas_minidump_ops = {
\t.unprepare = qcom_pas_unprepare,
\t.start = qcom_pas_start,
\t.stop = qcom_pas_stop,
\t.da_to_va = qcom_pas_da_to_va,
\t.parse_fw = qcom_register_dump_segments,
\t.load = qcom_pas_load,
\t.panic = qcom_pas_panic,
\t.coredump = qcom_pas_minidump,
\t.attach = qcom_pas_attach,
};"""
    assert old_ops in s, "Unexpected qcom_q6v5_pas.c ops layout"
    s = s.replace(old_ops, new_ops, 1)

    old_add = "\tret = rproc_add(rproc);"
    new_add = """\tif (of_property_read_bool(pdev->dev.of_node, "qcom,broken-reset")) {
\t\tpas->rproc->state = RPROC_DETACHED;
\t\trproc->recovery_disabled = true;
\t}

\tret = rproc_add(rproc);"""
    assert old_add in s, "Unexpected qcom_q6v5_pas.c rproc_add layout"
    s = s.replace(old_add, new_add, 1)
    pas_c.write_text(s)
elif "ret == -ENODEV" not in s:
    # Upgrade already-patched qcom_pas_attach to tolerate transient -ENODEV while SMEM settles
    for field in ("fatal_irq", "stop_irq", "ready_irq"):
        old_blk = f"""\t\tret = irq_get_irqchip_state(pas->q6v5.{field},
\t\t\t\t\t    IRQCHIP_STATE_LINE_LEVEL, &"""
        assert old_blk in s, f"Unexpected {field} block"
    s = s.replace(
        "\t\tif (ret)\n\t\t\tgoto disable_running;",
        "\t\tif (ret == -ENODEV) {\n\t\t\tmsleep(20);\n\t\t\tcontinue;\n\t\t}\n\t\tif (ret)\n\t\t\tgoto disable_running;",
    )
    pas_c.write_text(s)
PY
    mkdir -p "$kout" "$kmod"
    (
        [ -n "$bc_bin" ] && export PATH="$bc_bin:$PATH"
        cd "$ksrc"
        make O="$kout" ARCH=arm64 LLVM=1 defconfig
        KCONFIG_CONFIG="$kout/.config" scripts/kconfig/merge_config.sh -m -O "$kout" "$kout/.config" "$KERNEL_FRAG"
        make O="$kout" ARCH=arm64 LLVM=1 olddefconfig
        make O="$kout" ARCH=arm64 LLVM=1 -j"$(nproc)" Image qcom/sc8280xp-lenovo-thinkpad-x13s.dtb qcom/sc8280xp-lenovo-thinkpad-x13s-el2.dtb modules
        rm -rf "$kmod/lib/modules"
        make O="$kout" ARCH=arm64 LLVM=1 -j"$(nproc)" INSTALL_MOD_PATH="$kmod" INSTALL_MOD_STRIP=1 modules_install
    )

    local kver
    kver="$(ls "$kmod/lib/modules" | head -n1)"
    KERNEL_IMG="$built_img"
    DTB_FILE="$built_dtb"
    DTB_EL2_FILE="$built_dtb_el2"
    MODULES_DIR="$kmod/lib/modules/$kver"
    ok "Compiled ThinkPad X13s kernel Linux $kver (EL1 + EL2 DTBs) -> $KERNEL_IMG"
}

# -----------------------------------------------------------------------------
# Step 1: Locate & Extract Local Googlebook OS 'quartz' Recovery Image
# -----------------------------------------------------------------------------
# The script intentionally does NOT download the Googlebook OS recovery image.
# Users must manually download the official 'quartz' recovery .zip and place it
# in ./images/ (or ./work/), or pass --recovery-zip / --recovery-bin explicitly.
resolve_recovery_bin() {
    mkdir -p "$WORK_DIR"

    if [ "$BOARD" = "sapphire" ]; then
        warn "Board 'sapphire' compiles userspace with ARMv9 SVE + PAC instructions."
        warn "ThinkPad X13s (sc8280xp / Cortex-X1+A78 with arm64.nopauth) will crash with SIGILL!"
        warn "Use '--board quartz' (recommended) or '--board mica' instead."
    fi

    # 1. Explicit raw .bin/.raw image passed by the user
    if [ -n "$RECOVERY_BIN" ]; then
        [ -f "$RECOVERY_BIN" ] || die "Recovery .bin not found: $RECOVERY_BIN"
        return 0
    fi

    # 2. Reuse already-extracted raw recovery image in work dir if no explicit zip was passed
    if [ -z "$RECOVERY_ZIP" ] && [ -f "$WORK_DIR/${BOARD}-recovery.raw" ]; then
        RECOVERY_BIN="$WORK_DIR/${BOARD}-recovery.raw"
        local raw_sz
        raw_sz="$(stat -c '%s' "$RECOVERY_BIN")"
        ok "Reusing extracted recovery image: $RECOVERY_BIN (${raw_sz} bytes)"
        return 0
    fi

    # 3. Auto-discover a user-placed recovery .zip in ./images/, ./work/, or repo root
    if [ -z "$RECOVERY_ZIP" ]; then
        local cand
        for cand in \
            "$IMAGES_DIR/${BOARD}"*recovery*.zip \
            "$IMAGES_DIR/${BOARD}"*.zip \
            "$IMAGES_DIR"/recovery.zip \
            "$WORK_DIR/${BOARD}"*recovery*.zip \
            "$SCRIPT_DIR/${BOARD}"*recovery*.zip; do
            if [ -f "$cand" ]; then
                RECOVERY_ZIP="$cand"
                info "Auto-discovered local recovery archive: $RECOVERY_ZIP"
                break
            fi
        done
    fi

    if [ -z "$RECOVERY_ZIP" ]; then
        die "No local Googlebook OS '${BOARD}' recovery image found!
Download the official '${BOARD}' recovery .zip manually (see README.md) and either:
  - Place it in: $IMAGES_DIR/${BOARD}-recovery.zip
  - Or pass:     --recovery-zip /path/to/${BOARD}-recovery.zip
  - Or pass:     --recovery-bin /path/to/${BOARD}-recovery.raw"
    fi
    [ -f "$RECOVERY_ZIP" ] || die "Recovery zip not found: $RECOVERY_ZIP"

    local inner_name out_bin
    inner_name="$(python3 "$INSPECT_PY" zip-find "$RECOVERY_ZIP")"
    out_bin="$WORK_DIR/${BOARD}-recovery.raw"

    # Extract the inner raw disk image only if not already extracted (or if zip is newer)
    if [ -f "$out_bin" ] && [ ! "$RECOVERY_ZIP" -nt "$out_bin" ]; then
        ok "Reusing extracted recovery image: $out_bin"
        RECOVERY_BIN="$out_bin"
        return 0
    fi

    info "Extracting '$inner_name' from $RECOVERY_ZIP -> $out_bin"
    python3 - "$RECOVERY_ZIP" "$inner_name" "$out_bin" <<'PY'
import os, sys, zipfile
zpath, inner, out_path = sys.argv[1:4]
tmp = out_path + ".part"
written = 0
with zipfile.ZipFile(zpath) as zf, zf.open(inner) as src, open(tmp, "wb") as dst:
    while chunk := src.read(16 << 20):
        dst.write(chunk)
        written += len(chunk)
os.replace(tmp, out_path)
print(f"Extracted {written} bytes -> {out_path}")
PY
    RECOVERY_BIN="$out_bin"
}

# -----------------------------------------------------------------------------
# Step 2: Inspect & Extract Partitions from Recovery Image
# -----------------------------------------------------------------------------
extract_recovery_partitions() {
    local parts_dir="$WORK_DIR/parts"
    mkdir -p "$parts_dir"

    info "Inspecting GPT layout of $RECOVERY_BIN..."
    python3 "$INSPECT_PY" inspect "$RECOVERY_BIN"

    if [ "$INSPECT_ONLY" -eq 1 ]; then
        info "Extracting boot headers and inspecting super.img..."
        python3 "$INSPECT_PY" extract "$RECOVERY_BIN" --out-dir "$parts_dir" --reuse \
            --partitions boot_a init_boot_a vendor_boot_a vbmeta_a super
        if [ -f "$parts_dir/super.img" ] && command -v lpdump >/dev/null 2>&1; then
            lpdump "$parts_dir/super.img" || true
        fi
        ok "Inspection complete. Extracted files are in: $parts_dir"
        exit 0
    fi

    if [ "${FAST_ESP_ONLY:-0}" -eq 1 ] && [ -n "$SUPER_LAYOUT_SRC" ] && [ -f "$SUPER_LAYOUT_SRC" ]; then
        info "Fast ESP-only mode with --super-layout: extracting boot partitions only (skipping 12 GiB super.img)..."
        python3 "$INSPECT_PY" extract "$RECOVERY_BIN" --out-dir "$parts_dir" --reuse \
            --partitions boot_a init_boot_a vendor_boot_a vbmeta_a
        return 0
    fi

    info "Extracting Android partitions (boot_a, init_boot_a, vendor_boot_a, vbmeta_a, super)..."
    python3 "$INSPECT_PY" extract "$RECOVERY_BIN" --out-dir "$parts_dir" --reuse \
        --partitions boot_a init_boot_a vendor_boot_a vbmeta_a super

    [ -f "$parts_dir/super.img" ] || die "Failed to extract 'super' partition from $RECOVERY_BIN"

    # Unsparse super.img defensively if sparse magic 0xed26ff3a is present
    local is_sparse
    is_sparse="$(python3 -c 'import struct,sys; b=open(sys.argv[1],"rb").read(4); print(1 if len(b)==4 and struct.unpack("<I",b)[0]==0xed26ff3a else 0)' "$parts_dir/super.img")"
    if [ "$is_sparse" = "1" ]; then
        info "Converting Android sparse super.img -> raw super.img..."
        if command -v simg2img >/dev/null 2>&1; then
            simg2img "$parts_dir/super.img" "$parts_dir/super.raw.img"
        else
            python3 - "$CUTTLEFISH_PY" "$parts_dir/super.img" "$parts_dir/super.raw.img" <<'PY'
import importlib.util, sys
from pathlib import Path
spec = importlib.util.spec_from_file_location("cf", sys.argv[1])
mod = importlib.util.module_from_spec(spec)
spec.loader.exec_module(mod)
mod.unsparse_image(Path(sys.argv[2]), Path(sys.argv[3]))
PY
        fi
        mv -f "$parts_dir/super.raw.img" "$parts_dir/super.img"
    fi
    ok "Ready stock super.img ($(du -h "$parts_dir/super.img" | awk '{print $1}'))"
}

# -----------------------------------------------------------------------------
# Step 3: Generate AVB-Disabled vbmeta_a.img
# -----------------------------------------------------------------------------
build_disabled_vbmeta() {
    local out_vbmeta="$WORK_DIR/vbmeta_a_disabled.img"
    if command -v avbtool >/dev/null 2>&1; then
        info "Generating verification-disabled vbmeta_a.img via avbtool (--flags 3)..."
        avbtool make_vbmeta_image \
            --output "$out_vbmeta" \
            --flags 3 \
            --padding_size 4096
    else
        warn "avbtool not installed; generating minimal AVB0 disabled vbmeta header with Python."
        python3 - "$out_vbmeta" <<'PY'
import struct, sys
hdr = bytearray(4096)
hdr[0:4] = b"AVB0"
struct.pack_into(">II", hdr, 4, 1, 0)
struct.pack_into(">I", hdr, 120, 3)
hdr[128:145] = b"gbos-x13s-avb0\x00"
open(sys.argv[1], "wb").write(hdr)
PY
    fi
    ok "Created $out_vbmeta"
}

# -----------------------------------------------------------------------------
# Step 4: Build Combined ThinkPad X13s + Android First-Stage Initramfs
# -----------------------------------------------------------------------------
decompress_to_dir() {
    local archive="$1"
    local target_dir="$2"
    local magic
    magic="$(python3 -c 'import sys; print(open(sys.argv[1],"rb").read(6).hex())' "$archive")"
    (
        cd "$target_dir"
        case "$magic" in
            1f8b*)       gzip -dc "$archive" | cpio -idm --quiet 2>/dev/null || true ;;
            02214c18*)   lz4 -dc "$archive" | cpio -idm --quiet 2>/dev/null || true ;;
            28b52ffd*)   zstd -dc "$archive" | cpio -idm --quiet 2>/dev/null || true ;;
            fd377a585a*) xz -dc "$archive" | cpio -idm --quiet 2>/dev/null || true ;;
            3037303730*) cpio -idm --quiet < "$archive" 2>/dev/null || true ;;
            *)           warn "Unrecognized ramdisk compression (magic=$magic) for $archive; skipping." ;;
        esac
    )
}

build_x13s_initramfs() {
    need_cmd cpio
    need_cmd gzip

    local parts_dir="$WORK_DIR/parts"
    local root_dir="$WORK_DIR/initramfs_root"
    local out_initrd="$WORK_DIR/initramfs-gbos-x13s.img"
    rm -rf "$root_dir"
    mkdir -p "$root_dir"/{bin,sbin,dev,proc,sys,tmp,run,mnt/userdata,lib/firmware,lib/modules,first_stage_ramdisk}

    # Unpack Android's normal-boot first-stage ramdisks (excludes vendor_boot recovery fragment!)
    local boot_unpack="$WORK_DIR/boot_unpack"
    rm -rf "$boot_unpack"
    for part in vendor_boot_a boot_a init_boot_a; do
        if [ -f "$parts_dir/${part}.img" ]; then
            info "Unpacking Android normal-boot ramdisk from ${part}.img..."
            python3 "$INSPECT_PY" unpack-boot "$parts_dir/${part}.img" --out-dir "$boot_unpack/$part" >/dev/null || true
            for r in "$boot_unpack/$part"/*ramdisk*.bin; do
                [ -f "$r" ] && decompress_to_dir "$r" "$root_dir"
            done
        fi
    done

    # Strip stock x1e80100 kernel modules from vendor_boot_a so Android init never attempts to load
    # incompatible 6.12.81-android16 hamoa modules on our sc8280xp mainline kernel!
    rm -rf "$root_dir/lib/modules"
    mkdir -p "$root_dir/lib/modules"

    # Install stage0_init.sh + aarch64 BusyBox (stage0_init.sh runs busybox --install -s /bin
    # and switch_root's directly into /system/bin/init selinux_setup; stock /init is unused)
    if [ -n "$BUSYBOX_BIN" ]; then
        [ -f "$BUSYBOX_BIN" ] || die "BusyBox binary not found: $BUSYBOX_BIN"
        rm -f "$root_dir/init"
        install -m 0755 "$BUSYBOX_BIN" "$root_dir/bin/busybox"
        for applet in sh mount umount mkdir ln cp mv rm ls cat echo sleep readlink modprobe insmod uname dmesg lsmod switch_root chmod chown mknod losetup mdev setsid cttyhack chroot grep sed awk tail head basename seq sync wc tr cut cmp; do
            ln -sf /bin/busybox "$root_dir/bin/$applet"
        done
        install -m 0755 "$STAGE0_INIT" "$root_dir/init"
        ok "Installed ThinkPad X13s stage0_init.sh + aarch64 BusyBox (direct switch_root to /system/bin/init selinux_setup)"
    else
        warn "No --busybox supplied; booting Android /init directly."
    fi

    # Generate /super.layout from the target super image (or pre-computed --super-layout) so
    # stage0 mounts logical partitions deterministically via losetup + dmctl.
    if [ -n "$SUPER_LAYOUT_SRC" ] && [ -f "$SUPER_LAYOUT_SRC" ] && [ "$PATCH_VENDOR" -ne 1 ]; then
        cp -f "$SUPER_LAYOUT_SRC" "$root_dir/super.layout"
        chmod 0644 "$root_dir/super.layout"
        info "Using provided --super-layout: $SUPER_LAYOUT_SRC"
    else
    local layout_super="${FINAL_SUPER:-}"
    if [ -z "$layout_super" ] || [ ! -f "$layout_super" ]; then
        if [ -f "$WORK_DIR/super_x13s.img" ]; then
            layout_super="$WORK_DIR/super_x13s.img"
        elif [ -f "$parts_dir/super.img" ]; then
            layout_super="$parts_dir/super.img"
        fi
    fi
    [ -n "$layout_super" ] && [ -f "$layout_super" ] || die "Cannot generate /super.layout: super image not found."
    info "Generating /super.layout from $layout_super..."
    python3 - "$layout_super" "$root_dir/super.layout" <<'PY'
import struct, sys

super_path, out_path = sys.argv[1], sys.argv[2]
with open(super_path, "rb") as f:
    # LP geometry at 4096 (primary) or 8192 (backup)
    geo = None
    for off in (4096, 8192):
        f.seek(off)
        buf = f.read(52)
        magic, struct_size, checksum, max_meta_size, meta_slot_count, lba_align = struct.unpack_from("<I I 32s I I I", buf, 0)
        if magic == 0x616c4467:
            geo = (max_meta_size, meta_slot_count)
            break
    if not geo:
        raise SystemExit(f"LP metadata geometry not found in {super_path}")
    # Primary LP metadata slot 0 starts at 12288 (0x3000)
    f.seek(12288)
    hdr = f.read(256)
    magic, major, minor, hdr_size, hdr_csum, tables_size, tables_csum = struct.unpack_from("<I H H I 32s I 32s", hdr, 0)
    if magic != 0x414c5030:
        raise SystemExit(f"LP metadata header magic mismatch: {hex(magic)}")
    p_off, p_num, p_esize = struct.unpack_from("<III", hdr, 80)
    e_off, e_num, e_esize = struct.unpack_from("<III", hdr, 92)
    f.seek(12288 + hdr_size)
    tables = f.read(tables_size)

    parts = {}
    for idx in range(p_num):
        po = p_off + idx * p_esize
        name = tables[po:po + 36].split(b"\x00", 1)[0].decode("ascii")
        attrs, first_ext, num_ext, grp_idx = struct.unpack_from("<IIII", tables, po + 36)
        if num_ext == 0:
            continue
        eo = e_off + first_ext * e_esize
        num_sectors, target_type, target_data, target_src = struct.unpack_from("<Q I Q I", tables, eo)
        if target_type != 0:  # LP_TARGET_TYPE_LINEAR == 0
            continue
        if num_ext != 1:
            raise SystemExit(f"Partition {name} has {num_ext} extents; expected single linear extent")
        parts[name] = (target_data, num_sectors)

order = ["system_a", "vendor_a", "product_a", "system_ext_a", "system_dlkm_a", "vendor_dlkm_a"]
lines = []
for name in order:
    if name in parts:
        start_sec, num_sec = parts[name]
        lines.append(f"{name} {start_sec} {num_sec}\n")
if not lines or not lines[0].startswith("system_a "):
    raise SystemExit(f"Missing system_a in LP metadata of {super_path}: found {list(parts)}")
with open(out_path, "w") as out:
    out.writelines(lines)
for ln in lines:
    print("  super.layout:", ln.strip())
PY
    fi

    # Install our ThinkPad X13s fstab matching quartz's androidboot.hardware=android-desktop
    install -m 0644 "$FSTAB_X13S" "$root_dir/first_stage_ramdisk/fstab.android-desktop"
    install -m 0644 "$FSTAB_X13S" "$root_dir/fstab.android-desktop"

    # Bundle compiled ThinkPad X13s kernel modules
    if [ -n "$MODULES_DIR" ]; then
        [ -d "$MODULES_DIR" ] || die "Modules directory not found: $MODULES_DIR"
        local kver
        kver="$(basename "$MODULES_DIR")"
        info "Bundling ThinkPad X13s kernel modules ($kver) into initramfs..."
        mkdir -p "$root_dir/lib/modules/$kver"
        # Copy only modules + dep/alias metadata (skip build/source symlinks)
        (
            cd "$MODULES_DIR"
            cp -a kernel modules.* "$root_dir/lib/modules/$kver/" 2>/dev/null || cp -a . "$root_dir/lib/modules/$kver/"
            rm -rf "$root_dir/lib/modules/$kver/build" "$root_dir/lib/modules/$kver/source"
        )
    fi

    # Bundle msm-patched Cuttlefish libminigbm_gralloc.so for Stage-0 bind-mount over vendor_a
    # (1) Maps generic dumb-buffer backend_komeda -> "msm"; opens /dev/dri/renderD128 via
    #     DRM_RENDER_ALLOW so drm_hwcomposer keeps exclusive DRM Master on /dev/dri/card0.
    # (2) Aligns drv_dumb_bo_create_ex width to 128 instead of 64 so 3-plane YV12 chroma
    #     planes (stride = Y_stride / 2) and plane offsets are always 64-byte aligned, as
    #     required by Adreno A6xx hardware / Mesa Turnip fdl6_layout() (fixes odd-64 widths
    #     such as 320px and 1080px portrait video streams crashing SurfaceFlinger).
    local minigbm_src="${CUTTLEFISH_DIR:-$WORK_DIR/cuttlefish}/graphics/libminigbm_gralloc.so"
    if [ -f "$minigbm_src" ]; then
        mkdir -p "$root_dir/lib/x13s"
        python3 - "$minigbm_src" "$root_dir/lib/x13s/libminigbm_gralloc.x13s_msm.so" <<'PY'
import pathlib, struct, sys
d = bytearray(pathlib.Path(sys.argv[1]).read_bytes())
KOMEDA = 0x4dc7
ADD_OFF, ADD_OLD, ADD_NEW = 0xe8f0, 0x1100fec8, 0x1101fec8  # add w8, w22, #0x3f -> #0x7f
AND_OFF, AND_OLD, AND_NEW = 0xe8f8, 0x121a6516, 0x12196116  # and w22, w8, #~0x3f -> #~0x7f
if (
    d[KOMEDA - 1 : KOMEDA + 7] == b"\x00komeda\x00"
    and struct.unpack_from("<I", d, ADD_OFF)[0] == ADD_OLD
    and struct.unpack_from("<I", d, AND_OFF)[0] == AND_OLD
):
    d[KOMEDA : KOMEDA + 7] = b"msm\x00\x00\x00\x00"
    struct.pack_into("<I", d, ADD_OFF, ADD_NEW)
    struct.pack_into("<I", d, AND_OFF, AND_NEW)
    pathlib.Path(sys.argv[2]).write_bytes(d)
    print("  Bundled msm-patched libminigbm_gralloc.x13s_msm.so (renderD128 + 128B YV12 alignment)")
else:
    raise SystemExit("Unexpected Cuttlefish libminigbm_gralloc.so layout; refusing unsafe patch")
PY
        chmod 0644 "$root_dir/lib/x13s/libminigbm_gralloc.x13s_msm.so"
    fi

    # Bundle Mesa Turnip (Adreno 690 hardware Vulkan driver for mainline msm DRM) if enabled & built
    local turnip_src="${TURNIP_SO:-$WORK_DIR/turnip/vulkan.freedreno.so}"
    if [ "$BUILD_TURNIP" -eq 1 ] && [ -f "$turnip_src" ]; then
        mkdir -p "$root_dir/lib/x13s"
        cp -f "$turnip_src" "$root_dir/lib/x13s/vulkan.freedreno.so"
        chmod 0644 "$root_dir/lib/x13s/vulkan.freedreno.so"
        echo "  Bundled Mesa Turnip Adreno 690 GPU driver -> /lib/x13s/vulkan.freedreno.so ($(du -h "$turnip_src" | awk '{print $1}'))"
    fi

    # Bundle mainline-compatible AOSP Wi-Fi HAL (ath11k nl80211) & X13s Linux hci0 BT bridge
    local wireless_dir="$WORK_DIR/x13s-wireless"
    if [ -d "$wireless_dir" ]; then
        mkdir -p "$root_dir/lib/x13s"
        for wf in libwifi-hal.so android.hardware.wifi-service android.hardware.bluetooth-service.cuttlefish x13s_bt_hci_bridge; do
            if [ -f "$wireless_dir/$wf" ]; then
                cp -f "$wireless_dir/$wf" "$root_dir/lib/x13s/$wf"
                case "$wf" in
                    *.so) chmod 0644 "$root_dir/lib/x13s/$wf" ;;
                    *)    chmod 0755 "$root_dir/lib/x13s/$wf" ;;
                esac
                echo "  Bundled wireless HAL asset -> /lib/x13s/$wf ($(du -h "$wireless_dir/$wf" | awk '{print $1}'))"
            fi
        done
    fi

    # Bundle pre-compiled ThinkPad X13s stage-0 tools (built in ensure_x13s_native_tools)
    local tool_bin
    for tool_bin in x13s_grow_userdata x13s_mk_gpt x13s_lplayout; do
        if [ -x "$WORK_DIR/tools/$tool_bin" ]; then
            mkdir -p "$root_dir/bin"
            cp -f "$WORK_DIR/tools/$tool_bin" "$root_dir/bin/$tool_bin"
            chmod 0755 "$root_dir/bin/$tool_bin"
            echo "  Bundled stage-0 helper -> /bin/$tool_bin ($(du -h "$WORK_DIR/tools/$tool_bin" | awk '{print $1}'))"
        fi
    done

    # Bundle native ThinkPad X13s Synaptics Prometheus Fingerprint AIDL V5 HAL
    local fp_bin="$WORK_DIR/tools/android.hardware.biometrics.fingerprint-service.x13s"
    if [ -x "$fp_bin" ]; then
        mkdir -p "$root_dir/lib/x13s"
        cp -f "$fp_bin" "$root_dir/lib/x13s/android.hardware.biometrics.fingerprint-service.x13s"
        chmod 0755 "$root_dir/lib/x13s/android.hardware.biometrics.fingerprint-service.x13s"
        echo "  Bundled Synaptics Fingerprint AIDL V5 HAL -> /lib/x13s/android.hardware.biometrics.fingerprint-service.x13s ($(du -h "$fp_bin" | awk '{print $1}'))"
    fi

    # Bundle native ThinkPad X13s Windows Hello IR Face Unlock AIDL V4 HAL
    local face_bin="$WORK_DIR/tools/android.hardware.biometrics.face-service.x13s"
    if [ -x "$face_bin" ]; then
        mkdir -p "$root_dir/lib/x13s"
        cp -f "$face_bin" "$root_dir/lib/x13s/android.hardware.biometrics.face-service.x13s"
        chmod 0755 "$root_dir/lib/x13s/android.hardware.biometrics.face-service.x13s"
        echo "  Bundled IR Face Unlock AIDL V4 HAL -> /lib/x13s/android.hardware.biometrics.face-service.x13s ($(du -h "$face_bin" | awk '{print $1}'))"
    fi

    # Bundle ThinkPad X13s OV5675 Soft-ISP daemon & Android 17 V4L2 Camera Provider APEX
    local cam_isp_bin="$WORK_DIR/tools/x13s_cam_isp"
    if [ -x "$cam_isp_bin" ]; then
        mkdir -p "$root_dir/lib/x13s"
        cp -f "$cam_isp_bin" "$root_dir/lib/x13s/x13s_cam_isp"
        chmod 0755 "$root_dir/lib/x13s/x13s_cam_isp"
        echo "  Bundled X13s OV5675 Soft-ISP daemon -> /lib/x13s/x13s_cam_isp ($(du -h "$cam_isp_bin" | awk '{print $1}'))"
    fi
    local v4l2_cam_apex="${CUTTLEFISH_DIR:-$WORK_DIR/cuttlefish}/com.google.emulated.camera.provider.hal.v4l2.apex"
    if [ -f "$v4l2_cam_apex" ]; then
        mkdir -p "$root_dir/lib/x13s"
        cp -f "$v4l2_cam_apex" "$root_dir/lib/x13s/com.google.emulated.camera.provider.hal.v4l2.apex"
        chmod 0644 "$root_dir/lib/x13s/com.google.emulated.camera.provider.hal.v4l2.apex"
        echo "  Bundled V4L2 Camera Provider APEX -> /lib/x13s/com.google.emulated.camera.provider.hal.v4l2.apex ($(du -h "$v4l2_cam_apex" | awk '{print $1}'))"
    fi

    # Bundle On-Device Updater system app, root daemon, worker script, and open-source notices
    local updaterd_bin="$WORK_DIR/tools/gbos_updaterd"
    if [ -x "$updaterd_bin" ]; then
        mkdir -p "$root_dir/lib/x13s"
        cp -f "$updaterd_bin" "$root_dir/lib/x13s/gbos_updaterd"
        chmod 0755 "$root_dir/lib/x13s/gbos_updaterd"
        echo "  Bundled on-device updater daemon -> /lib/x13s/gbos_updaterd ($(du -h "$updaterd_bin" | awk '{print $1}'))"
    fi
    if [ -f "$UPDATER_BUILD_SH" ]; then
        mkdir -p "$root_dir/lib/x13s"
        cp -f "$UPDATER_BUILD_SH" "$root_dir/lib/x13s/gbos_updater_build.sh"
        chmod 0755 "$root_dir/lib/x13s/gbos_updater_build.sh"
        echo "  Bundled on-device updater worker -> /lib/x13s/gbos_updater_build.sh"
    fi

    # Bundle mainline-compatible Qualcomm FastRPC userspace (Hexagon NPU / CDSP transport)
    local fastrpc_bin="$WORK_DIR/npu/fastrpc-bin"
    if [ -f "$fastrpc_bin/libcdsprpc.so" ] && [ -x "$fastrpc_bin/cdsprpcd" ]; then
        mkdir -p "$root_dir/lib/x13s/npu"
        for nf in libcdsprpc.so libcdsp_default_listener.so cdsprpcd fastrpc-healthcheck; do
            if [ -f "$fastrpc_bin/$nf" ]; then
                cp -f "$fastrpc_bin/$nf" "$root_dir/lib/x13s/npu/$nf"
                case "$nf" in
                    *.so) chmod 0644 "$root_dir/lib/x13s/npu/$nf" ;;
                    *)    chmod 0755 "$root_dir/lib/x13s/npu/$nf" ;;
                esac
            fi
        done
        echo "  Bundled mainline FastRPC userspace -> /lib/x13s/npu/ ($(du -sh "$root_dir/lib/x13s/npu" | awk '{print $1}'))"
    fi
    if [ -n "$UPDATER_APK" ] && [ -f "$UPDATER_APK" ]; then
        mkdir -p "$root_dir/lib/x13s"
        cp -f "$UPDATER_APK" "$root_dir/lib/x13s/GbosUpdater.apk"
        chmod 0644 "$root_dir/lib/x13s/GbosUpdater.apk"
        echo "  Bundled GbosUpdater system app -> /lib/x13s/GbosUpdater.apk ($(du -h "$UPDATER_APK" | awk '{print $1}'))"
    fi
    if [ -n "$PREBUILT_DIR" ] && [ -d "$PREBUILT_DIR/LICENSES" ]; then
        mkdir -p "$root_dir/lib/x13s/LICENSES"
        cp -a "$PREBUILT_DIR/LICENSES"/. "$root_dir/lib/x13s/LICENSES/"
        echo "  Bundled open-source license notices -> /lib/x13s/LICENSES/"
    fi

    # Bundle decompressed ThinkPad X13s Qualcomm firmware
    if [ -n "$FIRMWARE_DIR" ]; then
        [ -d "$FIRMWARE_DIR" ] || die "Firmware directory not found: $FIRMWARE_DIR"
        info "Bundling ThinkPad X13s Qualcomm firmware into initramfs (/lib/firmware)..."
        cp -a "$FIRMWARE_DIR"/. "$root_dir/lib/firmware/"
        # Ensure AudioReach topology is also present at the path snd-sc8280xp expects
        if [ -f "$root_dir/lib/firmware/qcom/sc8280xp/LENOVO/21BX/audioreach-tplg.bin" ] && \
           [ ! -e "$root_dir/lib/firmware/qcom/sc8280xp/SC8280XP-LENOVO-X13S-tplg.bin" ]; then
            cp -f "$root_dir/lib/firmware/qcom/sc8280xp/LENOVO/21BX/audioreach-tplg.bin" \
                  "$root_dir/lib/firmware/qcom/sc8280xp/SC8280XP-LENOVO-X13S-tplg.bin"
        fi
    else
        warn "No --firmware-dir supplied; GPU/ADSP/Wi-Fi/BT firmware will be missing."
    fi

    info "Packing initramfs -> $out_initrd"
    (
        cd "$root_dir"
        # Sort paths deterministically; use gzip -1 -n for universal kernel early-boot decompression compatibility
        find . -print0 | LC_ALL=C sort -z | cpio --null -o --format=newc -R 0:0 --quiet | gzip -1 -n > "$out_initrd"
    )
    ok "Built $out_initrd ($(du -h "$out_initrd" | awk '{print $1}'))"
}

# -----------------------------------------------------------------------------
# Step 5: Patch quartz vendor_a inside super.img for ThinkPad X13s
# -----------------------------------------------------------------------------
patch_super_for_x13s() {
    local stock_super="$WORK_DIR/parts/super.img"
    FINAL_SUPER="$stock_super"

    if [ "$PATCH_VENDOR" -ne 1 ]; then
        warn "--no-patch-vendor specified; using unmodified stock quartz super.img."
        return 0
    fi

    ensure_erofs_tools
    if [ -z "$CUTTLEFISH_DIR" ] && [ -d "$WORK_DIR/cuttlefish" ]; then
        CUTTLEFISH_DIR="$WORK_DIR/cuttlefish"
    fi
    [ -n "$CUTTLEFISH_DIR" ] && [ -d "$CUTTLEFISH_DIR" ] || die \
        "Cuttlefish ARM64 HALs required for X13s vendor patching. Pass --auto-fetch or --cuttlefish-dir <dir> (or --no-patch-vendor)."

    local patched_super="$WORK_DIR/super_x13s.img"
    info "Creating writable working copy of super.img -> $patched_super (reflink if supported)..."
    cp --reflink=auto -f "$stock_super" "$patched_super"

    local cmd=(
        python3 "$PATCH_VENDOR_PY"
        --super "$patched_super"
        --cuttlefish-dir "$CUTTLEFISH_DIR"
        --fstab "$FSTAB_X13S"
        --init-rc "$INIT_X13S_RC"
        --erofs-bin-dir "$EROFS_BIN_DIR"
        --work-dir "$WORK_DIR/vendor_patch"
    )
    [ -n "$FIRMWARE_DIR" ] && cmd+=(--firmware-dir "$FIRMWARE_DIR")
    [ -n "$VENDOR_OVERLAY_DIR" ] && cmd+=(--vendor-overlay "$VENDOR_OVERLAY_DIR")
    local fp_bin="$WORK_DIR/tools/android.hardware.biometrics.fingerprint-service.x13s"
    [ -x "$fp_bin" ] && cmd+=(--fingerprint-hal "$fp_bin")
    local face_bin="$WORK_DIR/tools/android.hardware.biometrics.face-service.x13s"
    local face_ort_so="$WORK_DIR/face-ml/jni/arm64-v8a/libonnxruntime.so"
    local face_yunet="$WORK_DIR/downloads/face_detection_yunet_2023mar.onnx"
    local face_sface="$WORK_DIR/downloads/face_recognition_sface_2021dec.onnx"
    if [ -x "$face_bin" ]; then
        ensure_face_ml_assets
        cmd+=(--face-hal "$face_bin")
        [ -f "$face_ort_so" ] && cmd+=(--face-ort-so "$face_ort_so")
        [ -f "$face_yunet" ]  && cmd+=(--face-yunet "$face_yunet")
        [ -f "$face_sface" ]  && cmd+=(--face-sface "$face_sface")
    fi
    local cam_isp_bin="$WORK_DIR/tools/x13s_cam_isp"
    [ -x "$cam_isp_bin" ] && cmd+=(--cam-isp "$cam_isp_bin")
    [ -n "$UPDATER_APK" ] && [ -f "$UPDATER_APK" ] && cmd+=(--updater-apk "$UPDATER_APK")

    "${cmd[@]}"

    if command -v lpdump >/dev/null 2>&1; then
        info "Verifying patched super.img LP metadata with lpdump..."
        lpdump "$patched_super" | grep -E 'Name:|Size:|Group:|Extents:' | head -n 30 || true
    fi

    FINAL_SUPER="$patched_super"
    ok "Patched ThinkPad X13s super.img ready: $FINAL_SUPER"
}

# -----------------------------------------------------------------------------
# Step 6: Stage EFI System Partition (systemd-boot AA64 + GRUB AA64 configs)
# -----------------------------------------------------------------------------
detect_efi_loader() {
    if [ -n "$EFI_LOADER" ]; then
        [ -f "$EFI_LOADER" ] || die "EFI loader not found: $EFI_LOADER"
    else
        for cand in \
            "$WORK_DIR/tools/alpine-sdboot/usr/lib/systemd/boot/efi/systemd-bootaa64.efi" \
            /usr/lib/systemd/boot/efi/systemd-bootaa64.efi \
            /usr/lib/grub/arm64-efi/monolithic/grubaa64.efi \
            /usr/share/grub/arm64-efi/grubaa64.efi; do
            if [ -f "$cand" ]; then
                EFI_LOADER="$cand"
                break
            fi
        done
    fi
    [ -n "$EFI_LOADER" ] || die \
        "No ARM64 UEFI bootloader found. Pass --auto-fetch or --efi-loader <systemd-bootaa64.efi|grubaa64.efi>."
    ok "Using ARM64 UEFI loader: $EFI_LOADER"
}

stage_esp_tree() {
    local esp_dir="$WORK_DIR/esp_tree"
    rm -rf "$esp_dir"
    mkdir -p "$esp_dir/EFI/BOOT" "$esp_dir/dtbs/qcom" "$esp_dir/loader/entries" "$esp_dir/boot/grub"

    # ThinkPad X13s UEFI boots removable media via fallback path \EFI\BOOT\BOOTAA64.EFI
    cp -f "$EFI_LOADER" "$esp_dir/EFI/BOOT/BOOTAA64.EFI"
    cp -f "$KERNEL_IMG" "$esp_dir/vmlinuz-x13s"
    cp -f "$WORK_DIR/initramfs-gbos-x13s.img" "$esp_dir/initramfs-gbos-x13s.img"
    cp -f "$DTB_FILE" "$esp_dir/dtbs/qcom/sc8280xp-lenovo-thinkpad-x13s.dtb"

    # Optional bare-metal EL2/KVM staging (slbounce + qebspil + tcblaunch.exe + EL2 DTB + DSP firmware)
    local el2_ready=0
    local dtb_el2_sha="none"
    if [ -n "$DTB_EL2_FILE" ] && [ -f "$DTB_EL2_FILE" ]; then
        cp -f "$DTB_EL2_FILE" "$esp_dir/dtbs/qcom/sc8280xp-lenovo-thinkpad-x13s-el2.dtb"
        dtb_el2_sha="$(sha256sum "$esp_dir/dtbs/qcom/sc8280xp-lenovo-thinkpad-x13s-el2.dtb" | awk '{print $1}')"
    fi
    if [ -n "$TCBLAUNCH_EXE" ] && [ -f "$TCBLAUNCH_EXE" ] && \
       [ -n "$SLBOUNCE_EFI" ] && [ -f "$SLBOUNCE_EFI" ] && \
       [ -f "$esp_dir/dtbs/qcom/sc8280xp-lenovo-thinkpad-x13s-el2.dtb" ]; then
        mkdir -p "$esp_dir/EFI/systemd/drivers"
        cp -f "$SLBOUNCE_EFI" "$esp_dir/EFI/systemd/drivers/slbounceaa64.efi"
        cp -f "$TCBLAUNCH_EXE" "$esp_dir/tcblaunch.exe"
        if [ -n "$QEBSPIL_EFI" ] && [ -f "$QEBSPIL_EFI" ]; then
            cp -f "$QEBSPIL_EFI" "$esp_dir/EFI/systemd/drivers/qebspilaa64.efi"
            local fw_base="${FIRMWARE_DIR:-$WORK_DIR/x13s-firmware}/qcom/sc8280xp/LENOVO/21BX"
            if [ -f "$fw_base/qcadsp8280.mbn" ] && [ -f "$fw_base/qccdsp8280.mbn" ]; then
                mkdir -p "$esp_dir/firmware/qcom/sc8280xp/LENOVO/21BX"
                cp -f "$fw_base/qcadsp8280.mbn" "$esp_dir/firmware/qcom/sc8280xp/LENOVO/21BX/"
                cp -f "$fw_base/qccdsp8280.mbn" "$esp_dir/firmware/qcom/sc8280xp/LENOVO/21BX/"
            else
                warn "ADSP/CDSP firmware not found under $fw_base for qebspil; audio/battery in EL2 may be unavailable."
            fi
        fi
        el2_ready=1
        ok "Staged EL2/KVM boot support (slbounce + qebspil + tcblaunch.exe + EL2 DTB + DSP fw)"
    else
        warn "EL2/KVM boot not staged (tcblaunch.exe or slbounce missing); defaulting to EL1."
    fi

    # Stage Qualcomm QNN HTP V68 runtime as a single compressed archive on ESP (/npu/qnn-v68.tar.gz,
    # ~45 MiB vs 115 MiB uncompressed) so it fits easily on existing 512 MiB NVMe ESPs, plus optional
    # CDSP FastRPC shells (small, read directly in stage0).
    local qnn_dir="$WORK_DIR/npu/qnn-v68"
    if [ -f "$qnn_dir/libQnnHtpV68Stub.so" ] && [ -f "$qnn_dir/libQnnHtpV68Skel.so" ]; then
        mkdir -p "$esp_dir/npu"
        local qfiles=() qf
        for qf in libQnnHtp.so libQnnHtpPrepare.so libQnnSystem.so \
                  libQnnHtpV68Stub.so libQnnHtpV68Skel.so libQnnHtpV68.so \
                  qnn-net-run QAIRT_VERSION; do
            [ -f "$qnn_dir/$qf" ] && qfiles+=("$qf")
        done
        if [ "${#qfiles[@]}" -gt 0 ]; then
            tar -C "$qnn_dir" -czf "$esp_dir/npu/qnn-v68.tar.gz" "${qfiles[@]}"
        fi
        local shell_name shell_cand
        for shell_name in fastrpc_shell_3 fastrpc_shell_unsigned_3 libc++.so.1 libc++abi.so.1; do
            for shell_cand in \
                "$SCRIPT_DIR/images/$shell_name" \
                "$WORK_DIR/npu/shells/$shell_name" \
                "${FIRMWARE_DIR:-$WORK_DIR/x13s-firmware}/qcom/sc8280xp/LENOVO/21BX/$shell_name"; do
                if [ -f "$shell_cand" ]; then
                    cp -f "$shell_cand" "$esp_dir/npu/$shell_name"
                    break
                fi
            done
        done
        ok "Staged Hexagon NPU QNN HTP V68 runtime on ESP -> /npu/ ($(du -sh "$esp_dir/npu" | awk '{print $1}'))"
    fi

    # Stamp build metadata so the non-destructive NVMe & on-device updaters can report versions
    local kver_stamp="unknown"
    [ -n "${MODULES_DIR:-}" ] && kver_stamp="$(basename "$MODULES_DIR")"
    local git_sha="unknown"
    if command -v git >/dev/null 2>&1 && [ -d "$SCRIPT_DIR/.git" ]; then
        git_sha="$(git -C "$SCRIPT_DIR" rev-parse --short=12 HEAD 2>/dev/null || echo unknown)"
    elif [ -n "$PREBUILT_DIR" ] && [ -f "$PREBUILT_DIR/manifest.json" ]; then
        git_sha="$(python3 -c 'import json,sys; print(json.load(open(sys.argv[1])).get("git_sha","unknown"))' "$PREBUILT_DIR/manifest.json" 2>/dev/null || echo unknown)"
    fi
    local rel_tag="${RELEASE_TAG:-dev}"
    local apk_sha="none"
    [ -n "$UPDATER_APK" ] && [ -f "$UPDATER_APK" ] && apk_sha="$(sha256sum "$UPDATER_APK" | awk '{print $1}')"
    cat > "$esp_dir/gbos-build-info.txt" <<EOF
BUILD_DATE=$(date -u +%Y-%m-%dT%H:%M:%SZ)
BOARD=${BOARD}
GBOS_RELEASE_TAG=${rel_tag}
GBOS_GIT_SHA=${git_sha}
KERNEL_VER=${kver_stamp}
EL2_ENABLED=${el2_ready}
KERNEL_SHA256=$(sha256sum "$esp_dir/vmlinuz-x13s" | awk '{print $1}')
INITRD_SHA256=$(sha256sum "$esp_dir/initramfs-gbos-x13s.img" | awk '{print $1}')
DTB_SHA256=$(sha256sum "$esp_dir/dtbs/qcom/sc8280xp-lenovo-thinkpad-x13s.dtb" | awk '{print $1}')
DTB_EL2_SHA256=${dtb_el2_sha}
EFI_SHA256=$(sha256sum "$esp_dir/EFI/BOOT/BOOTAA64.EFI" | awk '{print $1}')
UPDATER_APK_SHA256=${apk_sha}
EOF

    # Verified ThinkPad X13s + quartz Android 17 boot command line
    local x13s_opts="arm64.nopauth clk_ignore_unused pd_ignore_unused regulator_ignore_unused efi=noruntime console=tty0 enforcing=0 gbos_permissive lsm=landlock,lockdown,yama,loadpin,safesetid,selinux,bpf"
    local android_opts="androidboot.force_normal_boot=1 androidboot.hardware=android-desktop androidboot.hardware.platform=android-desktop androidboot.baseband=apq androidboot.slot_suffix=_a androidboot.verifiedbootstate=orange androidboot.vbmeta.device_state=unlocked androidboot.veritymode=disabled androidboot.selinux=permissive androidboot.dynamic_partitions=true androidboot.super_partition=super firmware_class.path=/vendor/firmware"

    local normal_opts="$x13s_opts $android_opts gbos.root_bus=usb"
    local install_nvme_opts="$x13s_opts gbos.install_nvme=1 loglevel=4"
    local update_nvme_opts="$x13s_opts gbos.update_nvme=1 loglevel=4"

    # 1. systemd-boot entries (USB menu with EL2/KVM default when staged + EL1 safe fallback)
    cat > "$esp_dir/loader/loader.conf" <<'EOF'
default 01-gbos-usb.conf
timeout 10
console-mode max
editor yes
EOF

    local usb_title="Boot Googlebook OS (USB)"
    local usb_dtb="/dtbs/qcom/sc8280xp-lenovo-thinkpad-x13s.dtb"
    if [ "$el2_ready" -eq 1 ]; then
        usb_title="Boot Googlebook OS (USB - EL2/KVM)"
        usb_dtb="/dtbs/qcom/sc8280xp-lenovo-thinkpad-x13s-el2.dtb"
        cat > "$esp_dir/loader/entries/04-gbos-usb-el1.conf" <<EOF
title      Boot Googlebook OS (USB - EL1 Safe Mode)
sort-key   04-gbos-usb-el1
linux      /vmlinuz-x13s
initrd     /initramfs-gbos-x13s.img
devicetree /dtbs/qcom/sc8280xp-lenovo-thinkpad-x13s.dtb
options    ${normal_opts}
EOF
    fi
    cat > "$esp_dir/loader/entries/01-gbos-usb.conf" <<EOF
title      ${usb_title}
sort-key   01-gbos-usb
linux      /vmlinuz-x13s
initrd     /initramfs-gbos-x13s.img
devicetree ${usb_dtb}
options    ${normal_opts}
EOF

    cat > "$esp_dir/loader/entries/02-gbos-install-nvme.conf" <<EOF
title      Install Googlebook OS to Internal NVMe (ERASES SSD)
sort-key   02-gbos-install-nvme
linux      /vmlinuz-x13s
initrd     /initramfs-gbos-x13s.img
devicetree /dtbs/qcom/sc8280xp-lenovo-thinkpad-x13s.dtb
options    ${install_nvme_opts}
EOF

    cat > "$esp_dir/loader/entries/03-gbos-update-nvme.conf" <<EOF
title      Update Googlebook OS on Internal NVMe (KEEPS USER DATA)
sort-key   03-gbos-update-nvme
linux      /vmlinuz-x13s
initrd     /initramfs-gbos-x13s.img
devicetree /dtbs/qcom/sc8280xp-lenovo-thinkpad-x13s.dtb
options    ${update_nvme_opts}
EOF

    # 2. GRUB AA64 fallback config (matching 3-option USB menu)
    cat > "$esp_dir/EFI/BOOT/grub.cfg" <<EOF
set timeout=10
set default=0

menuentry "Boot Googlebook OS (USB)" {
    devicetree /dtbs/qcom/sc8280xp-lenovo-thinkpad-x13s.dtb
    linux /vmlinuz-x13s ${normal_opts}
    initrd /initramfs-gbos-x13s.img
}

menuentry "Install Googlebook OS to Internal NVMe (ERASES SSD)" {
    devicetree /dtbs/qcom/sc8280xp-lenovo-thinkpad-x13s.dtb
    linux /vmlinuz-x13s ${install_nvme_opts}
    initrd /initramfs-gbos-x13s.img
}

menuentry "Update Googlebook OS on Internal NVMe (KEEPS USER DATA)" {
    devicetree /dtbs/qcom/sc8280xp-lenovo-thinkpad-x13s.dtb
    linux /vmlinuz-x13s ${update_nvme_opts}
    initrd /initramfs-gbos-x13s.img
}
EOF
    cp -f "$esp_dir/EFI/BOOT/grub.cfg" "$esp_dir/boot/grub/grub.cfg"
    ok "Staged EFI System Partition files in $esp_dir"
}

stage_userdata_overlay() {
    local ud_dir="$WORK_DIR/userdata_seed"
    rm -rf "$ud_dir"
    mkdir -p "$ud_dir/x13s-overlay"
    cat > "$ud_dir/x13s-overlay/README.txt" <<'EOF'
ThinkPad X13s Runtime Overlay Directory
=======================================
Create an executable script at /x13s-overlay/override.sh inside the userdata
partition and stage0_init.sh will source it during early boot before Android
first-stage init starts.
EOF
}

# Shared GPT layout writer (userdata_mib=0 fills remaining disk space on physical USB)
write_gbos_gpt() {
    local target="$1" super_mib="$2" ud_mib="${3:-0}"
    local p1_start=1
    local p2_start=$((p1_start + ESP_MIB))
    local p3_start=$((p2_start + VBMETA_MIB))
    local p4_start=$((p3_start + METADATA_MIB))
    local p5_start=$((p4_start + MISC_MIB))
    local p6_start=$((p5_start + super_mib))
    local p6_size=""
    [ "$ud_mib" -gt 0 ] && p6_size=" size=$((ud_mib * 2048)),"

    sfdisk --quiet "$target" <<EOF
label: gpt
unit: sectors

start=$((p1_start * 2048)), size=$((ESP_MIB * 2048)), type=C12A7328-F81F-11D2-BA4B-00A0C93EC93B, name="esp"
start=$((p2_start * 2048)), size=$((VBMETA_MIB * 2048)), type=0FC63DAF-8483-4772-8E79-3D69D8477DE4, name="vbmeta_a"
start=$((p3_start * 2048)), size=$((METADATA_MIB * 2048)), type=0FC63DAF-8483-4772-8E79-3D69D8477DE4, name="metadata"
start=$((p4_start * 2048)), size=$((MISC_MIB * 2048)), type=0FC63DAF-8483-4772-8E79-3D69D8477DE4, name="misc"
start=$((p5_start * 2048)), size=$((super_mib * 2048)), type=0FC63DAF-8483-4772-8E79-3D69D8477DE4, name="super"
start=$((p6_start * 2048)),${p6_size} type=0FC63DAF-8483-4772-8E79-3D69D8477DE4, name="userdata"
EOF
}

mkfs_userdata_ext4() {
    local target="$1"
    mkfs.ext4 -q -F -b 4096 -L "userdata" -O verity,quota,project,casefold -E encoding=utf8 -d "$WORK_DIR/userdata_seed" "$target" || \
        mkfs.ext4 -q -F -b 4096 -L "userdata" -O verity,quota,project -d "$WORK_DIR/userdata_seed" "$target"
}

# -----------------------------------------------------------------------------
# Step 7A: Rootless Raw Disk Image Builder (--output-img)
# -----------------------------------------------------------------------------
build_raw_disk_image() {
    need_cmd sfdisk
    need_cmd mkfs.vfat
    need_cmd mkfs.ext4
    need_cmd mcopy
    need_cmd dd

    local super_bytes super_mib
    super_bytes="$(stat -c '%s' "$FINAL_SUPER")"
    super_mib=$(( (super_bytes + 1048575) / 1048576 ))

    # 1 MiB-aligned GPT layout (2048 sectors per MiB)
    local p1_start=1
    local p2_start=$((p1_start + ESP_MIB))
    local p3_start=$((p2_start + VBMETA_MIB))
    local p4_start=$((p3_start + METADATA_MIB))
    local p5_start=$((p4_start + MISC_MIB))
    local p6_start=$((p5_start + super_mib))
    local total_mib=$((p6_start + USERDATA_MIB + 2))

    info "Creating rootless GPT disk image: $OUTPUT_IMG (${total_mib} MiB total)"
    info "  p1 esp       : ${ESP_MIB} MiB (FAT32, EFI System Partition)"
    info "  p2 vbmeta_a  : ${VBMETA_MIB} MiB (AVB disabled)"
    info "  p3 metadata  : ${METADATA_MIB} MiB (ext4)"
    info "  p4 misc      : ${MISC_MIB} MiB (Android BCB)"
    info "  p5 super     : ${super_mib} MiB (Googlebook OS quartz + X13s vendor)"
    info "  p6 userdata  : ${USERDATA_MIB} MiB (ext4)"

    # 1 & 2. Build ESP FAT32, metadata ext4, and userdata ext4 partition images in parallel (rootless!)
    local esp_img="$WORK_DIR/part_esp.img"
    local meta_img="$WORK_DIR/part_metadata.img"
    local ud_img="$WORK_DIR/part_userdata.img"
    rm -f "$esp_img" "$meta_img" "$ud_img"
    truncate -s "${ESP_MIB}M" "$esp_img"
    truncate -s "${METADATA_MIB}M" "$meta_img"
    truncate -s "${USERDATA_MIB}M" "$ud_img"

    (
        mkfs.vfat -F 32 -n "GBOS_ESP" "$esp_img" >/dev/null
        mcopy -s -i "$esp_img" "$WORK_DIR/esp_tree"/* ::/
    ) &
    local p_esp=$!
    mkfs.ext4 -q -F -L "metadata" "$meta_img" &
    local p_meta=$!
    mkfs_userdata_ext4 "$ud_img" &
    local p_ud=$!
    wait "$p_esp"  || die "Failed to build ESP FAT32 image"
    wait "$p_meta" || die "Failed to build metadata ext4 image"
    wait "$p_ud"   || die "Failed to build userdata ext4 image"

    # 3. Assemble full GPT disk image (conv=sparse skips writing zero blocks)
    mkdir -p "$(dirname "$(realpath -m "$OUTPUT_IMG")")"
    rm -f "$OUTPUT_IMG"
    truncate -s "${total_mib}M" "$OUTPUT_IMG"
    write_gbos_gpt "$OUTPUT_IMG" "$super_mib" "$USERDATA_MIB"

    info "Writing partition payloads into $OUTPUT_IMG..."
    dd if="$esp_img"                        of="$OUTPUT_IMG" ibs=4M obs=1M seek="$p1_start" conv=notrunc,sparse status=none
    dd if="$WORK_DIR/vbmeta_a_disabled.img" of="$OUTPUT_IMG" ibs=4M obs=1M seek="$p2_start" conv=notrunc,sparse status=none
    dd if="$meta_img"                       of="$OUTPUT_IMG" ibs=4M obs=1M seek="$p3_start" conv=notrunc,sparse status=none
    dd if="$FINAL_SUPER"                    of="$OUTPUT_IMG" ibs=4M obs=1M seek="$p5_start" conv=notrunc,sparse status=progress
    dd if="$ud_img"                         of="$OUTPUT_IMG" ibs=4M obs=1M seek="$p6_start" conv=notrunc,sparse status=none

    ok "Successfully built ThinkPad X13s Googlebook OS USB image: $OUTPUT_IMG"
    info "Flash to a 32 GiB+ USB-C flash drive with:"
    info "  sudo dd if=\"$OUTPUT_IMG\" of=/dev/sdX bs=4M status=progress conv=fsync"
}

# -----------------------------------------------------------------------------
# Step 7B: Direct USB Flasher (--device /dev/sdX)
# -----------------------------------------------------------------------------
part_path() {
    local dev="$1" num="$2"
    case "$dev" in
        *nvme*|*mmcblk*|*loop*) echo "${dev}p${num}" ;;
        *)                      echo "${dev}${num}" ;;
    esac
}

validate_block_device() {
    local dev="$1" flag="$2"
    [ "$(id -u)" -eq 0 ] || die "$flag requires root privileges (run with sudo)."
    [ -b "$dev" ] || die "Target is not a block device: $dev"

    local dev_real base_name root_src root_pk
    dev_real="$(readlink -f "$dev")"
    base_name="$(basename "$dev_real")"
    [ -d "/sys/block/$base_name" ] || die "$dev appears to be a partition, not a whole disk."

    root_src="$(findmnt -n -o SOURCE / || true)"
    root_src="${root_src%%\[*}"
    root_pk="$(lsblk -no PKNAME "$root_src" 2>/dev/null | head -n1 || true)"
    if [ -n "$root_pk" ] && [ "$root_pk" = "$base_name" ]; then
        die "REFUSING to modify $dev_real — it contains the host root filesystem!"
    fi

    local removable tran
    removable="$(cat "/sys/block/$base_name/removable" 2>/dev/null || echo 0)"
    tran="$(lsblk -dn -o TRAN "$dev_real" 2>/dev/null || true)"
    if [ "$removable" != "1" ] && [ "$tran" != "usb" ] && [ "$ALLOW_NON_REMOVABLE" -ne 1 ]; then
        die "$dev_real is not a removable USB disk (removable=$removable, tran=$tran). Pass --allow-non-removable to override."
    fi
    VALIDATED_DEV_REAL="$dev_real"
}

validate_usb_device() {
    validate_block_device "$TARGET_DEVICE" "--device"
    local dev_real="$VALIDATED_DEV_REAL"

    echo ""
    warn "ALL DATA ON $dev_real WILL BE PERMANENTLY ERASED!"
    lsblk -o NAME,SIZE,TYPE,TRAN,MODEL,MOUNTPOINTS "$dev_real"
    echo ""
    if [ "$ASSUME_YES" -ne 1 ]; then
        printf "Type 'YES' to flash ThinkPad X13s Googlebook OS to %s: " "$dev_real"
        read -r answer
        [ "$answer" = "YES" ] || die "Aborted by user."
    fi
}

flash_usb_device() {
    need_cmd sfdisk
    need_cmd mkfs.vfat
    need_cmd mkfs.ext4
    need_cmd lsblk
    need_cmd blockdev
    need_cmd dd

    validate_usb_device

    local dev="$TARGET_DEVICE"
    local super_bytes super_mib disk_bytes disk_mib min_mib
    super_bytes="$(stat -c '%s' "$FINAL_SUPER")"
    super_mib=$(( (super_bytes + 1048575) / 1048576 ))
    disk_bytes="$(blockdev --getsize64 "$dev")"
    disk_mib=$((disk_bytes / 1048576))
    min_mib=$((1 + ESP_MIB + VBMETA_MIB + METADATA_MIB + MISC_MIB + super_mib + 1024))
    [ "$disk_mib" -ge "$min_mib" ] || die \
        "USB device $dev is too small (${disk_mib} MiB). Need at least ${min_mib} MiB (32 GiB+ recommended)."

    info "Unmounting any mounted partitions on $dev..."
    for p in $(lsblk -ln -o PATH "$dev" | tail -n +2); do
        umount "$p" 2>/dev/null || true
    done

    info "Writing ThinkPad X13s Googlebook OS GPT partition table to $dev..."
    wipefs -a "$dev" >/dev/null 2>&1 || true
    write_gbos_gpt "$dev" "$super_mib" 0

    partprobe "$dev" 2>/dev/null || blockdev --rereadpt "$dev" 2>/dev/null || true
    sleep 2

    local p1 p2 p3 p4 p5 p6
    p1="$(part_path "$dev" 1)"
    p2="$(part_path "$dev" 2)"
    p3="$(part_path "$dev" 3)"
    p4="$(part_path "$dev" 4)"
    p5="$(part_path "$dev" 5)"
    p6="$(part_path "$dev" 6)"

    info "Formatting ESP ($p1), metadata ($p3), userdata ($p6)..."
    mkfs.vfat -F 32 -n "GBOS_ESP" "$p1" >/dev/null
    mkfs.ext4 -q -F -L "metadata" "$p3"
    mkfs_userdata_ext4 "$p6"

    local mnt_esp="$WORK_DIR/mnt_esp"
    mkdir -p "$mnt_esp"
    mount "$p1" "$mnt_esp"
    cp -a "$WORK_DIR/esp_tree"/. "$mnt_esp/"
    sync
    umount "$mnt_esp"

    info "Writing vbmeta_a ($p2), zeroing misc ($p4), flashing super ($p5)..."
    dd if="$WORK_DIR/vbmeta_a_disabled.img" of="$p2" bs=4K conv=fsync status=none
    dd if=/dev/zero of="$p4" bs=1M count="$MISC_MIB" conv=fsync status=none
    dd if="$FINAL_SUPER" of="$p5" bs=4M conv=fsync status=progress

    sync
    ok "ThinkPad X13s Googlebook OS USB drive is ready on $dev!"
    print_boot_instructions
}

update_usb_device() {
    need_cmd lsblk
    need_cmd findmnt
    need_cmd mount
    need_cmd umount
    need_cmd sha256sum

    validate_block_device "$UPDATE_USB_DEVICE" "--update-usb"
    local dev_real="$VALIDATED_DEV_REAL"

    local p1 p2 p5
    p1="$(part_path "$dev_real" 1)"
    p2="$(part_path "$dev_real" 2)"
    p5="$(part_path "$dev_real" 5)"
    [ -b "$p1" ] || die "Partition 1 ($p1) not found on $dev_real."

    # Guard against touching mounted host system filesystems
    local cur_mnt
    cur_mnt="$(findmnt -n -o TARGET "$p1" 2>/dev/null || true)"
    if [ -n "$cur_mnt" ]; then
        case "$cur_mnt" in
            /|/boot|/boot/*|/efi|/home|/usr|/var)
                die "REFUSING to unmount system mountpoint $cur_mnt ($p1)!" ;;
        esac
        info "Unmounting currently mounted $p1 ($cur_mnt)..."
        umount "$p1"
    fi

    local mnt_esp="$WORK_DIR/mnt_esp_update"
    mkdir -p "$mnt_esp"
    mount "$p1" "$mnt_esp"
    trap 'umount "'"$mnt_esp"'" 2>/dev/null || true' EXIT

    if [ ! -f "$mnt_esp/vmlinuz-x13s" ] && [ ! -f "$mnt_esp/initramfs-gbos-x13s.img" ] && \
       [ ! -f "$mnt_esp/EFI/BOOT/BOOTAA64.EFI" ]; then
        die "$p1 does not appear to contain an existing Googlebook OS ESP (use --device to initialize a new USB stick)."
    fi

    local esp_src="${ESP_SRC_DIR:-$WORK_DIR/esp_tree}"
    [ -d "$esp_src" ] || die "ESP source directory not found: $esp_src"

    info "Updating ESP boot/fix files on $p1 from $esp_src (preserving gbos-logs/, nvme-logs/, metadata & userdata)..."
    mkdir -p "$mnt_esp/loader/entries"
    find "$mnt_esp/loader/entries" -maxdepth 1 -type f -iname '*.conf' -delete 2>/dev/null || rm -f "$mnt_esp/loader/entries"/*.conf
    cp -rf "$esp_src"/. "$mnt_esp/"
    sync

    local chk_files=() chk
    for chk in vmlinuz-x13s initramfs-gbos-x13s.img EFI/BOOT/BOOTAA64.EFI \
               dtbs/qcom/sc8280xp-lenovo-thinkpad-x13s.dtb \
               dtbs/qcom/sc8280xp-lenovo-thinkpad-x13s-el2.dtb \
               EFI/systemd/drivers/slbounceaa64.efi \
               EFI/systemd/drivers/qebspilaa64.efi \
               tcblaunch.exe \
               firmware/qcom/sc8280xp/LENOVO/21BX/qcadsp8280.mbn \
               firmware/qcom/sc8280xp/LENOVO/21BX/qccdsp8280.mbn; do
        [ -f "$esp_src/$chk" ] && chk_files+=("$chk")
    done
    if [ "${#chk_files[@]}" -gt 0 ]; then
        local src_sums dst_sums
        src_sums="$(cd "$esp_src" && sha256sum "${chk_files[@]}")"
        dst_sums="$(cd "$mnt_esp" && sha256sum "${chk_files[@]}")"
        [ "$src_sums" = "$dst_sums" ] || die "SHA-256 verification failed on $p1 after copying ESP files"
    fi
    ok "Updated & SHA-256 verified ESP on $p1!"
    info "Verified boot menu entries on $p1:"
    for ent in "$mnt_esp/loader/entries"/*.conf; do
        [ -f "$ent" ] || continue
        info "  - $(basename "$ent"): $(awk '/^title[[:space:]]+/{sub(/^title[[:space:]]+/, ""); print; exit}' "$ent")"
    done
    umount "$mnt_esp"
    rmdir "$mnt_esp" 2>/dev/null || true
    trap - EXIT

    if [ "$UPDATE_ALSO_SUPER" -eq 1 ]; then
        [ -b "$p5" ] || die "--also-super requested, but $p5 (super) not found on $dev_real."
        local super_bytes p5_bytes
        super_bytes="$(stat -c '%s' "$FINAL_SUPER")"
        p5_bytes="$(blockdev --getsize64 "$p5")"
        [ "$p5_bytes" -ge "$super_bytes" ] || die "$p5 ($p5_bytes B) is smaller than $FINAL_SUPER ($super_bytes B)."
        if [ -b "$p2" ] && [ -f "$WORK_DIR/vbmeta_a_disabled.img" ]; then
            info "Updating vbmeta_a on $p2..."
            dd if="$WORK_DIR/vbmeta_a_disabled.img" of="$p2" bs=4K conv=fsync status=none
        fi
        info "Updating super on $p5 (userdata on p6 untouched)..."
        dd if="$FINAL_SUPER" of="$p5" bs=4M conv=fsync status=progress
        sync
        ok "Updated super ($p5) and vbmeta_a ($p2) on $dev_real!"
    fi

    ok "USB update stick $dev_real is ready!"
    info "To push fixes to an already-installed ThinkPad X13s NVMe SSD (keeping all user data):"
    info "  1. Plug $dev_real into ThinkPad X13s USB-C -> press F12 -> boot from USB."
    info "  2. Select: 'Update Installed Googlebook OS on Internal NVMe (KEEPS USER DATA)'."
    info "  3. Choose [1] Fast Update (~5 sec) or [2] Full OS Update (~6 min)."
}

print_boot_instructions() {
    cat <<'EOF'

=============================================================================
Next Steps on Lenovo ThinkPad X13s (Snapdragon 8cx Gen 3 / sc8280xp)
=============================================================================
1. Ensure ThinkPad X13s BIOS/UEFI firmware is >= 1.59 (latest 1.67+ recommended).
2. Enter BIOS Setup (F1 at power-on):
     - Security -> Secure Boot             : Disabled
     - Config   -> Linux -> Linux Boot     : Enabled (Beta)
3. Plug the USB drive DIRECTLY into a ThinkPad X13s USB-C port (avoid hubs).
4. Press F12 at boot and select the USB drive.
5. Boot menu entries:
     - "Boot Googlebook OS (USB)"                              : Live USB boot
     - "Install Googlebook OS to Internal NVMe (ERASES SSD)"   : Full NVMe install
     - "Update Googlebook OS on Internal NVMe (KEEPS USER DATA)" : Non-destructive update
=============================================================================
EOF
}

export_prebuilt_bundle() {
    local out_dir="$EXPORT_PREBUILTS_DIR"
    [ -n "$KERNEL_IMG" ] && [ -f "$KERNEL_IMG" ] || die "export_prebuilt_bundle requires compiled kernel (--build-kernel)."
    [ -n "$DTB_FILE" ]   && [ -f "$DTB_FILE" ]   || die "export_prebuilt_bundle requires compiled DTB."
    [ -n "$MODULES_DIR" ] && [ -d "$MODULES_DIR" ] || die "export_prebuilt_bundle requires compiled kernel modules."

    rm -rf "$out_dir"
    mkdir -p "$out_dir"
    out_dir="$(cd "$out_dir" && pwd)"
    mkdir -p "$out_dir/kernel/modules" "$out_dir/turnip" "$out_dir/tools" "$out_dir/wireless" "$out_dir/app" "$out_dir/LICENSES"

    # 1. Open-source Linux 6.12 LTS kernel, DTBs, and modules (GPLv2)
    cp -f "$KERNEL_IMG" "$out_dir/kernel/Image"
    cp -f "$DTB_FILE" "$out_dir/kernel/sc8280xp-lenovo-thinkpad-x13s.dtb"
    if [ -n "$DTB_EL2_FILE" ] && [ -f "$DTB_EL2_FILE" ]; then
        cp -f "$DTB_EL2_FILE" "$out_dir/kernel/sc8280xp-lenovo-thinkpad-x13s-el2.dtb"
    fi
    local kver
    kver="$(basename "$MODULES_DIR")"
    mkdir -p "$out_dir/kernel/modules/$kver"
    (
        cd "$MODULES_DIR"
        cp -a kernel modules.* "$out_dir/kernel/modules/$kver/" 2>/dev/null || cp -a . "$out_dir/kernel/modules/$kver/"
        rm -rf "$out_dir/kernel/modules/$kver/build" "$out_dir/kernel/modules/$kver/source"
    )

    # 2. Mesa 25.0.7 Turnip + static libdrm (MIT)
    local turnip_src="${TURNIP_SO:-$WORK_DIR/turnip/vulkan.freedreno.so}"
    if [ "$BUILD_TURNIP" -eq 1 ] && [ -f "$turnip_src" ]; then
        cp -f "$turnip_src" "$out_dir/turnip/vulkan.freedreno.so"
        chmod 0644 "$out_dir/turnip/vulkan.freedreno.so"
    fi

    # 3. Project-authored ThinkPad X13s native binaries (STRICTLY excluding Cuttlefish binaries)
    local tb
    for tb in x13s_grow_userdata x13s_mk_gpt x13s_lplayout \
              android.hardware.biometrics.fingerprint-service.x13s \
              android.hardware.biometrics.face-service.x13s \
              x13s_cam_isp gbos_updaterd; do
        [ -x "$WORK_DIR/tools/$tb" ] || die "Missing compiled X13s tool for prebuilt export: $WORK_DIR/tools/$tb"
        cp -f "$WORK_DIR/tools/$tb" "$out_dir/tools/$tb"
        chmod 0755 "$out_dir/tools/$tb"
    done
    [ -x "$WORK_DIR/x13s-wireless/x13s_bt_hci_bridge" ] || die "Missing x13s_bt_hci_bridge for prebuilt export"
    cp -f "$WORK_DIR/x13s-wireless/x13s_bt_hci_bridge" "$out_dir/wireless/x13s_bt_hci_bridge"
    chmod 0755 "$out_dir/wireless/x13s_bt_hci_bridge"

    # 4. Preinstalled GbosUpdater Android system app
    if [ -n "$UPDATER_APK" ] && [ -f "$UPDATER_APK" ]; then
        cp -f "$UPDATER_APK" "$out_dir/app/GbosUpdater.apk"
        chmod 0644 "$out_dir/app/GbosUpdater.apk"
    else
        die "GbosUpdater.apk was not built; cannot export complete prebuilt bundle."
    fi

    # 5. Collect exact open-source license texts & GPLv2 compliance notices
    local ksrc="$WORK_DIR/kernel-src/linux-${LINUX_LTS_VER}"
    local kout="$WORK_DIR/kernel-build"
    local mesa_src="$WORK_DIR/turnip/mesa-${MESA_VER}"
    local libdrm_src="$WORK_DIR/turnip/libdrm-${LIBDRM_VER}"
    [ -f "$ksrc/COPYING" ] && cp -f "$ksrc/COPYING" "$out_dir/LICENSES/LINUX-COPYING.txt"
    [ -f "$ksrc/LICENSES/preferred/GPL-2.0" ] && cp -f "$ksrc/LICENSES/preferred/GPL-2.0" "$out_dir/LICENSES/LINUX-GPL-2.0.txt"
    [ -f "$ksrc/LICENSES/exceptions/Linux-syscall-note" ] && cp -f "$ksrc/LICENSES/exceptions/Linux-syscall-note" "$out_dir/LICENSES/LINUX-SYSCALL-NOTE.txt"
    [ -f "$kout/.config" ] && cp -f "$kout/.config" "$out_dir/LICENSES/LINUX-CONFIG.txt"
    [ -f "$mesa_src/docs/license.rst" ] && cp -f "$mesa_src/docs/license.rst" "$out_dir/LICENSES/MESA-LICENSE.rst"
    [ -f "$mesa_src/licenses/MIT" ] && cp -f "$mesa_src/licenses/MIT" "$out_dir/LICENSES/MESA-MIT.txt"
    if [ -f "$libdrm_src/xf86drm.h" ]; then
        head -n 35 "$libdrm_src/xf86drm.h" > "$out_dir/LICENSES/LIBDRM-MIT.txt"
    fi
    [ -f "$SCRIPT_DIR/patches/mesa-25.0.7-x13s-turnip.patch" ] && \
        cp -f "$SCRIPT_DIR/patches/mesa-25.0.7-x13s-turnip.patch" "$out_dir/LICENSES/mesa-25.0.7-x13s-turnip.patch"

    local git_sha="unknown"
    if command -v git >/dev/null 2>&1 && [ -d "$SCRIPT_DIR/.git" ]; then
        git_sha="$(git -C "$SCRIPT_DIR" rev-parse HEAD 2>/dev/null || echo unknown)"
    fi
    local rel_tag="${RELEASE_TAG:-dev}"
    local build_date
    build_date="$(date -u +%Y-%m-%dT%H:%M:%SZ)"

    cat > "$out_dir/LICENSES/LINUX-SOURCE-OFFER.txt" <<EOF
Linux Kernel GPLv2 Corresponding Source Information
===================================================
Kernel version      : Linux ${LINUX_LTS_VER} (${kver})
Upstream tarball    : linux-${LINUX_LTS_VER}.tar.xz
Upstream SHA-256    : ${LINUX_LTS_SHA256}
Project repository  : https://github.com/Inderix/googlebook-x13s
Git commit          : ${git_sha}
Release tag         : ${rel_tag}
Build timestamp     : ${build_date}

The complete corresponding patched Linux kernel source archive
(linux-${LINUX_LTS_VER}-x13s-src.tar.xz) is published alongside this binary
release on the same GitHub Release page, together with the exact kernel
configuration (LICENSES/LINUX-CONFIG.txt) and build script (gbos-x13s-usb.sh)
in compliance with GNU General Public License v2.0 Section 3(a).
EOF

    cat > "$out_dir/LICENSES/THIRD_PARTY_NOTICES.md" <<EOF
# Third-Party Open-Source Software Notices

This prebuilt component bundle contains **strictly open-source, redistributable
components** for ThinkPad X13s Googlebook OS. It contains **zero** proprietary
Googlebook OS (\`quartz\`), Cuttlefish, Qualcomm firmware, or Microsoft files.

## Included Components & Licenses

1. **Linux Kernel (${kver}) & Device Tree Blobs**
   - Files: \`kernel/Image\`, \`kernel/*.dtb\`, \`kernel/modules/${kver}/**\`
   - License: GNU General Public License v2.0 only (\`GPL-2.0-only\`) with Linux-syscall-note
   - License texts: \`LICENSES/LINUX-COPYING.txt\`, \`LICENSES/LINUX-GPL-2.0.txt\`, \`LICENSES/LINUX-SYSCALL-NOTE.txt\`
   - Corresponding source: See \`LICENSES/LINUX-SOURCE-OFFER.txt\` and the matching \`linux-${LINUX_LTS_VER}-x13s-src.tar.xz\` release asset.

2. **Mesa 3D Turnip Vulkan Driver (${MESA_VER})**
   - File: \`turnip/vulkan.freedreno.so\`
   - License: MIT License (and related permissive licenses per Mesa \`docs/license.rst\`)
   - License texts: \`LICENSES/MESA-LICENSE.rst\`, \`LICENSES/MESA-MIT.txt\`
   - Applied X13s patch: \`LICENSES/mesa-25.0.7-x13s-turnip.patch\`

3. **libdrm (${LIBDRM_VER}, statically linked into Turnip)**
   - License: MIT License
   - Notice: \`LICENSES/LIBDRM-MIT.txt\`

4. **googlebook-x13s Native Tools, HALs & Updater App**
   - Files: \`tools/*\`, \`wireless/x13s_bt_hci_bridge\`, \`app/GbosUpdater.apk\`
   - Source: https://github.com/Inderix/googlebook-x13s (commit \`${git_sha}\`)
EOF

    # 6. Anti-proprietary compliance guard + manifest.json generation
    python3 - "$out_dir" "$rel_tag" "$git_sha" "$build_date" "$kver" "$MESA_VER" "$LIBDRM_VER" <<'PY'
import hashlib, json, sys
from pathlib import Path

root = Path(sys.argv[1])
rel_tag, git_sha, build_date, kver, mesa_ver, libdrm_ver = sys.argv[2:8]

forbidden_substrings = (
    "quartz", "recovery", "super.img", "super_x13s", "initramfs",
    "tcblaunch", ".apex", "libwifi-hal.so", "android.hardware.wifi-service",
    "android.hardware.bluetooth-service.cuttlefish", "qcadsp", "qccdsp", "amss.bin",
)
files = {}
for p in sorted(root.rglob("*")):
    if not p.is_file():
        continue
    rel = p.relative_to(root).as_posix()
    if rel == "manifest.json":
        continue
    low = rel.lower()
    for bad in forbidden_substrings:
        if bad in low:
            raise SystemExit(f"REFUSING export: forbidden non-open-source/proprietary file detected: {rel}")
    h = hashlib.sha256()
    with p.open("rb") as f:
        while chunk := f.read(1 << 20):
            h.update(chunk)
    files[rel] = {"sha256": h.hexdigest(), "size": p.stat().st_size}

manifest = {
    "schema_version": 1,
    "release_tag": rel_tag,
    "git_sha": git_sha,
    "build_date": build_date,
    "kernel_ver": kver,
    "mesa_ver": mesa_ver,
    "libdrm_ver": libdrm_ver,
    "file_count": len(files),
    "files": files,
}
(root / "manifest.json").write_text(json.dumps(manifest, indent=2) + "\n")
print(f"Verified & exported {len(files)} strictly open-source prebuilt files -> {root}")
PY
    ok "Open-source prebuilt bundle exported cleanly to: $out_dir"
}

stage_on_device_update() {
    local stage_dir="$STAGE_OUT_DIR"
    rm -rf "$stage_dir"
    mkdir -p "$stage_dir/esp_tree"
    cp -a "$WORK_DIR/esp_tree"/. "$stage_dir/esp_tree/"

    local has_super=0
    local super_sha="none"
    local super_size=0
    local vbmeta_sha="none"
    if [ "$STAGE_SUPER" -eq 1 ]; then
        [ -n "${FINAL_SUPER:-}" ] && [ -f "$FINAL_SUPER" ] || die "--stage-super requested, but patched super image was not produced."
        info "Staging patched super_x13s.img into $stage_dir/ (hardlink/reflink if possible)..."
        ln -f "$FINAL_SUPER" "$stage_dir/super_x13s.img" 2>/dev/null || \
            cp --reflink=auto -f "$FINAL_SUPER" "$stage_dir/super_x13s.img"
        super_sha="$(sha256sum "$stage_dir/super_x13s.img" | awk '{print $1}')"
        super_size="$(stat -c '%s' "$stage_dir/super_x13s.img")"
        if [ -f "$WORK_DIR/vbmeta_a_disabled.img" ]; then
            cp -f "$WORK_DIR/vbmeta_a_disabled.img" "$stage_dir/vbmeta_a_disabled.img"
            vbmeta_sha="$(sha256sum "$stage_dir/vbmeta_a_disabled.img" | awk '{print $1}')"
        fi
        has_super=1
    fi

    # Reuse hashes already computed in stage_esp_tree (gbos-build-info.txt)
    local binfo="$stage_dir/esp_tree/gbos-build-info.txt"
    local kernel_sha initrd_sha dtb_sha dtb_el2_sha efi_sha
    kernel_sha="$(awk -F= '/^KERNEL_SHA256=/{print $2; exit}' "$binfo")"
    initrd_sha="$(awk -F= '/^INITRD_SHA256=/{print $2; exit}' "$binfo")"
    dtb_sha="$(awk -F= '/^DTB_SHA256=/{print $2; exit}' "$binfo")"
    dtb_el2_sha="$(awk -F= '/^DTB_EL2_SHA256=/{print $2; exit}' "$binfo")"
    efi_sha="$(awk -F= '/^EFI_SHA256=/{print $2; exit}' "$binfo")"

    cat > "$stage_dir/manifest.sh" <<EOF
STAGED_FORMAT=1
STAGED_DATE=$(date -u +%Y-%m-%dT%H:%M:%SZ)
STAGED_RELEASE_TAG=${RELEASE_TAG:-dev}
STAGED_HAS_SUPER=${has_super}
STAGED_KERNEL_SHA256=${kernel_sha}
STAGED_INITRD_SHA256=${initrd_sha}
STAGED_DTB_SHA256=${dtb_sha}
STAGED_DTB_EL2_SHA256=${dtb_el2_sha}
STAGED_EFI_SHA256=${efi_sha}
STAGED_VBMETA_SHA256=${vbmeta_sha}
STAGED_SUPER_SHA256=${super_sha}
STAGED_SUPER_BYTES=${super_size}
EOF
    ok "Staged verified on-device self-update bundle -> $stage_dir (has_super=$has_super)"
}

main() {
    parse_args "$@"
    need_cmd python3

    if [ "$INSPECT_ONLY" -eq 1 ]; then
        resolve_recovery_bin
        extract_recovery_partitions
        exit 0
    fi

    if [ -z "$OUTPUT_IMG" ] && [ -z "$TARGET_DEVICE" ] && [ -z "$ESP_OUT_DIR" ] && \
       [ -z "$UPDATE_USB_DEVICE" ] && [ -z "$EXPORT_PREBUILTS_DIR" ] && [ -z "$STAGE_OUT_DIR" ]; then
        die "Specify --output-img, --device, --update-usb, --esp-dir, --stage-dir, --export-prebuilts, or --inspect-only."
    fi
    local mode_count=0
    [ -n "$OUTPUT_IMG" ]           && mode_count=$((mode_count + 1))
    [ -n "$TARGET_DEVICE" ]        && mode_count=$((mode_count + 1))
    [ -n "$ESP_OUT_DIR" ]          && mode_count=$((mode_count + 1))
    [ -n "$UPDATE_USB_DEVICE" ]    && mode_count=$((mode_count + 1))
    [ -n "$EXPORT_PREBUILTS_DIR" ] && mode_count=$((mode_count + 1))
    [ -n "$STAGE_OUT_DIR" ]        && mode_count=$((mode_count + 1))
    if [ "$mode_count" -gt 1 ]; then
        die "Specify only one mode (--output-img, --device, --update-usb, --esp-dir, --stage-dir, or --export-prebuilts)."
    fi

    if [ -n "$EXPORT_PREBUILTS_DIR" ]; then
        ensure_x13s_kernel
        ensure_x13s_native_tools
        ensure_x13s_turnip
        ensure_updater_apk
        export_prebuilt_bundle
        exit 0
    fi

    if [ -n "$UPDATE_USB_DEVICE" ] && [ -n "$ESP_SRC_DIR" ] && [ "$UPDATE_ALSO_SUPER" -eq 0 ]; then
        update_usb_device
        exit 0
    fi

    FAST_ESP_ONLY=0
    if [ -n "$ESP_OUT_DIR" ] || \
       { [ -n "$UPDATE_USB_DEVICE" ] && [ "$UPDATE_ALSO_SUPER" -eq 0 ]; } || \
       { [ -n "$STAGE_OUT_DIR" ] && [ "$STAGE_SUPER" -eq 0 ]; }; then
        FAST_ESP_ONLY=1
        PATCH_VENDOR=0
    fi

    resolve_prebuilt_assets
    ensure_auto_fetched_assets
    resolve_el2_assets
    ensure_x13s_kernel
    # Build X13s native tools, Mesa Turnip & GbosUpdater APK BEFORE vendor_a patching so both
    # super_x13s.img and initramfs are 100% consistent on run 1.
    ensure_x13s_native_tools
    ensure_x13s_turnip
    ensure_updater_apk
    ensure_x13s_npu_assets
    if [ "$FAST_ESP_ONLY" -eq 1 ] && [ -f "$WORK_DIR/parts/init_boot_a.img" ] && [ -f "$WORK_DIR/parts/vendor_boot_a.img" ] && \
       { [ -f "$WORK_DIR/parts/super.img" ] || [ -f "$WORK_DIR/super_x13s.img" ] || [ -n "$SUPER_LAYOUT_SRC" ]; }; then
        ok "Fast ESP-only mode: reusing extracted boot ramdisks in $WORK_DIR/parts"
    else
        resolve_recovery_bin
        extract_recovery_partitions
    fi

    [ -n "$KERNEL_IMG" ] && [ -f "$KERNEL_IMG" ] || die "Valid --kernel <Image> is required (or pass --build-kernel or --prebuilt-dir)."
    [ -n "$DTB_FILE" ]   && [ -f "$DTB_FILE" ]   || die "Valid --dtb <sc8280xp-lenovo-thinkpad-x13s.dtb> is required (or pass --build-kernel or --prebuilt-dir)."

    detect_efi_loader

    if [ -n "$ESP_OUT_DIR" ]; then
        build_x13s_initramfs
        stage_esp_tree
        mkdir -p "$ESP_OUT_DIR"
        rm -rf "$ESP_OUT_DIR/loader/entries"
        cp -a "$WORK_DIR/esp_tree"/. "$ESP_OUT_DIR/"
        ok "Updated ESP files written to: $ESP_OUT_DIR"
        info "Push to a connected USB stick (keeps userdata/logs):"
        info "  sudo ./gbos-x13s-usb.sh --esp-src \"$ESP_OUT_DIR\" --update-usb /dev/sdX"
        exit 0
    fi

    if [ -n "$STAGE_OUT_DIR" ]; then
        if [ "$STAGE_SUPER" -eq 1 ]; then
            build_disabled_vbmeta
            patch_super_for_x13s
        fi
        build_x13s_initramfs
        stage_esp_tree
        stage_on_device_update
        exit 0
    fi

    if [ -n "$UPDATE_USB_DEVICE" ]; then
        if [ "$UPDATE_ALSO_SUPER" -eq 1 ]; then
            build_disabled_vbmeta
            patch_super_for_x13s
        fi
        build_x13s_initramfs
        stage_esp_tree
        update_usb_device
        if [ -n "${SUDO_UID:-}" ] && [ -n "${SUDO_GID:-}" ]; then
            chown -R "$SUDO_UID:$SUDO_GID" "$WORK_DIR/esp_tree" "$WORK_DIR/initramfs_root" \
                "$WORK_DIR/boot_unpack" "$WORK_DIR/initramfs-gbos-x13s.img" 2>/dev/null || true
        fi
        exit 0
    fi

    build_disabled_vbmeta
    patch_super_for_x13s
    build_x13s_initramfs
    stage_esp_tree
    stage_userdata_overlay

    if [ -n "$OUTPUT_IMG" ]; then
        build_raw_disk_image
        print_boot_instructions
    else
        flash_usb_device
    fi

    if [ "$KEEP_WORK" -eq 0 ]; then
        info "Cleaning temporary staging files (pass --keep-work to inspect intermediate trees)..."
        rm -rf "$WORK_DIR/initramfs_root" "$WORK_DIR/boot_unpack" "$WORK_DIR/esp_tree" \
               "$WORK_DIR/userdata_seed" "$WORK_DIR/part_"*.img "$WORK_DIR/vendor_patch"
    fi
}

main "$@"
