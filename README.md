# Quartz recovery polyfilled to run on the Thinkpad X13s.
*B*********CH!!!! $900????*

slopject to see a certain Android-based desktop OS boot on the first generation Lenovo Thinkpad X13s, done mostly with gemini 4 neon and letting it blow up my computer while i cleaned around the house and went to work
## why????
- Googlebooks are expensive
- I got 6 months of google's slop bot pro for free with my new phone
- this laptop can be had for much cheaper than any googlebook currently (some listings on eBay going for as low as $300)

## does it even work?
I have been actively testing and using it on a real X13s, and it behaves quite close to a Googlebook. I'm constantly working on it, crashes, boot failures, etc are all likely. If you try this on your X13s, lemme know if it breaks.

## how do I use it?
[Get the recovery for Quartz from Google](https://dl.google.com/device/recovery/quartz-user/17068098/recovery.zip)

- ``git clone https://github.com/Inderix/googlebook-x13s.git``
- copy the ``quartz`` recovery into ``images/`` in the folder of the cloned repo
- build with ``./gbos-x13s-usb.sh --auto-fetch --build-kernel --output-img ./gbos-x13s-usb.img`` (this will use the downloaded recovery, and fetch the other components needed to assemble the X13s image)
- flash the output to a USB drive
- Boot on an X13s with Linux Boot enabled and Secure Boot disabled. (mash F12 and pick the USB drive)

From here, you can boot off the USB (unstable, slow, bad) or install to the internal NVMe drive (takes a while to install, erases your whole SSD, but is much more stable). Updates to drivers, hardware support, etc can be applied by re-running this script with the ``--update-usb`` flag against your USB, and then using the update option when booting the USB, which preserves user data on an internally installed system.

## updating
the resulting image from the installation process will include an additional application for self-updating the image. This is seperate from the Android system updater, in which this will allow you to patch the quartz image with the latest builds of the components in this repo, on-device, and install it.
You will need to download the Quartz image independently and provide it to the application to use it. 

the first boot after an update may take a long time! be patient, it will take roughtly 2-10 minutes to decompress some system components on first boot.