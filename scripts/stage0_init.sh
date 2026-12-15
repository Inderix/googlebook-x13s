#!/bin/busybox sh
# Stage-0 early init for Googlebook OS (quartz / Android 17 Desktop)
# on Lenovo ThinkPad X13s (Qualcomm Snapdragon 8cx Gen 3 / sc8280xp)
#
# Architecture (proven direct-handoff model, bypassing fragile first_stage_init):
#   1. Install all BusyBox applets and mount /proc, /sys, /dev (creating core char/block
#      nodes BEFORE any redirect so /dev/null is never created as a regular file!)
#   2. Expose bundled ThinkPad X13s Qualcomm firmware (/lib/firmware)
#   3. Load ThinkPad X13s (sc8280xp) kernel modules in exact hardware dependency order:
#        a) PMIC/LPG eDP PWM backlight + USB-C HS PHY + remoteproc + eDP panel
#        b) Adreno 690 msm DRM (unless gbos.nomsm=1)
#        c) Wi-Fi (ath11k), Bluetooth (QCA), and SoundWire/LPASS audio
#   4. Discover the USB/NVMe disk carrying GPT PARTNAME=super and resolve its sibling
#      partitions (esp, vbmeta_a, metadata, userdata) strictly on that same disk so the
#      X13s internal SSD is never touched
#   5. Mount GBOS_ESP read-write and start persistent kmsg + sync logging to
#      GBOS_ESP/gbos-logs/boot-N/ so every boot leaves full diagnostics on the USB stick
#   6. Mount system_a, vendor_a, product_a, system_ext_a, system_dlkm_a, vendor_dlkm_a
#      directly from super via /super.layout (loop + dm-linear via dmctl), plus metadata & userdata
#   7. Apply safe pre-Android runtime overlays on /new (fstab userdata/vold safety,
#      firmware-flasher lockdown, absent ChromeOS/Trusty service disabling, logcat-to-ESP,
#      sys.use_memfd=true, rkp_only=0, and /dev/dri/card0 -> active msm card remapping)
#   8. Move /dev, /proc, /sys into /new, mount selinuxfs on /new/sys/fs/selinux, and
#      exec switch_root /new /system/bin/init selinux_setup

export PATH=/bin:/sbin:/usr/bin:/usr/sbin
/bin/busybox --install -s /bin

mkdir -p /dev /proc /sys /tmp /run /esp /new
mount -t proc proc /proc
mount -t sysfs sysfs /sys
if ! mount -t devtmpfs -o mode=0755,nosuid devtmpfs /dev 2>/dev/null; then
    mount -t tmpfs -o mode=0755,nosuid tmpfs /dev
fi

# Guarantee core device nodes exist as real char/block devices BEFORE any redirect.
# If /dev/null were ever created as a regular file on empty tmpfs, Android's zygote_next
# rejects inherited fds 0-2 and all sandboxed apps freeze.
[ -c /dev/console ] || mknod -m 600 /dev/console c 5 1
[ -c /dev/kmsg ]    || mknod -m 600 /dev/kmsg c 1 11
if [ ! -c /dev/null ]; then
    rm -f /dev/null
    mknod -m 666 /dev/null c 1 3
fi
[ -c /dev/zero ]    || mknod -m 666 /dev/zero c 1 5
[ -c /dev/random ]  || mknod -m 666 /dev/random c 1 8
[ -c /dev/urandom ] || mknod -m 666 /dev/urandom c 1 9
[ -c /dev/ptmx ]    || mknod -m 666 /dev/ptmx c 5 2
[ -c /dev/tty0 ]    || mknod -m 620 /dev/tty0 c 4 0
[ -c /dev/tty1 ]    || mknod -m 620 /dev/tty1 c 4 1

mkdir -p -m 0755 \
    /dev/socket /dev/block /dev/block/by-name /dev/block/bootdevice/by-name \
    /dev/pts /dev/dm-user /dev/mapper /dev/dri /dev/dma_heap
[ -c /dev/loop-control ]   || mknod -m 660 /dev/loop-control c 10 237 2>/dev/null || true
[ -c /dev/mapper/control ] || mknod -m 600 /dev/mapper/control c 10 236 2>/dev/null || true
[ -c /dev/device-mapper ]  || mknod -m 600 /dev/device-mapper c 10 236 2>/dev/null || true
i=0
while [ "$i" -lt 16 ]; do
    [ -b "/dev/loop$i" ]       || mknod -m 660 "/dev/loop$i" b 7 "$i" 2>/dev/null || true
    [ -b "/dev/block/loop$i" ] || mknod -m 660 "/dev/block/loop$i" b 7 "$i" 2>/dev/null || true
    i=$((i + 1))
done

# Mirror Stage-0 stdout/stderr to the ThinkPad X13s framebuffer console
if [ -c /dev/tty0 ]; then
    exec </dev/tty0 >/dev/tty0 2>&1
elif [ -c /dev/console ]; then
    exec </dev/console >/dev/console 2>&1
fi

log() {
    echo "<6>[gbos-x13s-stage0] $*" > /dev/kmsg 2>/dev/null || true
    echo "[gbos-x13s-stage0] $*"
}

shell() {
    log "=== INTERACTIVE SHELL ($1) === (type 'exit' to continue)"
    if [ -c /dev/tty0 ]; then
        setsid cttyhack sh </dev/tty0 >/dev/tty0 2>&1 || sh </dev/tty0 >/dev/tty0 2>&1
    else
        sh
    fi
}

fail() {
    log "FATAL: $*"
    dmesg | tail -n 30
    if [ -n "${LOGDIR:-}" ] && [ -d "$LOGDIR" ]; then
        dmesg > "$LOGDIR/stage0-fatal-dmesg.txt" 2>/dev/null || true
        sync 2>/dev/null || true
    fi
    # Never let PID 1 exit (which triggers a kernel panic); stay in recovery shell.
    while :; do
        shell "FATAL: $*"
        sleep 1
    done
}

CMDLINE="$(cat /proc/cmdline 2>/dev/null || true)"
log "=== Googlebook OS ThinkPad X13s (sc8280xp) Stage-0 init (kernel $(uname -r)) ==="
log "cmdline: $CMDLINE"

has_arg() {
    case " $CMDLINE " in
        *" $1 "*) return 0 ;;
        *) return 1 ;;
    esac
}

get_arg() {
    key="$1"
    default="$2"
    for tok in $CMDLINE; do
        case "$tok" in
            "$key="*)
                echo "${tok#*=}"
                return 0
                ;;
        esac
    done
    echo "$default"
}

ROOT_WAIT="$(get_arg gbos.root_wait 25)"

# Ensure kernel firmware loader resolves our bundled ThinkPad X13s Qualcomm firmware
if [ -f /sys/module/firmware_class/parameters/path ] && [ -d /lib/firmware ]; then
    echo -n "/lib/firmware" > /sys/module/firmware_class/parameters/path 2>/dev/null || true
fi

load_mods() {
    for mod in "$@"; do
        modprobe -q "$mod" 2>/dev/null || true
    done
}

# Force all display backlights to max brightness (prevents black eDP after msm probe)
kick_backlight() {
    for bl in /sys/class/backlight/*; do
        [ -d "$bl" ] || continue
        if [ -r "$bl/max_brightness" ] && [ -w "$bl/brightness" ]; then
            cat "$bl/max_brightness" > "$bl/brightness" 2>/dev/null || true
            log "Backlight $(basename "$bl") -> $(cat "$bl/brightness" 2>/dev/null)/$(cat "$bl/max_brightness" 2>/dev/null)"
        fi
    done
}

# ---------------------------------------------------------------------------
# Phase 1-3: Load ThinkPad X13s (sc8280xp) hardware drivers
# ---------------------------------------------------------------------------
KVER="$(uname -r)"
if [ -d "/lib/modules/$KVER" ]; then
    log "Phase 1: Loading X13s PMIC, camera, remoteproc & display modules ($KVER)..."
    load_mods \
        qcom_pon rtc_pm8xxx qcom_rng nvmem_qcom_spmi_sdam \
        icc_osm_l3 icc_bwmon \
        qcom_pm8008 qcom_pm8008_regulator \
        camcc_sc8280xp i2c_qcom_cci ov5675 ov9734 qcom_camss x13s_vcam uvcvideo \
        pci_pwrctl_pwrseq \
        qrtr qrtr_smd qrtr_mhi mhi mhi_pci_generic \
        qcom_glink_ssr qcom_rproc_common qcom_q6v5_pas fastrpc socinfo \
        pmic_glink pmic_glink_altmode ucsi_glink qcom_battmgr \
        drm_dp_aux_bus phy_qcom_edp drm_aux_hpd_bridge panel_edp

    kick_backlight

    if has_arg "gbos.nomsm=1"; then
        log "gbos.nomsm=1 set: skipping msm DRM (keeping simpledrm framebuffer)."
    else
        log "Phase 2: Loading msm DRM (Adreno 690 + eDP)..."
        load_mods msm
        sleep 1
        kick_backlight
        # Pin Adreno 690 devfreq min_freq to max_freq (690 MHz) unless gbos.gpu_scale=1 is set:
        # avoids mid-frame HFI_H2F_MSG_GX_BW_PERF_VOTE storms while keeping idle runtime-PM collapse.
        GPU_DF="/sys/class/devfreq/3d00000.gpu"
        if [ -d "$GPU_DF" ] && ! has_arg "gbos.gpu_scale=1"; then
            GPU_MAX="$(cat "$GPU_DF/max_freq" 2>/dev/null || true)"
            if [ -n "$GPU_MAX" ] && [ -w "$GPU_DF/min_freq" ]; then
                echo "$GPU_MAX" > "$GPU_DF/min_freq" 2>/dev/null || true
            fi
        fi
        if [ -d "$GPU_DF" ]; then
            log "GPU devfreq: gov=$(cat "$GPU_DF/governor" 2>/dev/null) cur=$(cat "$GPU_DF/cur_freq" 2>/dev/null) min=$(cat "$GPU_DF/min_freq" 2>/dev/null) max=$(cat "$GPU_DF/max_freq" 2>/dev/null)"
        fi
    fi

    log "Phase 3: Loading X13s Wi-Fi, Bluetooth & Audio modules..."
    load_mods \
        aes_neon_blk aes_neon_bs ccm cmac michael_mic \
        ath11k_pci btqca hci_uart \
        lpasscc_sc8280xp pinctrl_sc8280xp_lpass_lpi \
        apr q6prm q6prm_clocks snd_q6apm q6apm_dai q6apm_lpass_dais \
        soundwire_qcom snd_soc_wsa883x snd_soc_wcd938x snd_soc_wcd938x_sdw \
        snd_soc_lpass_rx_macro snd_soc_lpass_tx_macro snd_soc_lpass_va_macro snd_soc_lpass_wsa_macro \
        snd_soc_sc8280xp snd_usb_audio

    # Ensure Wi-Fi / Bluetooth rfkill switches are not soft-blocked
    for rf in /sys/class/rfkill/rfkill*; do
        [ -w "$rf/soft" ] && echo 0 > "$rf/soft" 2>/dev/null || true
    done
fi

mdev -s 2>/dev/null || true

# ---------------------------------------------------------------------------
# Phase 4: Discover Googlebook OS GPT partitions (scoped to the 'super' disk!)
# ---------------------------------------------------------------------------
ROOT_BUS="$(get_arg gbos.root_bus "")"
if has_arg "gbos.install_nvme=1" || has_arg "gbos.update_nvme=1"; then
    ROOT_BUS="usb"
fi

find_part_dev_matching() {
    local want_part="$1" want_bus="$2"
    for uev in /sys/class/block/*/uevent; do
        [ -r "$uev" ] || continue
        DEVNAME=""
        PARTNAME=""
        while IFS='=' read -r k v; do
            case "$k" in
                DEVNAME) DEVNAME="$v" ;;
                PARTNAME) PARTNAME="$v" ;;
            esac
        done < "$uev"
        if [ "$PARTNAME" = "$want_part" ] && [ -n "$DEVNAME" ] && [ -b "/dev/$DEVNAME" ]; then
            case "$want_bus" in
                nvme) case "$DEVNAME" in nvme*) echo "$DEVNAME"; return 0 ;; esac ;;
                usb)  case "$DEVNAME" in sd*)   echo "$DEVNAME"; return 0 ;; esac ;;
                *)    echo "$DEVNAME"; return 0 ;;
            esac
        fi
    done
    return 1
}

find_super_dev_matching() {
    find_part_dev_matching "super" "$1"
}

find_super_dev() {
    case "$ROOT_BUS" in
        nvme) find_super_dev_matching nvme ;;
        usb)  find_super_dev_matching usb ;;
        *)    find_super_dev_matching nvme || find_super_dev_matching any ;;
    esac
}

populate_disk_by_name() {
    disk="$1"
    mkdir -p /dev/block/by-name /dev/block/bootdevice/by-name
    for uev in "/sys/block/$disk"/*/uevent; do
        [ -r "$uev" ] || continue
        DEVNAME=""
        PARTNAME=""
        while IFS='=' read -r k v; do
            case "$k" in
                DEVNAME) DEVNAME="$v" ;;
                PARTNAME) PARTNAME="$v" ;;
            esac
        done < "$uev"
        if [ -n "$DEVNAME" ] && [ -n "$PARTNAME" ] && [ -b "/dev/$DEVNAME" ]; then
            ln -sf "/dev/$DEVNAME" "/dev/block/$DEVNAME"
            ln -sf "/dev/$DEVNAME" "/dev/block/by-name/$PARTNAME"
            ln -sf "/dev/$DEVNAME" "/dev/block/bootdevice/by-name/$PARTNAME"
        fi
    done
}

log "Waiting up to ${ROOT_WAIT}s for Googlebook OS storage..."
SUPER_DEV=""
USB_ESP_DEV=""
i=0
while [ "$i" -lt "$ROOT_WAIT" ]; do
    mdev -s 2>/dev/null || true
    SUPER_DEV="$(find_super_dev || true)"
    if [ -n "$SUPER_DEV" ]; then
        break
    fi
    # In non-destructive NVMe updater mode, also support lightweight ESP-only USB sticks (no super)
    if has_arg "gbos.update_nvme=1" && [ "$i" -ge 3 ]; then
        USB_ESP_DEV="$(find_part_dev_matching "esp" "usb" || true)"
        if [ -n "$USB_ESP_DEV" ]; then
            break
        fi
    fi
    sleep 1
    i=$((i + 1))
done

if [ -n "$SUPER_DEV" ]; then
    SUPER_DISK="$(basename "$(readlink -f "/sys/class/block/$SUPER_DEV/..")")"
    populate_disk_by_name "$SUPER_DISK"
    kick_backlight
    log "Found Googlebook OS disk: /dev/$SUPER_DISK (super=/dev/$SUPER_DEV, bus=${ROOT_BUS:-auto})"
    ls -l /dev/block/by-name/
elif has_arg "gbos.update_nvme=1" && [ -n "$USB_ESP_DEV" ]; then
    SUPER_DISK="$(basename "$(readlink -f "/sys/class/block/$USB_ESP_DEV/..")")"
    populate_disk_by_name "$SUPER_DISK"
    kick_backlight
    log "Found ESP-only USB update disk: /dev/$SUPER_DISK (esp=/dev/$USB_ESP_DEV)"
    ls -l /dev/block/by-name/
else
    log "Detected block devices:"
    ls -la /dev/sd* /dev/nvme* /sys/class/block/ 2>/dev/null || true
    log "Recent USB / PHY / SCSI messages:"
    dmesg | grep -iE 'usb|dwc3|phy|scsi|sd |nvme' | tail -n 25 || true
    fail "GPT partition 'super' not found after ${ROOT_WAIT}s!"
fi

# Shared helper: generate clean NVMe systemd-boot + GRUB boot entries from source USB ESP
# (removes all USB-only install/update entries, pins to gbos.root_bus=nvme, preserves gbos-logs/ & gbos-backup/)
write_nvme_boot_configs() {
    local src_esp="$1" dst_esp="$2"
    mkdir -p "$dst_esp/loader/entries" "$dst_esp/EFI/BOOT" "$dst_esp/boot/grub"

    # Extract normal kernel options from USB primary entry (01-gbos-usb.conf or legacy gbos-x13s.conf)
    local src_main=""
    if [ -f "$src_esp/loader/entries/01-gbos-usb.conf" ]; then
        src_main="$src_esp/loader/entries/01-gbos-usb.conf"
    elif [ -f "$src_esp/loader/entries/gbos-x13s.conf" ]; then
        src_main="$src_esp/loader/entries/gbos-x13s.conf"
    else
        for cand in "$src_esp/loader/entries"/*.conf; do
            [ -f "$cand" ] || continue
            grep -qE 'gbos\.(install|update)_nvme=1' "$cand" && continue
            src_main="$cand"
            break
        done
    fi
    [ -n "$src_main" ] || return 1

    local nvme_opts
    nvme_opts="$(awk '/^options[[:space:]]+/{sub(/^options[[:space:]]+/, ""); print; exit}' "$src_main")"
    if echo "$nvme_opts" | grep -q 'gbos\.root_bus='; then
        nvme_opts="$(echo "$nvme_opts" | sed 's/gbos\.root_bus=[^[:space:]]*/gbos.root_bus=nvme/g')"
    else
        nvme_opts="$nvme_opts gbos.root_bus=nvme"
    fi

    # Wipe all stale *.conf entries on NVMe ESP and write clean NVMe boot configuration
    rm -f "$dst_esp/loader/entries"/*.conf "$dst_esp/loader/entries"/*.CONF 2>/dev/null || true

    cat > "$dst_esp/loader/loader.conf" <<'EOF'
default 01-gbos-nvme.conf
timeout 5
console-mode max
editor yes
EOF

    if [ -f "$dst_esp/dtbs/qcom/sc8280xp-lenovo-thinkpad-x13s-el2.dtb" ] && \
       [ -f "$dst_esp/tcblaunch.exe" ] && \
       [ -f "$dst_esp/EFI/systemd/drivers/slbounceaa64.efi" ]; then
        cat > "$dst_esp/loader/entries/01-gbos-nvme.conf" <<EOF
title      Googlebook OS (ThinkPad X13s - EL2/KVM)
sort-key   01-gbos-nvme
linux      /vmlinuz-x13s
initrd     /initramfs-gbos-x13s.img
devicetree /dtbs/qcom/sc8280xp-lenovo-thinkpad-x13s-el2.dtb
options    ${nvme_opts}
EOF
        cat > "$dst_esp/loader/entries/02-gbos-nvme-el1.conf" <<EOF
title      Googlebook OS (ThinkPad X13s - EL1 Safe Mode)
sort-key   02-gbos-nvme-el1
linux      /vmlinuz-x13s
initrd     /initramfs-gbos-x13s.img
devicetree /dtbs/qcom/sc8280xp-lenovo-thinkpad-x13s.dtb
options    ${nvme_opts}
EOF
    else
        cat > "$dst_esp/loader/entries/01-gbos-nvme.conf" <<EOF
title      Googlebook OS (ThinkPad X13s)
sort-key   01-gbos-nvme
linux      /vmlinuz-x13s
initrd     /initramfs-gbos-x13s.img
devicetree /dtbs/qcom/sc8280xp-lenovo-thinkpad-x13s.dtb
options    ${nvme_opts}
EOF
    fi

    # Add an automatic NVMe rollback boot entry if a previous kernel/initramfs backup exists
    if [ -f "$dst_esp/gbos-backup/vmlinuz-x13s" ] && \
       [ -f "$dst_esp/gbos-backup/initramfs-gbos-x13s.img" ]; then
        local rb_dtb="/dtbs/qcom/sc8280xp-lenovo-thinkpad-x13s.dtb"
        [ -f "$dst_esp/gbos-backup/sc8280xp-lenovo-thinkpad-x13s.dtb" ] && rb_dtb="/gbos-backup/sc8280xp-lenovo-thinkpad-x13s.dtb"
        cat > "$dst_esp/loader/entries/03-gbos-nvme-rollback.conf" <<EOF
title      Googlebook OS (Rollback Previous Kernel/Fixes)
sort-key   03-gbos-nvme-rollback
linux      /gbos-backup/vmlinuz-x13s
initrd     /gbos-backup/initramfs-gbos-x13s.img
devicetree ${rb_dtb}
options    ${nvme_opts}
EOF
    fi

    # Write matching clean GRUB AA64 fallback config for NVMe
    cat > "$dst_esp/EFI/BOOT/grub.cfg" <<EOF
set timeout=5
set default=0

menuentry "Googlebook OS (ThinkPad X13s)" {
    devicetree /dtbs/qcom/sc8280xp-lenovo-thinkpad-x13s.dtb
    linux /vmlinuz-x13s ${nvme_opts}
    initrd /initramfs-gbos-x13s.img
}
EOF
    cp -f "$dst_esp/EFI/BOOT/grub.cfg" "$dst_esp/boot/grub/grub.cfg"
    sync
    return 0
}

# ---------------------------------------------------------------------------
# Optional Mode: Interactive USB -> Internal NVMe SSD Installer
# Triggered ONLY when explicitly chosen in systemd-boot (gbos.install_nvme=1).
# ---------------------------------------------------------------------------
copy_super_chunks() {
    local src="$1" dst="$2" total_mib="$3" label="${4:-Progress}"
    local chunk_mib=64 full_chunks rem_mib c=0 blk_off done_mib pct off_mib
    full_chunks=$((total_mib / chunk_mib))
    rem_mib=$((total_mib % chunk_mib))
    while [ "$c" -lt "$full_chunks" ]; do
        blk_off=$((c * 16))
        dd if="$src" of="$dst" bs=4M skip="$blk_off" seek="$blk_off" count=16 2>/dev/null || \
            fail "super copy failed at chunk $c (${c}x64 MiB)"
        c=$((c + 1))
        done_mib=$((c * chunk_mib))
        pct=$(( (done_mib * 100) / total_mib ))
        printf "\r      %s: %5d / %d MiB (%3d%%)   " "$label" "$done_mib" "$total_mib" "$pct"
    done
    if [ "$rem_mib" -gt 0 ]; then
        off_mib=$((full_chunks * chunk_mib))
        dd if="$src" of="$dst" bs=1M skip="$off_mib" seek="$off_mib" count="$rem_mib" 2>/dev/null || \
            fail "super remainder copy failed at ${off_mib} MiB"
    fi
    printf "\r      %s: %5d / %d MiB (100%%) - Done!   \n" "$label" "$total_mib" "$total_mib"
    sync
}

run_nvme_installer() {
    # Suppress noisy kernel printk lines while interactive prompts are shown
    echo 1 > /proc/sys/kernel/printk 2>/dev/null || true
    kick_backlight

    NVME_DISK=""
    for b in /sys/block/nvme*n*; do
        [ -d "$b" ] || continue
        bn="${b##*/}"
        [ "$bn" = "$SUPER_DISK" ] && continue
        if [ -b "/dev/$bn" ]; then
            NVME_DISK="$bn"
            break
        fi
    done

    echo ""
    echo "========================================================================"
    echo "   Googlebook OS (ThinkPad X13s) -> Internal NVMe SSD Installer"
    echo "========================================================================"
    if [ -z "$NVME_DISK" ]; then
        echo ""
        echo "ERROR: No internal NVMe SSD (/dev/nvme*n*) detected!"
        echo "Detected block devices:"
        ls -la /dev/nvme* /dev/sd* 2>/dev/null || true
        echo ""
        echo "Press Enter to open debug shell (or power off safely)."
        read -r _
        shell "NVMe not found"
        reboot -f
    fi

    if [ ! -x /bin/x13s_mk_gpt ]; then
        echo "ERROR: /bin/x13s_mk_gpt is missing from initramfs!"
        shell "Missing x13s_mk_gpt"
        reboot -f
    fi

    NVME_MODEL="$(cat "/sys/block/$NVME_DISK/device/model" 2>/dev/null | tr -s ' ' || echo "Unknown NVMe SSD")"
    NVME_SECS="$(cat "/sys/block/$NVME_DISK/size" 2>/dev/null || echo 0)"
    NVME_GIB=$((NVME_SECS / 2097152))
    SRC_SECS="$(cat "/sys/block/$SUPER_DISK/size" 2>/dev/null || echo 0)"
    SRC_GIB=$((SRC_SECS / 2097152))
    SUPER_SECS="$(cat "/sys/class/block/$SUPER_DEV/size" 2>/dev/null || echo 0)"
    SUPER_MIB=$(( (SUPER_SECS + 2047) / 2048 ))

    echo ""
    echo "  SOURCE (USB):      /dev/$SUPER_DISK (~${SRC_GIB} GiB, super=${SUPER_MIB} MiB)"
    echo "  TARGET (INTERNAL): /dev/$NVME_DISK (~${NVME_GIB} GiB) [$NVME_MODEL]"
    echo ""
    echo "  Existing partitions on /dev/$NVME_DISK:"
    found_p=0
    for p in "/sys/block/$NVME_DISK/${NVME_DISK}p"*; do
        [ -d "$p" ] || continue
        found_p=1
        pn="${p##*/}"
        ps="$(cat "$p/size" 2>/dev/null || echo 0)"
        pl="$(awk -F= '/^PARTNAME=/{print $2}' "$p/uevent" 2>/dev/null || true)"
        echo "    /dev/$pn : $((ps / 2048)) MiB ${pl:+($pl)}"
    done
    [ "$found_p" = 0 ] && echo "    (none)"
    echo ""
    echo "  WARNING: THIS WILL PERMANENTLY ERASE ALL DATA ON /dev/$NVME_DISK!"
    echo "           Your USB stick (/dev/$SUPER_DISK) will NOT be modified."
    echo ""
    printf "  Type INSTALL (all caps) and press Enter to begin (anything else aborts): "
    read -r CONFIRM
    if [ "$CONFIRM" != "INSTALL" ]; then
        echo ""
        echo "  Aborted. /dev/$NVME_DISK was NOT modified."
        echo "  Rebooting in 5 seconds..."
        sleep 5
        reboot -f
    fi

    echo ""
    echo "[1/6] Writing GPT partition table on /dev/$NVME_DISK (super=${SUPER_MIB} MiB + 100% userdata)..."
    /bin/x13s_mk_gpt "/dev/$NVME_DISK" "$SUPER_MIB" || fail "x13s_mk_gpt failed on /dev/$NVME_DISK"
    sleep 1
    mdev -s 2>/dev/null || true
    w=0
    while [ "$w" -lt 10 ]; do
        [ -b "/dev/${NVME_DISK}p1" ] && [ -b "/dev/${NVME_DISK}p5" ] && [ -b "/dev/${NVME_DISK}p6" ] && break
        sleep 1
        mdev -s 2>/dev/null || true
        w=$((w + 1))
    done
    [ -b "/dev/${NVME_DISK}p6" ] || fail "NVMe partition nodes /dev/${NVME_DISK}p1..p6 did not appear!"

    echo ""
    echo "[2/6] Formatting NVMe EFI System Partition (/dev/${NVME_DISK}p1) and copying boot files..."
    ( mkfs.vfat -F 32 -n GBOS_ESP "/dev/${NVME_DISK}p1" >/dev/null 2>&1 || \
      mkfs.vfat -n GBOS_ESP "/dev/${NVME_DISK}p1" >/dev/null 2>&1 || \
      mkfs.vfat "/dev/${NVME_DISK}p1" >/dev/null 2>&1 ) || fail "mkfs.vfat failed on /dev/${NVME_DISK}p1"

    mkdir -p /mnt/src_esp /mnt/dst_esp
    mount -t vfat -o ro /dev/block/by-name/esp /mnt/src_esp || fail "Failed to mount source USB ESP"
    mount -t vfat -o rw,noatime,umask=000,flush "/dev/${NVME_DISK}p1" /mnt/dst_esp || fail "Failed to mount NVMe ESP"

    for item in EFI dtbs firmware npu tcblaunch.exe vmlinuz-x13s initramfs-gbos-x13s.img gbos-build-info.txt; do
        [ -e "/mnt/src_esp/$item" ] || continue
        cp -rf "/mnt/src_esp/$item" /mnt/dst_esp/ || fail "Failed copying $item to NVMe ESP"
    done
    write_nvme_boot_configs /mnt/src_esp /mnt/dst_esp || fail "Failed writing NVMe boot configs"
    sync

    # Verify SHA-256 of critical boot binaries on NVMe ESP
    for chk in vmlinuz-x13s initramfs-gbos-x13s.img EFI/BOOT/BOOTAA64.EFI \
               dtbs/qcom/sc8280xp-lenovo-thinkpad-x13s.dtb \
               dtbs/qcom/sc8280xp-lenovo-thinkpad-x13s-el2.dtb \
               EFI/systemd/drivers/slbounceaa64.efi \
               EFI/systemd/drivers/qebspilaa64.efi \
               tcblaunch.exe \
               firmware/qcom/sc8280xp/LENOVO/21BX/qcadsp8280.mbn \
               firmware/qcom/sc8280xp/LENOVO/21BX/qccdsp8280.mbn; do
        [ -f "/mnt/src_esp/$chk" ] || continue
        s1="$(sha256sum "/mnt/src_esp/$chk" | awk '{print $1}')"
        s2="$(sha256sum "/mnt/dst_esp/$chk" | awk '{print $1}')"
        if [ "$s1" != "$s2" ]; then
            fail "SHA-256 mismatch on NVMe ESP for $chk ($s1 != $s2)!"
        fi
    done
    echo "      NVMe ESP boot files copied & SHA-256 verified."
    umount /mnt/dst_esp
    umount /mnt/src_esp

    echo ""
    echo "[3/6] Copying vbmeta_a (/dev/${NVME_DISK}p2) and zeroing misc (/dev/${NVME_DISK}p4)..."
    dd if=/dev/block/by-name/vbmeta_a of="/dev/${NVME_DISK}p2" bs=1M conv=fsync 2>/dev/null || fail "vbmeta_a copy failed"
    dd if=/dev/zero of="/dev/${NVME_DISK}p4" bs=1M count=4 conv=fsync 2>/dev/null || true

    echo ""
    echo "[4/6] Copying super (${SUPER_MIB} MiB) from USB -> NVMe (/dev/${NVME_DISK}p5)..."
    echo "      (Over USB 2.0 this takes ~6-7 minutes; live progress updates every 64 MiB)"
    copy_super_chunks /dev/block/by-name/super "/dev/${NVME_DISK}p5" "$SUPER_MIB" "Progress"

    echo ""
    echo "[5/6] Verifying NVMe super EROFS and formatting metadata (p3) & userdata (p6)..."
    if [ -x /bin/x13s_lplayout ]; then
        SYS_SEC="$(/bin/x13s_lplayout "/dev/${NVME_DISK}p5" 2>/dev/null | awk '$1=="system_a"{print $2; exit}')"
    else
        SYS_SEC="$(awk '$1=="system_a"{print $2; exit}' /super.layout)"
    fi
    [ -n "$SYS_SEC" ] || fail "system_a not found in NVMe super LP metadata"
    losetup -r -o "$((SYS_SEC * 512))" /dev/loop0 "/dev/${NVME_DISK}p5" || fail "losetup failed on NVMe super"
    mount -t erofs -o ro /dev/loop0 /new || fail "Failed mounting NVMe system_a EROFS!"
    mount --bind /dev /new/dev
    mount --bind /proc /new/proc
    mount --bind /sys /new/sys

    LD_LIBRARY_PATH=/system/lib64/bootstrap:/system/lib64 \
        chroot /new /system/bin/bootstrap/linker64 /system/bin/mke2fs \
        -t ext4 -F -b 4096 -L metadata -E nodiscard,lazy_itable_init=1,lazy_journal_init=1 \
        "/dev/${NVME_DISK}p3" >/dev/null 2>&1 || fail "mke2fs metadata failed"

    UD_SECS="$(cat "/sys/block/$NVME_DISK/${NVME_DISK}p6/size" 2>/dev/null || echo 0)"
    echo "      Formatting userdata (/dev/${NVME_DISK}p6, $((UD_SECS / 2097152)) GiB) with verity,quota,project,casefold..."
    if ! LD_LIBRARY_PATH=/system/lib64/bootstrap:/system/lib64 \
        chroot /new /system/bin/bootstrap/linker64 /system/bin/mke2fs \
        -t ext4 -F -b 4096 -L userdata -O verity,quota,project,casefold \
        -E encoding=utf8,nodiscard,lazy_itable_init=1,lazy_journal_init=1 \
        "/dev/${NVME_DISK}p6" >/dev/null 2>&1; then
        LD_LIBRARY_PATH=/system/lib64/bootstrap:/system/lib64 \
            chroot /new /system/bin/bootstrap/linker64 /system/bin/mke2fs \
            -t ext4 -F -b 4096 -L userdata -O verity,quota,project \
            -E nodiscard,lazy_itable_init=1,lazy_journal_init=1 \
            "/dev/${NVME_DISK}p6" >/dev/null 2>&1 || fail "mke2fs userdata failed"
    fi

    umount /new/sys /new/proc /new/dev /new 2>/dev/null || true
    losetup -d /dev/loop0 2>/dev/null || true

    echo ""
    echo "[6/6] Flushing NVMe write caches..."
    sync

    echo ""
    echo "========================================================================"
    echo "   INSTALLATION COMPLETE! Googlebook OS is installed on /dev/$NVME_DISK"
    echo "========================================================================"
    echo "   ESP:      /dev/${NVME_DISK}p1 (512 MiB FAT32, UEFI BOOTAA64.EFI)"
    echo "   super:    /dev/${NVME_DISK}p5 (${SUPER_MIB} MiB Android EROFS)"
    echo "   userdata: /dev/${NVME_DISK}p6 (~$((UD_SECS / 2097152)) GiB ext4 + fs-verity)"
    echo ""
    echo "   1. Unplug the USB drive now."
    echo "   2. Press Enter to reboot into Googlebook OS from your internal NVMe SSD!"
    echo "      (If UEFI shows a boot menu, pick your internal NVMe / PCIe SSD.)"
    echo "========================================================================"
    read -r _
    sync
    reboot -f
}

if has_arg "gbos.install_nvme=1"; then
    run_nvme_installer
fi

# ---------------------------------------------------------------------------
# Optional Mode: Non-Destructive USB -> Internal NVMe System Updater
# Triggered ONLY when explicitly chosen in systemd-boot (gbos.update_nvme=1).
# NEVER formats or modifies userdata (p6) or metadata (p3)!
# ---------------------------------------------------------------------------
safe_copy_verify() {
    local src="$1" dst="$2"
    local ddir s1 s2
    [ -f "$dst" ] && cmp -s "$src" "$dst" 2>/dev/null && return 0
    ddir="$(dirname "$dst")"
    mkdir -p "$ddir" || return 1
    cp -f "$src" "${dst}.new" || { rm -f "${dst}.new"; return 1; }
    s1="$(sha256sum "$src" | awk '{print $1}')"
    s2="$(sha256sum "${dst}.new" | awk '{print $1}')"
    if [ -z "$s1" ] || [ "$s1" != "$s2" ]; then
        rm -f "${dst}.new"
        return 1
    fi
    mv -f "${dst}.new" "$dst" || { rm -f "${dst}.new"; return 1; }
    return 0
}

file_diff_label() {
    local src="$1" dst="$2"
    if [ ! -f "$src" ]; then
        echo "N/A"
        return 0
    fi
    if [ ! -f "$dst" ]; then
        echo "NEW"
        return 0
    fi
    local h1 h2
    h1="$(sha256sum "$src" | awk '{print $1}')"
    h2="$(sha256sum "$dst" | awk '{print $1}')"
    if [ "$h1" = "$h2" ]; then
        echo "SAME    (${h1%${h1#????????}})"
    else
        echo "UPDATED (${h2%${h2#????????}} -> ${h1%${h1#????????}})"
    fi
}

do_update_nvme_esp() {
    local src_esp="$1" dst_esp="$2"
    local need_backup=0 bf backup_cur_kb free_kb avail_kb

    # Remove any legacy uncompressed /npu/*.so from earlier runs so compact qnn-v68.tar.gz fits
    if [ -d "$dst_esp/npu" ] && [ -f "$src_esp/npu/qnn-v68.tar.gz" ]; then
        rm -f "$dst_esp/npu"/libQnn*.so "$dst_esp/npu/qnn-net-run" "$dst_esp/npu/QAIRT_VERSION" 2>/dev/null || true
    fi

    # If NVMe ESP has less than 192 MiB free, prune older /gbos-logs/boot-* directories (keep 5 newest)
    free_kb="$(df -k "$dst_esp" | awk 'NR==2{print $4}')"
    if [ -n "$free_kb" ] && [ "$free_kb" -lt 196608 ] && [ -d "$dst_esp/gbos-logs" ]; then
        local _logs _cnt _keep=5 _idx=0 _d
        _logs="$(ls -1d "$dst_esp/gbos-logs"/boot-* 2>/dev/null | sed 's|.*/boot-||' | sort -n)"
        _cnt="$(echo "$_logs" | grep -c '^[0-9]' 2>/dev/null || echo 0)"
        if [ "$_cnt" -gt "$_keep" ]; then
            echo "      NVMe ESP low on space ($((free_kb / 1024)) MiB free); pruning old gbos-logs (keeping last $_keep boots)..."
            for _d in $_logs; do
                _idx=$((_idx + 1))
                if [ "$_idx" -le $((_cnt - _keep)) ]; then
                    rm -rf "$dst_esp/gbos-logs/boot-$_d" 2>/dev/null || true
                fi
            done
            sync
        fi
    fi

    for bf in vmlinuz-x13s initramfs-gbos-x13s.img dtbs/qcom/sc8280xp-lenovo-thinkpad-x13s.dtb EFI/BOOT/BOOTAA64.EFI; do
        if [ -f "$src_esp/$bf" ] && [ -f "$dst_esp/$bf" ]; then
            if ! cmp -s "$src_esp/$bf" "$dst_esp/$bf"; then
                need_backup=1
                break
            fi
        fi
    done

    if [ "$need_backup" = 1 ] && [ -f "$dst_esp/vmlinuz-x13s" ] && [ -f "$dst_esp/initramfs-gbos-x13s.img" ]; then
        backup_cur_kb=0
        [ -d "$dst_esp/gbos-backup" ] && backup_cur_kb="$(du -sk "$dst_esp/gbos-backup" 2>/dev/null | awk '{print $1}')"
        free_kb="$(df -k "$dst_esp" | awk 'NR==2{print $4}')"
        avail_kb=$((free_kb + backup_cur_kb))
        if [ "$avail_kb" -ge 163840 ]; then
            rm -rf "$dst_esp/gbos-backup.tmp"
            mkdir -p "$dst_esp/gbos-backup.tmp"
            cp -f "$dst_esp/vmlinuz-x13s" "$dst_esp/gbos-backup.tmp/" 2>/dev/null || true
            cp -f "$dst_esp/initramfs-gbos-x13s.img" "$dst_esp/gbos-backup.tmp/" 2>/dev/null || true
            [ -f "$dst_esp/dtbs/qcom/sc8280xp-lenovo-thinkpad-x13s.dtb" ] && \
                cp -f "$dst_esp/dtbs/qcom/sc8280xp-lenovo-thinkpad-x13s.dtb" "$dst_esp/gbos-backup.tmp/" 2>/dev/null || true
            [ -f "$dst_esp/EFI/BOOT/BOOTAA64.EFI" ] && \
                cp -f "$dst_esp/EFI/BOOT/BOOTAA64.EFI" "$dst_esp/gbos-backup.tmp/" 2>/dev/null || true
            [ -f "$dst_esp/gbos-build-info.txt" ] && \
                cp -f "$dst_esp/gbos-build-info.txt" "$dst_esp/gbos-backup.tmp/" 2>/dev/null || true
            rm -rf "$dst_esp/gbos-backup"
            mv -f "$dst_esp/gbos-backup.tmp" "$dst_esp/gbos-backup"
            sync
            echo "      Saved previous NVMe boot files -> /gbos-backup/ (rollback entry enabled)."
        else
            echo "      WARN: Low free space on NVMe ESP ($((free_kb / 1024)) MiB); skipping /gbos-backup/."
        fi
    else
        echo "      Existing backup preserved (or boot binaries already identical)."
    fi

    for bf in EFI/BOOT/BOOTAA64.EFI \
              EFI/systemd/drivers/slbounceaa64.efi \
              EFI/systemd/drivers/qebspilaa64.efi \
              tcblaunch.exe \
              firmware/qcom/sc8280xp/LENOVO/21BX/qcadsp8280.mbn \
              firmware/qcom/sc8280xp/LENOVO/21BX/qccdsp8280.mbn \
              dtbs/qcom/sc8280xp-lenovo-thinkpad-x13s.dtb \
              dtbs/qcom/sc8280xp-lenovo-thinkpad-x13s-el2.dtb \
              vmlinuz-x13s initramfs-gbos-x13s.img gbos-build-info.txt; do
        [ -f "$src_esp/$bf" ] || continue
        echo "      Updating $bf ..."
        if ! safe_copy_verify "$src_esp/$bf" "$dst_esp/$bf"; then
            echo "      ERROR: Copy/SHA-256 verification failed for $bf!"
            return 1
        fi
    done

    if [ -d "$src_esp/npu" ]; then
        echo "      Updating Hexagon NPU QNN V68 runtime (/npu/) ..."
        mkdir -p "$dst_esp/npu"
        for nf in "$src_esp/npu"/*; do
            [ -f "$nf" ] || continue
            safe_copy_verify "$nf" "$dst_esp/npu/$(basename "$nf")" || \
                echo "      WARN: Failed updating NPU asset $(basename "$nf") (continuing)"
        done
    fi

    echo "      Updating NVMe systemd-boot & GRUB entries (pinned to gbos.root_bus=nvme)..."
    write_nvme_boot_configs "$src_esp" "$dst_esp" || return 1
    sync
    return 0
}

run_nvme_updater() {
    echo 1 > /proc/sys/kernel/printk 2>/dev/null || true
    kick_backlight

    # Locate an internal NVMe disk with an EXISTING Googlebook OS installation
    NVME_DISK=""
    NVME_ESP=""
    NVME_VBMETA=""
    NVME_METADATA=""
    NVME_MISC=""
    NVME_SUPER=""
    NVME_USERDATA=""

    for b in /sys/block/nvme*n*; do
        [ -d "$b" ] || continue
        bn="${b##*/}"
        [ "$bn" = "$SUPER_DISK" ] && continue
        [ -b "/dev/$bn" ] || continue
        c_esp=""; c_vbm=""; c_meta=""; c_misc=""; c_sup=""; c_ud=""
        for uev in "$b"/*/uevent; do
            [ -r "$uev" ] || continue
            dn=""; pn=""
            while IFS='=' read -r k v; do
                case "$k" in
                    DEVNAME) dn="$v" ;;
                    PARTNAME) pn="$v" ;;
                esac
            done < "$uev"
            case "$pn" in
                esp)      c_esp="$dn" ;;
                vbmeta_a) c_vbm="$dn" ;;
                metadata) c_meta="$dn" ;;
                misc)     c_misc="$dn" ;;
                super)    c_sup="$dn" ;;
                userdata) c_ud="$dn" ;;
            esac
        done
        if [ -n "$c_esp" ] && [ -n "$c_sup" ] && [ -n "$c_ud" ] && \
           [ -b "/dev/$c_esp" ] && [ -b "/dev/$c_sup" ] && [ -b "/dev/$c_ud" ]; then
            NVME_DISK="$bn"
            NVME_ESP="$c_esp"
            NVME_VBMETA="$c_vbm"
            NVME_METADATA="$c_meta"
            NVME_MISC="$c_misc"
            NVME_SUPER="$c_sup"
            NVME_USERDATA="$c_ud"
            break
        fi
    done

    echo ""
    echo "========================================================================"
    echo "   Googlebook OS (ThinkPad X13s) -> Non-Destructive NVMe Updater"
    echo "========================================================================"

    if [ -z "$NVME_DISK" ]; then
        echo ""
        echo "  ERROR: No existing Googlebook OS installation found on internal NVMe!"
        echo "  (Expected GPT partitions 'esp', 'super', and 'userdata' on /dev/nvme*n*.)"
        echo ""
        echo "  Use 'Install Googlebook OS to Internal NVMe SSD' for a first-time install."
        echo "  No disks were modified."
        echo ""
        printf "  Press Enter to reboot (or type 'shell' for debug shell): "
        read -r ans
        [ "$ans" = "shell" ] && shell "NVMe OS not found"
        reboot -f
    fi

    SRC_ESP="/dev/block/by-name/esp"
    SRC_SUPER="/dev/block/by-name/super"
    SRC_VBMETA="/dev/block/by-name/vbmeta_a"
    SRC_HAS_SUPER=0
    [ -b "$SRC_SUPER" ] && SRC_HAS_SUPER=1

    if [ ! -b "$SRC_ESP" ]; then
        echo "  ERROR: Source USB ESP partition (/dev/block/by-name/esp) not found!"
        shell "Missing USB ESP"
        reboot -f
    fi

    mkdir -p /mnt/src_esp /mnt/dst_esp
    mount -t vfat -o ro "$SRC_ESP" /mnt/src_esp || fail "Failed to mount source USB ESP ($SRC_ESP)"
    mount -t vfat -o rw,noatime,umask=000,flush "/dev/$NVME_ESP" /mnt/dst_esp || \
        mount -t vfat -o rw,noatime,umask=000 "/dev/$NVME_ESP" /mnt/dst_esp || \
        fail "Failed to mount NVMe ESP (/dev/$NVME_ESP)"

    # Verify target NVMe ESP actually belongs to Googlebook OS before making any changes
    if [ ! -f /mnt/dst_esp/vmlinuz-x13s ] && [ ! -f /mnt/dst_esp/initramfs-gbos-x13s.img ] && \
       [ ! -d /mnt/dst_esp/loader/entries ]; then
        umount /mnt/dst_esp /mnt/src_esp 2>/dev/null || true
        echo ""
        echo "  ERROR: /dev/$NVME_ESP does not look like a Googlebook OS ESP!"
        echo "  Refusing to modify /dev/$NVME_DISK."
        printf "  Press Enter to reboot: "
        read -r _
        reboot -f
    fi

    # Verify target NVMe super has valid Android LP metadata
    NVME_LP_OK=0
    if [ -x /bin/x13s_lplayout ] && /bin/x13s_lplayout "/dev/$NVME_SUPER" > /tmp/nvme_lp.txt 2>/dev/null; then
        NVME_LP_OK=1
    fi

    NVME_MODEL="$(cat "/sys/block/$NVME_DISK/device/model" 2>/dev/null | tr -s ' ' || echo "Internal NVMe SSD")"
    NVME_GIB=$(( $(cat "/sys/block/$NVME_DISK/size" 2>/dev/null || echo 0) / 2097152 ))
    NVME_ESP_MIB=$(( $(cat "/sys/class/block/$NVME_ESP/size" 2>/dev/null || echo 0) / 2048 ))
    NVME_SUPER_SECS="$(cat "/sys/class/block/$NVME_SUPER/size" 2>/dev/null || echo 0)"
    NVME_SUPER_MIB=$(( (NVME_SUPER_SECS + 2047) / 2048 ))
    NVME_UD_GIB=$(( $(cat "/sys/class/block/$NVME_USERDATA/size" 2>/dev/null || echo 0) / 2097152 ))

    SRC_SUPER_SECS=0
    SRC_SUPER_MIB=0
    if [ "$SRC_HAS_SUPER" = 1 ]; then
        SRC_SUPER_SECS="$(cat "/sys/class/block/$SUPER_DEV/size" 2>/dev/null || echo 0)"
        SRC_SUPER_MIB=$(( (SRC_SUPER_SECS + 2047) / 2048 ))
    fi

    while :; do
        ST_KERNEL="$(file_diff_label /mnt/src_esp/vmlinuz-x13s /mnt/dst_esp/vmlinuz-x13s)"
        ST_INITRD="$(file_diff_label /mnt/src_esp/initramfs-gbos-x13s.img /mnt/dst_esp/initramfs-gbos-x13s.img)"
        ST_DTB="$(file_diff_label /mnt/src_esp/dtbs/qcom/sc8280xp-lenovo-thinkpad-x13s.dtb /mnt/dst_esp/dtbs/qcom/sc8280xp-lenovo-thinkpad-x13s.dtb)"
        ST_DTB_EL2="$(file_diff_label /mnt/src_esp/dtbs/qcom/sc8280xp-lenovo-thinkpad-x13s-el2.dtb /mnt/dst_esp/dtbs/qcom/sc8280xp-lenovo-thinkpad-x13s-el2.dtb)"
        ST_SLB="$(file_diff_label /mnt/src_esp/EFI/systemd/drivers/slbounceaa64.efi /mnt/dst_esp/EFI/systemd/drivers/slbounceaa64.efi)"
        ST_EFI="$(file_diff_label /mnt/src_esp/EFI/BOOT/BOOTAA64.EFI /mnt/dst_esp/EFI/BOOT/BOOTAA64.EFI)"

        ST_SUPER="N/A (USB stick is ESP-only)"
        if [ "$SRC_HAS_SUPER" = 1 ]; then
            if [ -x /bin/x13s_lplayout ] && \
               /bin/x13s_lplayout -v "$SRC_SUPER" > /tmp/src_sup_fp.txt 2>/dev/null && \
               /bin/x13s_lplayout -v "/dev/$NVME_SUPER" > /tmp/nvme_sup_fp.txt 2>/dev/null; then
                if cmp -s /tmp/src_sup_fp.txt /tmp/nvme_sup_fp.txt; then
                    ST_SUPER="IDENTICAL (Fast Mode [1] is all you need!)"
                else
                    CHANGED_PARTS=""
                    while read -r pname rest; do
                        [ -n "$pname" ] || continue
                        nline="$(grep "^${pname} " /tmp/nvme_sup_fp.txt 2>/dev/null || true)"
                        if [ "${pname} ${rest}" != "$nline" ]; then
                            CHANGED_PARTS="${CHANGED_PARTS}${CHANGED_PARTS:+, }${pname}"
                        fi
                    done < /tmp/src_sup_fp.txt
                    ST_SUPER="UPDATED (${CHANGED_PARTS:-layout changed})"
                fi
            else
                ST_SUPER="AVAILABLE (${SRC_SUPER_MIB} MiB)"
            fi
        fi

        SRC_BDATE="$(awk -F= '/^BUILD_DATE=/{print $2; exit}' /mnt/src_esp/gbos-build-info.txt 2>/dev/null || echo "unknown")"
        DST_BDATE="$(awk -F= '/^BUILD_DATE=/{print $2; exit}' /mnt/dst_esp/gbos-build-info.txt 2>/dev/null || echo "pre-versioned")"
        ESP_FREE_MIB=$(( $(df -k /mnt/dst_esp | awk 'NR==2{print $4}') / 1024 ))
        HAS_BACKUP=0
        [ -f /mnt/dst_esp/gbos-backup/vmlinuz-x13s ] && [ -f /mnt/dst_esp/gbos-backup/initramfs-gbos-x13s.img ] && HAS_BACKUP=1

        echo ""
        echo "------------------------------------------------------------------------"
        echo "  SOURCE (USB) : /dev/$SUPER_DISK  (build: $SRC_BDATE)"
        echo "  TARGET (NVMe): /dev/$NVME_DISK (~${NVME_GIB} GiB) [$NVME_MODEL]"
        echo "                 (installed build: $DST_BDATE, LP valid=$NVME_LP_OK)"
        echo ""
        echo "  Target NVMe Partitions:"
        echo "    esp      : /dev/$NVME_ESP (${NVME_ESP_MIB} MiB, ${ESP_FREE_MIB} MiB free)"
        echo "    super    : /dev/$NVME_SUPER (${NVME_SUPER_MIB} MiB)    [Mode 2 only]"
        echo "    metadata : /dev/${NVME_METADATA:-n/a}             [PRESERVED - UNTOUCHED]"
        echo "    userdata : /dev/$NVME_USERDATA (~${NVME_UD_GIB} GiB)  [PRESERVED - UNTOUCHED]"
        echo ""
        echo "  Detected Changes (USB vs NVMe):"
        echo "    Kernel (vmlinuz-x13s)          : $ST_KERNEL"
        echo "    Initramfs (fixes/drivers/HALs) : $ST_INITRD"
        echo "    Device Tree (.dtb)             : $ST_DTB"
        echo "    EL2/KVM DTB (-el2.dtb)         : $ST_DTB_EL2"
        echo "    EL2/KVM Driver (slbounce)      : $ST_SLB"
        echo "    UEFI Loader (BOOTAA64.EFI)     : $ST_EFI"
        echo "    System/Vendor (super)          : $ST_SUPER"
        echo ""
        echo "  Select an action (apps, accounts & userdata are NEVER wiped):"
        echo "    [1] Fast Update: Boot, Kernel, Drivers & Stage-0 Fixes ONLY (~5 sec)"
        if [ "$SRC_HAS_SUPER" = 1 ]; then
            echo "    [2] Full OS Update: Boot/Fixes + System/Vendor (super + vbmeta_a) (~6 min)"
        else
            echo "    [2] (Unavailable: USB media has no 'super' partition)"
        fi
        echo "    [3] Pull NVMe Boot Logs (gbos-logs/) -> USB (nvme-logs/)"
        if [ "$HAS_BACKUP" = 1 ]; then
            echo "    [R] Rollback NVMe Boot Files from /gbos-backup/"
        else
            echo "    [R] (No NVMe /gbos-backup/ saved yet)"
        fi
        echo "    [S] Debug Shell"
        echo "    [Q] Quit & Reboot"
        echo "------------------------------------------------------------------------"
        printf "  Choice [1/2/3/R/S/Q]: "
        read -r CHOICE

        case "$CHOICE" in
            1)
                echo ""
                echo "[1/1] Applying Fast ESP Update to /dev/$NVME_ESP (userdata & super untouched)..."
                if do_update_nvme_esp /mnt/src_esp /mnt/dst_esp; then
                    echo ""
                    echo "========================================================================"
                    echo "  FAST UPDATE COMPLETE! (NVMe userdata & super untouched)"
                    echo "========================================================================"
                    echo "  1. Unplug the USB drive now."
                    echo "  2. Press Enter to reboot into your updated NVMe Googlebook OS!"
                    echo "     (If anything ever fails, pick 'Rollback Previous Kernel/Fixes' in boot menu.)"
                    echo "========================================================================"
                    read -r _
                    umount /mnt/dst_esp /mnt/src_esp 2>/dev/null || true
                    sync
                    reboot -f
                else
                    echo "  ERROR: Fast ESP update failed! Previous NVMe files were kept where possible."
                fi
                ;;

            2)
                if [ "$SRC_HAS_SUPER" != 1 ]; then
                    echo "  ERROR: Cannot perform Full OS Update — this USB drive has no 'super' partition."
                    continue
                fi
                if [ "$NVME_SUPER_SECS" -lt "$SRC_SUPER_SECS" ]; then
                    echo "  ERROR: NVMe super (${NVME_SUPER_MIB} MiB) is smaller than USB super (${SRC_SUPER_MIB} MiB)!"
                    echo "  Refusing to write to avoid corrupting adjacent partitions."
                    continue
                fi
                if [ -x /bin/x13s_lplayout ] && ! /bin/x13s_lplayout "$SRC_SUPER" >/dev/null 2>&1; then
                    echo "  ERROR: Source USB super ($SRC_SUPER) failed LP metadata validation!"
                    continue
                fi

                echo ""
                echo "  This will update NVMe ESP + vbmeta_a + super (${SRC_SUPER_MIB} MiB)."
                echo "  NVMe metadata (/dev/${NVME_METADATA:-p3}) and userdata (/dev/$NVME_USERDATA) will NOT be touched."
                printf "  Type UPDATE (all caps) and press Enter to proceed: "
                read -r UCONFIRM
                if [ "$UCONFIRM" != "UPDATE" ]; then
                    echo "  Cancelled."
                    continue
                fi

                echo ""
                echo "[1/4] Updating NVMe vbmeta_a..."
                if [ -b "$SRC_VBMETA" ] && [ -n "$NVME_VBMETA" ] && [ -b "/dev/$NVME_VBMETA" ]; then
                    dd if="$SRC_VBMETA" of="/dev/$NVME_VBMETA" bs=1M conv=fsync 2>/dev/null || fail "vbmeta_a update failed"
                    echo "      vbmeta_a updated."
                else
                    echo "      Skipping vbmeta_a (not present)."
                fi

                echo ""
                echo "[2/4] Updating NVMe super (${SRC_SUPER_MIB} MiB) from USB -> /dev/$NVME_SUPER..."
                echo "      (Over USB 2.0 this takes ~6-7 minutes; live progress updates every 64 MiB)"
                copy_super_chunks "$SRC_SUPER" "/dev/$NVME_SUPER" "$SRC_SUPER_MIB" "Progress"

                echo ""
                echo "[3/4] Verifying updated NVMe super LP metadata & EROFS partitions..."
                if [ -x /bin/x13s_lplayout ]; then
                    /bin/x13s_lplayout "/dev/$NVME_SUPER" > /tmp/verify_lp.txt || fail "NVMe super LP verification failed!"
                    for vp in system_a vendor_a; do
                        vsec="$(awk -v p="$vp" '$1==p{print $2; exit}' /tmp/verify_lp.txt)"
                        [ -n "$vsec" ] || fail "$vp missing in updated NVMe super!"
                        losetup -r -o "$((vsec * 512))" /dev/loop0 "/dev/$NVME_SUPER" || fail "losetup failed verifying $vp"
                        mount -t erofs -o ro /dev/loop0 /new || fail "Failed mounting updated NVMe $vp EROFS!"
                        umount /new
                        losetup -d /dev/loop0
                        echo "      Verified $vp EROFS mount OK (sector $vsec)."
                    done
                fi

                echo ""
                echo "[4/4] Updating NVMe ESP boot files & entries..."
                do_update_nvme_esp /mnt/src_esp /mnt/dst_esp || fail "Failed updating NVMe ESP"

                echo ""
                echo "========================================================================"
                echo "  FULL OS UPDATE COMPLETE! (NVMe metadata & userdata untouched)"
                echo "========================================================================"
                echo "  1. Unplug the USB drive now."
                echo "  2. Press Enter to reboot into your updated NVMe Googlebook OS!"
                echo "========================================================================"
                read -r _
                umount /mnt/dst_esp /mnt/src_esp 2>/dev/null || true
                sync
                reboot -f
                ;;

            3)
                echo ""
                if [ ! -d /mnt/dst_esp/gbos-logs ]; then
                    echo "  No /gbos-logs directory found on NVMe ESP."
                    continue
                fi
                echo "  Remounting USB ESP read-write to copy NVMe logs -> USB /nvme-logs/ ..."
                if mount -o remount,rw /mnt/src_esp 2>/dev/null; then
                    mkdir -p /mnt/src_esp/nvme-logs
                    if cp -rf /mnt/dst_esp/gbos-logs/. /mnt/src_esp/nvme-logs/; then
                        sync
                        echo "  Copied NVMe boot logs to USB /nvme-logs/ ($(ls /mnt/src_esp/nvme-logs | wc -w) entries)."
                    else
                        echo "  ERROR: Failed copying logs to USB ESP."
                    fi
                    mount -o remount,ro /mnt/src_esp 2>/dev/null || true
                else
                    echo "  ERROR: Could not remount USB ESP read-write."
                fi
                ;;

            r|R)
                if [ "$HAS_BACKUP" != 1 ]; then
                    echo "  No /gbos-backup/ found on NVMe ESP."
                    continue
                fi
                echo ""
                echo "  Restoring NVMe boot files from /gbos-backup/ ..."
                RB_OK=1
                safe_copy_verify /mnt/dst_esp/gbos-backup/vmlinuz-x13s /mnt/dst_esp/vmlinuz-x13s || RB_OK=0
                safe_copy_verify /mnt/dst_esp/gbos-backup/initramfs-gbos-x13s.img /mnt/dst_esp/initramfs-gbos-x13s.img || RB_OK=0
                [ -f /mnt/dst_esp/gbos-backup/sc8280xp-lenovo-thinkpad-x13s.dtb ] && \
                    { safe_copy_verify /mnt/dst_esp/gbos-backup/sc8280xp-lenovo-thinkpad-x13s.dtb /mnt/dst_esp/dtbs/qcom/sc8280xp-lenovo-thinkpad-x13s.dtb || RB_OK=0; }
                [ -f /mnt/dst_esp/gbos-backup/BOOTAA64.EFI ] && \
                    { safe_copy_verify /mnt/dst_esp/gbos-backup/BOOTAA64.EFI /mnt/dst_esp/EFI/BOOT/BOOTAA64.EFI || RB_OK=0; }
                [ -f /mnt/dst_esp/gbos-backup/gbos-build-info.txt ] && \
                    cp -f /mnt/dst_esp/gbos-backup/gbos-build-info.txt /mnt/dst_esp/gbos-build-info.txt 2>/dev/null || true
                sync
                if [ "$RB_OK" = 1 ]; then
                    echo "  Rollback complete! Unplug USB and press Enter to reboot."
                    read -r _
                    umount /mnt/dst_esp /mnt/src_esp 2>/dev/null || true
                    sync
                    reboot -f
                else
                    echo "  ERROR: Rollback verification failed!"
                fi
                ;;

            s|S)
                shell "NVMe updater debug shell"
                ;;

            q|Q)
                echo "  No further changes. Unmounting and rebooting..."
                umount /mnt/dst_esp /mnt/src_esp 2>/dev/null || true
                sync
                reboot -f
                ;;

            *)
                echo "  Unknown option '$CHOICE'. Please choose 1, 2, 3, R, S, or Q."
                ;;
        esac
    done
}

if has_arg "gbos.update_nvme=1"; then
    run_nvme_updater
fi

# Tune block queue according to backing storage type (USB flash vs internal NVMe SSD)
tune_block_queue() {
    local q="/sys/block/$1/queue"
    [ -d "$q" ] || return 0
    case "$1" in
        nvme*)
            [ -w "$q/scheduler" ]     && echo none > "$q/scheduler"     2>/dev/null || true
            [ -w "$q/read_ahead_kb" ] && echo 512  > "$q/read_ahead_kb" 2>/dev/null || true
            ;;
        *)
            [ -w "$q/scheduler" ]              && echo mq-deadline > "$q/scheduler"              2>/dev/null || true
            [ -w "$q/iosched/read_expire" ]    && echo 50          > "$q/iosched/read_expire"    2>/dev/null || true
            [ -w "$q/iosched/write_expire" ]   && echo 10000       > "$q/iosched/write_expire"   2>/dev/null || true
            [ -w "$q/iosched/writes_starved" ] && echo 16          > "$q/iosched/writes_starved" 2>/dev/null || true
            [ -w "$q/iosched/front_merges" ]   && echo 1           > "$q/iosched/front_merges"   2>/dev/null || true
            [ -w "$q/wbt_lat_usec" ]           && echo 2000        > "$q/wbt_lat_usec"           2>/dev/null || true
            [ -w "$q/read_ahead_kb" ]          && echo 1024        > "$q/read_ahead_kb"          2>/dev/null || true
            ;;
    esac
}
tune_block_queue "$SUPER_DISK"
log "Block queue tuned (/dev/$SUPER_DISK): sched=$(cat "/sys/block/$SUPER_DISK/queue/scheduler" 2>/dev/null) ra=$(cat "/sys/block/$SUPER_DISK/queue/read_ahead_kb" 2>/dev/null) wbt=$(cat "/sys/block/$SUPER_DISK/queue/wbt_lat_usec" 2>/dev/null)"

# ---------------------------------------------------------------------------
# Phase 5: Mount GBOS_ESP rw and start persistent boot logging
# ---------------------------------------------------------------------------
ESP_MOUNTED=0
LOGDIR=""
BOOT_NUM=1
if [ -b /dev/block/by-name/esp ]; then
    if mount -t vfat -o rw,noatime,umask=000,flush /dev/block/by-name/esp /esp 2>/dev/null || \
       mount -t vfat -o rw,noatime,umask=000 /dev/block/by-name/esp /esp 2>/dev/null; then
        ESP_MOUNTED=1
        cmp -s /bin/busybox /esp/busybox 2>/dev/null || cp -f /bin/busybox /esp/busybox 2>/dev/null || true
        chmod 0755 /esp/busybox 2>/dev/null || true

        mkdir -p /esp/gbos-logs
        while [ -e "/esp/gbos-logs/boot-$BOOT_NUM" ]; do
            BOOT_NUM=$((BOOT_NUM + 1))
        done
        LOGDIR="/esp/gbos-logs/boot-$BOOT_NUM"
        mkdir -p "$LOGDIR"
        log "Persistent USB logging active -> GBOS_ESP/gbos-logs/boot-$BOOT_NUM/"

        # Capture any EFI pstore crash dumps from prior kernel panics
        mkdir -p /sys/fs/pstore
        if mount -t pstore pstore /sys/fs/pstore 2>/dev/null; then
            if ls /sys/fs/pstore/* >/dev/null 2>&1; then
                mkdir -p "$LOGDIR/pstore-prev"
                cp -a /sys/fs/pstore/. "$LOGDIR/pstore-prev/" 2>/dev/null || true
                log "Saved previous EFI pstore crash records into pstore-prev/"
            fi
        fi

        # Background /dev/kmsg capture buffered in RAM tmpfs (/dev/.gbos-overlay/kmsg.log)
        # and snapshotted to ESP by diag.sh, avoiding continuous per-second VFAT writes
        # on the USB flash drive that stall concurrent EROFS reads.
        mkdir -p /dev/.gbos-overlay
        if [ -x /esp/busybox ]; then
            ( exec /esp/busybox cat < /dev/kmsg >> /dev/.gbos-overlay/kmsg.log 2>/dev/null ) &
        fi

        # Write Stage-0 hardware inventory snapshot
        {
            echo "=== uname ==="
            uname -a
            echo "=== cmdline ==="
            cat /proc/cmdline
            echo "=== filesystems ==="
            grep -E 'selinux|erofs|ext4|vfat|binder|fuse|overlay' /proc/filesystems || true
            echo "=== lsm ==="
            cat /sys/kernel/security/lsm 2>/dev/null || echo "(no /sys/kernel/security/lsm)"
            echo "=== meminfo ==="
            head -n 5 /proc/meminfo
            echo "=== lsmod ==="
            lsmod
            echo "=== block by-name ==="
            ls -la /dev/block/by-name/
            echo "=== drm ==="
            for c in /sys/class/drm/card*; do
                [ -e "$c" ] || continue
                drv="$(readlink "$c/device/driver" 2>/dev/null || true)"
                st="$(cat "$c/status" 2>/dev/null || true)"
                devn="$(cat "$c/dev" 2>/dev/null || true)"
                echo "  ${c##*/}: dev=${devn:-none} driver=${drv##*/} status=${st:-n/a}"
            done
            echo "=== backlight ==="
            for b in /sys/class/backlight/*; do
                [ -d "$b" ] || continue
                echo "  ${b##*/}: $(cat "$b/brightness" 2>/dev/null)/$(cat "$b/max_brightness" 2>/dev/null)"
            done
            echo "=== /dev/dri & /dev/dma_heap & /dev/binder* ==="
            ls -la /dev/dri /dev/dma_heap /dev/binder* /dev/hwbinder* /dev/vndbinder* 2>&1 || true
            echo "=== gpu devfreq & sync_state ==="
            for f in /sys/class/devfreq/3d00000.gpu/governor /sys/class/devfreq/3d00000.gpu/cur_freq /sys/class/devfreq/3d00000.gpu/min_freq /sys/class/devfreq/3d00000.gpu/max_freq; do
                [ -r "$f" ] && echo "  ${f##*/}: $(cat "$f" 2>/dev/null)"
            done
            for s in /sys/bus/platform/devices/18200000.rsc:power-controller/state_synced /sys/bus/platform/devices/interconnect-*/state_synced; do
                [ -r "$s" ] && echo "  $(basename "$(dirname "$s")")/state_synced: $(cat "$s" 2>/dev/null)"
            done
            echo "=== net / bluetooth / rfkill ==="
            ls -la /sys/class/net /sys/class/bluetooth 2>&1 || true
            for rf in /sys/class/rfkill/rfkill*; do
                [ -d "$rf" ] || continue
                echo "  ${rf##*/}: name=$(cat "$rf/name" 2>/dev/null) type=$(cat "$rf/type" 2>/dev/null) soft=$(cat "$rf/soft" 2>/dev/null) hard=$(cat "$rf/hard" 2>/dev/null)"
            done
            echo "=== usb devices ==="
            for u in /sys/bus/usb/devices/*; do
                [ -r "$u/idVendor" ] || continue
                printf "  %s: %s:%s bus=%s dev=%s mfg='%s' prod='%s'\n" \
                    "${u##*/}" \
                    "$(cat "$u/idVendor" 2>/dev/null)" \
                    "$(cat "$u/idProduct" 2>/dev/null)" \
                    "$(cat "$u/busnum" 2>/dev/null)" \
                    "$(cat "$u/devnum" 2>/dev/null)" \
                    "$(cat "$u/manufacturer" 2>/dev/null)" \
                    "$(cat "$u/product" 2>/dev/null)"
            done
            echo "=== video4linux ==="
            for v in /sys/class/video4linux/video*; do
                [ -d "$v" ] || continue
                echo "  ${v##*/}: name=$(cat "$v/name" 2>/dev/null)"
            done
        } > "$LOGDIR/hw.txt" 2>&1
    else
        log "WARN: Could not mount /dev/block/by-name/esp rw; skipping USB log capture."
    fi
fi

# ---------------------------------------------------------------------------
# Phase 5b: Apply Verified On-Device Staged Self-Update (Before Mounting super!)
# ---------------------------------------------------------------------------
run_staged_self_update() {
    [ "$ESP_MOUNTED" = 1 ] || return 0
    [ -f /esp/.gbos_pending_update ] || return 0
    [ -b /dev/block/by-name/userdata ] || return 0

    echo 1 > /proc/sys/kernel/printk 2>/dev/null || true
    kick_backlight
    echo ""
    echo "========================================================================"
    echo "   Googlebook OS (ThinkPad X13s) — Applying On-Device System Update"
    echo "========================================================================"
    echo "  Do NOT power off your laptop while the update is being installed."
    echo ""

    mkdir -p /mnt/ud_stage
    if ! mount -t ext4 -o rw,noatime /dev/block/by-name/userdata /mnt/ud_stage 2>/dev/null; then
        echo "  ERROR: Failed to mount userdata for staged update; booting existing OS."
        printf "STATUS=FAILED\nREASON=userdata_mount_failed\n" > /esp/gbos-updater-result.txt 2>/dev/null || true
        rm -f /esp/.gbos_pending_update
        sync
        return 0
    fi

    SDIR="/mnt/ud_stage/gbos-updater/staged"
    if [ ! -f "$SDIR/manifest.sh" ] || [ ! -d "$SDIR/esp_tree" ]; then
        echo "  ERROR: Staged update manifest missing in $SDIR; booting existing OS."
        printf "STATUS=FAILED\nREASON=manifest_missing\n" > /esp/gbos-updater-result.txt 2>/dev/null || true
        rm -f /esp/.gbos_pending_update
        umount /mnt/ud_stage 2>/dev/null || true
        sync
        return 0
    fi

    # Load staged manifest variables
    STAGED_HAS_SUPER=0
    STAGED_RELEASE_TAG="unknown"
    STAGED_KERNEL_SHA256=""
    STAGED_INITRD_SHA256=""
    STAGED_DTB_SHA256=""
    STAGED_DTB_EL2_SHA256="none"
    STAGED_EFI_SHA256=""
    STAGED_VBMETA_SHA256="none"
    STAGED_SUPER_SHA256="none"
    STAGED_SUPER_BYTES=0
    . "$SDIR/manifest.sh"

    verify_staged_sha() {
        local f="$1" exp="$2" got
        [ -n "$exp" ] && [ "$exp" != "none" ] || return 0
        [ -f "$f" ] || { echo "  ERROR: Missing staged file $f"; return 1; }
        got="$(sha256sum "$f" | awk '{print $1}')"
        if [ "$got" != "$exp" ]; then
            echo "  ERROR: SHA-256 mismatch for $f ($got != $exp)"
            return 1
        fi
        return 0
    }

    echo "[1/4] Verifying SHA-256 checksums of staged update (${STAGED_RELEASE_TAG})..."
    VERIFY_OK=1
    verify_staged_sha "$SDIR/esp_tree/vmlinuz-x13s" "$STAGED_KERNEL_SHA256" || VERIFY_OK=0
    verify_staged_sha "$SDIR/esp_tree/initramfs-gbos-x13s.img" "$STAGED_INITRD_SHA256" || VERIFY_OK=0
    verify_staged_sha "$SDIR/esp_tree/dtbs/qcom/sc8280xp-lenovo-thinkpad-x13s.dtb" "$STAGED_DTB_SHA256" || VERIFY_OK=0
    if [ "$STAGED_DTB_EL2_SHA256" != "none" ]; then
        verify_staged_sha "$SDIR/esp_tree/dtbs/qcom/sc8280xp-lenovo-thinkpad-x13s-el2.dtb" "$STAGED_DTB_EL2_SHA256" || VERIFY_OK=0
    fi
    verify_staged_sha "$SDIR/esp_tree/EFI/BOOT/BOOTAA64.EFI" "$STAGED_EFI_SHA256" || VERIFY_OK=0
    if [ "$STAGED_HAS_SUPER" = 1 ]; then
        echo "      Verifying staged super_x13s.img (this takes ~10 seconds on NVMe)..."
        verify_staged_sha "$SDIR/super_x13s.img" "$STAGED_SUPER_SHA256" || VERIFY_OK=0
        if [ "$STAGED_VBMETA_SHA256" != "none" ]; then
            verify_staged_sha "$SDIR/vbmeta_a_disabled.img" "$STAGED_VBMETA_SHA256" || VERIFY_OK=0
        fi
        if [ "$VERIFY_OK" = 1 ] && [ -x /bin/x13s_lplayout ]; then
            if ! /bin/x13s_lplayout "$SDIR/super_x13s.img" >/dev/null 2>&1; then
                echo "  ERROR: Staged super_x13s.img failed LP metadata validation!"
                VERIFY_OK=0
            fi
        fi
    fi

    if [ "$VERIFY_OK" != 1 ]; then
        echo "  ABORTING self-update (no partitions modified). Booting existing OS..."
        printf "STATUS=FAILED\nREASON=sha256_verification_failed\nRELEASE_TAG=%s\n" "$STAGED_RELEASE_TAG" > /esp/gbos-updater-result.txt 2>/dev/null || true
        rm -f /esp/.gbos_pending_update
        umount /mnt/ud_stage 2>/dev/null || true
        sync
        sleep 3
        return 0
    fi
    echo "      All staged files passed SHA-256 verification!"

    if [ "$STAGED_HAS_SUPER" = 1 ]; then
        TARGET_SUPER_REAL="$(basename "$(readlink -f /dev/block/by-name/super)")"
        TARGET_SUPER_SECS="$(cat "/sys/class/block/$TARGET_SUPER_REAL/size" 2>/dev/null || echo 0)"
        TARGET_SUPER_BYTES=$((TARGET_SUPER_SECS * 512))
        if [ "$TARGET_SUPER_BYTES" -lt "$STAGED_SUPER_BYTES" ]; then
            echo "  ERROR: Target super (${TARGET_SUPER_BYTES} B) < staged super (${STAGED_SUPER_BYTES} B)!"
            printf "STATUS=FAILED\nREASON=super_partition_too_small\nRELEASE_TAG=%s\n" "$STAGED_RELEASE_TAG" > /esp/gbos-updater-result.txt 2>/dev/null || true
            rm -f /esp/.gbos_pending_update
            umount /mnt/ud_stage 2>/dev/null || true
            sync
            sleep 3
            return 0
        fi

        echo "[2/4] Updating vbmeta_a & super partition (userdata untouched)..."
        if [ -f "$SDIR/vbmeta_a_disabled.img" ] && [ -b /dev/block/by-name/vbmeta_a ]; then
            dd if="$SDIR/vbmeta_a_disabled.img" of=/dev/block/by-name/vbmeta_a bs=4K conv=fsync 2>/dev/null || \
                fail "Self-update vbmeta_a write failed!"
        fi

        SUP_MIB=$(( (STAGED_SUPER_BYTES + 1048575) / 1048576 ))
        copy_super_chunks "$SDIR/super_x13s.img" /dev/block/by-name/super "$SUP_MIB" "Flashing super"

        echo "[3/4] Verifying updated super LP metadata & EROFS mounts..."
        if [ -x /bin/x13s_lplayout ]; then
            /bin/x13s_lplayout /dev/block/by-name/super > /tmp/self_verify_lp.txt || fail "Updated super LP verification failed!"
            for vp in system_a vendor_a; do
                vsec="$(awk -v p="$vp" '$1==p{print $2; exit}' /tmp/self_verify_lp.txt)"
                [ -n "$vsec" ] || fail "$vp missing in updated super!"
                losetup -r -o "$((vsec * 512))" /dev/loop0 /dev/block/by-name/super || fail "losetup failed verifying $vp"
                mount -t erofs -o ro /dev/loop0 /new || fail "Failed mounting updated $vp EROFS!"
                umount /new
                losetup -d /dev/loop0
                echo "      Verified $vp EROFS mount OK (sector $vsec)."
            done
        fi
    else
        echo "[2/4] Fast boot/driver update — skipping super partition."
        echo "[3/4] Existing system/vendor super partition preserved untouched."
    fi

    echo "[4/4] Updating ESP boot files & rollback backup..."
    ESP_OK=1
    case "$SUPER_DISK" in
        nvme*)
            do_update_nvme_esp "$SDIR/esp_tree" /esp || ESP_OK=0
            ;;
        *)
            # USB live disk self-update: update binaries with SHA-256 verification while keeping USB entries
            for bf in EFI/BOOT/BOOTAA64.EFI \
                      EFI/systemd/drivers/slbounceaa64.efi \
                      EFI/systemd/drivers/qebspilaa64.efi \
                      tcblaunch.exe \
                      firmware/qcom/sc8280xp/LENOVO/21BX/qcadsp8280.mbn \
                      firmware/qcom/sc8280xp/LENOVO/21BX/qccdsp8280.mbn \
                      dtbs/qcom/sc8280xp-lenovo-thinkpad-x13s.dtb \
                      dtbs/qcom/sc8280xp-lenovo-thinkpad-x13s-el2.dtb \
                      vmlinuz-x13s initramfs-gbos-x13s.img gbos-build-info.txt; do
                [ -f "$SDIR/esp_tree/$bf" ] || continue
                safe_copy_verify "$SDIR/esp_tree/$bf" "/esp/$bf" || ESP_OK=0
            done
            ;;
    esac

    if [ "$ESP_OK" != 1 ]; then
        printf "STATUS=FAILED\nREASON=esp_update_failed\nRELEASE_TAG=%s\n" "$STAGED_RELEASE_TAG" > /esp/gbos-updater-result.txt 2>/dev/null || true
        rm -f /esp/.gbos_pending_update
        umount /mnt/ud_stage 2>/dev/null || true
        sync
        fail "ESP update failed during self-update! Use rollback boot entry if needed."
    fi

    printf "STATUS=SUCCESS\nRELEASE_TAG=%s\nHAS_SUPER=%s\n" "$STAGED_RELEASE_TAG" "$STAGED_HAS_SUPER" > /esp/gbos-updater-result.txt 2>/dev/null || true
    rm -f /esp/.gbos_pending_update
    # Reclaim the 12 GiB staged super image immediately after successful flash
    rm -rf "$SDIR"
    umount /mnt/ud_stage 2>/dev/null || true
    sync
    umount /esp 2>/dev/null || true
    sync

    echo ""
    echo "========================================================================"
    echo "   UPDATE INSTALLED SUCCESSFULLY! (${STAGED_RELEASE_TAG})"
    echo "   Rebooting into your updated Googlebook OS..."
    echo "========================================================================"
    sleep 2
    reboot -f
}
run_staged_self_update

# ---------------------------------------------------------------------------
# Phase 6: Mount Android logical partitions from 'super' (live LP metadata
#          via /bin/x13s_lplayout, falling back to baked-in /super.layout)
# ---------------------------------------------------------------------------
SUPER_LAYOUT_FILE="/super.layout"
if [ -x /bin/x13s_lplayout ] && \
   /bin/x13s_lplayout /dev/block/by-name/super > /tmp/super.layout 2>/dev/null && \
   grep -q '^system_a ' /tmp/super.layout; then
    SUPER_LAYOUT_FILE="/tmp/super.layout"
    log "Parsed live LP partition layout directly from /dev/block/by-name/super"
elif [ -f /super.layout ]; then
    log "Using fallback baked-in /super.layout"
else
    fail "Neither live LP metadata nor /super.layout available!"
fi

target_for_part() {
    case "$1" in
        system_a) echo /new ;;
        *)        echo "/new/${1%_a}" ;;
    esac
}

log "Mounting Googlebook OS EROFS logical partitions from /dev/block/by-name/super..."
i=0
while read -r pname start_sec num_sec; do
    [ -n "$pname" ] || continue
    case "$pname" in \#*) continue ;; esac
    t="$(target_for_part "$pname")"
    mkdir -p "$t" 2>/dev/null || true
    off=$((start_sec * 512))
    if losetup -r -o "$off" "/dev/loop$i" /dev/block/by-name/super && \
       mount -t erofs -o ro "/dev/loop$i" "$t"; then
        [ -w "/sys/block/loop$i/queue/read_ahead_kb" ] && echo 512 > "/sys/block/loop$i/queue/read_ahead_kb" 2>/dev/null || true
        log "  mounted $pname (sector $start_sec +$num_sec) -> $t"
    else
        log "  ERROR mounting $pname (sector $start_sec off=$off) -> $t"
        [ "$pname" = "system_a" ] && fail "Failed to mount system_a from /dev/block/by-name/super"
        [ "$pname" = "vendor_a" ] && fail "Failed to mount vendor_a from /dev/block/by-name/super"
    fi
    i=$((i + 1))
done < "$SUPER_LAYOUT_FILE"

# Create dm-linear block devices via Android's dmctl so apexd / vold see /dev/block/mapper/*
if [ -x /new/system/bin/bootstrap/linker64 ] && [ -x /new/system/bin/dmctl ]; then
    mount --bind /dev /new/dev
    mount --bind /proc /new/proc
    mount --bind /sys /new/sys
    while read -r pname start_sec num_sec; do
        [ -n "$pname" ] || continue
        case "$pname" in \#*) continue ;; esac
        LD_LIBRARY_PATH=/system/lib64/bootstrap:/system/lib64 \
            chroot /new /system/bin/bootstrap/linker64 /system/bin/dmctl \
            create "$pname" -ro linear 0 "$num_sec" /dev/block/by-name/super "$start_sec" >/dev/null 2>&1
        rc=$?
        log "  dmctl $pname (super[$start_sec +$num_sec]) rc=$rc"
    done < "$SUPER_LAYOUT_FILE"

    # Non-destructive auto-expansion (or one-time clean 16KB/fs-verity reformat) of
    # trailing 'userdata' GPT partition & ext4 filesystem.
    UD_FORMATTED=0
    if [ -b /dev/block/by-name/userdata ]; then
        UD_GREW=0
        if [ -x /bin/x13s_grow_userdata ]; then
            grow_out="$(/bin/x13s_grow_userdata "/dev/$SUPER_DISK" 2>&1)"
            grow_rc=$?
            log "$grow_out (rc=$grow_rc)"
            [ "$grow_rc" -eq 0 ] && UD_GREW=1
        fi

        # Optional one-time clean production userdata reformat (triggered by placing
        # /esp/.gbos_reformat_userdata on GBOS_ESP; enables ext4 verity/quota/
        # project/casefold and wipes stale ART caches cleanly).
        REFORMAT_TRIG=""
        [ -f /esp/.gbos_reformat_userdata ] && REFORMAT_TRIG="/esp/.gbos_reformat_userdata"
        if [ "$ESP_MOUNTED" = 1 ] && [ -n "$REFORMAT_TRIG" ] && [ -x /new/system/bin/mke2fs ]; then
            log "One-time clean production userdata format requested ($REFORMAT_TRIG)..."
            mk_rc=1
            mk_out="$(LD_LIBRARY_PATH=/system/lib64/bootstrap:/system/lib64 \
                chroot /new /system/bin/bootstrap/linker64 /system/bin/mke2fs \
                -t ext4 -F -b 4096 -L userdata -O verity,quota,project,casefold \
                -E encoding=utf8,nodiscard,lazy_itable_init=1,lazy_journal_init=1 \
                /dev/block/by-name/userdata 2>&1)" && mk_rc=0 || true
            if [ "$mk_rc" -ne 0 ]; then
                log "mke2fs with casefold failed (rc=$mk_rc); retrying with verity,quota,project..."
                mk_out="$(LD_LIBRARY_PATH=/system/lib64/bootstrap:/system/lib64 \
                    chroot /new /system/bin/bootstrap/linker64 /system/bin/mke2fs \
                    -t ext4 -F -b 4096 -L userdata -O verity,quota,project \
                    -E nodiscard,lazy_itable_init=1,lazy_journal_init=1 \
                    /dev/block/by-name/userdata 2>&1)" && mk_rc=0 || true
            fi
            log "mke2fs (rc=$mk_rc): $(echo "$mk_out" | tail -n 3 | tr '\n' ' ')"
            if [ "$mk_rc" -eq 0 ]; then
                rm -f /esp/.gbos_reformat_userdata
                UD_FORMATTED=1
            fi
        fi

        # Also check whether the ext4 filesystem is >32 MiB smaller than the userdata
        # partition (covers both fresh GPT expansion and host-resized partitions).
        UD_NEED_RESIZE="$UD_GREW"
        [ "$UD_FORMATTED" = 1 ] && UD_NEED_RESIZE=0
        UD_REAL="$(basename "$(readlink -f /dev/block/by-name/userdata)")"
        UD_PART_SECS="$(cat "/sys/class/block/$UD_REAL/size" 2>/dev/null || echo 0)"
        if [ "$UD_FORMATTED" = 0 ] && [ "$UD_NEED_RESIZE" = 0 ] && [ "$UD_PART_SECS" -gt 65536 ] && \
           [ -x /first_stage_ramdisk/system/bin/tune2fs ] && [ -x /first_stage_ramdisk/system/bin/linker64 ]; then
            t2_out="$(LD_LIBRARY_PATH=/first_stage_ramdisk/system/lib64 \
                /first_stage_ramdisk/system/bin/linker64 /first_stage_ramdisk/system/bin/tune2fs -l /dev/block/by-name/userdata 2>/dev/null || true)"
            fs_blocks="$(echo "$t2_out" | awk -F: '/^Block count:/{gsub(/[^0-9]/,"",$2); print $2; exit}')"
            fs_bsize="$(echo "$t2_out" | awk -F: '/^Block size:/{gsub(/[^0-9]/,"",$2); print $2; exit}')"
            if [ -n "$fs_blocks" ] && [ -n "$fs_bsize" ] && [ "$fs_bsize" -ge 512 ]; then
                fs_secs=$((fs_blocks * (fs_bsize / 512)))
                if [ $((UD_PART_SECS - fs_secs)) -gt 65536 ]; then
                    log "userdata ext4 ($((fs_secs / 2048)) MiB) < partition ($((UD_PART_SECS / 2048)) MiB); resizing..."
                    UD_NEED_RESIZE=1
                fi
            fi
        fi

        if [ "$UD_NEED_RESIZE" = 1 ]; then
            if [ -x /new/system/bin/e2fsck ]; then
                log "Running e2fsck -fy on /dev/block/by-name/userdata before resize..."
                e2_out="$(LD_LIBRARY_PATH=/system/lib64/bootstrap:/system/lib64 \
                    chroot /new /system/bin/bootstrap/linker64 /system/bin/e2fsck -fy /dev/block/by-name/userdata 2>&1 || true)"
                log "e2fsck: $(echo "$e2_out" | tail -n 3 | tr '\n' ' ')"
            fi
            log "Expanding ext4 filesystem on /dev/block/by-name/userdata to fill $((UD_PART_SECS / 2048)) MiB..."
            if [ -x /new/system/bin/resize2fs ]; then
                r2_out="$(LD_LIBRARY_PATH=/system/lib64/bootstrap:/system/lib64 \
                    chroot /new /system/bin/bootstrap/linker64 /system/bin/resize2fs -f /dev/block/by-name/userdata 2>&1 || true)"
            elif [ -x /first_stage_ramdisk/system/bin/resize2fs ] && [ -x /first_stage_ramdisk/system/bin/linker64 ]; then
                r2_out="$(LD_LIBRARY_PATH=/first_stage_ramdisk/system/lib64 \
                    /first_stage_ramdisk/system/bin/linker64 /first_stage_ramdisk/system/bin/resize2fs -f /dev/block/by-name/userdata 2>&1 || true)"
            fi
            log "resize2fs: $(echo "${r2_out:-skipped}" | tail -n 3 | tr '\n' ' ')"
        fi
    fi

    umount /new/sys 2>/dev/null || true
    umount /new/proc 2>/dev/null || true
    umount /new/dev 2>/dev/null || true
    mdev -s 2>/dev/null || true
fi

# ---------------------------------------------------------------------------
# Phase 7: Mount /metadata and /data (persistent ext4 on USB, tmpfs fallback)
# ---------------------------------------------------------------------------
if [ -b /dev/block/by-name/metadata ] && \
   mount -t ext4 -o noatime,nosuid,nodev /dev/block/by-name/metadata /new/metadata 2>/dev/null; then
    if [ "${UD_FORMATTED:-0}" = 1 ]; then
        rm -rf /new/metadata/* /new/metadata/.[!.]* 2>/dev/null || true
        log "Cleared /metadata to match freshly formatted userdata"
    fi
    log "Mounted persistent /metadata -> /dev/block/by-name/metadata"
else
    mount -t tmpfs -o mode=0755 tmpfs /new/metadata
    log "Mounted tmpfs fallback for /metadata"
fi

if [ -b /dev/block/by-name/userdata ] && \
   ( mount -t ext4 -o noatime,nodiratime,nosuid,nodev,barrier=0,data=ordered,commit=15 /dev/block/by-name/userdata /new/data 2>/dev/null || \
     mount -t ext4 -o noatime,nodiratime,nosuid,nodev,barrier=0,commit=15 /dev/block/by-name/userdata /new/data 2>/dev/null || \
     mount -t ext4 -o noatime,nosuid,nodev /dev/block/by-name/userdata /new/data 2>/dev/null ); then
    log "Mounted persistent /data -> /dev/block/by-name/userdata (USB-tuned ext4: $(df -h /new/data 2>/dev/null | tail -n 1))"
    if [ ! -e /new/data/.gbos_x13s_init ]; then
        chown 1000:1000 /new/data
        chmod 0771 /new/data
        : > /new/data/.gbos_x13s_init
    fi
else
    mount -t tmpfs -o mode=0771 tmpfs /new/data
    chown 1000:1000 /new/data 2>/dev/null || true
    log "Mounted tmpfs fallback for /data"
fi

# Optional runtime tweak hook without reflashing
for ov in /esp/x13s-override.sh /new/data/x13s-overlay/override.sh; do
    if [ -r "$ov" ]; then
        log "Sourcing runtime override script: $ov"
        . "$ov" || true
    fi
done

# ---------------------------------------------------------------------------
# Phase 8: Safe Pre-Android Overlays on /new
# ---------------------------------------------------------------------------
# Store bind-mount overlay backing files under /dev/.gbos-overlay (which moves
# cleanly into /new/dev during switch_root instead of being unlinked from /tmp).
OV=/dev/.gbos-overlay
mkdir -p -m 0755 "$OV"
: > "$OV/empty.rc"
chmod 0644 "$OV/empty.rc"
printf '<manifest version="9.0" type="device"/>\n' > "$OV/empty_device_manifest.xml"
chmod 0644 "$OV/empty_device_manifest.xml"

# 8a-0. Expose /vendor/etc/external_camera_config.xml via a read-only multi-lower overlayfs
#       when not already baked into vendor_a so Android's V4L2 External Camera HAL allows
#       full 1280x720@30fps on x13s_vcam even on fast ESP-only updates.
if [ -d /new/vendor/etc ] && [ ! -f /new/vendor/etc/external_camera_config.xml ]; then
    mkdir -p -m 0755 "$OV/vetc_extra"
    cat > "$OV/vetc_extra/external_camera_config.xml" <<'XML'
<ExternalCamera>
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
            <Limit width="1920" height="1080" fpsBound="30.0"/>
        </FpsList>
        <Orientation degree="0"/>
    </Device>
</ExternalCamera>
XML
    chmod 0644 "$OV/vetc_extra/external_camera_config.xml"
    mkdir -p /tmp/vetc_orig
    if mount --bind /new/vendor/etc /tmp/vetc_orig 2>/dev/null && \
       mount -t overlay overlay -o "ro,lowerdir=$OV/vetc_extra:/tmp/vetc_orig" /new/vendor/etc 2>/dev/null; then
        log "Exposed /vendor/etc/external_camera_config.xml via read-only overlayfs (1280x720@30fps)"
    else
        umount /tmp/vetc_orig 2>/dev/null || true
        log "WARN: overlayfs for /vendor/etc/external_camera_config.xml failed (continuing with stock /vendor/etc)"
    fi
fi

# 8a. Safe fstab overlay:
#     - Rewrite /dev/block/by-name/userdata -> LABEL=gbos-data-mounted-by-stage0 so
#       Android's mount_all --late recognizes /data is already mounted instead of stalling.
#     - Strip voldmanaged=usb, nvme[1-9], and mmc_host rules so vold NEVER touches/corrupts
#       our live GBOS_ESP USB stick or the ThinkPad X13s's internal NVMe SSD!
if [ -f /new/vendor/etc/fstab.android-desktop ]; then
    sed \
        -e '/voldmanaged=usb/d' \
        -e '/^[^#]*nvme[^[:space:]]*[[:space:]].*voldmanaged=/d' \
        -e '/^[^#]*mmc_host[^[:space:]]*[[:space:]].*voldmanaged=/d' \
        -e 's#^/dev/block/by-name/userdata[[:space:]][[:space:]]*#LABEL=gbos-data-mounted-by-stage0 #' \
        /new/vendor/etc/fstab.android-desktop > "$OV/fstab.android-desktop"
    chmod 0644 "$OV/fstab.android-desktop"
    if mount --bind "$OV/fstab.android-desktop" /new/vendor/etc/fstab.android-desktop; then
        log "Applied safe fstab.android-desktop overlay (userdata pre-mounted + USB/NVMe protected)"
    fi
fi

# 8b. Clean /vendor/apex overlay: hide conflicting/absent stock quartz hardware APEXes
#     (most critically com.android.hardware.audio.desktop-arpal.apex, which conflicts with
#     Cuttlefish's generic com.android.hardware.audio.apex in VINTF and causes servicemanager
#     to return NULL VINTF MANIFEST for all vendor HALs!).
if [ -d /new/vendor/apex ]; then
    mkdir -p /tmp/vapex
    if mount --bind /new/vendor/apex /tmp/vapex && mount -t tmpfs -o mode=0755 tmpfs /new/vendor/apex; then
        for f in /tmp/vapex/*.apex; do
            [ -f "$f" ] || continue
            n="${f##*/}"
            case "$n" in
                com.android.hardware.audio.desktop*.apex|\
                com.android.hardware.keymint.strongbox.desktop*.apex|\
                com.android.hardware.fingerprint.crosfp*.apex|\
                com.google.android.hardware.biometrics.face*.apex)
                    continue
                    ;;
            esac
            : > "/new/vendor/apex/$n"
            chmod 0644 "/new/vendor/apex/$n"
            mount --bind "$f" "/new/vendor/apex/$n" 2>/dev/null || true
        done
        # Stage Android 17 V4L2 External Camera Provider APEX on ext4 (/data/x13s-overlay)
        # so apexd can loop-mount it with O_DIRECT even on fast ESP-only updates.
        V4L2_CAM_APEX="com.google.emulated.camera.provider.hal.v4l2.apex"
        if [ ! -e "/new/vendor/apex/$V4L2_CAM_APEX" ] && [ -f "/lib/x13s/$V4L2_CAM_APEX" ]; then
            mkdir -p -m 0755 /new/data/x13s-overlay
            if ! cmp -s "/lib/x13s/$V4L2_CAM_APEX" "/new/data/x13s-overlay/$V4L2_CAM_APEX" 2>/dev/null; then
                cp -f "/lib/x13s/$V4L2_CAM_APEX" "/new/data/x13s-overlay/$V4L2_CAM_APEX" 2>/dev/null || true
                chmod 0644 "/new/data/x13s-overlay/$V4L2_CAM_APEX" 2>/dev/null || true
            fi
            if [ -f "/new/data/x13s-overlay/$V4L2_CAM_APEX" ]; then
                : > "/new/vendor/apex/$V4L2_CAM_APEX"
                chmod 0644 "/new/vendor/apex/$V4L2_CAM_APEX"
                mount --bind "/new/data/x13s-overlay/$V4L2_CAM_APEX" "/new/vendor/apex/$V4L2_CAM_APEX" 2>/dev/null || true
            fi
        fi
        log "Filtered /vendor/apex: $(ls /new/vendor/apex | tr '\n' ' ')"
    else
        log "WARN: Failed to filter /vendor/apex!"
    fi
fi

# 8b-2. Overlay vendor/etc/primary_audio_policy_configuration.xml for ThinkPad X13s (sc8280xp):
#       - Remove mmap_no_irq_out / mmap_no_irq_in / compressed_offload mixPorts (Cuttlefish's
#         example AIDL Audio HAL routes those flags to silent StreamOutMmapStub / StreamOutOffloadStub
#         instead of opening ALSA!).
#       - Restrict primary output & input to 48 kHz S16_LE stereo matching q6apm-dai (channels_min=2)
#         and sc8280xp BE DAI constraints, and add matching <profile> entries on devicePorts.
#       - Map Built-In Mic to CARD_0_DEV_3 (pcmC0D3c = MultiMedia4 Capture <- VA_CODEC_DMA_TX_0 DMICs)
#         while keeping Speaker unaddressed so StreamPrimary opens hw:0,0 (pcmC0D0p = MultiMedia1).
if [ -f /new/vendor/etc/primary_audio_policy_configuration.xml ]; then
    cat > "$OV/primary_audio_policy_configuration.xml" <<'XML'
<?xml version="1.0" encoding="UTF-8"?>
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
XML
    chmod 0644 "$OV/primary_audio_policy_configuration.xml"
    if mount --bind "$OV/primary_audio_policy_configuration.xml" /new/vendor/etc/primary_audio_policy_configuration.xml; then
        log "Installed ThinkPad X13s primary_audio_policy_configuration.xml (48kHz stereo ALSA, no stub mmap/offload)"
    fi
fi

# 8b-2b. Overlay vendor/etc/audio_effects_config.xml to enable Android WebRTC preprocessing
#        (automatic_gain_control_v2 + noise_suppression, plus AEC on voice_communication)
#        for built-in DMIC capture while leaving unprocessed sources untouched.
if [ -f /new/vendor/etc/audio_effects_config.xml ]; then
    awk '
        BEGIN { in_pre = 0; replaced = 0 }
        /^    <preprocess>/ && !replaced {
            print "    <preprocess>"
            print "        <stream type=\"voice_communication\">"
            print "            <apply effect=\"acoustic_echo_canceler\"/>"
            print "            <apply effect=\"noise_suppression\"/>"
            print "            <apply effect=\"automatic_gain_control_v2\"/>"
            print "        </stream>"
            print "        <stream type=\"mic\">"
            print "            <apply effect=\"noise_suppression\"/>"
            print "            <apply effect=\"automatic_gain_control_v2\"/>"
            print "        </stream>"
            print "        <stream type=\"voice_recognition\">"
            print "            <apply effect=\"noise_suppression\"/>"
            print "            <apply effect=\"automatic_gain_control_v2\"/>"
            print "        </stream>"
            print "        <stream type=\"camcorder\">"
            print "            <apply effect=\"noise_suppression\"/>"
            print "            <apply effect=\"automatic_gain_control_v2\"/>"
            print "        </stream>"
            print "    </preprocess>"
            in_pre = 1
            replaced = 1
            next
        }
        in_pre && /^    <\/preprocess>/ { in_pre = 0; next }
        !in_pre { print }
    ' /new/vendor/etc/audio_effects_config.xml > "$OV/audio_effects_config.xml"
    if [ -s "$OV/audio_effects_config.xml" ]; then
        chmod 0644 "$OV/audio_effects_config.xml"
        if mount --bind "$OV/audio_effects_config.xml" /new/vendor/etc/audio_effects_config.xml; then
            log "Installed ThinkPad X13s audio_effects_config.xml (AGCv2 + NS + AEC preprocessing)"
        fi
    fi
fi

# 8b-3. Overlay vendor/etc/default_volume_tables.xml with laptop-tuned ThinkPad X13s speaker curve:
#       Stock AOSP phone speaker curve puts 50% at -22.75 dB and 20% at -40 dB, which combined
#       with sc8280xp's safe -3 dB WSA digital cap makes the lower half of the slider nearly
#       inaudible. This curve keeps 0% true mute and 100% strictly at 0 dB (zero digital boost,
#       100% inside upstream kernel speaker safety limits) while making 1%..100% evenly audible.
if [ -f /new/vendor/etc/default_volume_tables.xml ]; then
    cat > "$OV/default_volume_tables.xml" <<'XML'
<?xml version="1.0" encoding="UTF-8"?>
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
        <!-- Laptop-tuned speaker curve: 0% mute, 1% softly audible (-34 dB), 50% comfortable (-11 dB), 100% 0 dB -->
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
XML
    chmod 0644 "$OV/default_volume_tables.xml"
    if mount --bind "$OV/default_volume_tables.xml" /new/vendor/etc/default_volume_tables.xml; then
        log "Installed ThinkPad X13s safe laptop default_volume_tables.xml"
    fi
fi

# 8c. Clean system_ext VINTF manifest (remove disabled Trusty VM HAL declarations so
#     keystore2 and servicemanager exclusively use our vendor software KeyMint/Gatekeeper)
#     and stub absent Trusty Secretkeeper VINTF declaration.
if [ -f /new/system_ext/etc/vintf/manifest.xml ]; then
    cat > "$OV/system_ext_manifest.xml" <<'XML'
<manifest version="9.0" type="framework">
    <hal format="hidl" max-level="8">
        <name>android.hidl.manager</name>
        <transport>hwbinder</transport>
        <fqname>@1.2::IServiceManager/default</fqname>
    </hal>
    <hal format="hidl" max-level="8">
        <name>android.hidl.token</name>
        <transport>hwbinder</transport>
        <fqname>@1.0::ITokenManager/default</fqname>
    </hal>
</manifest>
XML
    chmod 0644 "$OV/system_ext_manifest.xml"
    if mount --bind "$OV/system_ext_manifest.xml" /new/system_ext/etc/vintf/manifest.xml; then
        log "Installed clean system_ext VINTF manifest (Trusty VM HALs hidden)"
    fi
fi
if [ -d /new/vendor/etc/vintf/manifest ]; then
    mkdir -p /tmp/vmanifest
    cp -a /new/vendor/etc/vintf/manifest/. /tmp/vmanifest/
    if [ -f /tmp/vmanifest/android.hardware.security.secretkeeper.trusty.xml ]; then
        cp -f "$OV/empty_device_manifest.xml" /tmp/vmanifest/android.hardware.security.secretkeeper.trusty.xml
        chmod 0644 /tmp/vmanifest/android.hardware.security.secretkeeper.trusty.xml
    fi
    if [ -x /lib/x13s/android.hardware.biometrics.fingerprint-service.x13s ]; then
        cat > /tmp/vmanifest/android.hardware.biometrics.fingerprint.x13s.xml <<'XML'
<manifest version="9.0" type="device">
    <hal format="aidl">
        <name>android.hardware.biometrics.fingerprint</name>
        <version>5</version>
        <fqname>IFingerprint/default</fqname>
    </hal>
</manifest>
XML
        chmod 0644 /tmp/vmanifest/android.hardware.biometrics.fingerprint.x13s.xml
    fi
    if [ -x /lib/x13s/android.hardware.biometrics.face-service.x13s ]; then
        cat > /tmp/vmanifest/android.hardware.biometrics.face.x13s.xml <<'XML'
<manifest version="9.0" type="device">
    <hal format="aidl">
        <name>android.hardware.biometrics.face</name>
        <version>4</version>
        <fqname>IFace/default</fqname>
    </hal>
</manifest>
XML
        chmod 0644 /tmp/vmanifest/android.hardware.biometrics.face.x13s.xml
    fi
    if mount -t tmpfs -o mode=0755 tmpfs /new/vendor/etc/vintf/manifest && \
       cp -a /tmp/vmanifest/. /new/vendor/etc/vintf/manifest/; then
        log "Installed /vendor/etc/vintf/manifest overlay (secretkeeper stubbed, X13s Fingerprint V5 + Face V4 registered)"
    else
        umount /new/vendor/etc/vintf/manifest 2>/dev/null || true
        if [ -f /new/vendor/etc/vintf/manifest/android.hardware.security.secretkeeper.trusty.xml ]; then
            mount --bind "$OV/empty_device_manifest.xml" /new/vendor/etc/vintf/manifest/android.hardware.security.secretkeeper.trusty.xml 2>/dev/null || true
        fi
    fi
    rm -rf /tmp/vmanifest
fi

# 8c-2. Stage ThinkPad X13s Synaptics Prometheus Fingerprint AIDL V5 HAL and expose
#       android.hardware.fingerprint.xml under /vendor/etc/permissions so Settings & BiometricService
#       enable fingerprint enrollment and lockscreen unlock.
FP_HAL_OK=0
FP_HAL_IN_VENDOR=0
if [ -x /lib/x13s/android.hardware.biometrics.fingerprint-service.x13s ]; then
    FP_HAL_OK=1
    if [ -f /new/vendor/bin/hw/android.hardware.biometrics.fingerprint-service.x13s ]; then
        FP_HAL_IN_VENDOR=1
        if ! cmp -s /lib/x13s/android.hardware.biometrics.fingerprint-service.x13s /new/vendor/bin/hw/android.hardware.biometrics.fingerprint-service.x13s 2>/dev/null; then
            cp -f /lib/x13s/android.hardware.biometrics.fingerprint-service.x13s "$OV/android.hardware.biometrics.fingerprint-service.x13s"
            chmod 0755 "$OV/android.hardware.biometrics.fingerprint-service.x13s"
            mount --bind "$OV/android.hardware.biometrics.fingerprint-service.x13s" /new/vendor/bin/hw/android.hardware.biometrics.fingerprint-service.x13s && \
                log "Bound updated X13s Fingerprint HAL -> /vendor/bin/hw/android.hardware.biometrics.fingerprint-service.x13s"
        fi
    else
        cp -f /lib/x13s/android.hardware.biometrics.fingerprint-service.x13s "$OV/android.hardware.biometrics.fingerprint-service.x13s"
        chmod 0755 "$OV/android.hardware.biometrics.fingerprint-service.x13s"
    fi
fi

# 8c-2b. Stage ThinkPad X13s Windows Hello IR Face Unlock AIDL V4 HAL (Class 2 / WEAK)
#        Expose under /vendor/bin/hw via overlayfs when not yet baked into vendor_a so
#        Android's linkerconfig runs it in the [vendor] namespace (required for GraphicBufferMapper
#        / ANativeWindow live IR preview), and expose a /vendor/lib64/libonnxruntime.so mountpoint
#        so post_boot.sh can bind-mount Fast-ESP libonnxruntime.so inside [vendor] permitted paths.
FACE_HAL_OK=0
FACE_HAL_IN_VENDOR=0
FACE_HAL_BIN="/dev/.gbos-overlay/android.hardware.biometrics.face-service.x13s"
if [ -x /lib/x13s/android.hardware.biometrics.face-service.x13s ]; then
    FACE_HAL_OK=1
    if [ -f /new/vendor/bin/hw/android.hardware.biometrics.face-service.x13s ]; then
        FACE_HAL_IN_VENDOR=1
        FACE_HAL_BIN="/vendor/bin/hw/android.hardware.biometrics.face-service.x13s"
        if ! cmp -s /lib/x13s/android.hardware.biometrics.face-service.x13s /new/vendor/bin/hw/android.hardware.biometrics.face-service.x13s 2>/dev/null; then
            cp -f /lib/x13s/android.hardware.biometrics.face-service.x13s "$OV/android.hardware.biometrics.face-service.x13s"
            chmod 0755 "$OV/android.hardware.biometrics.face-service.x13s"
            mount --bind "$OV/android.hardware.biometrics.face-service.x13s" /new/vendor/bin/hw/android.hardware.biometrics.face-service.x13s && \
                log "Bound updated X13s Face HAL -> /vendor/bin/hw/android.hardware.biometrics.face-service.x13s"
        fi
    else
        cp -f /lib/x13s/android.hardware.biometrics.face-service.x13s "$OV/android.hardware.biometrics.face-service.x13s"
        chmod 0755 "$OV/android.hardware.biometrics.face-service.x13s"
        mkdir -p -m 0755 "$OV/vbin_hw_extra" /tmp/vbin_hw_orig
        cp -f /lib/x13s/android.hardware.biometrics.face-service.x13s "$OV/vbin_hw_extra/android.hardware.biometrics.face-service.x13s"
        chmod 0755 "$OV/vbin_hw_extra/android.hardware.biometrics.face-service.x13s"
        if mount --bind /new/vendor/bin/hw /tmp/vbin_hw_orig 2>/dev/null && \
           mount -t overlay overlay -o "ro,lowerdir=$OV/vbin_hw_extra:/tmp/vbin_hw_orig" /new/vendor/bin/hw 2>/dev/null; then
            FACE_HAL_BIN="/vendor/bin/hw/android.hardware.biometrics.face-service.x13s"
            log "Exposed X13s Face HAL -> /vendor/bin/hw/android.hardware.biometrics.face-service.x13s via overlayfs"
        else
            umount /tmp/vbin_hw_orig 2>/dev/null || true
        fi
    fi
    if [ ! -f /new/vendor/lib64/libonnxruntime.so ] && [ -d /new/vendor/lib64 ]; then
        mkdir -p -m 0755 "$OV/vlib64_extra"
        : > "$OV/vlib64_extra/libonnxruntime.so"
        chmod 0644 "$OV/vlib64_extra/libonnxruntime.so"
    fi
fi

# 8c-2c. Stage Qualcomm Hexagon NPU (CDSP / HTP V68) mainline FastRPC userspace
#        and QNN V68 /vendor/lib64 + /vendor/dsp/cdsp mountpoints.
NPU_FASTRPC_OK=0
if [ -f /lib/x13s/npu/libcdsprpc.so ] && [ -x /lib/x13s/npu/cdsprpcd ] && [ -d /new/vendor/lib64 ]; then
    NPU_FASTRPC_OK=1
    mkdir -p -m 0755 "$OV/npu" "$OV/vlib64_extra"
    cp -f /lib/x13s/npu/cdsprpcd "$OV/npu/cdsprpcd"
    chmod 0755 "$OV/npu/cdsprpcd"
    if [ -x /lib/x13s/npu/fastrpc-healthcheck ]; then
        cp -f /lib/x13s/npu/fastrpc-healthcheck "$OV/npu/fastrpc-healthcheck"
        chmod 0755 "$OV/npu/fastrpc-healthcheck"
    fi
    cp -f /lib/x13s/npu/libcdsprpc.so "$OV/vlib64_extra/libcdsprpc.so"
    chmod 0644 "$OV/vlib64_extra/libcdsprpc.so"
    if [ -f /lib/x13s/npu/libcdsp_default_listener.so ]; then
        cp -f /lib/x13s/npu/libcdsp_default_listener.so "$OV/vlib64_extra/libcdsp_default_listener.so"
        chmod 0644 "$OV/vlib64_extra/libcdsp_default_listener.so"
    fi
    # Expose mountpoints for QNN HTP V68 libraries (populated from ESP /npu -> /data/x13s-overlay/npu in post_boot.sh)
    for qlib in libQnnHtpV68Stub.so libQnnHtpV68Skel.so libQnnHtpV68.so; do
        if [ ! -f "/new/vendor/lib64/$qlib" ]; then
            : > "$OV/vlib64_extra/$qlib"
            chmod 0644 "$OV/vlib64_extra/$qlib"
        fi
    done
    if [ -f /new/vendor/bin/cdsprpcd ]; then
        mount --bind "$OV/npu/cdsprpcd" /new/vendor/bin/cdsprpcd && \
            log "Bound mainline FastRPC cdsprpcd -> /vendor/bin/cdsprpcd"
    fi
    # Expose /vendor/dsp/cdsp for Hexagon v68 skels and optional FastRPC shells
    if [ -d /new/vendor/dsp ]; then
        mkdir -p -m 0755 "$OV/vdsp_extra/cdsp" /tmp/vdsp_orig
        for dlib in libQnnHtpV68Skel.so libQnnHtpV68.so; do
            : > "$OV/vdsp_extra/cdsp/$dlib"
            chmod 0644 "$OV/vdsp_extra/cdsp/$dlib"
        done
        for shf in fastrpc_shell_3 fastrpc_shell_unsigned_3 libc++.so.1 libc++abi.so.1; do
            if [ -f "/esp/npu/$shf" ]; then
                cp -f "/esp/npu/$shf" "$OV/vdsp_extra/cdsp/$shf"
                chmod 0644 "$OV/vdsp_extra/cdsp/$shf"
                log "Staged CDSP asset /esp/npu/$shf -> /vendor/dsp/cdsp/$shf"
            else
                : > "$OV/vdsp_extra/cdsp/$shf"
                chmod 0644 "$OV/vdsp_extra/cdsp/$shf"
            fi
        done
        if mount --bind /new/vendor/dsp /tmp/vdsp_orig 2>/dev/null && \
           mount -t overlay overlay -o "ro,lowerdir=$OV/vdsp_extra:/tmp/vdsp_orig" /new/vendor/dsp 2>/dev/null; then
            log "Exposed /vendor/dsp/cdsp via overlayfs for Hexagon NPU V68"
        else
            umount /tmp/vdsp_orig 2>/dev/null || true
        fi
    fi
fi

# Mount unified /new/vendor/lib64 overlayfs once if Face HAL or Hexagon NPU added entries
if [ -d "$OV/vlib64_extra" ] && [ -d /new/vendor/lib64 ]; then
    mkdir -p -m 0755 /tmp/vlib64_orig
    if mount --bind /new/vendor/lib64 /tmp/vlib64_orig 2>/dev/null && \
       mount -t overlay overlay -o "ro,lowerdir=$OV/vlib64_extra:/tmp/vlib64_orig" /new/vendor/lib64 2>/dev/null; then
        log "Mounted unified /vendor/lib64 overlayfs ($(ls "$OV/vlib64_extra" | tr '\n' ' '))"
    else
        umount /tmp/vlib64_orig 2>/dev/null || true
    fi
fi

# 8c-3. Stage ThinkPad X13s OV5675 qcom-camss -> x13s_vcam Soft-ISP daemon
CAM_ISP_OK=0
CAM_ISP_IN_VENDOR=0
if [ -x /lib/x13s/x13s_cam_isp ]; then
    CAM_ISP_OK=1
    if [ -f /new/vendor/bin/x13s_cam_isp ]; then
        CAM_ISP_IN_VENDOR=1
        if ! cmp -s /lib/x13s/x13s_cam_isp /new/vendor/bin/x13s_cam_isp 2>/dev/null; then
            cp -f /lib/x13s/x13s_cam_isp "$OV/x13s_cam_isp"
            chmod 0755 "$OV/x13s_cam_isp"
            mount --bind "$OV/x13s_cam_isp" /new/vendor/bin/x13s_cam_isp && \
                log "Bound updated X13s OV5675 Soft-ISP daemon -> /vendor/bin/x13s_cam_isp"
        fi
    else
        cp -f /lib/x13s/x13s_cam_isp "$OV/x13s_cam_isp"
        chmod 0755 "$OV/x13s_cam_isp"
    fi
fi

# 8c-3b. Stage On-Device Updater daemon (gbos_updaterd), worker script, open-source
#        license notices, and overlay latest GbosUpdater.apk onto /vendor/app so both
#        fresh installs and Fast ESP updates always have the latest updater system app.
UPDATERD_OK=0
if [ -x /lib/x13s/gbos_updaterd ] && [ -f /lib/x13s/gbos_updater_build.sh ]; then
    cp -f /lib/x13s/gbos_updaterd "$OV/gbos_updaterd"
    cp -f /lib/x13s/gbos_updater_build.sh "$OV/gbos_updater_build.sh"
    chmod 0755 "$OV/gbos_updaterd" "$OV/gbos_updater_build.sh"
    UPDATERD_OK=1
    if [ -d /lib/x13s/LICENSES ]; then
        mkdir -p -m 0755 "$OV/LICENSES"
        cp -a /lib/x13s/LICENSES/. "$OV/LICENSES/" 2>/dev/null || true
    fi
    log "Staged on-device updater daemon & build worker in $OV"
fi
if [ -f /lib/x13s/GbosUpdater.apk ] && [ -d /new/vendor/app ]; then
    if [ ! -f /new/vendor/app/GbosUpdater/GbosUpdater.apk ] || \
       ! cmp -s /lib/x13s/GbosUpdater.apk /new/vendor/app/GbosUpdater/GbosUpdater.apk 2>/dev/null; then
        mkdir -p -m 0755 "$OV/vapp_extra/GbosUpdater" /tmp/vapp_orig
        cp -f /lib/x13s/GbosUpdater.apk "$OV/vapp_extra/GbosUpdater/GbosUpdater.apk"
        chmod 0644 "$OV/vapp_extra/GbosUpdater/GbosUpdater.apk"
        if mount --bind /new/vendor/app /tmp/vapp_orig 2>/dev/null && \
           mount -t overlay overlay -o "ro,lowerdir=$OV/vapp_extra:/tmp/vapp_orig" /new/vendor/app 2>/dev/null; then
            log "Exposed latest GbosUpdater.apk -> /vendor/app/GbosUpdater/GbosUpdater.apk via overlayfs"
        else
            umount /tmp/vapp_orig 2>/dev/null || true
            log "WARN: Failed overlaying GbosUpdater.apk onto /vendor/app"
        fi
    fi
fi

# 8c-4. Ensure /vendor/etc/permissions declares fingerprint & external V4L2 camera features,
#       and strip quartz's android.hardware.camera.front feature (our V4L2 External Camera HAL
#       reports LENS_FACING_EXTERNAL, so advertising camera.front breaks CameraX CameraValidator).
if [ -d /new/vendor/etc/permissions ]; then
    NEED_VPERMS=0
    [ "$FP_HAL_OK" = 1 ] && [ ! -f /new/vendor/etc/permissions/android.hardware.fingerprint.xml ] && NEED_VPERMS=1
    [ "$FACE_HAL_OK" = 1 ] && [ ! -f /new/vendor/etc/permissions/android.hardware.biometrics.face.xml ] && NEED_VPERMS=1
    [ ! -f /new/vendor/etc/permissions/android.hardware.camera.external.xml ] && NEED_VPERMS=1
    if [ -f /new/vendor/etc/permissions/features.xml ] && \
       grep -q 'android\.hardware\.camera\.front' /new/vendor/etc/permissions/features.xml 2>/dev/null; then
        NEED_VPERMS=1
    fi
    if [ "$NEED_VPERMS" = 1 ]; then
        mkdir -p /tmp/vperms
        cp -a /new/vendor/etc/permissions/. /tmp/vperms/
        if [ -f /tmp/vperms/features.xml ]; then
            sed -i '/android\.hardware\.camera\.front/d' /tmp/vperms/features.xml
        fi
        if [ "$FP_HAL_OK" = 1 ]; then
            cat > /tmp/vperms/android.hardware.fingerprint.xml <<'XML'
<?xml version="1.0" encoding="utf-8"?>
<permissions>
    <feature name="android.hardware.fingerprint" />
</permissions>
XML
            chmod 0644 /tmp/vperms/android.hardware.fingerprint.xml
        fi
        if [ "$FACE_HAL_OK" = 1 ]; then
            cat > /tmp/vperms/android.hardware.biometrics.face.xml <<'XML'
<?xml version="1.0" encoding="utf-8"?>
<permissions>
    <feature name="android.hardware.biometrics.face" />
</permissions>
XML
            chmod 0644 /tmp/vperms/android.hardware.biometrics.face.xml
        fi
        cat > /tmp/vperms/android.hardware.camera.external.xml <<'XML'
<?xml version="1.0" encoding="utf-8"?>
<permissions>
    <feature name="android.hardware.camera.external" />
</permissions>
XML
        chmod 0644 /tmp/vperms/android.hardware.camera.external.xml
        if mount -t tmpfs -o mode=0755 tmpfs /new/vendor/etc/permissions && \
           cp -a /tmp/vperms/. /new/vendor/etc/permissions/; then
            log "Installed /vendor/etc/permissions overlay (+fingerprint=$FP_HAL_OK, +face=$FACE_HAL_OK, +camera.external=1, -camera.front)"
        else
            umount /new/vendor/etc/permissions 2>/dev/null || true
            log "WARN: Failed to overlay /vendor/etc/permissions"
        fi
        rm -rf /tmp/vperms
    fi
fi

# 8d. Bind-mount ThinkPad X13s msm-patched libminigbm_gralloc.so and Mesa Turnip GPU driver:
#     - libminigbm_gralloc.x13s_msm.so maps backend_komeda's linear dumb-buffer allocator to
#       "msm" and opens /dev/dri/renderD128 (via kernel DRM_RENDER_ALLOW) so drm_hwcomposer
#       keeps exclusive DRM Master on /dev/dri/card0.
#     - vulkan.freedreno.so (Mesa Turnip compiled for Android ARM64 / mainline msm DRM)
#       accelerates SurfaceFlinger, SystemUI, Launcher, and apps on the Adreno 690 GPU!
#       Pass gbos.swrender=1 (or choose Software GPU fallback in systemd-boot) to use SwiftShader.
if [ -f /lib/x13s/libminigbm_gralloc.x13s_msm.so ] && [ -f /new/vendor/lib64/libminigbm_gralloc.so ]; then
    cp -f /lib/x13s/libminigbm_gralloc.x13s_msm.so "$OV/libminigbm_gralloc.so"
    chmod 0644 "$OV/libminigbm_gralloc.so"
    if mount --bind "$OV/libminigbm_gralloc.so" /new/vendor/lib64/libminigbm_gralloc.so; then
        log "Bound msm-patched libminigbm_gralloc.so -> /vendor/lib64/libminigbm_gralloc.so"
    fi
fi

GPU_MODE=swiftshader
if ! has_arg "gbos.swrender=1" && ! has_arg "gbos.nomsm=1" && \
   [ -f /lib/x13s/vulkan.freedreno.so ] && [ -f /new/vendor/lib64/hw/vulkan.pastel.so ]; then
    cp -f /lib/x13s/vulkan.freedreno.so "$OV/vulkan.freedreno.so"
    chmod 0644 "$OV/vulkan.freedreno.so"
    if mount --bind "$OV/vulkan.freedreno.so" /new/vendor/lib64/hw/vulkan.pastel.so; then
        GPU_MODE=turnip
        log "Adreno 690 hardware GPU enabled: bound Mesa Turnip -> /vendor/lib64/hw/vulkan.pastel.so"
    fi
fi
log "Active Vulkan GPU backend: $GPU_MODE"

# 8d-1. Bind-mount mainline-compatible AOSP Wi-Fi HAL (generic nl80211 for ath11k_pci)
#       and ThinkPad X13s Linux HCI_CHANNEL_USER <-> AOSP IBluetoothHci/default bridge!
if [ -f /lib/x13s/libwifi-hal.so ] && [ -f /new/vendor/lib64/libwifi-hal.so ]; then
    cp -f /lib/x13s/libwifi-hal.so "$OV/libwifi-hal.so"
    chmod 0644 "$OV/libwifi-hal.so"
    if mount --bind "$OV/libwifi-hal.so" /new/vendor/lib64/libwifi-hal.so; then
        log "Bound generic AOSP libwifi-hal.so -> /vendor/lib64/libwifi-hal.so (ath11k nl80211)"
    fi
fi
if [ -f /lib/x13s/android.hardware.wifi-service ] && [ -f /new/vendor/bin/hw/android.hardware.wifi-service ]; then
    cp -f /lib/x13s/android.hardware.wifi-service "$OV/android.hardware.wifi-service"
    chmod 0755 "$OV/android.hardware.wifi-service"
    if mount --bind "$OV/android.hardware.wifi-service" /new/vendor/bin/hw/android.hardware.wifi-service; then
        log "Bound generic AOSP android.hardware.wifi-service -> /vendor/bin/hw/android.hardware.wifi-service"
    fi
    if [ -f /new/vendor/etc/init/android.hardware.wifi-service.rc ]; then
        cat > "$OV/android.hardware.wifi-service.rc" <<'RC'
service vendor.wifi_hal_legacy /vendor/bin/hw/android.hardware.wifi-service
    interface aidl android.hardware.wifi.IWifi/default
    class hal
    capabilities NET_ADMIN NET_RAW SYS_MODULE
    user wifi
    group wifi gps
    seclabel u:r:hal_wifi_default:s0
RC
        chmod 0644 "$OV/android.hardware.wifi-service.rc"
        mount --bind "$OV/android.hardware.wifi-service.rc" /new/vendor/etc/init/android.hardware.wifi-service.rc 2>/dev/null || true
    fi
fi
if [ -f /lib/x13s/x13s_bt_hci_bridge ] && [ -f /lib/x13s/android.hardware.bluetooth-service.cuttlefish ] && \
   [ -f /new/vendor/bin/hw/android.hardware.bluetooth@aidl-service-qti ]; then
    cp -f /lib/x13s/android.hardware.bluetooth-service.cuttlefish "$OV/bluetooth-service-cf"
    chmod 0755 "$OV/bluetooth-service-cf"
    cp -f /lib/x13s/x13s_bt_hci_bridge "$OV/x13s_bt_hci_bridge"
    chmod 0755 "$OV/x13s_bt_hci_bridge"
    if mount --bind "$OV/x13s_bt_hci_bridge" /new/vendor/bin/hw/android.hardware.bluetooth@aidl-service-qti; then
        log "Bound X13s Linux hci0 BT bridge -> /vendor/bin/hw/android.hardware.bluetooth@aidl-service-qti"
    fi
    if [ -f /new/vendor/etc/init/android.hardware.bluetooth@aidl-service-qti.rc ]; then
        cat > "$OV/android.hardware.bluetooth@aidl-service-qti.rc" <<'RC'
service vendor.bluetooth-aidl-qti /vendor/bin/hw/android.hardware.bluetooth@aidl-service-qti
    interface aidl android.hardware.bluetooth.IBluetoothHci/default
    class hal
    capabilities BLOCK_SUSPEND NET_ADMIN SYS_NICE
    user bluetooth
    group bluetooth system wakelock oem_2901 net_raw oem_2912
    seclabel u:r:hal_bluetooth_default:s0
    task_profiles HighPerformance
RC
        chmod 0644 "$OV/android.hardware.bluetooth@aidl-service-qti.rc"
        mount --bind "$OV/android.hardware.bluetooth@aidl-service-qti.rc" /new/vendor/etc/init/android.hardware.bluetooth@aidl-service-qti.rc 2>/dev/null || true
    fi
fi

# Boost CPU cores to performance governor during boot to avoid SystemUI/launcher ANRs
for _g in /sys/devices/system/cpu/cpu*/cpufreq/scaling_governor; do
    [ -w "$_g" ] && echo performance > "$_g" 2>/dev/null || true
done

# 8d-2. Expose ThinkPad X13s Qualcomm Protection Domain JSON maps (*.jsn) at
#       /vendor/firmware_mnt/image so /vendor/bin/pd-mapper serves tms/servreg (qcom-battmgr
#       battery telemetry) and avs/audio (ADSP audio).
if [ -d /new/vendor/firmware_mnt ] && [ -d /lib/firmware/qcom/sc8280xp/LENOVO/21BX ]; then
    if mount -t tmpfs -o mode=0755 tmpfs /new/vendor/firmware_mnt; then
        mkdir -p -m 0755 /new/vendor/firmware_mnt/image
        cp -f /lib/firmware/qcom/sc8280xp/LENOVO/21BX/*.jsn /new/vendor/firmware_mnt/image/ 2>/dev/null || true
        chmod 0644 /new/vendor/firmware_mnt/image/*.jsn 2>/dev/null || true
        log "Populated /vendor/firmware_mnt/image for pd-mapper: $(ls /new/vendor/firmware_mnt/image | tr '\n' ' ')"
    fi
fi

# 8d-3. Expose AudioReach topology at /vendor/firmware/qcom/sc8280xp/SC8280XP-LENOVO-X13S-tplg.bin
#       so snd-sc8280xp / qcom-apm finds it after switch_root (firmware_class.path=/vendor/firmware).
if [ -d /new/vendor/firmware/qcom/sc8280xp ] && \
   [ ! -f /new/vendor/firmware/qcom/sc8280xp/SC8280XP-LENOVO-X13S-tplg.bin ] && \
   [ -f /lib/firmware/qcom/sc8280xp/SC8280XP-LENOVO-X13S-tplg.bin ]; then
    mkdir -p /tmp/vfw_sc8280xp
    if mount --bind /new/vendor/firmware/qcom/sc8280xp /tmp/vfw_sc8280xp && \
       mount -t tmpfs -o mode=0755 tmpfs /new/vendor/firmware/qcom/sc8280xp; then
        if [ -d /tmp/vfw_sc8280xp/LENOVO ]; then
            mkdir -p /new/vendor/firmware/qcom/sc8280xp/LENOVO
            mount --bind /tmp/vfw_sc8280xp/LENOVO /new/vendor/firmware/qcom/sc8280xp/LENOVO 2>/dev/null || true
        fi
        cp -f /lib/firmware/qcom/sc8280xp/SC8280XP-LENOVO-X13S-tplg.bin /new/vendor/firmware/qcom/sc8280xp/
        chmod 0644 /new/vendor/firmware/qcom/sc8280xp/SC8280XP-LENOVO-X13S-tplg.bin
        log "Staged AudioReach topology -> /vendor/firmware/qcom/sc8280xp/SC8280XP-LENOVO-X13S-tplg.bin"
    fi
fi

# 8e. Patch product/etc/build.prop so keystore2 uses our software KeyMint instead of
#     requiring Trusty RKP-only hardware attestation
if [ -f /new/product/etc/build.prop ]; then
    sed \
        -e 's/^remote_provisioning\.tee\.rkp_only=.*/remote_provisioning.tee.rkp_only=0/' \
        -e 's/^remote_provisioning\.strongbox\.rkp_only=.*/remote_provisioning.strongbox.rkp_only=0/' \
        /new/product/etc/build.prop > "$OV/product_build.prop"
    chmod 0644 "$OV/product_build.prop"
    if mount --bind "$OV/product_build.prop" /new/product/etc/build.prop; then
        log "Patched product/etc/build.prop (remote_provisioning.*.rkp_only=0)"
    fi
fi

# 8e-2. Overlay vendor/build.prop for ANGLE/SkiaGL over Mesa Turnip (Adreno 690) or SwiftShader:
#     Both Turnip and SwiftShader expose queueCount=1 per Vulkan queue family, so direct HWUI
#     Vulkan (ro.hwui.use_vulkan=true) aborts UI apps with queueCount < kRequestedQueueCount.
#     Routing HWUI & RenderEngine through SkiaGL/ANGLE -> Vulkan accelerates all rendering on
#     Adreno 690 (Turnip) while staying compatible with SwiftShader fallback, and enables msm_dpu's
#     dedicated hardware cursor/overlay plane so mouse movement never triggers full-frame redraws.
SKIP_SETUP=1
if has_arg "gbos.setupwizard=1"; then
    SKIP_SETUP=0
fi

TU_DEBUG_VAL="$(get_arg gbos.tu_debug "")"
if [ -z "$TU_DEBUG_VAL" ] && has_arg "gbos.noubwc=1"; then
    TU_DEBUG_VAL="noubwc"
fi

ENABLE_BLUR=0
if [ "$GPU_MODE" = "turnip" ] && ! has_arg "gbos.noblur=1"; then
    ENABLE_BLUR=1
fi
DISABLE_BLURS=$((1 - ENABLE_BLUR))

if [ -f /new/vendor/build.prop ]; then
    DROP_RE='^ro\.boot\.hypervisor\.protected_vm\.supported=|^ro\.hwui\.use_vulkan=|^debug\.egl\.hw=|^debug\.sf\.hw=|^debug\.renderengine\.backend=|^debug\.renderengine\.graphite=|^debug\.renderengine\.graphite_desktop_optin=|^debug\.renderengine\.vulkan=|^ro\.surface_flinger\.default_composition_pixel_format=|^ro\.surface_flinger\.supports_background_blur=|^persist\.sys\.sf\.disable_blurs=|^ro\.launcher\.blur\.appLaunch=|^ro\.vendor\.hwc\.use_overlay_planes=|^vendor\.hwc\.drm\.use_overlay_planes=|^vendor\.hwc\.drm\.scale_with_gpu=|^vendor\.hwc\.drm\.enable_color_pipeline=|^ro\.hwui\.render_ahead=|^ro\.surface_flinger\.max_frame_buffer_acquired_buffers=|^debug\.sf\.enable_gl_backpressure=|^debug\.sf\.rounded_corner_opaque_optimization=|^ro\.surface_flinger\.has_wide_color_display=|^ro\.surface_flinger\.has_HDR_display=|^ro\.vendor\.lights\.backlight\.enabled=|^log\.tag\.drmhwc=|^persist\.log\.tag\.drmhwc=|^log\.tag\.touchpad-inhibitor=|^ro\.setupwizard\.mode=|^ro\.gbos\.gpu_mode=|^debug\.mesa\.tu\.debug=|^aaudio\.mmap_policy=|^aaudio\.mmap_exclusive_policy=|^vendor\.audio\.offload\.track\.enable=|^audio\.offload\.disable=|^ro\.hardware\.audio\.tinyalsa\.period_count=|^ro\.hardware\.audio\.tinyalsa\.period_size_multiplier='
    {
        grep -v -E "$DROP_RE" /new/vendor/build.prop
        echo ""
        echo "# --- ThinkPad X13s Stage-0 runtime overrides ($GPU_MODE) ---"
        echo "ro.gbos.gpu_mode=$GPU_MODE"
        # Audio: route all streams through ALSA StreamPrimary (never silent MMAP/offload stubs)
        # and configure tinyalsa period_count=14 (4096/14 = 292 -> q6apm 480-frame 10ms period,
        # 6720-frame / 140ms ring with 54.7ms headroom above 4096-frame HAL bursts) to eliminate
        # capture overrun silence gaps and playback timestamp drift on sc8280xp AudioReach.
        echo "aaudio.mmap_policy=1"
        echo "aaudio.mmap_exclusive_policy=1"
        echo "vendor.audio.offload.track.enable=false"
        echo "audio.offload.disable=true"
        echo "ro.hardware.audio.tinyalsa.period_count=14"
        echo "ro.hardware.audio.tinyalsa.period_size_multiplier=1"
        # Enable native display brightness control via /sys/class/backlight/backlight/
        echo "ro.vendor.lights.backlight.enabled=true"
        if [ "$GPU_MODE" = "turnip" ]; then
            echo "debug.egl.hw=1"
            echo "debug.sf.hw=1"
            if [ -n "$TU_DEBUG_VAL" ]; then
                echo "debug.mesa.tu.debug=$TU_DEBUG_VAL"
            fi
        else
            echo "debug.egl.hw=0"
            echo "debug.sf.hw=0"
        fi
        echo "ro.hwui.use_vulkan=false"
        echo "debug.renderengine.backend=skiaglthreaded"
        echo "debug.renderengine.graphite=false"
        echo "debug.renderengine.graphite_desktop_optin=false"
        echo "debug.renderengine.vulkan=false"
        echo "ro.surface_flinger.default_composition_pixel_format=2"
        if [ "$ENABLE_BLUR" = 1 ]; then
            echo "ro.surface_flinger.supports_background_blur=1"
            echo "persist.sys.sf.disable_blurs=0"
        else
            echo "ro.surface_flinger.supports_background_blur=0"
            echo "persist.sys.sf.disable_blurs=1"
            echo "ro.launcher.blur.appLaunch=0"
        fi
        # Enable msm_dpu hardware cursor plane (prevents full-screen software cursor redraws)
        echo "ro.vendor.hwc.use_overlay_planes=true"
        echo "vendor.hwc.drm.use_overlay_planes=0"
        echo "vendor.hwc.drm.scale_with_gpu=1"
        echo "vendor.hwc.drm.enable_color_pipeline=false"
        echo "ro.hwui.render_ahead=0"
        echo "ro.surface_flinger.max_frame_buffer_acquired_buffers=2"
        echo "debug.sf.enable_gl_backpressure=0"
        echo "debug.sf.rounded_corner_opaque_optimization=true"
        echo "ro.surface_flinger.has_wide_color_display=false"
        echo "ro.surface_flinger.has_HDR_display=false"
        echo "log.tag.drmhwc=ERROR"
        echo "persist.log.tag.drmhwc=ERROR"
        echo "log.tag.touchpad-inhibitor=ERROR"
        if [ "$SKIP_SETUP" = 1 ]; then
            echo "ro.setupwizard.mode=DISABLED"
        fi
    } > "$OV/vendor_build.prop"
    chmod 0644 "$OV/vendor_build.prop"
    if mount --bind "$OV/vendor_build.prop" /new/vendor/build.prop; then
        log "Patched vendor/build.prop (gpu=$GPU_MODE, blur=$ENABLE_BLUR, hw_cursor=true, skiaglthreaded, skip_setup=$SKIP_SETUP)"
    fi
fi

# 8e-3. Block quartz OTA payload hosts so Play Services / SetupWizard cannot loop on HP OTAs
if [ -f /new/system/etc/hosts ]; then
    {
        cat /new/system/etc/hosts
        for _h in ota.googlezip.net ota-cache1.googlezip.net ota-cache2.googlezip.net ota-cache3.googlezip.net; do
            echo "0.0.0.0 $_h"
            echo ":: $_h"
        done
    } > "$OV/hosts"
    chmod 0644 "$OV/hosts"
    mount --bind "$OV/hosts" /new/system/etc/hosts 2>/dev/null || true
fi

# 8e-4. Skip SetupWizard by default (boots directly to Googlebook OS Desktop; pass
#       gbos.setupwizard=1 on kernel cmdline to run Google's initial setup wizard instead)
if [ "$SKIP_SETUP" = 1 ]; then
    mkdir -p -m 0755 "$OV/empty_suw"
    for suw_dir in /new/product/priv-app/*SetupWizard* /new/system_ext/priv-app/*SetupWizard* /new/product/priv-app/*setupwizard* /new/system_ext/priv-app/*setupwizard*; do
        if [ -d "$suw_dir" ]; then
            mount --bind "$OV/empty_suw" "$suw_dir" 2>/dev/null && log "Masked SetupWizard dir: $suw_dir"
        fi
    done
fi

# 8f. Disable absent Trusty VM / QSPM / ChromeOS / crashing vendor services in system_ext and vendor
for rc in \
    /new/system_ext/etc/init/desktop-trusty_security_vm_launcher.rc \
    /new/system_ext/etc/init/android.hardware.security.keymint-service.desktop_trusty_system_vm.rc \
    /new/system_ext/etc/init/rpmb_dev.desktop.system.rc \
    /new/system_ext/etc/init/qspmsvc.rc \
    /new/vendor/etc/init/android.hardware.security.secretkeeper.trusty.desktop.rc \
    /new/vendor/etc/init/trusty_vm_cid.rc \
    /new/vendor/etc/init/hal_desktop_charge_control_qcom.rc \
    /new/vendor/etc/init/suspend_notification_service.rc \
    /new/vendor/etc/init/suspend_diagnostics.rc \
    /new/vendor/etc/init/vboot.rc \
    /new/vendor/etc/init/vpd.rc \
    /new/vendor/etc/init/vendor.qti.adsprpc-guestos-service.rc \
    /new/vendor/etc/init/vendor.qti.audio-adsprpc-service.rc \
    /new/vendor/etc/init/*sscrpcd*.rc; do
    [ -f "$rc" ] && mount --bind "$OV/empty.rc" "$rc" 2>/dev/null || true
done
if [ "$NPU_FASTRPC_OK" = 1 ]; then
    if [ -f /new/vendor/etc/init/vendor.qti.cdsprpc-service.rc ]; then
        cat > "$OV/vendor.qti.cdsprpc-service.rc" <<'RC'
service vendor.cdsprpcd /vendor/bin/cdsprpcd
    class main
    user root
    group root system
    seclabel u:r:shell:s0

on property:vendor.fastrpc.disable.cdsprpcd.daemon=1
    stop vendor.cdsprpcd
RC
        chmod 0644 "$OV/vendor.qti.cdsprpc-service.rc"
        mount --bind "$OV/vendor.qti.cdsprpc-service.rc" /new/vendor/etc/init/vendor.qti.cdsprpc-service.rc 2>/dev/null || true
    fi
else
    for rc in /new/vendor/etc/init/*cdsprpc*.rc; do
        [ -f "$rc" ] && mount --bind "$OV/empty.rc" "$rc" 2>/dev/null || true
    done
fi

# 8f-2. Overlay vendor/etc/thermal_info_config.json mapping sc8280xp's real hardware
#       tsens thermal zones (cpu0/cpu4/gpu/skin-temp) so android.hardware.thermal-service.desktop
#       reports genuine ThinkPad X13s temperatures instead of failing on empty Sensors:[].
if [ -f /new/vendor/etc/thermal_info_config.json ]; then
    cat > "$OV/thermal_info_config.json" <<'JSON'
{
    "version": "1.0.0",
    "comment": "ThinkPad X13s (sc8280xp) thermal configuration for Googlebook OS",
    "Sensors": [
        {
            "Name": "cpu0-thermal",
            "Type": "UNKNOWN",
            "Multiplier": 0.001
        },
        {
            "Name": "cpu4-thermal",
            "Type": "UNKNOWN",
            "Multiplier": 0.001
        },
        {
            "Name": "gpu-thermal",
            "Type": "GPU",
            "Multiplier": 0.001,
            "HotThreshold":  ["NaN", 75, 82, 88, 94, 100, 108],
            "HotHysteresis": [    0,  3,  3,  3,  3,   4,   4],
            "PollingDelay": 5000,
            "PassiveDelay": 1000
        },
        {
            "Name": "mem-thermal",
            "Type": "SKIN",
            "Multiplier": 0.001,
            "HotThreshold":  ["NaN", 70, 76, 82, 88, 95, 102],
            "HotHysteresis": [    0,  3,  3,  3,  3,  4,   4],
            "PollingDelay": 5000,
            "PassiveDelay": 1000
        },
        {
            "Name": "VIRTUAL-CPU",
            "Type": "CPU",
            "VirtualSensor": true,
            "Formula": "MAXIMUM",
            "Combination": ["cpu0-thermal", "cpu4-thermal"],
            "Coefficient": [1, 1],
            "Multiplier": 0.001,
            "HotThreshold":  ["NaN", 75, 82, 88, 94, 100, 108],
            "HotHysteresis": [    0,  3,  3,  3,  3,   4,   4],
            "PollingDelay": 5000,
            "PassiveDelay": 1000
        }
    ]
}
JSON
    chmod 0644 "$OV/thermal_info_config.json"
    if mount --bind "$OV/thermal_info_config.json" /new/vendor/etc/thermal_info_config.json; then
        log "Installed ThinkPad X13s thermal_info_config.json (sc8280xp tsens CPU/GPU/SKIN)"
    fi
fi

# Remove legacy duplicate x13s_pd_mapper from older vendor init.x13s.rc if present
if [ -f /new/vendor/etc/init/init.x13s.rc ] && grep -q 'start x13s_pd_mapper' /new/vendor/etc/init/init.x13s.rc 2>/dev/null; then
    sed -e '/start x13s_pd_mapper/d' /new/vendor/etc/init/init.x13s.rc > "$OV/init.x13s.rc"
    chmod 0644 "$OV/init.x13s.rc"
    mount --bind "$OV/init.x13s.rc" /new/vendor/etc/init/init.x13s.rc 2>/dev/null || true
fi

# 8g. Firmware flasher lockdown (belt-and-suspenders: make BIOS/SPI flash binaries non-executable)
for bin in flashrom futility vpd fwtool elogtool fwupdmgr fwupd-binder fwupd_blocking_update fw-updater-wrapper; do
    [ -f "/new/vendor/bin/$bin" ] && mount --bind /dev/null "/new/vendor/bin/$bin" 2>/dev/null || true
done

# 8h. Expose GBOS_ESP inside Android at /postinstall and overlay /system/etc/init
POSTINSTALL_OK=0
if [ "$ESP_MOUNTED" = 1 ] && [ -d /new/postinstall ]; then
    if mount --bind /esp /new/postinstall 2>/dev/null; then
        POSTINSTALL_OK=1
        log "Bound GBOS_ESP -> /new/postinstall for Android logcat capture"
    fi
fi

mkdir -p /tmp/sysinit
cp -a /new/system/etc/init/. /tmp/sysinit/
for bad_rc in gscd.rc gscutil.rc gscutil-executor.rc timberslide.rc check_tpm_clear.rc udsattestation.rc mmd.rc pinweaver_storaged.rc; do
    rm -f "/tmp/sysinit/$bad_rc"
done

# Helper scripts under $OV (survive switch_root at /dev/.gbos-overlay/*)
cat > "$OV/post_boot.sh" <<SH
#!/system/bin/sh
# 0. Tune VM writeback and USB flash queue for 16 GB RAM + USB-backed /data & EROFS.
#    Prevents background flush-8:0 writeback from exhausting blk-mq tags and stalling
#    foreground Chrome/WebView/app page faults on /product (fixes 81% iowait ANRs).
echo 0    > /proc/sys/vm/dirty_background_bytes 2>/dev/null || true
echo 0    > /proc/sys/vm/dirty_bytes            2>/dev/null || true
echo 10   > /proc/sys/vm/dirty_background_ratio 2>/dev/null || true
echo 25   > /proc/sys/vm/dirty_ratio            2>/dev/null || true
echo 500  > /proc/sys/vm/dirty_writeback_centisecs 2>/dev/null || true
echo 1500 > /proc/sys/vm/dirty_expire_centisecs 2>/dev/null || true
echo 25   > /proc/sys/vm/vfs_cache_pressure     2>/dev/null || true
echo 10   > /proc/sys/vm/swappiness             2>/dev/null || true

Q="/sys/block/$SUPER_DISK/queue"
if [ -d "\$Q" ]; then
    case "$SUPER_DISK" in
        nvme*)
            echo none > "\$Q/scheduler"     2>/dev/null || true
            echo 512  > "\$Q/read_ahead_kb" 2>/dev/null || true
            ;;
        *)
            echo mq-deadline > "\$Q/scheduler"             2>/dev/null || true
            echo 50          > "\$Q/iosched/read_expire"   2>/dev/null || true
            echo 10000       > "\$Q/iosched/write_expire"  2>/dev/null || true
            echo 16          > "\$Q/iosched/writes_starved" 2>/dev/null || true
            echo 1           > "\$Q/iosched/front_merges"  2>/dev/null || true
            echo 2000        > "\$Q/wbt_lat_usec"          2>/dev/null || true
            echo 1024        > "\$Q/read_ahead_kb"         2>/dev/null || true
            ;;
    esac
fi
for lq in /sys/block/loop*/queue/read_ahead_kb; do
    [ -w "\$lq" ] && echo 512 > "\$lq" 2>/dev/null || true
done

# 0b. Ensure camera V4L2/Media nodes and privacy LED are accessible to cameraserver & x13s_cam_isp
chmod 0666 /dev/video* /dev/media* /dev/v4l-subdev* /dev/x13s_vcam_feed 2>/dev/null || true
chmod 0666 /sys/class/leds/white:camera-indicator/brightness 2>/dev/null || true
chmod 0666 /sys/class/leds/ir:flash-*/brightness /sys/class/leds/ir:flash-*/flash_strobe /sys/class/leds/ir:flash-*/flash_brightness /sys/class/leds/ir:flash-*/flash_timeout 2>/dev/null || true

# 0c. Sync Fast-ESP Face Unlock ML assets (/data/local/tmp/x13s-face-ml -> /data/x13s-overlay/face)
#     and bind-mount libonnxruntime.so onto /vendor/lib64/libonnxruntime.so so the [vendor]
#     linker namespace can dlopen it cleanly.
if [ -d /data/local/tmp/x13s-face-ml ]; then
    mkdir -p /data/x13s-overlay/face
    for _f in libonnxruntime.so face_detection_yunet_2023mar.onnx face_recognition_sface_2021dec.onnx; do
        if [ -f "/data/local/tmp/x13s-face-ml/\$_f" ] && [ ! -s "/data/x13s-overlay/face/\$_f" ]; then
            cp -f "/data/local/tmp/x13s-face-ml/\$_f" "/data/x13s-overlay/face/\$_f"
            chmod 0644 "/data/x13s-overlay/face/\$_f"
        fi
    done
fi
if [ -s /data/x13s-overlay/face/libonnxruntime.so ] && [ -f /vendor/lib64/libonnxruntime.so ] && [ ! -s /vendor/lib64/libonnxruntime.so ]; then
    mount --bind /data/x13s-overlay/face/libonnxruntime.so /vendor/lib64/libonnxruntime.so 2>/dev/null || true
fi

# 0d. Qualcomm Hexagon NPU (CDSP / HTP V68): ensure /dev/fastrpc-cdsp* permissions,
#     map SC8280XP soc_id (449) -> SM8350 (415, identical Hexagon v68 / HTP V68 ISA)
#     so Android libQnnHtp.so recognizes the NPU, sync QNN HTP V68 runtime from ESP
#     (/postinstall/npu -> /data/x13s-overlay/npu), and bind-mount onto /vendor/lib64/ & /vendor/dsp/cdsp/.
chmod 0666 /dev/fastrpc-cdsp /dev/fastrpc-cdsp-secure 2>/dev/null || true
if [ -r /sys/devices/soc0/soc_id ] && [ "\$(cat /sys/devices/soc0/soc_id 2>/dev/null)" = "449" ]; then
    printf '415\n' > /dev/.gbos-overlay/soc_id_v68
    chmod 0444 /dev/.gbos-overlay/soc_id_v68
    mount --bind /dev/.gbos-overlay/soc_id_v68 /sys/devices/soc0/soc_id 2>/dev/null || true
fi
if [ -d /postinstall/npu ]; then
    mkdir -p /data/x13s-overlay/npu
    if [ -f /postinstall/npu/qnn-v68.tar.gz ]; then
        _tar_stamp="\$(stat -c '%s' /postinstall/npu/qnn-v68.tar.gz 2>/dev/null || echo 0)"
        _cur_stamp="\$(cat /data/x13s-overlay/npu/.qnn-v68.stamp 2>/dev/null || true)"
        if [ "\$_tar_stamp" != "\$_cur_stamp" ] || [ ! -s /data/x13s-overlay/npu/libQnnHtpV68Stub.so ]; then
            if tar -xzf /postinstall/npu/qnn-v68.tar.gz -C /data/x13s-overlay/npu 2>/dev/null || \
               /postinstall/busybox tar -xzf /postinstall/npu/qnn-v68.tar.gz -C /data/x13s-overlay/npu 2>/dev/null; then
                chmod 0644 /data/x13s-overlay/npu/libQnn*.so 2>/dev/null || true
                chmod 0755 /data/x13s-overlay/npu/qnn-net-run 2>/dev/null || true
                chcon u:object_r:vendor_file:s0 /data/x13s-overlay/npu/libQnn*.so /data/x13s-overlay/npu/qnn-net-run 2>/dev/null || true
                echo "\$_tar_stamp" > /data/x13s-overlay/npu/.qnn-v68.stamp
            fi
        fi
    fi
    for _nf in fastrpc_shell_3 fastrpc_shell_unsigned_3 libc++.so.1 libc++abi.so.1; do
        if [ -f "/postinstall/npu/\$_nf" ]; then
            _src_sz="\$(stat -c '%s' "/postinstall/npu/\$_nf" 2>/dev/null || echo 0)"
            _dst_sz="\$(stat -c '%s' "/data/x13s-overlay/npu/\$_nf" 2>/dev/null || echo 0)"
            if [ "\$_src_sz" != "\$_dst_sz" ] || [ ! -s "/data/x13s-overlay/npu/\$_nf" ]; then
                cp -f "/postinstall/npu/\$_nf" "/data/x13s-overlay/npu/\$_nf"
                chmod 0644 "/data/x13s-overlay/npu/\$_nf"
                chcon u:object_r:vendor_file:s0 "/data/x13s-overlay/npu/\$_nf" 2>/dev/null || true
            fi
        fi
    done
fi
for _ql in libQnnHtp.so libQnnHtpPrepare.so libQnnSystem.so \
           libQnnHtpV68Stub.so libQnnHtpV68Skel.so libQnnHtpV68.so; do
    if [ -s "/data/x13s-overlay/npu/\$_ql" ] && [ -e "/vendor/lib64/\$_ql" ]; then
        mount --bind "/data/x13s-overlay/npu/\$_ql" "/vendor/lib64/\$_ql" 2>/dev/null || true
    fi
done
for _dl in libQnnHtpV68Skel.so libQnnHtpV68.so fastrpc_shell_3 fastrpc_shell_unsigned_3 libc++.so.1 libc++abi.so.1; do
    if [ -s "/data/x13s-overlay/npu/\$_dl" ] && [ -e "/vendor/dsp/cdsp/\$_dl" ] && [ ! -s "/vendor/dsp/cdsp/\$_dl" ]; then
        mount --bind "/data/x13s-overlay/npu/\$_dl" "/vendor/dsp/cdsp/\$_dl" 2>/dev/null || true
    fi
done

# 1. Wait for pd-mapper + qcom-battmgr-bat to come online, then restart healthd so Android
#    discovers /sys/class/power_supply/qcom-battmgr-bat/capacity immediately.
i=0
while [ "\$i" -lt 25 ]; do
    if [ -r /sys/class/power_supply/qcom-battmgr-bat/capacity ] && cat /sys/class/power_supply/qcom-battmgr-bat/capacity >/dev/null 2>&1; then
        setprop ctl.restart vendor.health-default
        break
    fi
    sleep 1
    i=\$((i + 1))
done

# 2. Configure 4 GiB LZ4 ZRAM swap if not already active (helps keep SystemUI/apps snappy)
if [ -e /sys/block/zram0/disksize ] && ! grep -q zram0 /proc/swaps 2>/dev/null; then
    echo lz4 > /sys/block/zram0/comp_algorithm 2>/dev/null || true
    echo 4294967296 > /sys/block/zram0/disksize 2>/dev/null || true
    mkswap /dev/block/zram0 >/dev/null 2>&1 && swapon /dev/block/zram0 >/dev/null 2>&1 || true
fi

# 3. On Turnip hardware GPU, return CPU governor to schedutil after boot completes;
#    on SwiftShader software fallback, keep performance governor to prevent ANRs.
if [ "$GPU_MODE" = "turnip" ]; then
    sleep 15
    for g in /sys/devices/system/cpu/cpu*/cpufreq/scaling_governor; do
        echo schedutil > "\$g" 2>/dev/null || true
    done
fi
SH
chmod 0755 "$OV/post_boot.sh"

# Dedicated oneshot audio init service (never shares cgroup with post_boot.sh so init never SIGKILLs it
# before snd-sc8280xp finishes probing card 0!).
cat > "$OV/audio_init.sh" <<'SH'
#!/system/bin/sh
ALOG=/dev/.gbos-overlay/audio-init.log
: > "$ALOG"
alog() {
    echo "$*" >> "$ALOG"
}
tm() {
    local out rc
    out="$(/system/bin/tinymix -D 0 "$@" 2>&1)"
    rc=$?
    if [ "$rc" -ne 0 ]; then
        alog "FAIL(rc=$rc): tinymix -D 0 $* -> $out"
    else
        alog "OK: tinymix -D 0 $*"
    fi
}

alog "=== ThinkPad X13s AudioReach mixer init start ==="
j=0
while [ "$j" -lt 60 ]; do
    if [ -r /proc/asound/card0/id ] && [ -c /dev/snd/controlC0 ] && [ -c /dev/snd/pcmC0D0p ] && [ -c /dev/snd/pcmC0D3c ]; then
        break
    fi
    sleep 1
    j=$((j + 1))
done

if [ ! -r /proc/asound/card0/id ] || [ ! -c /dev/snd/controlC0 ]; then
    alog "ERROR: ALSA card0 did not appear after ${j}s"
    echo "<3>[gbos-x13s-audio] ERROR: ALSA card0 did not appear after ${j}s" > /dev/kmsg 2>/dev/null || true
    exit 1
fi

alog "card0 ready after ${j}s: $(cat /proc/asound/card0/id 2>/dev/null)"
# Alias /dev/snd/pcmC0D0c -> pcmC0D3c (MultiMedia4 Capture = Internal VA DMICs):
# Cuttlefish's AIDL Audio HAL (ApmXmlConverter) unconditionally rewrites Built-In Mic's
# address to "bottom", causing StreamPrimary to open ALSA (card=0, dev=0, PCM_IN) ->
# /dev/snd/pcmC0D0c. Since sc8280xp MultiMedia1 (dev 0) is playback-only (pcmC0D0p),
# creating pcmC0D0c with pcmC0D3c's exact char device major:minor routes Built-In Mic
# natively to the internal VA stereo DMIC array with zero playback conflict!
if [ ! -e /dev/snd/pcmC0D0c ] && [ -r /sys/class/sound/pcmC0D3c/dev ]; then
    _c3dev="$(cat /sys/class/sound/pcmC0D3c/dev 2>/dev/null)"
    if [ -n "$_c3dev" ]; then
        mknod -m 0666 /dev/snd/pcmC0D0c c "${_c3dev%:*}" "${_c3dev#*:}" 2>/dev/null || true
        chown system:audio /dev/snd/pcmC0D0c 2>/dev/null || true
        restorecon /dev/snd/pcmC0D0c 2>/dev/null || true
        alog "Aliased /dev/snd/pcmC0D0c -> pcmC0D3c ($_c3dev) for Built-In Mic (VA DMICs)"
    fi
fi
chmod 0666 /dev/snd/* 2>/dev/null || true

if [ ! -x /system/bin/tinymix ]; then
    alog "ERROR: /system/bin/tinymix not executable"
    echo "<3>[gbos-x13s-audio] ERROR: /system/bin/tinymix missing" > /dev/kmsg 2>/dev/null || true
    exit 1
fi

# 1. AudioReach DSP frontend <-> backend routing:
#    CRITICAL: Each AudioReach backend (WSA_CODEC_DMA_RX_0, RX_CODEC_DMA_RX_0) stores only a
#    single scalar src_mod_inst_id in topology.c! Enabling both MultiMedia1 AND MultiMedia2 on
#    WSA_CODEC_DMA_RX_0 causes MultiMedia2 to OVERWRITE and DISCONNECT MultiMedia1 (hw:0,0),
#    which silences Android Speaker output! Map strictly 1:1:
#      hw:0,0 (MultiMedia1 Playback) -> WSA_CODEC_DMA_RX_0 (Internal WSA8835 stereo speakers)
#      hw:0,1 (MultiMedia2 Playback) -> RX_CODEC_DMA_RX_0  (3.5mm WCD9385 headphones)
#      hw:0,2 (MultiMedia3 Capture)  <- TX_CODEC_DMA_TX_3  (3.5mm WCD9385 headset mic)
#      hw:0,3 (MultiMedia4 Capture)  <- VA_CODEC_DMA_TX_0  (Internal VA stereo DMICs)
tm "WSA_CODEC_DMA_RX_0 Audio Mixer MultiMedia2" 0
tm "WSA_CODEC_DMA_RX_0 Audio Mixer MultiMedia1" 1
tm "RX_CODEC_DMA_RX_0 Audio Mixer MultiMedia1" 0
tm "RX_CODEC_DMA_RX_0 Audio Mixer MultiMedia2" 1
tm "MultiMedia3 Mixer VA_CODEC_DMA_TX_0" 0
tm "MultiMedia3 Mixer TX_CODEC_DMA_TX_3" 1
tm "MultiMedia4 Mixer TX_CODEC_DMA_TX_3" 0
tm "MultiMedia4 Mixer VA_CODEC_DMA_TX_0" 1

# 2. LPASS WSA Macro + WSA8835 dual smart speaker amps (strictly inside sc8280xp.c kernel
#    speaker safety limits: WSA_RX{0,1} Digital Volume = 81 (-3 dB), Spkr{Left,Right} PA
#    Volume = 17 (0.0 dB exact safe kernel cap, +3 dB over PA=12), with WSA_Softclip0/1 enabled).
tm "WSA RX0 MUX" "AIF1_PB"
tm "WSA RX1 MUX" "AIF1_PB"
tm "WSA_RX0 INP0" "RX0"
tm "WSA_RX1 INP0" "RX1"
tm "WSA_COMP1 Switch" 0
tm "WSA_COMP2 Switch" 0
tm "WSA_Softclip0 Enable" 1
tm "WSA_Softclip1 Enable" 1
tm "WSA_RX0 Digital Mute" 0
tm "WSA_RX1 Digital Mute" 0
tm "WSA_RX0 Digital Volume" 81
tm "WSA_RX1 Digital Volume" 81
tm "SpkrLeft COMP Switch" 1
tm "SpkrLeft BOOST Switch" 1
tm "SpkrLeft DAC Switch" 1
tm "SpkrLeft VISENSE Switch" 0
tm "SpkrLeft WSA MODE" "Speaker"
tm "SpkrLeft PA Volume" 17
tm "SpkrRight COMP Switch" 1
tm "SpkrRight BOOST Switch" 1
tm "SpkrRight DAC Switch" 1
tm "SpkrRight VISENSE Switch" 0
tm "SpkrRight WSA MODE" "Speaker"
tm "SpkrRight PA Volume" 17

# 3. LPASS RX Macro + WCD9385 3.5mm headphones (hw:0,1; CLS_AB_LOHIFI per upstream X13s UCM2)
tm "RX_RX0 Digital Volume" 84
tm "RX_RX1 Digital Volume" 84
tm "RX_COMP1 Switch" 0
tm "RX_COMP2 Switch" 0
tm "RX_HPH PWR Mode" "LOHIFI"
tm "RX_MACRO RX0 MUX" "AIF1_PB"
tm "RX_MACRO RX1 MUX" "AIF1_PB"
tm "RX INT0_1 MIX1 INP0" "RX0"
tm "RX INT1_1 MIX1 INP0" "RX1"
tm "RX INT0 DEM MUX" "CLSH_DSM_OUT"
tm "RX INT1 DEM MUX" "CLSH_DSM_OUT"
tm "HPHL_RDAC Switch" 1
tm "HPHR_RDAC Switch" 1
tm "HPHL Switch" 1
tm "HPHR Switch" 1
tm "HPHL_COMP Switch" 0
tm "HPHR_COMP Switch" 0
tm "CLSH Switch" 1
tm "LO Switch" 1
tm "RX HPH Mode" "CLS_AB_LOHIFI"
tm "HPHL Volume" 2
tm "HPHR Volume" 2

# 4. Internal VA Macro stereo DMICs (hw:0,3 -> aliased to pcmC0D0c for Android Built-In Mic)
tm "VA DEC0 MUX" "VA_DMIC"
tm "VA DMIC MUX0" "DMIC0"
tm "VA_DEC0 MODE" "ADC_HIGH_PERF"
tm "VA_AIF1_CAP Mixer DEC0" 1
tm "VA_DEC0 Volume" 96
tm "VA DEC1 MUX" "VA_DMIC"
tm "VA DMIC MUX1" "DMIC1"
tm "VA_DEC1 MODE" "ADC_HIGH_PERF"
tm "VA_AIF1_CAP Mixer DEC1" 1
tm "VA_DEC1 Volume" 96

# 5. LPASS TX Macro + WCD9385 3.5mm headset mic (hw:0,2 -> Wired Headset Mic CARD_0_DEV_2)
#    Duplicate mono AMIC2/ADC1 across DEC0 + DEC1 so 2-channel q6apm capture has balanced L+R audio.
tm "TX DEC0 MUX" "SWR_MIC"
tm "TX SMIC MUX0" "ADC1"
tm "TX_AIF1_CAP Mixer DEC0" 1
tm "TX_DEC0 Volume" 110
tm "TX DEC1 MUX" "SWR_MIC"
tm "TX SMIC MUX1" "ADC1"
tm "TX_AIF1_CAP Mixer DEC1" 1
tm "TX_DEC1 Volume" 110
tm "ADC2_MIXER Switch" 1
tm "HDR12 MUX" "NO_HDR12"
tm "ADC2 MUX" "INP2"
tm "ADC2 Switch" 1
tm "TX1 MODE" "ADC_NORMAL"
tm "ADC2 Volume" 10

alog "=== Mixer verification readback ==="
/system/bin/tinymix -D 0 2>&1 | grep -iE 'WSA_CODEC_DMA|RX_CODEC_DMA|MultiMedia[1-4]|WSA_RX[01] Digital|WSA RX[01] MUX|WSA_Softclip|Spkr(Left|Right) (PA|DAC|BOOST|COMP|WSA)|VA_DEC[01]|VA_AIF1_CAP|TX_DEC[01]|TX_AIF1_CAP' >> "$ALOG" 2>&1 || true

FAIL_CNT="$(grep -c '^FAIL(' "$ALOG" 2>/dev/null)" || FAIL_CNT=0
alog "=== ThinkPad X13s AudioReach mixer init done (failures=$FAIL_CNT) ==="
echo "<6>[gbos-x13s-audio] Mixer init complete after ${j}s (failures=${FAIL_CNT})" > /dev/kmsg 2>/dev/null || true
SH
chmod 0755 "$OV/audio_init.sh"

cat > "$OV/skip_setup.sh" <<SH
#!/system/bin/sh
sleep 2
settings put --user 0 secure user_setup_complete 1 2>/dev/null
settings put --user 10 secure user_setup_complete 1 2>/dev/null
settings put secure user_setup_complete 1 2>/dev/null
settings put global device_provisioned 1 2>/dev/null
settings put global setup_wizard_has_run 1 2>/dev/null
settings put global force_resizable_activities 1 2>/dev/null
settings put global enable_freeform_support 1 2>/dev/null
settings put global ota_disable_automatic_update 1 2>/dev/null
settings put global auto_system_update 0 2>/dev/null
if [ "$GPU_MODE" != "turnip" ]; then
    settings put global window_animation_scale 0 2>/dev/null
    settings put global transition_animation_scale 0 2>/dev/null
    settings put global animator_duration_scale 0 2>/dev/null
else
    settings put global window_animation_scale 0.5 2>/dev/null
    settings put global transition_animation_scale 0.5 2>/dev/null
    settings put global animator_duration_scale 0.5 2>/dev/null
fi
am start --user 10 -a android.intent.action.MAIN -c android.intent.category.HOME 2>/dev/null
am start -n com.google.android.apps.nexuslauncher/.NexusLauncherActivity -a android.intent.action.MAIN -c android.intent.category.HOME 2>/dev/null
SH
chmod 0755 "$OV/skip_setup.sh"

cat > "$OV/diag.sh" <<SH
#!/system/bin/sh
OUT=/postinstall/gbos-logs/boot-$BOOT_NUM
for t in 25 60 100; do
    sleep "\$t"
    {
        date
        echo "=== getenforce / gpu_mode / page_size / wakelocks / backlight ==="
        getenforce 2>&1
        getprop ro.gbos.gpu_mode
        getconf PAGESIZE 2>/dev/null || grep -m1 '^KernelPageSize:' /proc/self/smaps 2>/dev/null || true
        ls -l /sys/power/wake_lock /sys/class/backlight/backlight/brightness 2>&1 || true
        echo "backlight: \$(cat /sys/class/backlight/backlight/brightness 2>/dev/null)/\$(cat /sys/class/backlight/backlight/max_brightness 2>/dev/null)"
        echo "=== thermal zones ==="
        ls -la /dev/thermal/tz-by-name 2>&1 | head -n 25 || true
        timeout 5 dumpsys thermalservice 2>&1 | head -n 35 || true
        echo "=== storage / io pressure / usb queue ==="
        df -h /data /postinstall 2>&1 || true
        cat /proc/pressure/io 2>&1 || true
        for f in /sys/block/$SUPER_DISK/queue/scheduler /sys/block/$SUPER_DISK/queue/read_ahead_kb /sys/block/$SUPER_DISK/queue/wbt_lat_usec /sys/block/$SUPER_DISK/queue/iosched/read_expire /sys/block/$SUPER_DISK/queue/iosched/writes_starved; do
            [ -r "\$f" ] && echo "\$f: \$(cat "\$f" 2>/dev/null)"
        done
        echo "=== battery / power_supply ==="
        for f in /sys/class/power_supply/qcom-battmgr-bat/status /sys/class/power_supply/qcom-battmgr-bat/capacity /sys/class/power_supply/qcom-battmgr-bat/health /sys/class/power_supply/qcom-battmgr-bat/voltage_now /sys/class/power_supply/qcom-battmgr-bat/current_now /sys/class/power_supply/qcom-battmgr-bat/power_now /sys/class/power_supply/qcom-battmgr-bat/temp /sys/class/power_supply/qcom-battmgr-ac/online /sys/class/power_supply/qcom-battmgr-usb/online; do
            [ -r "\$f" ] && echo "\$f: \$(cat "\$f" 2>&1)"
        done
        echo "=== dumpsys battery ==="
        timeout 5 dumpsys battery 2>&1
        echo "=== cpufreq ==="
        for p in /sys/devices/system/cpu/cpufreq/policy*; do
            [ -d "\$p" ] && echo "\${p##*/}: gov=\$(cat "\$p/scaling_governor" 2>/dev/null) cur=\$(cat "\$p/scaling_cur_freq" 2>/dev/null) max=\$(cat "\$p/scaling_max_freq" 2>/dev/null)"
        done
        echo "=== gpu devfreq & sync_state ==="
        for f in /sys/class/devfreq/3d00000.gpu/governor /sys/class/devfreq/3d00000.gpu/cur_freq /sys/class/devfreq/3d00000.gpu/min_freq /sys/class/devfreq/3d00000.gpu/max_freq; do
            [ -r "\$f" ] && echo "\${f##*/}: \$(cat "\$f" 2>/dev/null)"
        done
        for s in /sys/bus/platform/devices/18200000.rsc:power-controller/state_synced /sys/bus/platform/devices/interconnect-*/state_synced; do
            [ -r "\$s" ] && echo "\$(basename "\$(dirname "\$s")")/state_synced: \$(cat "\$s" 2>/dev/null)"
        done
        echo "=== audio cards / pcm / mixer ==="
        cat /proc/asound/cards 2>&1 || true
        cat /proc/asound/pcm 2>&1 || true
        ls -la /dev/snd 2>&1 || true
        [ -r /dev/.gbos-overlay/audio-init.log ] && cat /dev/.gbos-overlay/audio-init.log 2>&1 || true
        echo "=== dumpsys media.audio_flinger ==="
        timeout 5 dumpsys media.audio_flinger 2>&1 | head -n 90 || true
        echo "=== dumpsys audio ==="
        timeout 5 dumpsys audio 2>&1 | head -n 60 || true
        echo "=== net / bluetooth / rfkill ==="
        ls -la /sys/class/net /sys/class/bluetooth 2>&1 || true
        ip -brief link 2>&1 || true
        for rf in /sys/class/rfkill/rfkill*; do
            [ -d "\$rf" ] || continue
            echo "\${rf##*/}: name=\$(cat "\$rf/name" 2>/dev/null) type=\$(cat "\$rf/type" 2>/dev/null) soft=\$(cat "\$rf/soft" 2>/dev/null) hard=\$(cat "\$rf/hard" 2>/dev/null)"
        done
        echo "=== dumpsys wifi ==="
        timeout 5 dumpsys wifi 2>&1 | head -n 45
        echo "=== dumpsys bluetooth_manager ==="
        timeout 5 dumpsys bluetooth_manager 2>&1 | head -n 45
        echo "=== usb devices / fingerprint / camera ==="
        for u in /sys/bus/usb/devices/*; do
            [ -r "\$u/idVendor" ] || continue
            echo "  \${u##*/}: \$(cat "\$u/idVendor" 2>/dev/null):\$(cat "\$u/idProduct" 2>/dev/null) bus=\$(cat "\$u/busnum" 2>/dev/null) dev=\$(cat "\$u/devnum" 2>/dev/null) mfg='\$(cat "\$u/manufacturer" 2>/dev/null)' prod='\$(cat "\$u/product" 2>/dev/null)'"
        done
        ls -la /dev/bus/usb/*/* 2>&1 || true
        ls -la /sys/class/video4linux/ /dev/video* /dev/media* /dev/v4l-subdev* /dev/x13s_vcam_feed 2>&1 || true
        [ -r /dev/.gbos-overlay/cam-isp.log ] && cat /dev/.gbos-overlay/cam-isp.log 2>&1 || true
        timeout 5 dumpsys media.camera 2>&1 | head -n 80 || true
        timeout 5 service check android.hardware.biometrics.fingerprint.IFingerprint/default 2>&1 || true
        timeout 5 dumpsys fingerprint 2>&1 | head -n 60 || true
        timeout 5 service check android.hardware.biometrics.face.IFace/default 2>&1 || true
        timeout 5 dumpsys face 2>&1 | head -n 60 || true
        timeout 5 dumpsys biometric 2>&1 | head -n 60 || true
        echo "=== Hexagon NPU / FastRPC / QNN V68 ==="
        ls -la /dev/fastrpc* /sys/devices/soc0/soc_id /vendor/dsp/cdsp/ /vendor/lib64/libQnnHtp* /vendor/lib64/libcdsprpc.so 2>&1 || true
        echo "soc_id=\$(cat /sys/devices/soc0/soc_id 2>/dev/null || echo missing) ro.soc.model=\$(getprop ro.soc.model 2>/dev/null) cdsprpcd=\$(getprop init.svc.vendor.cdsprpcd 2>/dev/null)"
        if [ -x /dev/.gbos-overlay/npu/fastrpc-healthcheck ]; then
            LD_LIBRARY_PATH=/vendor/lib64 timeout 5 /dev/.gbos-overlay/npu/fastrpc-healthcheck 2>&1 || true
        fi
        echo "=== gpu/audio/camera dmesg tail ==="
        dmesg 2>/dev/null | grep -iE 'adreno|gmu|hfi|gdsc|msm|rpmhpd|sync_state|snd-sc8280xp|audioreach|camcc|camss|ov5675|ov9734|qcom-flash|pm8350c_flash|pm8008|x13s_vcam|uvcvideo|fastrpc|cdsp' | tail -n 80 || true
        for dc in /sys/devices/virtual/devcoredump/devcd*/data; do
            [ -r "\$dc" ] || continue
            cp "\$dc" "\$OUT/gpu-devcoredump-\$t.txt" 2>/dev/null || true
            echo 1 > "\$dc" 2>/dev/null || true
            echo "Captured GPU devcoredump -> \$OUT/gpu-devcoredump-\$t.txt"
        done
        echo "=== /sys/fs/bpf ==="
        ls -la /sys/fs/bpf /sys/fs/bpf/memevents 2>&1
        echo "=== boot/gfx props ==="
        getprop | grep -iE 'boot|sf|hwc|vulkan|egl|hwui|renderengine|surface|blur|gralloc|apex|bpf|setupwizard|gbos'
        echo "=== ps ==="
        ps -A
        echo "=== SurfaceFlinger ==="
        timeout 5 dumpsys SurfaceFlinger 2>&1 | head -n 140
        echo "=== window displays ==="
        timeout 5 dumpsys window displays 2>&1 | head -n 120
    } > "\$OUT/diag-\$t.txt" 2>&1
    # Flush RAM-buffered kmsg & logcat snapshots to ESP in a single burst (avoids continuous
    # per-second VFAT writes during app startup; no global sync to avoid stalling /data!)
    [ -f /dev/.gbos-overlay/kmsg.log ] && cp -f /dev/.gbos-overlay/kmsg.log "\$OUT/kmsg.log" 2>/dev/null || true
    for lf in /dev/.gbos-overlay/logcat-boot.txt*; do
        [ -f "\$lf" ] && cp -f "\$lf" "\$OUT/\$(basename "\$lf")" 2>/dev/null || true
    done
done
SH
chmod 0755 "$OV/diag.sh"

cat > /tmp/sysinit/gbos_x13s_boot.rc <<RC
# Auto-generated by ThinkPad X13s Stage-0 init (boot-$BOOT_NUM, gpu=$GPU_MODE)
on early-init
    # Avoid losing early Android init / netbpfload / SurfaceFlinger kmsg diagnostics
    write /proc/sys/kernel/printk_devkmsg on
    # Mainline 6.12 has no /dev/ashmem; use standard Linux memfd in libcutils
    setprop sys.use_memfd true
    setprop remote_provisioning.tee.rkp_only 0
    setprop remote_provisioning.strongbox.rkp_only 0
    setprop vendor.all.modules.ready 1
    setprop wifi.interface wlan0
    setprop wlan.driver.status ok
    # Direct drm_hwcomposer to ThinkPad X13s msm_dpu primary card
    setprop vendor.hwc.drm.device /dev/dri/card0
    # Identify SC8280XP Hexagon v68 (HTP V68) to Quartz LiteRT via its supported V68 SoC profile
    setprop ro.soc.model SM8350
    restorecon_recursive /dev/input
    restorecon_recursive /dev/dri
    restorecon_recursive /dev/snd
    restorecon_recursive /dev/dma_heap
    chmod 0666 /dev/dri/card0
    chmod 0666 /dev/dri/renderD128
    chmod 0666 /dev/dma_heap/system
    chmod 0666 /dev/fastrpc-cdsp
    chmod 0666 /dev/fastrpc-cdsp-secure
    chmod 0666 /dev/x13s_vcam_feed
    chmod 0666 /sys/class/leds/white:camera-indicator/brightness
    chown system system /sys/class/backlight/backlight/brightness
    chmod 0664 /sys/class/backlight/backlight/brightness
    chown system system /sys/class/backlight/backlight/max_brightness

service gbos_x13s_post_boot /system/bin/sh /dev/.gbos-overlay/post_boot.sh
    user root
    group root
    seclabel u:r:shell:s0
    oneshot

service gbos_x13s_audio_init /system/bin/sh /dev/.gbos-overlay/audio_init.sh
    user root
    group root audio
    seclabel u:r:shell:s0
    oneshot

on load_persist_props_action
    # Sync persisted blur flag after /data/property loads and before SurfaceFlinger starts
    setprop persist.sys.sf.disable_blurs $DISABLE_BLURS

on boot
    # Keep Android 17 zygote_next off so sandboxed/WebView processes start reliably
    setprop persist.zygote.zygote_next.start_on_boot false
    chown system system /sys/class/backlight/backlight/brightness
    chmod 0664 /sys/class/backlight/backlight/brightness
    start gbos_x13s_post_boot
    start gbos_x13s_audio_init

on post-fs-data
    mkdir /data/vendor/wifi 0770 wifi wifi
    mkdir /data/vendor/wifi/wpa 0770 wifi wifi
    mkdir /data/vendor/wifi/wpa/sockets 0770 wifi wifi
    mkdir /data/vendor/x13s_fp 0770 root system
    mkdir /data/vendor/face 0770 root system
    mkdir /data/x13s-overlay 0755 root root
    mkdir /data/x13s-overlay/face 0755 root root
    mkdir /data/x13s-overlay/npu 0755 root root
RC

if [ "$FP_HAL_OK" = 1 ] && [ "$FP_HAL_IN_VENDOR" = 0 ]; then
    cat >> /tmp/sysinit/gbos_x13s_boot.rc <<'RC'

service vendor.fingerprint-x13s /dev/.gbos-overlay/android.hardware.biometrics.fingerprint-service.x13s
    interface aidl android.hardware.biometrics.fingerprint.IFingerprint/default
    class hal
    user root
    group root system usb
    seclabel u:r:hal_fingerprint_default:s0
    task_profiles ServiceCapacityLow
RC
fi

if [ "$FACE_HAL_OK" = 1 ] && [ "$FACE_HAL_IN_VENDOR" = 0 ]; then
    cat >> /tmp/sysinit/gbos_x13s_boot.rc <<RC

service vendor.face-x13s $FACE_HAL_BIN
    interface aidl android.hardware.biometrics.face.IFace/default
    class hal
    user root
    group root system camera video
    seclabel u:r:hal_face_default:s0
    task_profiles ServiceCapacityLow
RC
fi

if [ "$CAM_ISP_OK" = 1 ] && [ "$CAM_ISP_IN_VENDOR" = 0 ]; then
    cat >> /tmp/sysinit/gbos_x13s_boot.rc <<'RC'

service vendor.x13s_cam_isp /dev/.gbos-overlay/x13s_cam_isp
    class hal
    user root
    group root camera video
    seclabel u:r:shell:s0
    task_profiles CameraServiceCapacity
RC
fi

if [ "$UPDATERD_OK" = 1 ]; then
    cat >> /tmp/sysinit/gbos_x13s_boot.rc <<'RC'

service gbos_updaterd /dev/.gbos-overlay/gbos_updaterd
    class late_start
    user root
    group root system
    seclabel u:r:shell:s0

on post-fs-data
    mkdir /data/gbos-updater 0755 root root
    start gbos_updaterd
RC
fi

if [ "$SKIP_SETUP" = 1 ]; then
    cat >> /tmp/sysinit/gbos_x13s_boot.rc <<RC

service gbos_x13s_skip_setup /system/bin/sh /dev/.gbos-overlay/skip_setup.sh
    user root
    group root
    seclabel u:r:shell:s0
    oneshot

on property:sys.boot_completed=1
    start gbos_x13s_skip_setup
RC
fi

if [ "$POSTINSTALL_OK" = 1 ]; then
    cat >> /tmp/sysinit/gbos_x13s_boot.rc <<RC

# Low-overhead RAM-buffered boot diagnostics: captures warnings/errors + key GPU/battery/
# wireless/system tags into tmpfs (/dev/.gbos-overlay/) for 180s and snapshots to ESP via
# diag.sh, silencing high-frequency drmhwc plane warnings (was 9,454 lines/min!).
service gbos_x13s_logcat_boot /system/bin/timeout 180 /system/bin/logcat -b all -v threadtime -r 2048 -n 4 -f /dev/.gbos-overlay/logcat-boot.txt auditd:S drmhwc:E SurfaceFlinger:I RenderEngine:I vulkan:I ANGLE:I mesa:I MESA:I freedreno:I turnip:I BatteryService:I healthd:I pd-mapper-svc:I SystemServer:I ActivityManager:I WifiService:I WifiHal:I WifiNative:I wpa_supplicant:I android.hardware.wifi-service:I bluetooth:I bt_hci:I x13s_bt_bridge:I bluetooth-cf:I AHAL_StreamPrimary:I AHAL_StreamAlsa:I AHAL_StreamAlsaBase:I AHAL_StreamAlsaMonoPipe:I AHAL_AlsaUtils:I AHAL_ModulePrimary:I alsa_device_proxy:I AudioFlinger:I x13s_fp_hal:I FingerprintService:I BiometricService:I BiometricScheduler:I FingerprintProvider:I x13s_cam_isp:I CamPrvdr@2.4-external:I CamDev@3.4-external:I ExtCamDevSsn:I CameraService:I *:W
    user root
    group root log
    seclabel u:r:shell:s0
    oneshot

service gbos_x13s_crashlog /system/bin/logcat -b crash -v threadtime -f /postinstall/gbos-logs/boot-$BOOT_NUM/crash.txt
    user root
    group root log
    seclabel u:r:shell:s0

service gbos_x13s_diag /system/bin/sh /dev/.gbos-overlay/diag.sh
    user root
    group root
    seclabel u:r:shell:s0
    oneshot

on fs
    start gbos_x13s_logcat_boot
    start gbos_x13s_crashlog

on post-fs-data
    start gbos_x13s_diag
RC
fi

if mount -t tmpfs -o mode=0755 tmpfs /new/system/etc/init && cp -a /tmp/sysinit/. /new/system/etc/init/ && [ -f /new/system/etc/init/hw/init.rc ]; then
    log "Installed /system/etc/init overlay (disabled GSC/TPM/mmd/pinweaver, enabled memfd + ESP logcat)"
else
    umount /new/system/etc/init 2>/dev/null || true
    log "WARN: Failed to mount /system/etc/init overlay; kept stock /system/etc/init"
fi

# ---------------------------------------------------------------------------
# Phase 9: Ensure DRM /dev/dri/card0 points to the active X13s display GPU
# ---------------------------------------------------------------------------
mkdir -p -m 0755 /dev/dri
for c in /sys/class/drm/card[0-9]* /sys/class/drm/renderD[0-9]*; do
    [ -f "$c/dev" ] || continue
    cname="${c##*/}"
    cdev="$(cat "$c/dev")"
    [ -c "/dev/dri/$cname" ] || mknod -m 0666 "/dev/dri/$cname" c "${cdev%:*}" "${cdev#*:}"
done

# Prefer the card driven by msm (if loaded), otherwise the first connected display card
PRIM_CARD=""
for c in /sys/class/drm/card[0-9]*; do
    case "${c##*/}" in card*-*) continue ;; esac
    drv="$(readlink "$c/device/driver" 2>/dev/null || true)"
    if [ "${drv##*/}" = "msm" ]; then
        PRIM_CARD="${c##*/}"
        break
    fi
done
if [ -z "$PRIM_CARD" ]; then
    for s in /sys/class/drm/card*-*/status; do
        [ -f "$s" ] || continue
        if grep -q '^connected' "$s" 2>/dev/null; then
            PRIM_CARD="${s%/status}"
            PRIM_CARD="${PRIM_CARD##*/}"
            PRIM_CARD="${PRIM_CARD%%-*}"
            break
        fi
    done
fi
if [ -n "$PRIM_CARD" ] && [ "$PRIM_CARD" != "card0" ] && [ -f "/sys/class/drm/$PRIM_CARD/dev" ]; then
    pdev="$(cat "/sys/class/drm/$PRIM_CARD/dev")"
    rm -f /dev/dri/card0
    mknod -m 0666 /dev/dri/card0 c "${pdev%:*}" "${pdev#*:}"
    log "Remapped /dev/dri/card0 -> $PRIM_CARD ($pdev) for drm_hwcomposer"
fi
chmod 0666 /dev/dri/* /dev/dma_heap/* /dev/video* /dev/media* /dev/v4l-subdev* /dev/x13s_vcam_feed 2>/dev/null || true
kick_backlight

# ---------------------------------------------------------------------------
# Phase 10: Finalize diagnostics, optional debug shell, and switch_root to Android!
# ---------------------------------------------------------------------------
mount -t devpts devpts /dev/pts -o mode=0620,ptmxmode=0666 2>/dev/null || true

if [ -n "$LOGDIR" ] && [ -d "$LOGDIR" ]; then
    dmesg > "$LOGDIR/stage0-dmesg.txt" 2>/dev/null || true
fi

if has_arg "gbos.debug_shell=1"; then
    log "gbos.debug_shell=1 active. Android root is mounted and ready at /new."
    log "Useful commands: dmesg | tail -n 40 ; lsmod ; ls -la /dev/dri /new ; exit (boots Android)"
    shell "gbos.debug_shell=1"
fi

[ -x /new/system/bin/init ] || fail "/new/system/bin/init is missing or not executable!"

# Final safety check: /dev/null MUST be a character device before Android inherits /dev
if [ ! -c /dev/null ]; then
    rm -f /dev/null
    mknod -m 666 /dev/null c 1 3
fi

log "Handing off -> switch_root /new /system/bin/init selinux_setup"
sync 2>/dev/null || true

mount --move /dev /new/dev
mount --move /proc /new/proc
mount --move /sys /new/sys

mkdir -p /new/sys/fs/selinux 2>/dev/null || true
if ! mount -t selinuxfs selinuxfs /new/sys/fs/selinux; then
    echo "<3>[gbos-x13s-stage0] ERROR: mount selinuxfs failed! Check CONFIG_LSM includes selinux." > /new/dev/kmsg 2>/dev/null || true
fi

for d in mnt debug_ramdisk second_stage_resources; do
    mount -t tmpfs -o mode=0755 tmpfs "/new/$d"
done

echo "<6>[gbos-x13s-stage0] exec switch_root /new /system/bin/init selinux_setup" > /new/dev/kmsg 2>/dev/null || true
exec switch_root /new /system/bin/init selinux_setup

# Unreachable unless switch_root itself failed
fail "exec switch_root /new /system/bin/init selinux_setup failed!"
