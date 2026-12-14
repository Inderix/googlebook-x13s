# Troubleshooting & Debug Flags

---

## 1. Persistent Boot Logs

On every boot, `stage0_init.sh` mounts the `GBOS_ESP` FAT32 partition read-write and writes persistent kernel (`dmesg`/`kmsg`) and Android (`logcat`) logs into:

```text
GBOS_ESP/gbos-logs/boot-N/
```

If a boot fails or freezes:
1. Power off the ThinkPad X13s.
2. Plug the USB drive into another computer and mount partition 1 (`GBOS_ESP`).
3. Inspect the latest `gbos-logs/boot-N/` folder (including `stage0-fatal-dmesg.txt` if Stage-0 hit a fatal error).

If Stage-0 encounters a fatal error before handing off to Android init, it intentionally drops into an interactive BusyBox recovery shell on `tty0` rather than letting PID 1 exit and panic the kernel.

---

## 2. Kernel Command-Line Debug Flags

At the `systemd-boot` menu, highlight a boot entry and press **`e`** to edit the kernel command line for that boot. The following `gbos.*` flags are supported by `stage0_init.sh`:

| Flag | Effect |
| :--- | :--- |
| `gbos.swrender=1` | Disables Mesa Turnip hardware Vulkan and forces **SwiftShader** software Vulkan rendering. Useful for isolating GPU/driver crashes. |
| `gbos.nomsm=1` | Skips loading the mainline `msm` DRM driver entirely, staying on the UEFI `simpledrm` framebuffer (implies software rendering). |
| `gbos.noubwc=1` | Disables Adreno UBWC compression in Turnip (`TU_DEBUG`) if you encounter graphical corruption. |
| `gbos.noblur=1` | Disables SurfaceFlinger/UI background blur effects on Turnip (blurs are automatically disabled on `gbos.swrender=1` / `gbos.nomsm=1`). |
| `gbos.tu_debug=<flags>` | Passes custom `TU_DEBUG` flags directly to Mesa Turnip. |
| `gbos.gpu_scale=1` | Allows Adreno 690 `devfreq` scaling instead of pinning `min_freq` to `max_freq` (690 MHz). |
| `gbos.setupwizard=1` | Enables Google's initial Setup Wizard instead of skipping straight to the desktop. |
| `gbos.debug_shell=1` | Drops to an interactive BusyBox shell right after mounting `/new` (Android root) and right before `switch_root`. Type `exit` to continue booting. |
| `gbos.root_wait=<sec>` | Seconds to wait for the `super` disk to appear (default: `25`). Increase if using a slow USB drive. |
| `gbos.root_bus=<usb\|nvme>` | Restricts disk discovery to USB or NVMe so a USB boot never accidentally mounts an internal NVMe `super` partition (and vice versa). |

---

## 3. Common Issues & Fixes

### `No local Googlebook OS 'quartz' recovery image found!`
The script does not download the proprietary recovery archive. Download the official `quartz` recovery `.zip` manually and place it at `images/quartz-recovery.zip`, or pass `--recovery-zip /path/to/quartz-recovery.zip`.

### `SIGILL` Crashes on Boot
Make sure you are using the **`quartz`** (or `mica`) donor board. The `sapphire` board compiles userspace with ARMv9 SVE/PAC instructions that are incompatible with the ThinkPad X13s (`sc8280xp` with `arm64.nopauth`).

### USB Drive Not Detected at Boot or Hangs Waiting for `super`
- Plug the USB drive **directly** into a ThinkPad X13s USB-C port rather than through a hub or dock.
- Confirm BIOS has **Secure Boot = Disabled** and **Config → Linux → Linux Boot = Enabled (Beta)**.
- Try increasing `gbos.root_wait=45` from the `systemd-boot` editor (`e`).

### `--device` or `--update-usb` Refuses Target Disk
- The script always refuses to write to the disk containing the host's `/` root filesystem.
- If you are flashing a USB-NVMe enclosure that Linux reports as non-removable (`removable=0`), pass `--allow-non-removable`.
- Always pass the whole disk device (e.g., `/dev/sdb`), not a partition (`/dev/sdb1`).

### Rebuilding After Editing Configs or Patches
`gbos-x13s-usb.sh` checks timestamps and automatically rebuilds:
- The kernel if `configs/x13s-gbos.config`, `configs/x13s/sc8280xp-lenovo-thinkpad-x13s-el2.dts`, or `scripts/x13s_vcam.c` is newer than `work/kernel-build/arch/arm64/boot/Image`.
- Mesa Turnip if `patches/mesa-25.0.7-x13s-turnip.patch` is newer than `work/turnip/vulkan.freedreno.so`.
- Any native C/C++ helper (`x13s_grow_userdata`, `x13s_mk_gpt`, `x13s_lplayout`, `x13s_bt_hci_bridge`, `x13s_fingerprint_hal`, `x13s_cam_isp`, `gbos_updaterd`) if its source file is newer than the compiled binary.

To force a completely clean rebuild of a component, remove its cached subdirectory inside `./work/` (for example `work/kernel-build` or `work/turnip/vulkan.freedreno.so`).
