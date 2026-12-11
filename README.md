# Googlebook OS on ThinkPad X13s (Snapdragon 8cx Gen 3 / `sc8280xp`)

Reproducible patcher, mainline kernel + Mesa Turnip builder, and USB/NVMe image creator for booting **Googlebook OS** (*Aluminium* / Android 17 Desktop) on the **Lenovo ThinkPad X13s** (Qualcomm Snapdragon 8cx Gen 3 / `sc8280xp`).

> **Note:** This repository contains only build scripts, kernel/Mesa patches, configurations, and custom ThinkPad X13s HAL/helper source code. It does **not** redistribute or automatically download proprietary Googlebook OS recovery images.

---

## 1. Host Prerequisites

Building from scratch requires an **x86_64 Linux** host with ~30 GiB of free disk space and the following tools installed:

- **Core & archive tools:** `bash`, `python3`, `curl`, `unzip`, `tar`, `cpio`, `gzip`, `xz`, `zstd`, `patch`
- **Kernel cross-compilation:** `clang`, `lld` (`ld.lld`), `make`, `flex`, `bison` (`bc` is auto-fetched if absent)
- **Mesa Turnip & libdrm build:** `meson`, `ninja`, `pkg-config`
- **Disk & Android image tools:** `sfdisk` (`util-linux`), `mkfs.vfat` (`dosfstools`), `mkfs.ext4` & `debugfs` (`e2fsprogs`), `mmd`/`mcopy` (`mtools`), `simg2img` & `lpunpack` (`android-tools`)
- **EROFS tools (optional):** `erofs-utils` (`mkfs.erofs`, `dump.erofs`, `fsck.erofs`) — automatically fetched rootlessly if not installed when `--auto-fetch` is passed.

---

## 2. Obtaining & Placing the `quartz` Recovery Image

This script intentionally **does not** automatically download the Googlebook OS recovery image. You must obtain the official **`quartz`** (**HP Googlebook 14**, Snapdragon X Elite / *hamoa*) recovery archive yourself before building.

### Why `quartz`?
`quartz` compiles its core ARM64 userspace (`init`, `linker64`, `libc.so`) for **baseline ARMv8-A without mandatory ARMv9 SVE or PAC instructions**, avoiding immediate `SIGILL` crashes on ThinkPad X13s (`sc8280xp` Cortex-X1/A78 where UEFI firmware requires `arm64.nopauth`). Avoid `sapphire`, which requires ARMv9 SVE/PAC.

### Where to Download `quartz`
1. Look up the official `quartz` recovery URL in Google's public recovery catalog:
   - Manifest URL: `https://dl.google.com/dl/edgedl/device/recovery/production_recovery.json`
   - Or query the catalog metadata from the command line (this only prints the metadata and URL; it does not download the image):
     ```bash
     python3 scripts/inspect_recovery.py manifest --board quartz
     ```
2. Download the `quartz` `recovery.zip` manually using your browser or `curl`, and optionally verify its MD5 checksum against the manifest entry (`python3 scripts/inspect_recovery.py md5 <file.zip>`).

### Where to Place the Image
Place the downloaded `.zip` inside the `images/` directory at the root of this repository:

```text
googlebook-x13s/
└── images/
    └── quartz-recovery.zip   # (or quartz-<build>-recovery.zip / recovery.zip)
```

`gbos-x13s-usb.sh` automatically discovers `quartz*.zip` or `recovery.zip` in `./images/` (and `./work/`). You can also pass any path explicitly via `--recovery-zip /path/to/quartz-recovery.zip` or an already-extracted raw image via `--recovery-bin /path/to/quartz-recovery.raw`.

---

## 3. Building & Flashing

### Build a Rootless USB Disk Image (`.img`)

```bash
# Build a complete ThinkPad X13s bootable USB image (no root required)
./gbos-x13s-usb.sh --auto-fetch --build-kernel --output-img ./gbos-x13s-usb.img

# Flash the generated image to a 32 GiB+ USB-C flash drive
sudo dd if=./gbos-x13s-usb.img of=/dev/sdX bs=4M status=progress conv=fsync
```

### Write Directly to a USB-C Drive

Includes removable-drive and host-root-disk safety checks:

```bash
sudo ./gbos-x13s-usb.sh --auto-fetch --build-kernel --device /dev/sdX
```

### Fast Iterative Updates (Existing USB Stick)

To rebuild only the ESP (kernel, initramfs, Turnip, native tools, boot entries) and update an existing Googlebook OS USB stick without wiping `userdata` or logs:

```bash
# Rebuild ESP files into ./esp-update
./gbos-x13s-usb.sh --auto-fetch --build-kernel --esp-dir ./esp-update

# Push updated ESP files to an existing Googlebook USB drive (preserves userdata & logs)
sudo ./gbos-x13s-usb.sh --esp-src ./esp-update --update-usb /dev/sdX

# Add --also-super to refresh super + vbmeta_a as well (still preserves userdata)
sudo ./gbos-x13s-usb.sh --auto-fetch --build-kernel --update-usb /dev/sdX --also-super
```

### Useful Options

| Flag | Purpose |
|---|---|
| `--recovery-zip <path>` | Use a specific `quartz` recovery `.zip` instead of auto-discovering in `./images/` |
| `--recovery-bin <path>` | Use an already-extracted raw `.raw`/`.bin` recovery image |
| `--no-turnip` | Skip building Mesa Turnip and fall back to SwiftShader software Vulkan |
| `--ndk-dir <dir>` | Reuse a pre-installed Android NDK r27d directory (also honors `$ANDROID_NDK_HOME`) |
| `--userdata-mib <MiB>` | Initial `userdata` partition size for `--output-img` (default: `2048`; auto-expands on first boot) |
| `--work-dir <dir>` | Override build cache directory (default: `./work`) |
| `--keep-work` | Keep intermediate staging trees (`initramfs_root`, `esp_tree`, etc.) for inspection |
| `--inspect-only` | Inspect GPT partitions, boot headers, and `super` layout of a local recovery image |

---

## 4. What `--auto-fetch --build-kernel` Builds

All open-source upstream archives are downloaded with mirror fallback and verified via pinned SHA-256 checksums:

1. **Mainline Linux 6.12 LTS Kernel (`ARCH=arm64 LLVM=1`)**
   - Downloaded from official `kernel.org` mirrors (`cdn.kernel.org`, `mirrors.edge.kernel.org`, `www.kernel.org`) and SHA-256 verified.
   - Configured with [configs/x13s-gbos.config](configs/x13s-gbos.config) (`sc8280xp-lenovo-thinkpad-x13s.dtb`, built-in USB-C/NVMe/clocks/PMIC/I2C-HID, modular `msm` DRM + eDP, `qcom_q6v5_pas`, `qcom_battmgr`, `ath11k_pci`, `btqca`, `snd_soc_sc8280xp`, plus Android 17 binderfs/EROFS/SELinux/PSI/cgroups).
   - Applies idempotent ThinkPad X13s + Android 17 kernel patches (SELinux `gbos_permissive` cmdline hook & `genfs_seclabel_wildcard`, `bpf_get_netns_cookie` for `CGROUP_SKB`, `DRM_RENDER_ALLOW` for dumb buffers, `qcom_battmgr` capacity/health/current reporting, and Adreno 690 GMU stability fixes).
2. **Mesa 25.0.7 Turnip (Adreno 690 Hardware Vulkan Driver)**
   - Cross-compiled against Android NDK r27d and static `libdrm` 2.4.124 with [patches/mesa-25.0.7-x13s-turnip.patch](patches/mesa-25.0.7-x13s-turnip.patch) (adds deferred `VkNativeBufferANDROID` binding, `cros_gralloc_handle` YUV/stride parsing, and external RGB/NV21/YUV420 import support).
3. **AOSP Cuttlefish ARM64 (`16373615`) Software & Wireless HALs**
   - Fetched from public Android CI (SHA-256 verified) and overlaid onto `vendor_a` with exact SELinux contexts (`mkfs.erofs --incremental=data --tar=f`):
     - Software KeyMint (`rust_nonsecure`), Software Gatekeeper, Generic A/B Boot Control, neutralized ChromeOS SPI flasher services
     - Mainline DRM/KMS graphics stack (`drm_hwcomposer`, `minigbm` patched for `msm` + `renderD128` + 128-byte YV12 alignment, SwiftShader fallback)
     - Generic Audio APEX + XML policies
     - Mainline-compatible Wi-Fi (`ath11k` `nl80211`) and Bluetooth (`H4` PTY) HAL binaries
4. **ThinkPad X13s Native Tools & HALs (Compiled with Android NDK r27d)**
   - `x13s_grow_userdata` — Non-destructive first-boot GPT `userdata` expander
   - `x13s_mk_gpt` — Standalone GPT partitioner for the internal NVMe installer
   - `x13s_lplayout` — Live Android `super` LP metadata reader & EROFS fingerprinter
   - `x13s_bt_hci_bridge` — Mainline Linux `HCI_CHANNEL_USER` (`hci0`) ↔ Android H4 PTY Bluetooth bridge
   - `android.hardware.biometrics.fingerprint-service.x13s` — Native Synaptics Prometheus Fingerprint AIDL V5 HAL
5. **Upstream ThinkPad X13s Qualcomm Firmware (`linux-firmware-qcom` & `linux-firmware-atheros`)**
   - Decompressed and dereferenced (`qcom/sc8280xp/LENOVO/21BX/*`, `a660_gmu.bin`, `a660_sqe.fw`, `ath11k/WCN6855/hw2.1/*`, `qca/hp*21*`) into both initramfs and `vendor_a`.
6. **ARM64 UEFI Bootloader & Stage-0 Initramfs (`systemd-bootaa64.efi` + Static BusyBox)**
   - Installed at `\EFI\BOOT\BOOTAA64.EFI` (with GRUB AA64 fallback configs), chaining from [scripts/stage0_init.sh](scripts/stage0_init.sh) into Android's `/system/bin/init`.

---

## 5. USB GPT Partition Layout

| # | GPT Name | Size | Format | Purpose |
|---|---|---|---|---|
| 1 | `esp` | 512 MiB | FAT32 | `\EFI\BOOT\BOOTAA64.EFI`, `vmlinuz-x13s`, `initramfs-gbos-x13s.img`, `sc8280xp-lenovo-thinkpad-x13s.dtb`, `systemd-boot` & `GRUB` entries |
| 2 | `vbmeta_a` | 4 MiB | Raw AVB0 | Verification & hashtree disabled (`avbtool --flags 3`) |
| 3 | `metadata` | 64 MiB | ext4 | Android `/metadata` |
| 4 | `misc` | 4 MiB | Raw (zeroed) | Android BCB |
| 5 | `super` | ~12 GiB | Android LP/EROFS | Stock `quartz` `system_a`/`product_a`/`system_ext_a` untouched + ThinkPad X13s patched `vendor_a` |
| 6 | `userdata` | Remaining space | ext4 | Persistent `/data` (auto-expanded on first boot) + `/x13s-overlay/override.sh` hook |

---

## 6. Booting on the ThinkPad X13s

1. Ensure ThinkPad X13s BIOS/UEFI firmware is **>= 1.59** (latest **1.67+** recommended).
2. Enter BIOS Setup (`F1` at power-on):
   - `Security -> Secure Boot`: **Disabled**
   - `Config -> Linux -> Linux Boot (Beta)`: **Enabled**
3. Plug the USB flash drive **directly into an X13s USB-C port** (avoid external USB hubs during boot).
4. Press **`F12`** at boot and select the USB drive.
5. Choose one of the 3 preconfigured boot menu entries:
   - **Boot Googlebook OS (USB)** — Live-boots Googlebook OS from the USB drive.
   - **Install Googlebook OS to Internal NVMe (ERASES SSD)** — Interactive installer that partitions `/dev/nvme0n1` and installs Googlebook OS onto the internal SSD.
   - **Update Googlebook OS on Internal NVMe (KEEPS USER DATA)** — Non-destructively updates an existing NVMe installation (Fast ESP update or Full OS update) while preserving `/data`.

---

## 7. Known Hardware Notes

- **EL1 vs. EL2 (Qualcomm Gunyah Hypervisor):** The ThinkPad X13s boots Linux/Android in **EL1**. Bare-metal Googlebook OS runs cleanly in EL1, but Googlebook OS's pKVM-backed Linux Terminal (AVF/Microdroid) requires EL2 and will not have KVM acceleration (dropping EL2 on X13s breaks ADSP/battery/audio).
- **GPU Acceleration:** By default, the build compiles and bundles **Mesa 25.0.7 Turnip (`vulkan.freedreno.so`)** for Adreno 690 hardware Vulkan/ANGLE acceleration over mainline `msm` DRM. Pass `--no-turnip` if you prefer **SwiftShader (`vulkan.pastel.so`)** software rendering.
- **Runtime Override Hook:** Placing an executable script at `/x13s-overlay/override.sh` inside the `userdata` partition lets you run custom commands during `stage0_init.sh` before Android starts.

---

## 8. Repository Layout

- [gbos-x13s-usb.sh](gbos-x13s-usb.sh) — Main reproducible builder, kernel/Turnip compiler, and USB flasher
- [images/README.md](images/README.md) — Drop-in directory for your manually downloaded `quartz` recovery `.zip`
- [patches/mesa-25.0.7-x13s-turnip.patch](patches/mesa-25.0.7-x13s-turnip.patch) — Mesa 25.0.7 Android 17 / `cros_gralloc_handle` Turnip patches for Adreno 690
- [configs/x13s-gbos.config](configs/x13s-gbos.config) — Linux 6.12 LTS ThinkPad X13s + Android 17 kernel config fragment
- [configs/x13s/fstab.x13s](configs/x13s/fstab.x13s) & [configs/x13s/init.x13s.rc](configs/x13s/init.x13s.rc) — X13s Android fstab and init overlay
- [scripts/inspect_recovery.py](scripts/inspect_recovery.py) — Recovery manifest inspector, GPT extractor, and Android v4 boot/vendor_boot unpacker
- [scripts/fetch_cuttlefish_hals.py](scripts/fetch_cuttlefish_hals.py) — Downloads & extracts verified Cuttlefish ARM64 16373615 software & wireless HALs
- [scripts/patch_quartz_vendor.py](scripts/patch_quartz_vendor.py) — Incremental SELinux-preserving EROFS `vendor_a` patcher & `super.img` LP relocator
- [scripts/stage0_init.sh](scripts/stage0_init.sh) — ThinkPad X13s early-boot module/firmware/GPT loader, NVMe installer/updater, and debug shell
- [scripts/x13s_bt_hci_bridge.c](scripts/x13s_bt_hci_bridge.c) — Mainline Linux `hci0` ↔ Android H4 PTY Bluetooth bridge
- [scripts/x13s_fingerprint_hal.cpp](scripts/x13s_fingerprint_hal.cpp) — Synaptics Prometheus Fingerprint AIDL V5 HAL
- [scripts/x13s_grow_userdata.c](scripts/x13s_grow_userdata.c) — First-boot non-destructive GPT `userdata` expander
- [scripts/x13s_mk_gpt.c](scripts/x13s_mk_gpt.c) — Standalone NVMe GPT partitioner
- [scripts/x13s_lplayout.c](scripts/x13s_lplayout.c) — Live `super` LP metadata reader & EROFS fingerprinter
