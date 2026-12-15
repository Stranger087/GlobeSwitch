#!/bin/bash
# Installs GlobeSwitch.app to ~/Applications and a LaunchAgent that starts it at login.
# Extra args are passed to the helper, e.g. ./install.sh --debug
set -euo pipefail
cd "$(dirname "$0")"
LABEL=local.globeswitch
DEST="$HOME/Applications/GlobeSwitch.app"
PLIST="$HOME/Library/LaunchAgents/$LABEL.plist"
EXTRA=""
for arg in "$@"; do EXTRA+="        <string>$arg</string>"$'\n'; done

BIN=build/GlobeSwitch.app/Contents/MacOS/GlobeSwitch
if [ ! -f "$BIN" ] || [ main.swift -nt "$BIN" ] || [ Info.plist -nt "$BIN" ]; then ./build.sh; fi
launchctl bootout "gui/$(id -u)/$LABEL" 2>/dev/null || true
mkdir -p "$HOME/Applications" "$HOME/Library/LaunchAgents"
rm -rf "$DEST"
cp -R build/GlobeSwitch.app "$DEST"

cat > "$PLIST" <<EOF
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>Label</key>
    <string>$LABEL</string>
    <key>ProgramArguments</key>
    <array>
        <string>$DEST/Contents/MacOS/GlobeSwitch</string>
$EXTRA    </array>
    <key>AssociatedBundleIdentifiers</key>
    <string>$LABEL</string>
    <key>RunAtLoad</key>
    <true/>
    <key>KeepAlive</key>
    <true/>
    <key>ProcessType</key>
    <string>Interactive</string>
</dict>
</plist>
EOF

launchctl bootstrap "gui/$(id -u)" "$PLIST"
echo "installed $DEST, agent $LABEL loaded"
