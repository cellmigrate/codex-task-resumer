# Codex Task Resumer

一个本机 macOS 菜单栏小工具，用来监控 Codex 额度、列出本机 thread/goal，并在额度恢复后自动执行：

```bash
codex exec resume <thread_id> "继续任务" --json
```

它不会写 Codex 内部 SQLite，只把自己的 watch 状态写到：

```text
tools/codex-quota-watch/state/
```

## 数据来源

真实读取：

- 额度：优先读 `~/.codex/auth.json`，请求 `https://chatgpt.com/backend-api/wham/usage`
- 额度兜底：OAuth 失败时启动 Codex CLI，发送 `/status` 并解析输出
- thread 列表：读 `~/.codex/state_5.sqlite` 的未归档 `threads`
- goal 状态：读 `~/.codex/goals_1.sqlite` 的 `thread_goals`
- 最近活动：读 `~/.codex/logs_2.sqlite` 的最后日志时间

明确不伪装：

- `recentActivity = running_inferred/recent/idle/unknown` 只来自日志时间，不是 Codex 官方 active/idle 状态。
- rollout 里的旧 `rate_limits` 只适合作为历史事件，不再被当成当前真实恢复时间。

## 命令

```bash
npm run codex-watch:quota
npm run codex-watch:tasks
npm run codex-watch:status
npm run codex-watch:once
npm run codex-watch
npm run codex-watch:swift:build
npm run codex-watch:swift:open
```

常用直接命令：

```bash
node tools/codex-quota-watch/bin/watcher.mjs quota
node tools/codex-quota-watch/bin/watcher.mjs tasks
node tools/codex-quota-watch/bin/watcher.mjs status --json
node tools/codex-quota-watch/bin/watcher.mjs resume <thread_id>
node tools/codex-quota-watch/bin/watcher.mjs watch-thread <thread_id>
node tools/codex-quota-watch/bin/watcher.mjs unwatch-thread <thread_id>
```

## 配置

复制默认配置：

```bash
cp tools/codex-quota-watch/config/config.example.json tools/codex-quota-watch/config/config.json
```

默认配置：

```json
{
  "codexHome": "~/.codex",
  "pollIntervalSeconds": 300,
  "resumePrompt": "继续任务",
  "autoMonitorGoalStatuses": ["usage_limited", "blocked"],
  "watchedThreads": [],
  "maxConcurrentResumes": 1,
  "resumeSpacingMinutes": 3,
  "resetSafetyDelayMinutes": 3,
  "dryRun": false,
  "quotaSource": "auto"
}
```

关键行为：

- `autoMonitorGoalStatuses`: 默认自动监控 `usage_limited` 和 `blocked` goal。
- `watchedThreads`: 手动指定要监控的 thread；菜单里也可以 Watch/Stop Watching。
- `maxConcurrentResumes`: 默认一次只启动 1 个 resume。
- `resumeSpacingMinutes`: 多个任务排队时默认间隔 3 分钟。
- `resetSafetyDelayMinutes`: reset 后默认再等 3 分钟，避开边界误差。
- `dryRun`: 设为 `true` 时只输出将执行的 resume 命令，不真实续跑。
- `quotaSource`: `auto`、`oauth` 或 `cli`。

## Swift 菜单栏

构建并打开：

```bash
npm run codex-watch:swift:build
npm run codex-watch:swift:open
```

生成位置：

```text
tools/codex-quota-watch/dist/CodexQuotaWatch.app
```

菜单结构：

- `Quota`: 展示 5h / weekly / credits、reset 时间、数据源或错误。
- `Watched Tasks`: 展示自动监控和手动监控的 thread。
- `Recent Tasks`: 展示最近 10 个未归档 thread。
- `Actions`: Refresh、Search Thread、Open Config、Open State Folder、Quit。

每个任务支持：

- `Resume Now`
- `Watch Thread` / `Stop Watching`
- `Copy Thread ID`
- `Open in Codex`

菜单栏标题：

- `Codex 28%`: 5h 剩余额度。
- `Codex wait 21:58`: 5h 剩余为 0，并且有 reset 时间。
- `Codex offline`: OAuth 和 CLI fallback 都不可用。

## 自动续跑

`once` 会执行一轮：

1. 获取 quota。
2. 读取任务列表和本工具 state。
3. 自动加入 `usage_limited` / `blocked` goal。
4. 如果额度可用，按队列执行 `codex exec resume <thread_id> "继续任务" --json`。
5. 解析退出码、JSONL/stdout/stderr，标记 `succeeded`、`failed` 或 `rate_limited`。

`watch` 会按 `pollIntervalSeconds` 循环执行 `once`。

Swift 菜单栏打开后也会周期性调用 `once`，因此它本身就是后台 resumer。

## 输出格式

`tasks` 输出：

```json
{
  "generatedAt": "ISO_DATE",
  "threads": [
    {
      "threadId": "019...",
      "title": "任务标题",
      "cwd": "/path",
      "updatedAt": "ISO_DATE",
      "archived": false,
      "goalStatus": "usage_limited",
      "tokensUsed": 123,
      "lastActivityAt": "ISO_DATE",
      "recentActivity": "recent",
      "watchState": "waiting"
    }
  ]
}
```

`quota` 输出：

```json
{
  "source": "oauth",
  "updatedAt": "ISO_DATE",
  "fiveHour": {
    "usedPercent": 72,
    "remainingPercent": 28,
    "resetsAt": "ISO_DATE"
  },
  "weekly": {
    "usedPercent": 40,
    "remainingPercent": 60,
    "resetsAt": "ISO_DATE"
  },
  "credits": {
    "remaining": 0
  }
}
```

## LaunchAgent

如果只想跑 CLI 后台 watcher：

```bash
bash tools/codex-quota-watch/scripts/install-launch-agent.sh
```

查看日志：

```bash
tail -f ~/Library/Logs/codex-quota-watch.log
tail -f ~/Library/Logs/codex-quota-watch.err.log
```

卸载：

```bash
bash tools/codex-quota-watch/scripts/uninstall-launch-agent.sh
```

## UI 自动化

`config.ui-auto.example.json` 只保留为实验选项。默认路径已经改为 `codex exec resume`，不依赖窗口焦点、剪贴板或辅助功能权限。
