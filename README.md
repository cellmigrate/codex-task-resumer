# Codex Task Resumer

Native macOS menu bar watcher for Codex quota and resumable tasks.

It helps with a very specific pain: when a Codex goal stops because of quota, you can choose the threads you care about, and the app will resume them later with `codex exec resume` after quota comes back.

![Codex Task Resumer hero](assets/marketing/producthunt-hero.png)

## What It Does

- Shows Codex 5h, weekly, and credit status in the menu bar.
- Lists recent local Codex threads from your machine.
- Lets you manually watch only the threads you choose.
- Supports quick watch from the latest active threads or by thread ID.
- Resumes watched threads with:

```bash
codex exec resume <thread_id> "继续任务" --json
```

- Tracks each watched task as `waiting`, `queued`, `running`, `succeeded`, `failed`, or `rate_limited`.
- Keeps all tool state local. It does not write to Codex internal SQLite databases.

## Preview

![Dashboard](assets/marketing/screenshot-dashboard-anonymous.png)

![Watched queue](assets/marketing/screenshot-watched-queue-anonymous.png)

![Settings](assets/marketing/screenshot-settings-anonymous.png)

## Why This Exists

Codex can run long goals, but quota windows can interrupt them. The hard part is not only knowing when quota resets, but also remembering which thread should continue, what prompt should be sent, and avoiding a burst of resumes as soon as quota returns.

This app keeps that small operational loop local and visible.

## Requirements

- macOS 13 or newer
- Node.js 18 or newer
- Swift toolchain / Xcode Command Line Tools
- `sqlite3`
- Codex CLI installed and authenticated
- Local Codex data under `~/.codex`

Quota is read from `~/.codex/auth.json` and the ChatGPT usage endpoint when possible. If that fails, the helper falls back to Codex CLI `/status` parsing.

## Install

Clone the repo, then:

```bash
npm run init
npm run swift:build
npm run swift:open
```

The app bundle is built at:

```text
dist/CodexQuotaWatch.app
```

For quick CLI checks:

```bash
npm run quota
npm run tasks
npm run status
```

## Configuration

The first run creates:

```text
config/config.json
```

Default config:

```json
{
  "codexHome": "~/.codex",
  "pollIntervalSeconds": 300,
  "resumePrompt": "继续任务",
  "autoMonitorGoalStatuses": [],
  "watchedThreads": [],
  "maxConcurrentResumes": 1,
  "resumeSpacingMinutes": 3,
  "resetSafetyDelayMinutes": 3,
  "dryRun": false,
  "quotaSource": "auto",
  "recentActivitySource": "state"
}
```

Important fields:

- `resumePrompt`: prompt sent when resuming a thread.
- `watchedThreads`: manually watched threads. The app writes its own watch state separately.
- `autoMonitorGoalStatuses`: empty by default so only selected threads auto-resume. Set to `["usage_limited", "blocked"]` if you want automatic goal discovery.
- `maxConcurrentResumes`: defaults to `1`.
- `resumeSpacingMinutes`: defaults to `3` minutes between resume attempts.
- `resetSafetyDelayMinutes`: waits a little after the quota reset boundary.
- `dryRun`: when `true`, prints the resume command without running it.
- `quotaSource`: `auto`, `oauth`, or `cli`.

You can edit resume prompt, reset delay, task spacing, and refresh interval directly inside the menu bar app.

## Data Sources

The helper reads local Codex data:

- Quota: `~/.codex/auth.json` plus `https://chatgpt.com/backend-api/wham/usage`
- Quota fallback: starts Codex CLI and parses `/status`
- Threads: `~/.codex/state_5.sqlite`
- Goal status: `~/.codex/goals_1.sqlite`
- Recent activity: local thread state/log timestamps

The app does not treat recent log activity as an official running state. Labels such as `running_inferred`, `recent`, and `idle` are local inferences only.

## Commands

```bash
npm run init
npm run quota
npm run tasks
npm run status
npm run once
npm run watch
npm run swift:build
npm run swift:open
```

Direct helper usage:

```bash
node bin/watcher.mjs quota
node bin/watcher.mjs tasks
node bin/watcher.mjs status --json
node bin/watcher.mjs resume <thread_id>
node bin/watcher.mjs watch-thread <thread_id>
node bin/watcher.mjs unwatch-thread <thread_id>
```

Compatibility aliases are also available:

```bash
npm run codex-watch:quota
npm run codex-watch:tasks
npm run codex-watch:status
npm run codex-watch:once
npm run codex-watch
```

## Background Mode

To run the CLI watcher as a LaunchAgent:

```bash
bash scripts/install-launch-agent.sh
```

Logs:

```bash
tail -f ~/Library/Logs/codex-quota-watch.log
tail -f ~/Library/Logs/codex-quota-watch.err.log
```

Uninstall:

```bash
bash scripts/uninstall-launch-agent.sh
```

To start the native menu bar app on login:

```bash
bash scripts/install-swift-launch-agent.sh
```

## Privacy And Safety

- `config/config.json`, `state/`, `dist/`, and Swift build outputs are ignored by git.
- The app stores only its own watch/resume state.
- It does not modify Codex internal databases.
- It does not use UI automation by default.
- Quota endpoints and Codex CLI behavior are not official stable APIs, so the CLI fallback remains part of the design.

## Development

Validate the helper and build the app:

```bash
npm run validate
npm run swift:build
codesign --verify --deep --strict --verbose=2 dist/CodexQuotaWatch.app
```

The Swift UI lives in:

```text
swift-menu/Sources/CodexQuotaWatch/main.swift
```

The Node helper lives in:

```text
bin/watcher.mjs
```

## License

MIT
