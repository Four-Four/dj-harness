#!/bin/sh
set -eu
cd "$(dirname "$0")/.."
swift build -j 4 -c release --product DJHarness
bin=$(swift build -c release --show-bin-path)
build=$(/usr/libexec/PlistBuddy -c 'Print CFBundleVersion' AppResources/Info.plist)
mkdir -p dist
stage=$(mktemp -d "$PWD/dist/build-$build.XXXXXX")
app="$stage/DJ Harness.app"
sh Scripts/stage-app.sh "$bin/DJHarness" "$app"
cp Sources/RadioBackend/DemucsWorker.py "$app/Contents/Resources/"
codesign --sign - "$app"
codesign --verify --deep --strict "$app"
"$app/Contents/MacOS/DJHarness" --self-test
printf 'Created %s\n' "$app"
