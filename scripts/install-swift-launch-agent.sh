#!/usr/bin/env bash
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/../../.." && pwd)"
APP_DIR="$ROOT_DIR/tools/codex-quota-watch/dist/CodexQuotaWatch.app"
EXECUTABLE="$APP_DIR/Contents/MacOS/CodexQuotaWatch"
PLIST="$HOME/Library/LaunchAgents/com.local.codex-quota-watch-swift.plist"

if [ ! -x "$EXECUTABLE" ]; then
  "$ROOT_DIR/tools/codex-quota-watch/scripts/build-swift-app.sh" >/dev/null
fi

mkdir -p "$HOME/Library/LaunchAgents" "$HOME/Library/Logs"

cat > "$PLIST" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN"
  "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>Label</key>
  <string>com.local.codex-quota-watch-swift</string>
  <key>ProgramArguments</key>
  <array>
    <string>$EXECUTABLE</string>
  </array>
  <key>RunAtLoad</key>
  <true/>
  <key>KeepAlive</key>
  <true/>
  <key>StandardOutPath</key>
  <string>$HOME/Library/Logs/codex-quota-watch-swift.log</string>
  <key>StandardErrorPath</key>
  <string>$HOME/Library/Logs/codex-quota-watch-swift.err.log</string>
  <key>WorkingDirectory</key>
  <string>$ROOT_DIR</string>
</dict>
</plist>
PLIST

launchctl unload "$PLIST" >/dev/null 2>&1 || true
launchctl load "$PLIST"
echo "Installed and started: $PLIST"
