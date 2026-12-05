#!/bin/bash
# Builds build/Hub.app from the Swift package.
#   ./build.sh                                                        development build, signed ad hoc
#   HUB_VERSION=1.0.42 HUB_SIGN_IDENTITY=<name or SHA-1> ./build.sh   what CI runs
set -euo pipefail
cd "$(dirname "$0")"

VERSION="${HUB_VERSION:-0.0.0}"
APP="build/Hub.app"

swift build -c release --product Hub
BIN="$(swift build -c release --show-bin-path)"

rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources" "$APP/Contents/Library/LaunchAgents"
cp "$BIN/Hub" "$APP/Contents/MacOS/Hub"
sed -e "s/__VERSION__/$VERSION/g" -e "s/__BUILD__/${VERSION##*.}/g" Resources/Info.plist > "$APP/Contents/Info.plist"
cp Resources/com.matejgerek.hub.agent.plist "$APP/Contents/Library/LaunchAgents/"

if [[ ! -f build/AppIcon.icns || scripts/make_icon.swift -nt build/AppIcon.icns ]]; then
  rm -rf build/AppIcon.iconset
  swiftc -O scripts/make_icon.swift -o build/make_icon
  build/make_icon build/AppIcon.iconset
  iconutil -c icns build/AppIcon.iconset -o build/AppIcon.icns
fi
cp build/AppIcon.icns "$APP/Contents/Resources/AppIcon.icns"

codesign --force --sign "${HUB_SIGN_IDENTITY:--}" --identifier com.matejgerek.hub "$APP"
echo "Built $APP ($VERSION)"
