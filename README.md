# Ferry

A Mac app that copies files between an Android phone and a Mac, in both directions, over a USB cable or Wi-Fi. Nothing needs to be installed on the phone.

## Build

Needs macOS 14 or later and Apple's Command Line Tools (`xcode-select --install`). Xcode isn't required.

```bash
./scripts/build-app.sh
```

This creates `build/Ferry.app`. Drag it to Applications if you want to keep it there. The app is signed for local use only, so other Macs will warn about it until it's signed with an Apple Developer ID and notarized.

## USB

1. Plug the phone in and unlock it.
2. Tap the USB notification on the phone and choose **File transfer**.
3. Browse the phone in Ferry. Select items and click **Copy to Mac**, or use **Add Files…** or drag files in to copy to the phone.

Only one program can use a phone at a time:

- **Android File Transfer** starts a background agent that takes the phone as soon as it's plugged in. Ferry offers to quit it. It comes back at the next login unless you remove it in System Settings > General > Login Items.
- **macOS's photo importer** (`ptpcamerad`) opens every phone that is plugged in. Ferry takes the phone first if it's already open, so **open Ferry before plugging in the phone**. If the importer got there first, unplug the phone and plug it in again with Ferry open. The importer also takes over as soon as you quit Ferry.

## Wi-Fi

1. Put the phone and the Mac on the same network.
2. In Ferry, choose **Wi-Fi** > **Turn On**, then scan the QR code with the phone's camera.
3. On the phone, tap **Send files to Mac**, or download the files you added in Ferry. Folders are sent as zip files.

The address contains a random code that changes each time you turn Wi-Fi on. The connection isn't encrypted, so use a network you trust. If the page doesn't open, check that the macOS firewall allows Ferry and that the network isn't a guest network that keeps devices apart.

## Good to know

- Existing files are never replaced. A second `photo.jpg` becomes `photo (1).jpg`.
- Deleting something on the phone can't be undone.
- Android only shows shared storage over USB, so apps' private data isn't visible.

## Development

| Folder | Contents |
| --- | --- |
| `Sources/MTPKit` | USB access, the MTP protocol and the file copier |
| `Sources/WebShare` | The web server and the page shown on the phone |
| `Sources/Ferry` | The Mac app |

```bash
./scripts/test.sh
```

To try the interface without a phone, make a debug build and start it with a simulated one:

```bash
./scripts/build-app.sh debug && open -n build/debug/Ferry.app --args --demo
```
