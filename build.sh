#!/bin/bash
set -euo pipefail
command -v xcodegen >/dev/null || brew install xcodegen
xcodegen generate
xcodebuild -project Jarvis.xcodeproj -scheme Jarvis -configuration Release -destination 'generic/platform=iOS' -derivedDataPath build CODE_SIGNING_ALLOWED=NO build
app=build/Build/Products/Release-iphoneos/Jarvis.app
test -x "$app/Jarvis"
/usr/libexec/PlistBuddy -c 'Print :NSMicrophoneUsageDescription' "$app/Info.plist"
tmp=$(mktemp -d)
mkdir "$tmp/Payload"
cp -R "$app" "$tmp/Payload/"
out="$PWD/Jarvis.ipa"
(cd "$tmp" && /usr/bin/ditto -c -k --keepParent Payload "$out")
unzip -tq "$out"
