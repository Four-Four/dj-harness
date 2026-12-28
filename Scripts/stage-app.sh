#!/bin/sh
# Both builds use the same app metadata, icon, executable layout and resources.
set -eu
binary=$1
app=$2
project=$(cd "$(dirname "$0")/.." && pwd)
resources="$app/Contents/Resources"
mkdir -p "$app/Contents/MacOS" "$resources"
cp "$binary" "$app/Contents/MacOS/DJHarness"
cp "$project/AppResources/Info.plist" "$app/Contents/"
cp "$project/AppResources/DJHarness.icns" "$project/Scripts/SeparateAudio.py" "$resources/"
cp -R "$project/Sources/FourFourRadio/SetNotes" "$resources/"
cp "$project/Vendor/SQLCipher/LICENSE.txt" "$project/Vendor/SQLCipher/SQLITE_LICENSE.md" \
   "$project/LICENSE" "$project/NOTICE" "$resources/"
