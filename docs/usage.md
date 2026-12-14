# Using `gbos-x13s-usb.sh`

`gbos-x13s-usb.sh` builds a bootable Googlebook OS disk image or flashes/updates a USB drive for the Lenovo ThinkPad X13s.

---

## 1. Host Prerequisites

Run the script on an **x86_64 Linux** host with at least **35–40 GiB of free disk space** (for cached downloads, kernel build tree, extracted recovery image, and output `.img`).

### Required Host Tools
- **General:** `bash`, `python3`, `curl`, `tar`, `zstd`, `unzip`, `cpio`, `gzip`, `dd`, `sha256sum`
- **Image / Partitioning:** `sfdisk`, `mkfs.vfat` (`dosfstools`), `mkfs.ext4` (`e2fsprogs`), `mmd` & `mcopy` (`mtools`, required for rootless `--output-img`), `lsblk`, `blockdev`, `findmnt`
- **Kernel Cross-Compilation (when using `--build-kernel`):** `clang`, `ld.lld`, `make`, `flex`, `bison` (`bc` is auto-fetched if missing)
- **Mesa Turnip Build (when using `--auto-fetch` without `--no-turnip`):** `meson`, `ninja`, `patch`, `pkg-config`, `glslangValidator` (`glslang-tools`), Python `mako`, `PyYAML`, `packaging`
- **Optional:** `erofs-utils` (auto-fetched rootlessly if missing when `--auto-fetch` is set), `avbtool` (falls back to built-in Python generator), `lpdump` (for extra verification output), `simg2img` (only if `super.img` is sparse).

---

## 2. Supply the `quartz` Recovery Image

The script does **not** download proprietary Googlebook OS recovery images.

1. Download the official **Googlebook OS `quartz` (HP Googlebook 14)** recovery `.zip` archive manually.
2. Place it in `./images/`, for example:
   ```text
   images/quartz-recovery.zip
   ```
   The script automatically discovers `quartz*recovery*.zip`, `quartz*.zip`, or `recovery.zip` in `./images/`, `./work/`, or the repo root. Alternatively, pass `--recovery-zip <path>` or `--recovery-bin <path>` explicitly.

---

## 3. Execution Modes

Specify **exactly one** mode per invocation:

| Mode Flag | Root Required? | Purpose |
| :--- | :---: | :--- |
| `--output-img <file.img>` | No (rootless) | Builds a complete, GPT-partitioned raw USB disk image (`.img`). |
| `--device </dev/sdX>` | Yes (`sudo`) | Partitions, formats, and flashes directly to a removable USB drive (32 GiB+ recommended). |
| `--esp-dir <dir>` | No | Fast ESP-only rebuild: rebuilds initramfs, kernel/DTB staging, and boot entries into `<dir>` without re-patching the 12 GiB `super` partition. |
| `--update-usb </dev/sdX>` | Yes (`sudo`) | Non-destructively updates ESP boot files on an existing Googlebook USB stick, preserving `gbos-logs/`, `metadata`, and `userdata`. Add `--also-super` to also refresh `super` and `vbmeta_a`. |
| `--stage-dir <dir>` | No | Builds and stages a SHA-256-verified on-device self-update bundle (`esp_tree/`, `manifest.sh`, and with `--stage-super`, `super_x13s.img` + `vbmeta_a_disabled.img`). |
| `--export-prebuilts <dir>` | No | Compiles and exports **strictly open-source** prebuilt components (Linux kernel/DTBs/modules, Mesa Turnip, X13s native binaries, `GbosUpdater.apk`, and `LICENSES/`) for GitHub Releases or `--prebuilt-dir`. |
| `--inspect-only` | No | Inspects the recovery archive's GPT layout, boot headers, and `super.img` without building an image. |

---

## 4. Common Workflows

### Full Rootless Build to a Raw `.img` File
Downloads open-source dependencies, cross-compiles Linux 6.12 LTS, builds Mesa Turnip & native X13s HALs, patches `vendor_a`, and produces a flashable image:

```bash
./gbos-x13s-usb.sh --auto-fetch --build-kernel --output-img ./gbos-x13s-usb.img
```

Then flash the resulting image to a 32 GiB+ USB-C drive:

```bash
sudo dd if=./gbos-x13s-usb.img of=/dev/sdX bs=4M status=progress conv=fsync
```

> **Tip:** Subsequent runs automatically reuse cached downloads, the compiled kernel, compiled native tools/Turnip, and the extracted recovery `.raw` unless their source files/configs are newer.

### Flash Directly to a USB Drive
```bash
sudo ./gbos-x13s-usb.sh --auto-fetch --build-kernel \
    --recovery-zip ./images/quartz-recovery.zip \
    --device /dev/sdX
```

### Fast ESP-Only Rebuild & Non-Destructive USB Update
When iterating on `stage0_init.sh`, kernel config, native tools, or Turnip (without changing `super.img`):

```bash
# Step 1: Rebuild ESP files rootlessly into ./esp-update
./gbos-x13s-usb.sh --auto-fetch --build-kernel --esp-dir ./esp-update

# Step 2: Push only the ESP files to an existing Googlebook USB stick (keeps userdata & logs)
sudo ./gbos-x13s-usb.sh --esp-src ./esp-update --update-usb /dev/sdX
```

Or rebuild and push directly in one command (add `--also-super` if `vendor_a` changed):

```bash
sudo ./gbos-x13s-usb.sh --auto-fetch --build-kernel --update-usb /dev/sdX
```

### Build Without Hardware GPU Acceleration (SwiftShader Fallback)
```bash
./gbos-x13s-usb.sh --auto-fetch --build-kernel --no-turnip --output-img ./gbos-x13s-usb.img
```

### Inspect a Recovery Archive
```bash
./gbos-x13s-usb.sh --inspect-only --recovery-zip ./images/quartz-recovery.zip
```

---

## 5. Full CLI Options Reference

### Build & Dependency Options
- `--auto-fetch` — Automatically download and SHA-256 verify open-source build dependencies (Cuttlefish ARM64 HALs, host `erofs-utils`, Alpine `aarch64` `systemd-boot` & BusyBox, ThinkPad X13s Qualcomm firmware, Android NDK `r27d`, `libdrm`, and `Mesa 25.0.7` Turnip).
- `--build-kernel` — Download Linux 6.12 LTS (`LINUX_LTS_VER`, default `6.12.121`) from `kernel.org` mirrors, apply X13s/Android 17 patches, and cross-compile `Image`, DTB, and modules.
- `--no-turnip` — Skip building/bundling Mesa Turnip (falls back to SwiftShader Vulkan).
- `--board <codename>` — Donor board codename (default: `quartz`; alternative: `mica`).
- `--no-patch-vendor` — Skip patching `vendor_a` inside `super.img` (uses unmodified stock `super.img`).

### Explicit Local Inputs
Use these to override auto-discovered or auto-fetched assets:
- `--recovery-zip <path>` — Path to local `quartz` recovery `.zip`.
- `--recovery-bin <path>` — Path to an already-extracted raw recovery `.bin`/`.raw` disk image.
- `--kernel <Image>` — Pre-built mainline ARM64 Linux kernel `Image` built with `configs/x13s-gbos.config`.
- `--dtb <file.dtb>` — Matching `sc8280xp-lenovo-thinkpad-x13s.dtb`.
- `--modules-dir <dir>` — Matching kernel modules directory (e.g. `.../lib/modules/6.12.121`).
- `--firmware-dir <dir>` — Decompressed, dereferenced ThinkPad X13s Qualcomm firmware directory.
- `--cuttlefish-dir <dir>` — Pre-extracted Cuttlefish ARM64 HAL directory.
- `--ndk-dir <dir>` — Pre-installed Android NDK `r27d` directory (defaults to `$ANDROID_NDK_HOME`).
- `--turnip-so <file.so>` — Pre-built Mesa Turnip `vulkan.freedreno.so` binary.
- `--busybox <bin>` — Static `aarch64` BusyBox binary for `stage0_init.sh`.
- `--efi-loader <file.efi>` — ARM64 UEFI bootloader (`systemd-bootaa64.efi` or `grubaa64.efi`).
- `--bootloader <auto|systemd-boot|grub>` — Force bootloader mode (default: `auto`).
- `--vendor-overlay <dir>` — Extra directory of files to overlay into `vendor_a` EROFS.
- `--prebuilt-dir <dir>` — Use an extracted open-source prebuilt bundle (skips kernel, Turnip, NDK, and APK compilation; works on both `x86_64` and `aarch64` hosts).
- `--prebuilt-bundle <file>` — Automatically extract a `gbos-x13s-prebuilts-*.tar.zst` archive and use it as `--prebuilt-dir`.
- `--updater-apk <file.apk>` — Explicit prebuilt `GbosUpdater.apk` to preinstall into `/vendor/app/GbosUpdater/`.
- `--stage-super` — Used with `--stage-dir` to also patch and stage `super_x13s.img` + `vbmeta_a_disabled.img`.
- `--super-layout <file>` — Pre-computed `super.layout` for fast ESP/stage-only updates without extracting `super.img`.
- `--release-tag <tag>` — Stamp a release tag into `gbos-build-info.txt`.
- `--esp-src <dir>` — Pre-staged ESP directory to copy from when using `--update-usb`.
- `--also-super` — Used with `--update-usb` to also refresh `super` and `vbmeta_a` while keeping `userdata`.

### Sizing, Cache & Safety Options
- `--userdata-mib <MiB>` — Size of `userdata` partition in `--output-img` (default: `2048`; auto-expands on first boot).
- `--work-dir <dir>` — Working and download cache directory (default: `./work`).
- `--keep-work` — Keep intermediate staging directories (`initramfs_root`, `esp_tree`, `vendor_patch`, etc.) after completion.
- `--allow-non-removable` — Allow `--device` or `--update-usb` on non-removable disks (e.g., USB-NVMe enclosures). The host root disk is always blocked.
- `--yes` — Skip the interactive `YES` confirmation prompt for `--device`.
- `-h`, `--help` — Print usage summary.

### Environment Variables
- `LINUX_LTS_VER` — Override the Linux 6.12 LTS version to download/build (default: `6.12.121`).
- `ANDROID_NDK_HOME` — Default path for `--ndk-dir` if already installed on the host.
