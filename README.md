# Latent

Gets deleted photos and videos back from camera cards. A free, open source Mac app.

![Photos found on a card whose file lists were destroyed](docs/screenshots/01-results.jpg)

A card does not wipe a photo when you delete it. It only marks the space as free, and the picture stays there until something new is written over it. Latent reads the whole card, finds those pictures, shows them to you, and saves the ones you choose to your Mac.

**Stop using the card first.** Every new photo can replace an old one.

## Install

[Download Latent for Mac](https://github.com/navingamage/latent/releases/latest/download/Latent.dmg), open the disk image and drag Latent to Applications. Do not save the download to the card you are recovering from. You need macOS 14 or later, on Apple silicon or Intel. The app is signed by Antipode Technologies Inc. and notarized by Apple.

macOS asks for an administrator's password when you scan a card, because reading a whole card needs one. macOS shows that window, and Latent never sees the password.

Latent does not check for updates. New versions are on the [releases page](https://github.com/navingamage/latent/releases). There is help at [latent.antipodetech.com](https://latent.antipodetech.com/support).

## What it does

- Finds photos and videos that were deleted, lost when the card was formatted, or stuck on a card your Mac cannot open.
- Shows every picture before you save it, and plays videos straight from the card.
- Brings back the original names and folders when the card still has them.
- Tells you which files are complete and which are damaged. JPEGs are decoded from start to end to find out.
- Copies a failing card to a file, so you can put the card away and scan the copy.
- Only reads the card. macOS hands it over in a form that cannot be written to.
- Works on your Mac alone. It makes no network connections.

It reads FAT16, FAT32 and exFAT cards, which is what cameras, drones and phones use, and it looks for these formats:

| | |
| --- | --- |
| Photos | JPEG, HEIC, AVIF, PNG, GIF, WebP, TIFF |
| Raw photos | CR2, CR3, NEF, ARW, DNG, RAF, ORF, RW2, PEF, SRW |
| Videos | MP4, MOV, AVI, MTS |

## What it cannot do

- **Bring back what was written over.** No app can.
- **Recover your Mac's own drive.** The built-in drive clears deleted files almost at once. Look in Recently Deleted in Photos, in the Trash, and in Time Machine.
- **Other drives and other kinds of file.** This version is for camera cards and USB sticks, and for photos and videos.
- **Undo a full erase.** Some cameras offer a low-level format, which really does wipe the card.
- **Put every scattered file back together.** A file stored in several pieces can come back damaged once it has been deleted from a FAT32 card. Long videos are the most likely to suffer.
- **Finish a broken recording.** A video that stopped when the battery died may not play.

Raw photos and videos have no built-in way to check every byte, so Latent says they look complete and does not promise it.

## What has been tested

The tests make cards as disk images, fill them, erase or format them, and compare every recovered file with the original byte for byte. They also check that a scan leaves the card image unchanged, that photos which were partly written over are never called complete, that a file crossing an unreadable patch is reported as damaged, and that corrupted cards do not crash the app.

The password step was tried in the signed app, with a locked disk image in place of a card.

Not tested yet: a physical card in a card reader, a card that is really failing, and raw or MTS files from real cameras. If you try one of those, please open an issue and say how it went.

## Build it

You need a Mac with macOS 14 or later, Xcode 26 or later, and XcodeGen.

```bash
brew install xcodegen
```

```bash
make run
```

To run the tests:

```bash
make test-all
```

## How it is put together

- `Sources/LatentCore` is the engine: the card's file lists, the search, the checks for each format, and saving. It uses nothing outside macOS.
- `App/Latent` is the app.
- `Tests/LatentCoreTests` and `App/LatentTests` are the tests.

## Licence

MIT. See [LICENSE](LICENSE).
