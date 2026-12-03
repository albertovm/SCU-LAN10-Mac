#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")"
mkdir -p build
swiftc -O -target arm64-apple-macos13.0 -module-cache-path build/module-cache \
  -parse-as-library Remote.swift SettingEmbedded.swift \
  -o build/LAN10RemoteNative
APP="build/SCU-LAN10 Remote.app"
mkdir -p "$APP/Contents/MacOS"
cp build/LAN10RemoteNative "$APP/Contents/MacOS/LAN10RemoteNative"
cp Info.plist "$APP/Contents/Info.plist"
codesign --force --deep --sign - "$APP"
echo "Created $APP"
