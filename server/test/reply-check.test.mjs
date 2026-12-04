import assert from 'node:assert/strict';
import { spawnSync } from 'node:child_process';
import { mkdtempSync, readFileSync, rmSync } from 'node:fs';
import { tmpdir } from 'node:os';
import { join } from 'node:path';
import { after, before, describe, test } from 'node:test';
import { fileURLToPath } from 'node:url';
import { StreamTranslator } from '../claude.mjs';
import { checkReply, feedbackFor, rulesInFeedback } from '../reply-check.mjs';
import { settled, startServer } from './helpers.mjs';

const HOOK = fileURLToPath(new URL('../../bin/pingu-reply-check', import.meta.url));
const CTX = { city: 'Lisbon', tz: 'Europe/Lisbon', ownerName: 'Sam', topLevel: true };
const rules = (text, ctx = CTX) => checkReply(text, ctx).map((p) => p.rule);
const question = (id, extra = {}) => `\`\`\`question\n${JSON.stringify({ id, title: 'Ship it today?', options: [{ text: 'Yes, ship it' }, { text: 'No, hold it' }], ...extra })}\n\`\`\``;

describe('no-reply-mixed', () => {
  test('flags NO_REPLY with other text, bold and padded NO_REPLY included', () => {
    assert.deepEqual(rules('Nothing needs you.\nNO_REPLY'), ['no-reply-mixed']);
    assert.deepEqual(rules('  **NO_REPLY**  \nNothing new.'), ['no-reply-mixed']);
    assert.match(checkReply('Done.\nNO_REPLY', CTX)[0].message, /shown to Sam/);
  });

  test('a bare NO_REPLY, a REACT line, NEEDS_OWNER and prose mentions are fine', () => {
    assert.deepEqual(rules('NO_REPLY'), []);
    assert.deepEqual(rules('  **NO_REPLY**\n'), []);
    assert.deepEqual(rules('REACT: 👍\nNO_REPLY'), []);
    assert.deepEqual(rules('NO_REPLY\nNEEDS_OWNER'), []);
    assert.deepEqual(rules("A bare reply isn't NO_REPLY, so it shows."), []);
    assert.deepEqual(rules('NO_REPLY still deletes a routine thread.'), []);
    assert.deepEqual(rules('Quoting the rule:\n```\nNO_REPLY\n```'), []);
    assert.deepEqual(rules('Use `NO_REPLY` when idle.'), []);
  });
});

describe('utc-time', () => {
  test('flags clock times written in UTC, GMT or with a Z suffix', () => {
    for (const line of [
      'The build passed at 01:19Z',
      'The 11:02Z commit landed after the hook went on at 10:51Z',
      'Replay of 2 Dec 13:00–14:10 UTC on live data',
      'Same 07:20 UTC window',
      'deployed at 11:21 UTC',
      'logged 9:05 GMT',
    ]) assert.deepEqual(rules(line), ['utc-time'], line);
  });

  test('names the lines it found and suggests the city', () => {
    const [problem] = checkReply('Fine line.\ndeployed at 11:21 UTC', CTX);
    assert.match(problem.message, /Sam go in Lisbon time \(Europe\/Lisbon\)/);
    assert.match(problem.message, /"deployed at 11:21 UTC"/);
    assert.doesNotMatch(problem.message, /Fine line/);
    assert.match(problem.message, /21:38 Lisbon/);
  });

  test('quotes at most three lines, clipped', () => {
    const lines = Array.from({ length: 5 }, (_, i) => `step ${i} ran at 0${i}:10 UTC ${'x'.repeat(120)}`).join('\n');
    const [problem] = checkReply(lines, CTX);
    assert.equal(problem.message.match(/"step /g).length, 3);
    assert.ok(problem.message.includes('…"'));
  });

  test('leaves lines that also carry the city, clock-less mentions and code alone', () => {
    for (const text of [
      'from 00:00 UTC on 30 Nov (07:00 Lisbon)',
      'since 09:00 UTC, 16:00 Lisbon',
      'since 09:00 UTC, 16:00 lisbon',
      'midnight UTC',
      'times in UTC',
      'The cron is `0 11 * * * 11:21 UTC` today',
      'Run:\n```\ndate -u  # 11:21 UTC\n```',
      '~~~\n01:19Z\n~~~',
      'It lasted 11:21 minutes',
      'Set to 07:00 UTC+7',
      'ISO stamp 2026-12-04T11:02:00Z in the log',
    ]) assert.deepEqual(rules(text), [], text);
  });
});

describe('question blocks and ids', () => {
  test('a valid block with a real id passes', () => {
    assert.deepEqual(rules(`Ready.\n\n${question('Q12')}`), []);
  });

  test('flags bad JSON, a missing id or title, too few options, an unclosed fence and a repeated id', () => {
    const bad = {
      json: '```question\n{not json}\n```',
      id: `\`\`\`question\n${JSON.stringify({ title: 'T', options: ['a', 'b'] })}\n\`\`\``,
      title: `\`\`\`question\n${JSON.stringify({ id: 'Q1', options: ['a', 'b'] })}\n\`\`\``,
      options: `\`\`\`question\n${JSON.stringify({ id: 'Q1', title: 'T', options: ['only one'] })}\n\`\`\``,
      fence: '```question\n{"id":"Q1","title":"T","options":["a","b"]}',
    };
    for (const [name, text] of Object.entries(bad)) {
      const found = checkReply(text, CTX);
      assert.deepEqual(found.map((p) => p.rule), ['question-block'], name);
    }
    assert.match(checkReply(bad.options, CTX)[0].message, /needs at least 2 options/);
    assert.match(checkReply(bad.fence, CTX)[0].message, /never closed/);
    const twice = checkReply(`${question('Q5')}\n\n${question('Q5')}`, CTX);
    assert.deepEqual(twice.map((p) => p.rule), ['question-block']);
    assert.match(twice[0].message, /Q5 appears twice/);
  });

  test('a question fence quoted inside another code block is not checked', () => {
    assert.deepEqual(rules('Example:\n````\n```question\n{broken\n```\n````'), []);
  });

  test('a markdown question table is flagged outside code only', () => {
    assert.deepEqual(rules('| # | Question | My recommendation |\n|---|---|---|\n| Q1 | Ship? | Yes |'), ['question-table']);
    assert.deepEqual(rules('```\n| # | Question |\n```'), []);
  });

  test('a provisional id is flagged where the thread reaches the owner, never in a child thread', () => {
    const text = question('Q?1');
    assert.deepEqual(rules(text), ['question-id']);
    assert.match(checkReply(text, CTX)[0].message, /next-q/);
    assert.deepEqual(rules(text, { ...CTX, topLevel: false }), []);
    assert.deepEqual(rules(question('Q40'), { ...CTX, topLevel: false }), []);
  });

  test('problems add up', () => {
    assert.deepEqual(rules('Done at 11:21 UTC.\nNO_REPLY'), ['no-reply-mixed', 'utc-time']);
  });
});

describe('feedback text', () => {
  test('lists each problem and the rule names, and the rules can be read back', () => {
    const text = feedbackFor(checkReply('Done at 11:21 UTC.\nNO_REPLY', CTX));
    assert.match(text, /^reply-check: /);
    assert.match(text, /\n- your reply has a NO_REPLY line/);
    assert.match(text, /the check only runs once\.$/);
    assert.deepEqual(rulesInFeedback(text), ['no-reply-mixed', 'utc-time']);
    assert.deepEqual(rulesInFeedback('something else'), []);
  });
});

describe('bin/pingu-reply-check', () => {
  const run = (input, env = {}) =>
    spawnSync(process.execPath, [HOOK], {
      input: typeof input === 'string' ? input : JSON.stringify(input),
      encoding: 'utf8',
      env: { PATH: process.env.PATH, PINGU_REPLY_CONTEXT: JSON.stringify(CTX), ...env },
    });
  const mixed = { hook_event_name: 'Stop', stop_hook_active: false, last_assistant_message: 'Nothing needs you.\nNO_REPLY' };

  test('blocks a mixed NO_REPLY reply with the reason, and logs it', () => {
    const state = mkdtempSync(join(tmpdir(), 'reply-check-'));
    try {
      const res = run(mixed, { PINGU_STATE_DIR: state, PINGU_BOT: 'brief', PINGU_THREAD_ID: 't1' });
      assert.equal(res.status, 0);
      const out = JSON.parse(res.stdout);
      assert.equal(out.decision, 'block');
      assert.match(out.reason, /^reply-check: /);
      assert.match(out.reason, /- your reply has a NO_REPLY line and other text/);
      assert.match(out.reason, /Send the whole reply again with these fixed\. If a flag is wrong, send it again unchanged: the check only runs once\.$/);
      const logged = readFileSync(join(state, 'reply-check.jsonl'), 'utf8').trim().split('\n').map((l) => JSON.parse(l));
      assert.equal(logged.length, 1);
      assert.deepEqual([logged[0].bot, logged[0].thread, logged[0].rules], ['brief', 't1', ['no-reply-mixed']]);
      assert.ok(logged[0].ts);
    } finally {
      rmSync(state, { recursive: true, force: true });
    }
  });

  test('says nothing on the second pass, when switched off, with a clean or missing reply', () => {
    for (const [input, env] of [
      [{ ...mixed, stop_hook_active: true }, {}],
      [mixed, { PINGU_REPLY_CHECK: '0' }],
      [{ ...mixed, last_assistant_message: 'NO_REPLY' }, {}],
      [{ stop_hook_active: false }, {}],
    ]) {
      const res = run(input, env);
      assert.deepEqual([res.status, res.stdout], [0, '']);
    }
  });

  test('fails open: garbage stdin, empty stdin and a broken context exit 0 silently', () => {
    for (const res of [run('not json at all'), run(''), run('null'), run(mixed, { PINGU_REPLY_CONTEXT: '{broken' })]) assert.equal(res.status, 0);
    assert.equal(run('not json at all').stdout, '');
    assert.equal(run('').stdout, '');
    assert.equal(run('null').stdout, '');
    assert.equal(JSON.parse(run(mixed, { PINGU_REPLY_CONTEXT: '{broken' }).stdout).decision, 'block');
  });
});

describe('StreamTranslator and a rejected reply', () => {
  const feedback = (text) => ({ type: 'user', message: { role: 'user', content: [{ type: 'text', text }] }, parent_tool_use_id: null, uuid: 'u1', isSynthetic: true });
  const assistant = (text) => ({ type: 'assistant', message: { model: 'm', role: 'assistant', content: [{ type: 'text', text }] }, parent_tool_use_id: null });
  const make = () => {
    const seen = [];
    let n = 0;
    const stream = new StreamTranslator({
      cwd: '/',
      onTextStart: () => `m${++n}`,
      onTextDelta() {},
      onTextComplete() {},
      onActivity() {},
      onReplyRejected: (id, text) => seen.push([id, text]),
    });
    return { stream, seen };
  };

  test('calls onReplyRejected with the last reply id and forgets it', () => {
    const { stream, seen } = make();
    stream.handle(assistant('Nothing needs you.\nNO_REPLY'));
    stream.handle(feedback('Stop hook feedback:\nreply-check: fix it'));
    assert.deepEqual(seen, [['m1', 'Stop hook feedback:\nreply-check: fix it']]);
    assert.equal(stream.last, null);
    stream.handle(assistant('NO_REPLY'));
    assert.equal(stream.last.id, 'm2');
  });

  test('ignores replays, subagent events and other hook feedback', () => {
    const { stream, seen } = make();
    stream.handle(assistant('Hello'));
    stream.handle({ ...feedback('Stop hook feedback:\nreply-check: fix it'), isReplay: true });
    stream.handle({ ...feedback('Stop hook feedback:\nreply-check: fix it'), parent_tool_use_id: 't1' });
    stream.handle(feedback('Stop hook feedback:\nsome other hook says no'));
    stream.handle(feedback('Hello there, reply-check: is a word'));
    assert.deepEqual(seen, []);
    assert.equal(stream.last.id, 'm1');
  });
});

describe('runner wiring', () => {
  let s;
  before(async () => {
    s = await startServer();
  });
  after(() => s.close());

  const startOf = (server, threadId) => server.calls().find((c) => c.event === 'start' && c.env.PINGU_THREAD_ID === threadId);
  const settingsOf = (call) => JSON.parse(call.args[call.args.indexOf('--settings') + 1]);

  test('a run gets the Stop hook and its context; a read-only run and a switched-off server do not', async () => {
    const run = await s.api('POST', '/api/runs', { bot: 'brief', text: 'SAY:hi', source: 'heartbeat' });
    await settled(s, run.body.threadId);
    const call = startOf(s, run.body.threadId);
    const hook = settingsOf(call).hooks.Stop[0].hooks[0];
    assert.equal(hook.type, 'command');
    assert.equal(hook.timeout, 10);
    assert.equal(hook.command, `'${join(s.engineDir, 'bin', 'pingu-reply-check')}'`);
    assert.deepEqual(JSON.parse(call.env.PINGU_REPLY_CONTEXT), { city: 'Lisbon', tz: 'Europe/Lisbon', ownerName: 'Alex', topLevel: true });
    assert.equal(call.env.PINGU_STATE_DIR, s.stateDir);

    const readOnly = await s.api('POST', '/api/runs', { bot: 'brief', text: 'SAY:hi', source: 'schedule', readOnly: true });
    await settled(s, readOnly.body.threadId);
    const ro = startOf(s, readOnly.body.threadId);
    assert.equal(settingsOf(ro).hooks, undefined);
    assert.equal(ro.env.PINGU_REPLY_CONTEXT, undefined);

    s.config.replyCheck = false;
    try {
      const plain = await s.api('POST', '/api/runs', { bot: 'brief', text: 'SAY:hi', source: 'heartbeat' });
      await settled(s, plain.body.threadId);
      const call = startOf(s, plain.body.threadId);
      assert.equal(settingsOf(call).hooks, undefined);
      assert.equal(call.env.PINGU_REPLY_CONTEXT, undefined);
    } finally {
      s.config.replyCheck = true;
    }
  });

  test('a rejected reply is removed, the activity line says why, and only the fixed reply stays', async () => {
    const run = await s.api('POST', '/api/runs', { bot: 'brief', text: 'SAY:Nothing_new.\nNO_REPLY END_SAY HOOK_FIX:All_fine', source: 'heartbeat' });
    const { messages } = await settled(s, run.body.threadId);
    const shown = messages.filter((m) => m.role === 'assistant').map((m) => m.text);
    assert.deepEqual(shown, ['All fine']);
    const lines = messages.filter((m) => m.role === 'activity').map((m) => m.text);
    assert.ok(lines.includes('Reply check: asked the bot to fix no-reply-mixed, utc-time'), lines.join('|'));
  });
});
