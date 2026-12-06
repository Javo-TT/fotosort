# Fotosort

Fotosort is a native macOS app for organizing photo and video folders in place. It reads EXIF and QuickTime metadata, shows exactly what it plans to move, and journals each move for recovery and undo.

## What it does

- Sorts media into year/month/camera folders or a flat year layout, with optional folders by media type and configurable filenames.
- Keeps Live Photo pairs and sidecar files together, separates editor exports, and flags unreadable files, missing metadata, and naming collisions for review.
- Moves duplicates into `_duplicates/` and emptied source folders into `_archive/` rather than deleting them.
- Lets you preview the plan before applying it, then resume or undo an interrupted run.

## Build from source

Requires macOS 26 or later and Xcode or Command Line Tools with a macOS 26 SDK or newer.

```sh
./scripts/make-app.sh
open build/Fotosort.app
```

To build a local drag-to-Applications installer, run `./scripts/make-dmg.sh`. The app bundle is signed ad hoc for local use, not notarized for distribution.

## Use it

1. Choose a folder that contains media files. Fotosort does not enter Apple Photos library packages.
2. Scan the folder, pick a layout, and review the plan. Scanning does not move your files.
3. Apply the plan when you’re happy with it. Files move on the same volume; Fotosort does not create backup copies.
4. Use Undo to reverse a run, or open recovery when Fotosort reports an interrupted run.

**Back up irreplaceable files and try a small, disposable copy first.** A journal helps recover moves; it cannot protect against drive failure. The app writes its journal and scan cache locally.

## Tests

```sh
swift test
```

The metadata and end-to-end tests use generated samples. The exFAT integration tests create and mount their own temporary disk images.
