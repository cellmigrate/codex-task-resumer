# Codex Task Resumer Posting Guide

## Xiaohongshu

Recommended carousel order:

1. `xhs-cover.png`
2. `xhs-personal-use-case.png`
3. `xhs-feature-breakdown.png`
4. `screenshot-dashboard-anonymous.png`
5. `screenshot-watched-queue-anonymous.png`
6. `screenshot-settings-anonymous.png`

Title options:

- 我给 Codex 做了个“自动续命”小工具
- 不想再半夜盯 Codex 额度了
- Codex 额度恢复后，自动继续任务

Short caption:

最近用 Codex 跑长任务，经常遇到额度用完，任务停在一半。

以前我要自己记着等额度恢复，再回来找 thread 手动继续。

所以我做了一个 macOS 菜单栏小工具：能看额度、选任务、加入监控，额度恢复后自动继续这些任务。

不是所有任务都自动跑，只续我自己选中的 watched threads。

本质上就是把“人肉盯额度”这件事自动化。

Hashtags:

`#Codex #AI工具 #效率工具 #macOS #程序员工具 #自动化 #菜单栏工具`

## Product Hunt

Hero image:

- `producthunt-hero.png`

Recommended gallery order:

1. `producthunt-hero.png`
2. `producthunt-value-prop.png`
3. `producthunt-gallery-workflow.png`
4. `screenshot-dashboard-anonymous.png`
5. `screenshot-watched-queue-anonymous.png`
6. `screenshot-settings-anonymous.png`

Tagline:

Monitor Codex quota and automatically resume selected tasks.

Short description:

Codex Task Resumer is a local macOS menu bar utility for heavy Codex users. It monitors quota, lists recent threads, lets you choose which tasks to watch, and resumes selected threads when quota becomes available again.

Maker comment:

I built this for my own workflow. Long Codex tasks often stop when quota runs out, and I did not want to manually check when quota recovers and then find the right thread to continue.

This tool keeps the workflow local: it reads Codex quota/task state, lets me pick watched threads, and runs queued resume commands only for the tasks I selected.

Current scope:

- local macOS menu bar app
- quota display
- watched task queue
- recent threads
- configurable resume prompt and timing
- anonymized local state; it does not write to Codex internal DBs

