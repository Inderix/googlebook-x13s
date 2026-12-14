#!/system/bin/sh
# =============================================================================
# gbos_updater_build.sh
#
# On-device build & staging worker invoked as root by gbos_updaterd.
# Bootstraps a lightweight Alpine aarch64 assembly rootfs on /data/gbos-updater/,
# downloads the strictly open-source GitHub Release prebuilt bundle + matching
# repo scripts, assembles the updated ESP & patched super.img locally using
# the user's own Googlebook OS (quartz) recovery.zip, verifies SHA-256 sums,
# and arms /postinstall/.gbos_pending_update for Stage-0 self-installation.
# =============================================================================

set -eu

UPDATER_ROOT="/data/gbos-updater"
ROOTFS="$UPDATER_ROOT/rootfs"
ROOTFS_TAR="$UPDATER_ROOT/alpine-minirootfs.tar.gz"
ROOTFS_MARKER="$ROOTFS/.gbos_rootfs_ready"
PENDING_FLAG="/postinstall/.gbos_pending_update"

MODE="${GBOS_UPDATE_MODE:-full}"
RELEASE_TAG="${GBOS_RELEASE_TAG:-latest}"
PREBUILT_URL="${GBOS_PREBUILT_URL:-}"
PREBUILT_SHA256="${GBOS_PREBUILT_SHA256:-}"
REPO_URL="${GBOS_REPO_URL:-}"
QUARTZ_ZIP="${GBOS_QUARTZ_ZIP:-$UPDATER_ROOT/quartz-recovery.zip}"

BB=""
if [ -x /postinstall/busybox ]; then
    BB="/postinstall/busybox"
fi

progress() {
    echo "@@PROGRESS $1 $2"
}

fail() {
    echo "@@ERROR $1"
    echo "[FAIL] $1" >&2
    exit 1
}

[ -n "$PREBUILT_URL" ] || fail "Missing GBOS_PREBUILT_URL"
[ -n "$REPO_URL" ]     || fail "Missing GBOS_REPO_URL"
[ -f "$QUARTZ_ZIP" ]   || fail "Quartz recovery zip not found at $QUARTZ_ZIP"

MOUNTED_CHROOT=0
cleanup() {
    if [ "$MOUNTED_CHROOT" = 1 ]; then
        umount "$ROOTFS/postinstall" 2>/dev/null || umount -l "$ROOTFS/postinstall" 2>/dev/null || true
        umount "$ROOTFS/gbos"        2>/dev/null || umount -l "$ROOTFS/gbos"        2>/dev/null || true
        umount "$ROOTFS/sys"         2>/dev/null || umount -l "$ROOTFS/sys"         2>/dev/null || true
        umount "$ROOTFS/proc"        2>/dev/null || umount -l "$ROOTFS/proc"        2>/dev/null || true
        umount "$ROOTFS/dev"         2>/dev/null || umount -l "$ROOTFS/dev"         2>/dev/null || true
        MOUNTED_CHROOT=0
    fi
}
trap cleanup EXIT INT TERM

progress 4 "Checking free storage on /data..."
FREE_KB="$(df -k /data | awk 'NR==2{print $4; exit}')"
FREE_MIB=$(( ${FREE_KB:-0} / 1024 ))
if [ "$MODE" = "full" ]; then
    REQ_MIB=18000
else
    REQ_MIB=3072
fi
echo "[INFO] /data free space: ${FREE_MIB} MiB (required for ${MODE} update: ${REQ_MIB} MiB)"
if [ "$FREE_MIB" -lt "$REQ_MIB" ]; then
    fail "Not enough free space on /data (${FREE_MIB} MiB free; need at least ${REQ_MIB} MiB for ${MODE} update)."
fi

# ---------------------------------------------------------------------------
# 1. Bootstrap lightweight Alpine aarch64 assembly rootfs (~45 MiB) on first run
# ---------------------------------------------------------------------------
mkdir -p "$UPDATER_ROOT/cache" "$UPDATER_ROOT/work" "$UPDATER_ROOT/repo" "$ROOTFS"

write_resolv_conf() {
    mkdir -p "$ROOTFS/etc"
    {
        for prop in net.dns1 net.dns2 net.dns3; do
            d="$(getprop "$prop" 2>/dev/null || true)"
            [ -n "$d" ] && echo "nameserver $d"
        done
        echo "nameserver 1.1.1.1"
        echo "nameserver 8.8.8.8"
    } > "$ROOTFS/etc/resolv.conf"
}

mount_chroot() {
    mkdir -p "$ROOTFS/dev" "$ROOTFS/proc" "$ROOTFS/sys" "$ROOTFS/gbos" "$ROOTFS/postinstall" "$ROOTFS/tmp"
    mount --bind /dev "$ROOTFS/dev"
    mount -t proc proc "$ROOTFS/proc"
    mount -t sysfs sysfs "$ROOTFS/sys"
    mount --bind "$UPDATER_ROOT" "$ROOTFS/gbos"
    if [ -d /postinstall ]; then
        mount --bind /postinstall "$ROOTFS/postinstall"
    fi
    MOUNTED_CHROOT=1
}

if [ ! -f "$ROOTFS_MARKER" ]; then
    progress 8 "Extracting Alpine aarch64 build environment..."
    [ -f "$ROOTFS_TAR" ] || fail "Alpine minirootfs archive missing ($ROOTFS_TAR). Please retry from GbosUpdater."
    rm -rf "$ROOTFS"
    mkdir -p "$ROOTFS"
    if [ -n "$BB" ]; then
        "$BB" tar -xzf "$ROOTFS_TAR" -C "$ROOTFS" || fail "Failed extracting Alpine minirootfs"
    else
        tar -xzf "$ROOTFS_TAR" -C "$ROOTFS" || fail "Failed extracting Alpine minirootfs"
    fi
    rm -f "$ROOTFS_TAR"
    write_resolv_conf
    mount_chroot

    progress 12 "Installing lightweight image-assembly tools (python3, erofs-utils, curl)..."
    chroot "$ROOTFS" /bin/sh -ec '
        export PATH=/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin
        # Use HTTP for initial apk bootstrap (every APK is cryptographically RSA-verified by /etc/apk/keys)
        sed -i "s#^https://#http://#g" /etc/apk/repositories
        apk update
        apk add --no-cache \
            ca-certificates bash python3 curl tar zstd cpio gzip \
            erofs-utils e2fsprogs-extra coreutils findutils
        update-ca-certificates
        sed -i "s#^http://#https://#g" /etc/apk/repositories
    ' || fail "Failed installing Alpine assembly packages"
    : > "$ROOTFS_MARKER"
else
    write_resolv_conf
    mount_chroot
fi

# ---------------------------------------------------------------------------
# 2. Run on-device prebuilt download, repo fetch, and local Quartz image assembly
# ---------------------------------------------------------------------------
progress 20 "Downloading open-source prebuilts & matching project scripts..."

chroot "$ROOTFS" /usr/bin/env \
    PATH="/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin" \
    HOME="/root" \
    GBOS_UPDATE_MODE="$MODE" \
    GBOS_RELEASE_TAG="$RELEASE_TAG" \
    GBOS_PREBUILT_URL="$PREBUILT_URL" \
    GBOS_PREBUILT_SHA256="$PREBUILT_SHA256" \
    GBOS_REPO_URL="$REPO_URL" \
    /bin/bash -euc '
progress() { echo "@@PROGRESS $1 $2"; }
fail()     { echo "@@ERROR $1"; echo "[FAIL] $1" >&2; exit 1; }

CACHE="/gbos/cache"
WORK="/gbos/work"
REPO_DIR="/gbos/repo"
QUARTZ="/gbos/quartz-recovery.zip"
STAGE_TMP="/gbos/staged.tmp"
STAGE_FINAL="/gbos/staged"
mkdir -p "$CACHE" "$WORK" "$REPO_DIR"

# 1 & 2. Download open-source prebuilt bundle + matching repo scripts in parallel
PB_FILE="$CACHE/gbos-x13s-prebuilts-${GBOS_RELEASE_TAG}.tar.zst"
REPO_TAR="$CACHE/repo-${GBOS_RELEASE_TAG}.tar.gz"
need_pb=1
if [ -f "$PB_FILE" ] && [ -n "$GBOS_PREBUILT_SHA256" ]; then
    got="$(sha256sum "$PB_FILE" | awk "{print \$1}")"
    if [ "$got" = "$GBOS_PREBUILT_SHA256" ]; then
        echo "[ OK ] Reusing verified cached prebuilt bundle: $PB_FILE"
        need_pb=0
    else
        rm -f "$PB_FILE"
    fi
fi

pids=()
if [ "$need_pb" -eq 1 ]; then
    progress 25 "Downloading X13s open-source prebuilt modules (${GBOS_RELEASE_TAG})..."
    (
        curl -fL --retry 3 --retry-delay 2 --connect-timeout 20 -o "${PB_FILE}.part" "$GBOS_PREBUILT_URL" || \
            fail "Failed downloading prebuilt bundle from $GBOS_PREBUILT_URL"
        if [ -n "$GBOS_PREBUILT_SHA256" ]; then
            got="$(sha256sum "${PB_FILE}.part" | awk "{print \$1}")"
            if [ "$got" != "$GBOS_PREBUILT_SHA256" ]; then
                rm -f "${PB_FILE}.part"
                fail "Prebuilt bundle SHA-256 mismatch ($got != $GBOS_PREBUILT_SHA256)"
            fi
        fi
        mv -f "${PB_FILE}.part" "$PB_FILE"
        echo "[ OK ] Verified prebuilt bundle SHA-256"
    ) &
    pids+=($!)
fi

(
    curl -fL --retry 3 --retry-delay 2 --connect-timeout 20 -o "${REPO_TAR}.part" "$GBOS_REPO_URL" || \
        fail "Failed downloading repository archive from $GBOS_REPO_URL"
    mv -f "${REPO_TAR}.part" "$REPO_TAR"
) &
pids+=($!)

for pid in "${pids[@]}"; do
    wait "$pid" || fail "Download step failed"
done

progress 35 "Extracting googlebook-x13s build scripts & prebuilt bundle..."
rm -rf "$REPO_DIR/src"
mkdir -p "$REPO_DIR/src"
PB_DIR="$WORK/prebuilts"
rm -rf "$PB_DIR"
mkdir -p "$PB_DIR"
tar -xzf "$REPO_TAR" -C "$REPO_DIR/src" --strip-components=1 &
p_repo=$!
tar --zstd -xf "$PB_FILE" -C "$PB_DIR" &
p_pb=$!
wait "$p_repo" || fail "Failed extracting repo archive"
wait "$p_pb"   || fail "Failed extracting prebuilt bundle"
[ -x "$REPO_DIR/src/gbos-x13s-usb.sh" ] || chmod +x "$REPO_DIR/src/gbos-x13s-usb.sh"

EXTRA_ARGS=()
if [ -f /postinstall/tcblaunch.exe ]; then
    echo "[INFO] Preserving existing EL2/KVM tcblaunch.exe from /postinstall/tcblaunch.exe"
    EXTRA_ARGS+=(--tcblaunch /postinstall/tcblaunch.exe)
fi

if [ "$GBOS_UPDATE_MODE" = "full" ]; then
    progress 45 "Assembling full OS update (fetching HALs/firmware & patching Quartz super.img)..."
    EXTRA_ARGS+=(--stage-super)
else
    progress 45 "Assembling fast boot/driver update (kernel, initramfs, Turnip, HALs)..."
    if [ -x "$PB_DIR/tools/x13s_lplayout" ] && [ -b /dev/block/by-name/super ]; then
        if "$PB_DIR/tools/x13s_lplayout" /dev/block/by-name/super > /gbos/live_super.layout 2>/dev/null; then
            EXTRA_ARGS+=(--super-layout /gbos/live_super.layout)
            echo "[INFO] Captured live NVMe super layout for fast update"
        fi
    fi
fi

# 4. Run gbos-x13s-usb.sh in --stage-dir mode (zero compilation on-device!)
cd "$REPO_DIR/src"
rm -rf "$STAGE_TMP"
./gbos-x13s-usb.sh \
    --auto-fetch \
    --prebuilt-dir "$PB_DIR" \
    --recovery-zip "$QUARTZ" \
    --work-dir "$WORK" \
    --release-tag "$GBOS_RELEASE_TAG" \
    --stage-dir "$STAGE_TMP" \
    "${EXTRA_ARGS[@]}" || fail "gbos-x13s-usb.sh failed while staging update"

[ -f "$STAGE_TMP/manifest.sh" ] || fail "Staged manifest.sh missing after build"
[ -f "$STAGE_TMP/esp_tree/vmlinuz-x13s" ] || fail "Staged kernel missing"
[ -f "$STAGE_TMP/esp_tree/initramfs-gbos-x13s.img" ] || fail "Staged initramfs missing"

progress 92 "Finalizing staged update bundle..."
rm -rf "$STAGE_FINAL"
mv -f "$STAGE_TMP" "$STAGE_FINAL"
'

# ---------------------------------------------------------------------------
# 3. Arm Stage-0 pending update trigger on ESP (/postinstall)
# ---------------------------------------------------------------------------
progress 96 "Arming Stage-0 self-updater on ESP..."
[ -d /postinstall ] || fail "/postinstall (GBOS_ESP) is not mounted!"
cat > "${PENDING_FLAG}.tmp" <<EOF
STAGED_DIR=gbos-updater/staged
RELEASE_TAG=${RELEASE_TAG}
MODE=${MODE}
ARMED_AT=$(date -u +%Y-%m-%dT%H:%M:%SZ 2>/dev/null || echo unknown)
EOF
mv -f "${PENDING_FLAG}.tmp" "$PENDING_FLAG"
sync

progress 100 "Update built & verified! Reboot to install onto system."
echo "[ OK ] Armed $PENDING_FLAG -> /data/gbos-updater/staged/"
exit 0
