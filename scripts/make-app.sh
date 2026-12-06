#!/bin/bash
# Builds Fotosort.app: a release build of the FotosortApp executable target,
# wrapped in the minimal bundle structure macOS needs to launch it as a real
# .app (Info.plist + an ad-hoc code signature). Never touches anything under
# Sources/ or the user's photo library — this is packaging only.
set -euo pipefail

cd "$(dirname "$0")/.."

swift build -c release

APP="build/Fotosort.app"
rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS"

cp .build/release/FotosortApp "$APP/Contents/MacOS/Fotosort"

# App icon (Finder, Dock, Launchpad) from the committed 1024px PNG;
# regenerate that with scripts/make-icon.swift.
mkdir -p "$APP/Contents/Resources"
ICONSET="$(mktemp -d)/AppIcon.iconset"
mkdir "$ICONSET"
for px in 16 32 128 256 512; do
  sips -z $px $px scripts/AppIcon.png --out "$ICONSET/icon_${px}x${px}.png" >/dev/null
  sips -z $((px * 2)) $((px * 2)) scripts/AppIcon.png --out "$ICONSET/icon_${px}x${px}@2x.png" >/dev/null
done
iconutil -c icns "$ICONSET" -o "$APP/Contents/Resources/AppIcon.icns"

cat > "$APP/Contents/Info.plist" <<'PLIST'
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>CFBundleName</key><string>Fotosort</string>
  <key>CFBundleDisplayName</key><string>Fotosort</string>
  <key>CFBundleIdentifier</key><string>local.fotosort</string>
  <key>CFBundleVersion</key><string>1.0</string>
  <key>CFBundleShortVersionString</key><string>1.0</string>
  <key>CFBundleExecutable</key><string>Fotosort</string>
  <key>CFBundlePackageType</key><string>APPL</string>
  <key>CFBundleIconFile</key><string>AppIcon</string>
  <key>LSApplicationCategoryType</key><string>public.app-category.photography</string>
  <key>LSMinimumSystemVersion</key><string>26.0</string>
  <key>NSHighResolutionCapable</key><true/>
  <key>NSDesktopFolderUsageDescription</key>
  <string>Fotosort reorganizes the photo library folder you choose.</string>
  <key>NSRemovableVolumesUsageDescription</key>
  <string>Fotosort reorganizes the photo library on the drive you choose.</string>
</dict>
</plist>
PLIST

codesign --force --deep --sign - "$APP"
echo "Built $APP"
