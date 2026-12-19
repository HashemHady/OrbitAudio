#!/bin/bash
# Build an ad-hoc signed release DMG in build/.
set -euo pipefail
cd "$(dirname "$0")/.."
xcodebuild -project OrbitAudio.xcodeproj -scheme OrbitAudio -configuration Release \
  -derivedDataPath build/DerivedData CODE_SIGN_IDENTITY=- DEVELOPMENT_TEAM= build
app="build/DerivedData/Build/Products/Release/Orbit Audio.app"
codesign --verify --strict "$app"
version=$(plutil -extract CFBundleShortVersionString raw "$app/Contents/Info.plist")
folder=$(mktemp -d "$PWD/build/dmg.XXXXXXXX")
ditto --noextattr --noqtn "$app" "$folder/Orbit Audio.app"
ln -s /Applications "$folder/Applications"
cp LICENSE AutoEq-LICENSE "$folder/"
dmg="build/Orbit-Audio-$version-arm64.dmg"
hdiutil create -ov -volname "Orbit Audio" -srcfolder "$folder" -format UDZO -fs HFS+ "$dmg"
hdiutil verify "$dmg"
shasum -a 256 "$dmg"
