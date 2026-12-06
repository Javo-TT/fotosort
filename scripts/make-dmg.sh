#!/bin/bash
# Builds build/Fotosort.dmg: open it, drag Fotosort onto Applications, and it
# shows up in Launchpad. Builds the app first via make-app.sh.
set -euo pipefail

cd "$(dirname "$0")/.."

./scripts/make-app.sh

STAGE="$(mktemp -d)"
cp -R build/Fotosort.app "$STAGE/"
ln -s /Applications "$STAGE/Applications"

DMG="build/Fotosort.dmg"
rm -f "$DMG"
hdiutil create -volname Fotosort -srcfolder "$STAGE" -fs HFS+ -format UDZO "$DMG" >/dev/null
echo "Built $DMG"
