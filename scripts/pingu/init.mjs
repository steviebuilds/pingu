import { chmodSync, copyFileSync, existsSync, mkdirSync, readFileSync, readdirSync, statSync, writeFileSync } from 'node:fs';
import { homedir, hostname, userInfo } from 'node:os';
import { basename, dirname, join } from 'node:path';
import { createInterface } from 'node:readline';
import { spawnSync } from 'node:child_process';
import { defaultClaudeDirs, lingerCheck, loginChecks, printResults, serviceManagerCheck, toolChecks } from './checks.mjs';
import { DEFAULT_LEAD_BOT, ENGINE, fetchHealth, loadConfig, localUrl, parseArgs, quoteEnvValue, run, which } from './lib.mjs';

const TEMPLATE = join(ENGINE, 'examples', 'instance');
const EXAMPLE_LEAD = DEFAULT_LEAD_BOT;

export const INIT_HELP = `usage: pingu init [--data-dir DIR] [--yes] [--no-install] [--dry-run] [--force-merge]

Creates your Pingu data dir from examples/instance/, asks a few questions, writes pingu.env (mode 0600) and accounts.json,
makes the dir a git repository and installs the server and routine timers.

  --data-dir DIR   where to create it (default: $PINGU_DATA_DIR, else ~/.pingu)
  --yes            ask nothing: answers come from PINGU_OWNER_NAME, PINGU_TZ, PINGU_CITY, PINGU_ALLOWED_LOGINS,
                   PINGU_LEAD_BOT, PINGU_HOST_NAME and PINGU_CLAUDE_CONFIG_DIRS (comma separated), else defaults
  --no-install     write the files only; do not install the server unit or timers
  --dry-run        print what would happen and write nothing
  --force-merge    use a data dir that is not empty; files that already exist are never overwritten`;

function walk(dir, base = dir, out = []) {
  for (const entry of readdirSync(dir, { withFileTypes: true })) {
    const full = join(dir, entry.name);
    if (entry.isDirectory()) walk(full, base, out);
    else if (entry.isFile()) out.push(full.slice(base.length + 1));
  }
  return out.sort();
}

function gitValue(key, env) {
  const result = run('git', ['config', '--get', key], { env, timeout: 5000 });
  return result.status === 0 ? result.stdout.trim() : '';
}

function detectTailscaleLogin(env) {
  const bin = env.PINGU_TAILSCALE_BIN || 'tailscale';
  if (!which(bin, env)) return '';
  const result = run(bin, ['status', '--json'], { env, timeout: 4000 });
  if (result.status !== 0) return '';
  try {
    const status = JSON.parse(result.stdout);
    return status.User?.[status.Self?.UserID]?.LoginName ?? '';
  } catch {
    return '';
  }
}

function systemTimeZone() {
  return Intl.DateTimeFormat().resolvedOptions().timeZone || 'UTC';
}

function validZone(zone) {
  try {
    new Intl.DateTimeFormat('en-GB', { timeZone: zone });
    return true;
  } catch {
    return false;
  }
}

function lineReader() {
  const rl = createInterface({ input: process.stdin, terminal: false });
  const iterator = rl[Symbol.asyncIterator]();
  return {
    async ask(question, fallback) {
      process.stdout.write(`${question}${fallback ? ` [${fallback}]` : ''}: `);
      const next = await iterator.next();
      if (next.done) {
        process.stdout.write('\n');
        return fallback;
      }
      const answer = next.value.trim();
      return answer || fallback;
    },
    close: () => rl.close(),
  };
}

export async function gatherAnswers({ yes, env }) {
  const home = env.HOME || homedir();
  const defaults = {
    owner: env.PINGU_OWNER_NAME || gitValue('user.name', env) || userInfo().username,
    zone: env.PINGU_TZ || systemTimeZone(),
    login: env.PINGU_ALLOWED_LOGINS || detectTailscaleLogin(env),
    lead: env.PINGU_LEAD_BOT || EXAMPLE_LEAD,
    dirs: env.PINGU_CLAUDE_CONFIG_DIRS || defaultClaudeDirs(env).map((dir) => dir.replace(home, '~')).join(','),
    host: env.PINGU_HOST_NAME || hostname(),
  };
  defaults.city = env.PINGU_CITY || (defaults.zone.includes('/') ? defaults.zone.split('/').pop().replace(/_/g, ' ') : defaults.zone);
  if (yes) {
    return { ...defaults, dirs: defaults.dirs.split(',').map((d) => d.trim()).filter(Boolean) };
  }
  const reader = lineReader();
  try {
    const owner = await reader.ask('Your name (used in bot prompts)', defaults.owner);
    const zone = await reader.ask('Your time zone (IANA name, for routine times)', defaults.zone);
    const city = await reader.ask('Your city (shown next to times)', env.PINGU_CITY || (zone.includes('/') ? zone.split('/').pop().replace(/_/g, ' ') : zone));
    const login = await reader.ask('Your Tailscale login (the email you sign in to Tailscale with; comma separate several)', defaults.login);
    const lead = await reader.ask('Lead bot id (the bot that talks to you)', defaults.lead);
    const dirs = await reader.ask('Claude config dir(s), comma separated', defaults.dirs);
    return { owner, zone, city, login, lead, host: defaults.host, dirs: dirs.split(',').map((d) => d.trim()).filter(Boolean) };
  } finally {
    reader.close();
  }
}

export function validateAnswers(answers) {
  const problems = [];
  if (!answers.owner) problems.push('the owner name is empty');
  if (!validZone(answers.zone)) problems.push(`"${answers.zone}" is not a time zone name (use for example Europe/London or America/New_York)`);
  if (!/^[a-z0-9][a-z0-9-]*$/.test(answers.lead)) problems.push(`lead bot id "${answers.lead}" must be lower-case letters, digits and hyphens`);
  else if (answers.lead !== EXAMPLE_LEAD && ['example-lead', 'fleet-auditor', 'brief'].includes(answers.lead)) problems.push(`lead bot id "${answers.lead}" is already used by an example bot`);
  if (answers.dirs.length === 0) problems.push('give at least one Claude config dir');
  for (const [name, value] of [['owner name', answers.owner], ['city', answers.city], ['host name', answers.host], ['login', answers.login]]) {
    try {
      quoteEnvValue(value);
    } catch (error) {
      problems.push(`${name}: ${error.message}`);
    }
  }
  return problems;
}

export function renderEnv(answers, when = new Date()) {
  const lines = [
    `# Pingu configuration, written by \`pingu init\` on ${when.toISOString().slice(0, 10)}. Mode 0600: this file can hold secrets, so never commit it.`,
    '# Every other key and what it does: pingu.env.example in this folder, and docs/CONFIGURATION.md in the engine.',
    `PINGU_ALLOWED_LOGINS=${quoteEnvValue(answers.login)}`,
    `PINGU_OWNER_NAME=${quoteEnvValue(answers.owner)}`,
    `PINGU_HOST_NAME=${quoteEnvValue(answers.host)}`,
    `PINGU_TZ=${quoteEnvValue(answers.zone)}`,
    `PINGU_CITY=${quoteEnvValue(answers.city)}`,
    `PINGU_LEAD_BOT=${quoteEnvValue(answers.lead)}`,
  ];
  return `${lines.join('\n')}\n`;
}

export function renderAccounts(dirs) {
  const example = JSON.parse(readFileSync(join(TEMPLATE, 'accounts.example.json'), 'utf8'));
  const taken = new Set();
  const pool = dirs.map((dir, index) => {
    let name = index === 0 ? 'main' : basename(dir).replace(/^\./, '').replace(/^claude-?/, '') || `seat-${index + 1}`;
    while (taken.has(name)) name = `${name}-${index + 1}`;
    taken.add(name);
    return { name, configDir: dir, enabled: true };
  });
  return `${JSON.stringify({ _note: example._note, pool }, null, 2)}\n`;
}

function planCopy(dataDir, lead) {
  const files = walk(TEMPLATE);
  return files.map((rel) => {
    const destRel = rel === `roles/${EXAMPLE_LEAD}.md` ? `roles/${lead}.md` : rel;
    return { rel, destRel, dest: join(dataDir, destRel), exists: existsSync(join(dataDir, destRel)) };
  });
}

function copyTemplate(plan, lead) {
  const added = [];
  for (const item of plan) {
    if (item.exists) continue;
    mkdirSync(dirname(item.dest), { recursive: true });
    const source = join(TEMPLATE, item.rel);
    const bytes = readFileSync(source);
    if (lead !== EXAMPLE_LEAD && !bytes.includes(0) && bytes.includes(EXAMPLE_LEAD)) {
      writeFileSync(item.dest, bytes.toString('utf8').split(EXAMPLE_LEAD).join(lead), { mode: statSync(source).mode & 0o777 });
    } else {
      copyFileSync(source, item.dest);
    }
    added.push(item.destRel);
  }
  return added;
}

function gitCommit(dataDir, owner, files, env) {
  if (!which('git', env)) return { ok: false, message: 'git is not available' };
  const git = (args) => spawnSync('git', ['-C', dataDir, ...args], { env, encoding: 'utf8' });
  if (!existsSync(join(dataDir, '.git'))) {
    const init = git(['init', '-q', '-b', 'main']);
    if (init.status !== 0) return { ok: false, message: init.stderr.trim() };
  }
  const add = git(['add', '--', ...files]);
  if (add.status !== 0) return { ok: false, message: add.stderr.trim() };
  const name = gitValue('user.name', env) || owner;
  const email = gitValue('user.email', env) || 'pingu@localhost';
  const commit = git(['-c', `user.name=${name}`, '-c', `user.email=${email}`, '-c', 'commit.gpgsign=false', '-c', 'core.hooksPath=/dev/null', 'commit', '-q', '-m', 'Start my Pingu data dir']);
  return commit.status === 0 ? { ok: true } : { ok: false, message: (commit.stderr || commit.stdout).trim() };
}

function runInstaller(script, args, dataDir, env) {
  const result = spawnSync(join(ENGINE, 'scripts', script), args, { env: { ...env, PINGU_DATA_DIR: dataDir }, stdio: 'inherit' });
  return result.status === 0;
}

export async function init(argv, { dataDir, env = process.env }) {
  const { flags } = parseArgs(argv, { booleans: ['yes', 'no-install', 'dry-run', 'force-merge', 'help'], values: ['data-dir'] });
  if (flags.help) {
    console.log(INIT_HELP);
    return 0;
  }
  const dry = Boolean(flags['dry-run']);
  const install = !flags['no-install'];

  console.log(`Checking prerequisites (engine ${ENGINE})`);
  const results = toolChecks(env);
  const serviceCheck = serviceManagerCheck(env, { required: install });
  results.push(serviceCheck);
  const linger = install ? lingerCheck(env) : null;
  if (linger) results.push(linger);
  const answers = await gatherAnswers({ yes: Boolean(flags.yes), env });
  results.push(...loginChecks(answers.dirs, env));
  const { failed } = printResults(results);
  if (failed > 0) {
    console.error(`\n${failed} prerequisite${failed === 1 ? '' : 's'} missing. Fix the lines marked FAIL (each shows how), then run pingu init again.`);
    return 1;
  }

  const problems = validateAnswers(answers);
  if (!answers.login) console.log('\nwarn  No Tailscale login given: set PINGU_ALLOWED_LOGINS in pingu.env before the server can start.');
  if (problems.length) {
    for (const problem of problems) console.error(`FAIL  ${problem}`);
    return 2;
  }

  const empty = !existsSync(dataDir) || readdirSync(dataDir).length === 0;
  if (!empty && !flags['force-merge']) {
    console.error(`\nFAIL  ${dataDir} is not empty. pingu init will not write into it.\n      fix: choose another folder with --data-dir, or add --force-merge (existing files are kept, never overwritten).`);
    return 1;
  }

  const plan = planCopy(dataDir, answers.lead);
  const envFile = join(dataDir, 'pingu.env');
  const accountsFile = join(dataDir, 'accounts.json');
  const secrets = join(dataDir, 'secrets');
  const copyCount = plan.filter((item) => !item.exists).length;
  const keptCount = plan.length - copyCount;

  console.log(`\n${dry ? 'Plan (dry run, nothing is written)' : 'Creating'}: ${dataDir}`);
  console.log(`  copy ${copyCount} files from examples/instance/${keptCount ? ` (${keptCount} already exist and stay as they are)` : ''}`);
  console.log(`  ${existsSync(envFile) ? 'keep the existing' : 'write'} pingu.env (mode 0600) for ${answers.owner}, ${answers.city} (${answers.zone}), lead bot ${answers.lead}`);
  console.log(`  ${existsSync(accountsFile) ? 'keep the existing' : 'write'} accounts.json with ${answers.dirs.length} Claude account${answers.dirs.length === 1 ? '' : 's'}: ${answers.dirs.join(', ')}`);
  console.log('  create secrets/ (mode 0700) and make the folder a git repository with a first commit');
  if (install) console.log('  install the server unit and routine timers, start the server and check /api/health');
  else console.log('  skip installing the server and timers (--no-install)');
  if (dry) return 0;

  mkdirSync(dataDir, { recursive: true });
  const added = copyTemplate(plan, answers.lead);
  if (!existsSync(envFile)) {
    writeFileSync(envFile, renderEnv(answers), { mode: 0o600 });
    chmodSync(envFile, 0o600);
  }
  if (!existsSync(accountsFile)) {
    writeFileSync(accountsFile, renderAccounts(answers.dirs));
    added.push('accounts.json');
  }
  mkdirSync(secrets, { recursive: true, mode: 0o700 });
  chmodSync(secrets, 0o700);
  const commit = gitCommit(dataDir, answers.owner, added, env);
  console.log(commit.ok ? `Created ${dataDir} (${added.length} files committed).` : `warn  Created ${dataDir}, but the first commit failed: ${commit.message}`);

  if (!install) {
    console.log(`\nNext: pingu doctor --no-service, then run the install steps in docs/SETUP.md when you are ready.`);
    return commit.ok ? 0 : 1;
  }

  const installEnv = { ...env, PINGU_DATA_DIR: dataDir };
  console.log('\nInstalling the server and timers');
  const serverOk = runInstaller('install-server.sh', ['--enable'], dataDir, installEnv);
  const timersOk = runInstaller('install-timers.sh', [], dataDir, installEnv);
  const { config } = loadConfig(dataDir, installEnv);
  const url = localUrl(config);
  const health = await fetchHealth(url, { attempts: 8, delayMs: 1000, timeoutMs: 2000 });
  if (health.ok) console.log(`ok    the server answers at ${url} (version ${health.version ?? 'unknown'})`);
  else console.log(`FAIL  no healthy answer from ${url}/api/health (${health.reason}). See: journalctl --user -u pingu-server -n 50, then pingu doctor`);

  console.log(`
Next steps
  1. Publish the server on your tailnet:  sudo tailscale serve --bg --https=${config.PINGU_PORT || 7470} http://127.0.0.1:${config.PINGU_PORT || 7470}
  2. Check everything:                    pingu doctor
  3. Build the app and message your lead bot (${answers.lead}): ${join(ENGINE, 'docs', 'SETUP.md')}, steps 4 to 6`);
  return serverOk && timersOk && health.ok && commit.ok ? 0 : 1;
}
