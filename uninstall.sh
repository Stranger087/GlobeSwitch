#!/bin/bash
# Removes GlobeSwitch. Afterwards set System Settings → Keyboard →
# "Press 🌐 key to" back to "Change Input Source".
set -uo pipefail
LABEL=local.globeswitch
launchctl bootout "gui/$(id -u)/$LABEL" 2>/dev/null
rm -f "$HOME/Library/LaunchAgents/$LABEL.plist"
rm -rf "$HOME/Applications/GlobeSwitch.app"
tccutil reset ListenEvent "$LABEL" >/dev/null 2>&1
echo "GlobeSwitch removed"
