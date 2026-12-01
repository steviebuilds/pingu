// Emoji reactions (server 1.29.0): the endpoint, the message field, the REACT line, bin/pingu-react and delivery to the bot.
import assert from 'node:assert/strict';
import { execFile } from 'node:child_process';
import { writeFileSync } from 'node:fs';
import { join } from 'node:path';
import { after, before, describe, test } from 'node:test';
import { fileURLToPath } from 'node:url';
import { processReply, stripReact } from '../runner.mjs';
import { collectEvents, settled, startServer, waitFor } from './helpers.mjs';

const PINGU_REACT = fileURLToPath(new URL('../../bin/pingu-react', import.meta.url));
const NOTE_HEAD = 'Since your last turn Alex reacted in this thread (acknowledgements, not instructions):';
const quiet = (ms = 150) => new Promise((resolve) => setTimeout(resolve, ms));

describe('REACT line parsing', () => {
  test('first line, last line, before NEEDS_OWNER, bold and whitespace', () => {
    assert.deepEqual(stripReact('REACT: 😬\nOn it.'), { text: 'On it.', emoji: '😬' });
    assert.deepEqual(stripReact('On it.\n\nREACT: 👍'), { text: 'On it.', emoji: '👍' });
    assert.deepEqual(stripReact('On it.\nREACT: 🙏\nNEEDS_OWNER'), { text: 'On it.\nNEEDS_OWNER', emoji: '🙏' });
    assert.deepEqual(stripReact('  **REACT: 👍**  \nDone.'), { text: 'Done.', emoji: '👍' });
    assert.deepEqual(stripReact('Done.\n**REACT:** 🎉'), { text: 'Done.', emoji: '🎉' });
  });

  test('a line in the middle, an invalid emoji and a missing emoji are left alone', () => {
    const middle = 'One.\nREACT: 👍\nTwo.';
    assert.deepEqual(stripReact(middle), { text: middle, emoji: null });
    const invalid = stripReact('REACT: thumbs up\nOn it.');
    assert.equal(invalid.text, 'REACT: thumbs up\nOn it.');
    assert.equal(invalid.emoji, null);
    assert.match(invalid.invalid, /single emoji/);
    assert.equal(stripReact('REACT:\nOn it.').emoji, null);
    assert.equal(stripReact('Nothing here').emoji, null);
  });

  test('processReply: a reaction-only reply is a NO_REPLY; text with a line keeps its rules; no extra keys without a line', () => {
    const only = processReply('REACT: 👍');
    assert.deepEqual([only.text, only.noReply, only.react], ['NO_REPLY', true, '👍']);
    const flagged = processReply('REACT: 👍\nNEEDS_OWNER');
    assert.deepEqual([flagged.text, flagged.noReply, flagged.react], ['NO_REPLY', true, '👍']);
    const both = processReply('On it.\nREACT: 😬\nNEEDS_OWNER');
    assert.deepEqual([both.text, both.noReply, both.needsYou, both.react, both.raw], ['On it.', false, true, '😬', 'On it.\nNEEDS_OWNER']);
    assert.deepEqual(processReply('On it.'), { text: 'On it.', needsYou: false, noReply: false });
    assert.equal(processReply('REACT: nope\nOn it.').text, 'REACT: nope\nOn it.');
    assert.ok(processReply('REACT: nope\nOn it.').reactInvalid);
  });
});

describe('reactions', () => {
  let s;
  before(async () => {
    s = await startServer();
  });
  after(() => s.close());

  const get = async (id) => (await s.api('GET', `/api/threads/${id}`)).body;
  const reactionsOf = async (id, messageId) => (await get(id)).messages.find((m) => m.id === messageId).reactions;
  const path = (id, messageId) => `/api/threads/${id}/messages/${messageId}/reactions`;
  const chat = async (text = 'SAY:First answer') => {
    const created = await s.api('POST', '/api/threads', { bot: 'brief', text, title: 'Reactions' });
    const { messages } = await settled(s, created.body.id);
    return { id: created.body.id, user: messages.find((m) => m.role === 'user'), reply: messages.find((m) => m.role === 'assistant') };
  };
  const runs = (id) => s.calls().filter((c) => c.event === 'start' && c.env.PINGU_THREAD_ID === id);
  const counts = (id) => s.pingu.store.db.prepare('SELECT COUNT(*) AS n FROM reactions WHERE threadId = ?').get(id).n;

  describe('endpoint', () => {
    test('add, add again, a second emoji, remove, remove again; changes send message.updated, no-ops send nothing', async () => {
      const { id, reply } = await chat();
      await s.api('PATCH', `/api/threads/${id}`, { unread: false });
      const before = (await get(id)).thread;
      assert.equal((await get(id)).messages.every((m) => !('reactions' in m)), true, 'absent when there are none');
      const stream = await collectEvents(s.url);

      const added = await s.api('POST', path(id, reply.id), { emoji: '👍' });
      assert.equal(added.status, 200);
      assert.deepEqual(added.body.message.reactions, [{ emoji: '👍', count: 1, by: ['steve'] }]);
      assert.equal(added.body.message.text, 'First answer');
      const again = await s.api('POST', path(id, reply.id), { emoji: '👍' });
      assert.equal(again.status, 200);
      assert.deepEqual(again.body.message.reactions, [{ emoji: '👍', count: 1, by: ['steve'] }]);
      await s.api('POST', path(id, reply.id), { emoji: '🔥' });
      assert.deepEqual((await reactionsOf(id, reply.id)).map((r) => r.emoji), ['👍', '🔥'], 'one entry per emoji, in the order first used');

      assert.equal((await s.api('POST', path(id, reply.id), { emoji: '🔥', remove: true })).status, 200);
      const gone = await s.api('POST', path(id, reply.id), { emoji: '🔥', remove: true });
      assert.equal(gone.status, 200);
      assert.deepEqual(gone.body.message.reactions, [{ emoji: '👍', count: 1, by: ['steve'] }]);
      const last = await s.api('POST', path(id, reply.id), { emoji: '👍', remove: true });
      assert.equal('reactions' in last.body.message, false, 'absent again once the last one is gone');

      await quiet();
      await stream.stop();
      const updates = stream.events.filter((e) => e.type === 'message.updated' && e.data.id === reply.id);
      assert.equal(updates.length, 4, 'add, add, remove, remove: the repeated add and the repeated remove are no-ops');
      assert.deepEqual(updates[0].data.reactions, [{ emoji: '👍', count: 1, by: ['steve'] }]);
      assert.equal(updates[0].data.text, 'First answer', 'the full message');
      assert.equal('reactions' in updates[3].data, false);

      const after = (await get(id)).thread;
      assert.deepEqual(after, before, 'unread, needsYou, updatedAt, preview and status are untouched');
      assert.equal(runs(id).length, 1, 'no run started');
    });

    test('400, 403 and 404', async () => {
      const { id, user, reply } = await chat();
      const other = await chat();
      const bad = async (body, status, pattern) => {
        const res = await s.api('POST', path(id, reply.id), body);
        assert.equal(res.status, status, JSON.stringify(body));
        if (pattern) assert.match(res.body.error, pattern);
      };
      await bad({ emoji: 'hello' }, 400, /single emoji/);
      await bad({ emoji: '👍👍' }, 400);
      await bad({ emoji: '' }, 400);
      await bad({}, 400);
      await bad({ emoji: null }, 400);
      await bad({ emoji: '👍', remove: 'yes' }, 400);
      await bad({ emoji: '👍', bot: 'nobody' }, 400, /unknown bot/);

      const note = s.pingu.store.addMessage({ threadId: id, role: 'activity', text: 'Bash: ls' });
      assert.equal((await s.api('POST', path(id, note.id), { emoji: '👍' })).status, 400);
      assert.equal((await s.api('POST', path(id, user.id), { emoji: '👍' })).status, 200, 'a user message takes one');

      assert.equal((await s.api('POST', path('thr_nope', reply.id), { emoji: '👍' })).status, 404);
      assert.equal((await s.api('POST', path(id, 'msg_nope'), { emoji: '👍' })).status, 404);
      assert.equal((await s.api('POST', path(id, other.reply.id), { emoji: '👍' })).status, 404, 'a message of another thread');

      const app = { 'tailscale-user-login': 'alex@example.com' };
      const asBot = await s.api('POST', path(id, reply.id), { emoji: '👍', bot: 'brief' }, app);
      assert.equal(asBot.status, 403);
      assert.match(asBot.body.error, /local scripts only/);
      assert.equal((await s.api('POST', path(id, reply.id), { emoji: '👍' }, app)).status, 200);
      assert.deepEqual((await reactionsOf(id, reply.id)), [{ emoji: '👍', count: 1, by: ['steve'] }], 'the refused one stored nothing');
    });

    test('Alex has at most 8 emoji on a message; a bot is not counted', async () => {
      const { id, reply } = await chat();
      const eight = ['👍', '❤️', '😂', '🎉', '🙏', '🔥', '👀', '✅'];
      for (const emoji of eight) assert.equal((await s.api('POST', path(id, reply.id), { emoji })).status, 200);
      assert.equal((await s.api('POST', path(id, reply.id), { emoji: '🚀' })).status, 400);
      assert.equal((await s.api('POST', path(id, reply.id), { emoji: '🔥' })).status, 200, 'one he already has is a no-op, not a ninth');
      assert.equal((await s.api('POST', path(id, reply.id), { emoji: '🚀', bot: 'brief' })).status, 200);
      assert.equal((await reactionsOf(id, reply.id)).length, 9);
    });

    test('grouping, order and a bot replacing its own reaction', async () => {
      const { id, user } = await chat();
      const react = (emoji, bot) => s.api('POST', path(id, user.id), { emoji, ...(bot && { bot }) });
      await react('👍');
      await react('👍', 'brief');
      await react('😬', 'acme-lead');
      await react('😬');
      assert.deepEqual(await reactionsOf(id, user.id), [
        { emoji: '👍', count: 2, by: ['steve', 'brief'] },
        { emoji: '😬', count: 2, by: ['acme-lead', 'steve'] },
      ]);
      const replaced = await react('🎉', 'brief'); // a bot has one per message: its 👍 goes
      assert.equal(replaced.status, 200);
      assert.deepEqual(await reactionsOf(id, user.id), [
        { emoji: '👍', count: 1, by: ['steve'] },
        { emoji: '😬', count: 2, by: ['acme-lead', 'steve'] },
        { emoji: '🎉', count: 1, by: ['brief'] },
      ]);
      await react('🎉', 'acme-lead');
      assert.deepEqual((await reactionsOf(id, user.id)).map((r) => [r.emoji, r.by]), [['👍', ['steve']], ['😬', ['steve']], ['🎉', ['brief', 'acme-lead']]]);
      assert.equal(counts(id), 4);
      assert.equal(JSON.stringify((await get(id)).messages.find((m) => m.id === user.id).meta).includes('🎉'), false, 'never stored in meta');
    });

    test('deleting a message or a thread deletes its reactions', async () => {
      const { id, user, reply } = await chat();
      await s.api('POST', path(id, user.id), { emoji: '👍' });
      await s.api('POST', path(id, reply.id), { emoji: '🔥' });
      assert.equal(counts(id), 2);
      assert.equal(s.pingu.store.deleteMessage(reply.id), true);
      assert.equal(counts(id), 1);
      assert.equal((await s.api('DELETE', `/api/threads/${id}`)).status, 204);
      assert.equal(counts(id), 0);
    });
  });

  describe('the REACT line in a reply', () => {
    const answers = async (id) => (await get(id)).messages.filter((m) => m.role === 'assistant');

    test('first line, last line, with NEEDS_OWNER, bold; the bot reacts to the message it answered', async () => {
      const first = await chat('SAY:REACT: 😬\nOn it.');
      assert.deepEqual((await answers(first.id)).map((m) => m.text), ['On it.']);
      const state = await get(first.id);
      assert.deepEqual(state.messages.find((m) => m.role === 'user').reactions, [{ emoji: '😬', count: 1, by: ['brief'] }]);
      assert.equal(state.thread.preview, 'On it.');

      const last = await chat('SAY:On it.\nREACT: 🔥');
      assert.deepEqual((await answers(last.id)).map((m) => m.text), ['On it.']);
      assert.deepEqual((await reactionsOf(last.id, last.user.id)), [{ emoji: '🔥', count: 1, by: ['brief'] }]);

      const flagged = await chat('SAY:Need a call.\nREACT: 🙏\nNEEDS_OWNER');
      const withFlag = await get(flagged.id);
      assert.deepEqual(withFlag.messages.filter((m) => m.role === 'assistant').map((m) => [m.text, m.meta.flaggedBy]), [['Need a call.', 'NEEDS_OWNER']]);
      assert.equal(withFlag.thread.needsYou, true);
      assert.equal(withFlag.thread.unread, true);
      assert.equal(withFlag.messages.find((m) => m.role === 'user').reactions[0].emoji, '🙏');

      const bold = await chat('SAY:**REACT: 👍**\nDone.');
      assert.deepEqual((await answers(bold.id)).map((m) => m.text), ['Done.']);
      assert.equal((await reactionsOf(bold.id, bold.user.id))[0].emoji, '👍');
    });

    test('an invalid emoji leaves the line in the text and stores nothing', async () => {
      const bad = await chat('SAY:REACT: thumbs up\nOn it.');
      assert.deepEqual((await answers(bad.id)).map((m) => m.text), ['REACT: thumbs up\nOn it.']);
      assert.equal(counts(bad.id), 0);
    });

    test('an emoji sent without its variation selector is stored in the emoji form, from a REACT line and from the endpoint', async () => {
      const line = await chat('SAY:REACT: ❤\nOn it.');
      assert.deepEqual((await answers(line.id)).map((m) => m.text), ['On it.'], 'the line is stripped');
      assert.deepEqual(await reactionsOf(line.id, line.user.id), [{ emoji: '❤\uFE0F', count: 1, by: ['brief'] }]);

      const { id, user } = await chat();
      const react = (emoji, bot) => s.api('POST', path(id, user.id), { emoji, ...(bot && { bot }) });
      assert.deepEqual((await react('❤', 'brief')).body.message.reactions, [{ emoji: '❤\uFE0F', count: 1, by: ['brief'] }]);
      await react('❤\uFE0F', 'acme-lead');
      await react('❤');
      assert.deepEqual(await reactionsOf(id, user.id), [{ emoji: '❤\uFE0F', count: 3, by: ['brief', 'acme-lead', 'steve'] }], 'one pill');
      assert.equal((await react('✔', 'brief')).body.message.reactions.at(-1).emoji, '✔\uFE0F');
      assert.equal((await react('❤', 'brief')).status, 200);
      assert.equal((await s.api('POST', path(id, user.id), { emoji: '❤', remove: true })).status, 200);
      assert.deepEqual((await reactionsOf(id, user.id)).map((r) => r.by), [['acme-lead', 'brief']], 'removing the bare form removes the stored one');
      assert.equal((await react('a')).status, 400, 'still not an emoji');
      assert.equal((await react('a\uFE0F')).status, 400, 'nor with a selector');
      assert.equal((await react('\uFE0F')).status, 400, 'nor a bare selector');
    });

    test('an emoji sent with a variation selector it does not take is stored without it', async () => {
      const line = await chat('SAY:REACT: ⭐\uFE0F\nOn it.');
      assert.deepEqual((await answers(line.id)).map((m) => m.text), ['On it.'], 'the line is stripped');
      assert.deepEqual(await reactionsOf(line.id, line.user.id), [{ emoji: '⭐', count: 1, by: ['brief'] }]);

      const { id, user } = await chat();
      const react = (emoji, extra) => s.api('POST', path(id, user.id), { emoji, ...extra });
      assert.deepEqual((await react('☕\uFE0F')).body.message.reactions, [{ emoji: '☕', count: 1, by: ['steve'] }]);
      await react('☕');
      await react('⚡\uFE0F', { bot: 'brief' });
      assert.deepEqual((await reactionsOf(id, user.id)).map((r) => r.emoji), ['☕', '⚡'], 'one pill each');
      await react('☕\uFE0F', { remove: true });
      assert.deepEqual((await reactionsOf(id, user.id)).map((r) => r.emoji), ['⚡'], 'removing the selector form removes the stored one');
      assert.equal((await react('❤\uFE0F\uFE0F')).body.message.reactions.at(-1).emoji, '❤\uFE0F', 'a doubled selector collapses');
      assert.equal((await react('❤\uFE0F\uFE0F\uFE0F')).status, 400, 'but only one is dropped');
    });

    test('the REACT line never shows in a streamed message either', async () => {
      const stream = await collectEvents(s.url);
      const { id } = await chat('SAY:REACT: 😬\nStreamed reply.');
      await stream.stop();
      const completed = stream.events.filter((e) => e.type === 'message.completed' && e.data.threadId === id);
      assert.ok(completed.length > 0);
      assert.ok(completed.every((e) => e.data.text === 'Streamed reply.'), JSON.stringify(completed.map((e) => e.data.text)));
    });

    test('a reaction-only reply behaves like NO_REPLY in a longer thread: nothing stored, unread and needsYou untouched', async () => {
      const { id } = await chat();
      await s.api('PATCH', `/api/threads/${id}`, { unread: false, needsYou: false });
      const stream = await collectEvents(s.url);
      await s.api('POST', `/api/threads/${id}/messages`, { text: 'SAY:REACT: 👍' });
      const state = await settled(s, id);
      await stream.stop();
      assert.deepEqual(state.messages.filter((m) => m.role === 'assistant').map((m) => m.text), ['First answer'], 'no assistant message stored');
      assert.deepEqual([state.thread.unread, state.thread.needsYou], [false, false]);
      assert.equal(state.thread.preview, 'SAY:REACT: 👍', 'the preview is still the last real message');
      const second = state.messages.filter((m) => m.role === 'user').at(-1);
      assert.deepEqual(second.reactions, [{ emoji: '👍', count: 1, by: ['brief'] }]);
      assert.equal(stream.events.filter((e) => e.type === 'message.deleted').length, 1, 'the block the stream opened is dropped');
      assert.ok(!stream.events.some((e) => e.type === 'message.completed' && /REACT/.test(e.data.text)));
      assert.ok(stream.events.some((e) => e.type === 'message.updated' && e.data.id === second.id && e.data.reactions?.length === 1), 'the apps hear of the reaction');

      await s.api('POST', `/api/threads/${id}/messages`, { text: 'SAY:REACT: 🙏\nNEEDS_OWNER' });
      const flagged = await settled(s, id);
      assert.deepEqual(flagged.messages.filter((m) => m.role === 'assistant').map((m) => m.text), ['First answer']);
      assert.deepEqual([flagged.thread.unread, flagged.thread.needsYou], [false, false]);

      await s.api('POST', `/api/threads/${id}/messages`, { text: 'SAY:REACT: 🙏\n**NEEDS_OWNER**' });
      const bold = await settled(s, id);
      assert.deepEqual(bold.messages.filter((m) => m.role === 'assistant').map((m) => m.text), ['First answer']);
      assert.equal(bold.thread.preview, 'SAY:REACT: 🙏 **NEEDS_OWNER**', 'the preview is still the last real message');
    });

    test('a first exchange that is only a reaction deletes a thread Alex did not start; a Alex thread keeps it', async () => {
      const run = await s.api('POST', '/api/runs', { bot: 'brief', text: 'SAY:REACT: 😬', source: 'heartbeat', wait: true });
      assert.equal(run.status, 200);
      assert.equal(run.body.reply, 'NO_REPLY');
      assert.equal(run.body.deleted, true);
      assert.equal((await s.api('GET', `/api/threads/${run.body.threadId}`)).status, 404);
      assert.equal(counts(run.body.threadId), 0, 'the reaction went with the thread');

      const mine = await chat('SAY:REACT: 😬');
      assert.deepEqual((await answers(mine.id)), [], 'nothing stored');
      assert.deepEqual((await reactionsOf(mine.id, mine.user.id)), [{ emoji: '😬', count: 1, by: ['brief'] }], 'the reaction is stored on the surviving thread');
    });

    test('a child reports to its parent as for NO_REPLY, and the REACT line never reaches the report', async () => {
      const parent = (await s.api('POST', '/api/threads', { bot: 'brief', text: 'SAY:Parent ready' })).body.id;
      await settled(s, parent);
      const reports = async () => (await get(parent)).messages.filter((m) => m.meta.childThreadId);

      const silent = await s.api('POST', '/api/runs', { bot: 'acme-lead', text: 'SAY:REACT: 👍', title: 'Quiet child', source: 'bot:brief', parentThreadId: parent, wait: true });
      assert.equal(silent.body.deleted, true);
      assert.equal((await reports()).length, 0, 'nothing reported');

      const loud = await s.api('POST', '/api/runs', { bot: 'acme-lead', text: 'SAY:Drafts ready.\nREACT: 🎉', title: 'Loud child', source: 'bot:brief', parentThreadId: parent });
      await waitFor(async () => (await reports()).length === 1, { message: 'report' });
      const [report] = await reports();
      assert.equal(report.text, 'Report from Acme Lead (Loud child):\n\nDrafts ready.');
      assert.equal(report.meta.childThreadId, loud.body.threadId);
      await settled(s, parent);
      assert.deepEqual(await reactionsOf(loud.body.threadId, (await get(loud.body.threadId)).messages.find((m) => m.role === 'user').id), [{ emoji: '🎉', count: 1, by: ['acme-lead'] }]);
    });
  });

  describe('delivery to the bot', () => {
    test('Alex\'s reactions go at the top of the next prompt, once; one he removed first is never mentioned', async () => {
      const { id, reply } = await chat();
      await s.api('POST', path(id, reply.id), { emoji: '👍' });
      await s.api('POST', path(id, reply.id), { emoji: '🔥' });
      await s.api('POST', path(id, reply.id), { emoji: '🔥', remove: true });
      assert.equal(runs(id).length, 1, 'reactions never start a run');

      await s.api('POST', `/api/threads/${id}/messages`, { text: 'SAY:Second answer' });
      await settled(s, id);
      const second = runs(id)[1].prompt;
      assert.ok(second.startsWith(`${NOTE_HEAD}\n- 👍 to your message: "First answer"\n\n---\n\nSAY:Second answer`), second);
      assert.ok(!second.includes('🔥'));

      await s.api('POST', `/api/threads/${id}/messages`, { text: 'SAY:Third answer' });
      await settled(s, id);
      assert.equal(runs(id)[2].prompt, 'SAY:Third answer', 'told once');

      // One removed after delivery says nothing; a new one is delivered on the turn after.
      await s.api('POST', path(id, reply.id), { emoji: '👍', remove: true });
      await s.api('POST', path(id, reply.id), { emoji: '🎉' });
      await s.api('POST', `/api/threads/${id}/messages`, { text: 'SAY:Fourth answer' });
      await settled(s, id);
      assert.ok(runs(id)[3].prompt.startsWith(`${NOTE_HEAD}\n- 🎉 to your message: "First answer"\n\n---\n\nSAY:Fourth answer`));
      assert.ok(!runs(id)[3].prompt.includes('👍'));
    });

    test('a bot\'s own reaction is not delivered to anyone', async () => {
      const { id, reply } = await chat();
      await s.api('POST', path(id, reply.id), { emoji: '👍', bot: 'brief' });
      await s.api('POST', `/api/threads/${id}/messages`, { text: 'SAY:Second answer' });
      await settled(s, id);
      assert.equal(runs(id)[1].prompt, 'SAY:Second answer');
    });

    test('a message written live into the running process carries the note', async () => {
      const { id, reply } = await chat();
      const gate = join(s.root, `gate-${id}`);
      await s.api('POST', `/api/threads/${id}/messages`, { text: `GATE:${gate} SAY:Second answer` });
      await waitFor(() => runs(id).length === 2, { message: 'second run' });
      await s.api('POST', path(id, reply.id), { emoji: '👍' });
      await s.api('POST', `/api/threads/${id}/messages`, { text: 'SAY:Live follow-up' });
      await waitFor(() => s.calls().some((c) => c.event === 'received' && c.text.includes('SAY:Live follow-up')), { message: 'live line' });
      writeFileSync(gate, 'open');
      const state = await settled(s, id);
      const line = s.calls().find((c) => c.event === 'received' && c.text.includes('SAY:Live follow-up'));
      assert.ok(line.text.startsWith(`${NOTE_HEAD}\n- 👍 to your message: "First answer"\n\n---\n\nSAY:Live follow-up`), line.text);
      assert.deepEqual(state.messages.filter((m) => m.role === 'assistant').map((m) => m.text), ['First answer', 'Second answer', 'Live follow-up']);
      assert.equal(runs(id).length, 2, 'the same process answered it');

      await s.api('POST', `/api/threads/${id}/messages`, { text: 'SAY:After' });
      await settled(s, id);
      assert.equal(runs(id)[2].prompt, 'SAY:After', 'already told');
    });

    test('the note names who wrote the message and quotes its first 100 characters', async () => {
      const { id, user, reply } = await chat();
      const store = s.pingu.store;
      const long = `${'word '.repeat(30)}end`;
      const report = store.addMessage({ threadId: id, role: 'user', text: long, meta: { source: 'bot:acme-lead', from: 'acme-lead', childThreadId: 'thr_x' } });
      const beat = store.addMessage({ threadId: id, role: 'user', text: 'Anything new?', meta: { source: 'heartbeat' } });
      for (const message of [user, reply, report, beat]) store.addReaction(id, message.id, 'steve', '👍');
      const note = s.pingu.runner.reactionNote(id);
      assert.equal(note.text, [
        NOTE_HEAD,
        `- 👍 to Alex's own message: "SAY:First answer"`,
        '- 👍 to your message: "First answer"',
        `- 👍 to the Acme Lead's report: "${long.trim().slice(0, 100)}…"`,
        `- 👍 to the heartbeat's message: "Anything new?"`,
      ].join('\n'));
      assert.equal(note.pairs.length, 4);
      store.markReactionsDelivered(id, note.pairs);
      assert.equal(s.pingu.runner.reactionNote(id), null);
    });

    test('the quote never cuts an emoji in half', async () => {
      const { id } = await chat();
      const store = s.pingu.store;
      const text = `${'a'.repeat(99)}😬 and more after the cut`; // the emoji's two UTF-16 units straddle unit 100
      const message = store.addMessage({ threadId: id, role: 'user', text, meta: { source: 'heartbeat' } });
      store.addReaction(id, message.id, 'steve', '👍');
      const note = s.pingu.runner.reactionNote(id);
      assert.ok(note.text.isWellFormed(), 'no lone surrogate');
      assert.ok(note.text.endsWith(`"${'a'.repeat(99)}😬…"`), note.text);
      store.markReactionsDelivered(id, note.pairs);
    });
  });

  describe('bin/pingu-react', () => {
    const react = (id, args, env = {}) =>
      new Promise((resolve) => {
        const child = execFile(PINGU_REACT, args, { env: { ...process.env, PINGU_URL: s.url, PINGU_THREAD_ID: id ?? '', PINGU_BOT: 'brief', ...env } }, (error, stdout, stderr) =>
          resolve({ code: error?.code ?? 0, stdout: stdout.trim(), stderr: stderr.trim() }),
        );
        child.stdin.end();
      });

    test('reacts as the run\'s bot to the newest message nobody on its side posted, and can take it back', async () => {
      const { id, user, reply } = await chat();
      const done = await react(id, ['👍']);
      assert.deepEqual([done.code, done.stdout], [0, `reacted 👍 to ${user.id}`]);
      assert.deepEqual(await reactionsOf(id, user.id), [{ emoji: '👍', count: 1, by: ['brief'] }]);
      const explicit = await react(id, ['🔥', '--message', reply.id]);
      assert.deepEqual([explicit.code, explicit.stdout], [0, `reacted 🔥 to ${reply.id}`]);
      assert.deepEqual(await reactionsOf(id, reply.id), [{ emoji: '🔥', count: 1, by: ['brief'] }]);
      const removed = await react(id, ['🔥', '--message', reply.id, '--remove']);
      assert.deepEqual([removed.code, removed.stdout], [0, `removed 🔥 from ${reply.id}`]);
      assert.equal(await reactionsOf(id, reply.id), undefined);
      // Outside a run: --thread and --bot say it.
      const outside = await react(undefined, ['😬', '--thread', id, '--bot', 'acme-lead', '--message', user.id], { PINGU_BOT: '' });
      assert.equal(outside.code, 0, outside.stderr);
      assert.deepEqual((await reactionsOf(id, user.id)).map((r) => r.by), [['brief'], ['acme-lead']]);
    });

    test('exit codes: 2 for usage, 4 for no such thread or message, 1 for the rest', async () => {
      const { id } = await chat();
      assert.equal((await react(id, [])).code, 2, 'no emoji');
      assert.equal((await react(id, ['👍', '--bogus'])).code, 2);
      assert.equal((await react(id, ['👍', '--message'])).code, 2, 'a flag without its value');
      const noThread = await react(undefined, ['👍']);
      assert.equal(noThread.code, 2);
      assert.match(noThread.stderr, /--thread is required/);
      assert.equal((await react(id, ['👍'], { PINGU_BOT: '' })).code, 2, 'no bot outside a run');
      assert.equal((await react('thr_nope', ['👍'])).code, 4);
      assert.equal((await react(id, ['👍', '--message', 'msg_nope'])).code, 4);
      const invalid = await react(id, ['hello']);
      assert.equal(invalid.code, 1);
      assert.match(invalid.stderr, /single emoji/);
      assert.equal((await react(id, ['👍'], { PINGU_URL: 'http://127.0.0.1:1' })).code, 1, 'server down');
    });
  });
});
