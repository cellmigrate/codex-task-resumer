#!/usr/bin/env bash
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/../../.." && pwd)"
APP_DIR="$ROOT_DIR/tools/codex-quota-watch/dist/CodexQuotaWatch.app"
EXECUTABLE="$APP_DIR/Contents/MacOS/CodexQuotaWatch"

if [ ! -x "$EXECUTABLE" ]; then
  "$ROOT_DIR/tools/codex-quota-watch/scripts/build-swift-app.sh" >/dev/null
fi

LOG_FILE="${TMPDIR:-/tmp}/codex-quota-watch-app.log"

nohup "$EXECUTABLE" >"$LOG_FILE" 2>&1 &
echo "CodexQuotaWatch started: $!"
echo "Log: $LOG_FILE"
