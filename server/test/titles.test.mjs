import assert from 'node:assert/strict';
import { writeFileSync } from 'node:fs';
import { join } from 'node:path';
import { test } from 'node:test';
import { sanitiseTitle } from '../titles.mjs';
import { collectEvents, settled, startServer, waitFor } from './helpers.mjs';

// The fake claude only creates its log on the first call.
const calls = (s) => {
  try {
    return s.calls();
  } catch {
    return [];
  }
};
const titleCalls = (s) => calls(s).filter((c) => c.event === 'start' && c.args.includes('--no-session-persistence'));
const runCalls = (s) => calls(s).filter((c) => c.event === 'start' && !c.args.includes('--no-session-persistence'));
const titlesDone = (s) => waitFor(() => s.pingu.titler.inflight.size === 0, { message: 'title calls to finish' });
const create = async (s, body) => {
  const res = await s.api('POST', '/api/threads', { bot: 'brief', ...body });
  assert.equal(res.status, 201);
  return res.body;
};
const titleOf = async (s, id) => (await s.api('GET', `/api/threads/${id}`)).body.thread.title;
const withServer = (config, fn) => async () => {
  const s = await startServer({ config: { generateTitles: true, ...config } });
  try {
    await fn(s);
  } finally {
    await s.close();
  }
};

test('titles: the generated title replaces the fallback and thread.updated says so', withServer({}, async (s) => {
  const feed = await collectEvents(s.url);
  const thread = await create(s, { text: 'Please look at why signup fails SAY:done' });
  assert.equal(thread.title, 'Please look at why signup fails SAY:done', 'the first-line fallback is there straight away');
  await titlesDone(s);
  await settled(s, thread.id);
  assert.equal(await titleOf(s, thread.id), 'Fixing the signup bug');
  await waitFor(() => feed.events.some((e) => e.type === 'thread.updated' && e.data.title === 'Fixing the signup bug'), { message: 'thread.updated with the title' });
  await feed.stop();

  // The call: a throwaway, tool-less session on the same accounts, subscription login only.
  const [call] = titleCalls(s);
  const arg = (flag) => call.args[call.args.indexOf(flag) + 1];
  assert.equal(titleCalls(s).length, 1);
  assert.equal(call.clock, null, 'no clock in a title prompt');
  assert.match(runCalls(s)[0].clock, /^Clock: /);
  assert.equal(arg('--model'), 'claude-haiku-5-5');
  assert.equal(arg('--effort'), 'low');
  assert.equal(arg('--output-format'), 'json');
  assert.equal(arg('--tools'), '');
  assert.ok(call.args.includes('-p') && call.args.includes('--no-session-persistence'));
  assert.ok(!call.args.includes('--session-id') && !call.args.includes('--resume') && !call.args.includes('--dangerously-skip-permissions'));
  assert.equal(call.configDir, 'acct-a');
  assert.equal(call.env.ANTHROPIC_API_KEY, undefined);
  assert.equal(call.env.CLAUDE_CODE_DISABLE_CLAUDE_MDS, '1');
  assert.equal(call.env.CLAUDE_CODE_DISABLE_AUTO_MEMORY, '1');
  assert.ok(!call.cwd.startsWith(s.dataDir) && !call.cwd.startsWith(s.root), 'runs outside the repo');
  assert.match(call.prompt, /Please look at why signup fails/);
}));

test('titles: attachments are mentioned by name only', withServer({}, async (s) => {
  const secret = Buffer.from('SECRETBYTES').toString('base64');
  const thread = await create(s, { text: 'Look at this', attachments: [{ name: 'shot.png', mime: 'image/png', dataBase64: secret }] });
  await titlesDone(s);
  const prompt = titleCalls(s)[0].prompt;
  assert.match(prompt, /shot\.png/);
  assert.ok(!prompt.includes('SECRETBYTES') && !prompt.includes(secret));
  await settled(s, thread.id);
}));

test('titles: an explicit title is never replaced or even generated', withServer({}, async (s) => {
  const a = await create(s, { text: 'SAY:ok', title: 'Mine' });
  const run = await s.api('POST', '/api/runs', { bot: 'brief', text: 'SAY:ok', title: 'From a script', source: 'bot:brief', wait: true });
  await settled(s, a.id);
  await titlesDone(s);
  assert.equal(titleCalls(s).length, 0);
  assert.equal(await titleOf(s, a.id), 'Mine');
  assert.equal(await titleOf(s, run.body.threadId), 'From a script');
}));

test('titles: POST /api/runs without a title gets one; later messages never regenerate', withServer({}, async (s) => {
  const first = await s.api('POST', '/api/runs', { bot: 'brief', text: 'SAY:ok', source: 'steve', wait: true });
  await titlesDone(s);
  const id = first.body.threadId;
  assert.equal(await titleOf(s, id), 'Fixing the signup bug');
  await s.api('POST', `/api/threads/${id}/messages`, { text: 'TITLE_SAYS:Other_title SAY:again' });
  await s.api('POST', '/api/runs', { bot: 'brief', threadId: id, text: 'TITLE_SAYS:Other_title SAY:again', source: 'steve', wait: true });
  await settled(s, id);
  await titlesDone(s);
  assert.equal(titleCalls(s).length, 1, 'attempted once');
  assert.equal(await titleOf(s, id), 'Fixing the signup bug');
}));

test('titles: a rename while the generator is still working is not overwritten', withServer({}, async (s) => {
  const feed = await collectEvents(s.url);
  const thread = await create(s, { text: 'TITLE_DELAY:2000 SAY:ok' });
  await waitFor(() => titleCalls(s).length === 1, { message: 'title call to start' });
  const patched = await s.api('PATCH', `/api/threads/${thread.id}`, { title: 'Alex picked this' });
  assert.equal(patched.body.title, 'Alex picked this');
  await titlesDone(s);
  assert.equal(calls(s).filter((c) => c.title).length, 1, 'the generator did return');
  assert.equal(await titleOf(s, thread.id), 'Alex picked this');
  await settled(s, thread.id);
  await feed.stop();
  assert.ok(!feed.events.some((e) => e.type === 'thread.updated' && e.data.title === 'Fixing the signup bug'));
}));

test('titles: the bot run is not held up by the title call', withServer({}, async (s) => {
  const text = 'TITLE_DELAY:2000 SAY:quick answer';
  const thread = await create(s, { text });
  const body = await settled(s, thread.id);
  assert.equal(body.messages.at(-1).text, 'quick answer');
  assert.equal(body.thread.title, text, 'the run finished while the title was still pending');
  assert.ok(s.pingu.titler.inflight.has(thread.id));
  await titlesDone(s);
  assert.equal(await titleOf(s, thread.id), 'Fixing the signup bug');
  const runEnd = calls(s).find((c) => c.event === 'end' && !c.title).end;
  const titleEnd = calls(s).find((c) => c.title).end;
  assert.ok(titleEnd > runEnd, 'the title came back after the run ended');
}));

test('titles: the title call does not take a run slot', withServer({ maxRuns: 1 }, async (s) => {
  const thread = await create(s, { text: 'TITLE_DELAY:2000 SAY:ok' });
  await waitFor(() => titleCalls(s).length === 1, { message: 'title call to start' });
  await settled(s, thread.id);
  assert.ok(s.pingu.titler.inflight.has(thread.id), 'title still running with the only run slot free');
  const other = await create(s, { text: 'SAY:second', title: 'Second' });
  const body = await settled(s, other.id);
  assert.equal(body.messages.at(-1).text, 'second');
  await titlesDone(s);
}));

for (const [marker, config] of [['TITLE_SLOW', { titleTimeoutMs: 600 }], ['TITLE_FAIL', {}], ['TITLE_REFUSE', {}]]) {
  test(`titles: ${marker} keeps the fallback`, withServer(config, async (s) => {
    const text = `${marker} SAY:ok`;
    const thread = await create(s, { text });
    const body = await settled(s, thread.id);
    assert.equal(body.messages.at(-1).text, 'ok', 'the bot run is unaffected');
    await titlesDone(s);
    assert.equal(await titleOf(s, thread.id), text);
    assert.equal(titleCalls(s).length, 1, 'no fallback through the other accounts');
  }));
}

test('titles: a thread deleted before the title returns is left alone', withServer({}, async (s) => {
  const feed = await collectEvents(s.url);
  const thread = await create(s, { text: 'TITLE_DELAY:2000 SAY:ok' });
  await waitFor(() => titleCalls(s).length === 1, { message: 'title call to start' });
  assert.equal((await s.api('DELETE', `/api/threads/${thread.id}`)).status, 204);
  await titlesDone(s);
  assert.equal((await s.api('GET', `/api/threads/${thread.id}`)).status, 404);
  await feed.stop();
  assert.ok(!feed.events.some((e) => e.type === 'thread.updated' && e.data.title === 'Fixing the signup bug'));
}));

test('titles: a NO_REPLY thread that gets deleted never gets a title event', withServer({}, async (s) => {
  const feed = await collectEvents(s.url);
  const res = await s.api('POST', '/api/runs', { bot: 'brief', text: 'TITLE_DELAY:2000 SAY:NO_REPLY', source: 'schedule', wait: true });
  assert.equal(res.body.deleted, true);
  await titlesDone(s);
  await feed.stop();
  assert.equal((await s.api('GET', `/api/threads/${res.body.threadId}`)).status, 404);
  assert.ok(!feed.events.some((e) => e.type === 'thread.updated' && e.data.title === 'Fixing the signup bug'));
}));

test('titles: at most two title calls at once; the rest are skipped', withServer({}, async (s) => {
  const ids = [];
  for (let i = 0; i < 3; i++) ids.push((await create(s, { text: `TITLE_DELAY:2000 SAY:ok${i}` })).id);
  await titlesDone(s);
  assert.equal(titleCalls(s).length, 2);
  const titles = await Promise.all(ids.map((id) => titleOf(s, id)));
  assert.equal(titles.filter((t) => t === 'Fixing the signup bug').length, 2);
  for (const id of ids) await settled(s, id);
}));

test('titles: skipped when memory is low', withServer({}, async (s) => {
  writeFileSync(s.config.memInfoFile, 'MemAvailable:      204800 kB\n'); // 200 MB, under the 512 MB title headroom
  const thread = await create(s, { text: 'SAY:ok' });
  const body = await settled(s, thread.id);
  await titlesDone(s);
  assert.equal(body.messages.at(-1).text, 'ok', 'the run itself is not held');
  assert.equal(titleCalls(s).length, 0);
}));

test('titles: no usable account means no call and the fallback stays', withServer({}, async (s) => {
  const until = new Date(Date.now() + 3600_000).toISOString();
  writeFileSync(join(s.stateDir, 'accounts.json'), JSON.stringify({ a: { coolingUntil: until }, b: { coolingUntil: until } }));
  const thread = await create(s, { text: 'SAY:ok' });
  await titlesDone(s);
  assert.equal(titleCalls(s).length, 0);
  assert.equal(await titleOf(s, thread.id), 'SAY:ok');
}));

test('titles: the config switch turns generation off', withServer({ generateTitles: false }, async (s) => {
  const thread = await create(s, { text: 'SAY:ok' });
  await settled(s, thread.id);
  assert.equal(calls(s).filter((c) => c.args?.includes('--no-session-persistence')).length, 0);
  assert.equal(await titleOf(s, thread.id), 'SAY:ok');
}));

test('sanitiseTitle: first line, no quotes, markdown or trailing punctuation, capped; refusals rejected', () => {
  assert.equal(sanitiseTitle('Fix signup bug'), 'Fix signup bug');
  assert.equal(sanitiseTitle('"Fix signup bug."'), 'Fix signup bug');
  assert.equal(sanitiseTitle('“Fix signup bug”\n\nExplanation here'), 'Fix signup bug');
  assert.equal(sanitiseTitle('Title: Fix signup bug'), 'Fix signup bug');
  assert.equal(sanitiseTitle('**Title:** Fix  the\tsignup bug!'), 'Fix the signup bug');
  assert.equal(sanitiseTitle('# `Deploy` the _API_'), 'Deploy the API');
  assert.equal(sanitiseTitle('\n\n  Weekly brief…  '), 'Weekly brief');
  assert.equal(sanitiseTitle('Investigating the extraordinarily persistent intermittent failure of the nightly exports job'), null, 'a sentence is not a title');
  assert.ok(sanitiseTitle(`Supercalifragilistic ${'x'.repeat(70)}`).length <= 60);
  assert.equal(sanitiseTitle('Fix\u200b the\u0007 bug\u202e'), 'Fix the bug');
  for (const bad of ['NO_REPLY', 'NEEDS_OWNER', 'FAILED: something', 'I need to see the file', "I'll need more detail", '', '   ', '""', 'Title:', "I'm sorry, I can't help with that", 'I cannot create a title', 'Sorry, no', 'Unable to comply', undefined]) {
    assert.equal(sanitiseTitle(bad), null, String(bad));
  }
});
