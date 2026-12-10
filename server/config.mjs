import { existsSync, readFileSync, realpathSync, statSync } from 'node:fs';
import { homedir, hostname } from 'node:os';
import { dirname, isAbsolute, join, relative, resolve } from 'node:path';
import { fileURLToPath } from 'node:url';
import { parsePorts } from './boards.mjs';

export const SERVER_DIR = dirname(fileURLToPath(import.meta.url));
export const VERSION = JSON.parse(readFileSync(join(SERVER_DIR, 'package.json'), 'utf8')).version;

export const realPath = (path) => {
  try {
    return realpathSync(path);
  } catch {
    return resolve(path);
  }
};

export const ENGINE_DIR = realPath(join(SERVER_DIR, '..'));

export const MODELS = [
  { id: 'claude-opus-5-5', label: 'Opus 5.5' },
  { id: 'claude-sonnet-5-5', label: 'Sonnet 5.5' },
  { id: 'claude-haiku-5-5', label: 'Haiku 5.5' },
];
export const EFFORTS = ['low', 'medium', 'high', 'xhigh', 'max'];

// Reads KEY=VALUE lines. Never logs values.
export function readEnvFile(file) {
  try {
    return Object.fromEntries(
      readFileSync(file, 'utf8')
        .split('\n')
        .filter((line) => /^[A-Z_][A-Z0-9_]*=/.test(line))
        .map((line) => [line.slice(0, line.indexOf('=')), line.slice(line.indexOf('=') + 1).trim().replace(/^(["'])(.*)\1$/, '$2')]),
    );
  } catch {
    return {};
  }
}

export const DEFAULT_LEAD_BOT = 'chief-of-staff';
export const DEFAULT_OWNER_NAME = 'the owner';

const validZone = (tz) => {
  try {
    new Intl.DateTimeFormat('en-GB', { timeZone: tz });
    return true;
  } catch {
    return false;
  }
};

export function expandPath(path) {
  return path.replace(/^(~|\$HOME|\$\{HOME\})(?=\/|$)/, homedir());
}

export function resolveDataDir(env = process.env) {
  const wanted = [env.PINGU_DATA_DIR, env.PINGU_CREW_DIR].find((value) => typeof value === 'string' && value.trim());
  return realPath(expandPath(wanted?.trim() ?? join(homedir(), '.pingu')));
}

export const CONFIG_FILE = 'pingu.env';
export const LEGACY_CONFIG_FILE = 'crew.env';

export function configFileFor(dataDir) {
  const current = join(dataDir, CONFIG_FILE);
  return existsSync(current) ? current : join(dataDir, LEGACY_CONFIG_FILE);
}

export function identityFrom(get) {
  const pick = (...keys) => {
    for (const key of keys) {
      const value = get(key);
      if (typeof value === 'string' && value.trim()) return value.trim();
    }
    return undefined;
  };
  const wanted = pick('PINGU_TZ');
  const tz = wanted && validZone(wanted) ? wanted : 'UTC';
  const hostName = pick('PINGU_HOST_NAME') ?? hostname();
  return {
    ownerName: pick('PINGU_OWNER_NAME') ?? DEFAULT_OWNER_NAME,
    hostName,
    sshHost: pick('PINGU_SSH_HOST') ?? hostName.toLowerCase(),
    tz,
    city: pick('PINGU_CITY') ?? tz,
    awayFile: expandPath(pick('PINGU_AWAY_FILE') ?? join(homedir(), '.pingu-away')),
    leadBot: pick('PINGU_LEAD_BOT') ?? DEFAULT_LEAD_BOT,
  };
}

const envCache = new Map();
function readEnvFileCached(file) {
  let mtime = 0;
  try {
    mtime = statSync(file).mtimeMs;
  } catch {}
  const hit = envCache.get(file);
  if (hit && hit.mtime === mtime) return hit.values;
  const values = readEnvFile(file);
  envCache.set(file, { mtime, values });
  return values;
}
const validCap = (value) => {
  if (value === undefined || value === null || String(value).trim() === '') return undefined;
  const n = Number(value);
  return Number.isInteger(n) && n >= 1 ? n : undefined;
};

export function runCaps(config, env = process.env) {
  const fileEnv = config.dataDir ? readEnvFileCached(configFileFor(config.dataDir)) : {};
  const pick = (key, fallback) => validCap(env[key]) ?? validCap(fileEnv[key]) ?? fallback;
  return {
    maxRuns: pick('PINGU_MAX_RUNS', validCap(config.maxRuns) ?? 6),
    maxRunsPerBot: pick('PINGU_MAX_RUNS_PER_BOT', validCap(config.maxRunsPerBot) ?? 4),
  };
}

/** The loopback ports a board may proxy to (PINGU_BOARD_UPSTREAMS), re-read from pingu.env like the run caps. */
export function boardPorts(config, env = process.env) {
  const fileEnv = config.dataDir ? readEnvFileCached(configFileFor(config.dataDir)) : {};
  return parsePorts(env.PINGU_BOARD_UPSTREAMS ?? fileEnv.PINGU_BOARD_UPSTREAMS ?? config.boardUpstreams ?? '');
}

/** PINGU_SHARE_BASE_URL as the origin share links start with, or an error message. https unless the host is loopback. */
export function shareBaseUrl(value) {
  const raw = String(value ?? '').trim();
  if (!raw) return { error: 'sharing is off: set PINGU_SHARE_BASE_URL (and PINGU_SHARE_PORT) in pingu.env' };
  let url;
  try {
    url = new URL(raw);
  } catch {
    return { error: 'PINGU_SHARE_BASE_URL is not a valid URL' };
  }
  const loopback = ['127.0.0.1', 'localhost', '[::1]'].includes(url.hostname);
  if (url.protocol !== 'https:' && !(url.protocol === 'http:' && loopback)) return { error: 'PINGU_SHARE_BASE_URL must be https:// (http:// only for 127.0.0.1)' };
  if (url.username || url.password || url.search || url.hash || (url.pathname !== '/' && url.pathname !== '')) return { error: 'PINGU_SHARE_BASE_URL must be an origin with no path, such as https://pingu-box.example.com:8443' };
  return { origin: url.origin };
}

export function identity(env = process.env) {
  const fileEnv = readEnvFileCached(configFileFor(resolveDataDir(env)));
  return identityFrom((key) => env[key] ?? fileEnv[key]);
}

const isInside = (child, parent) => {
  const rel = relative(realPath(parent), realPath(child));
  return rel === '' || (!rel.startsWith('..') && !isAbsolute(rel));
};

export function checkConfig(config) {
  const problems = [];
  if (!existsSync(config.dataDir)) {
    problems.push(`The data directory ${config.dataDir} does not exist. Create one with "pingu init", or point PINGU_DATA_DIR at an existing Pingu data directory.`);
  }
  if (!config.allowedLogins?.length) {
    problems.push('PINGU_ALLOWED_LOGINS is empty. Set it (environment or pingu.env in the data directory) to the Tailscale login(s) allowed to use this server, comma separated, for example PINGU_ALLOWED_LOGINS=you@example.com.');
  }
  const outside = [config.stateDirFromEnv && ['PINGU_STATE_DIR', config.stateDir], config.dbFromEnv && ['PINGU_DB', config.dbFile]].find((pair) => pair && !isInside(pair[1], config.dataDir));
  if (config.insideBotRun && outside) {
    problems.push(`This looks like a bot run (PINGU_THREAD_ID is set) and the inherited ${outside[0]} ${outside[1]} is outside the data directory ${config.dataDir}, so this server would open another server's database. Put PINGU_STATE_DIR (and PINGU_DB) inside the throwaway data directory, or start the server with a clean environment (env -i).`);
  }
  if (problems.length) throw new Error(`Pingu server cannot start:\n- ${problems.join('\n- ')}`);
}

export function loadConfig(env = process.env) {
  const dataDir = resolveDataDir(env);
  const fileEnv = readEnvFile(configFileFor(dataDir));
  const get = (key, fallback) => env[key] ?? fileEnv[key] ?? fallback;
  const who = identityFrom((key) => env[key] ?? fileEnv[key]);
  const stateDir = get('PINGU_STATE_DIR', join(dataDir, 'state'));
  return {
    ...who,
    liveIdentity: true,
    host: get('PINGU_HOST', '127.0.0.1'),
    port: Number(get('PINGU_PORT', 7470)),
    dataDir,
    engineDir: ENGINE_DIR,
    stateDir,
    stateDirFromEnv: typeof env.PINGU_STATE_DIR === 'string' && env.PINGU_STATE_DIR.trim() !== '',
    insideBotRun: typeof env.PINGU_THREAD_ID === 'string' && env.PINGU_THREAD_ID.trim() !== '',
    dbFromEnv: typeof env.PINGU_DB === 'string' && env.PINGU_DB.trim() !== '',
    dbFile: get('PINGU_DB', join(stateDir, 'pingu', 'pingu.db')),
    claudeBin: get('PINGU_CLAUDE_BIN', 'claude'),
    systemctlBin: get('PINGU_SYSTEMCTL_BIN', 'systemctl'),
    maxRuns: Number(get('PINGU_MAX_RUNS', 6)),
    // One of the maxRuns slots is kept for these bots (comma separated; empty = no reservation).
    reservedBots: get('PINGU_RESERVED_BOTS', who.leadBot).split(',').map((s) => s.trim()).filter(Boolean),
    maxRunsPerBot: Number(get('PINGU_MAX_RUNS_PER_BOT', 4)),
    minAvailableMb: Number(get('PINGU_MIN_AVAILABLE_MB', 1536)),
    memInfoFile: get('PINGU_MEMINFO', '/proc/meminfo'),
    memCgroupDir: get('PINGU_MEM_CGROUP', undefined),
    runMemMb: Number(get('PINGU_RUN_MEM_MB', 500)),
    runMemWindowMs: Number(get('PINGU_RUN_MEM_WINDOW_S', 90)) * 1000,
    memRetryMs: Number(get('PINGU_MEM_RETRY_MS', 30_000)),
    // Messages sent during a run go into the live claude process (stream-json input); 0 = queue them as before.
    liveInput: !/^(0|false|off|no)$/i.test(get('PINGU_LIVE_INPUT', '1')),
    // A restart that cuts a run off continues it afterwards (a message from the run's source is queued); 0 = leave it failed.
    resumeInterrupted: !/^(0|false|off|no)$/i.test(get('PINGU_RESUME_INTERRUPTED', '1')),
    // After a result with unread live input, how long the process may stay silent before that input is requeued.
    liveIdleMs: Number(get('PINGU_LIVE_IDLE_MS', 60_000)),
    runTimeoutMs: Number(get('PINGU_RUN_TIMEOUT_MS', 2 * 60 * 60 * 1000)),
    // How long the CLI waits for background tasks after stdin closes before it stops them and exits
    // (CLAUDE_CODE_PRINT_BG_WAIT_CEILING_MS), set explicitly to its own 10-minute default. It does not apply while stdin is
    // open: a run with a subagent running keeps stdin open (see runner.mjs), so only leftover shells meet this ceiling
    // (a long-running memwatch or dev server is stopped 10 minutes after the run ends, not held for hours).
    // 0 = wait indefinitely.
    bgWaitCeilingMs: ((n) => (Number.isFinite(n) && n >= 0 ? Math.floor(n) : 600_000))(Number(get('PINGU_BG_WAIT_CEILING_MS', 600_000))),
    // Stall watchdog (model-free): a run with no stream output and no sign of work on disk for stallMs, or one that only
    // waits in sleep loops for waitLoopMs, is stopped and continued once in the same thread; a second stall or failure
    // reports the failure instead. Minutes in the environment, milliseconds here (tests pass small values).
    stallWatchdog: !/^(0|false|off|no)$/i.test(get('PINGU_STALL_WATCHDOG', '1')),
    stallMs: ((n) => (Number.isFinite(n) && n > 0 ? n * 60_000 : 20 * 60_000))(Number(get('PINGU_STALL_MIN', 20))),
    waitLoopMs: ((n) => (Number.isFinite(n) && n > 0 ? n * 60_000 : 30 * 60_000))(Number(get('PINGU_WAIT_LOOP_MIN', 30))),
    // The silent threshold while background tasks run (the CLI prints nothing while a long build or subagent works).
    stallBgMs: ((n) => (Number.isFinite(n) && n > 0 ? n * 60_000 : 45 * 60_000))(Number(get('PINGU_STALL_BG_MIN', 45))),
    // Usage-limit text printed by the CLI followed by no further work for this long: rotate accounts as for a limit.
    limitStallMs: ((n) => (Number.isFinite(n) && n > 0 ? n * 60_000 : 2 * 60_000))(Number(get('PINGU_LIMIT_STALL_MIN', 2))),
    stallCheckMs: ((n) => (Number.isFinite(n) && n > 0 ? n : 60_000))(Number(get('PINGU_STALL_CHECK_MS', 60_000))),
    // Where the CLI keeps background task outputs (/tmp/claude-<uid>/<project>/<session>/tasks/*.output).
    tasksTmpDir: get('PINGU_TASKS_TMP', `/tmp/claude-${process.getuid?.() ?? 0}`),
    watchdogLog: get('PINGU_WATCHDOG_LOG', join(stateDir, 'pingu', 'watchdog.jsonl')),
    usageLog: get('PINGU_USAGE_LOG', join(stateDir, 'pingu', 'usage-runs.jsonl')),
    // Bot sessions auto-compact once a call's context passes about this many tokens (the 1M-context models otherwise
    // never compact, so every call in a long thread re-reads the whole thread). 0 = leave the CLI's default; anything
    // else under 80k is raised to 80k (lower refills at once and trips the CLI's thrash guard); not a number = 150k.
    compactTokens: ((n) => (!Number.isFinite(n) || n < 0 ? 150_000 : n === 0 ? 0 : Math.max(80_000, n)))(Number(get('PINGU_COMPACT_TOKENS', 150_000))),
    // A resumed thread whose last call carried more than this, and that has been quiet for resumeCompactIdleMs (the
    // prompt cache has gone cold, so the next call re-reads it all anyway), is compacted before the run starts. 0 = never.
    resumeCompactTokens: ((n) => (Number.isFinite(n) && n >= 0 ? n : 150_000))(Number(get('PINGU_RESUME_COMPACT_TOKENS', 150_000))),
    resumeCompactIdleMs: ((n) => (Number.isFinite(n) && n >= 0 ? n * 60_000 : 3_600_000))(Number(get('PINGU_RESUME_COMPACT_IDLE_MIN', 60))),
    allowedLogins: get('PINGU_ALLOWED_LOGINS', '')
      .split(',')
      .map((s) => s.trim().toLowerCase())
      .filter(Boolean),
    publicUrl: get('PINGU_LOCAL_URL', `http://127.0.0.1:${get('PINGU_PORT', 7470)}`),
    sharePort: ((n) => (Number.isInteger(n) && n > 0 && n < 65536 ? n : null))(Number(get('PINGU_SHARE_PORT', ''))),
    shareBaseUrl: get('PINGU_SHARE_BASE_URL', ''),
    boardUpstreams: get('PINGU_BOARD_UPSTREAMS', ''),
    apns: {
      keyPath: get('PINGU_APNS_KEY_PATH', ''),
      keyId: get('PINGU_APNS_KEY_ID', ''),
      teamId: get('PINGU_APNS_TEAM_ID', ''),
      hosts: {
        production: get('PINGU_APNS_HOST', 'https://api.push.apple.com'),
        sandbox: get('PINGU_APNS_SANDBOX_HOST', 'https://api.sandbox.push.apple.com'),
      },
    },
    pushDelayMs: Number(get('PINGU_PUSH_DELAY_MS', 3000)),
    loginWarnDays: ((n) => (Number.isFinite(n) && n >= 2 ? n : 5))(Number(get('PINGU_LOGIN_WARN_DAYS', 5))),
    tokenDir: get('PINGU_TOKEN_DIR', join(homedir(), '.config', 'pingu', 'claude-tokens')),
    tokenDays: ((n) => (Number.isFinite(n) && n >= 1 ? n : 365))(Number(get('PINGU_TOKEN_DAYS', 365))),
    tokenWarnDays: ((list) => (list.length ? list : [30, 14, 3]))(
      [...new Set(String(get('PINGU_TOKEN_WARN_DAYS', '30,14,3')).split(',').map((s) => Number(s.trim())).filter((n) => Number.isFinite(n) && n >= 1))].sort((a, b) => b - a),
    ),
    quietReplyMs: Number(get('PINGU_QUIET_REPLY_MS', 600_000)),
    presenceTtlMs: Number(get('PINGU_PRESENCE_TTL_MS', 150_000)),
    presenceCheckMs: Number(get('PINGU_PRESENCE_CHECK_MS', 15_000)),
    replyCheck: !/^(0|false|off|no)$/i.test(get('PINGU_REPLY_CHECK', '1')),
    generateTitles: !/^(0|false|off|no)$/i.test(get('PINGU_GENERATE_TITLES', '1')),
    titleModel: get('PINGU_TITLE_MODEL', 'claude-haiku-5-5'),
    titleTimeoutMs: Number(get('PINGU_TITLE_TIMEOUT_MS', 20_000)),
    // Bots whose threads get routine child reports held for batching (comma separated bot ids).
    ownerFlagBots: get('PINGU_OWNER_FLAG_BOTS', '*')
      .split(',')
      .map((s) => s.trim())
      .filter(Boolean),
    batchReportBots: get('PINGU_BATCH_REPORT_BOTS', who.leadBot)
      .split(',')
      .map((s) => s.trim())
      .filter(Boolean),
    ownerActiveHours: ((h) => (Number.isFinite(h) && h >= 0 ? h : 3))(Number(get('PINGU_OWNER_ACTIVE_HOURS', 3))),
    // Voice notes: run as `cmd <audioPath>`, one at a time; it prints {"text","durationSec","elapsedMs"} as one JSON line.
    transcribeCmd: get('PINGU_TRANSCRIBE_CMD', join(ENGINE_DIR, 'scripts', 'asr', 'transcribe.sh')),
    transcribeTimeoutMs: Number(get('PINGU_TRANSCRIBE_TIMEOUT_MS', 120_000)),
    voiceLevelCmd: get('PINGU_VOICE_LEVEL_CMD', join(ENGINE_DIR, 'scripts', 'asr', 'level.sh')),
    badgeDelayMs: Number(get('PINGU_BADGE_DELAY_MS', 2000)),
    ffmpegBin: get('PINGU_FFMPEG', 'ffmpeg'),
    ffprobeBin: get('PINGU_FFPROBE', 'ffprobe'),
    maxUploadBytes: ((n) => (Number.isSafeInteger(n) && n > 0 ? n : 4 * 1024 ** 3))(Number(get('PINGU_MAX_UPLOAD_BYTES', 4 * 1024 ** 3))),
    minFreeDiskBytes: ((n) => (Number.isFinite(n) && n >= 0 ? n : 5 * 1024 ** 3))(Number(get('PINGU_MIN_FREE_DISK_BYTES', 5 * 1024 ** 3))),
  };
}
