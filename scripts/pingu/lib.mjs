import { accessSync, constants, readFileSync, realpathSync, statSync } from 'node:fs';
import { homedir } from 'node:os';
import { delimiter, join, resolve } from 'node:path';
import { spawnSync } from 'node:child_process';
import { fileURLToPath } from 'node:url';

export const ENGINE = realpathSync(fileURLToPath(new URL('../..', import.meta.url)));
export const DEFAULT_LEAD_BOT = 'chief-of-staff';

export class UsageError extends Error {}

export function expandHome(path, home = homedir()) {
  return path.replace(/^(~|\$HOME|\$\{HOME\})(?=\/|$)/, home);
}

export function realOrResolved(path) {
  try {
    return realpathSync(path);
  } catch {
    return resolve(path);
  }
}

export function resolveDataDir(flag, env = process.env) {
  const wanted = flag || [env.PINGU_DATA_DIR, env.PINGU_CREW_DIR].find((value) => typeof value === 'string' && value.trim());
  return realOrResolved(expandHome(wanted ? wanted.trim() : join(homedir(), '.pingu')));
}

export function parseArgs(argv, { booleans = [], values = [] }) {
  const flags = {};
  const positional = [];
  for (let i = 0; i < argv.length; i++) {
    const arg = argv[i];
    if (arg === '--') {
      positional.push(...argv.slice(i + 1));
      break;
    }
    if (!arg.startsWith('--') || arg === '--') {
      positional.push(arg);
      continue;
    }
    const [name, inline] = arg.slice(2).split(/=(.*)/s, 2);
    if (booleans.includes(name)) {
      flags[name] = true;
    } else if (values.includes(name)) {
      const value = inline ?? argv[++i];
      if (value === undefined) throw new UsageError(`--${name} needs a value`);
      flags[name] = value;
    } else {
      throw new UsageError(`unknown option --${name}`);
    }
  }
  return { flags, positional };
}

export function which(command, env = process.env) {
  if (command.includes('/')) {
    try {
      accessSync(command, constants.X_OK);
      return statSync(command).isFile() ? command : null;
    } catch {
      return null;
    }
  }
  for (const dir of (env.PATH ?? '').split(delimiter)) {
    if (!dir) continue;
    const candidate = join(dir, command);
    try {
      accessSync(candidate, constants.X_OK);
      if (statSync(candidate).isFile()) return candidate;
    } catch {}
  }
  return null;
}

export function run(command, args, { env = process.env, timeout = 10000, cwd } = {}) {
  const result = spawnSync(command, args, { env, cwd, timeout, encoding: 'utf8', stdio: ['ignore', 'pipe', 'pipe'] });
  return { status: result.status, stdout: result.stdout ?? '', stderr: result.stderr ?? '', error: result.error };
}

export function readEnvFile(file) {
  const values = {};
  let text;
  try {
    text = readFileSync(file, 'utf8');
  } catch {
    return values;
  }
  for (const line of text.split('\n')) {
    const match = line.match(/^(?:export\s+)?([A-Za-z_][A-Za-z0-9_]*)=(.*)$/);
    if (!match) continue;
    values[match[1]] = match[2].trim().replace(/^(["'])(.*)\1$/, '$2');
  }
  return values;
}

export function envFileFor(dataDir, env = process.env) {
  if (env.PINGU_ENV_FILE) return env.PINGU_ENV_FILE;
  for (const name of ['pingu.env', 'crew.env']) {
    const file = join(dataDir, name);
    try {
      if (statSync(file).isFile()) return file;
    } catch {}
  }
  return join(dataDir, 'pingu.env');
}

export function loadConfig(dataDir, env = process.env) {
  const file = envFileFor(dataDir, env);
  const config = { ...readEnvFile(file) };
  for (const key of Object.keys(config)) if (env[key] !== undefined) config[key] = env[key];
  for (const key of Object.keys(env)) if (key.startsWith('PINGU_') && !(key in config)) config[key] = env[key];
  return { file, config };
}

export function quoteEnvValue(value) {
  if (/[\n\r]/.test(value)) throw new UsageError('a value cannot contain a line break');
  if (value === '' || /^[A-Za-z0-9_.@:/+,-]+$/.test(value)) return value;
  if (!value.includes("'")) return `'${value}'`;
  if (!/["$`\\]/.test(value)) return `"${value}"`;
  throw new UsageError(`cannot store "${value}" in pingu.env: it mixes quote and shell characters; remove them`);
}

export function versionAtLeast(version, minimum) {
  const have = version.split('.').map(Number);
  const need = minimum.split('.').map(Number);
  for (let i = 0; i < need.length; i++) {
    if ((have[i] ?? 0) > need[i]) return true;
    if ((have[i] ?? 0) < need[i]) return false;
  }
  return true;
}

export function fileMode(path) {
  try {
    return statSync(path).mode & 0o777;
  } catch {
    return null;
  }
}

export function platformKind(env = process.env) {
  const os = env.PINGU_INSTALL_OS || process.platform;
  return os === 'Darwin' || os === 'darwin' ? 'darwin' : 'linux';
}

export function unitNames(dataDir, config, env = process.env) {
  const prefix = config.PINGU_UNIT_PREFIX || 'pingu';
  const bundle = config.PINGU_BUNDLE_PREFIX || 'local';
  const darwin = platformKind(env) === 'darwin';
  let ids = [];
  try {
    const schedules = JSON.parse(readFileSync(join(dataDir, 'schedules.json'), 'utf8'));
    ids = Object.keys(schedules).filter((id) => /^[a-z0-9-]+$/.test(id));
  } catch {}
  const server = darwin ? `${bundle}.pingu-server` : 'pingu-server.service';
  const timers = ids.map((id) => (darwin ? `${bundle}.${prefix}-${id}` : `${prefix}-${id}.timer`));
  return { server, timers, kind: darwin ? 'launchd' : 'systemd' };
}

export function localUrl(config) {
  return (config.PINGU_LOCAL_URL || `http://127.0.0.1:${config.PINGU_PORT || 7470}`).replace(/\/+$/, '');
}

export async function fetchHealth(url, { timeoutMs = 3000, attempts = 1, delayMs = 1000 } = {}) {
  let last = 'no answer';
  for (let attempt = 0; attempt < attempts; attempt++) {
    try {
      const response = await fetch(`${url}/api/health`, { signal: AbortSignal.timeout(timeoutMs) });
      const body = await response.json().catch(() => null);
      if (response.ok && body?.ok) return { ok: true, version: body.version, host: body.hostName };
      last = `HTTP ${response.status}`;
    } catch (error) {
      last = error?.cause?.code || error?.name || 'failed';
    }
    if (attempt + 1 < attempts) await new Promise((done) => setTimeout(done, delayMs));
  }
  return { ok: false, reason: last };
}
