#!/bin/bash
# Builds build/GlobeSwitch.app (universal arm64 + x86_64, ad-hoc signed).
set -euo pipefail
cd "$(dirname "$0")"
APP=build/GlobeSwitch.app
rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS" build/obj
cp Info.plist "$APP/Contents/Info.plist"
for arch in arm64 x86_64; do
    swiftc -O -swift-version 5 -target "$arch-apple-macos13" main.swift \
        -framework Carbon -framework IOKit -o "build/obj/GlobeSwitch-$arch"
done
lipo -create -output "$APP/Contents/MacOS/GlobeSwitch" build/obj/GlobeSwitch-arm64 build/obj/GlobeSwitch-x86_64
codesign --force --sign - --identifier local.globeswitch "$APP"
echo "built $APP"
