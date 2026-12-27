#!/bin/bash
set -euo pipefail
APP="/Applications/Lid Agent.app"
[ -x "$APP/Contents/MacOS/lidagent" ] || { echo "Lid Agent is not installed."; exit 1; }
"$APP/Contents/MacOS/lidagent" uninstall
rm -rf "$APP"
echo "Removed $APP"
