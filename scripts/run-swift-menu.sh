#!/usr/bin/env bash
set -euo pipefail

TOOL_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
APP_DIR="$TOOL_DIR/dist/CodexQuotaWatch.app"
EXECUTABLE="$APP_DIR/Contents/MacOS/CodexQuotaWatch"

if [ ! -x "$EXECUTABLE" ]; then
  "$TOOL_DIR/scripts/build-swift-app.sh" >/dev/null
fi

open -n "$APP_DIR"
echo "CodexQuotaWatch launch requested via LaunchServices"
