import assert from 'node:assert/strict';
import { generateKeyPairSync, verify } from 'node:crypto';
import { mkdtempSync, readFileSync, rmSync, writeFileSync } from 'node:fs';
import { createServer } from 'node:http2';
import { tmpdir } from 'node:os';
import { join } from 'node:path';
import { after, before, describe, test } from 'node:test';
import { Apns, plainText } from '../push.mjs';
import { Store } from '../store.mjs';
import { settled, startServer, waitFor } from './helpers.mjs';

// Fake APNs over cleartext HTTP/2. Tokens starting "bb" only exist in sandbox, "cc" are unregistered, "dd" are refused on both hosts.
async function fakeApns(name, requests) {
  const server = createServer();
  server.on('stream', (stream, headers) => {
    let body = '';
    stream.setEncoding('utf8');
    stream.on('data', (chunk) => (body += chunk));
    stream.on('end', () => {
      const token = headers[':path'].split('/').pop();
      requests.push({ host: name, token, headers, payload: JSON.parse(body) });
      const reply = (status, reason) => {
        stream.respond({ ':status': status, ...(reason ? { 'content-type': 'application/json' } : {}) });
        stream.end(reason ? JSON.stringify({ reason }) : undefined);
      };
      if (token.startsWith('bb') && name === 'production') return reply(400, 'BadDeviceToken');
      if (token.startsWith('cc')) return reply(410, 'Unregistered');
      if (token.startsWith('dd')) return reply(400, 'DeviceTokenNotForTopic');
      reply(200);
    });
  });
  await new Promise((resolve) => server.listen(0, '127.0.0.1', resolve));
  return { origin: `http://127.0.0.1:${server.address().port}`, close: () => new Promise((r) => server.close(r)) };
}

const token = (prefix) => prefix + '0'.repeat(62);

describe('push', () => {
  const requests = [];
  let production;
  let sandbox;
  let keyDir;
  let publicKey;
  let apnsConfig;

  before(async () => {
    production = await fakeApns('production', requests);
    sandbox = await fakeApns('sandbox', requests);
    keyDir = mkdtempSync(join(tmpdir(), 'pingu-apns-'));
    const pair = generateKeyPairSync('ec', { namedCurve: 'prime256v1' });
    publicKey = pair.publicKey;
    writeFileSync(join(keyDir, 'AuthKey_TEST.p8'), pair.privateKey.export({ type: 'pkcs8', format: 'pem' }), { mode: 0o600 });
    apnsConfig = { keyPath: join(keyDir, 'AuthKey_TEST.p8'), keyId: 'KEYID12345', teamId: 'ABCDE12345', hosts: { production: production.origin, sandbox: sandbox.origin } };
  });
  after(async () => {
    await production.close();
    await sandbox.close();
    rmSync(keyDir, { recursive: true, force: true });
  });

  test('plain-text body: markdown stripped, cut near 180 chars', () => {
    assert.equal(plainText('## Done\n\n**Merged** [PR #12](https://x.y/12) and ran `npm test`.\n- one\n- two'), 'Done Merged PR #12 and ran npm test. one two');
    assert.equal(plainText('| # | Question |\n|---|---|\n| Q1 | Ship it? |'), '# Question Q1 Ship it?');
    const long = plainText('word '.repeat(100));
    assert.ok(long.length <= 180 && long.endsWith('…'));
  });

  test('sender: ES256 JWT with kid and iss, cached; headers; sandbox fallback', async () => {
    const apns = new Apns(apnsConfig);
    assert.equal(apns.ready, true);
    requests.length = 0;
    const device = { token: token('bb'), bundleId: 'org.example.pingu', environment: null };
    const result = await apns.send(device, { aps: { alert: { title: 't' } }, threadId: 'thr_1' }, { collapseId: 'thr_1' });
    assert.deepEqual([result.status, result.environment], [200, 'development']);
    assert.deepEqual(requests.map((r) => r.host), ['production', 'sandbox']);

    const h = requests[1].headers;
    assert.equal(h['apns-topic'], 'org.example.pingu');
    assert.equal(h['apns-collapse-id'], 'thr_1');
    assert.equal(h['apns-push-type'], 'alert');
    assert.equal(h[':path'], `/3/device/${device.token}`);
    const jwt = h.authorization.replace(/^bearer /, '');
    const [header, claims, signature] = jwt.split('.');
    assert.deepEqual(JSON.parse(Buffer.from(header, 'base64url')), { alg: 'ES256', kid: 'KEYID12345' });
    const c = JSON.parse(Buffer.from(claims, 'base64url'));
    assert.equal(c.iss, 'ABCDE12345');
    assert.ok(Math.abs(c.iat - Date.now() / 1000) < 60);
    assert.equal(Buffer.from(signature, 'base64url').length, 64, 'raw r||s signature');
    assert.ok(verify('sha256', Buffer.from(`${header}.${claims}`), { key: publicKey, dsaEncoding: 'ieee-p1363' }, Buffer.from(signature, 'base64url')));

    await apns.send({ ...device, environment: 'development' }, { aps: { badge: 1 } }, { badgeOnly: true });
    const last = requests.at(-1);
    assert.equal(last.host, 'sandbox', 'known environment goes straight there');
    assert.equal(last.headers.authorization, h.authorization, 'JWT reused');
    assert.equal(last.headers['apns-collapse-id'], undefined);
    assert.equal(last.headers['apns-expiration'], '0');
    apns.close();
  });

  test('not configured: devices still stored, nothing sent', async () => {
    const s = await startServer();
    try {
      assert.equal(s.pingu.notifier.apns.ready, false);
      const registered = await s.api('POST', '/api/devices', { token: token('aa'), platform: 'ios', bundleId: 'org.example.pingu' });
      assert.deepEqual([registered.status, registered.body], [200, { apnsConfigured: false }]);
      assert.equal(s.pingu.store.listDevices().length, 1);
      assert.deepEqual((await s.api('POST', '/api/push/test', {})).body, { configured: false, results: [] });
    } finally {
      await s.close();
    }
  });

  describe('server', () => {
    let s;
    before(async () => {
      s = await startServer({ config: { apns: apnsConfig, pushDelayMs: 50, badgeDelayMs: 50, quietReplyMs: 0 } });
    });
    after(() => s.close());

    test('device endpoints: validate, upsert by token, delete', async () => {
      assert.equal((await s.api('POST', '/api/devices', { token: 'nothex', platform: 'ios', bundleId: 'a.b' })).status, 400);
      assert.equal((await s.api('POST', '/api/devices', { token: token('aa'), platform: 'watch', bundleId: 'a.b' })).status, 400);
      const ios = { token: token('aa').toUpperCase(), platform: 'ios', bundleId: 'org.example.pingu', environment: 'development' };
      assert.deepEqual((await s.api('POST', '/api/devices', ios)).body, { apnsConfigured: true });
      assert.equal((await s.api('POST', '/api/devices', { ...ios, environment: undefined })).status, 200);
      const listed = await s.api('GET', '/api/devices');
      assert.deepEqual(Object.keys(listed.body[0]).sort(), ['bundleId', 'environment', 'platform', 'presence', 'presenceAt', 'updatedAt'], 'no tokens');
      assert.equal((await s.api('GET', '/api/devices', null, { 'Tailscale-User-Login': 'alex@example.com' })).status, 403);
      let devices = s.pingu.store.listDevices();
      assert.equal(devices.length, 1);
      assert.equal(devices[0].token, token('aa'));
      assert.equal(devices[0].environment, 'development', 'kept when re-registered without one');
      assert.equal((await s.api('DELETE', `/api/devices/${token('aa')}`)).status, 204);
      assert.equal(s.pingu.store.listDevices().length, 0);
      const outsider = await s.api('POST', '/api/devices', ios, { 'Tailscale-User-Login': 'eve@example.com' });
      assert.equal(outsider.status, 403);
    });

    test('a finished run pushes one alert; NO_REPLY and stops push nothing; resolving sends a badge update', async () => {
      await waitFor(() => !s.pingu.notifier.badgeTimer, { message: 'startup badge' });
      s.pingu.notifier.lastBadge = s.pingu.store.inboxCount();
      await s.api('POST', '/api/devices', { token: token('aa'), platform: 'ios', bundleId: 'org.example.pingu', environment: 'development' });
      await s.api('POST', '/api/devices', { token: token('bb'), platform: 'macos', bundleId: 'org.example.pingu.mac' });
      await s.api('POST', '/api/devices', { token: token('cc'), platform: 'ios', bundleId: 'org.example.pingu' });
      requests.length = 0;

      // A plain reply is FYI: no alert, and the inbox count (0) doesn't change, so no badge either.
      const plain = await s.api('POST', '/api/threads', { bot: 'brief', text: 'SAY:All done' });
      await settled(s, plain.body.id);
      await new Promise((r) => setTimeout(r, 300));
      assert.equal(requests.length, 0, 'no push for a reply that does not need Alex');

      const created = await s.api('POST', '/api/threads', { bot: 'brief', text: 'SAY:Hello world\nNEEDS_OWNER', title: 'Status' });
      await settled(s, created.body.id);
      await waitFor(() => requests.filter((r) => r.payload.aps.alert).length >= 4, { message: 'alert pushes' });
      const delivered = requests.filter((r) => r.payload.aps.alert && !(r.host === 'production' && r.token.startsWith('bb')));
      assert.deepEqual(delivered.map((r) => `${r.host}:${r.token.slice(0, 2)}`).sort(), ['production:cc', 'sandbox:aa', 'sandbox:bb']);
      const alert = delivered.find((r) => r.token.startsWith('aa'));
      assert.deepEqual(alert.payload, {
        aps: { alert: { title: 'Brief needs you', subtitle: 'Status', body: 'Hello world' }, sound: 'default', badge: 1, 'thread-id': created.body.id },
        threadId: created.body.id,
        bot: 'brief',
      });
      assert.equal(alert.headers['apns-collapse-id'], created.body.id);
      assert.equal(delivered.find((r) => r.token.startsWith('bb')).headers['apns-topic'], 'org.example.pingu.mac');

      // 410 removed the "cc" device; the mac token is now known to be sandbox.
      // (the environment is recorded after the fake APNs answers, so wait for it)
      const devicesNow = () => Object.fromEntries(s.pingu.store.listDevices().map((d) => [d.token.slice(0, 2), d.environment]));
      await waitFor(() => devicesNow().aa === 'development' && devicesNow().bb === 'development', { message: 'device environments' });
      assert.deepEqual(devicesNow(), { aa: 'development', bb: 'development' });

      requests.length = 0;
      const quiet = await s.api('POST', '/api/runs', { bot: 'brief', text: 'SAY:NO_REPLY', source: 'heartbeat' });
      assert.deepEqual(await settled(s, quiet.body.threadId), { deleted: true });
      const stopped = await s.api('POST', '/api/threads', { bot: 'brief', text: 'SLEEP:5000' });
      await waitFor(async () => (await s.api('GET', `/api/threads/${stopped.body.id}`)).body.thread.status === 'running');
      await s.api('POST', `/api/threads/${stopped.body.id}/stop`);
      await new Promise((r) => setTimeout(r, 300));
      assert.equal(requests.filter((r) => r.payload.aps.alert).length, 0, 'no alert for NO_REPLY or stop');

      await s.api('PATCH', `/api/threads/${created.body.id}`, { unread: false, needsYou: false });
      await waitFor(() => requests.length >= 2, { message: 'badge pushes' });
      assert.deepEqual(requests.map((r) => r.payload), [{ aps: { badge: 0 } }, { aps: { badge: 0 } }]);
      assert.ok(requests.every((r) => r.headers['apns-collapse-id'] === undefined && r.headers['apns-priority'] === '5'));
    });

    test('an alarm thread from a script always flags Alex and pushes in capitals, time-sensitive', async () => {
      requests.length = 0;
      const title = '🚨 CUSTOMERS BROKEN: NORTHWIND AGENT SIGN-IN';
      const run = await s.api('POST', '/api/runs', { bot: 'brief', text: 'SAY:🚨 Customers broken: Northwind agent sign-in down', title, source: 'heartbeat' });
      await settled(s, run.body.threadId);
      await waitFor(() => requests.some((r) => r.payload.aps.alert), { message: 'alarm push' });
      const { alert, ...aps } = requests.find((r) => r.payload.aps.alert).payload.aps;
      assert.equal(requests.find((r) => r.payload.aps.alert).payload.bot, 'brief');
      assert.deepEqual(alert, { title, subtitle: 'BRIEF NEEDS YOU', body: '🚨 CUSTOMERS BROKEN: NORTHWIND AGENT SIGN-IN DOWN' });
      assert.equal(aps['interruption-level'], 'time-sensitive');
      const thread = (await s.api('GET', `/api/threads/${run.body.threadId}`)).body;
      assert.equal(thread.thread.needsYou, true, 'flagged without NEEDS_OWNER');
      assert.equal(thread.messages.at(-1).meta.flaggedBy, 'alarm');
      await s.api('POST', `/api/threads/${run.body.threadId}/messages`, { text: 'SAY:Thanks, on it' });
      const later = await settled(s, run.body.threadId);
      assert.equal(later.thread.needsYou, false, 'later turns follow the usual rules');
      await waitFor(() => requests.some((r) => !r.payload.aps.alert && r.payload.aps.badge === 0), { message: 'badge reset' });

      // NO_REPLY can't silence an alarm: the thread stays, is flagged, and pushes its own text.
      requests.length = 0;
      const quiet = await s.api('POST', '/api/runs', { bot: 'brief', text: 'SAY:NO_REPLY', title: '🚨 HEARTBEAT STOPPED: CUSTOMER ALARMS ARE OFF', source: 'schedule' });
      assert.notDeepEqual(await settled(s, quiet.body.threadId), { deleted: true });
      await waitFor(() => requests.some((r) => r.payload.aps.alert), { message: 'NO_REPLY alarm push' });
      assert.equal(requests.find((r) => r.payload.aps.alert).payload.aps.alert.title, '🚨 HEARTBEAT STOPPED: CUSTOMER ALARMS ARE OFF');
      const flagged = (await s.api('GET', `/api/threads/${quiet.body.threadId}`)).body;
      assert.equal(flagged.thread.needsYou, true);
      // No reply is stored, so an activity line records why the thread is flagged (and leaves the preview alone).
      const line = flagged.messages.at(-1);
      assert.deepEqual([line.role, line.meta.flaggedBy, line.text], ['activity', 'alarm', 'Flagged for Alex by the alarm (the bot replied NO_REPLY)']);
      assert.equal(flagged.thread.preview, flagged.messages[0].text);
      await s.api('PATCH', `/api/threads/${quiet.body.threadId}`, { unread: false, needsYou: false });
      await waitFor(() => requests.some((r) => !r.payload.aps.alert && r.payload.aps.badge === 0), { message: 'badge reset 2' });

      requests.length = 0;
      const fromOwner = await s.api('POST', '/api/threads', { bot: 'brief', text: 'SAY:ok', title: '🚨 CUSTOMERS BROKEN: TEST' });
      await settled(s, fromOwner.body.id);
      await new Promise((r) => setTimeout(r, 300));
      assert.equal(requests.filter((r) => r.payload.aps.alert).length, 0, 'no push for a Alex thread with an alarm-like title');
    });

    test('a later heartbeat turn on an alarm thread flags Alex again, a later Alex turn does not', async () => {
      const title = '🚨 CUSTOMERS BROKEN: NORTHWIND ORDER FEED';
      const first = await s.api('POST', '/api/runs', { bot: 'brief', text: 'SAY:🚨 first', title, source: 'heartbeat' });
      await settled(s, first.body.threadId);
      await s.api('PATCH', `/api/threads/${first.body.threadId}`, { unread: false, needsYou: false });
      requests.length = 0;
      // The next hourly run continues the same thread: still flagged, and pushes.
      await s.api('POST', '/api/runs', { bot: 'brief', text: 'SAY:Still failing', source: 'heartbeat', threadId: first.body.threadId });
      const again = await settled(s, first.body.threadId);
      assert.equal(again.thread.needsYou, true, 'a heartbeat continuation is an alarm turn');
      assert.equal(again.messages.at(-1).meta.flaggedBy, 'alarm');
      await waitFor(() => requests.some((r) => r.payload.aps.alert), { message: 'continuation push' });
      // A heartbeat NO_REPLY keeps the thread and flags it too.
      await s.api('PATCH', `/api/threads/${first.body.threadId}`, { unread: false, needsYou: false });
      await s.api('POST', '/api/runs', { bot: 'brief', text: 'SAY:NO_REPLY', source: 'heartbeat', threadId: first.body.threadId });
      const silent = await settled(s, first.body.threadId);
      assert.notDeepEqual(silent, { deleted: true });
      assert.equal(silent.thread.needsYou, true);
      await s.api('PATCH', `/api/threads/${first.body.threadId}`, { unread: false, needsYou: false });
      await s.api('POST', `/api/threads/${first.body.threadId}/messages`, { text: 'SAY:Thanks' });
      const reply = await settled(s, first.body.threadId);
      assert.equal(reply.thread.needsYou, false);
    });

    test('a heartbeat run on an archived alarm thread unarchives it, a Alex thread stays archived', async () => {
      const run = await s.api('POST', '/api/runs', { bot: 'brief', text: 'SAY:🚨 down', title: '🚨 CUSTOMERS BROKEN: A', source: 'heartbeat' });
      await settled(s, run.body.threadId);
      await s.api('PATCH', `/api/threads/${run.body.threadId}`, { archived: true, needsYou: false });
      requests.length = 0;
      await s.api('POST', '/api/runs', { bot: 'brief', text: 'SAY:Still down', source: 'heartbeat', threadId: run.body.threadId, title: '🚨 CUSTOMERS BROKEN: A AND B' });
      const back = await settled(s, run.body.threadId);
      assert.equal(back.thread.archived, false);
      assert.equal(back.thread.title, '🚨 CUSTOMERS BROKEN: A AND B');
      assert.equal(back.thread.needsYou, true);
      await waitFor(() => requests.some((r) => r.payload.aps.alert), { message: 'push after unarchive' });
      // Not an alarm: stays archived.
      const plain = await s.api('POST', '/api/runs', { bot: 'brief', text: 'SAY:ok', title: 'Daily brief', source: 'heartbeat' });
      await settled(s, plain.body.threadId);
      await s.api('PATCH', `/api/threads/${plain.body.threadId}`, { archived: true });
      await s.api('POST', '/api/runs', { bot: 'brief', text: 'SAY:ok again', source: 'heartbeat', threadId: plain.body.threadId });
      assert.equal((await settled(s, plain.body.threadId)).thread.archived, true);
    });

    test('a quiet heartbeat message in an alarm thread flags and pushes only when its reply asks', async () => {
      const first = await s.api('POST', '/api/runs', { bot: 'brief', text: 'SAY:🚨 first', title: '🚨 CUSTOMERS BROKEN: QUIET REPEAT', source: 'heartbeat' });
      const id = first.body.threadId;
      await settled(s, id);
      const alerts = () => requests.filter((r) => r.payload.aps.alert);
      const quietRun = (text, extra = {}) => s.api('POST', '/api/runs', { bot: 'brief', text, source: 'heartbeat', threadId: id, quiet: true, ...extra });

      // Quiet needs a thread, and a boolean.
      assert.equal((await s.api('POST', '/api/runs', { bot: 'brief', text: 'SAY:x', source: 'heartbeat', quiet: true })).status, 400);
      assert.equal((await quietRun('SAY:x', { quiet: 'yes' })).status, 400);

      await s.api('PATCH', `/api/threads/${id}`, { unread: false, needsYou: false });
      requests.length = 0;
      const sent = await quietRun('SAY:Lead is on it, nothing new');
      assert.equal(sent.status, 200);
      const calm = await settled(s, id);
      assert.equal(calm.thread.needsYou, false, 'a quiet repeat is not an alarm turn');
      assert.equal(calm.messages.findLast((m) => m.role === 'assistant').meta.flaggedBy, undefined);
      assert.equal(calm.messages.find((m) => m.id === sent.body.messageId).meta.quiet, true);
      await new Promise((r) => setTimeout(r, 300));
      assert.equal(alerts().length, 0, 'no push for a quiet repeat');

      await s.api('PATCH', `/api/threads/${id}`, { needsYou: true });
      requests.length = 0;
      await quietRun('SAY:Still on it');
      assert.equal((await settled(s, id)).thread.needsYou, true, 'the earlier flag is kept');
      await new Promise((r) => setTimeout(r, 300));
      assert.equal(alerts().length, 0, 'a kept flag does not push again');

      // 3. NO_REPLY keeps the thread, flags nothing, pushes nothing.
      await s.api('PATCH', `/api/threads/${id}`, { unread: false, needsYou: false });
      requests.length = 0;
      await quietRun('SAY:NO_REPLY');
      const silent = await settled(s, id);
      assert.notDeepEqual(silent, { deleted: true });
      assert.equal(silent.thread.needsYou, false);
      await new Promise((r) => setTimeout(r, 300));
      assert.equal(alerts().length, 0);

      await quietRun('SAY:Needs a login from you\nNEEDS_OWNER');
      const asked = await settled(s, id);
      assert.equal(asked.thread.needsYou, true);
      assert.equal(asked.messages.findLast((m) => m.role === 'assistant').meta.flaggedBy, 'NEEDS_OWNER');
      await waitFor(() => alerts().length >= 1, { message: 'quiet reply with NEEDS_OWNER pushes' });
      assert.equal(alerts()[0].payload.aps.alert.title, '🚨 CUSTOMERS BROKEN: QUIET REPEAT');

      // 5. FAILED: still flags.
      await s.api('PATCH', `/api/threads/${id}`, { unread: false, needsYou: false });
      requests.length = 0;
      await quietRun('SAY:FAILED: could not reach the lead');
      assert.equal((await settled(s, id)).thread.needsYou, true);
      await waitFor(() => alerts().length >= 1, { message: 'quiet FAILED reply pushes' });

      // 6. A non-quiet heartbeat message is still a forced alarm.
      await s.api('PATCH', `/api/threads/${id}`, { unread: false, needsYou: false });
      requests.length = 0;
      await s.api('POST', '/api/runs', { bot: 'brief', text: 'SAY:Still failing, 4-hourly', source: 'heartbeat', threadId: id });
      const loud = await settled(s, id);
      assert.equal(loud.thread.needsYou, true);
      assert.equal(loud.messages.findLast((m) => m.role === 'assistant').meta.flaggedBy, 'alarm');
      await waitFor(() => alerts().length >= 1, { message: 'non-quiet repeat pushes' });
    });

    test('a quiet heartbeat message does not unarchive an alarm thread, unless its reply asks for Alex', async () => {
      const run = await s.api('POST', '/api/runs', { bot: 'brief', text: 'SAY:🚨 down', title: '🚨 CUSTOMERS BROKEN: QUIET ARCHIVED', source: 'heartbeat' });
      const id = run.body.threadId;
      await settled(s, id);
      await s.api('PATCH', `/api/threads/${id}`, { archived: true, needsYou: false });
      requests.length = 0;
      await s.api('POST', '/api/runs', { bot: 'brief', text: 'SAY:Still down, lead on it', source: 'heartbeat', threadId: id, quiet: true });
      const calm = await settled(s, id);
      assert.deepEqual([calm.thread.archived, calm.thread.needsYou], [true, false], 'stays archived and unflagged');
      await new Promise((r) => setTimeout(r, 300));
      assert.equal(requests.filter((r) => r.payload.aps.alert).length, 0);
      await s.api('POST', '/api/runs', { bot: 'brief', text: 'SAY:New diagnosis, needs you\nNEEDS_OWNER', source: 'heartbeat', threadId: id, quiet: true });
      const back = await settled(s, id);
      assert.deepEqual([back.thread.archived, back.thread.needsYou], [false, true]);
      await waitFor(() => requests.some((r) => r.payload.aps.alert), { message: 'push after a quiet reply asked' });
      // A non-quiet message into an archived thread unarchives it as before (covered above)
    });

    test("a quiet message read in the same turn as a lead's report keeps the quiet rules", async () => {
      const alerts = () => requests.filter((r) => r.payload.aps.alert);
      const starts = (id) => s.calls().filter((c) => c.event === 'start' && c.env.PINGU_THREAD_ID === id).length;
      const run = await s.api('POST', '/api/runs', { bot: 'brief', text: 'SAY:🚨 first', title: '🚨 CUSTOMERS BROKEN: MIXED', source: 'heartbeat' });
      const id = run.body.threadId;
      await settled(s, id);
      await waitFor(() => alerts().length >= 1, { message: "the opening alarm's push" }); // so it can't land inside the checks below
      await new Promise((r) => setTimeout(r, 300)); // (it goes to every registered device)
      let n = 0;
      // A quiet repeat whose turn also reads another message at a tool boundary (INTERJECT): one turn, two messages. `later` is that
      // message's source and text; its SAY text joins the reply.
      const mixed = async (first, later) => {
        const gate = join(s.root, `mixed-gate-${++n}`);
        await waitFor(() => s.pingu.runner.active.size === 0, { message: 'the last process to exit' }); // a new process, so the second message joins this turn
        const before = starts(id);
        await s.api('POST', '/api/runs', { bot: 'brief', text: `INTERJECT GATE:${gate} SAY:${first}`, source: 'heartbeat', threadId: id, quiet: true });
        await waitFor(() => starts(id) > before, { message: 'claude to start' });
        await s.api('POST', '/api/runs', { bot: 'brief', threadId: id, text: later.text, source: later.source });
        await waitFor(() => s.calls().some((c) => c.event === 'received' && c.text.includes(later.text)), { message: 'claude to receive the second message' });
        writeFileSync(gate, 'open');
        return settled(s, id);
      };

      // The earlier push's flag stays and nothing is pushed.
      await s.api('PATCH', `/api/threads/${id}`, { needsYou: true, unread: false });
      requests.length = 0;
      const calm = await mixed('Lead is on it', { source: 'bot:acme-lead', text: 'SAY:report noted' });
      assert.equal(calm.messages.findLast((m) => m.role === 'assistant').text, 'Lead is on it\nreport noted', 'both messages were answered by one turn');
      assert.equal(calm.thread.needsYou, true, 'the flag set by the earlier push is kept');
      await new Promise((r) => setTimeout(r, 300));
      assert.equal(alerts().length, 0, 'and nothing is pushed');

      await s.api('PATCH', `/api/threads/${id}`, { archived: true, needsYou: false });
      requests.length = 0;
      const quiet = await mixed('Still on it', { source: 'bot:acme-lead', text: 'SAY:another report' });
      assert.deepEqual([quiet.thread.archived, quiet.thread.needsYou], [true, false]);
      const back = await mixed('New ask', { source: 'bot:acme-lead', text: 'SAY:NEEDS_OWNER' });
      assert.deepEqual([back.thread.archived, back.thread.needsYou], [false, true]);
      await waitFor(() => alerts().length >= 1, { message: 'a push for a mixed turn whose reply asks' });
    });

    test("an alarm push is recorded on the thread (lastAlertAt), including a quiet repeat's push, and a quiet repeat that doesn't ask leaves it", async () => {
      const alerts = () => requests.filter((r) => r.payload.aps.alert);
      const at = async (id) => (await s.api('GET', `/api/threads/${id}`)).body.thread.lastAlertAt;
      const run = await s.api('POST', '/api/runs', { bot: 'brief', text: 'SAY:🚨 first', title: '🚨 CUSTOMERS BROKEN: LAST ALERT', source: 'heartbeat' });
      const id = run.body.threadId;
      await settled(s, id);
      await waitFor(async () => (await at(id)) != null, { message: "the opening alarm's lastAlertAt" });
      const t0 = await at(id);
      assert.ok(!Number.isNaN(Date.parse(t0)), 'an ISO time');
      await new Promise((r) => setTimeout(r, 300));
      requests.length = 0;
      await s.api('POST', '/api/runs', { bot: 'brief', text: 'SAY:Lead is on it', source: 'heartbeat', threadId: id, quiet: true });
      await settled(s, id);
      await new Promise((r) => setTimeout(r, 300));
      assert.equal(alerts().length, 0);
      assert.equal(await at(id), t0, 'a quiet repeat that does not ask changes nothing');
      await s.api('POST', '/api/runs', { bot: 'brief', text: 'SAY:Needs a login from you\nNEEDS_OWNER', source: 'heartbeat', threadId: id, quiet: true });
      await settled(s, id);
      await waitFor(() => alerts().length >= 1, { message: 'the quiet reply that asks pushes' });
      await waitFor(async () => (await at(id)) !== t0, { message: 'lastAlertAt moves with that push' });
      assert.ok(Date.parse(await at(id)) > Date.parse(t0));
      // A non-alarm thread has none.
      const plain = await s.api('POST', '/api/threads', { bot: 'brief', text: 'SAY:Done\nNEEDS_OWNER' });
      await settled(s, plain.body.id);
      assert.equal(await at(plain.body.id), null);
    });

    test('a restart-continued quiet turn on an alarm thread stays quiet: no flag, no push unless the reply asks', async () => {
      const alerts = () => requests.filter((r) => r.payload.aps.alert);
      const run = await s.api('POST', '/api/runs', { bot: 'brief', text: 'SAY:🚨 first', title: '🚨 CUSTOMERS BROKEN: CONTINUED', source: 'heartbeat' });
      const id = run.body.threadId;
      await settled(s, id);
      await waitFor(() => alerts().some((r) => r.payload.threadId === id), { message: "the opening alarm's push" });
      await new Promise((r) => setTimeout(r, 300));
      const { store, runner } = s.pingu;
      // The server restarted in the middle of an hourly quiet repeat. The fake claude's reply comes from a SAY: in the prompt, which the
      // real continuation text doesn't have, so the queued continuation's text is swapped for `reply` (its meta, the point here, is untouched).
      const cutOff = async (reply) => {
        await s.api('PATCH', `/api/threads/${id}`, { unread: false, needsYou: false });
        requests.length = 0;
        const first = store.addMessage({ threadId: id, role: 'user', text: reply, meta: { source: 'heartbeat', quiet: true }, pending: false });
        store.updateThread(id, { status: 'running', runSource: 'heartbeat', runContinues: 0, runFirstId: first.id });
        assert.equal(runner.continueInterrupted(id), true);
        const queued = store.getMessages(id).filter((m) => m.role === 'user').at(-1);
        store.db.prepare('UPDATE messages SET text = ? WHERE id = ?').run(reply, queued.id);
        runner.kick();
        return settled(s, id);
      };
      const calm = await cutOff('SAY:Lead is on it, nothing new');
      const continuation = calm.messages.findLast((m) => m.role === 'user');
      assert.equal(continuation.meta.quiet, true, 'the continuation is quiet');
      assert.equal(calm.thread.needsYou, false, 'a quiet continuation is not an alarm turn');
      assert.equal(calm.messages.findLast((m) => m.role === 'assistant').meta.flaggedBy, undefined);
      await new Promise((r) => setTimeout(r, 300));
      assert.equal(alerts().length, 0, 'no push');
      const asked = await cutOff('SAY:Needs a login from you\nNEEDS_OWNER');
      assert.equal(asked.thread.needsYou, true);
      assert.equal(asked.messages.findLast((m) => m.role === 'assistant').meta.flaggedBy, 'NEEDS_OWNER');
      await waitFor(() => alerts().length >= 1, { message: 'a continued quiet reply that asks pushes' });
    });

    test('POST /api/threads/:id/notes adds a model-free message, alerts or resolves', async () => {
      const title = '🚨 CUSTOMERS BROKEN: NOTES';
      const run = await s.api('POST', '/api/runs', { bot: 'brief', text: 'SAY:🚨 down', title, source: 'heartbeat' });
      await settled(s, run.body.threadId);
      const id = run.body.threadId;
      const path = `/api/threads/${id}/notes`;
      assert.equal((await s.api('POST', '/api/threads/nope/notes', { text: 'x' })).status, 404);
      assert.equal((await s.api('POST', path, { text: '' })).status, 400);
      assert.equal((await s.api('POST', path, {})).status, 400);
      assert.equal((await s.api('POST', path, { text: 'x', alert: true, resolve: true })).status, 400);
      assert.equal((await s.api('POST', path, { text: 'x', title: 3 })).status, 400);
      assert.equal((await s.api('POST', path, { text: 'x' }, { 'Tailscale-User-Login': 'alex@example.com' })).status, 403, 'local scripts only');

      await waitFor(() => requests.filter((r) => r.payload.aps.alert && r.payload.threadId === id).length >= 2, { message: "the run's alarm push" });
      await s.api('PATCH', `/api/threads/${id}`, { unread: false, needsYou: false });
      requests.length = 0;
      const before = (await s.api('GET', `/api/threads/${id}`)).body.messages.length;
      const plain = await s.api('POST', path, { text: 'Still failing at the 10:00 check' });
      assert.equal(plain.status, 200);
      assert.equal(plain.body.unread, true);
      assert.equal(plain.body.needsYou, false);
      assert.equal(plain.body.preview, 'Still failing at the 10:00 check');
      const got = (await s.api('GET', `/api/threads/${id}`)).body;
      assert.equal(got.messages.length, before + 1);
      assert.deepEqual([got.messages.at(-1).role, got.messages.at(-1).meta.source, got.messages.at(-1).meta.flaggedBy], ['assistant', 'note', undefined]);
      assert.equal(got.thread.status, 'idle');
      await new Promise((r) => setTimeout(r, 300));
      assert.equal(requests.filter((r) => r.payload.aps.alert).length, 0, 'a plain note never pushes');

      // An alert note on an archived thread: unarchives, flags, renames, pushes as an alarm.
      await s.api('PATCH', `/api/threads/${id}`, { archived: true, unread: false, needsYou: false });
      requests.length = 0;
      const alert = await s.api('POST', path, { text: 'Still broken: feed. Waiting on Q41.', alert: true, title: '🚨 CUSTOMERS BROKEN: NOTES RENAMED' });
      assert.equal(alert.status, 200);
      assert.deepEqual([alert.body.archived, alert.body.needsYou, alert.body.title], [false, true, '🚨 CUSTOMERS BROKEN: NOTES RENAMED']);
      assert.equal((await s.api('GET', `/api/threads/${id}`)).body.messages.at(-1).meta.flaggedBy, 'alarm');
      await waitFor(() => requests.some((r) => r.payload.aps.alert), { message: 'note alert push' });
      assert.equal(requests.find((r) => r.payload.aps.alert).payload.aps.alert.title, '🚨 CUSTOMERS BROKEN: NOTES RENAMED');

      // Resolve: clears needsYou, no alert.
      requests.length = 0;
      const resolved = await s.api('POST', path, { text: 'Fixed: feed works again.', resolve: true });
      assert.equal(resolved.body.needsYou, false);
      await new Promise((r) => setTimeout(r, 300));
      assert.equal(requests.filter((r) => r.payload.aps.alert).length, 0, 'a resolve note never pushes an alert');

      // It works while the thread is running, and never starts a run.
      const busy = await s.api('POST', '/api/threads', { bot: 'brief', text: 'SLEEP:3000' });
      await waitFor(async () => (await s.api('GET', `/api/threads/${busy.body.id}`)).body.thread.status === 'running');
      const during = await s.api('POST', `/api/threads/${busy.body.id}/notes`, { text: 'a note while running' });
      assert.equal(during.status, 200);
      assert.equal(during.body.status, 'running');
      await s.api('POST', `/api/threads/${busy.body.id}/stop`);
    });

    test('a Fixed (resolve) note posted while an alarm run is going is not re-flagged by that run, unless the reply fails or asks a question card', async () => {
      const first = await s.api('POST', '/api/runs', { bot: 'brief', text: 'SAY:🚨 first', title: '🚨 CUSTOMERS BROKEN: RACE', source: 'heartbeat' });
      const id = first.body.threadId;
      await settled(s, id);
      const card = '```question\n{"id": "Q?1", "title": "Restart it?", "options": [{"text": "Yes, restart", "recommended": true}, {"text": "No, leave it"}]}\n```';
      const cases = [
        ['SLEEP:1500 SAY:Still failing', false, 'the resolve note wins over the forced alarm flag'],
        ['SLEEP:1500 SAY:Fixed it, thanks\nNEEDS_OWNER', false, "the resolve note wins over the run's own NEEDS_OWNER"],
        ['SLEEP:1500 SAY:FAILED: the lead could not be reached\nNEEDS_OWNER', true, 'a FAILED: reply still flags'],
        [`SLEEP:1500 SAY:Fixed, one question\n\n${card} END_SAY`, true, 'a question card still flags'],
      ];
      for (const [reply, flagged, why] of cases) {
        await s.api('PATCH', `/api/threads/${id}`, { unread: false, needsYou: false });
        await s.api('POST', '/api/runs', { bot: 'brief', text: reply, source: 'heartbeat', threadId: id });
        await waitFor(async () => (await s.api('GET', `/api/threads/${id}`)).body.thread.status === 'running');
        const note = await s.api('POST', `/api/threads/${id}/notes`, { text: 'Fixed: race works again.', resolve: true });
        assert.equal(note.status, 200);
        const got = (await s.api('GET', `/api/threads/${id}`)).body;
        assert.equal(got.messages.at(-1).meta.resolve, true, 'the resolve note is marked');
        const done = await settled(s, id);
        assert.equal(done.thread.needsYou, flagged, why);
        if (!flagged) assert.equal(done.messages.findLast((m) => m.role === 'assistant').meta.flaggedBy, undefined, 'and the reply is not marked as flagged');
      }
      // A later heartbeat turn, after the resolve note, is an alarm turn again.
      await s.api('PATCH', `/api/threads/${id}`, { unread: false, needsYou: false });
      requests.length = 0;
      await s.api('POST', '/api/runs', { bot: 'brief', text: 'SAY:Back again', source: 'heartbeat', threadId: id });
      assert.equal((await settled(s, id)).thread.needsYou, true);
      await waitFor(() => requests.some((r) => r.payload.aps.alert), { message: 'alarm push after the resolve note' });
    });

    test('an alert is skipped if the thread is resolved before it goes out', async () => {
      requests.length = 0;
      s.pingu.notifier.pushDelayMs = 400;
      try {
        const created = await s.api('POST', '/api/threads', { bot: 'brief', text: 'SAY:seen already\nNEEDS_OWNER' });
        await settled(s, created.body.id);
        await s.api('PATCH', `/api/threads/${created.body.id}`, { unread: false, needsYou: false });
        await new Promise((r) => setTimeout(r, 700));
        assert.equal(requests.filter((r) => r.payload.aps.alert).length, 0);
      } finally {
        s.pingu.notifier.pushDelayMs = 50;
      }
    });

    test('child threads never push; their parent does when its reaction needs Alex', async () => {
      const parent = await s.api('POST', '/api/threads', { bot: 'brief', text: 'SAY:ok', title: 'CoS' });
      await settled(s, parent.body.id);
      await s.api('PATCH', `/api/threads/${parent.body.id}`, { unread: false });
      await new Promise((r) => setTimeout(r, 200));
      requests.length = 0;
      const child = await s.api('POST', '/api/runs', { bot: 'acme-lead', text: 'SAY:SAY:Need a yes\nNEEDS_OWNER', source: 'bot:brief', parentThreadId: parent.body.id });
      await settled(s, child.body.threadId);
      await waitFor(() => requests.some((r) => r.payload.threadId === parent.body.id), { message: 'parent alert' });
      assert.ok(!requests.some((r) => r.payload.threadId === child.body.threadId));
    });

    test('local test push reports what APNs returned', async () => {
      requests.length = 0;
      const res = await s.api('POST', '/api/push/test', {});
      assert.equal(res.body.configured, true);
      assert.deepEqual(res.body.results.map((r) => [r.platform, r.status]).sort(), [['ios', 200], ['macos', 200]]);
      assert.deepEqual(requests[0].payload.aps.alert, { title: 'Pingu', body: 'Push notifications are working' });
      assert.equal((await s.api('POST', '/api/push/test', {}, { 'Tailscale-User-Login': 'alex@example.com' })).status, 403);
    });

    test('test push with a bot id uses the current bot name; unknown bots 404', async () => {
      const botsFile = join(s.dataDir, 'bots.json');
      const bots = JSON.parse(readFileSync(botsFile, 'utf8'));
      bots.brief.name = 'Renamed Brief';
      writeFileSync(botsFile, JSON.stringify(bots));
      requests.length = 0;
      const res = await s.api('POST', '/api/push/test', { bot: 'brief' });
      assert.equal(res.body.configured, true);
      assert.deepEqual(requests[0].payload.aps.alert, { title: 'Renamed Brief', body: 'Push notifications are working' });
      assert.equal((await s.api('POST', '/api/push/test', { bot: 'nobody' })).status, 404);
      assert.equal((await s.api('POST', '/api/push/test', { bot: 'nobody' }, { 'Tailscale-User-Login': 'alex@example.com' })).status, 403);
    });
  });

  // The Mac app says it is in use: alerts go to it alone and wait for the iPhone (API.md, "Mac presence").
  describe('mac presence', () => {
    const ios = token('a1');
    const mac = token('a2');
    const cfg = () => ({ apns: apnsConfig, pushDelayMs: 50, badgeDelayMs: 50, presenceCheckMs: 50, presenceTtlMs: 60_000, quietReplyMs: 0 }); // apnsConfig is set in before()
    let m;
    const alerts = () => requests.filter((r) => r.payload.aps.alert);
    const presence = (state, t = mac) => m.api('POST', '/api/presence', { token: t, state });
    const held = async () => (await m.api('GET', '/api/presence')).body.held;
    const quiet = (ms = 300) => new Promise((r) => setTimeout(r, ms));
    // A thread that ends needsYou and unread.
    async function needsYou(text = 'SAY:Hi\nNEEDS_OWNER', extra = {}) {
      const created = await m.api('POST', '/api/threads', { bot: 'brief', text, ...extra });
      await settled(m, created.body.id);
      return created.body.id;
    }
    // Same, with the Mac present: resolves once the alert has gone to the Mac and the thread is held.
    async function heldThread(text, extra) {
      const id = await needsYou(text, extra);
      await waitFor(() => alerts().some((r) => r.token === mac && r.payload.threadId === id), { message: 'mac alert' });
      return id;
    }

    before(async () => {
      m = await startServer({ config: cfg() });
      await m.api('POST', '/api/devices', { token: ios, platform: 'ios', bundleId: 'org.example.pingu' });
      await m.api('POST', '/api/devices', { token: mac, platform: 'macos', bundleId: 'org.example.pingu.mac' });
    });
    after(() => m.close());

    test('the endpoint rejects unknown and iOS tokens (404) and bad bodies (400); the read side is local only', async () => {
      assert.equal((await presence('active', token('ff'))).status, 404);
      assert.equal((await presence('active', ios)).status, 404, 'only macos devices report presence');
      assert.equal((await presence('asleep')).status, 400);
      assert.equal((await presence('active', 'nothex')).status, 400);
      assert.equal((await presence('active')).status, 204);
      const view = (await m.api('GET', '/api/presence')).body;
      assert.equal(view.macPresent, true);
      assert.deepEqual(view.devices.map((d) => [d.platform, d.token, d.presence]), [['ios', `…${ios.slice(-6)}`, null], ['macos', `…${mac.slice(-6)}`, 'active']]);
      assert.equal((await m.api('GET', '/api/presence', null, { 'Tailscale-User-Login': 'alex@example.com' })).status, 403);
      assert.equal((await presence('away')).status, 204);
      assert.equal((await m.api('GET', '/api/presence')).body.macPresent, false);
    });

    test('Mac present: the Mac gets the alert, the iPhone a badge; away then sends the iPhone one alert, once', async () => {
      await presence('active');
      requests.length = 0;
      const id = await heldThread();
      await waitFor(() => requests.some((r) => r.token === ios && r.payload.aps.badge === 1), { message: 'ios badge' });
      await quiet();
      assert.deepEqual(alerts().map((r) => r.token), [mac]);
      const badge = requests.find((r) => r.token === ios && r.payload.aps.badge === 1);
      assert.deepEqual(badge.payload, { aps: { badge: 1 } });
      assert.equal(badge.headers['apns-priority'], '5');
      assert.deepEqual(await held(), [id]);

      requests.length = 0;
      await presence('away');
      await waitFor(() => alerts().length >= 1, { message: 'released alert' });
      await quiet();
      assert.deepEqual(alerts().map((r) => [r.token, r.payload.threadId, r.headers['apns-collapse-id']]), [[ios, id, id]]);
      assert.equal(alerts()[0].payload.aps.alert.title, 'Brief needs you');
      assert.deepEqual(await held(), []);

      requests.length = 0;
      await presence('away');
      await quiet();
      assert.equal(requests.length, 0, 'a second away sends nothing');
      await m.api('PATCH', `/api/threads/${id}`, { unread: false, needsYou: false });
    });

    test('held threads read or resolved on the Mac are dropped, not sent', async () => {
      await presence('active');
      const read = await heldThread();
      const resolved = await heldThread();
      await m.api('PATCH', `/api/threads/${read}`, { unread: false });
      await m.api('PATCH', `/api/threads/${resolved}`, { needsYou: false });
      requests.length = 0;
      await presence('away');
      await waitFor(async () => (await held()).length === 0, { message: 'held cleared' });
      await quiet();
      assert.equal(alerts().length, 0);
      await m.api('PATCH', `/api/threads/${read}`, { needsYou: false });
    });

    test('several held threads become one summary alert with the pingu-held collapse id', async () => {
      await presence('active');
      const first = await heldThread('SAY:one\nNEEDS_OWNER', { title: 'First' });
      const second = await heldThread('SAY:two\nNEEDS_OWNER', { title: 'Second' });
      requests.length = 0;
      await presence('away');
      await waitFor(() => alerts().length >= 1, { message: 'summary alert' });
      await quiet();
      assert.equal(alerts().length, 1);
      const [summary] = alerts();
      assert.equal(summary.token, ios);
      assert.equal(summary.headers['apns-collapse-id'], 'pingu-held');
      assert.equal(summary.payload.aps.alert.title, '2 threads need you');
      assert.equal(summary.payload.aps.alert.body, 'Brief: Second · Brief: First');
      assert.equal(summary.payload.aps['thread-id'], 'pingu-held');
      assert.equal(summary.payload.aps.badge, 2);
      assert.equal(summary.payload.threadId, second, 'opens the most recently held thread');
      assert.ok(!('bot' in summary.payload), 'the summary is about several threads, so it has no bot');
      for (const id of [first, second]) await m.api('PATCH', `/api/threads/${id}`, { unread: false, needsYou: false });
    });

    test('an alarm thread goes to every device even with the Mac present', async () => {
      await presence('active');
      requests.length = 0;
      const run = await m.api('POST', '/api/runs', { bot: 'brief', text: 'SAY:Sign-in is down', title: '🚨 CUSTOMERS BROKEN: SIGN-IN', source: 'heartbeat' });
      await settled(m, run.body.threadId);
      await waitFor(() => alerts().length >= 2, { message: 'alarm to both' });
      assert.deepEqual(alerts().map((r) => r.token).sort(), [ios, mac]);
      assert.deepEqual(await held(), []);
      await m.api('PATCH', `/api/threads/${run.body.threadId}`, { unread: false, needsYou: false });
      await presence('away');
    });

    test('a Mac that stops heartbeating counts as away once the TTL passes', async () => {
      await presence('active');
      const id = await heldThread();
      requests.length = 0;
      m.pingu.store.setDevicePresence(mac, 'active', new Date(Date.now() - 120_000).toISOString()); // older than the 60 s TTL
      await waitFor(() => alerts().length >= 1, { message: 'released by TTL' });
      assert.deepEqual(alerts().map((r) => [r.token, r.payload.threadId]), [[ios, id]]);
      await m.api('PATCH', `/api/threads/${id}`, { unread: false, needsYou: false });
      await presence('away');
    });

    test('deleting a held thread clears its held row', async () => {
      await presence('active');
      const id = await needsYou();
      await waitFor(async () => (await held()).length === 1, { message: 'held' });
      await m.api('DELETE', `/api/threads/${id}`);
      assert.deepEqual(await held(), []);
      await presence('away');
    });

    test('a Mac whose alert APNs refuses does not hold the iPhone alert', async () => {
      const bad = token('dd');
      const f = await startServer({ config: cfg() });
      try {
        await f.api('POST', '/api/devices', { token: ios, platform: 'ios', bundleId: 'org.example.pingu' });
        await f.api('POST', '/api/devices', { token: bad, platform: 'macos', bundleId: 'org.example.pingu.mac' });
        await f.api('POST', '/api/presence', { token: bad, state: 'active' });
        requests.length = 0;
        const created = await f.api('POST', '/api/threads', { bot: 'brief', text: 'SAY:Hi\nNEEDS_OWNER' });
        await settled(f, created.body.id);
        await waitFor(() => alerts().some((r) => r.token === ios), { message: 'ios alert' });
        await quiet();
        assert.deepEqual(alerts().filter((r) => r.token === ios).map((r) => r.payload.threadId), [created.body.id], 'exactly once');
        assert.deepEqual(f.pingu.store.heldAlerts(), []);
      } finally {
        await f.close();
      }
    });

    test('an alert for a held thread after the Mac lapsed goes out once, not again from the release check', async () => {
      const f = await startServer({ config: { ...cfg(), presenceCheckMs: 60_000 } }); // no check runs during the test
      try {
        await f.api('POST', '/api/devices', { token: ios, platform: 'ios', bundleId: 'org.example.pingu' });
        await f.api('POST', '/api/devices', { token: mac, platform: 'macos', bundleId: 'org.example.pingu.mac' });
        await f.api('POST', '/api/presence', { token: mac, state: 'active' });
        const created = await f.api('POST', '/api/threads', { bot: 'brief', text: 'SAY:Hi\nNEEDS_OWNER' });
        const id = created.body.id;
        await settled(f, id);
        await waitFor(() => alerts().some((r) => r.token === mac && r.payload.threadId === id), { message: 'mac alert' });
        const other = await f.api('POST', '/api/threads', { bot: 'brief', text: 'SAY:Two\nNEEDS_OWNER' });
        await settled(f, other.body.id);
        await waitFor(() => f.pingu.store.heldAlerts().length === 2, { message: 'both held' });
        requests.length = 0;
        f.pingu.store.setDevicePresence(mac, 'active', new Date(Date.now() - 120_000).toISOString()); // lapsed
        await f.api('POST', `/api/threads/${id}/messages`, { text: 'SAY:Again\nNEEDS_OWNER' });
        await settled(f, id);
        await waitFor(() => alerts().filter((r) => r.token === ios).length >= 2, { message: 'ios alerts' });
        await quiet();
        const toIos = alerts().filter((r) => r.token === ios);
        assert.deepEqual(toIos.map((r) => r.payload.threadId).sort(), [id, other.body.id].sort(), 'each thread once; the other was released without waiting for the check');
        assert.deepEqual(f.pingu.store.heldAlerts(), []);
      } finally {
        await f.close();
      }
    });

    // The held rows and the Mac's last heartbeat live in the database, so a restart neither loses nor repeats them.
    for (const [name, ageMs, released] of [['stale presence releases', 120_000, true], ['fresh presence keeps holding', 1000, false]]) {
      test(`restart: ${name} held alerts`, async () => {
        const first = await startServer({ config: cfg() });
        let second;
        try {
          await first.api('POST', '/api/devices', { token: ios, platform: 'ios', bundleId: 'org.example.pingu' });
          await first.api('POST', '/api/devices', { token: mac, platform: 'macos', bundleId: 'org.example.pingu.mac' });
          await first.api('POST', '/api/presence', { token: mac, state: 'active' });
          const created = await first.api('POST', '/api/threads', { bot: 'brief', text: 'SAY:Hi\nNEEDS_OWNER' });
          await settled(first, created.body.id);
          await waitFor(() => alerts().some((r) => r.token === mac && r.payload.threadId === created.body.id), { message: 'mac alert' });
          const dbFile = first.config.dbFile;
          await first.pingu.close();
          // Age the Mac's last heartbeat while no server is running (a live one would release at once).
          const db = new Store(dbFile);
          db.setDevicePresence(mac, 'active', new Date(Date.now() - ageMs).toISOString());
          db.close();

          requests.length = 0;
          second = await startServer({ config: { ...cfg(), dbFile } });
          if (released) {
            await waitFor(() => alerts().length >= 1, { message: 'released after restart' });
            assert.deepEqual(alerts().map((r) => [r.token, r.payload.threadId]), [[ios, created.body.id]]);
            assert.equal(second.pingu.store.heldAlerts().length, 0);
          } else {
            await quiet();
            assert.equal(alerts().length, 0);
            assert.deepEqual(second.pingu.store.heldAlerts().map((h) => h.threadId), [created.body.id]);
          }
        } finally {
          await second?.close();
          rmSync(first.root, { recursive: true, force: true });
        }
      });
    }
  });

  describe('quiet replies', () => {
    const ios = token('a1');
    const mac = token('a2');
    const cfg = () => ({ apns: apnsConfig, pushDelayMs: 50, badgeDelayMs: 50, presenceCheckMs: 50, presenceTtlMs: 60_000 });
    const alerts = () => requests.filter((r) => r.payload.aps.alert);
    const pause = (ms = 300) => new Promise((r) => setTimeout(r, ms));
    let q;
    const backdate = (server, id, minutes) =>
      server.pingu.store.db
        .prepare(`UPDATE messages SET createdAt = ? WHERE threadId = ? AND role = 'user' AND json_extract(meta, '$.source') = 'steve'`)
        .run(new Date(Date.now() - minutes * 60_000).toISOString(), id);
    async function ownerThread(server, text, minutes, extra = {}) {
      const created = await server.api('POST', '/api/threads', { bot: 'brief', text, ...extra });
      backdate(server, created.body.id, minutes);
      await settled(server, created.body.id);
      return created.body.id;
    }

    before(async () => {
      q = await startServer({ config: cfg() });
      await q.api('POST', '/api/devices', { token: ios, platform: 'ios', bundleId: 'org.example.pingu' });
      await q.api('POST', '/api/devices', { token: mac, platform: 'macos', bundleId: 'org.example.pingu.mac' });
      await pause(400); // let the startup badge update go out
    });
    after(() => q.close());

    test('Alex wrote 3 minutes ago: every device gets a badge-only update, no alert, and the thread stays needsYou', async () => {
      requests.length = 0;
      const id = await ownerThread(q, 'SAY:Here you go\nNEEDS_OWNER', 3);
      await waitFor(() => requests.length >= 2, { message: 'badge pushes' });
      await pause();
      assert.equal(requests.length, 2, 'one badge per device, nothing else');
      assert.deepEqual(requests.map((r) => r.token).sort(), [ios, mac]);
      assert.ok(requests.every((r) => JSON.stringify(r.payload) === '{"aps":{"badge":1}}' && r.headers['apns-priority'] === '5' && r.headers['apns-expiration'] === '0'));
      assert.equal(alerts().length, 0);
      const { thread } = (await q.api('GET', `/api/threads/${id}`)).body;
      assert.deepEqual([thread.needsYou, thread.unread], [true, true]);
      await q.api('PATCH', `/api/threads/${id}`, { unread: false, needsYou: false });
    });

    test('Alex wrote 11 minutes ago: a normal alert with sound', async () => {
      requests.length = 0;
      const id = await ownerThread(q, 'SAY:Done\nNEEDS_OWNER', 11);
      await waitFor(() => alerts().length >= 2, { message: 'alerts' });
      assert.ok(alerts().every((r) => r.payload.aps.sound === 'default' && r.payload.threadId === id && r.headers['apns-priority'] === '10'));
      await q.api('PATCH', `/api/threads/${id}`, { unread: false, needsYou: false });
    });

    test('an alarm thread alerts even when Alex wrote a minute ago', async () => {
      const run = await q.api('POST', '/api/runs', { bot: 'brief', text: 'SAY:Down', title: '🚨 HEARTBEAT STOPPED: CHECKS ARE OFF', source: 'heartbeat' });
      await settled(q, run.body.threadId);
      await waitFor(() => alerts().some((r) => r.payload.threadId === run.body.threadId), { message: 'first alarm' });
      q.pingu.store.addMessage({ threadId: run.body.threadId, role: 'user', text: 'looking', meta: { source: 'steve' } });
      backdate(q, run.body.threadId, 1);
      requests.length = 0;
      await q.pingu.notifier.sendAlert(run.body.threadId, 'Still down');
      assert.equal(alerts().length, 2);
      assert.ok(alerts().every((r) => r.payload.aps['interruption-level'] === 'time-sensitive'));
      await q.api('PATCH', `/api/threads/${run.body.threadId}`, { unread: false, needsYou: false });
    });

    test('a FAILED: reply alerts even when Alex wrote a minute ago', async () => {
      requests.length = 0;
      const id = await ownerThread(q, 'SAY:FAILED: the build broke', 1);
      await waitFor(() => alerts().length >= 2, { message: 'failure alerts' });
      assert.ok(alerts().every((r) => r.payload.threadId === id && r.payload.aps.sound === 'default'));
      await q.api('PATCH', `/api/threads/${id}`, { unread: false, needsYou: false });
    });

    test("a restart's continuation doesn't count as Alex writing", async () => {
      const id = await ownerThread(q, 'SAY:Working\nNEEDS_OWNER', 30);
      await waitFor(() => alerts().some((r) => r.payload.threadId === id), { message: 'first alert' });
      q.pingu.store.addMessage({ threadId: id, role: 'user', text: 'continue', meta: { source: 'steve', autoContinue: 1 } });
      requests.length = 0;
      await q.pingu.notifier.sendAlert(id, 'Done after the restart');
      assert.equal(alerts().length, 2);
      await q.api('PATCH', `/api/threads/${id}`, { unread: false, needsYou: false });
    });

    test('CUSTOMERS BROKEN in the reply alerts even when Alex wrote a minute ago', async () => {
      requests.length = 0;
      const id = await ownerThread(q, 'SAY:Customers broken: CUSTOMERS BROKEN on sign-in\nNEEDS_OWNER', 1);
      await waitFor(() => alerts().length >= 2, { message: 'customers alerts' });
      await q.api('PATCH', `/api/threads/${id}`, { unread: false, needsYou: false });
    });

    test('Mac present and Alex wrote recently: nothing is held, and nothing is released when the Mac goes away', async () => {
      await q.api('POST', '/api/presence', { token: mac, state: 'active' });
      requests.length = 0;
      const id = await ownerThread(q, 'SAY:Hi\nNEEDS_OWNER', 2);
      await waitFor(() => requests.length >= 2, { message: 'badge pushes' });
      await pause();
      assert.equal(alerts().length, 0);
      assert.deepEqual(q.pingu.store.heldAlerts(), []);
      requests.length = 0;
      await q.api('POST', '/api/presence', { token: mac, state: 'away' });
      await pause();
      assert.equal(requests.length, 0, 'the away release sends nothing for a quiet thread');
      await q.api('PATCH', `/api/threads/${id}`, { unread: false, needsYou: false });
    });

    test('a thread held earlier is cleared when its next reply is quiet, and a held thread Alex then wrote in is dropped on release', async () => {
      await q.api('POST', '/api/presence', { token: mac, state: 'active' });
      const id = await ownerThread(q, 'SAY:First\nNEEDS_OWNER', 30);
      await waitFor(() => alerts().some((r) => r.token === mac && r.payload.threadId === id), { message: 'mac alert' });
      assert.deepEqual(q.pingu.store.heldAlerts().map((h) => h.threadId), [id]);
      requests.length = 0;
      await q.api('POST', `/api/threads/${id}/messages`, { text: 'SAY:Second\nNEEDS_OWNER' });
      await settled(q, id);
      await waitFor(() => q.pingu.store.heldAlerts().length === 0, { message: 'held row cleared' });
      await pause();
      assert.equal(alerts().length, 0);
      const other = await ownerThread(q, 'SAY:Other\nNEEDS_OWNER', 30);
      // Wait for the Mac's alert itself: the held row is written before it goes out.
      await waitFor(() => alerts().some((r) => r.token === mac && r.payload.threadId === other), { message: 'mac alert' });
      assert.ok(q.pingu.store.heldAlerts().some((h) => h.threadId === other), 'held');
      q.pingu.store.addMessage({ threadId: other, role: 'user', text: 'one more thing', meta: { source: 'steve' } });
      requests.length = 0;
      await q.api('POST', '/api/presence', { token: mac, state: 'away' });
      await waitFor(() => q.pingu.store.heldAlerts().length === 0, { message: 'released' });
      await pause();
      assert.equal(alerts().length, 0);
      for (const t of [id, other]) await q.api('PATCH', `/api/threads/${t}`, { unread: false, needsYou: false });
    });
  });
});
