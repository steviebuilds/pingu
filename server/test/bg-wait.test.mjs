// Background tasks (subagents, run_in_background shells) keep a run open: stdin stays open while they run, the CLI is told
// to wait for them (CLAUDE_CODE_PRINT_BG_WAIT_CEILING_MS=0), and if it stops them anyway the thread is continued once.
// The fake announces a task with BG_WAIT:<ms> (its notification turn comes <ms> later) or BG_CEILING:<ms> (it prints the
// CLI's "stopping them" line and exits 0); see test/fake-claude.mjs.
import assert from 'node:assert/strict';
import { existsSync, readFileSync, writeFileSync } from 'node:fs';
import { tmpdir } from 'node:os';
import { join } from 'node:path';
import { describe, test } from 'node:test';
import { loadConfig } from '../config.mjs';
import { bgKilledTasks } from '../runner.mjs';
import { continueText, describe as describeStall } from '../stall.mjs';
import { collectEvents, settled, startServer, waitFor } from './helpers.mjs';

async function withServer(config, fn) {
  const s = await startServer({ config: { stallWatchdog: true, stallCheckMs: 50, tasksTmpDir: tmpdir(), ...config } });
  try {
    await fn(s);
  } finally {
    await s.close();
  }
}

const calls = (s) => {
  try {
    return s.calls();
  } catch {
    return [];
  }
};
const starts = (s, threadId) => calls(s).filter((c) => c.event === 'start' && c.env.PINGU_THREAD_ID === threadId);
const ends = (s) => calls(s).filter((c) => c.event === 'end' && !c.title);
const replies = (messages) => messages.filter((m) => m.role === 'assistant').map((m) => m.text);
const lines = (s) => {
  const file = join(s.stateDir, 'pingu', 'watchdog.jsonl');
  return existsSync(file) ? readFileSync(file, 'utf8').trim().split('\n').filter(Boolean).map((l) => JSON.parse(l)) : [];
};
const kinds = (s) => lines(s).map((l) => [l.kind, l.action]);
const replied = (s, id, text) => waitFor(() => s.pingu.store.getMessages(id).some((m) => m.role === 'assistant' && m.text === text), { message: `reply ${text}` });
const reportIn = (s, parent, child) => waitFor(() => s.pingu.store.getMessages(parent).find((m) => m.meta.childThreadId === child), { message: 'the report' });
const newParent = async (s) => {
  const parent = (await s.api('POST', '/api/threads', { bot: 'brief', text: 'SAY:parent' })).body.id;
  await settled(s, parent);
  return parent;
};

describe('a run that starts background tasks stays open for them', () => {
  test('the process and stdin stay open after "WAITING"; the notification turn settles the reply, and a child reports both', async () => {
    await withServer({}, async (s) => {
      const parent = await newParent(s);
      const child = (await s.api('POST', '/api/runs', { bot: 'acme-lead', text: 'BG_WAIT:900 BG_DESC:Probe_task BG_REPLY:all_done SAY:WAITING', title: 'Bg work', source: 'bot:brief', parentThreadId: parent })).body.threadId;
      await replied(s, child, 'WAITING');
      await new Promise((r) => setTimeout(r, 300));
      assert.equal(s.pingu.runner.active.has(child), true, 'the run is still going while the task runs');
      assert.equal(s.pingu.store.getThread(child).status, 'running');
      assert.equal(ends(s).length, 1, 'only the parent process has ended: the child process is alive, stdin open');
      assert.equal(s.pingu.store.getMessages(parent).some((m) => m.meta.childThreadId === child), false, 'nothing reported yet');

      const { messages } = await settled(s, child);
      assert.deepEqual(replies(messages), ['WAITING', 'all done']);
      assert.equal(starts(s, child).length, 1, 'one process the whole time');
      const report = await reportIn(s, parent, child);
      assert.equal(report.text, 'Report from Acme Lead (Bg work):\n\nWAITING\n\nall done');
      assert.deepEqual(kinds(s), [['bg-wait', 'holding'], ['bg-wait', 'finished']]);
      assert.deepEqual(lines(s)[0].tasks, ['Probe task']);
      assert.equal(typeof lines(s)[1].minutes, 'number');
      assert.equal(lines(s)[1].threadId, child);
    });
  });

  test('a child whose notification turn says NO_REPLY or only reacts keeps its held reply: not deleted, the parent gets the report', async () => {
    await withServer({}, async (s) => {
      const parent = await newParent(s);
      for (const final of ['NO_REPLY', 'REACT:_👍']) {
        const child = (await s.api('POST', '/api/runs', { bot: 'acme-lead', text: `BG_WAIT:300 BG_REPLY:${final} SAY:Held report`, title: 'Bg work', source: 'bot:brief', parentThreadId: parent })).body.threadId;
        const report = await reportIn(s, parent, child);
        assert.equal(report.text, 'Report from Acme Lead (Bg work):\n\nHeld report', final);
        assert.equal(s.pingu.store.getThread(child)?.status, 'idle', `${final}: the thread stays`);
        assert.deepEqual(replies(s.pingu.store.getMessages(child)), ['Held report']);
      }
    });
  });

  test('a message sent while the run holds is written live and answered in the same process', async () => {
    await withServer({}, async (s) => {
      const id = (await s.api('POST', '/api/threads', { bot: 'brief', text: 'BG_WAIT:1500 SAY:WAITING' })).body.id;
      await replied(s, id, 'WAITING');
      const sent = await s.api('POST', `/api/threads/${id}/messages`, { text: 'SAY:live answer' });
      await replied(s, id, 'live answer');
      assert.equal(s.pingu.runner.active.has(id), true, 'answered while the task still runs');
      const { messages } = await settled(s, id);
      assert.deepEqual(replies(messages), ['WAITING', 'live answer', 'GOT SUBAGENT FINISHED']);
      assert.equal(starts(s, id).length, 1, 'no second process');
      assert.equal(s.pingu.store.getMessage(sent.body.id).meta.deliveredLive, true);
      assert.equal(s.pingu.store.hasPending(id), false);
    });
  });

  test('a live message sent while the run holds for a subagent is answered and streamed before the subagent ends; the notification turn then settles with the final report', async () => {
    await withServer({}, async (s) => {
      const gate = join(s.root, 'gate-builder');
      const events = await collectEvents(s.url);
      const id = (await s.api('POST', '/api/threads', { bot: 'brief', text: `HELPERS:bg~Builder~${gate} BG_REPLY:final_report SAY:started the builder` })).body.id;
      await replied(s, id, 'started the builder');
      await waitFor(() => s.pingu.runner.active.get(id)?.session?.bgWait && s.pingu.runner.active.get(id).session.bgIdle, { message: 'the hold' });
      assert.equal((await s.api('GET', `/api/threads/${id}`)).body.thread.helpers.waiting, true);

      const sent = await s.api('POST', `/api/threads/${id}/messages`, { text: 'SAY:live answer' });
      await replied(s, id, 'live answer');
      assert.equal(existsSync(gate), false, 'the subagent is still running when the answer is stored');
      const mid = (await s.api('GET', `/api/threads/${id}`)).body;
      assert.equal(mid.thread.status, 'running');
      assert.deepEqual(mid.thread.helpers.items.map((i) => i.state), ['running']);
      assert.equal(mid.thread.helpers.waiting, true, 'held again after the live turn');
      assert.equal(s.pingu.store.getMessage(sent.body.id).meta.deliveredLive, true);
      assert.equal(starts(s, id).length, 1, 'one process the whole time');
      const streamed = events.events.filter((e) => e.type === 'message.completed' && e.data.threadId === id && e.data.role === 'assistant').map((e) => e.data.text);
      assert.deepEqual(streamed, ['started the builder', 'live answer'], 'streamed to the apps before the subagent finished');

      writeFileSync(gate, '');
      const { messages } = await settled(s, id);
      assert.deepEqual(replies(messages), ['started the builder', 'live answer', 'final report']);
      assert.equal(messages.filter((m) => m.role === 'error').length, 0);
      assert.equal(starts(s, id).length, 1);
      assert.deepEqual(kinds(s), [['bg-wait', 'holding'], ['bg-wait', 'finished']]);
      await events.stop();
    });
  });

  test('a held reply shows its question block as a card while the run waits and after it ends, counted once', async () => {
    await withServer({}, async (s) => {
      const gate = join(s.root, 'gate-cards');
      const block = '```question\n{"id": "Q901", "title": "Ship the builder output?", "options": [{"text": "Yes, ship it", "recommended": true, "reason": "Tests pass."}, {"text": "No, hold it"}]}\n```';
      const id = (await s.api('POST', '/api/threads', { bot: 'brief', text: `HELPERS:bg~Builder~${gate} BG_REPLY:final_report SAY:Started the builder.\n\n${block}` })).body.id;
      const held = () => s.pingu.store.getMessages(id).find((m) => m.role === 'assistant' && m.text.includes('Started the builder.'));
      await waitFor(() => s.pingu.runner.active.get(id)?.session?.bgWait && s.pingu.runner.active.get(id).session.bgIdle, { message: 'the hold' });
      await waitFor(() => held()?.meta.questions, { message: 'cards on the held message' });
      assert.deepEqual(held().meta.questions.map((q) => q.id), ['Q901']);
      assert.equal(held().meta.body, 'Started the builder.');
      assert.equal(held().text.includes('```question'), false);
      const mid = (await s.api('GET', `/api/threads/${id}`)).body.thread;
      assert.equal(mid.status, 'running');
      assert.equal(mid.openQuestions, 1);

      writeFileSync(gate, '');
      const { messages } = await settled(s, id);
      assert.equal(replies(messages).length, 2);
      assert.equal(replies(messages)[1], 'final report');
      assert.match(replies(messages)[0], /\*\*Q901 · Ship the builder output\?\*\*/);
      assert.equal(messages.find((m) => m.text.includes('Q901 ·')).meta.questions[0].state, 'open');
      const end = (await s.api('GET', `/api/threads/${id}`)).body.thread;
      assert.equal(end.openQuestions, 1);
      assert.equal(end.needsYou, true, 'the held card flags the thread at the settle');
    });
  });

  test('a held card answered during the hold stays answered when the held result settles the run', async () => {
    await withServer({ liveIdleMs: 800 }, async (s) => {
      const block = '```question\n{"id": "Q902", "title": "Ship it?", "options": [{"text": "Yes, ship it"}, {"text": "No, hold it"}]}\n```';
      const id = (await s.api('POST', '/api/runs', { bot: 'brief', text: `BG_WAIT:1500 BG_QUIET SAY:Started.\n\n${block}`, source: 'schedule' })).body.threadId;
      await waitFor(() => s.pingu.runner.active.get(id)?.session?.bgIdle && s.pingu.store.getMessages(id).some((m) => m.meta.questions), { message: 'the held card' });
      const answered = await s.api('POST', `/api/threads/${id}/questions/Q902/answer`, { option: 0 });
      assert.equal(answered.status, 201);
      await waitFor(() => !s.pingu.runner.active.has(id) && s.pingu.store.getThread(id).status === 'idle', { message: 'the run and the queued answer settled' });
      const card = s.pingu.store.getMessages(id).find((m) => m.meta.questions)?.meta.questions[0];
      assert.equal(card.state, 'answered');
      assert.equal(s.pingu.store.getThread(id).openQuestions, 0);
    });
  });

  test('a held card with a final NO_REPLY keeps a routine thread, flags it and pushes the card title', async () => {
    await withServer({}, async (s) => {
      const ended = [];
      s.pingu.bus.on('run.ended', (e) => ended.push(e));
      const block = '```question\n{"id": "Q903", "title": "Ship the builder output?", "options": [{"text": "Yes, ship it"}, {"text": "No, hold it"}]}\n```';
      const id = (await s.api('POST', '/api/runs', { bot: 'brief', text: `BG_WAIT:600 BG_REPLY:NO_REPLY SAY:Started.\n\n${block}`, source: 'schedule' })).body.threadId;
      await waitFor(() => ended.find((e) => e.threadId === id), { message: 'the run ended' });
      const thread = s.pingu.store.getThread(id);
      assert.ok(thread, 'the thread survives');
      assert.equal(thread.needsYou, true);
      assert.equal(thread.openQuestions, 1);
      const outcome = ended.find((e) => e.threadId === id).outcome;
      assert.equal(outcome.noReply, false);
      assert.equal(outcome.reply, 'Ship the builder output?');
      assert.equal(s.pingu.store.getMessages(id).filter((m) => m.meta.questions).length, 1);
    });
  });

  test('a --wait caller gets the notification turn\'s reply', async () => {
    await withServer({}, async (s) => {
      const out = await s.api('POST', '/api/runs', { bot: 'brief', text: 'BG_WAIT:300 BG_REPLY:the_real_answer SAY:WAITING', source: 'schedule', wait: true });
      assert.equal(out.body.ok, true);
      assert.equal(out.body.reply, 'the real answer');
    });
  });

  test('a run with no background tasks writes nothing to the watchdog log', async () => {
    await withServer({}, async (s) => {
      const id = (await s.api('POST', '/api/threads', { bot: 'brief', text: 'SAY:plain' })).body.id;
      const { messages } = await settled(s, id);
      assert.deepEqual(replies(messages), ['plain']);
      assert.equal(existsSync(join(s.stateDir, 'pingu', 'watchdog.jsonl')), false);
    });
  });

  test('tasks that end without a notification turn: stdin closes after liveIdleMs and the held reply settles', async () => {
    await withServer({ liveIdleMs: 400 }, async (s) => {
      const began = Date.now();
      const out = await s.api('POST', '/api/runs', { bot: 'brief', text: 'BG_WAIT:100 BG_QUIET SAY:WAITING', source: 'schedule', wait: true });
      assert.equal(out.body.ok, true);
      assert.equal(out.body.reply, 'WAITING', 'the held reply is the answer, not lost');
      assert.ok(Date.now() - began >= 450, 'it waited for the notification turn first');
      const { messages } = await settled(s, out.body.threadId);
      assert.deepEqual(replies(messages), ['WAITING']);
      assert.deepEqual(kinds(s), [['bg-wait', 'holding'], ['bg-wait', 'released-idle']]);
      assert.equal(messages.filter((m) => m.role === 'error').length, 0);
      assert.equal(ends(s).length, 1, 'the process exited once stdin closed');
    });
  });
});

describe('shell tasks do not hold a run', () => {
  test('a run whose only background task is a shell releases at once: no hold, no watchdog line, the 600000 ceiling in its env', async () => {
    await withServer({}, async (s) => {
      const started = Date.now();
      const out = await s.api('POST', '/api/runs', { bot: 'brief', text: 'BGTASK SAY:started the dev server', source: 'schedule', wait: true });
      assert.equal(out.body.reply, 'started the dev server');
      assert.ok(Date.now() - started < 5000);
      const { messages } = await settled(s, out.body.threadId);
      assert.deepEqual(replies(messages), ['started the dev server']);
      assert.equal(existsSync(join(s.stateDir, 'pingu', 'watchdog.jsonl')), false);
      assert.equal(starts(s, out.body.threadId)[0].env.CLAUDE_CODE_PRINT_BG_WAIT_CEILING_MS, '600000');
      assert.equal(starts(s, out.body.threadId).length, 1);
    });
  });

  test('the CLI stopping a shell at the end of its wait is not a bg-killed event', async () => {
    await withServer({}, async (s) => {
      const out = await s.api('POST', '/api/runs', { bot: 'brief', text: 'BG_CEILING:200 BG_TYPE:local_bash BG_DESC:memwatch SAY:started memwatch', source: 'schedule', wait: true });
      assert.equal(out.body.reply, 'started memwatch');
      assert.equal(existsSync(join(s.stateDir, 'pingu', 'watchdog.jsonl')), false);
    });
  });
});

describe('the CLI stopped the background tasks anyway', () => {
  const taskText = (continuation) => /^Your background tasks died when your run ended: Probe task\. Relaunch them in the background \(run_in_background: true\) from the worktree state, then end the turn or do other work: the completion notification wakes you\. Check what was already done before repeating anything with side effects\.$/.test(continuation);

  test('live: continued once with the task descriptions; the second time it gives up and reports to the parent', async () => {
    await withServer({}, async (s) => {
      const parent = await newParent(s);
      const child = (await s.api('POST', '/api/runs', { bot: 'acme-lead', text: 'BG_CEILING:300 BG_CEILING_ALWAYS BG_DESC:Probe_task SAY:WAITING', title: 'Bg work', source: 'bot:brief', parentThreadId: parent })).body.threadId;
      const report = await reportIn(s, parent, child);
      const { messages, thread } = await settled(s, child);
      const continuation = messages.filter((m) => m.role === 'user' && m.meta.stallContinue);
      assert.equal(continuation.length, 1, 'continued once');
      assert.ok(taskText(continuation[0].text), continuation[0].text);
      assert.equal(starts(s, child).length, 2, 'the continuation is a second process on the same session');
      assert.equal(starts(s, child)[1].args.includes('--resume'), true);
      assert.deepEqual(kinds(s).filter(([kind]) => kind === 'bg-killed'), [['bg-killed', 'continued'], ['bg-killed', 'gave-up']]);
      assert.equal(lines(s).find((l) => l.action === 'continued').tasks[0], 'Probe task');
      assert.equal(thread.status, 'failed');
      const errors = messages.filter((m) => m.role === 'error');
      assert.equal(errors.length, 1);
      assert.match(errors[0].text, /^Stopped by the watchdog: ended while its background tasks were still running, and the CLI stopped them again after one automatic continuation/);
      assert.match(report.text, /Stopped by the watchdog/);
      assert.match(report.text, /Earlier in this run it replied:/);
      assert.equal(s.pingu.store.getMessages(parent).filter((m) => m.meta.childThreadId === child).length, 1, 'reported once');
    });
  });

  test('the "WAITING" reply is not settled as the answer, and a --wait caller follows the continuation', async () => {
    await withServer({}, async (s) => {
      const out = await s.api('POST', '/api/runs', { bot: 'brief', text: 'BG_CEILING:200 BG_DESC:Probe_task SAY:WAITING', source: 'schedule', wait: true });
      assert.equal(out.body.ok, true);
      assert.equal(out.body.reply, 'Hello world', "the continuation's reply (it does not hit the ceiling again)");
      const { messages, thread } = await settled(s, out.body.threadId);
      assert.equal(thread.status, 'idle');
      assert.equal(messages.filter((m) => m.role === 'error').length, 0);
      assert.deepEqual(kinds(s), [['bg-wait', 'holding'], ['bg-killed', 'continued']]);
    });
  });

  test('text mode (no live input): the stderr line alone triggers it, tasks named from the line', async () => {
    await withServer({ liveInput: false }, async (s) => {
      const out = await s.api('POST', '/api/runs', { bot: 'brief', text: 'BG_CEILING:200 BG_DESC:Probe_task SAY:WAITING', source: 'schedule', wait: true });
      assert.equal(out.body.reply, 'Hello world');
      const { messages } = await settled(s, out.body.threadId);
      const continuation = messages.find((m) => m.role === 'user' && m.meta.stallContinue);
      assert.ok(taskText(continuation.text), continuation.text);
      assert.deepEqual(kinds(s), [['bg-killed', 'continued']]);
    });
  });

  test('with the watchdog off the CLI stopping its tasks changes nothing (the reply settles as before)', async () => {
    await withServer({ stallWatchdog: false }, async (s) => {
      const out = await s.api('POST', '/api/runs', { bot: 'brief', text: 'BG_CEILING:200 SAY:WAITING', source: 'schedule', wait: true });
      assert.equal(out.body.reply, 'WAITING');
      assert.equal(kinds(s).some(([kind]) => kind === 'bg-killed'), false);
    });
  });

  test('helpers: the stderr line, the description, the continuation text', () => {
    const line = 'Background tasks still running 20s after the last turn (subagent "Run sleep probe three times"); stopping them. Set CLAUDE_CODE_PRINT_BG_WAIT_CEILING_MS=0 to wait indefinitely.';
    assert.deepEqual(bgKilledTasks(line), ['Run sleep probe three times']);
    assert.deepEqual(bgKilledTasks('nothing relevant'), []);
    assert.deepEqual(bgKilledTasks('Background tasks still running 9s after the last turn (shell "memwatch.sh"); stopping them.'), [], 'shells are not subagents');
    assert.deepEqual(bgKilledTasks('Background tasks still running 9s after the last turn (shell "dev server", subagent "A", subagent "B"); stopping them.'), ['A', 'B']);
    assert.equal(describeStall('bg-killed').short, 'its background tasks were stopped when the run ended');
    assert.match(continueText({ ...describeStall('bg-killed'), lastActivity: 'x', kind: 'bg-killed', tasks: ['A', 'B'] }), /^Your background tasks died when your run ended: A; B\. Relaunch them in the background \(run_in_background: true\)/);
    assert.match(continueText({ ...describeStall('silent', { minutes: 3 }), lastActivity: 'x', kind: 'silent' }), /^Your last run made no progress for 3 minutes\./);
  });
});

describe('a run holding for subagents: edges', () => {
  test('a message the CLI never reads during a hold is requeued after liveIdleMs and runs in a fresh process', async () => {
    await withServer({ liveIdleMs: 300 }, async (s) => {
      const id = (await s.api('POST', '/api/threads', { bot: 'brief', text: 'BG_WAIT:60000 SAY:WAITING' })).body.id;
      await replied(s, id, 'WAITING');
      await s.api('POST', `/api/threads/${id}/messages`, { text: 'IGNORE_ME SAY:late one' });
      await replied(s, id, 'late one');
      await settled(s, id);
      assert.equal(starts(s, id).length, 2, 'the unread message got a fresh process');
      assert.equal(s.pingu.store.hasPending(id), false);
    });
  });

  test('a failed turn while a subagent runs kills the process and continues with the bg-killed text', async () => {
    await withServer({}, async (s) => {
      const out = await s.api('POST', '/api/runs', { bot: 'brief', text: 'BG_WAIT:60000 BG_DESC:Probe_task CRASH', source: 'schedule', wait: true });
      assert.equal(out.body.ok, true);
      assert.equal(out.body.reply, 'Hello world');
      const { messages } = await settled(s, out.body.threadId);
      assert.match(messages.find((m) => m.meta.stallContinue).text, /^Your background tasks died when your run ended: Probe task\./);
      assert.equal(messages.filter((m) => m.role === 'error').length, 0);
      assert.deepEqual(kinds(s), [['bg-killed', 'continued']]);
    });
  });

  test('a live turn during a hold that is silent longer than liveIdleMs is not killed when another message is written mid-turn', async () => {
    await withServer({ liveIdleMs: 300 }, async (s) => {
      const id = (await s.api('POST', '/api/threads', { bot: 'brief', text: 'BG_WAIT:60000 SAY:WAITING' })).body.id;
      await replied(s, id, 'WAITING');
      await s.api('POST', `/api/threads/${id}/messages`, { text: 'SLEEP:1500 SAY:first live' });
      await new Promise((r) => setTimeout(r, 200));
      await s.api('POST', `/api/threads/${id}/messages`, { text: 'SAY:second live' });
      await replied(s, id, 'second live');
      await new Promise((r) => setTimeout(r, 600)); // (past liveIdleMs: a late kill would show now)
      const messages = s.pingu.store.getMessages(id);
      assert.deepEqual(replies(messages), ['WAITING', 'first live', 'second live']);
      assert.equal(starts(s, id).length, 1, 'the process was not killed');
      assert.equal(messages.filter((m) => m.meta.stallContinue).length, 0);
      assert.deepEqual(kinds(s).filter(([k]) => k !== 'bg-wait'), []);
    });
  });

  test('a subagent speaking during a hold does not disarm the unread-input watchdog', async () => {
    await withServer({ liveIdleMs: 300 }, async (s) => {
      const id = (await s.api('POST', '/api/threads', { bot: 'brief', text: 'BG_WAIT:60000 BG_SUBAGENT_CHATTER SAY:WAITING' })).body.id;
      await replied(s, id, 'WAITING');
      await s.api('POST', `/api/threads/${id}/messages`, { text: 'IGNORE_ME SAY:late one' });
      await replied(s, id, 'late one');
      await settled(s, id);
      assert.equal(starts(s, id).length >= 2, true, 'the unread message was requeued into a fresh process');
      assert.equal(s.pingu.store.hasPending(id), false);
    });
  });

  test('the unread-input watchdog killing a run with subagents continues it with the bg-killed text', async () => {
    await withServer({ liveIdleMs: 300 }, async (s) => {
      const id = (await s.api('POST', '/api/threads', { bot: 'brief', text: 'BG_WAIT:60000 BG_DESC:Probe_task SAY:WAITING' })).body.id;
      await replied(s, id, 'WAITING');
      await s.api('POST', `/api/threads/${id}/messages`, { text: 'IGNORE_ME SAY:late one' });
      const { messages } = await settled(s, id);
      assert.match(messages.find((m) => m.meta.stallContinue).text, /^Your background tasks died when your run ended: Probe task\./);
      assert.equal(replies(messages).includes('late one'), true);
      assert.deepEqual(kinds(s).filter(([k]) => k === 'bg-killed'), [['bg-killed', 'continued']]);
    });
  });

  test('a failed turn with input unread during a hold kills the run and continues it with the bg-killed text', async () => {
    await withServer({}, async (s) => {
      const id = (await s.api('POST', '/api/threads', { bot: 'brief', text: 'BG_WAIT:60000 BG_DESC:Probe_task SAY:WAITING' })).body.id;
      await replied(s, id, 'WAITING');
      await s.api('POST', `/api/threads/${id}/messages`, { text: 'SLEEP:300 CRASH' });
      await s.api('POST', `/api/threads/${id}/messages`, { text: 'SAY:second live' });
      const { messages } = await settled(s, id);
      assert.match(messages.find((m) => m.meta.stallContinue).text, /^Your background tasks died when your run ended: Probe task\./);
      assert.equal(replies(messages).includes('second live'), true, 'the unread message still runs');
      assert.deepEqual(kinds(s).filter(([k]) => k === 'bg-killed'), [['bg-killed', 'continued']]);
      assert.equal(kinds(s).some(([, a]) => a === 'finished'), false, 'the hold is not logged as finished');
    });
  });

  test('tasks gone mid-hold with more input unread settle the held reply once and log finished once', async () => {
    await withServer({}, async (s) => {
      const id = (await s.api('POST', '/api/threads', { bot: 'brief', text: 'BG_WAIT:60000 SAY:WAITING' })).body.id;
      await replied(s, id, 'WAITING');
      await s.api('POST', `/api/threads/${id}/messages`, { text: 'SLEEP:300 BGDONE SAY:first live' });
      await s.api('POST', `/api/threads/${id}/messages`, { text: 'SAY:second live' });
      const { messages } = await settled(s, id);
      assert.deepEqual(replies(messages), ['WAITING', 'first live', 'second live']);
      assert.equal(starts(s, id).length, 1);
      assert.deepEqual(kinds(s), [['bg-wait', 'holding'], ['bg-wait', 'finished']]);
    });
  });

  test('events that are not a turn do not keep the idle guard from releasing the run', async () => {
    await withServer({ liveIdleMs: 400 }, async (s) => {
      const out = await s.api('POST', '/api/runs', { bot: 'brief', text: 'BG_WAIT:100 BG_QUIET BG_NOISE SAY:WAITING', source: 'schedule', wait: true });
      assert.equal(out.body.reply, 'WAITING');
      assert.deepEqual(kinds(s), [['bg-wait', 'holding'], ['bg-wait', 'released-idle']]);
    });
  });
});

describe('the CLI is told to wait for background tasks', () => {
  const ceilingOf = (s, id) => starts(s, id)[0].env.CLAUDE_CODE_PRINT_BG_WAIT_CEILING_MS;

  test('CLAUDE_CODE_PRINT_BG_WAIT_CEILING_MS is 600000 (the CLI\'s own 10 minutes, set explicitly) by default, live and in text mode', async () => {
    for (const liveInput of [true, false]) {
      await withServer({ liveInput }, async (s) => {
        const id = (await s.api('POST', '/api/threads', { bot: 'brief', text: 'SAY:hi' })).body.id;
        await settled(s, id);
        assert.equal(ceilingOf(s, id), '600000');
      });
    }
  });

  test('config bgWaitCeilingMs is passed through, and PINGU_BG_WAIT_CEILING_MS sets it', async () => {
    await withServer({ bgWaitCeilingMs: 120_000 }, async (s) => {
      const id = (await s.api('POST', '/api/threads', { bot: 'brief', text: 'SAY:hi' })).body.id;
      await settled(s, id);
      assert.equal(ceilingOf(s, id), '120000');
    });
    const base = { PINGU_DATA_DIR: tmpdir() };
    assert.equal(loadConfig({ ...base }).bgWaitCeilingMs, 600_000);
    assert.equal(loadConfig({ ...base, PINGU_BG_WAIT_CEILING_MS: '90000' }).bgWaitCeilingMs, 90_000);
    assert.equal(loadConfig({ ...base, PINGU_BG_WAIT_CEILING_MS: '0' }).bgWaitCeilingMs, 0);
    assert.equal(loadConfig({ ...base, PINGU_BG_WAIT_CEILING_MS: 'soon' }).bgWaitCeilingMs, 600_000);
    assert.equal(loadConfig({ ...base, PINGU_BG_WAIT_CEILING_MS: '-5' }).bgWaitCeilingMs, 600_000);
  });
});

describe('Pingu bounds a holding run', () => {
  test('the run timeout still kills it and continues the thread once', async () => {
    await withServer({ runTimeoutMs: 1200, stallMs: 60_000, stallBgMs: 60_000 }, async (s) => {
      const out = await s.api('POST', '/api/runs', { bot: 'brief', text: 'BG_WAIT:60000 SAY:WAITING', source: 'schedule', wait: true });
      assert.equal(out.body.reply, 'Hello world', "the continuation's reply");
      const { messages } = await settled(s, out.body.threadId);
      assert.match(messages.find((m) => m.meta.stallContinue).text, /hit the 1 second time limit/);
      assert.deepEqual(kinds(s), [['bg-wait', 'holding'], ['timeout', 'continued']]);
    });
  });

  test('the stall watchdog uses the background limit while it holds, not the ordinary one', async () => {
    await withServer({ stallMs: 300, stallBgMs: 1500, waitLoopMs: 60_000 }, async (s) => {
      const began = Date.now();
      const out = await s.api('POST', '/api/runs', { bot: 'brief', text: 'BG_WAIT:60000 SAY:WAITING', source: 'schedule', wait: true });
      assert.ok(Date.now() - began >= 1400, 'not stopped at the 300 ms limit');
      assert.equal(out.body.reply, 'Hello world');
      assert.deepEqual(kinds(s), [['bg-wait', 'holding'], ['silent', 'continued']]);
    });
  });
});
