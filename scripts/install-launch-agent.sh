#!/usr/bin/env bash
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/../../.." && pwd)"
TOOL_DIR="$ROOT_DIR/tools/codex-quota-watch"
CONFIG_FILE="$TOOL_DIR/config/config.json"
PLIST="$HOME/Library/LaunchAgents/com.local.codex-quota-watch.plist"

if [ ! -f "$CONFIG_FILE" ]; then
  cp "$TOOL_DIR/config/config.example.json" "$CONFIG_FILE"
fi

mkdir -p "$HOME/Library/LaunchAgents" "$HOME/Library/Logs"

cat > "$PLIST" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN"
  "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>Label</key>
  <string>com.local.codex-quota-watch</string>
  <key>ProgramArguments</key>
  <array>
    <string>/usr/bin/env</string>
    <string>node</string>
    <string>$TOOL_DIR/bin/watcher.mjs</string>
    <string>watch</string>
    <string>--config</string>
    <string>$CONFIG_FILE</string>
  </array>
  <key>RunAtLoad</key>
  <true/>
  <key>KeepAlive</key>
  <true/>
  <key>StandardOutPath</key>
  <string>$HOME/Library/Logs/codex-quota-watch.log</string>
  <key>StandardErrorPath</key>
  <string>$HOME/Library/Logs/codex-quota-watch.err.log</string>
  <key>WorkingDirectory</key>
  <string>$ROOT_DIR</string>
</dict>
</plist>
PLIST

launchctl unload "$PLIST" >/dev/null 2>&1 || true
launchctl load "$PLIST"
echo "Installed and started: $PLIST"
echo "Logs:"
echo "  $HOME/Library/Logs/codex-quota-watch.log"
echo "  $HOME/Library/Logs/codex-quota-watch.err.log"
