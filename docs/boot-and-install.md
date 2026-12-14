# Booting, Installing & Updating on ThinkPad X13s


## Firmware config
1. **Use the latest firmware.** This project is only tested with the latest firmware. Do not report problems related to using this project on old firmware.
2. In the UEFI settings:
   - Secure boot should be **disabled**
   - Linux boot should be **enabled**.

Googlebook OS will not boot without these set.

## 2. Booting from USB

1. Plug your flashed 32 GiB+ USB drive **directly** into one of the ThinkPad X13s USB-C ports (avoid USB hubs/docks during boot).
2. Power on and press **F12** to open the UEFI Boot Menu, then select your USB drive.
3. The `systemd-boot` menu presents 3 entries (10-second timeout, default is Live USB):
   - **`Boot Googlebook OS (USB)`** — Boots live from the USB drive without touching the internal NVMe SSD.
   - **`Install Googlebook OS to Internal NVMe (ERASES SSD)`** — Interactive installer that wipes and installs Googlebook OS onto the internal NVMe SSD.
   - **`Update Googlebook OS on Internal NVMe (KEEPS USER DATA)`** — Non-destructive updater for an existing NVMe installation.

### Automatic `userdata` Expansion
When booting a newly flashed `--output-img` USB drive for the first time, Stage-0 runs `x13s_grow_userdata` to safely relocate the backup GPT header and expand the trailing `userdata` partition to fill all remaining space on the USB drive without losing data.

---

## 3. Partition Layout (USB & NVMe)

Both the USB image and the internal NVMe installer create the same 6-partition, 1 MiB-aligned GPT layout:

| Partition | GPT Name | Size | Filesystem / Role |
| :---: | :--- | :--- | :--- |
| `p1` | `esp` | 512 MiB | FAT32 (`GBOS_ESP`) — `BOOTAA64.EFI`, kernel, initramfs, DTB, boot configs, and `gbos-logs/` |
| `p2` | `vbmeta_a` | 4 MiB | AVB-disabled `vbmeta` header (`--flags 3`) |
| `p3` | `metadata` | 64 MiB | `ext4` — Android metadata |
| `p4` | `misc` | 4 MiB | Android Bootloader Control Block (BCB) |
| `p5` | `super` | ~12 GiB | Dynamic partitions (`system_a`, patched `vendor_a`, `product_a`, `system_ext_a`, `*_dlkm_a`) |
| `p6` | `userdata` | Remaining space | `ext4` (`verity,quota,project,casefold`) — Android user data |

---

## 4. Installing to the Internal NVMe SSD

> **Warning:** Installing to internal NVMe **permanently erases the entire internal SSD** (including Windows or Linux partitions). Back up anything important first.

1. Boot from the USB drive (`F12`) and select **`Install Googlebook OS to Internal NVMe (ERASES SSD)`**.
2. Stage-0 launches an interactive installer on the console, uses `x13s_mk_gpt` to partition the internal NVMe drive, copies `esp`, `vbmeta_a`, and `super` from the USB stick, and writes NVMe-pinned boot entries (`gbos.root_bus=nvme`).
3. Once complete, power off, unplug the USB drive, and boot directly from the internal NVMe SSD.

---

## 5. Non-Destructive NVMe Updates (Keeps User Data)

### Option A: On-Device Self-Updater App (Recommended — No USB Required)

Every Googlebook OS X13s image built with this repository preinstalls the **Googlebook OS Updater** (`org.gbos.x13s.updater`) system app alongside the root `gbos_updaterd` daemon:

1. Launch **Googlebook OS Updater** from the app drawer.
2. Select an open-source prebuilt release published by GitHub Actions (Linux 6.12 LTS kernel, DTBs, modules, Mesa Turnip, X13s native HALs, and `LICENSES/`).
3. Tap **Select quartz recovery.zip** and pick your locally downloaded Googlebook OS `quartz` recovery `.zip` (cached on-device in `/data/gbos-updater/` for reuse on future updates; never uploaded).
4. Choose **Full OS Update** (updates ESP + re-patches `super`, keeps all apps & user data) or **Fast Boot/Driver Update** (~15s ESP-only update) and tap **Download & Build Update**.
   - Existing EL2/KVM `tcblaunch.exe` on `/postinstall/tcblaunch.exe` is preserved automatically.
   - No compilation happens on-device: prebuilt open-source modules are verified by SHA-256 and assembled locally with your `quartz` image inside a lightweight Alpine `aarch64` environment.
5. Once the app notifies you that the update is verified and ready, tap **Reboot & Install Now**.
   - On reboot, **Stage-0** (running from RAM before `super` is mounted) re-verifies every SHA-256 checksum, backs up your previous ESP to `/gbos-backup/` (enabling the rollback boot menu entry), flashes `super` NVMe→NVMe (~15s) and updates the ESP, verifies EROFS mounts, and reboots straight into your updated OS.

### Option B: Updating via USB Stick

When you build a newer kernel, initramfs, Turnip driver, or patched `super.img` on a Linux host:

1. Update your USB stick on your Linux host (preserving any logs/userdata on the USB stick):
   ```bash
   # Fast ESP-only update (kernel, initramfs, Turnip, native tools, stage0_init.sh)
   sudo ./gbos-x13s-usb.sh --auto-fetch --build-kernel --update-usb /dev/sdX

   # Full update including patched vendor_a / super.img
   sudo ./gbos-x13s-usb.sh --auto-fetch --build-kernel --update-usb /dev/sdX --also-super
   ```
2. Plug the USB stick into the ThinkPad X13s, press **F12**, and boot from USB.
3. Select **`Update Googlebook OS on Internal NVMe (KEEPS USER DATA)`**.
4. In the interactive updater, choose:
   - **`[1] Fast Update (~5 sec)`** — Updates the NVMe ESP (`vmlinuz-x13s`, `initramfs-gbos-x13s.img`, DTB, bootloader) while keeping `super`, `metadata`, and `userdata` intact. Stage-0 uses `x13s_lplayout` to read the live NVMe `super` LP metadata dynamically so offset mismatches cannot break boot.
   - **`[2] Full OS Update (~6 min)`** — Updates both the NVMe ESP and `super`/`vbmeta_a` while keeping `userdata` intact.

---

## 6. Runtime Overlay Hook (`/x13s-overlay/override.sh`)

Every freshly formatted `userdata` partition is seeded with an `/x13s-overlay/` directory. If you create an executable script at `/x13s-overlay/override.sh` inside `userdata`, `stage0_init.sh` will source it during early boot before Android init starts — useful for testing tweaks without rebuilding the initramfs.
