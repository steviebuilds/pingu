import assert from 'node:assert/strict';
import { execFile } from 'node:child_process';
import { after, before, describe, test } from 'node:test';
import { fileURLToPath } from 'node:url';
import { collectEvents, settled, startServer } from './helpers.mjs';

const PINGU_SEND = fileURLToPath(new URL('../../bin/pingu-send', import.meta.url));

describe('read-only and ephemeral runs', () => {
  let s;
  before(async () => {
    s = await startServer();
  });
  after(() => s.close());

  const starts = (threadId) => s.calls().filter((c) => c.event === 'start' && c.env.PINGU_THREAD_ID === threadId);
  const preambleOf = (call) => call.args[call.args.indexOf('--append-system-prompt') + 1];

  test('a read-only run gets only Read, Grep and Glob and no MCP servers, and stays that way', async () => {
    const plain = await s.api('POST', '/api/runs', { bot: 'brief', text: 'SAY:plain', source: 'heartbeat' });
    await settled(s, plain.body.threadId);
    const [plainCall] = starts(plain.body.threadId);
    assert.ok(!plainCall.args.includes('--tools') && !plainCall.args.includes('--strict-mcp-config'));

    const run = await s.api('POST', '/api/runs', { bot: 'brief', text: 'SAY:found it', source: 'schedule', readOnly: true });
    const { thread } = await settled(s, run.body.threadId);
    assert.equal(thread.readOnly, true);
    const [call] = starts(thread.id);
    assert.equal(call.args[call.args.indexOf('--tools') + 1], 'Read,Grep,Glob');
    assert.ok(call.args.includes('--strict-mcp-config'));
    assert.ok(!call.args.includes('--mcp-config'));
    const deny = JSON.parse(call.args[call.args.indexOf('--settings') + 1]).permissions.deny;
    assert.ok(deny.some((r) => /^Read\(\/\/.*\/pingu\.env\)$/.test(r)) && deny.some((r) => /^Read\(\/\/.*\/crew\.env\)$/.test(r)) && deny.some((r) => r.startsWith('Grep(//') && r.endsWith('/.*/**)')) && deny.includes('Read(//**/.env)'));
    assert.ok(deny.every((r) => /^(Read|Grep|Glob)\(\/\//.test(r)), 'every deny rule is absolute');
    assert.equal(JSON.parse(plainCall.args[plainCall.args.indexOf('--settings') + 1]).permissions, undefined);
    assert.match(preambleOf(call), /This is a read-only run: you have only Read, Grep and Glob\./);
    assert.doesNotMatch(preambleOf(call), /pingu-send/);
    assert.match(preambleOf(plainCall), /pingu-send/);

    // A later message on the thread (a resume) is still read-only, even if the caller doesn't repeat the flag.
    await s.api('POST', '/api/runs', { threadId: thread.id, text: 'SAY:again', source: 'schedule' });
    await settled(s, thread.id);
    const later = starts(thread.id).at(-1);
    assert.ok(later.args.includes('--resume'));
    assert.equal(later.args[later.args.indexOf('--tools') + 1], 'Read,Grep,Glob');
    assert.ok(later.args.includes('--strict-mcp-config'));
    // Read-only is fixed at creation: it can't be lifted, and it can't be added to a thread that may have a full-tools process running.
    assert.equal((await s.api('POST', '/api/runs', { threadId: thread.id, text: 'x', source: 'schedule', readOnly: false })).status, 400);
    const full = await s.api('POST', '/api/runs', { bot: 'brief', text: 'SAY:full', source: 'schedule' });
    await settled(s, full.body.threadId);
    assert.equal((await s.api('POST', '/api/runs', { threadId: full.body.threadId, text: 'x', source: 'schedule', readOnly: true })).status, 400);
    // The apps' endpoint can't make a read-only or ephemeral thread.
    const app = await s.api('POST', '/api/threads', { bot: 'brief', text: 'SAY:app', readOnly: true, ephemeral: true });
    assert.equal(app.status, 201);
    assert.equal((await settled(s, app.body.id)).thread.readOnly, false);
    assert.ok(!starts(app.body.id)[0].args.includes('--tools'));
  });

  test('an ephemeral waited run returns the reply, then the thread is deleted without flagging Alex', async () => {
    const parent = await s.api('POST', '/api/threads', { bot: 'chief-of-staff', text: 'SAY:parent' });
    await settled(s, parent.body.id);
    const stream = await collectEvents(s.url);
    const run = await s.api('POST', '/api/runs', {
      bot: 'brief', text: 'SAY:findings\n\nNEEDS_OWNER', source: 'bot:chief-of-staff', parentThreadId: parent.body.id, wait: true, ephemeral: true, readOnly: true,
    });
    assert.equal(run.status, 200);
    assert.deepEqual([run.body.ok, run.body.reply, run.body.deleted], [true, 'findings', true]);
    assert.equal((await s.api('GET', `/api/threads/${run.body.threadId}`)).status, 404);
    assert.deepEqual((await s.api('GET', '/api/inbox')).body, []);
    await stream.stop();
    assert.ok(stream.events.some((e) => e.type === 'thread.deleted' && e.data.id === run.body.threadId));
    const updates = stream.events.filter((e) => e.type === 'thread.updated' && e.data.id === run.body.threadId);
    assert.ok(updates.every((e) => !e.data.needsYou && !e.data.unread));
    const { messages } = await settled(s, parent.body.id);
    assert.ok(!messages.some((m) => m.meta?.childThreadId === run.body.threadId), 'no report to the parent');

    const failed = await s.api('POST', '/api/runs', { bot: 'brief', text: 'CRASH', source: 'schedule', wait: true, ephemeral: true, readOnly: true });
    assert.equal(failed.body.ok, false);
    assert.equal(failed.body.deleted, true);
    assert.equal((await s.api('GET', `/api/threads/${failed.body.threadId}`)).status, 404);
    assert.deepEqual((await s.api('GET', '/api/inbox')).body, []);
  });

  test('ephemeral needs wait, read-only, a new thread and a source other than the owner', async () => {
    const run = (extra) => s.api('POST', '/api/runs', { bot: 'brief', text: 'SAY:x', source: 'schedule', ephemeral: true, ...extra });
    const noWait = await run({ readOnly: true });
    assert.equal(noWait.status, 400);
    assert.match(noWait.body.error, /wait/);
    assert.match((await run({ wait: true })).body.error, /readOnly/);
    assert.equal((await run({ wait: true, readOnly: true, source: 'steve' })).status, 400);
    assert.equal((await run({ wait: true, readOnly: true, ephemeral: 'yes' })).status, 400);
    const existing = await s.api('POST', '/api/threads', { bot: 'brief', text: 'SAY:keep me' });
    await settled(s, existing.body.id);
    const reuse = await run({ threadId: existing.body.id, wait: true, readOnly: true });
    assert.equal(reuse.status, 400);
    assert.equal((await s.api('GET', `/api/threads/${existing.body.id}`)).status, 200);
  });

  test('pingu-send --read-only --ephemeral maps to the API fields', async () => {
    const send = (args, input) =>
      new Promise((resolve) => {
        const child = execFile(PINGU_SEND, args, { env: { ...process.env, PINGU_URL: s.url, PINGU_BOT: '', PINGU_THREAD_ID: '' } }, (error, stdout, stderr) =>
          resolve({ code: error?.code ?? 0, stdout: stdout.trim(), stderr }),
        );
        child.stdin.end(input);
      });
    const ok = await send(['brief', '--wait', '--read-only', '--ephemeral'], 'SAY:{"findings":[]}');
    assert.deepEqual([ok.code, ok.stdout], [0, '{"findings":[]}']);
    const call = s.calls().filter((c) => c.event === 'start' && c.prompt.includes('findings')).at(-1);
    assert.ok(call.args.includes('--strict-mcp-config'));
    assert.equal((await s.api('GET', `/api/threads/${call.env.PINGU_THREAD_ID}`)).status, 404, 'the thread is gone');
    const bad = await send(['brief', '--ephemeral', '--read-only'], 'SAY:x');
    assert.equal(bad.code, 2);
    assert.match(bad.stderr, /--ephemeral needs --wait/);
  });
});

describe('read-only runs across a usage limit', () => {
  let s;
  before(async () => {
    s = await startServer();
  });
  after(() => s.close());

  test('a read-only thread stays read-only when a usage limit moves it to the next account', async () => {
    const run = await s.api('POST', '/api/runs', { bot: 'brief', text: 'LIMIT_ON:acct-a SAY:moved', source: 'schedule', readOnly: true });
    const { thread } = await settled(s, run.body.threadId);
    assert.equal(thread.account, 'b');
    const calls = s.calls().filter((c) => c.event === 'start' && c.env.PINGU_THREAD_ID === thread.id);
    assert.deepEqual(calls.map((c) => c.configDir), ['acct-a', 'acct-b']);
    for (const call of calls) {
      assert.equal(call.args[call.args.indexOf('--tools') + 1], 'Read,Grep,Glob');
      assert.ok(call.args.includes('--strict-mcp-config'));
    }
  });
});
