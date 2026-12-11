# Quick Start

Get Googlebook OS running on a Lenovo ThinkPad X13s from a 32 GiB+ USB-C drive in 4 steps.

## Prerequisites
- An **x86_64 Linux** host with ~40 GiB free space and standard build tools (`python3`, `curl`, `zstd`, `unzip`, `cpio`, `sfdisk`, `dosfstools`, `e2fsprogs`, `mtools`, `clang`, `lld`, `make`, `flex`, `bison`, `meson`, `ninja`, `patch`, `pkg-config`).
- A **32 GiB+** USB-C drive (plug directly into the X13s, not through a hub).
- ThinkPad X13s BIOS/UEFI **>= 1.59** (1.67+ recommended).

---

## Step 1: Add the `quartz` Recovery Image
Download the official **Googlebook OS `quartz` (HP Googlebook 14)** recovery `.zip` manually and drop it into `images/`:

```bash
cp /path/to/quartz-recovery.zip ./images/quartz-recovery.zip
```

## Step 2: Build the Image
Run the script to fetch open-source dependencies, cross-compile Linux 6.12 LTS + Mesa Turnip, patch `vendor_a`, and build the raw USB image:

```bash
./gbos-x13s-usb.sh --auto-fetch --build-kernel --output-img ./gbos-x13s-usb.img
```

*(Alternatively, flash directly to your USB drive in one step by replacing `--output-img ./gbos-x13s-usb.img` with `sudo ./gbos-x13s-usb.sh ... --device /dev/sdX` and skipping Step 3.)*

## Step 3: Flash to USB
Identify your USB drive with `lsblk`, then write the image (replace `/dev/sdX` with your USB device):

```bash
sudo dd if=./gbos-x13s-usb.img of=/dev/sdX bs=4M status=progress conv=fsync
```

## Step 4: Configure BIOS & Boot
1. On the ThinkPad X13s, press **F1** at power-on and set:
   - **Security → Secure Boot:** `Disabled`
   - **Config → Linux → Linux Boot:** `Enabled (Beta)`
2. Plug the USB drive directly into a USB-C port, press **F12**, and select the USB drive.
3. Choose **`Boot Googlebook OS (USB)`** (or **`Install Googlebook OS to Internal NVMe (ERASES SSD)`** if you want to install to the internal SSD).

---
