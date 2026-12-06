import { chmodSync, mkdirSync, mkdtempSync, readFileSync, rmSync, writeFileSync } from 'node:fs';
import { tmpdir } from 'node:os';
import { dirname, join } from 'node:path';
import { fileURLToPath } from 'node:url';
import { createPingu } from '../app.mjs';
import { ENGINE_DIR } from '../config.mjs';

export const FAKE_CLAUDE = join(dirname(fileURLToPath(import.meta.url)), 'fake-claude.mjs');
chmodSync(FAKE_CLAUDE, 0o755);
for (const key of Object.keys(process.env)) if (key.startsWith('CREW_') || key.startsWith('PINGU_')) delete process.env[key];

export async function startServer(overrides = {}) {
  const root = mkdtempSync(join(tmpdir(), 'pingu-test-'));
  const dataDir = join(root, 'data');
  const stateDir = join(dataDir, 'state');
  mkdirSync(join(dataDir, 'roles'), { recursive: true });
  mkdirSync(stateDir, { recursive: true });
  writeFileSync(
    join(dataDir, 'bots.json'),
    JSON.stringify({
      _note: 'test',
      brief: { name: 'Brief', model: 'claude-sonnet-5-5', effort: 'medium' },
      'acme-lead': { name: 'Acme Lead', model: 'claude-opus-5-5', effort: 'high' },
      'chief-of-staff': { name: 'Chief of Staff', model: 'claude-sonnet-5-5', effort: 'medium' },
    }),
  );
  writeFileSync(join(dataDir, 'roles', 'brief.md'), '# Brief\n\n**Account:** x\n\n## Job\nWrite the **morning** brief.\n\nMore.\n');
  writeFileSync(
    join(dataDir, 'accounts.json'),
    JSON.stringify({
      pool: [
        { name: 'a', configDir: join(root, 'acct-a'), enabled: true },
        { name: 'b', configDir: join(root, 'acct-b'), enabled: true },
        { name: 'g', configDir: join(root, 'acct-g'), enabled: true, onlyFor: ['acme-lead'] },
      ],
      cooldownMinutes: 60,
      ...overrides.accounts,
    }),
  );
  const logFile = join(root, 'claude.log');
  process.env.FAKE_CLAUDE_LOG = logFile;
  process.env.ANTHROPIC_API_KEY = 'must-not-leak';
  const config = {
    host: '127.0.0.1',
    port: 0,
    dataDir,
    engineDir: ENGINE_DIR,
    stateDir,
    dbFile: join(stateDir, 'pingu', 'pingu.db'),
    claudeBin: FAKE_CLAUDE,
    tokenDir: join(root, 'claude-tokens'), // setup-token files (tests that want a token seat write one here); never the real ~/.config
    maxRuns: 4,
    minAvailableMb: 0,
    memInfoFile: join(root, 'meminfo'),
    memCgroupDir: '',
    runMemMb: 0,
    memRetryMs: 100,
    runTimeoutMs: 30_000,
    compactTokens: 150_000,
    resumeCompactTokens: 60_000,
    resumeCompactIdleMs: 3_600_000,
    allowedLogins: ['alex@example.com'],
    ownerName: 'Alex',
    hostName: 'Pingu Box',
    sshHost: 'pingu-box',
    tz: 'Europe/Lisbon',
    city: 'Lisbon',
    publicUrl: 'http://127.0.0.1:0',
    generateTitles: false, // titles.test.mjs turns this on; elsewhere it would add calls to the fake claude
    titleModel: 'claude-haiku-5-5',
    titleTimeoutMs: 5000,
    ...overrides.config,
  };
  const pingu = createPingu(config);
  pingu.runner.recover();
  const port = await pingu.listen(0, '127.0.0.1');
  const url = `http://127.0.0.1:${port}`;
  config.publicUrl = url;
  return {
    root,
    dataDir,
    engineDir: ENGINE_DIR,
    stateDir,
    config,
    pingu,
    url,
    calls: () =>
      readFileSync(logFile, 'utf8')
        .trim()
        .split('\n')
        .filter(Boolean)
        .map((l) => JSON.parse(l)),
    api: (method, path, body, headers = {}) => api(url, method, path, body, headers),
    async close() {
      await pingu.close();
      rmSync(root, { recursive: true, force: true });
    },
  };
}

export async function api(url, method, path, body, headers = {}) {
  const res = await fetch(url + path, {
    method,
    headers: { ...(body ? { 'content-type': 'application/json' } : {}), ...headers },
    body: body ? JSON.stringify(body) : undefined,
  });
  const text = await res.text();
  return { status: res.status, body: text ? JSON.parse(text) : null };
}

export async function waitFor(check, { timeout = 15000, interval = 25, message = 'condition' } = {}) {
  const until = Date.now() + timeout;
  for (;;) {
    const value = await check();
    if (value) return value;
    if (Date.now() > until) throw new Error(`timed out waiting for ${message}`);
    await new Promise((r) => setTimeout(r, interval));
  }
}

// Waits until the thread is idle/failed with nothing queued (or deleted -> null).
export async function settled(server, threadId, timeout = 15000) {
  return waitFor(
    async () => {
      const { status, body } = await server.api('GET', `/api/threads/${threadId}`);
      if (status === 404) return { deleted: true };
      return ['idle', 'failed'].includes(body.thread.status) && !server.pingu.store.hasPending(threadId) && !server.pingu.runner.active.has(threadId) ? body : null;
    },
    { timeout, message: `thread ${threadId} to settle` },
  );
}

// Collects SSE events from /api/events until stop() is called.
export async function collectEvents(url, headers = {}) {
  const controller = new AbortController();
  const res = await fetch(`${url}/api/events`, { headers, signal: controller.signal });
  const events = [];
  const reader = res.body.getReader();
  const decoder = new TextDecoder();
  let buffer = '';
  const pump = (async () => {
    try {
      for (;;) {
        const { value, done } = await reader.read();
        if (done) break;
        buffer += decoder.decode(value, { stream: true });
        let index;
        while ((index = buffer.indexOf('\n\n')) >= 0) {
          const frame = buffer.slice(0, index);
          buffer = buffer.slice(index + 2);
          const type = frame.match(/^event: (.*)$/m)?.[1];
          const data = frame.match(/^data: (.*)$/m)?.[1];
          if (type) events.push({ type, data: JSON.parse(data) });
        }
      }
    } catch {}
  })();
  return {
    status: res.status,
    events,
    async stop() {
      controller.abort();
      await pump;
    },
  };
}
