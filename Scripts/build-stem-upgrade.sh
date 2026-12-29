#!/bin/sh
# SPDX-License-Identifier: MIT
set -eu
project=$(cd "$(dirname "$0")/.." && pwd)
src="$project/Sources/FourFourRadio"
destination=${1:-"$project/dist"}
mkdir -p "$destination"
staging=$(mktemp -d "$destination/.upgrader.XXXXXX")
app="$staging/Stem Upgrade.app"
mkdir -p "$app/Contents/MacOS" "$app/Contents/Resources" "$project/.build/UpgradeModules"
swiftc -swift-version 5 -O -module-cache-path "$project/.build/UpgradeModules" \
    "$src/Audio/PCMReader.swift" "$src/Studio/StemSet.swift" "$src/Studio/StemBudget.swift" "$src/Studio/StemCache.swift" "$src/Studio/StemWorker.swift" \
    "$project/Tools/StemUpgrade/"*.swift -o "$app/Contents/MacOS/StemUpgrade"
cp "$project/Scripts/SeparateAudio.py" "$project/AppResources/DJHarness.icns" "$app/Contents/Resources/"
cat > "$app/Contents/Info.plist" <<'PLIST'
<?xml version="1.0" encoding="UTF-8"?>
<plist version="1.0"><dict>
<key>CFBundleName</key><string>Stem Upgrade</string>
<key>CFBundleIdentifier</key><string>org.djharness.stemupgrade</string>
<key>CFBundleVersion</key><string>1</string>
<key>CFBundleShortVersionString</key><string>1.0</string>
<key>CFBundlePackageType</key><string>APPL</string>
<key>CFBundleExecutable</key><string>StemUpgrade</string>
<key>CFBundleIconFile</key><string>DJHarness.icns</string>
<key>LSMinimumSystemVersion</key><string>15.0</string>
</dict></plist>
PLIST
plutil -lint "$app/Contents/Info.plist"
codesign --sign - "$app"
codesign --verify --deep --strict "$app"
if test -e "$destination/Stem Upgrade.app"; then
    mv "$destination/Stem Upgrade.app" "$staging/previous.app"
fi
mv "$app" "$destination/"
test -e "$staging/previous.app" || rmdir "$staging"
echo "Built $destination/Stem Upgrade.app"
