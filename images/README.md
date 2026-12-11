# Recovery Images Directory

Place your manually downloaded official **Googlebook OS `quartz` (HP Googlebook 14)** recovery archive here before running `./gbos-x13s-usb.sh`, for example:

```text
images/quartz-recovery.zip
```

`gbos-x13s-usb.sh` automatically discovers `quartz*.zip` or `recovery.zip` in this directory (or you can pass `--recovery-zip <path>` / `--recovery-bin <path>` explicitly).

All image archives in this folder are ignored by `.gitignore` and will not be committed to Git. See the top-level [README.md](../README.md) for instructions on where to download the `quartz` recovery image.
