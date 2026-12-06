import assert from 'node:assert/strict';
import { execFile } from 'node:child_process';
import { tmpdir } from 'node:os';
import { describe, test } from 'node:test';
import { fileURLToPath } from 'node:url';
import { settled, startServer, waitFor } from './helpers.mjs';

const PINGU_REPORT = fileURLToPath(new URL('../../bin/pingu-report', import.meta.url));

const reportCli = (s, threadId, args, input) =>
  new Promise((resolve) => {
    const env = { ...process.env, PINGU_URL: s.url, PINGU_THREAD_ID: threadId ?? '' };
    if (!threadId) delete env.PINGU_THREAD_ID;
    const child = execFile(PINGU_REPORT, args, { env }, (error, stdout, stderr) => resolve({ code: error?.code ?? 0, stdout: stdout.trim(), stderr }));
    child.stdin.end(input ?? '');
  });

async function withServer(fn) {
  const s = await startServer({ config: { stallWatchdog: true, stallCheckMs: 50, tasksTmpDir: tmpdir() } });
  try {
    await fn(s);
  } finally {
    await s.close();
  }
}

const newParent = async (s) => {
  const parent = (await s.api('POST', '/api/threads', { bot: 'brief', text: 'SAY:ok', title: 'CoS' })).body.id;
  await settled(s, parent);
  return parent;
};
const fromChild = (s, parent, child) => s.pingu.store.getMessages(parent).filter((m) => m.meta.childThreadId === child);

describe('pingu-report: updates from a child that is still working', () => {
  test('an update reaches the parent while the child holds for a subagent, and the final report follows', async () => {
    await withServer(async (s) => {
      const parent = await newParent(s);
      const child = (await s.api('POST', '/api/runs', { bot: 'acme-lead', text: 'BG_WAIT:1500 BG_DESC:Critic BG_REPLY:critic_passed SAY:On_main,_critic_running', title: 'Card fix', source: 'bot:brief', parentThreadId: parent })).body.threadId;
      await waitFor(() => s.pingu.store.getThread(child).status === 'running' && s.pingu.store.getMessages(child).some((m) => m.role === 'assistant'), { message: 'child holding' });

      const sent = await reportCli(s, child, ['Divider', 'removed,', 'on', 'main', 'as', 'abc123.']);
      assert.deepEqual([sent.code, sent.stdout], [0, parent]);
      const [update] = fromChild(s, parent, child);
      assert.equal(update.text, 'Update from Acme Lead (Card fix), still working:\n\nDivider removed, on main as abc123.');
      assert.deepEqual(update.meta, { source: 'bot:acme-lead', from: 'acme-lead', childThreadId: child, interim: true });
      assert.equal(s.pingu.runner.active.has(child), true, 'the child is still running when the update lands');

      await settled(s, child);
      await waitFor(() => fromChild(s, parent, child).length === 2, { message: 'the final report' });
      const report = fromChild(s, parent, child)[1];
      assert.match(report.text, /^Report from Acme Lead \(Card fix\):/);
      assert.equal(report.meta.interim, undefined);
      const after = await settled(s, parent);
      assert.equal(after.messages.at(-1).role, 'assistant', 'the parent ran on them');
    });
  });

  test('stdin text, bad usage, a thread with no parent and an unknown thread', async () => {
    await withServer(async (s) => {
      const parent = await newParent(s);
      const child = (await s.api('POST', '/api/runs', { bot: 'acme-lead', text: 'SAY:done', title: 'Quick', source: 'bot:brief', parentThreadId: parent })).body.threadId;
      await settled(s, child);
      await waitFor(() => fromChild(s, parent, child).length === 1, { message: 'the report' });

      const piped = await reportCli(s, child, [], 'Live on the board.\n');
      assert.deepEqual([piped.code, piped.stdout], [0, parent]);
      assert.equal(fromChild(s, parent, child).at(-1).text, 'Update from Acme Lead (Quick), still working:\n\nLive on the board.');

      assert.equal((await reportCli(s, child, [], '  \n')).code, 2, 'empty update');
      assert.equal((await reportCli(s, null, ['hi'])).code, 2, 'no thread outside a run');
      assert.equal((await reportCli(s, child, ['--nope'])).code, 2, 'unknown option');
      const top = await reportCli(s, parent, ['hi']);
      assert.equal(top.code, 3, 'a thread nobody started has no parent to update');
      assert.match(top.stderr, /not a child thread/);
      assert.equal((await reportCli(s, 'thr_missing', ['hi'])).code, 4);
      assert.equal((await s.api('POST', `/api/threads/${child}/report`, { text: 'x'.repeat(20_001) })).status, 400);
    });
  });
});
