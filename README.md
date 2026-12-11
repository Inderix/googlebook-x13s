# Quartz recovery polyfilled to run on the Thinkpad X13s.
*B*********CH!!!! $900????*

slopject to see a certain Android-based desktop OS boot on the first generation Lenovo Thinkpad X13s, done mostly with gemini 4 neon and burning a weeks worth of tokens in 2 nights between shifts at my job and cooking/cleaning around the house.

## why????
- Googlebooks are expensive
- I got 6 months of google's slop bot pro for free with my new phone
- this laptop can be had for much cheaper than any googlebook currently (some listings on eBay going for as low as $300)

## does it even work?
I have been actively testing and using it on a real X13s. Camera and mic are a no-go for now. CPU, GPU, display, keyboard, touchpad, Wi-Fi and Bluetooth, all work well. Android's hardware attestation restricts specific software functions of the OS, such as phone streaming. Further modification of the image to overlay an scrcpy-based streamer is planned. Don't expect secure apps to work on the system. Proactive Assistance also does not work, which may be a win or loss depending on your thoughts of an AI controlling your computer.

## how do I use it?
[Get the recovery for Quartz from Google](https://dl.google.com/device/recovery/quartz-user/17068098/recovery.zip)

- ``git clone https://github.com/Inderix/googlebook-x13s.git``
- copy the ``quartz`` recovery into ``images/`` in the folder of the cloned repo
- build with ``./gbos-x13s-usb.sh --auto-fetch --build-kernel --output-img ./gbos-x13s-usb.img`` (this will use the downloaded recovery, and fetch the other components needed to assemble the X13s image)
- flash the output to a USB drive
- Boot on an X13s with Linux Boot enabled and Secure Boot disabled. (mash F12 and pick the USB drive)

From here, you can boot off the USB (unstable, slow, bad) or install to the internal NVMe drive (takes a while to install, erases your whole SSD, but is much more stable). Updates to drivers, hardware support, etc can be applied by re-running this script with the ``--update-usb`` flag against your USB, and then using the update option when booting the USB, which preserves user data on an internally installed system.
