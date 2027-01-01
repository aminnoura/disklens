# DiskLens

A native macOS app that shows what is using your disk space and helps you clear it.

![A sunburst chart of a disk, with folders as rings and the largest items labelled](docs/sunburst.png)

## Install

1. Download the zip from the [latest release](https://github.com/aminnoura/disklens/releases/latest).
2. Unzip it and move **DiskLens** to your Applications folder.
3. Open it and start a scan.

Requires macOS 14 or later, on Apple Silicon or Intel. Releases are signed and notarized by Apple.

## Features

- **Explore** a disk or folder as a sunburst, treemap or list
- **Largest files and folders**, plus large files you haven't used in a long time
- **Categories** such as videos, apps and developer files
- **Duplicates**, compared by content (SHA-256), not by name
- **Cleanup suggestions** for caches, build folders, old downloads, simulators and more, each labelled by risk
- **Empty folders**
- **Android phones**: see what uses space on a connected phone, and copy, rename or delete files on it
- **iPhones and iPads** (new, not yet tried with a real device): see which photos and videos use space, copy them to your Mac and delete them
- Export of file lists to CSV

**Treemap:** every file and folder drawn by size

![A treemap of the same disk, with larger files shown as larger boxes](docs/treemap.png)

**Cleanup suggestions:** labelled by how safe they are to remove

![A list of cleanup suggestions, each marked "Safe to remove" or "Review first"](docs/cleanup.png)

## Full Disk Access

DiskLens works without it, but macOS then hides some folders, such as Mail, Messages and Safari data. Their space still shows up, as "System & unreadable".

To include them, turn on DiskLens in **System Settings → Privacy & Security → Full Disk Access**, then reopen the app.

## Scanning

- Scans run in the background. The first results appear within seconds and fill in while you use the app.
- Scans are saved. When you open a disk again, DiskLens asks macOS what changed since then and reads only those folders.
- While a disk is open, DiskLens follows changes made by you or other apps and updates its numbers.
- Disks in formats such as exFAT lose their record of changes when they are disconnected. DiskLens then compares the used space, and scans again only if it doesn't add up. A change that leaves the used space the same, such as renaming files on another computer, can be missed.

To read everything again, choose **File → Full Rescan** (⇧⌘R).

## Android phones

DiskLens can show what uses space in a phone's shared storage and on its SD card. You can also copy files in both directions, rename them, add folders and delete. Quick Look and opening a file use a temporary copy on your Mac, which is removed when DiskLens quits.

1. Install Google's Android Platform Tools, for example with `brew install android-platform-tools`.
2. On the phone, turn on **USB debugging** in Developer options.
3. Connect the phone, unlock it and allow debugging for this Mac. Then choose it in the disk menu.

- Android doesn't let other programs list the files inside apps, so their space shows as "Apps, app data and system". **Apps** lists the size of each app, as last measured by Android, and can uninstall those you added yourself, including their data.
- Phones have no Trash that DiskLens can use, so deleting is permanent. **Copy to Mac, Then Delete** compares every copy with its original first and keeps files that don't match.
- Copying never replaces existing files.
- Android's own folders, such as DCIM and Download, can't be deleted or renamed, only what's in them.
- Changes made on the phone itself can't be followed, so it is scanned again each time you open it.
- Duplicates are compared on the phone itself.
- Cleanup suggestions cover app caches in shared storage, thumbnails, the phone's trash, old downloads, app installers and large files in chat apps. Chat backups are never suggested.

## iPhones and iPads

Connect the iPhone with a cable, unlock it and tap **Trust**. Then choose it in the disk menu. DiskLens can list its photos and videos by size, preview them, copy the originals to your Mac and delete them.

- This is new and has only been tested with a simulated iPhone. Keep a backup of anything important.
- Apple only gives other programs access to photos and videos, so chats, caches and files inside apps can't be shown or removed.
- If the iPhone uses iCloud Photos, it usually doesn't let other devices delete photos. Those whose originals are only in iCloud may be missing from the list.
- Deleting can't be undone. The parts of a photo, such as its edit or the video of a Live Photo, are deleted together. **Copy to Mac, Then Delete** compares every byte with the original first.
- App sizes, uninstalling and the iPhone's free space need the free tool `ideviceinstaller`, which isn't made by Apple. Install it with `brew install ideviceinstaller`.

## Privacy

DiskLens makes no network connections itself. If Android's `adb` tool is installed, DiskLens uses it to look for phones, and `adb` runs its own background service on your Mac. iPhones are reached through macOS itself and, if installed, `ideviceinstaller` and its companion tools. Scan results are saved only on your Mac, in `~/Library/Application Support/DiskLens`.

## Deleting files

- Nothing is removed until you confirm it.
- Files go to the Trash by default, and you can undo the last move.
- Permanent deletion is a separate choice with a second confirmation.
- Key system folders, and main folders such as Documents and Library, can't be removed.

Suggestions are only suggestions, even those marked safe. Check the list before you confirm, and keep a backup.

## Build from source

Needs a recent version of Xcode with Swift 6 or later.

```sh
swift test               # run the tests
scripts/build-app.sh     # build DiskLens.app for this Mac
```

`scripts/release.sh` builds the signed and notarized universal version. It needs a Developer ID certificate; see the comments in the script.

## Licence

[MIT](LICENSE)
