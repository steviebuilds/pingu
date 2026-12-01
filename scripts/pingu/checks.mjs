import { existsSync, readFileSync, statSync } from 'node:fs';
import { homedir } from 'node:os';
import { join } from 'node:path';
import { expandHome, fetchHealth, fileMode, localUrl, platformKind, run, unitNames, versionAtLeast, which } from './lib.mjs';

export const MIN_NODE = '22.13';

export const ok = (id, text) => ({ id, level: 'ok', text });
export const warn = (id, text, fix) => ({ id, level: 'warn', text, fix });
export const fail = (id, text, fix) => ({ id, level: 'fail', text, fix });

function installHint(tool, env) {
  const mac = platformKind(env) === 'darwin';
  const names = { git: 'git', jq: 'jq', curl: 'curl', pnpm: 'pnpm', tailscale: 'tailscale' };
  if (mac) return tool === 'pnpm' ? 'brew install pnpm' : `brew install ${names[tool] ?? tool}`;
  if (tool === 'pnpm') return 'npm install -g pnpm (or see https://pnpm.io/installation)';
  if (tool === 'tailscale') return 'curl -fsSL https://tailscale.com/install.sh | sh';
  return `sudo apt install ${names[tool] ?? tool} (or your package manager's equivalent)`;
}

export function defaultClaudeDirs(env = process.env) {
  return [env.CLAUDE_CONFIG_DIR || join(homedir(), '.claude')];
}

export function isLoggedIn(dir, home = homedir()) {
  const target = expandHome(dir, home);
  if (existsSync(join(target, '.credentials.json'))) return true;
  const candidates = [join(target, '.claude.json')];
  if (target === join(home, '.claude')) candidates.push(join(home, '.claude.json'));
  return candidates.some((file) => {
    try {
      return readFileSync(file, 'utf8').includes('"oauthAccount"');
    } catch {
      return false;
    }
  });
}

export function toolChecks(env = process.env) {
  const results = [];
  const version = process.versions.node;
  results.push(
    versionAtLeast(version, MIN_NODE)
      ? ok('node', `node ${version}`)
      : fail('node', `node ${version} is older than ${MIN_NODE}`, 'Install Node 22.13 or later from https://nodejs.org, then run this again'),
  );
  for (const tool of ['git', 'jq', 'curl']) {
    results.push(which(tool, env) ? ok(tool, tool) : fail(tool, `${tool} not found on PATH`, installHint(tool, env)));
  }
  results.push(which('pnpm', env) ? ok('pnpm', 'pnpm (runs the server tests)') : warn('pnpm', 'pnpm not found (only needed to run the server tests)', installHint('pnpm', env)));
  const claude = env.PINGU_CLAUDE_BIN || 'claude';
  results.push(
    which(claude, env)
      ? ok('claude', `${claude} on PATH`)
      : fail('claude', `${claude} not found on PATH`, 'Install Claude Code (https://docs.claude.com/en/docs/claude-code/setup), then run `claude` once and log in with /login'),
  );
  const tailscale = env.PINGU_TAILSCALE_BIN || 'tailscale';
  results.push(
    which(tailscale, env)
      ? ok('tailscale', 'tailscale')
      : warn('tailscale', 'tailscale not found: the apps cannot reach this host without it', installHint('tailscale', env)),
  );
  return results;
}

export function loginChecks(dirs, env = process.env) {
  const home = env.HOME || homedir();
  const results = [];
  let any = false;
  for (const dir of dirs) {
    const present = existsSync(expandHome(dir, home));
    const loggedIn = present && isLoggedIn(dir, home);
    if (loggedIn) any = true;
    if (!loggedIn) {
      results.push(warn('claude-login', `${dir} has no Claude login`, `Run: CLAUDE_CONFIG_DIR=${dir} claude   (then /login and /exit)`));
    }
  }
  if (any) results.unshift(ok('claude-login', 'at least one Claude config dir is logged in'));
  else results.unshift(fail('claude-login', 'no Claude config dir is logged in', `Run \`claude\`, log in with /login, then /exit${dirs.length ? ` (config dirs checked: ${dirs.join(', ')})` : ''}`));
  return results;
}

function systemctlBin(env) {
  return env.PINGU_SYSTEMCTL_BIN || 'systemctl';
}

export function serviceManagerCheck(env = process.env, { required }) {
  const level = required ? fail : warn;
  if (platformKind(env) === 'darwin') {
    return which('launchctl', env) ? ok('service-manager', 'launchd') : level('service-manager', 'launchctl not found', 'Pingu runs its server as a launchd agent on macOS');
  }
  const bin = systemctlBin(env);
  if (!which(bin, env)) {
    return level('service-manager', `${bin} not found: systemd user services are needed to keep the server running`, 'Use a Linux host with systemd, or macOS');
  }
  const result = run(bin, ['--user', 'show-environment'], { env, timeout: 5000 });
  return result.status === 0
    ? ok('service-manager', 'systemd --user')
    : level('service-manager', 'systemd --user is not running for this login', 'Log in over SSH or a console (not su), or run: sudo loginctl enable-linger "$USER"');
}

export function lingerCheck(env = process.env) {
  if (platformKind(env) === 'darwin') return null;
  const user = env.USER || env.LOGNAME;
  if (!user || !which('loginctl', env)) return null;
  const result = run('loginctl', ['show-user', user, '-p', 'Linger'], { env, timeout: 5000 });
  if (result.status !== 0) return null;
  return /Linger=yes/.test(result.stdout)
    ? ok('linger', 'user services keep running after you log out')
    : warn('linger', 'user services stop when you log out', 'sudo loginctl enable-linger "$USER"');
}

export function printResults(results, out = (line) => console.log(line)) {
  const tag = { ok: 'ok  ', warn: 'warn', fail: 'FAIL' };
  for (const result of results) {
    out(`${tag[result.level]}  ${result.text}`);
    if (result.fix && result.level !== 'ok') out(`      fix: ${result.fix}`);
  }
  const failed = results.filter((r) => r.level === 'fail').length;
  const warned = results.filter((r) => r.level === 'warn').length;
  return { failed, warned };
}

export function readJson(file) {
  try {
    return { value: JSON.parse(readFileSync(file, 'utf8')) };
  } catch (error) {
    return { error: error.code === 'ENOENT' ? 'missing' : 'not valid JSON' };
  }
}

export function installChecks(dataDir, config, env = process.env) {
  const results = [];
  const units = unitNames(dataDir, config, env);
  const darwin = units.kind === 'launchd';
  const home = env.HOME || homedir();
  const unitDir = darwin ? env.PINGU_LAUNCHD_DIR || join(home, 'Library/LaunchAgents') : env.PINGU_SYSTEMD_USER_DIR || join(home, '.config/systemd/user');
  const unitFile = join(unitDir, darwin ? `${units.server}.plist` : units.server);
  if (!existsSync(unitFile)) {
    results.push(fail('unit', `${units.server} is not installed`, 'scripts/install-server.sh --enable (from the engine checkout, with PINGU_DATA_DIR set)'));
  } else {
    results.push(ok('unit', `${units.server} installed`));
    if (!darwin) {
      const active = run(systemctlBin(env), ['--user', 'is-active', units.server], { env, timeout: 5000 });
      results.push(
        active.status === 0
          ? ok('unit-active', `${units.server} is active`)
          : fail('unit-active', `${units.server} is not running (${active.stdout.trim() || 'unknown'})`, `systemctl --user enable --now ${units.server}; see journalctl --user -u ${units.server} -n 50`),
      );
    }
  }
  const missing = units.timers.filter((name) => !existsSync(join(unitDir, darwin ? `${name}.plist` : name)));
  if (units.timers.length === 0) results.push(warn('timers', 'schedules.json lists no routines'));
  else if (missing.length) results.push(fail('timers', `${missing.length} of ${units.timers.length} routine timers are not installed (${missing.slice(0, 3).join(', ')}${missing.length > 3 ? ', …' : ''})`, 'scripts/install-timers.sh (from the engine checkout, with PINGU_DATA_DIR set)'));
  else results.push(ok('timers', `${units.timers.length} routine timers installed`));
  return results;
}

export async function healthCheck(config, { attempts = 1 } = {}) {
  const url = localUrl(config);
  const health = await fetchHealth(url, { attempts });
  return health.ok
    ? ok('health', `server answers at ${url} (version ${health.version ?? 'unknown'})`)
    : fail('health', `no healthy answer from ${url}/api/health (${health.reason})`, 'Check the unit: systemctl --user status pingu-server (Linux) or the log in state/pingu/ (macOS)');
}

export function dataChecks(dataDir, configFile, config, env = process.env) {
  const results = [];
  if (!existsSync(dataDir)) {
    return [fail('data', `data dir ${dataDir} does not exist`, 'Run: pingu init')];
  }
  results.push(ok('data', `data dir ${dataDir}`));
  if (!existsSync(configFile)) {
    results.push(fail('config', `no pingu.env in ${dataDir}`, 'Run: pingu init (or copy pingu.env.example to pingu.env and fill it in)'));
  } else {
    const mode = fileMode(configFile);
    results.push(
      mode !== null && (mode & 0o077) === 0
        ? ok('config', `${configFile} (mode ${mode.toString(8)})`)
        : fail('config', `${configFile} is readable by other users (mode ${(mode ?? 0).toString(8)})`, `chmod 600 ${configFile}`),
    );
  }
  const logins = (config.PINGU_ALLOWED_LOGINS || '').split(',').map((s) => s.trim()).filter(Boolean);
  results.push(
    logins.length
      ? ok('logins', `PINGU_ALLOWED_LOGINS names ${logins.length} login${logins.length === 1 ? '' : 's'}`)
      : fail('logins', 'PINGU_ALLOWED_LOGINS is empty: the server will not start', `Set PINGU_ALLOWED_LOGINS=<your Tailscale login> in ${configFile}`),
  );
  const secretsDir = join(dataDir, 'secrets');
  if (existsSync(secretsDir)) {
    const mode = fileMode(secretsDir);
    results.push(
      mode !== null && (mode & 0o077) === 0
        ? ok('secrets-dir', 'secrets/ is private')
        : warn('secrets-dir', `secrets/ is readable by other users (mode ${(mode ?? 0).toString(8)})`, `chmod 700 ${secretsDir}`),
    );
  } else {
    results.push(warn('secrets-dir', 'no secrets/ folder', `mkdir -m 700 ${secretsDir}`));
  }
  results.push(...gitChecks(dataDir, env));
  results.push(...configFileChecks(dataDir, config, env));
  return results;
}

export function gitChecks(dataDir, env = process.env) {
  if (!which('git', env)) return [];
  const inside = run('git', ['-C', dataDir, 'rev-parse', '--show-toplevel'], { env });
  if (inside.status !== 0 || statSyncOrNull(join(dataDir, '.git')) === null) {
    return [fail('git', 'the data dir is not a git repository', `cd ${dataDir} && git init && git add -A && git commit -m "My Pingu"`)];
  }
  const tracked = run('git', ['-C', dataDir, 'ls-files', '-z'], { env }).stdout.split('\0').filter(Boolean);
  const secret = tracked.filter((file) => /^(pingu\.env|crew\.env)$/.test(file) || /^secrets\//.test(file) || /\.p8$/.test(file) || /^state\//.test(file));
  return [
    ok('git', 'the data dir is a git repository'),
    secret.length
      ? fail('git-secrets', `secrets are tracked in git: ${secret.slice(0, 4).join(', ')}${secret.length > 4 ? ', …' : ''}`, `git -C ${dataDir} rm --cached <file> for each, make sure .gitignore lists them, then commit and rewrite history before any push`)
      : ok('git-secrets', 'no secrets or state tracked in git'),
  ];
}

function statSyncOrNull(path) {
  try {
    return statSync(path);
  } catch {
    return null;
  }
}

export function configFileChecks(dataDir, config, env = process.env) {
  const results = [];
  for (const name of ['bots.json', 'schedules.json']) {
    const parsed = readJson(join(dataDir, name));
    if (parsed.error) results.push(fail(name, `${name} is ${parsed.error}`, `Copy it from the engine's examples/instance/${name} or fix the JSON`));
  }
  const bots = readJson(join(dataDir, 'bots.json')).value;
  const lead = config.PINGU_LEAD_BOT || 'chief-of-staff';
  if (bots) {
    if (!(lead in bots)) results.push(fail('lead-bot', `the lead bot "${lead}" is not in bots.json`, `Add "${lead}" to bots.json or set PINGU_LEAD_BOT to a bot that is listed`));
    else if (!existsSync(join(dataDir, 'roles', `${lead}.md`))) results.push(fail('lead-bot', `roles/${lead}.md is missing`, `Write the lead bot's role file at ${join(dataDir, 'roles', `${lead}.md`)}`));
    else results.push(ok('lead-bot', `lead bot ${lead} has a role file`));
  }
  const accounts = readJson(join(dataDir, 'accounts.json'));
  if (accounts.error) {
    results.push(fail('accounts', `accounts.json is ${accounts.error}`, 'Run: pingu init, or copy accounts.example.json to accounts.json and list your Claude config dirs'));
  } else {
    const pool = Array.isArray(accounts.value.pool) ? accounts.value.pool : [];
    const home = env.HOME || homedir();
    const missing = pool.filter((entry) => entry?.configDir && !existsSync(expandHome(entry.configDir, home)));
    if (pool.length === 0) results.push(fail('accounts', 'accounts.json lists no Claude accounts', 'Add one entry per Claude config dir under "pool"'));
    else if (missing.length) results.push(fail('accounts', `config dir missing for: ${missing.map((e) => e.name ?? e.configDir).join(', ')}`, 'Log in once per account: CLAUDE_CONFIG_DIR=<dir> claude, then /login'));
    else results.push(ok('accounts', `accounts.json lists ${pool.length} account${pool.length === 1 ? '' : 's'}, all config dirs exist`));
  }
  return results;
}
