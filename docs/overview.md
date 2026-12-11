# Overview & Architecture

**googlebook-x13s** is a reproducible build, patching, and USB/NVMe flashing toolkit that boots **Googlebook OS** (Aluminium / Android 17 Desktop) on the **Lenovo ThinkPad X13s** (Qualcomm Snapdragon 8cx Gen 3 / `sc8280xp`).

---

## Why the `quartz` Donor Image?

The default donor board is **`quartz`** (HP Googlebook 14, Snapdragon X Elite / `hamoa`). It is chosen because its ARM64 userspace is compiled for baseline ARMv8-A without mandatory ARMv9 SVE or Pointer Authentication (PAC) instructions.

Boards like `sapphire` require ARMv9 SVE/PAC instructions and will crash with `SIGILL` on the X13s, where `arm64.nopauth` is required by ThinkPad X13s UEFI firmware. (`mica` is also supported as an alternative `--board`.)

> **Note:** Googlebook OS is not provided by this repo. You must obtain your own copy of the recovery image to use this tool.

---

## Hardware Support Summary

Most ThinkPad X13s hardware works on real hardware, including:
- **Display & GPU:** eDP panel with PWM backlight + **Adreno 690** hardware Vulkan acceleration via a custom-built **Mesa 25.0.7 Turnip** driver on mainline `msm` DRM (with SwiftShader fallback available).
- **Wi-Fi & Bluetooth:** Qualcomm WCN6855 Wi-Fi (`ath11k` via mainline-compatible AOSP `nl80211` HAL) and Bluetooth (via `hci_uart`/`btqca` + a custom `x13s_bt_hci_bridge` bridging Linux `hci0` to Android's H4 PTY Bluetooth HAL).
- **Audio:** SoundWire/LPASS audio with AudioReach topology (`SC8280XP-LENOVO-X13S-tplg.bin`) and generic Audio APEX.
- **Fingerprint Reader:** Native Android 17 AIDL V5 HAL (`x13s_fingerprint_hal.cpp`) for the Synaptics Prometheus Match-in-Sensor USB reader (`06cb:00fc`). Templates are stored in the sensor's internal flash under isolated `gbos_u<user>_e<id>` IDs so dual-boot Windows/Linux prints are untouched.
- **Battery & Power:** Patched `qcom_battmgr` kernel driver exposing `CAPACITY`, `HEALTH`, and `CURRENT_NOW` for Android `healthd`.
- **Storage:** Live USB boot with automatic `userdata` expansion, plus built-in interactive installer and non-destructive updater for the internal NVMe SSD.
- **Known Limitations:** Camera and microphone are currently not working.

---

## How It Works

`gbos-x13s-usb.sh` orchestrates a 7-stage pipeline:

1. **Upstream Open-Source Dependencies (`--auto-fetch`):** Downloads and verifies (via SHA-256) AOSP Cuttlefish ARM64 Android 17 software/wireless HALs, rootless `erofs-utils`, Alpine `aarch64` `systemd-bootaa64.efi` and static BusyBox, ThinkPad X13s Qualcomm firmware from `linux-firmware`, Android NDK `r27d`, `libdrm 2.4.124`, and `Mesa 25.0.7`.
2. **Mainline Kernel (`--build-kernel`):** Downloads Linux 6.12 LTS (`6.12.121` by default) from `kernel.org`, applies ThinkPad X13s & Android 17 compatibility patches (`gbos_permissive`, `bpf_get_netns_cookie` for cgroup skb, SELinux `genfs_seclabel_wildcard`, DRM `DRM_RENDER_ALLOW` for dumb buffers, `qcom_battmgr` battery properties, and Adreno 690 GMU stability fixes), and cross-compiles `Image`, `sc8280xp-lenovo-thinkpad-x13s.dtb`, and modules with `LLVM=1`.
3. **Native Tools & Turnip GPU Driver:** Uses Android NDK `r27d` to compile the static Stage-0 C utilities (`x13s_grow_userdata`, `x13s_mk_gpt`, `x13s_lplayout`), `x13s_bt_hci_bridge`, the Synaptics Fingerprint AIDL V5 HAL, and the patched Mesa 25.0.7 Turnip driver (`vulkan.freedreno.so`).
4. **Recovery Extraction & AVB Disable:** Extracts `boot_a`, `init_boot_a`, `vendor_boot_a`, `vbmeta_a`, and `super` from the local `quartz` recovery archive, unsparses `super.img` if needed, and generates a verification-disabled `vbmeta_a` image (`--flags 3`).
5. **In-Place `vendor_a` EROFS Patching (`scripts/patch_quartz_vendor.py`):** Leaves `system_a`, `product_a`, `system_ext_a`, `system_dlkm_a`, and `vendor_dlkm_a` untouched byte-for-byte. Appends only the ThinkPad X13s overlay (Cuttlefish software KeyMint/Gatekeeper/Audio/Boot/Graphics HALs, fstab, `init.x13s.rc`, firmware, fingerprint HAL) to `vendor_a` via `mkfs.erofs --incremental=data`, preserving SELinux xattrs, and updates Android LP metadata inside `super.img`.
6. **Combined Stage-0 Initramfs (`scripts/stage0_init.sh`):** Unpacks Android's normal-boot ramdisks, strips incompatible stock `hamoa` modules, bundles the X13s kernel modules, decompressed Qualcomm firmware, Turnip, wireless HALs, patched `libminigbm_gralloc.so`, and BusyBox-based `stage0_init.sh`. At boot, Stage-0 loads X13s drivers in hardware dependency order, mounts `GBOS_ESP` for persistent logging, maps logical partitions directly from `super`, applies pre-Android runtime overlays, and executes `switch_root /new /system/bin/init selinux_setup`.
7. **ESP Staging & Image/USB Output:** Stages `BOOTAA64.EFI` (`systemd-boot` or GRUB), kernel, DTB, initramfs, and a 3-entry boot menu into a 6-partition GPT layout (`esp`, `vbmeta_a`, `metadata`, `misc`, `super`, `userdata`).

---

## Repository Layout

| Path | Description |
| :--- | :--- |
| `gbos-x13s-usb.sh` | Main build, patch, image creation, and USB flashing/updating script. |
| `configs/x13s-gbos.config` | Kernel configuration fragment merged onto ARM64 `defconfig`. |
| `configs/x13s/fstab.x13s` | Android fstab matching `androidboot.hardware=android-desktop`. |
| `configs/x13s/init.x13s.rc` | ThinkPad X13s Android init `.rc` hooks and service definitions. |
| `patches/mesa-25.0.7-x13s-turnip.patch` | Mesa 25.0.7 patch for Adreno 690 Turnip on Android 17 / mainline `msm`. |
| `scripts/stage0_init.sh` | Early-boot BusyBox Stage-0 init, hardware loader, NVMe installer, and updater. |
| `scripts/patch_quartz_vendor.py` | Incremental EROFS patcher and LP metadata updater for `vendor_a` inside `super.img`. |
| `scripts/fetch_cuttlefish_hals.py` | Downloads and extracts ARM64 Android 17 software/wireless HALs from Cuttlefish CI. |
| `scripts/inspect_recovery.py` | Pure-Python GPT/boot-header inspector and partition extractor for recovery images. |
| `scripts/x13s_bt_hci_bridge.c` | Linux `HCI_CHANNEL_USER` (`hci0`) to Android H4 PTY Bluetooth bridge. |
| `scripts/x13s_fingerprint_hal.cpp` | Native Synaptics Prometheus USB Fingerprint AIDL V5 HAL. |
| `scripts/x13s_grow_userdata.c` | Safe non-destructive GPT expander for the trailing `userdata` partition. |
| `scripts/x13s_mk_gpt.c` | Self-contained 6-partition GPT creator used by the Stage-0 NVMe installer. |
| `scripts/x13s_lplayout.c` | Live Android LP metadata reader and EROFS superblock fingerprinter. |
| `images/` | Drop-in folder for your locally downloaded `quartz` recovery `.zip` (gitignored). |
| `work/` | Build cache and intermediate outputs (gitignored). |

---

## Next Steps

- [Quick Start](quick-start.md) — Build, flash, and boot in 4 steps.
- [Using `gbos-x13s-usb.sh`](usage.md) — Prerequisites, modes, examples, and full CLI reference.
- [Booting, Installing & Updating on ThinkPad X13s](boot-and-install.md) — BIOS settings, live USB boot, NVMe install, and non-destructive updates.
- [Troubleshooting & Debug Flags](troubleshooting.md) — Boot flags, persistent logs, and common fixes.
