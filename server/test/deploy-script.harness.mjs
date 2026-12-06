#!/usr/bin/env node
// Dry harness for scripts/deploy-server.sh --now (not part of `npm test`: it takes a few minutes because the
// script's health check sleeps). Run it by hand after changing the script:
//   node server/test/deploy-script.harness.mjs
// HARNESS_ONLY=<regex> runs only the scenarios whose name matches.
// It copies the script into a throwaway git repo, puts fake systemctl/journalctl/pingu-send first on PATH and points
// the script at a fake Pingu API on a random port. Nothing real is touched: no restart, no deploy, no claude.
import assert from 'node:assert/strict';
import { spawn, execFileSync } from 'node:child_process';
import { chmodSync, existsSync, mkdirSync, mkdtempSync, readFileSync, rmSync, writeFileSync } from 'node:fs';
import { createServer } from 'node:http';
import { tmpdir } from 'node:os';
import { dirname, join } from 'node:path';
import { fileURLToPath } from 'node:url';

const SCRIPT = join(dirname(fileURLToPath(import.meta.url)), '..', '..', 'scripts', 'deploy-server.sh');
const sh = (cwd, ...args) => execFileSync(args[0], args.slice(1), { cwd, encoding: 'utf8' }).trim();
const git = (cwd, ...args) => sh(cwd, 'git', '-c', 'user.name=t', '-c', 'user.email=t@t', ...args);
const sleep = (ms) => new Promise((r) => setTimeout(r, ms));

// A fake API: `mode` 'new' has /api/pause and /api/resume, 'old' answers 404 to both, like a server from before them.
function fakeApi(mode) {
  const s = { mode, paused: false, active: [], healthActive: [], calls: [], restarts: 0, onPause: null, failPauseAnswer: false, failUntilRestart: -1 };
  const threads = () => [
    { id: 'thr_1', bot: 'brief', title: 'Morning brief', status: 'running' },
    { id: 'thr_2', bot: 'northwind-lead', title: 'Fix signup', status: 'running' },
  ];
  s.server = createServer(async (req, res) => {
    let raw = '';
    for await (const chunk of req) raw += chunk;
    const body = raw ? JSON.parse(raw) : {};
    const url = req.url;
    const json = (status, data) => {
      res.writeHead(status, { 'content-type': 'application/json' });
      res.end(JSON.stringify(data));
    };
    s.calls.push(`${req.method} ${url}${raw ? ` ${raw}` : ''}`);
    if (url === '/__restarted') {
      s.restarts++;
      s.paused = false; // a new server process is never paused
      return json(200, {});
    }
    if ((url === '/api/health' || url === '/api/bots') && s.restarts <= s.failUntilRestart) return json(503, { ok: false });
    if (url === '/api/health') return json(200, { ok: true, paused: s.paused ? { until: 'x', reason: 'deploy' } : null, draining: s.paused, activeRuns: s.healthActive });
    if (url === '/api/bots') return json(200, []);
    if (url.startsWith('/api/threads')) return json(200, threads().filter((t) => s.active.includes(t.id)));
    if ((url === '/api/pause' || url === '/api/resume') && s.mode === 'old') return json(404, { error: 'not found' });
    if (url === '/api/pause' && req.method === 'POST') {
      s.paused = true;
      if (s.onPause) {
        const hook = s.onPause;
        s.onPause = null; // once: the script moves the pause later
        hook();
      }
      // A request that took effect but whose answer the script never gets.
      if (s.failPauseAnswer) return json(500, { error: 'boom' });
      return json(200, { pausedUntil: new Date(Date.now() + (body.minutes ?? 60) * 60_000).toISOString(), reason: body.reason ?? '' });
    }
    if (url === '/api/resume' && req.method === 'POST') {
      s.paused = false;
      return json(200, { pausedUntil: null });
    }
    json(404, {});
  });
  return new Promise((resolve) => s.server.listen(0, '127.0.0.1', () => resolve(Object.assign(s, { url: `http://127.0.0.1:${s.server.address().port}` }))));
}

function makeRepo(apiUrl) {
  const root = mkdtempSync(join(tmpdir(), 'pingu-deploy-harness-'));
  const repo = join(root, 'repo');
  const bin = join(root, 'fakebin');
  for (const dir of ['scripts/lib', 'bin', 'server/test', 'state/pingu']) mkdirSync(join(repo, dir), { recursive: true });
  mkdirSync(bin);
  // The copy runs its cap in seconds instead of minutes: DRAIN_MIN * 60 -> DRAIN_MIN * 3.
  const text = readFileSync(SCRIPT, 'utf8');
  assert.ok(text.includes('DRAIN_MIN * 60 ))'), 'deadline line not found');
  writeFileSync(join(repo, 'scripts', 'deploy-server.sh'), text.replace('DRAIN_MIN * 60 ))', 'DRAIN_MIN * 3 ))'));
  writeFileSync(join(repo, 'scripts', 'lib', 'paths.sh'), readFileSync(join(dirname(SCRIPT), 'lib', 'paths.sh'), 'utf8'));
  writeFileSync(join(repo, 'scripts', 'install-server.sh'), readFileSync(join(dirname(SCRIPT), 'install-server.sh'), 'utf8'));
  writeFileSync(join(repo, 'server', 'package.json'), '{"name":"x","type":"module"}\n');
  writeFileSync(join(repo, 'server', 'test', 'ok.test.mjs'), "import { test } from 'node:test';\ntest('ok', () => {});\n");
  writeFileSync(join(repo, 'bin', 'pingu-send'), `#!/usr/bin/env bash\necho "ARGS: $*" >> "${root}/sent.log"\ncat >> "${root}/sent.log"\necho >> "${root}/sent.log"\n`);
  writeFileSync(
    join(bin, 'systemctl'),
    `#!/usr/bin/env bash
case "$*" in
  *"show -p WorkingDirectory"*) if [ -f "${root}/workdir" ]; then cat "${root}/workdir"; else echo "${repo}"; fi ;;
  *"show -p MainPID"*) cat "${root}/mainpid" 2>/dev/null || echo 0 ;;
  *"show -p ExecStart"*) cat "${root}/execstart" 2>/dev/null ;;
  *daemon-reload*) echo daemon-reload >> "${root}/systemctl.log" ;;
  *restart*) echo restart >> "${root}/systemctl.log"; curl -s -X POST "${apiUrl}/__restarted" > /dev/null ;;
  *is-active*) exit 0 ;;
esac
exit 0
`,
  );
  writeFileSync(join(bin, 'ps'), `#!/usr/bin/env bash\ncat "${root}/children" 2>/dev/null\nexit 0\n`);
  writeFileSync(join(bin, 'systemd-run'), `#!/usr/bin/env bash\necho "$*" >> "${root}/systemd-run.log"\n`);
  writeFileSync(join(bin, 'journalctl'), '#!/usr/bin/env bash\necho fake journal\n');
  for (const f of [join(repo, 'bin', 'pingu-send'), join(bin, 'systemctl'), join(bin, 'ps'), join(bin, 'journalctl'), join(bin, 'systemd-run'), join(repo, 'scripts', 'deploy-server.sh'), join(repo, 'scripts', 'install-server.sh')]) chmodSync(f, 0o755);
  sh(repo, 'git', 'init', '-q', '-b', 'main');
  git(repo, 'add', '.');
  git(repo, 'commit', '-q', '-m', 'init', '--no-gpg-sign');
  const trees = sh(repo, 'git', 'rev-parse', 'HEAD:server', 'HEAD:bin').split('\n').join(' ') + ' ';
  return {
    root,
    repo,
    bin,
    trees,
    read: (name) => (existsSync(join(root, name)) ? readFileSync(join(root, name), 'utf8') : ''),
    deploys: () => readFileSync(join(repo, 'state', 'pingu', 'deploys.log'), 'utf8'),
  };
}

function runDeploy(c, env = {}, args = []) {
  return new Promise((resolve) => {
    const child = spawn('bash', [join(c.repo, 'scripts', 'deploy-server.sh'), '--now', ...args], {
      env: {
        PATH: `${c.bin}:${process.env.PATH}`,
        HOME: c.root,
        PINGU_DATA_DIR: c.repo,
        PINGU_LEAD_BOT: 'pingu-lead',
        PINGU_DEPLOY_API: c.api,
        PINGU_TESTED_TREES: c.trees,
        PINGU_DRAIN_POLL_SECONDS: '1',
        PINGU_REPORT_THREAD: 'thr_report',
        ...env,
      },
      stdio: ['ignore', 'ignore', 'pipe'],
    });
    let stderr = '';
    child.stderr.on('data', (d) => (stderr += d));
    child.on('close', (code) => resolve({ code, stderr }));
  });
}

function runSchedule(c, env = {}) {
  try {
    const out = execFileSync('bash', [join(c.repo, 'scripts', 'deploy-server.sh')], { env: { PATH: `${c.bin}:${process.env.PATH}`, HOME: c.root, PINGU_DATA_DIR: c.repo, PINGU_LEAD_BOT: 'pingu-lead', ...env }, encoding: 'utf8' });
    return { code: 0, out };
  } catch (e) {
    return { code: e.status, out: String(e.stdout) };
  }
}

const execStart = (...argv) => `{ path=/usr/bin/node ; argv[]=/usr/bin/node --disable-warning=ExperimentalWarning ${argv.join(' ')} ; ignore_errors=no ; start_time=[n/a] ; status=0/0 }\n`;

function addUnitTemplate(c) {
  writeFileSync(join(c.repo, 'server', 'pingu-server.service.in'), '[Service]\nExecStart=@NODE@ @ENGINE@/server/index.mjs\n');
  git(c.repo, 'add', '.');
  git(c.repo, 'commit', '-q', '-m', 'unit', '--no-gpg-sign');
  c.trees = sh(c.repo, 'git', 'rev-parse', 'HEAD:server', 'HEAD:bin').split('\n').join(' ') + ' ';
  mkdirSync(join(c.root, '.config', 'systemd', 'user'), { recursive: true });
  writeFileSync(join(c.root, '.config', 'systemd', 'user', 'pingu-server.service'), '[Service]\nExecStart=/usr/bin/node server/index.mjs\n');
}

async function scenario(name, mode, fn) {
  if (process.env.HARNESS_ONLY && !new RegExp(process.env.HARNESS_ONLY).test(name)) return;
  const api = await fakeApi(mode);
  const c = makeRepo(api.url);
  c.api = api.url;
  const started = Date.now();
  try {
    await fn(api, c);
    console.log(`ok   ${name} (${Math.round((Date.now() - started) / 1000)}s)`);
  } catch (error) {
    console.log(`FAIL ${name}`);
    console.log(error);
    process.exitCode = 1;
  } finally {
    api.server.close();
    api.server.closeAllConnections?.();
    rmSync(c.root, { recursive: true, force: true });
  }
}

const pauses = (api) => api.calls.filter((c) => c.startsWith('POST /api/pause'));
const resumes = (api) => api.calls.filter((c) => c === 'POST /api/resume');
const lastPauseCall = (api) => api.calls.filter((c) => c.startsWith('POST /api/pause') || c === 'POST /api/resume').at(-1);

execFileSync('bash', ['-n', SCRIPT]);
console.log('ok   bash -n scripts/deploy-server.sh');

await scenario('active runs drain: restart only after they finish, paused once and extended, new server not paused', 'new', async (api, c) => {
  api.active = ['thr_1', 'thr_2'];
  setTimeout(() => (api.active = ['thr_2']), 1500);
  setTimeout(() => (api.active = []), 3000);
  const t0 = Date.now();
  const { code } = await runDeploy(c);
  assert.equal(code, 0);
  assert.ok(Date.now() - t0 >= 3000, 'waited for the active runs');
  const [first, extend] = pauses(api);
  assert.match(first, /"minutes":12,"reason":"deploy [0-9a-f]{7,}"/, 'cap + 2 minutes, reason with the sha');
  assert.match(extend, /"minutes":10,/, 'the pause is moved before the second verify step');
  assert.equal(pauses(api).length, 2);
  assert.equal(api.restarts, 1);
  assert.equal(api.paused, false);
  const order = api.calls.map((x) => (x.startsWith('POST /api/pause') ? 'pause' : x === 'POST /api/resume' ? 'resume' : x === 'POST /__restarted' ? 'restart' : '')).filter(Boolean);
  assert.ok(order.indexOf('restart') > order.lastIndexOf('pause'), 'paused (and extended) before restarting');
  assert.match(c.deploys(), /drained\n.* deployed\n/);
  assert.match(c.read('sent.log'), /ARGS: pingu-lead --thread thr_report[\s\S]*deployed at [0-9a-f]+/);
  assert.ok(!c.read('sent.log').includes('nterrupted'));
});

await scenario('timeout, action deploy: restarts anyway and names the interrupted runs', 'new', async (api, c) => {
  api.active = ['thr_1', 'thr_2'];
  const { code } = await runDeploy(c, { PINGU_DRAIN_MAX_MIN: '1' }); // 3 s in this harness
  assert.equal(code, 0);
  assert.equal(api.restarts, 1);
  assert.match(c.deploys(), /drain-timeout-deployed/);
  const sent = c.read('sent.log');
  assert.match(sent, /deployed at [0-9a-f]+/);
  assert.match(sent, /drain timed out/);
  assert.match(sent, /Interrupted by the restart/);
  assert.match(sent, /- thr_1 \(brief: Morning brief\)/);
  assert.match(sent, /- thr_2 \(northwind-lead: Fix signup\)/);
});

await scenario('timeout, action abort: lifts the pause, restarts nothing, says it gave up', 'new', async (api, c) => {
  api.active = ['thr_1'];
  const { code } = await runDeploy(c, { PINGU_DRAIN_MAX_MIN: '1', PINGU_DRAIN_TIMEOUT_ACTION: 'abort' });
  assert.equal(code, 1);
  assert.equal(api.restarts, 0);
  assert.equal(api.paused, false);
  assert.equal(lastPauseCall(api), 'POST /api/resume');
  assert.match(c.deploys(), /drain-aborted/);
  assert.match(c.read('sent.log'), /FAILED: Pingu server deploy gave up[\s\S]*nothing was restarted[\s\S]*thr_1 \(brief: Morning brief\)/);
});

const setChildren = (c, lines) => {
  writeFileSync(join(c.root, 'mainpid'), '4100\n');
  writeFileSync(join(c.root, 'children'), lines.map(([pid, comm]) => `${String(pid).padStart(7)} ${comm}`).join('\n') + '\n');
};

await scenario('DB says idle but health lists an active run, action abort: nothing restarts and the run is named', 'new', async (api, c) => {
  api.active = [];
  api.healthActive = ['thr_live'];
  const { code } = await runDeploy(c, { PINGU_DRAIN_MAX_MIN: '1', PINGU_DRAIN_TIMEOUT_ACTION: 'abort' });
  assert.equal(code, 1);
  assert.equal(api.restarts, 0);
  assert.equal(api.paused, false);
  assert.match(c.deploys(), /drain-aborted/);
  assert.match(c.read('sent.log'), /gave up[\s\S]*- thr_live/);
});

await scenario('DB and health say idle but a claude child is alive, action abort: nothing restarts and the pid is named', 'new', async (api, c) => {
  api.active = [];
  setChildren(c, [[4242, 'claude'], [4243, 'node']]);
  const { code } = await runDeploy(c, { PINGU_DRAIN_MAX_MIN: '1', PINGU_DRAIN_TIMEOUT_ACTION: 'abort' });
  assert.equal(code, 1);
  assert.equal(api.restarts, 0);
  assert.match(c.deploys(), /drain-aborted/);
  const sent = c.read('sent.log');
  assert.match(sent, /- claude process 4242/);
  assert.doesNotMatch(sent, /4243/);
});

await scenario('a claude child that exits while draining: the deploy waits for it, then restarts', 'new', async (api, c) => {
  api.active = [];
  setChildren(c, [[4242, 'claude']]);
  setTimeout(() => writeFileSync(join(c.root, 'children'), ''), 1500);
  const t0 = Date.now();
  const { code } = await runDeploy(c);
  assert.equal(code, 0);
  assert.ok(Date.now() - t0 >= 1500, 'waited for the child');
  assert.equal(api.restarts, 1);
  assert.match(c.deploys(), /drained\n.* deployed\n/);
});

await scenario('only non-claude children and an empty health list: counts as idle', 'new', async (api, c) => {
  api.active = [];
  setChildren(c, [[4243, 'node'], [4244, 'bash']]);
  const { code } = await runDeploy(c);
  assert.equal(code, 0);
  assert.equal(api.restarts, 1);
});

await scenario('timeout, action deploy: restarts and names health runs and claude pids as interrupted', 'new', async (api, c) => {
  api.active = [];
  api.healthActive = ['thr_live'];
  setChildren(c, [[4242, 'claude']]);
  const { code } = await runDeploy(c, { PINGU_DRAIN_MAX_MIN: '1' });
  assert.equal(code, 0);
  assert.equal(api.restarts, 1);
  const sent = c.read('sent.log');
  assert.match(sent, /Interrupted by the restart[\s\S]*- thr_live/);
  assert.match(sent, /- claude process 4242/);
});

await scenario('uncommitted changes before the pause: nothing paused, nothing restarted', 'new', async (api, c) => {
  writeFileSync(join(c.repo, 'server', 'dirty.mjs'), 'x\n');
  const { code } = await runDeploy(c);
  assert.equal(code, 1);
  assert.deepEqual(pauses(api), []);
  assert.deepEqual(resumes(api), [], 'nothing held, nothing to release');
  assert.equal(api.restarts, 0);
  assert.match(c.read('sent.log'), /uncommitted changes/);
});

await scenario('uncommitted changes appear while paused: the pause is lifted and nothing restarts', 'new', async (api, c) => {
  api.active = [];
  api.onPause = () => writeFileSync(join(c.repo, 'server', 'dirty.mjs'), 'x\n');
  const { code } = await runDeploy(c);
  assert.equal(code, 1);
  assert.equal(api.restarts, 0);
  assert.equal(api.paused, false);
  assert.equal(lastPauseCall(api), 'POST /api/resume');
  assert.match(c.deploys(), /refused-dirty/);
});

await scenario('tests fail after the code changed while paused: the pause is lifted', 'new', async (api, c) => {
  api.onPause = () => {
    writeFileSync(join(c.repo, 'server', 'test', 'ok.test.mjs'), "import { test } from 'node:test';\ntest('bad', () => { throw new Error('no'); });\n");
    git(c.repo, 'commit', '-q', '-am', 'break', '--no-gpg-sign');
  };
  const { code } = await runDeploy(c);
  assert.equal(code, 1);
  assert.equal(api.restarts, 0);
  assert.equal(api.paused, false);
  assert.match(c.deploys(), /refused-tests/);
});

await scenario('a script error lifts the pause', 'new', async (api, c) => {
  api.active = [];
  // Make `install -D` fail: the unit file exists in server/ but its target directory is a file.
  writeFileSync(join(c.repo, 'server', 'pingu-server.service.in'), '[Service]\n');
  git(c.repo, 'add', '.');
  git(c.repo, 'commit', '-q', '-m', 'unit', '--no-gpg-sign');
  c.trees = sh(c.repo, 'git', 'rev-parse', 'HEAD:server', 'HEAD:bin').split('\n').join(' ') + ' ';
  mkdirSync(join(c.root, '.config', 'systemd'), { recursive: true });
  writeFileSync(join(c.root, '.config', 'systemd', 'user'), 'not a directory');
  const { code, stderr } = await runDeploy(c);
  assert.notEqual(code, 0);
  assert.match(stderr, /stopped with an error/);
  assert.equal(api.restarts, 0);
  assert.equal(api.paused, false, 'the pause was lifted by the error path');
});

await scenario('a server that cannot be paused: waits for idle, never touches /api/drain, restarts once nothing is running', 'old', async (api, c) => {
  api.active = ['thr_1'];
  setTimeout(() => (api.active = []), 1500);
  const { code } = await runDeploy(c);
  assert.equal(code, 0);
  assert.ok(!api.calls.some((x) => x.includes('/api/drain')), 'a POST there would start the report drain');
  assert.equal(api.restarts, 1);
  assert.match(c.read('sent.log'), /could not be paused/);
});

await scenario('server/ changes while paused and the tests pass: the new commit is what gets recorded', 'new', async (api, c) => {
  let moved;
  api.onPause = () => {
    writeFileSync(join(c.repo, 'server', 'extra.mjs'), 'export {};\n');
    git(c.repo, 'add', '.');
    git(c.repo, 'commit', '-q', '-m', 'second', '--no-gpg-sign');
    moved = sh(c.repo, 'git', 'rev-parse', '--short', 'HEAD');
  };
  const first = sh(c.repo, 'git', 'rev-parse', '--short', 'HEAD');
  const { code } = await runDeploy(c);
  assert.equal(code, 0);
  assert.notEqual(moved, first);
  assert.equal(api.restarts, 1);
  assert.equal(readFileSync(join(c.repo, 'state', 'pingu', 'last-good-commit'), 'utf8').trim(), moved, 'last-good is the deployed commit');
  assert.match(c.deploys(), new RegExp(`${moved} deployed`));
  assert.match(c.read('sent.log'), new RegExp(`deployed at ${moved}`));
});

await scenario('the same commit deployed twice: the second run does nothing', 'new', async (api, c) => {
  const head = sh(c.repo, 'git', 'rev-parse', '--short', 'HEAD');
  writeFileSync(join(c.repo, 'state', 'pingu', 'last-good-commit'), `${head}\n`);
  const { code } = await runDeploy(c);
  assert.equal(code, 0);
  assert.equal(api.restarts, 0);
  assert.deepEqual(pauses(api), [], 'no pause for a no-op');
  assert.match(c.deploys(), /already-deployed/);
  assert.match(c.read('sent.log'), /already running [0-9a-f]+ and is healthy/);
});

await scenario('--force deploys a commit that is already deployed', 'new', async (api, c) => {
  const head = sh(c.repo, 'git', 'rev-parse', '--short', 'HEAD');
  writeFileSync(join(c.repo, 'state', 'pingu', 'last-good-commit'), `${head}\n`);
  const { code } = await runDeploy(c, {}, ['--force']);
  assert.equal(code, 0);
  assert.equal(api.restarts, 1);
  assert.doesNotMatch(c.deploys(), /already-deployed/);
  assert.match(c.deploys(), /drained\n.* deployed\n/);
});

await scenario('a pause request that took effect but errored is still lifted', 'new', async (api, c) => {
  api.failPauseAnswer = true;
  api.active = ['thr_1'];
  const { code } = await runDeploy(c, { PINGU_DRAIN_MAX_MIN: '1', PINGU_DRAIN_TIMEOUT_ACTION: 'abort' });
  assert.equal(code, 1);
  assert.equal(api.paused, false);
  assert.equal(lastPauseCall(api), 'POST /api/resume');
});

await scenario('bad settings are refused before anything is scheduled', 'new', async (api, c) => {
  const run = (env) => {
    try {
      return { code: 0, out: execFileSync('bash', [join(c.repo, 'scripts', 'deploy-server.sh')], { env: { PATH: `${c.bin}:${process.env.PATH}`, HOME: c.root, PINGU_DATA_DIR: c.repo, ...env }, encoding: 'utf8' }) };
    } catch (e) {
      return { code: e.status, out: String(e.stdout) };
    }
  };
  const action = run({ PINGU_DRAIN_TIMEOUT_ACTION: 'yolo' });
  assert.equal(action.code, 1);
  assert.match(action.out, /PINGU_DRAIN_TIMEOUT_ACTION must be deploy or abort/);
  for (const bad of ['0', 'soon', '170', '-5']) {
    const minutes = run({ PINGU_DRAIN_MAX_MIN: bad });
    assert.equal(minutes.code, 1, `PINGU_DRAIN_MAX_MIN=${bad}`);
    assert.match(minutes.out, /PINGU_DRAIN_MAX_MIN must be a whole number/);
  }
});

await scenario('legacy relative ExecStart passes the checkout check and the report bot is passed on', 'new', async (_api, c) => {
  writeFileSync(join(c.root, 'execstart'), execStart('server/index.mjs'));
  const run = runSchedule(c);
  assert.equal(run.code, 0, run.out);
  assert.match(run.out, /Deploy scheduled/);
  writeFileSync(join(c.root, 'workdir'), join(c.root, 'elsewhere') + '\n');
  const wrong = runSchedule(c);
  assert.equal(wrong.code, 1);
  assert.match(wrong.out, /Set PINGU_DATA_DIR to the data dir the unit runs in/);
  assert.ok(c.read('systemd-run.log').split('\n').filter(Boolean).length === 1, 'nothing more was scheduled');
  writeFileSync(join(c.root, 'workdir'), '\n');
  assert.equal(runSchedule(c).code, 0, 'an empty WorkingDirectory is not checked');
  rmSync(join(c.root, 'workdir'));
  rmSync(join(c.root, 'systemd-run.log'));
  assert.equal(runSchedule(c).code, 0);
  assert.match(c.read('systemd-run.log'), /--setenv=PINGU_REPORT_BOT=pingu-lead /, 'defaults to the lead bot');
  rmSync(join(c.root, 'systemd-run.log'));
  const owned = runSchedule(c, { PINGU_BOT: 'northwind-lead' });
  assert.equal(owned.code, 0, owned.out);
  assert.match(c.read('systemd-run.log'), /--setenv=PINGU_REPORT_BOT=northwind-lead /, 'the bot that owns the thread');
  rmSync(join(c.root, 'systemd-run.log'));
  const explicit = runSchedule(c, { PINGU_BOT: 'northwind-lead', PINGU_REPORT_BOT: 'acme-ops' });
  assert.equal(explicit.code, 0, explicit.out);
  assert.match(c.read('systemd-run.log'), /--setenv=PINGU_REPORT_BOT=acme-ops /, 'an explicit report bot wins');
});

await scenario('an absolute ExecStart for this checkout passes, one for another engine path is refused', 'new', async (_api, c) => {
  writeFileSync(join(c.root, 'execstart'), execStart(`${c.repo}/server/index.mjs`));
  const same = runSchedule(c);
  assert.equal(same.code, 0, same.out);
  assert.ok(c.read('systemd-run.log').includes('--now'));
  rmSync(join(c.root, 'systemd-run.log'));
  writeFileSync(join(c.root, 'execstart'), execStart('/opt/other-engine/server/index.mjs'));
  const other = runSchedule(c);
  assert.equal(other.code, 1);
  assert.match(other.out, /runs \/opt\/other-engine\/server\/index\.mjs, a different engine checkout/);
  assert.equal(c.read('systemd-run.log'), '', 'nothing scheduled');
});

await scenario('unhealthy after the unit changed with no last good commit: the previous unit comes back', 'new', async (api, c) => {
  addUnitTemplate(c);
  api.failUntilRestart = 1;
  const { code } = await runDeploy(c);
  assert.equal(code, 1);
  assert.equal(api.restarts, 2, 'restarted once on the new unit and once on the restored one');
  const unit = join(c.root, '.config', 'systemd', 'user', 'pingu-server.service');
  assert.equal(readFileSync(unit, 'utf8'), '[Service]\nExecStart=/usr/bin/node server/index.mjs\n', 'the previous unit is back');
  assert.equal(readFileSync(join(c.repo, 'state', 'pingu', 'pingu-server.service.previous'), 'utf8'), '[Service]\nExecStart=/usr/bin/node server/index.mjs\n');
  assert.match(c.deploys(), /rolled-back-to-previous-unit/);
  assert.ok(!existsSync(join(c.repo, 'state', 'pingu', 'last-good-commit')));
  assert.match(c.read('sent.log'), /FAILED: [^\n]*rolled back to the previous systemd unit \(no last good commit\) and is healthy again/);
  assert.equal(c.read('systemctl.log').split('\n').filter((l) => l === 'daemon-reload').length, 2, 'reloaded after installing and after restoring');
});

await scenario('a stale .previous is dropped when no unit existed before the install', 'new', async (api, c) => {
  addUnitTemplate(c);
  rmSync(join(c.root, '.config', 'systemd', 'user', 'pingu-server.service'));
  writeFileSync(join(c.repo, 'state', 'pingu', 'pingu-server.service.previous'), 'STALE\n');
  api.failUntilRestart = 1;
  const { code } = await runDeploy(c);
  assert.equal(code, 1);
  assert.ok(!existsSync(join(c.repo, 'state', 'pingu', 'pingu-server.service.previous')), 'the stale file is gone');
  assert.match(c.deploys(), /unhealthy-no-rollback/);
  assert.ok(!existsSync(join(c.root, '.config', 'systemd', 'user', 'pingu-server.service')) || !readFileSync(join(c.root, '.config', 'systemd', 'user', 'pingu-server.service'), 'utf8').includes('STALE'));
});

await scenario('unhealthy after the unit changed and the previous unit is unhealthy too: says so', 'new', async (api, c) => {
  addUnitTemplate(c);
  api.failUntilRestart = 2;
  const { code } = await runDeploy(c);
  assert.equal(code, 1);
  assert.equal(api.restarts, 2);
  assert.match(c.deploys(), /previous-unit-unhealthy/);
  assert.match(c.read('sent.log'), /rollback to the previous systemd unit \(no last good commit\) is unhealthy too/);
});

await scenario('unhealthy with no last good commit and no unit change: keeps the old behaviour', 'new', async (api, c) => {
  api.failUntilRestart = 1;
  const { code } = await runDeploy(c);
  assert.equal(code, 1);
  assert.equal(api.restarts, 1);
  assert.match(c.deploys(), /unhealthy-no-rollback/);
  assert.match(c.read('sent.log'), /no last good commit to roll back to/);
});

await sleep(0);
