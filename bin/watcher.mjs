#!/usr/bin/env node
import { spawn } from "node:child_process";
import crypto from "node:crypto";
import fs from "node:fs";
import https from "node:https";
import os from "node:os";
import path from "node:path";
import process from "node:process";

const TOOL_DIR = path.resolve(path.dirname(new URL(import.meta.url).pathname), "..");
const DEFAULT_CONFIG = path.join(TOOL_DIR, "config", "config.json");
const EXAMPLE_CONFIG = path.join(TOOL_DIR, "config", "config.example.json");
const STATE_FILE = path.join(TOOL_DIR, "state", "watch-state.json");
const EVENTS_FILE = path.join(TOOL_DIR, "state", "events.jsonl");
const QUOTA_CACHE_FILE = path.join(TOOL_DIR, "state", "quota-cache.json");
const SQLITE_SNAPSHOT_DIR = path.join(os.tmpdir(), "codex-task-resumer-sqlite-snapshots");

const DEFAULT_CONFIG_OBJECT = {
  codexHome: "~/.codex",
  pollIntervalSeconds: 300,
  resumePrompt: "继续任务",
  autoMonitorGoalStatuses: [],
  watchedThreads: [],
  maxConcurrentResumes: 1,
  resumeSpacingMinutes: 3,
  resetSafetyDelayMinutes: 3,
  dryRun: false,
  quotaSource: "auto",
  recentActivitySource: "state"
};

const AUTH_REFRESH_ENDPOINT = "https://auth.openai.com/oauth/token";
const CODEX_OAUTH_CLIENT_ID = "app_EMoamEEZ73f0CkXaXp7hrann";
const DEFAULT_CHATGPT_BASE_URL = "https://chatgpt.com/backend-api";
const RUNNING_ACTIVITY_MS = 2 * 60 * 1000;
const RECENT_ACTIVITY_MS = 30 * 60 * 1000;

main().catch(fail);

async function main() {
  const args = process.argv.slice(2);
  const command = args.find((arg) => !arg.startsWith("--")) ?? "status";
  const configPath = readFlag(args, "--config") ?? DEFAULT_CONFIG;
  const config = loadConfig(configPath);

  if (command === "init") {
    ensureConfig(configPath);
    console.log(`Config ready: ${configPath}`);
    return;
  }

  if (command === "quota") {
    printJson(await fetchQuota(config));
    return;
  }

  if (command === "tasks") {
    const snapshot = await buildSnapshot(config, { includeQuota: false });
    printJson({ generatedAt: snapshot.generatedAt, threads: snapshot.threads });
    return;
  }

  if (command === "status") {
    const snapshot = await buildSnapshot(config, { includeQuota: true });
    if (args.includes("--json")) {
      printJson(snapshot);
    } else {
      printStatus(snapshot);
    }
    return;
  }

  if (command === "once") {
    const result = await runOnce(config);
    if (args.includes("--json")) printJson(result);
    return;
  }

  if (command === "watch") {
    await watch(config);
    return;
  }

  if (command === "resume") {
    const threadId = args.find((arg) => !arg.startsWith("--") && arg !== "resume");
    if (!threadId) throw new Error("Usage: watcher.mjs resume <threadId> [--config path]");
    const snapshot = await buildSnapshot(config, { includeQuota: false });
    const task = snapshot.threads.find((thread) => thread.threadId === threadId) ?? { threadId, title: threadId };
    const state = readState();
    const result = await resumeThread(task, config, state);
    writeState(state);
    printJson(result);
    return;
  }

  if (command === "watch-thread" || command === "unwatch-thread") {
    const threadId = args.find((arg) => !arg.startsWith("--") && arg !== command);
    if (!threadId) throw new Error(`Usage: watcher.mjs ${command} <threadId> [--config path]`);
    const state = readState();
    state.manualWatchedThreads ??= {};
    state.disabledThreads ??= {};
    if (command === "watch-thread") {
      state.manualWatchedThreads[threadId] = { addedAt: new Date().toISOString() };
      delete state.disabledThreads[threadId];
    } else {
      state.disabledThreads[threadId] = { disabledAt: new Date().toISOString() };
      delete state.manualWatchedThreads[threadId];
    }
    writeState(state);
    printJson({ ok: true, threadId, watching: command === "watch-thread" });
    return;
  }

  throw new Error(`Unknown command: ${command}`);
}

function readFlag(args, name) {
  const index = args.indexOf(name);
  if (index === -1) return null;
  return args[index + 1] ?? null;
}

function loadConfig(configPath) {
  ensureConfig(configPath);
  const raw = fs.readFileSync(configPath, "utf8");
  const parsed = JSON.parse(raw);
  const migrated = migrateConfig(parsed);
  const config = { ...DEFAULT_CONFIG_OBJECT, ...migrated };
  config.codexHome = expandHome(config.codexHome);
  config.pollIntervalSeconds = Math.max(15, Number(config.pollIntervalSeconds) || 300);
  config.autoMonitorGoalStatuses = new Set(config.autoMonitorGoalStatuses ?? DEFAULT_CONFIG_OBJECT.autoMonitorGoalStatuses);
  config.watchedThreads = new Set(config.watchedThreads ?? []);
  config.maxConcurrentResumes = Math.max(1, Number(config.maxConcurrentResumes) || 1);
  config.resumeSpacingMinutes = Math.max(0, Number(config.resumeSpacingMinutes) || 0);
  config.resetSafetyDelayMinutes = Math.max(0, Number(config.resetSafetyDelayMinutes) || 0);
  config.recentActivitySource = ["state", "logs"].includes(config.recentActivitySource)
    ? config.recentActivitySource
    : "state";
  return config;
}

function migrateConfig(parsed) {
  const next = { ...parsed };
  if (!next.autoMonitorGoalStatuses && next.watchStatuses) next.autoMonitorGoalStatuses = [];
  if (!next.watchedThreads && next.monitoredThreads) next.watchedThreads = next.monitoredThreads;
  if (next.resumeSpacingMinutes === undefined && next.actionCooldownMinutes !== undefined) {
    next.resumeSpacingMinutes = next.actionCooldownMinutes;
  }
  return next;
}

function ensureConfig(configPath) {
  if (fs.existsSync(configPath)) return;
  fs.mkdirSync(path.dirname(configPath), { recursive: true });
  if (fs.existsSync(EXAMPLE_CONFIG)) {
    fs.copyFileSync(EXAMPLE_CONFIG, configPath);
  } else {
    fs.writeFileSync(configPath, `${JSON.stringify(DEFAULT_CONFIG_OBJECT, null, 2)}\n`);
  }
}

function expandHome(filePath) {
  if (!filePath || filePath === "~") return os.homedir();
  if (filePath.startsWith("~/")) return path.join(os.homedir(), filePath.slice(2));
  return filePath;
}

async function watch(config) {
  logEvent({ event: "watch_started", pollIntervalSeconds: config.pollIntervalSeconds });
  for (;;) {
    try {
      await runOnce(config);
    } catch (error) {
      logEvent({ event: "watch_error", error: messageOf(error) });
      console.error(`[codex-task-resumer] ${messageOf(error)}`);
    }
    await sleep(config.pollIntervalSeconds * 1000);
  }
}

async function runOnce(config) {
  const snapshot = await buildSnapshot(config, { includeQuota: true });
  const state = readState();
  const now = Date.now();
  let runningCount = Object.values(state.threads ?? {}).filter((item) => item.watchState === "running").length;
  let lastResumeAt = Number(state.lastResumeAtMs ?? 0);
  const spacingMs = config.resumeSpacingMinutes * 60 * 1000;
  const results = [];

  updateWatchedState(snapshot.threads, config, state);
  const quotaReady = isQuotaReady(snapshot.quota, config);
  const candidates = snapshot.threads
    .filter((task) => isWatched(task, config, state))
    .filter((task) => ["waiting", "queued", "rate_limited", "failed", "resumed", undefined].includes(state.threads?.[task.threadId]?.watchState))
    .sort((a, b) => Number(b.goalUpdatedAtMs ?? b.updatedAtMs ?? 0) - Number(a.goalUpdatedAtMs ?? a.updatedAtMs ?? 0));

  for (const task of candidates) {
    const threadState = ensureThreadState(state, task);
    if (!quotaReady.ready) {
      threadState.watchState = "waiting";
      threadState.nextResumeAt = quotaReady.nextResumeAt ?? null;
      threadState.lastResult = quotaReady.reason;
      continue;
    }
    if (runningCount >= config.maxConcurrentResumes || now - lastResumeAt < spacingMs) {
      threadState.watchState = "queued";
      threadState.nextResumeAt = new Date(Math.max(now, lastResumeAt + spacingMs)).toISOString();
      continue;
    }
    const result = await resumeThread(task, config, state);
    results.push(result);
    if (result.started) {
      runningCount += 1;
      lastResumeAt = Date.now();
      state.lastResumeAtMs = lastResumeAt;
    }
  }

  writeState(state);
  return { generatedAt: new Date().toISOString(), quota: snapshot.quota, results };
}

async function buildSnapshot(config, { includeQuota }) {
  const state = readState();
  const [threads, quota] = await Promise.all([
    readTasks(config, state),
    includeQuota ? fetchQuota(config).catch((error) => offlineQuota(messageOf(error))) : Promise.resolve(null)
  ]);
  updateWatchedState(threads, config, state);
  return {
    generatedAt: new Date().toISOString(),
    quota,
    threads: threads.map((task) => ({
      ...task,
      watchState: isWatched(task, config, state) ? (state.threads?.[task.threadId]?.watchState ?? task.watchState ?? "waiting") : "unwatched",
      lastResult: isWatched(task, config, state) ? (state.threads?.[task.threadId]?.lastResult ?? null) : null,
      nextResumeAt: isWatched(task, config, state) ? (state.threads?.[task.threadId]?.nextResumeAt ?? null) : null
    }))
  };
}

async function readTasks(config, state) {
  const stateDb = path.join(config.codexHome, "state_5.sqlite");
  const goalsDb = path.join(config.codexHome, "goals_1.sqlite");
  const logsDb = path.join(config.codexHome, "logs_2.sqlite");
  if (!fs.existsSync(stateDb)) throw new Error(`Codex thread database not found: ${stateDb}`);

  const threadRows = await sqliteJson(stateDb, [
    "select id as threadId, title, cwd, rollout_path as rolloutPath, source, model, reasoning_effort as reasoningEffort,",
    "created_at_ms as createdAtMs, updated_at_ms as updatedAtMs, archived, preview",
    "from threads where archived = 0 order by updated_at_ms desc;"
  ].join(" "));
  const goalRows = fs.existsSync(goalsDb) ? await sqliteJson(goalsDb, [
    "select thread_id as threadId, goal_id as goalId, objective, status as goalStatus, token_budget as tokenBudget,",
    "tokens_used as tokensUsed, time_used_seconds as timeUsedSeconds, created_at_ms as goalCreatedAtMs, updated_at_ms as goalUpdatedAtMs",
    "from thread_goals order by updated_at_ms desc;"
  ].join(" ")).catch(() => []) : [];
  const activityRows = config.recentActivitySource === "logs" && fs.existsSync(logsDb) ? await sqliteJson(logsDb, [
    "select thread_id as threadId, max(ts) as lastLogTs from logs",
    "where thread_id is not null group by thread_id;"
  ].join(" "), { optional: true, snapshot: false }) : [];

  const goals = new Map(goalRows.map((row) => [row.threadId, row]));
  const activities = new Map(activityRows.map((row) => [row.threadId, row]));
  return threadRows.filter(isUserVisibleThread).map((thread) => {
    const goal = goals.get(thread.threadId) ?? {};
    const activity = activities.get(thread.threadId);
    const logActivityAtMs = Number(activity?.lastLogTs) > 0 ? Number(activity.lastLogTs) * 1000 : null;
    const fallbackActivityAtMs = numericOrNull(thread.updatedAtMs);
    const lastActivityAtMs = logActivityAtMs ?? fallbackActivityAtMs;
    const task = {
      threadId: thread.threadId,
      title: firstContentLine(thread.title || goal.objective || thread.threadId),
      cwd: thread.cwd ?? "",
      updatedAt: isoFromMs(thread.updatedAtMs),
      updatedAtMs: numericOrNull(thread.updatedAtMs),
      archived: Boolean(Number(thread.archived)),
      goalId: goal.goalId ?? null,
      goalStatus: goal.goalStatus ?? null,
      tokensUsed: numericOrNull(goal.tokensUsed),
      goalUpdatedAt: isoFromMs(goal.goalUpdatedAtMs),
      goalUpdatedAtMs: numericOrNull(goal.goalUpdatedAtMs),
      lastActivityAt: lastActivityAtMs ? new Date(lastActivityAtMs).toISOString() : null,
      recentActivity: classifyActivity(lastActivityAtMs),
      source: thread.source ?? "",
      model: thread.model ?? "",
      reasoningEffort: thread.reasoningEffort ?? ""
    };
    task.watchState = isWatched(task, config, state) ? ensureThreadState(state, task).watchState : "unwatched";
    return task;
  });
}

function classifyActivity(lastActivityAtMs) {
  if (!lastActivityAtMs) return "unknown";
  const age = Date.now() - lastActivityAtMs;
  if (age <= RUNNING_ACTIVITY_MS) return "running_inferred";
  if (age <= RECENT_ACTIVITY_MS) return "recent";
  return "idle";
}

function isUserVisibleThread(thread) {
  const title = String(thread.title ?? "");
  const source = String(thread.source ?? "");
  const model = String(thread.model ?? "");

  if (model === "codex-auto-review") return false;
  if (source.includes('"subagent"') || source.includes("guardian")) return false;
  if (title.startsWith("The following is the Codex agent history whose request action you are assessing")) return false;
  if (title.includes(">>> APPROVAL REQUEST START")) return false;
  return true;
}

function updateWatchedState(tasks, config, state) {
  state.threads ??= {};
  state.manualWatchedThreads ??= {};
  state.disabledThreads ??= {};
  for (const task of tasks) {
    if (isWatched(task, config, state)) ensureThreadState(state, task);
  }
}

function isWatched(task, config, state) {
  if (state.disabledThreads?.[task.threadId]) return false;
  if (config.watchedThreads.has(task.threadId)) return true;
  if (state.manualWatchedThreads?.[task.threadId]) return true;
  return task.goalStatus ? config.autoMonitorGoalStatuses.has(task.goalStatus) : false;
}

function ensureThreadState(state, task) {
  state.threads ??= {};
  state.threads[task.threadId] ??= {
    watchState: "waiting",
    title: task.title,
    cwd: task.cwd,
    goalStatus: task.goalStatus ?? null,
    lastResult: null,
    lastResumeAt: null,
    nextResumeAt: null
  };
  const threadState = state.threads[task.threadId];
  threadState.watchState ??= "waiting";
  threadState.title = task.title;
  threadState.cwd = task.cwd;
  threadState.goalStatus = task.goalStatus ?? null;
  return threadState;
}

async function fetchQuota(config) {
  if (config.quotaSource === "oauth" || config.quotaSource === "auto") {
    try {
      return cacheQuota(await fetchOAuthQuota(config));
    } catch (error) {
      if (config.quotaSource === "oauth") return cachedOrOfflineQuota(messageOf(error));
      logEvent({ event: "oauth_quota_failed", error: messageOf(error) });
    }
  }
  if (config.quotaSource === "cli" || config.quotaSource === "auto") {
    try {
      return cacheQuota(await fetchCliQuota(config));
    } catch (error) {
      if (config.quotaSource === "cli") return cachedOrOfflineQuota(messageOf(error));
      logEvent({ event: "cli_quota_failed", error: messageOf(error) });
    }
  }
  return cachedOrOfflineQuota("No quota source available");
}

async function fetchOAuthQuota(config) {
  const credentials = await loadOAuthCredentials(config);
  const usageUrl = resolveUsageUrl(config);
  const headers = {
    Authorization: `Bearer ${credentials.accessToken}`,
    Accept: "application/json",
    "User-Agent": "CodexTaskResumer"
  };
  if (credentials.accountId) headers["ChatGPT-Account-Id"] = credentials.accountId;
  const response = await httpsJson(usageUrl, { headers });
  const rateLimit = response.rate_limit ?? response.rateLimit ?? {};
  const primary = makeWindow(rateLimit.primary_window ?? rateLimit.primaryWindow);
  const secondary = makeWindow(rateLimit.secondary_window ?? rateLimit.secondaryWindow);
  const credits = response.credits ? {
    remaining: numericOrNull(response.credits.balance),
    unlimited: Boolean(response.credits.unlimited),
    hasCredits: Boolean(response.credits.has_credits ?? response.credits.hasCredits)
  } : null;
  return {
    source: "oauth",
    updatedAt: new Date().toISOString(),
    planType: response.plan_type ?? response.planType ?? null,
    fiveHour: primary,
    weekly: secondary,
    credits,
    error: null
  };
}

async function loadOAuthCredentials(config) {
  const authPath = path.join(config.codexHome, "auth.json");
  if (!fs.existsSync(authPath)) throw new Error(`Codex auth.json not found: ${authPath}`);
  const auth = JSON.parse(fs.readFileSync(authPath, "utf8"));
  const tokens = auth.tokens ?? {};
  const accessToken = tokens.access_token ?? tokens.accessToken;
  const refreshToken = tokens.refresh_token ?? tokens.refreshToken;
  if (!accessToken || !refreshToken) throw new Error("Codex auth.json has no OAuth tokens");
  const credentials = {
    accessToken,
    refreshToken,
    idToken: tokens.id_token ?? tokens.idToken ?? null,
    accountId: tokens.account_id ?? tokens.accountId ?? null,
    lastRefresh: auth.last_refresh ?? auth.lastRefresh ?? null,
    authPath
  };
  if (needsTokenRefresh(credentials.lastRefresh)) {
    const refreshed = await refreshOAuthToken(credentials);
    saveOAuthCredentials(auth, authPath, refreshed);
    return refreshed;
  }
  return credentials;
}

function needsTokenRefresh(lastRefresh) {
  if (!lastRefresh) return false;
  const timestamp = Date.parse(lastRefresh);
  if (!Number.isFinite(timestamp)) return false;
  return Date.now() - timestamp > 8 * 24 * 60 * 60 * 1000;
}

async function refreshOAuthToken(credentials) {
  const body = JSON.stringify({
    client_id: CODEX_OAUTH_CLIENT_ID,
    grant_type: "refresh_token",
    refresh_token: credentials.refreshToken,
    scope: "openid profile email"
  });
  const response = await httpsJson(AUTH_REFRESH_ENDPOINT, {
    method: "POST",
    headers: { "Content-Type": "application/json", "Content-Length": Buffer.byteLength(body) },
    body
  });
  return {
    ...credentials,
    accessToken: response.access_token ?? credentials.accessToken,
    refreshToken: response.refresh_token ?? credentials.refreshToken,
    idToken: response.id_token ?? credentials.idToken,
    lastRefresh: new Date().toISOString()
  };
}

function saveOAuthCredentials(existing, authPath, credentials) {
  const tokens = {
    ...(existing.tokens ?? {}),
    access_token: credentials.accessToken,
    refresh_token: credentials.refreshToken
  };
  if (credentials.idToken) tokens.id_token = credentials.idToken;
  if (credentials.accountId) tokens.account_id = credentials.accountId;
  const next = { ...existing, tokens, last_refresh: credentials.lastRefresh };
  const staged = path.join(path.dirname(authPath), `.auth.json.codex-watch-${crypto.randomUUID()}`);
  fs.writeFileSync(staged, `${JSON.stringify(next, null, 2)}\n`, { mode: 0o600 });
  fs.renameSync(staged, authPath);
}

function resolveUsageUrl(config) {
  const configToml = path.join(config.codexHome, "config.toml");
  const base = fs.existsSync(configToml) ? parseChatGPTBaseUrl(fs.readFileSync(configToml, "utf8")) : null;
  const normalized = normalizeChatGPTBaseUrl(base ?? DEFAULT_CHATGPT_BASE_URL);
  const suffix = normalized.includes("/backend-api") ? "/wham/usage" : "/api/codex/usage";
  return `${normalized}${suffix}`;
}

function parseChatGPTBaseUrl(contents) {
  for (const rawLine of contents.split(/\r?\n/)) {
    const line = rawLine.split("#")[0].trim();
    if (!line.startsWith("chatgpt_base_url")) continue;
    const [, rawValue] = line.split("=");
    const value = rawValue?.trim().replace(/^['"]|['"]$/g, "");
    if (value) return value;
  }
  return null;
}

function normalizeChatGPTBaseUrl(value) {
  let base = String(value || DEFAULT_CHATGPT_BASE_URL).trim().replace(/\/+$/, "");
  if ((base.startsWith("https://chatgpt.com") || base.startsWith("https://chat.openai.com")) && !base.includes("/backend-api")) {
    base += "/backend-api";
  }
  return base;
}

function makeWindow(window) {
  if (!window) return null;
  const usedPercent = numericOrNull(window.used_percent ?? window.usedPercent);
  const resetAtSeconds = numericOrNull(window.reset_at ?? window.resetAt);
  const limitWindowSeconds = numericOrNull(window.limit_window_seconds ?? window.limitWindowSeconds);
  return {
    usedPercent,
    remainingPercent: usedPercent === null ? null : Math.max(0, 100 - usedPercent),
    resetsAt: resetAtSeconds ? new Date(resetAtSeconds * 1000).toISOString() : null,
    limitWindowSeconds
  };
}

async function fetchCliQuota(config) {
  const codexArgs = [
    "codex",
    "--no-alt-screen",
    "-s",
    "read-only",
    "-a",
    "untrusted",
    "-c",
    'history.persistence="none"',
    "-c",
    'experimental_thread_store={type="in_memory",id="codex-watch-status"}',
    "-c",
    `sqlite_home="${path.join(os.tmpdir(), "CodexTaskResumer").replaceAll("\\", "\\\\").replaceAll('"', '\\"')}"`
  ];
  const env = {
    ...process.env,
    TERM: process.env.TERM && process.env.TERM !== "dumb" ? process.env.TERM : "xterm-256color"
  };
  const text = fs.existsSync("/usr/bin/expect")
    ? await runExpectStatus(codexArgs, env)
    : await runScriptStatus(codexArgs, env);
  const clean = stripAnsi(text);
  if (/tcgetattr\/ioctl|Operation not supported on socket/i.test(clean)) {
    throw new Error("CLI /status unavailable: no interactive TTY available for Codex status probe");
  }
  if (/failed to start embedded app server/i.test(clean)) {
    throw new Error("CLI /status unavailable: Codex interactive TUI failed to start embedded app server");
  }
  return parseCliStatus(clean, config);
}

async function runExpectStatus(codexArgs, env) {
  const source = [
    "set timeout 12",
    `spawn ${codexArgs.map(tclWord).join(" ")}`,
    "after 2500",
    "send \"/status\\r\"",
    "after 3500",
    "send \"\\003\"",
    "expect eof"
  ].join("\n");
  const result = await runCapture("/usr/bin/expect", ["-c", source, ...codexArgs], env, {
    timeoutMs: 16_000,
    allowFailure: true
  });
  return `${result.stdout}\n${result.stderr}`;
}

function tclWord(value) {
  return `"${String(value)
    .replaceAll("\\", "\\\\")
    .replaceAll("$", "\\$")
    .replaceAll("[", "\\[")
    .replaceAll("]", "\\]")
    .replaceAll('"', '\\"')}"`;
}

async function runScriptStatus(codexArgs, env) {
  const args = ["-q", "/dev/null", ...codexArgs];
  return await runInteractiveCapture("script", args, "/status\n", env, 10_000).catch((error) => {
    throw new Error(`CLI /status probe failed: ${messageOf(error)}`);
  });
}

function parseCliStatus(text) {
  const credits = firstNumber(/Credits:\s*([0-9][0-9.,]*)/i, text);
  const fiveLine = firstMatchingLine(/5h limit[^\n]*/i, text) ?? firstMatchingLine(/5-hour limit[^\n]*/i, text);
  const weeklyLine = firstMatchingLine(/Weekly limit[^\n]*/i, text);
  const fiveHour = parseLimitLine(fiveLine);
  const weekly = parseLimitLine(weeklyLine);
  if (!credits && !fiveHour && !weekly) {
    throw new Error(`Could not parse Codex /status output: ${trim(sanitizeStatusOutput(text), 240)}`);
  }
  return {
    source: "cli-status",
    updatedAt: new Date().toISOString(),
    planType: null,
    fiveHour,
    weekly,
    credits: credits === null ? null : { remaining: credits },
    error: null
  };
}

function parseLimitLine(line) {
  if (!line) return null;
  const remainingPercent = percentLeft(line);
  const resetDescription = resetString(line);
  const resetsAt = parseResetDate(resetDescription);
  return {
    usedPercent: remainingPercent === null ? null : Math.max(0, 100 - remainingPercent),
    remainingPercent,
    resetsAt: resetsAt ? resetsAt.toISOString() : null,
    resetDescription
  };
}

function percentLeft(line) {
  const matches = [...String(line).matchAll(/([0-9]{1,3})\s*%/g)];
  if (matches.length === 0) return null;
  return Number(matches[matches.length - 1][1]);
}

function resetString(line) {
  const match = String(line).match(/\(([^)]+)\)/);
  return match?.[1] ?? null;
}

function parseResetDate(raw) {
  if (!raw) return null;
  const clean = String(raw).trim();
  const now = new Date();
  const timeOnly = clean.match(/^([0-9]{1,2}):([0-9]{2})$/);
  if (timeOnly) {
    const candidate = new Date(now);
    candidate.setHours(Number(timeOnly[1]), Number(timeOnly[2]), 0, 0);
    if (candidate < now) candidate.setDate(candidate.getDate() + 1);
    return candidate;
  }
  const parsed = Date.parse(clean);
  return Number.isFinite(parsed) ? new Date(parsed) : null;
}

function offlineQuota(error) {
  return {
    source: "offline",
    updatedAt: new Date().toISOString(),
    planType: null,
    fiveHour: null,
    weekly: null,
    credits: null,
    error
  };
}

function cacheQuota(quota) {
  if (!quota || quota.source === "offline" || quota.stale) return quota;
  fs.mkdirSync(path.dirname(QUOTA_CACHE_FILE), { recursive: true });
  fs.writeFileSync(QUOTA_CACHE_FILE, `${JSON.stringify({
    cachedAt: new Date().toISOString(),
    quota
  }, null, 2)}\n`);
  return quota;
}

function cachedOrOfflineQuota(error) {
  try {
    const cached = JSON.parse(fs.readFileSync(QUOTA_CACHE_FILE, "utf8"));
    if (cached?.quota) {
      return {
        ...cached.quota,
        source: `${cached.quota.source}-cached`,
        stale: true,
        cachedAt: cached.cachedAt ?? null,
        error
      };
    }
  } catch {
    // no cache available
  }
  return offlineQuota(error);
}

function isQuotaReady(quota, config) {
  if (!quota || quota.source === "offline") return { ready: false, reason: quota?.error ?? "quota offline" };
  const window = quota.fiveHour ?? quota.weekly;
  if (!window) return { ready: false, reason: "quota window unavailable" };
  if (Number(window.remainingPercent) > 0) return { ready: true, reason: "quota available" };
  if (!window.resetsAt) return { ready: false, reason: "quota exhausted without reset time" };
  const dueAt = Date.parse(window.resetsAt) + config.resetSafetyDelayMinutes * 60 * 1000;
  if (Date.now() >= dueAt) return { ready: true, reason: "reset time reached" };
  return { ready: false, reason: "waiting for reset", nextResumeAt: new Date(dueAt).toISOString() };
}

async function resumeThread(task, config, state, { force = false } = {}) {
  const threadState = ensureThreadState(state, task);
  const startedAt = new Date();
  threadState.watchState = "running";
  threadState.lastResumeAt = startedAt.toISOString();
  threadState.lastResult = null;
  logEvent({ event: "resume_started", threadId: task.threadId, title: task.title });

  if (config.dryRun && !force) {
    threadState.watchState = "waiting";
    threadState.lastResult = "dry-run";
    threadState.lastResumeAt = null;
    return { threadId: task.threadId, started: false, status: "dry-run", command: resumeCommand(task, config) };
  }

  const command = resumeCommand(task, config);
  const result = await runCapture(command[0], command.slice(1), process.env, { timeoutMs: 0, allowFailure: true });
  const output = `${result.stdout}\n${result.stderr}`;
  const rateLimited = /rate.?limit|usage.?limit|quota|429/i.test(output);
  if (result.code === 0 && !rateLimited) {
    threadState.watchState = "succeeded";
    threadState.lastResult = "resume completed";
  } else if (rateLimited) {
    threadState.watchState = "rate_limited";
    threadState.lastResult = trim(output, 500) || "rate limited";
  } else {
    threadState.watchState = "failed";
    threadState.lastResult = trim(output, 500) || `codex exited ${result.code}`;
  }
  logEvent({ event: "resume_finished", threadId: task.threadId, status: threadState.watchState, code: result.code });
  return { threadId: task.threadId, started: true, status: threadState.watchState, code: result.code, result: threadState.lastResult };
}

function resumeCommand(task, config) {
  return ["codex", "exec", "resume", task.threadId, config.resumePrompt, "--json"];
}

function printStatus(snapshot) {
  const quota = snapshot.quota;
  const quotaLine = quota?.fiveHour
    ? `${quota.source}: 5h ${quota.fiveHour.remainingPercent ?? "?"}% left, reset ${formatDate(quota.fiveHour.resetsAt)}`
    : `${quota?.source ?? "unknown"}: ${quota?.error ?? "quota unavailable"}`;
  console.log(`Codex task resumer (${new Date(snapshot.generatedAt).toLocaleString()})`);
  console.log(`Quota: ${quotaLine}`);
  const rows = snapshot.threads
    .filter((task) => task.watchState !== "unwatched" || task.goalStatus)
    .slice(0, 30)
    .map((task) => ({
      watch: task.watchState,
      goal: task.goalStatus ?? "",
      threadId: task.threadId,
      title: trim(task.title, 42),
      activity: task.recentActivity,
      updated: formatDate(task.updatedAt),
      result: trim(task.lastResult ?? "", 36)
    }));
  if (rows.length === 0) {
    console.log("No watched or goal-backed tasks.");
    return;
  }
  printTable(rows, ["watch", "goal", "threadId", "title", "activity", "updated", "result"]);
}

function formatDate(value) {
  if (!value) return "";
  const date = new Date(value);
  return Number.isFinite(date.getTime()) ? date.toLocaleString() : String(value);
}

function printTable(rows, columns) {
  const widths = Object.fromEntries(columns.map((column) => [
    column,
    Math.min(48, Math.max(column.length, ...rows.map((row) => String(row[column] ?? "").length)))
  ]));
  console.log(columns.map((column) => pad(column, widths[column])).join("  "));
  console.log(columns.map((column) => "-".repeat(widths[column])).join("  "));
  for (const row of rows) {
    console.log(columns.map((column) => pad(String(row[column] ?? ""), widths[column])).join("  "));
  }
}

function pad(value, width) {
  const visible = value.length > width ? `${value.slice(0, Math.max(0, width - 1))}…` : value;
  return visible.padEnd(width, " ");
}

function firstContentLine(value) {
  return String(value ?? "").split(/\r?\n/).find((line) => line.trim())?.trim() ?? "";
}

function trim(value, max) {
  const string = String(value ?? "");
  return string.length <= max ? string : `${string.slice(0, max - 1)}…`;
}

function numericOrNull(value) {
  const number = Number(value);
  return Number.isFinite(number) ? number : null;
}

function isoFromMs(value) {
  const ms = Number(value);
  return Number.isFinite(ms) && ms > 0 ? new Date(ms).toISOString() : null;
}

async function sqliteJson(dbPath, sql, options = {}) {
  const attempts = options.snapshot === false
    ? [sqliteJsonDirect]
    : [sqliteJsonSnapshot, sqliteJsonDirect];
  let lastError = null;

  for (const attempt of attempts) {
    try {
      return await attempt(dbPath, sql);
    } catch (error) {
      lastError = error;
    }
  }

  if (options.optional) return [];
  throw new Error(`${messageOf(lastError)} [db=${dbPath}]`);
}

async function sqliteJsonDirect(dbPath, sql) {
  const stdout = await runCapture("/usr/bin/sqlite3", ["-readonly", "-json", dbPath, sql], sqliteEnvironment());
  return parseSqliteJson(stdout);
}

async function sqliteJsonSnapshot(dbPath, sql) {
  const snapshotPath = await createSqliteSnapshot(dbPath);
  try {
    const stdout = await runCapture("/usr/bin/sqlite3", ["-json", snapshotPath, sql], sqliteEnvironment());
    return parseSqliteJson(stdout);
  } finally {
    try {
      fs.unlinkSync(snapshotPath);
    } catch {
      // best-effort cleanup
    }
  }
}

async function createSqliteSnapshot(dbPath) {
  const name = `${path.basename(dbPath)}-${process.pid}-${Date.now()}-${crypto.randomBytes(4).toString("hex")}`;
  fs.mkdirSync(SQLITE_SNAPSHOT_DIR, { recursive: true });
  const snapshotPath = path.join(SQLITE_SNAPSHOT_DIR, name);
  await runCapture("/usr/bin/sqlite3", [dbPath, `.backup '${sqliteDotQuote(snapshotPath)}'`], sqliteEnvironment());
  return snapshotPath;
}

function parseSqliteJson(stdout) {
  if (stdout.trim().length === 0) return [];
  return JSON.parse(stdout);
}

function sqliteEnvironment() {
  const tmpDir = process.env.TMPDIR || os.tmpdir();
  return {
    ...process.env,
    TMPDIR: tmpDir,
    TMP: process.env.TMP || tmpDir,
    TEMP: process.env.TEMP || tmpDir,
    SQLITE_TMPDIR: process.env.SQLITE_TMPDIR || tmpDir
  };
}

function sqliteDotQuote(value) {
  return String(value).replaceAll("'", "''");
}

function readState() {
  try {
    const state = JSON.parse(fs.readFileSync(STATE_FILE, "utf8"));
    state.version ??= 2;
    state.threads ??= {};
    return state;
  } catch {
    return { version: 2, threads: {}, manualWatchedThreads: {}, disabledThreads: {} };
  }
}

function writeState(state) {
  fs.mkdirSync(path.dirname(STATE_FILE), { recursive: true });
  fs.writeFileSync(STATE_FILE, `${JSON.stringify(state, null, 2)}\n`);
}

function logEvent(event) {
  fs.mkdirSync(path.dirname(EVENTS_FILE), { recursive: true });
  fs.appendFileSync(EVENTS_FILE, `${JSON.stringify({ ts: new Date().toISOString(), ...event })}\n`);
}

function httpsJson(url, { method = "GET", headers = {}, body = null } = {}) {
  return new Promise((resolve, reject) => {
    const request = https.request(url, { method, headers, timeout: 30_000 }, (response) => {
      let data = "";
      response.setEncoding("utf8");
      response.on("data", (chunk) => { data += chunk; });
      response.on("end", () => {
        if (response.statusCode >= 200 && response.statusCode <= 299) {
          try {
            resolve(JSON.parse(data));
          } catch (error) {
            reject(new Error(`Invalid JSON from ${url}: ${messageOf(error)}`));
          }
          return;
        }
        reject(new Error(`HTTP ${response.statusCode} from ${url}: ${trim(data, 300)}`));
      });
    });
    request.on("error", reject);
    request.on("timeout", () => request.destroy(new Error(`HTTP timeout from ${url}`)));
    if (body) request.write(body);
    request.end();
  });
}

function runCapture(cmd, args, env = process.env, options = {}) {
  return new Promise((resolve, reject) => {
    const child = spawn(cmd, args, { env, stdio: ["ignore", "pipe", "pipe"] });
    let stdout = "";
    let stderr = "";
    let timer = null;
    if (options.timeoutMs > 0) {
      timer = setTimeout(() => child.kill("SIGTERM"), options.timeoutMs);
    }
    child.stdout.on("data", (chunk) => { stdout += chunk; });
    child.stderr.on("data", (chunk) => { stderr += chunk; });
    child.on("error", reject);
    child.on("close", (code) => {
      if (timer) clearTimeout(timer);
      if (code === 0 || options.allowFailure) {
        resolve(options.allowFailure ? { code, stdout, stderr } : stdout);
        return;
      }
      reject(new Error(`${cmd} exited ${code}: ${stderr.trim()}`));
    });
  });
}

function runInteractiveCapture(cmd, args, input, env, timeoutMs) {
  return new Promise((resolve, reject) => {
    const child = spawn(cmd, args, { env, stdio: ["pipe", "pipe", "pipe"] });
    let output = "";
    const timer = setTimeout(() => {
      child.kill("SIGTERM");
      reject(new Error(`${cmd} timed out`));
    }, timeoutMs);
    child.stdout.on("data", (chunk) => { output += chunk; });
    child.stderr.on("data", (chunk) => { output += chunk; });
    child.on("error", (error) => {
      clearTimeout(timer);
      reject(error);
    });
    child.on("close", () => {
      clearTimeout(timer);
      resolve(output);
    });
    child.stdin.write(input);
    setTimeout(() => child.stdin.end(), 1500);
  });
}

function stripAnsi(text) {
  return String(text).replace(/\x1B\[[0-?]*[ -/]*[@-~]/g, "");
}

function sanitizeStatusOutput(text) {
  return String(text)
    .replace(/Bearer\s+[A-Za-z0-9._~+/-]+/gi, "Bearer [REDACTED]")
    .replace(/sk-[A-Za-z0-9_-]+/g, "sk-[REDACTED]")
    .replace(/\s+/g, " ")
    .trim();
}

function firstNumber(pattern, text) {
  const match = String(text).match(pattern);
  if (!match) return null;
  return Number(match[1].replaceAll(",", ""));
}

function firstMatchingLine(pattern, text) {
  return String(text).split(/\r?\n/).find((line) => pattern.test(line)) ?? null;
}

function printJson(value) {
  console.log(JSON.stringify(value, null, 2));
}

function sleep(ms) {
  return new Promise((resolve) => setTimeout(resolve, ms));
}

function fail(error) {
  console.error(messageOf(error));
  process.exitCode = 1;
}

function messageOf(error) {
  return error instanceof Error ? error.message : String(error);
}
