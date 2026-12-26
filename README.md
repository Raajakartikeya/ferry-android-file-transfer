<p align="center"><img src="docs/images/icon.png" width="128" alt="Ferry app icon"></p>

<h1 align="center">Ferry: Android file transfer for Mac</h1>

<p align="center">Copy files between an Android phone and a Mac, in both directions, over USB or Wi-Fi.<br>Nothing to install on the phone.</p>

<p align="center"><a href="https://github.com/Raajakartikeya/ferry-android-file-transfer/releases/latest/download/Ferry.dmg"><b>Download Ferry for Mac</b></a> · macOS 14 or later · Apple silicon and Intel</p>

![Ferry showing an Android phone's folders on a Mac](docs/images/usb.jpg)

Ferry is a free, native Mac app for moving photos, videos, music and documents between Android and macOS. Use it as an alternative to Android File Transfer, or when you don't have a cable.

## Features

- **USB transfer:** browse the phone's storage on your Mac, and copy files and whole folders both ways.
- **Wi-Fi transfer:** scan a QR code and send or download files in the phone's own browser.
- **No phone app:** USB uses Android's built-in File transfer (MTP) mode. No developer options, USB debugging or adb.
- **Never overwrites:** a second `photo.jpg` becomes `photo (1).jpg`.
- **Private:** files go straight between your phone and your Mac. No account, no cloud, no tracking.

## Install

1. [Download Ferry.dmg](https://github.com/Raajakartikeya/ferry-android-file-transfer/releases/latest/download/Ferry.dmg), open it and drag **Ferry** to **Applications**.
2. Open Ferry. macOS will say it can't verify the app, because Ferry isn't notarized by Apple yet. Close that message.
3. Go to **System Settings > Privacy & Security**, scroll down and click **Open Anyway** next to Ferry. You only need to do this once.

If you'd rather not run an app Apple hasn't checked, you can [build it from source](#build-from-source). Each release also lists a SHA-256 checksum for the download.

## Transfer files over USB

1. **Open Ferry first**, then plug in the phone and unlock it.
2. Tap the USB notification on the phone and choose **File transfer**.
3. Select items and click **Copy to Mac**, or use **Add Files…** or drag files in to copy to the phone.

## Transfer files over Wi-Fi

<img src="docs/images/wifi-phone.png" width="260" align="right" alt="Ferry's page in an Android phone's browser, with a button to send files to the Mac">

1. Put the phone and the Mac on the same network.
2. In Ferry, choose **Wi-Fi > Turn On**, then scan the QR code with the phone's camera.
3. On the phone, tap **Send files to Mac**, or download the files you added in Ferry. Folders are sent as zip files.

The address contains a random code that changes each time you turn Wi-Fi on. The connection isn't encrypted, so use a network you trust.

<br clear="right">

## Troubleshooting

**Ferry says to unplug the phone and plug it in again.** Only one program can use a phone at a time, and macOS's photo importer opens every phone that is plugged in. Leave Ferry open and replug the phone, so Ferry reaches it first. The importer also takes over as soon as you quit Ferry. If the message comes back, restart the phone.

**Android File Transfer keeps taking the phone.** It starts a background agent at login. Ferry offers to quit it. To stop it for good, remove it in **System Settings > General > Login Items**.

**The phone is connected but no files show.** Unlock the phone, then choose **File transfer** in its USB notification. Some cables only charge, so try another cable too.

**The Wi-Fi page doesn't open.** Check that the macOS firewall allows Ferry, and that the network isn't a guest network that keeps devices apart.

## FAQ

**Does it work with Samsung, Pixel, OnePlus, Xiaomi and other phones?** It uses MTP, the standard file transfer mode on Android, so it should. So far USB has been tested on one real phone, a Nothing A009P. Please [report how yours does](https://github.com/Raajakartikeya/ferry-android-file-transfer/issues).

**Does it work on Intel Macs?** The download includes an Intel version, but it hasn't been tested on an Intel Mac yet.

**How fast is it?** About 33 MB/s over USB with the phone above. It depends on the phone and cable.

**Can I see WhatsApp or other app data?** Only what the app keeps in shared storage. Android doesn't show apps' private data over USB.

**Can I undo a delete?** No. Deleting something on the phone is permanent.

## Build from source

Needs macOS 14 or later and Apple's Command Line Tools (`xcode-select --install`). Xcode isn't required.

```bash
./scripts/build-app.sh
```

This creates `build/Ferry.app`. `./scripts/release.sh` builds the disk image for Apple silicon and Intel, and `./scripts/test.sh` runs the tests.

| Folder | Contents |
| --- | --- |
| `Sources/MTPKit` | USB access, the MTP protocol and the file copier |
| `Sources/WebShare` | The web server and the page shown on the phone |
| `Sources/Ferry` | The Mac app, in SwiftUI |

To try the interface without a phone, start a debug build with a simulated one:

```bash
./scripts/build-app.sh debug && open -n build/debug/Ferry.app --args --demo
```

## License

[MIT](LICENSE). You can use, change and share Ferry, including commercially, as long as you keep the license notice.

---

Ferry is an independent project, not affiliated with Google or Apple. Android is a trademark of Google LLC.
