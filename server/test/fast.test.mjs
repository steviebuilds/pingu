import assert from 'node:assert/strict';
import { readFileSync, writeFileSync } from 'node:fs';
import { join } from 'node:path';
import { test } from 'node:test';
import { settled, startServer } from './helpers.mjs';

test('run settings: fast mode (bot default, per-thread override, the outcome the CLI reports) and hidden skills', async () => {
  const s = await startServer();
  try {
    const botsFile = join(s.dataDir, 'bots.json');
    const bots = JSON.parse(readFileSync(botsFile, 'utf8'));
    bots.brief.fast = true;
    writeFileSync(botsFile, JSON.stringify(bots));
    assert.equal((await s.api('GET', '/api/bots')).body.find((b) => b.id === 'brief').fast, true);

    const settingsOf = (threadId) => {
      const call = s.calls().filter((c) => c.event === 'start' && c.env.PINGU_THREAD_ID === threadId).at(-1);
      const { hooks, ...settings } = JSON.parse(call.args[call.args.indexOf('--settings') + 1]);
      return settings;
    };
    const reply = async (body) => {
      const created = await s.api('POST', '/api/threads', body);
      assert.equal(created.status, 201);
      const { thread, messages } = await settled(s, created.body.id);
      return { thread, meta: messages.at(-1).meta };
    };

    // The bot's default applies, and an account that allows it really runs fast.
    let { thread, meta } = await reply({ bot: 'brief', text: 'SAY:quick FAST_OK' });
    assert.equal(thread.fast, true);
    assert.deepEqual(settingsOf(thread.id), { fastMode: true });
    assert.deepEqual(meta.fast, { requested: true, speed: 'fast', state: 'on', reason: null });

    // Asked for but refused: recorded with the reason, not shown as fast.
    ({ thread, meta } = await reply({ bot: 'brief', text: 'SAY:quick' }));
    assert.deepEqual(meta.fast, { requested: true, speed: 'standard', state: 'off', reason: 'extra_usage_disabled' });

    // Off for this thread: explicitly off, nothing recorded.
    ({ thread, meta } = await reply({ bot: 'brief', text: 'SAY:slow FAST_OK', fast: false }));
    assert.equal(thread.fast, false);
    assert.deepEqual(settingsOf(thread.id), { fastMode: false });
    assert.equal(meta.fast, undefined);

    // Toggle per thread.
    const patched = await s.api('PATCH', `/api/threads/${thread.id}`, { fast: true });
    assert.equal(patched.body.fast, true);
    assert.equal((await s.api('PATCH', `/api/threads/${thread.id}`, { fast: 'yes' })).status, 400);
    assert.equal((await s.api('POST', '/api/threads', { bot: 'acme-lead', text: 'x', fast: 1 })).status, 400);
    assert.equal((await s.api('POST', '/api/threads', { bot: 'acme-lead', text: 'SAY:hi' })).body.fast, false, 'bots without fast default to off');

    // skills-hidden.txt rides in the same settings, read fresh on each run.
    writeFileSync(join(s.dataDir, 'skills-hidden.txt'), '# design\nadapt\n  polish  # unused\n\n');
    ({ thread } = await reply({ bot: 'brief', text: 'SAY:hidden', fast: false }));
    assert.deepEqual(settingsOf(thread.id), { fastMode: false, skillOverrides: { adapt: 'user-invocable-only', polish: 'user-invocable-only' } });
    writeFileSync(join(s.dataDir, 'skills-hidden.txt'), '# nothing hidden\n');
    ({ thread } = await reply({ bot: 'brief', text: 'SAY:none', fast: false }));
    assert.deepEqual(settingsOf(thread.id), { fastMode: false });
  } finally {
    await s.close();
  }
});
