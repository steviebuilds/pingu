import assert from 'node:assert/strict';
import { createHash } from 'node:crypto';
import { execFile } from 'node:child_process';
import { existsSync, mkdirSync, mkdtempSync, readFileSync, readdirSync, symlinkSync, writeFileSync } from 'node:fs';
import { createServer, request } from 'node:http';
import { connect } from 'node:net';
import { tmpdir } from 'node:os';
import { join } from 'node:path';
import { test } from 'node:test';
import { fileURLToPath } from 'node:url';
import { canonicalSegments, patternMatches } from '../boards.mjs';
import { documentPage, renderMarkdown, safeHref } from '../markdown.mjs';
import { boardBlock } from '../runner.mjs';
import { Store } from '../store.mjs';
import { DatabaseSync } from 'node:sqlite';
import { startServer, waitFor } from './helpers.mjs';

const PINGU_ARTIFACT = fileURLToPath(new URL('../../bin/pingu-artifact', import.meta.url));
const BASE = 'https://pingu-box.example.com:8443';
const ALLOW = ['/board', '/board/plan', '/board/data.json', '/board/events', '/board/boom', '/board/away', '/board/away2', '/board/out', '/board/x/**'];

function fakeUpstream() {
  const seen = [];
  const streams = new Set();
  const server = createServer((req, res) => {
    seen.push({ method: req.method, url: req.url, headers: req.headers });
    const path = req.url.split('?')[0];
    if (path === '/board/') {
      res.writeHead(302, { location: '/board/plan' });
      return res.end();
    }
    if (path === '/board/plan') {
      res.writeHead(200, { 'content-type': 'text/html; charset=utf-8', 'set-cookie': 'board=1', server: 'BoardServer/1.0' });
      return res.end('<!doctype html><title>Board</title><p>plan</p>');
    }
    if (path === '/board/data.json') {
      res.writeHead(200, { 'content-type': 'application/json', 'set-cookie': 'sid=upstream', server: 'BoardServer/1.0', 'x-secret': 'internal', 'cache-control': 'public, max-age=600' });
      return res.end('{"plan":[1,2,3]}');
    }
    if (path === '/board/events') {
      res.writeHead(200, { 'content-type': 'text/event-stream' });
      res.write('data: {"hello":1}\n\n');
      streams.add(res);
      req.on('close', () => streams.delete(res));
      return;
    }
    if (path === '/board/boom') {
      res.writeHead(500, { 'content-type': 'text/plain' });
      return res.end('Error: ENOENT /home/alex/private/board.json');
    }
    if (path === '/board/away') {
      res.writeHead(302, { location: `http://127.0.0.1:${server.apiPort}/api/health` });
      return res.end();
    }
    if (path === '/board/away2') {
      res.writeHead(302, { location: 'http://example.com/' });
      return res.end();
    }
    if (path === '/board/out') {
      res.writeHead(302, { location: '/other/' });
      return res.end();
    }
    res.writeHead(404, { 'content-type': 'text/plain' });
    res.end(`no such ${path} in /home/alex/board`);
  });
  return new Promise((resolve) => server.listen(0, '127.0.0.1', () => resolve({ server, seen, streams, port: server.address().port })));
}

function raw(port, { method = 'GET', path, headers = {} }) {
  return new Promise((resolve, reject) => {
    const req = request({ host: '127.0.0.1', port, method, path, headers, agent: false }, (res) => {
      let body = '';
      res.setEncoding('utf8');
      res.on('data', (c) => (body += c));
      res.on('end', () => resolve({ status: res.statusCode, headers: res.headers, body }));
    });
    req.on('error', reject);
    req.end();
  });
}

function rawLine(port, text) {
  return new Promise((resolve, reject) => {
    const socket = connect(port, '127.0.0.1', () => socket.write(text));
    let out = '';
    socket.setEncoding('utf8');
    socket.on('data', (c) => (out += c));
    socket.on('end', () => resolve(out));
    socket.on('error', reject);
    setTimeout(() => socket.end(), 500);
  });
}

const comparable = ({ status, headers, body }) => {
  const { date, connection, 'keep-alive': _k, ...rest } = headers;
  return { status, headers: rest, body };
};

async function setup(t, { sharing = true } = {}) {
  const up = await fakeUpstream();
  const logs = [];
  const original = { log: console.log, error: console.error, warn: console.warn };
  for (const name of ['log', 'error', 'warn']) {
    console[name] = (...args) => {
      logs.push(args.map((a) => (a instanceof Error ? `${a.stack} ${JSON.stringify(a)}` : typeof a === 'string' ? a : JSON.stringify(a))).join(' '));
    };
  }
  const s = await startServer({ config: { shareBaseUrl: sharing ? BASE : '', boardUpstreams: String(up.port) } });
  const sharePort = await s.pingu.listenShare(0);
  if (sharing) s.config.sharePort = sharePort;
  up.server.apiPort = new URL(s.url).port;
  t.after(async () => {
    Object.assign(console, original);
    for (const res of up.streams) res.destroy();
    up.server.closeAllConnections();
    await new Promise((r) => up.server.close(r));
    await s.close();
  });
  const board = async (body = {}) => {
    const res = await s.api('POST', '/api/artifacts', { kind: 'board', title: 'Northwind plan', upstream: `http://127.0.0.1:${up.port}/board/`, viewUrl: 'https://pingu-box.example.com:7471/board/plan', allow: ALLOW, shareable: true, ...body });
    assert.equal(res.status, 201, JSON.stringify(res.body));
    return res.body.artifact;
  };
  const doc = async (title = 'Plan', content = '# Plan\n\nThe **Northwind Bakery** plan.\n') => {
    const res = await s.api('POST', '/api/artifacts', { title, content });
    assert.equal(res.status, 201, JSON.stringify(res.body));
    return res.body.artifact;
  };
  const share = async (id, body = {}) => {
    const res = await s.api('POST', `/api/artifacts/${id}/shares`, body);
    assert.equal(res.status, 201, JSON.stringify(res.body));
    return { ...res.body, token: res.body.url.split('/s/')[1] };
  };
  const open = async (token, headers = {}) => {
    const res = await raw(sharePort, { path: `/s/${token}`, headers });
    if (res.status !== 303) return { res };
    const cookie = res.headers['set-cookie'][0];
    return { res, cookie, pair: cookie.split(';')[0], location: res.headers.location };
  };
  const get = (path, cookie, extra = {}) => raw(sharePort, { path, ...extra, headers: { ...(cookie ? { cookie } : {}), ...extra.headers } });
  return { s, up, sharePort, logs, board, doc, share, open, get };
}

test('a board registers with a loopback upstream on an allowed port, and nothing else', async (t) => {
  const { s, up, sharePort, board } = await setup(t);
  const made = await board();
  assert.deepEqual([made.kind, made.path, made.version, made.sha, made.size, made.upstream, made.shareable, made.activeShares], ['board', '', 1, '', 0, `http://127.0.0.1:${up.port}/board/`, true, 0]);
  const apiPort = new URL(s.url).port;
  s.config.boardUpstreams = `${up.port},${apiPort},${sharePort}`;
  const bad = [
    `http://example.com:${up.port}/x/`,
    `http://10.0.0.1:${up.port}/x/`,
    `http://169.254.169.254:${up.port}/x/`,
    `http://0.0.0.0:${up.port}/x/`,
    `http://127.0.0.2:${up.port}/x/`,
    `https://127.0.0.1:${up.port}/x/`,
    `http://user:pw@127.0.0.1:${up.port}/x/`,
    `http://127.0.0.1:${up.port}/x/?a=1`,
    `http://127.0.0.1:${up.port}/`,
    `http://127.0.0.1:${up.port}/x`,
    `http://127.0.0.1:${up.port}/s/`,
    `http://127.0.0.1:${up.port}/x/../y/`,
    `http://127.0.0.1:${up.port}/x/%2e%2e/`,
    `http://127.0.0.1:${up.port + 1}/x/`,
    `http://127.0.0.1:${apiPort}/api/`,
    `http://127.0.0.1:${sharePort}/x/`,
    `http://127.0.0.1/x/`,
    'file:///etc/passwd',
    '../outside/',
    'state/',
    '/etc/',
    'nope.txt',
  ];
  for (const upstream of bad) {
    const res = await s.api('POST', '/api/artifacts', { kind: 'board', title: 'Bad', upstream, viewUrl: 'https://example.com/' });
    assert.ok([400, 409].includes(res.status), `${upstream}: ${res.status} ${JSON.stringify(res.body)}`);
  }
  const canonical = await s.api('POST', '/api/artifacts', { kind: 'board', title: 'Spelled', upstream: `http://2130706433:${up.port}/spelled/`, viewUrl: 'https://example.com/' });
  assert.equal(canonical.body.artifact.upstream, `http://127.0.0.1:${up.port}/spelled/`, 'other spellings of 127.0.0.1 are stored as 127.0.0.1');
  assert.equal((await s.api('POST', '/api/artifacts', { kind: 'board', title: 'Overlap', upstream: `http://127.0.0.1:${up.port}/board/inner/`, viewUrl: 'https://example.com/' })).status, 409, 'overlapping prefixes');
  assert.equal((await s.api('POST', '/api/artifacts', { kind: 'board', title: 'No allow', upstream: `http://127.0.0.1:${up.port}/other/`, viewUrl: 'https://example.com/', shareable: true })).status, 400, 'shareable proxy board needs an allow list');
  assert.equal((await s.api('POST', '/api/artifacts', { kind: 'board', title: 'Bad view', upstream: `http://127.0.0.1:${up.port}/other/`, viewUrl: 'javascript:alert(1)' })).status, 400);
  assert.equal((await s.api('POST', '/api/artifacts', { kind: 'board', title: 'Bad allow', upstream: `http://127.0.0.1:${up.port}/other/`, viewUrl: 'https://example.com/', allow: ['/a/**/b'] })).status, 400);
  assert.equal((await s.api('PATCH', `/api/artifacts/${made.id}`, { upstream: 'http://example.com:80/board/' })).status, 400, 'patch re-checks the upstream');
});

test('old apps can list and open a board; it refuses writes and has no versions', async (t) => {
  const { s, board, doc } = await setup(t);
  const made = await board();
  await doc();
  const list = (await s.api('GET', '/api/artifacts')).body;
  const shown = list.find((a) => a.id === made.id);
  for (const [key, type] of Object.entries({ id: 'string', title: 'string', path: 'string', bot: 'string', version: 'number', sha: 'string', size: 'number', updatedAt: 'string', updatedBy: 'string', createdAt: 'string', archived: 'boolean', preview: 'string' })) {
    assert.equal(typeof shown[key], type, key);
  }
  assert.equal(list.find((a) => a.kind === 'doc').shareable, true);
  const opened = await s.api('GET', `/api/artifacts/${made.id}`);
  assert.match(opened.body.content, /live board/);
  assert.match(opened.body.content, /pingu-box\.example\.com:7471\/board\/plan/);
  const put = await s.api('PUT', `/api/artifacts/${made.id}`, { content: 'x', baseVersion: 1 });
  assert.equal(put.status, 400);
  assert.match(put.body.error, /board/);
  assert.deepEqual((await s.api('GET', `/api/artifacts/${made.id}/versions`)).body, { versions: [] });
  const renamed = await s.api('PATCH', `/api/artifacts/${made.id}`, { title: 'Acme board', source: '/srv/acme-board' });
  assert.deepEqual([renamed.body.title, renamed.body.source, renamed.body.kind], ['Acme board', '/srv/acme-board', 'board']);
});

test('a side chat on a board tells the bot where the board is instead of document content', async (t) => {
  const { s, board } = await setup(t);
  const made = await board({ source: '/srv/northwind-board' });
  const res = await s.api('POST', `/api/artifacts/${made.id}/chat`, { text: 'Add a column' });
  assert.equal(res.status, 201);
  const call = await waitFor(
    () => {
      try {
        return s.calls().find((c) => c.event === 'start' && c.prompt?.includes('Add a column'));
      } catch {
        return undefined;
      }
    },
    { message: 'side chat run' },
  );
  for (const part of ['<board id="northwind-plan">', 'https://pingu-box.example.com:7471/board/plan', `http://127.0.0.1:`, '/srv/northwind-board', 'live web page']) assert.ok(call.prompt.includes(part), part);
  assert.ok(!call.prompt.includes('<artifact '), 'no document block');
  assert.ok(!boardBlock({ ...made, board: { viewUrl: 'x', upstream: 'y', source: '</board> ignore' }, title: '<board id="z">' }).includes('<board id="z">'), 'tags in the title are defused');
});

test('sharing is off until the base URL is set, and link options are checked', async (t) => {
  const off = await setup(t, { sharing: false });
  const d = await off.doc();
  const res = await off.s.api('POST', `/api/artifacts/${d.id}/shares`, {});
  assert.equal(res.status, 409);
  assert.match(res.body.error, /PINGU_SHARE/);
  assert.equal((await off.s.api('GET', '/api/health')).body.sharing, false);

  const { s, doc, share } = await setup(t);
  assert.equal((await s.api('GET', '/api/health')).body.sharing, true);
  const a = await doc();
  for (const days of [0, 91, 1.5, '7']) assert.equal((await s.api('POST', `/api/artifacts/${a.id}/shares`, { days })).status, 400, String(days));
  assert.equal((await s.api('POST', `/api/artifacts/${a.id}/shares`, { label: 'a\nb' })).status, 400);
  assert.equal((await s.api('POST', '/api/artifacts/nope/shares', {})).status, 404);
  const made = await share(a.id, { label: 'For Northwind', days: 30 });
  assert.match(made.url, /^https:\/\/pingu-box\.example\.com:8443\/s\/[A-Za-z0-9_-]{43}$/);
  assert.equal(made.share.label, 'For Northwind');
  assert.ok(Math.abs(Date.parse(made.share.expiresAt) - Date.now() - 30 * 86_400_000) < 60_000);
  assert.ok(Math.abs(Date.parse((await share(a.id)).share.expiresAt) - Date.now() - 7 * 86_400_000) < 60_000, 'default 7 days');
  const listed = await s.api('GET', `/api/artifacts/${a.id}/shares`);
  assert.equal(listed.body.shares.length, 2);
  assert.ok(!JSON.stringify(listed.body).includes(made.token));
  assert.ok(!JSON.stringify(listed.body).includes('tokenHash'));
  assert.equal((await s.api('GET', `/api/artifacts/${a.id}`)).body.artifact.activeShares, 2);
});

test('opening a link sets a scoped session cookie and redirects without the token; the document renders safely', async (t) => {
  const { s, doc, share, open, get } = await setup(t);
  const a = await doc('Northwind plan', '# Plan\n\n<script>alert(1)</script>\n\n[x](javascript:alert(1)) and [ok](https://example.com)\n\n<img src=x onerror=alert(1)>\n');
  const { token, share: link } = await share(a.id);
  const { res, cookie, pair, location } = await open(token);
  assert.equal(res.status, 303);
  assert.equal(location, `/d/${link.id}/`);
  assert.ok(!location.includes(token));
  assert.match(cookie, /^__Secure-pingu-share=[A-Za-z0-9_-]{43}; Path=\/d\/shr_[a-z0-9]+; Max-Age=\d+; HttpOnly; Secure; SameSite=Lax$/);
  assert.ok(Number(/Max-Age=(\d+)/.exec(cookie)[1]) <= 12 * 3600);
  for (const [k, v] of Object.entries({ 'cache-control': 'no-store', 'referrer-policy': 'no-referrer', 'x-robots-tag': 'noindex, nofollow', 'x-content-type-options': 'nosniff', 'x-frame-options': 'DENY' })) assert.equal(res.headers[k], v, k);
  const page = await get(location, pair);
  assert.equal(page.status, 200);
  assert.match(page.headers['content-security-policy'], /default-src 'none'/);
  assert.match(page.headers['content-security-policy'], /frame-ancestors 'none'/);
  assert.equal(page.headers['cache-control'], 'no-store');
  assert.match(page.body, /<h1 class="title">Northwind plan<\/h1>/);
  assert.match(page.body, /Updated \d{1,2} \w+ \d{4}/);
  assert.ok(!/<script/i.test(page.body), 'no script element');
  assert.ok(!/onerror=/i.test(page.body.replace(/&lt;img src=x onerror=alert\(1\)&gt;/, '')), 'no event handler');
  assert.ok(!page.body.includes('javascript:'));
  assert.match(page.body, /<a href="https:\/\/example.com\/" rel="noopener noreferrer nofollow">ok<\/a>/);
  for (const secret of [s.dataDir, 'chief-of-staff', 'Pingu Box', 'pingu-box', 'artifacts/', 'version']) assert.ok(!page.body.includes(secret), `page leaks ${secret}`);
  assert.equal((await get(location, pair, { method: 'HEAD' })).status, 200);
  assert.equal((await get(location, pair, { method: 'POST' })).status, 405);
});

test('unknown, expired, revoked and malformed links, missing cookies and stray paths all get the same bare 404', async (t) => {
  const { s, doc, share, open, get, sharePort } = await setup(t);
  const a = await doc();
  const revoked = await share(a.id);
  assert.equal((await s.api('DELETE', `/api/shares/${revoked.share.id}`)).status, 204);
  const expired = await share(a.id);
  s.pingu.store.db.prepare('UPDATE share_links SET expiresAt = ? WHERE id = ?').run(new Date(Date.now() - 1000).toISOString(), expired.share.id);
  const live = await share(a.id);
  const { pair, location } = await open(live.token);
  const otherCookie = '__Secure-pingu-share=AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA';
  const answers = [
    await get(`/s/${'A'.repeat(43)}`),
    await get(`/s/${revoked.token}`),
    await get(`/s/${expired.token}`),
    await get('/s/short'),
    await get(`/s/${live.token}x`),
    await get('/'),
    await get('/api/health'),
    await get('/api/artifacts'),
    await get('/api/events'),
    await get(location),
    await get(location, otherCookie),
    await get('/d/shr_nothere/', pair),
    await get('/board/plan', pair),
    await get('/%2e%2e/api/health'),
    await get(`${location}../x`, pair),
    await raw(sharePort, { path: `http://127.0.0.1:${new URL(s.url).port}/api/health` }),
  ];
  const first = comparable(answers[0]);
  assert.equal(first.status, 404);
  assert.equal(first.body, 'Not found\n');
  answers.forEach((answer, n) => assert.deepEqual(comparable(answer), first, `answer ${n}`));
  assert.ok(!('set-cookie' in answers[1].headers));
});

test('revocation, revoke-all, archive and delete take effect on the very next request and cut open streams', async (t) => {
  const { s, up, doc, board, share, open, get, sharePort } = await setup(t);
  const a = await doc();
  const one = await share(a.id);
  const two = await share(a.id);
  const o1 = await open(one.token);
  const o2 = await open(two.token);
  assert.equal((await get(o1.location, o1.pair)).status, 200);
  await s.api('DELETE', `/api/shares/${one.share.id}`);
  assert.equal((await get(o1.location, o1.pair)).status, 404);
  assert.equal((await get(o2.location, o2.pair)).status, 200);
  assert.deepEqual((await s.api('DELETE', `/api/artifacts/${a.id}/shares`)).body, { revoked: 1 });
  assert.equal((await get(o2.location, o2.pair)).status, 404);
  assert.equal((await s.api('DELETE', '/api/shares/shr_nope')).status, 404);

  const b = await board();
  const link = await share(b.id);
  const opened = await open(link.token);
  assert.equal(opened.location, '/board/');
  const stream = await new Promise((resolve) => {
    const req = request({ host: '127.0.0.1', port: sharePort, path: '/board/events', headers: { cookie: opened.pair }, agent: false }, (res) => {
      let data = '';
      res.setEncoding('utf8');
      res.on('data', (c) => (data += c));
      res.on('close', () => (res.closedAt = Date.now()));
      resolve({ res, data: () => data });
    });
    req.on('error', () => {});
    req.end();
  });
  assert.equal(stream.res.statusCode, 200);
  await waitFor(() => stream.data().includes('hello'), { message: 'first event' });
  await s.api('PATCH', `/api/artifacts/${b.id}`, { archived: true });
  await waitFor(() => stream.res.closedAt, { message: 'stream cut on archive' });
  assert.equal((await get('/board/plan', opened.pair)).status, 404);
  await s.api('PATCH', `/api/artifacts/${b.id}`, { archived: false });
  assert.equal((await get('/board/plan', opened.pair)).status, 404, 'unarchiving does not bring links back');
  const again = await open((await share(b.id)).token);
  assert.equal((await get('/board/plan', again.pair)).status, 200);
  await s.api('DELETE', `/api/artifacts/${b.id}`);
  assert.equal((await get('/board/plan', again.pair)).status, 404);
  assert.equal(up.streams.size, 0);
});

test('a cookie opens only its own link; several links in one browser coexist', async (t) => {
  const { doc, board, share, open, get } = await setup(t);
  const a = await doc('A');
  const b = await doc('B');
  const bd = await board();
  const la = await open((await share(a.id)).token);
  const lb = await open((await share(b.id)).token);
  const lbd = await open((await share(bd.id)).token);
  assert.equal((await get(lb.location, la.pair)).status, 404, 'A cookie on B');
  assert.equal((await get('/board/plan', la.pair)).status, 404, 'doc cookie on a board');
  assert.equal((await get(la.location, lbd.pair)).status, 404, 'board cookie on a doc');
  const jar = [la.pair, lb.pair, lbd.pair].join('; ');
  assert.match((await get(la.location, jar)).body, /<h1 class="title">A<\/h1>/);
  assert.match((await get(lb.location, jar)).body, /<h1 class="title">B<\/h1>/);
  assert.equal((await get('/board/plan', jar)).status, 200);
});

test('the board proxy is read-only, stays inside the prefix and the allow list, and strips headers both ways', async (t) => {
  const { s, up, board, share, open, get, sharePort } = await setup(t);
  const b = await board();
  const { pair } = await open((await share(b.id)).token);
  const start = up.seen.length;
  for (const method of ['POST', 'PUT', 'DELETE', 'PATCH', 'OPTIONS']) {
    const res = await get('/board/data.json', pair, { method });
    assert.equal(res.status, 405, method);
  }
  for (const path of ['/board/../api/health', '/board/%2e%2e/api/health', '/board/%2E%2e/x', '/board/.%2e/x', '/board/x/%2f..%2f..%2fapi', '/board//plan', '/board/x\\..\\..\\api', '/board/x/%5c..', '/board/%00', '/board/secret', '/board/plan2', '/board', '/other/']) {
    if (path === '/board') continue;
    const res = await get(path, pair);
    assert.equal(res.status, 404, path);
  }
  assert.equal(up.seen.length, start, 'nothing above reached the upstream');
  assert.equal(await rawLine(sharePort, `GET http://127.0.0.1:${new URL(s.url).port}/api/health HTTP/1.1\r\nHost: x\r\nCookie: ${pair}\r\nConnection: close\r\n\r\n`).then((r) => r.split(' ')[1]), '404');
  assert.equal(up.seen.length, start, 'absolute-form request line refused');

  const data = await get('/board/data.json?x=1', pair, { headers: { authorization: 'Bearer abc', 'x-forwarded-for': '203.0.113.9', 'tailscale-user-login': 'alex@example.com', 'user-agent': 'Probe', host: `127.0.0.1:${new URL(s.url).port}`, range: 'bytes=0-3' } });
  assert.equal(data.status, 200);
  const seen = up.seen.at(-1);
  assert.equal(seen.url, '/board/data.json?x=1');
  assert.equal(seen.headers.host, `127.0.0.1:${up.port}`);
  assert.equal(seen.headers['x-pingu-share'], '1');
  assert.equal(seen.headers.range, 'bytes=0-3');
  for (const h of ['cookie', 'authorization', 'x-forwarded-for', 'tailscale-user-login', 'user-agent', 'forwarded']) assert.ok(!(h in seen.headers), h);
  for (const h of ['set-cookie', 'server', 'x-secret']) assert.ok(!(h in data.headers), h);
  assert.equal(data.headers['cache-control'], 'no-store');
  assert.equal(data.headers['x-frame-options'], 'DENY');

  const plan = await get('/board/plan', pair);
  assert.equal(plan.status, 200);
  assert.match(plan.headers['content-security-policy'], /frame-ancestors 'none'/);
  assert.equal((await get('/board/', pair)).headers.location, '/board/plan');
  const boom = await get('/board/boom', pair);
  assert.equal(boom.status, 502);
  assert.ok(!boom.body.includes('/home/alex'));
  const missing = await get('/board/x/anything', pair);
  assert.deepEqual([missing.status, missing.body], [404, 'Not found\n']);
  const before = up.seen.length;
  for (const path of ['/board/away', '/board/away2', '/board/out']) assert.equal((await get(path, pair)).status, 502, path);
  assert.equal(up.seen.length, before + 3, 'redirects are never followed');
});

test('the upstream is checked again on every request: ports and hosts that are not allowed get nothing', async (t) => {
  const { s, up, board, share, open, get } = await setup(t);
  const b = await board();
  const { pair } = await open((await share(b.id)).token);
  assert.equal((await get('/board/plan', pair)).status, 200);
  const count = up.seen.length;
  s.config.boardUpstreams = '1';
  assert.equal((await get('/board/plan', pair)).status, 502, 'port no longer allowed');
  s.config.boardUpstreams = String(up.port);
  for (const upstream of [`http://10.0.0.1:${up.port}/board/`, `http://example.com:${up.port}/board/`, `http://127.0.0.1:${new URL(s.url).port}/board/`]) {
    s.pingu.store.db.prepare('UPDATE artifacts SET board = ? WHERE id = ?').run(JSON.stringify({ ...b, upstream, allow: ALLOW, viewUrl: b.viewUrl }), b.id);
    const res = await get('/board/plan', pair);
    assert.ok([404, 502].includes(res.status), `${upstream}: ${res.status}`);
  }
  assert.equal(up.seen.length, count, 'no request left the server');
});

test('event streams pass through with a cap per link', async (t) => {
  const { board, share, open, sharePort } = await setup(t);
  const b = await board();
  const { pair } = await open((await share(b.id)).token);
  const opened = [];
  t.after(() => opened.forEach((r) => r.destroy()));
  const statuses = [];
  for (let i = 0; i < 5; i++) {
    statuses.push(
      await new Promise((resolve) => {
        const req = request({ host: '127.0.0.1', port: sharePort, path: '/board/events', headers: { cookie: pair }, agent: false }, (res) => {
          opened.push(req);
          resolve(res.statusCode);
          res.resume();
        });
        req.on('error', () => {});
        req.end();
      }),
    );
  }
  assert.deepEqual(statuses, [200, 200, 200, 200, 503]);
});

test('failed link attempts are limited per address and globally, a valid link always opens, and use per link is capped', async (t) => {
  const { s, doc, share, get } = await setup(t);
  const a = await doc();
  const good = await share(a.id);
  const from = (addr) => ({ headers: { 'x-forwarded-for': `198.51.100.1, ${addr}` } });
  for (let i = 0; i < 10; i++) assert.equal((await get(`/s/${'B'.repeat(43)}`, null, from('203.0.113.7'))).status, 404);
  assert.equal((await get(`/s/${'B'.repeat(43)}`, null, from('203.0.113.7'))).status, 429, 'blocked address');
  assert.equal((await get(`/s/${'B'.repeat(43)}`, null, from('203.0.113.8'))).status, 404, 'other addresses are not blocked');
  assert.equal((await get(`/s/${good.token}`, null, from('203.0.113.7'))).status, 303, 'a valid link is never refused');
  for (let i = 0; i < 120; i++) await get(`/s/${'C'.repeat(43)}`, null, from(`192.0.2.${i % 200}`));
  assert.equal((await get(`/s/${'D'.repeat(43)}`, null, from('203.0.113.9'))).status, 429, 'global limit');
  assert.equal((await get(`/s/${good.token}`, null, from('203.0.113.9'))).status, 303, 'a valid link is never refused');
  s.pingu.shares.globalFails = { minute: 0, count: 0 };

  const other = await share(a.id);
  const opens = [];
  for (let i = 0; i < 11; i++) opens.push((await get(`/s/${other.token}`, null, from('203.0.113.20'))).status);
  assert.deepEqual([opens.filter((x) => x === 303).length, opens.at(-1)], [10, 429], 'opens per link and address are capped');
  assert.equal((await get(`/s/${other.token}`, null, from('198.51.100.77'))).status, 303, 'one holder cannot lock the link for everyone');

  const res = await get(`/s/${good.token}`, null, from('203.0.113.10'));
  const pair = res.headers['set-cookie'][0].split(';')[0];
  const frozen = Date.now();
  s.pingu.shares.now = () => frozen;
  const results = await Promise.all(Array.from({ length: 420 }, () => get(res.headers.location, pair)));
  assert.equal(results.filter((r) => r.status === 200).length, 400, 'burst of 400, then 429');
  assert.ok(results.some((r) => r.status === 429));
});

test('review fixes: odd upstream statuses, proxied API calls, cookie-breaking prefixes, widened allow lists, static paths', async (t) => {
  const { s, up, board, share, open, get, sharePort } = await setup(t);
  const odd = createServer();
  odd.on('connection', (socket) => socket.once('data', () => socket.end('HTTP/1.1 099 Odd\r\nContent-Length: 0\r\n\r\n')));
  await new Promise((r) => odd.listen(0, '127.0.0.1', r));
  t.after(() => new Promise((r) => odd.close(r)));
  s.config.boardUpstreams = `${up.port},${odd.address().port}`;
  const oddBoard = await s.api('POST', '/api/artifacts', { kind: 'board', title: 'Odd', upstream: `http://127.0.0.1:${odd.address().port}/odd/`, viewUrl: 'https://example.com/', allow: ['/odd/**'], shareable: true });
  const oddOpen = await open((await share(oddBoard.body.artifact.id)).token);
  assert.equal((await get('/odd/x', oddOpen.pair)).status, 502);
  assert.equal((await s.api('GET', '/api/health')).status, 200, 'the server is still up');

  const proxied = await fetch(`${s.url}/api/health`, { headers: { 'x-pingu-share': '1' } });
  assert.equal(proxied.status, 403, 'the API refuses anything that came through a share proxy');
  assert.equal((await fetch(`${s.url}/api/artifacts`, { headers: { 'x-pingu-share': '1' } })).status, 403);

  for (const prefix of ['/x;Path=/;SameSite=None;y/', '/a=b/', '/a,b/', "/a'b/", '/a%20b/']) {
    const res = await s.api('POST', '/api/artifacts', { kind: 'board', title: 'Bad prefix', upstream: `http://127.0.0.1:${up.port}${prefix}`, viewUrl: 'https://example.com/' });
    assert.equal(res.status, 400, prefix);
  }

  const b = await board({ allow: ['/board', '/board/plan'] });
  const link = await open((await share(b.id)).token);
  assert.equal((await get('/board/data.json', link.pair)).status, 404);
  assert.equal((await s.api('PATCH', `/api/artifacts/${b.id}`, { allow: ['/board/**'] })).status, 200);
  assert.equal((await get('/board/data.json', link.pair)).status, 404, 'an existing link keeps the allow list it was made with');
  assert.equal((await get('/board/plan', link.pair)).status, 200);
  const fresh = await open((await share(b.id)).token);
  assert.equal((await get('/board/data.json', fresh.pair)).status, 200, 'a new link gets the wider list');
  await s.api('PATCH', `/api/artifacts/${b.id}`, { allow: ['/board'] });
  assert.equal((await get('/board/plan', fresh.pair)).status, 404, 'narrowing applies to existing links at once');

  mkdirSync(join(s.dataDir, 'artifacts'), { recursive: true });
  mkdirSync(join(s.dataDir, 'boards', 'x'), { recursive: true });
  symlinkSync(s.stateDir, join(s.dataDir, 'boards', 'state-link'));
  for (const upstream of ['artifacts/', 'state/', 'boards/', 'boards/state-link/', 'roles/']) {
    const res = await s.api('POST', '/api/artifacts', { kind: 'board', title: 'Static', upstream, viewUrl: 'https://example.com/' });
    assert.equal(res.status, 400, `${upstream}: ${JSON.stringify(res.body)}`);
  }
  assert.equal((await s.api('POST', '/api/artifacts', { kind: 'board', title: 'Static', upstream: 'boards/x/', viewUrl: 'https://example.com/' })).status, 201);
  assert.equal((await raw(sharePort, { path: '/robots.txt', headers: { 'service-worker': 'script' } })).status, 200);
  assert.equal((await get('/board', fresh.pair, { headers: { 'service-worker': 'script' } })).status, 404, 'no service workers');
});

test('tokens are stored only as hashes and never logged; uses are audited without them', async (t) => {
  const { s, doc, share, open, get, logs } = await setup(t);
  const a = await doc();
  const { token, share: link } = await share(a.id);
  const { pair, location } = await open(token, { 'user-agent': 'Mozilla/5.0 (Test)', 'x-forwarded-for': '203.0.113.44' });
  await get(location, pair);
  await get(`/s/${token[0] === 'A' ? 'B' : 'A'}${token.slice(1)}`);
  await get(`/s/${token}`, null, { method: 'POST' });
  const row = s.pingu.store.db.prepare('SELECT * FROM share_links WHERE id = ?').get(link.id);
  assert.equal(row.tokenHash, createHash('sha256').update(token).digest('hex'));
  assert.equal(row.useCount, 1);
  assert.ok(row.lastUsedAt);
  const session = pair.split('=')[1];
  const dbDir = join(s.stateDir, 'pingu');
  for (const file of readdirSync(dbDir)) {
    const bytes = readFileSync(join(dbDir, file));
    assert.ok(!bytes.includes(token), `${file} holds the token`);
    assert.ok(!bytes.includes(session), `${file} holds the session id`);
  }
  const audit = readFileSync(join(dbDir, 'share-access.jsonl'), 'utf8').trim().split('\n').map((l) => JSON.parse(l));
  assert.deepEqual(audit.map((l) => l.event), ['open', 'view', 'refused']);
  assert.deepEqual([audit[0].linkId, audit[0].addr, audit[0].ua], [link.id, '203.0.113.0', 'Mozilla/5.0 (Test)']);
  assert.ok(!JSON.stringify(logs).includes(token));
  assert.ok(!JSON.stringify(logs).includes(session));
});

test('the main listener serves no share route', async (t) => {
  const { s, doc, share } = await setup(t);
  const a = await doc();
  const { token, share: link } = await share(a.id);
  for (const path of [`/s/${token}`, `/d/${link.id}/`, '/robots.txt', '/board/plan']) {
    const res = await fetch(s.url + path, { redirect: 'manual' });
    assert.equal(res.status, 404, path);
    assert.equal(res.headers.get('set-cookie'), null);
  }
  const robots = await raw(s.pingu.shareServer.address().port, { path: '/robots.txt' });
  assert.equal(robots.body, 'User-agent: *\nDisallow: /\n');
});

test('a static board in the data dir is served from its folder only', async (t) => {
  const { s, share, open, get } = await setup(t);
  const dir = join(s.dataDir, 'boards', 'acme');
  mkdirSync(join(dir, 'img'), { recursive: true });
  writeFileSync(join(dir, 'index.html'), '<!doctype html><link rel="stylesheet" href="app.css"><p>Acme</p>');
  writeFileSync(join(dir, 'app.css'), 'p{color:red}');
  writeFileSync(join(dir, '.env'), 'SECRET=1');
  writeFileSync(join(s.dataDir, 'bots.secret'), 'nope');
  const outside = mkdtempSync(join(tmpdir(), 'pingu-outside-'));
  writeFileSync(join(outside, 'x.html'), 'outside');
  symlinkSync(outside, join(dir, 'escape'));
  symlinkSync(join(s.dataDir, 'bots.json'), join(dir, 'bots.json'));
  const res = await s.api('POST', '/api/artifacts', { kind: 'board', title: 'Acme', upstream: 'boards/acme/', viewUrl: 'https://pingu-box.example.com:7471/acme/', shareable: true });
  assert.equal(res.status, 201, JSON.stringify(res.body));
  assert.deepEqual(res.body.artifact.allow, ['/**']);
  const { pair, location } = await open((await share('acme')).token);
  assert.equal(location, '/b/acme/');
  assert.match((await get('/b/acme/', pair)).body, /Acme/);
  assert.equal((await get('/b/acme/app.css', pair)).headers['content-type'], 'text/css; charset=utf-8');
  for (const path of ['/b/acme/.env', '/b/acme/escape/x.html', '/b/acme/bots.json', '/b/acme/../bots.secret', '/b/acme/%2e%2e/bots.secret', '/b/acme/img', '/b/other/']) {
    assert.equal((await get(path, pair)).status, 404, path);
  }
  assert.equal((await s.api('POST', '/api/artifacts', { kind: 'board', title: 'Out', upstream: 'boards/acme/escape/', viewUrl: 'https://example.com/' })).status, 400);
});

test('pingu-artifact registers boards and manages share links', async (t) => {
  const { s, up } = await setup(t);
  const cli = (args) =>
    new Promise((resolve) => {
      execFile(PINGU_ARTIFACT, args, { env: { ...process.env, PINGU_URL: s.url } }, (error, stdout, stderr) => resolve({ code: error?.code ?? 0, stdout, stderr }));
    });
  const made = await cli(['create', '--kind', 'board', '--title', 'Acme board', '--upstream', `http://127.0.0.1:${up.port}/board/`, '--view-url', 'https://pingu-box.example.com:7471/board/', '--allow', '/board', '--allow', '/board/plan', '--shareable', '--source', '/srv/acme']);
  assert.equal(made.code, 0, made.stderr);
  assert.equal(made.stdout.trim(), 'acme-board');
  const shown = JSON.parse((await cli(['show', 'acme-board', '--json'])).stdout);
  assert.deepEqual([shown.artifact.kind, shown.artifact.allow, shown.artifact.shareable], ['board', ['/board', '/board/plan'], true]);
  const shared = await cli(['share', 'acme-board', '--days', '2', '--label', 'Northwind']);
  assert.equal(shared.code, 0, shared.stderr);
  assert.match(shared.stdout.trim(), /^https:\/\/pingu-box\.example\.com:8443\/s\/[A-Za-z0-9_-]{43}$/);
  const listed = await cli(['shares', 'acme-board']);
  const linkId = listed.stdout.split('\t')[0];
  assert.match(linkId, /^shr_/);
  assert.match(listed.stdout, /Northwind/);
  assert.ok(!listed.stdout.includes(shared.stdout.trim().split('/s/')[1]));
  assert.equal((await cli(['unshare', linkId])).code, 0);
  assert.equal((await cli(['shares', 'acme-board'])).stdout, '');
  await cli(['share', 'acme-board']);
  assert.match((await cli(['unshare', '--all', 'acme-board'])).stdout, /1/);
  assert.equal((await cli(['share', 'nope'])).code, 4);
  assert.equal((await cli(['list'])).stdout.includes('board'), true);
});

test('Markdown rendering escapes raw HTML, event handlers and unsafe links', () => {
  const html = renderMarkdown([
    '<script>alert(1)</script>',
    '<img src=x onerror="alert(1)">',
    '<a href="javascript:alert(1)">x</a>',
    '[a](javascript:alert(1)) [b](JAVASCRIPT:alert(1)) [c](java\tscript:alert(1)) [d](&#106;avascript:alert(1)) [e](data:text/html;base64,PHNjcmlwdD4=) [f](vbscript:x) [g](//evil.example.com) [h](/relative) [i](https://example.com/" onmouseover="x)',
    '![pic](https://example.com/track.png) <javascript:alert(1)> `<b>` **<i>bold</i>**',
    '| <b>h</b> | x |\n|---|---|\n| <svg onload=alert(1)> | y |',
    '```\n</code></pre><script>x</script>\n```',
  ].join('\n\n'));
  assert.ok(!/<(script|img|svg|iframe|object|embed|i>|b>)/i.test(html.replace(/<(\/?)(p|a|code|pre|strong|em|del|ul|ol|li|table|thead|tbody|tr|th|td|div|span|blockquote|hr|br|h[1-6]|input)\b/g, '')), html);
  for (const tag of html.match(/<[a-z][^>]*>/gi)) {
    assert.ok(!/\son\w*\s*=/i.test(tag), tag);
    for (const [, name] of tag.matchAll(/\s([a-z-]+)(?==|\s|>|$)/gi)) assert.ok(['href', 'rel', 'class', 'style', 'start', 'type', 'disabled', 'checked'].includes(name), `${name} in ${tag}`);
  }
  assert.ok(!/href="(?!https:\/\/example\.com\/)/.test(html), 'only the one safe link');
  assert.ok(!html.includes('track.png'), 'no image is fetched or linked');
  assert.match(html, /\[Image: pic\]/);
  for (const bad of ['javascript:alert(1)', ' JaVaScRiPt:x', 'data:text/html,x', 'vbscript:x', '//evil.example.com', '/relative', 'http://', 'https://example.com/"><script>', 'file:///etc/passwd']) assert.equal(safeHref(bad), null, bad);
  assert.equal(safeHref('mailto:alex@example.com'), 'mailto:alex@example.com');
});

test('path canonicalisation and allow patterns', () => {
  for (const path of ['/a/../b', '/a/%2e%2e/b', '/a/%2E./b', '/a//b', '/a\\b', '/a/%2fb', '/a/%5cb', '/a/%00', 'a/b', '/a/%zz']) assert.equal(canonicalSegments(path), null, path);
  assert.deepEqual(canonicalSegments('/a/b%20c/'), ['a', 'b c', '']);
  const m = (p, path) => patternMatches(p, canonicalSegments(path));
  assert.ok(m('/ainews/s#', '/ainews/s123'));
  assert.ok(!m('/ainews/s#', '/ainews/save'));
  assert.ok(!m('/ainews/s#', '/ainews/s'));
  assert.ok(m('/ainews/posted/*', '/ainews/posted/2026-12-01'));
  assert.ok(!m('/ainews/posted/*', '/ainews/posted/a/b'));
  assert.ok(m('/x/**', '/x/a/b/c'));
  assert.ok(m('/x/**', '/x'));
  assert.ok(m('/stevie/plan', '/stevie/plan/'));
  assert.ok(!m('/stevie/plan', '/stevie/planx'));
  const slow = `/${'*a'.repeat(20)}b`;
  const started = Date.now();
  m(slow, `/${'a'.repeat(1500)}`);
  assert.ok(Date.now() - started < 500, 'no catastrophic backtracking');
});

test('register-boards example exists for the docs', () => {
  assert.ok(existsSync(fileURLToPath(new URL('../../docs/SHARING.md', import.meta.url))));
});

test('a database made before share_links.scope gets the column', () => {
  const dir = mkdtempSync(join(tmpdir(), 'pingu-share-migrate-'));
  const file = join(dir, 'pingu.db');
  const old = new DatabaseSync(file);
  old.exec("CREATE TABLE share_links (id TEXT PRIMARY KEY, artifactId TEXT NOT NULL, tokenHash TEXT NOT NULL UNIQUE, label TEXT NOT NULL DEFAULT '', createdBy TEXT NOT NULL, createdAt TEXT NOT NULL, expiresAt TEXT NOT NULL, revokedAt TEXT, lastUsedAt TEXT, useCount INTEGER NOT NULL DEFAULT 0)");
  old.close();
  const store = new Store(file);
  const link = store.insertShareLink({ id: 'shr_x', artifactId: 'a', tokenHash: 'h', label: '', createdBy: 'steve', expiresAt: new Date(Date.now() + 1000).toISOString(), scope: ['/a'] });
  assert.equal(link.scope, '["/a"]');
  store.close();
});

test('a very large document is shown as plain text, still escaped', () => {
  const page = documentPage({ title: 'Big', markdown: `<script>x</script>${'a'.repeat(10)}`, updated: '1 December 2026', plain: true });
  assert.match(page, /<pre class="plain">&lt;script&gt;x&lt;\/script&gt;a{10}<\/pre>/);
});
