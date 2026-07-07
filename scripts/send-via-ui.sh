#!/usr/bin/env bash
set -euo pipefail

THREAD_ID="${1:-}"
PROMPT="${2:-继续任务}"
DELAY_SECONDS="${3:-1.5}"

if [ -z "$THREAD_ID" ]; then
  echo "Usage: send-via-ui.sh <thread-id> [prompt] [delay-seconds]" >&2
  exit 2
fi

open "codex://threads/$THREAD_ID"

osascript "$(
  dirname "$0"
)/send-via-ui.applescript" "$PROMPT" "$DELAY_SECONDS"
