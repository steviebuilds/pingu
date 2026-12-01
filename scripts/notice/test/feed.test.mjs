// node --test scripts/notice/test/feed.test.mjs   (no network: every runner is a stub)
import assert from 'node:assert/strict';
import { promises as fs } from 'node:fs';
import os from 'node:os';
import path from 'node:path';
import { test } from 'node:test';
import { cleanSiteText, collectFeed, extractFileText, pptxSlideText, zonesFor } from '../feed.mjs';

const config = {
  businesses: {
    northwind: { accounts: ['northwind'], repos: ['o/northwind'], campaignSenders: ['info@northwind.example.com'] },
    acme: { accounts: ['acme'], repos: ['example/acme'], campaignSenders: ['hi@mail.acme.example.com'] },
    'bluebird-books': { accounts: [], repos: [], campaignSenders: [] },
    personal: { accounts: ['personal'], repos: [], campaignSenders: [] },
  },
  versionRepos: ['example/acme'],
  sites: { northwind: ['https://g.test/a', 'https://g.test/b'] },
  surfaces: [{ id: 'northwind-site', business: 'northwind', kind: 'pages' }, { id: 'northwind-facts', business: 'northwind', kind: 'facts' }],
};
const T1 = new Date('2026-10-30T08:00:00Z');
const T2 = new Date('2026-10-30T09:00:00Z');
const b64 = (s) => Buffer.from(s).toString('base64url');
const mail = (id, subject, date, { unsub = true, from = 'Northwind <info@northwind.example.com>', body = 'Hello' } = {}) => ({
  id, internalDate: String(Date.parse(date)),
  payload: { headers: [{ name: 'Subject', value: subject }, { name: 'Date', value: date }, { name: 'From', value: from }, ...(unsub ? [{ name: 'List-Unsubscribe', value: '<mailto:x>' }] : [])], mimeType: 'text/plain', body: { data: b64(body) } },
});

// A scripted world the stubs read from; tests mutate it between passes.
function makeWorld() {
  return { files: {}, docs: {}, events: {}, mail: {}, messages: {}, pages: {}, releases: [], deployments: [], calls: [] };
}
function makeRun(w) {
  return {
    async gws(account, args, { output } = {}) {
      const key = args.slice(0, args[0] === 'gmail' ? 4 : 3).join(' ');
      w.calls.push(`${account} ${key}`);
      if (w.fail?.(key, account, args)) throw new Error(`stub failure: ${key}`);
      const params = args.includes('--params') ? JSON.parse(args[args.indexOf('--params') + 1]) : {};
      if (key === 'drive files list') {
        w.driveParams = [...(w.driveParams ?? []), params];
        if (params.pageToken) return { files: w.files2?.[account] ?? [] };
        return { files: w.files[account] ?? [], ...(w.files2?.[account] ? { nextPageToken: 'p2' } : {}) };
      }
      if (key === 'drive files export') { await w.beforeExport?.(output); await fs.writeFile(output, w.docs[params.fileId] ?? ''); return { saved_file: output }; }
      if (key === 'calendar events list') return w.calRaw ?? { items: w.events[account] ?? [] };
      if (key === 'gmail users messages list') return { messages: (w.mail[account] ?? []).map((id) => ({ id })) };
      if (key === 'gmail users messages get') return w.messages[params.id];
      throw new Error(`unexpected gws ${key}`);
    },
    async gh(args) {
      const line = args.join(' ');
      w.ghCalls = [...(w.ghCalls ?? []), line];
      const northwind = line.includes('o/northwind');
      if (args[0] === 'release') { if (w.failReleases) throw new Error('gh boom'); return northwind ? w.releases : []; }
      if (args[0] === 'api' && /deployments/.test(args[1])) return northwind ? w.deployments : [];
      if (args[0] === 'api' && /\/commits\?/.test(args[1])) return /page=1\b/.test(args[1]) ? (w.commits ?? []) : [];
      const m = args[0] === 'api' && args[1].match(/\/commits\/(\w+)$/);
      if (m) { const d = w.commitDetail?.[m[1]]; if (!d) throw new Error('gh commit boom'); return d; }
      return [];
    },
    async fetchPage(url) { const p = w.pages[url]; return typeof p === 'function' ? p() : { url, status: 200, text: p ?? '' }; },
  };
}
async function setup() {
  const w = makeWorld();
  const stateDir = await fs.mkdtemp(path.join(os.tmpdir(), 'feed-test-'));
  const pass = (now, opts = {}) => collectFeed({ config, stateDir, now, run: makeRun(w), ...opts });
  return { w, stateDir, pass, done: () => fs.rm(stateDir, { recursive: true, force: true }) };
}
const page = (...ls) => ls.join('\n') + '\nfooter line that makes this long enough to count';

test('nothing changed: baseline and repeat passes return no items', async () => {
  const { w, pass, done } = await setup();
  w.pages['https://g.test/a'] = page('Price €240'); w.pages['https://g.test/b'] = page('About us');
  w.files.northwind = [{ id: 'f1', name: 'Plan', mimeType: 'application/vnd.google-apps.document', createdTime: '2026-10-30T07:00:00Z', modifiedTime: '2026-10-30T07:30:00Z' }];
  w.releases = [{ tagName: 'v1', publishedAt: '2026-10-01T00:00:00Z' }];
  w.deployments = [{ id: 7, environment: 'prod' }];
  assert.deepEqual((await pass(T1)).items, []);
  const second = await pass(T2);
  assert.deepEqual(second.items, []);
  assert.deepEqual(second.errors, []);
  await done();
});

test('drive: new Google Doc, then a changed one with a diff; same file in two accounts counts once', async () => {
  const { w, pass, done } = await setup();
  await pass(T1);
  const f = { id: 'd1', name: 'Term Brochure', mimeType: 'application/vnd.google-apps.presentation', createdTime: '2026-10-30T08:20:00Z', modifiedTime: '2026-10-30T08:30:00Z', owners: [{ emailAddress: 'alex@nw.example.com' }] };
  w.files.northwind = [f]; w.files.acme = [f]; w.docs.d1 = 'Slide one\nTerm starts May 2025';
  const r2 = await pass(T2);
  assert.equal(r2.items.length, 1);
  assert.match(r2.items[0].title, /new "Term Brochure" by alex@nw\.example\.com/);
  assert.equal(r2.items[0].business, 'northwind');
  assert.match(r2.items[0].text, /Term starts May 2025/);
  w.files.northwind = [{ ...f, modifiedTime: '2026-10-30T09:30:00Z', lastModifyingUser: { emailAddress: 'alex@nw.example.com' } }];
  w.files.acme = []; w.docs.d1 = 'Slide one\nLaunching July 2026';
  const r3 = await pass(new Date('2026-10-30T10:00:00Z'));
  assert.equal(r3.items.length, 1);
  assert.equal(r3.items[0].kind, 'changed');
  assert.match(r3.items[0].diff, /\+ Launching July 2026\n- Term starts May 2025/);
  await done();
});

test('drive: folders and unsupported types are ignored; busy sheets are rate-limited', async () => {
  const { w, pass, done } = await setup();
  await pass(T1);
  const sheet = (mt) => ({ id: 's1', name: 'Catalogue', mimeType: 'application/vnd.google-apps.spreadsheet', createdTime: '2026-10-01T00:00:00Z', modifiedTime: mt });
  w.files.northwind = [{ id: 'x', name: 'Backup.bin', mimeType: 'application/octet-stream', modifiedTime: '2026-10-30T08:30:00Z', createdTime: '2026-10-30T08:30:00Z' }, sheet('2026-10-30T08:30:00Z')];
  assert.equal((await pass(T2)).items.length, 1);
  w.files.northwind = [sheet('2026-10-30T09:30:00Z')];
  assert.equal((await pass(new Date('2026-10-30T10:00:00Z'))).items.length, 0);
  await done();
});

test('calendar: events always returned; new, changed and cancelled events become items', async () => {
  const { w, pass, done } = await setup();
  const ev = (o) => ({ id: 'e1', status: 'confirmed', summary: 'Placement test', start: { dateTime: '2026-11-02T08:00:00Z' }, end: { dateTime: '2026-11-02T09:00:00Z' }, created: '2026-10-01T00:00:00Z', ...o });
  w.events.northwind = [ev({})];
  const r1 = await pass(T1);
  assert.equal(r1.items.length, 0);
  assert.equal(r1.events.length, 1);
  assert.equal(r1.events[0].summary, 'Placement test');
  // an old recurring event rolling into the window is not news; a freshly created one is
  w.events.northwind = [ev({}), ev({ id: 'old', summary: 'Weekly', created: '2026-01-01T00:00:00Z' }), ev({ id: 'e2', summary: 'Launch call', created: '2026-10-30T08:30:00Z' })];
  const r2 = await pass(T2);
  assert.deepEqual(r2.items.map((i) => i.title.match(/new "([^"]+)"/)?.[1]), ['Launch call']);
  assert.equal(r2.events.length, 3);
  w.events.northwind = [ev({ location: 'Zoom' }), ev({ id: 'e2', status: 'cancelled' }), ev({ id: 'old', summary: 'Weekly', created: '2026-01-01T00:00:00Z' })];
  const r3 = await pass(new Date('2026-10-30T10:00:00Z'));
  assert.equal(r3.items.length, 2);
  assert.match(r3.items.find((i) => /changed "Placement test"/.test(i.title)).diff, /\+ location: Zoom/);
  assert.ok(r3.items.some((i) => /cancelled "Launch call"/.test(i.title)));
  assert.equal(r3.events.length, 2);
  await done();
});

test('email: campaign aliases dedupe to one item; transactional mail is excluded', async () => {
  const { w, pass, done } = await setup();
  await pass(T1);
  const d = 'Wed, 30 Oct 2026 08:30:00 +0000';
  w.mail.northwind = ['m1', 'm2', 'm3']; w.mail.personal = ['m4'];
  w.messages.m1 = mail('m1', 'Enrolment opens this Thursday at 9am WEST', d, { body: 'Doors open Thursday' });
  w.messages.m2 = mail('m2', 'Enrolment opens this Thursday at 9am WEST', 'Wed, 30 Oct 2026 08:30:04 +0000');
  w.messages.m3 = mail('m3', 'Northwind order #1047 confirmed', d, { unsub: false });
  w.messages.m4 = mail('m4', 'Enrolment opens this Thursday at 9am WEST', d);
  const r = await pass(T2);
  assert.equal(r.items.length, 1);
  assert.equal(r.items[0].source, 'email');
  assert.equal(r.items[0].business, 'northwind');
  assert.match(r.items[0].text, /Doors open Thursday/);
  assert.equal((await pass(new Date('2026-10-30T10:00:00Z'))).items.length, 0);
  await done();
});

test('sites: countdown noise is ignored, real edits show a diff, failures keep old state', async () => {
  const { w, pass, done } = await setup();
  const url = 'https://g.test/a';
  w.pages[url] = page('Spanish A2', 'Enrolment opens soon', '51 hours left', '12:03:44'); w.pages['https://g.test/b'] = page('About');
  await pass(T1);
  w.pages[url] = page('Spanish A2', 'Enrolment opens soon', '50 hours left', '11:03:44');
  assert.deepEqual((await pass(T2)).items, []);
  w.pages[url] = () => ({ url, status: 0, text: '' });
  const failedPass = await pass(new Date('2026-10-30T10:00:00Z'));
  assert.deepEqual(failedPass.items, []);
  w.pages[url] = page('Spanish A2', 'Enrolment opens Thursday at 9am', '49 hours left');
  const r = await pass(new Date('2026-10-30T11:00:00Z'));
  assert.equal(r.items.length, 1);
  assert.equal(r.items[0].source, 'site');
  assert.match(r.items[0].diff, /\+ Enrolment opens Thursday at 9am\n- Enrolment opens soon/);
  assert.doesNotMatch(r.items[0].diff, /hours left/);
  await done();
});

test('sites: lines that wobble between fetches are learnt as volatile', async () => {
  const { w, pass, done } = await setup();
  const url = 'https://g.test/a';
  let n = 0;
  w.pages[url] = () => ({ url, status: 200, text: page('Stable heading', `Featured product ${n++ % 2}`) });
  w.pages['https://g.test/b'] = page('About');
  await pass(T1);
  assert.deepEqual((await pass(T2)).items, []);
  assert.deepEqual((await pass(new Date('2026-10-30T10:00:00Z'))).items, []);
  await done();
});

test('deploys: new releases and deployments become items carrying the business page surfaces', async () => {
  const { w, pass, done } = await setup();
  w.releases = [{ tagName: 'v1', name: 'One', publishedAt: '2026-10-01T00:00:00Z' }];
  w.deployments = [{ id: 7, environment: 'prod', ref: 'main', sha: 'abcdef123' }];
  await pass(T1);
  w.releases = [{ tagName: 'v2', name: 'Two', publishedAt: '2026-10-30T08:30:00Z' }, ...w.releases];
  w.deployments = [{ id: 8, environment: 'prod', ref: 'main', sha: '1234567890', created_at: '2026-10-30T08:40:00Z' }, ...w.deployments];
  const r = await pass(T2);
  assert.equal(r.items.length, 2);
  for (const i of r.items) { assert.equal(i.source, 'deploy'); assert.equal(i.business, 'northwind'); assert.deepEqual(i.marks, ['northwind-site']); }
  assert.deepEqual(r.items.map((i) => i.id).sort(), ['deploy:o/northwind:8', 'deploy:o/northwind:release:v2']);
  await done();
});

test('dryRun computes everything but writes no state', async () => {
  const { w, stateDir, pass, done } = await setup();
  w.pages['https://g.test/a'] = page('x');
  const r = await pass(T1, { dryRun: true });
  assert.equal(r.items.length, 0);
  assert.deepEqual(await fs.readdir(stateDir), []);
  await pass(T1);
  assert.ok((await fs.readdir(stateDir)).includes('site.json'));
  await done();
});

test('a failing source is reported in errors and never throws', async () => {
  const { w, stateDir, done } = await setup();
  const run = makeRun(w);
  run.gws = async () => { throw new Error('boom'); };
  const r = await collectFeed({ config, stateDir, now: T1, run });
  assert.ok(r.errors.some((e) => /drive northwind: boom/.test(e)));
  assert.deepEqual(r.items, []);
  await done();
});

test('extractFileText: pptx slide text with hidden slides, Google docs via export, unknown types empty', async () => {
  assert.equal(pptxSlideText('<p:sld show="0"><a:p><a:r><a:t>Launching &amp; more</a:t></a:r></a:p><a:p><a:r><a:t>Line 2</a:t></a:r></a:p></p:sld>', 17), '--- Slide 17 (hidden)\nLaunching & more\nLine 2');
  const w = makeWorld();
  w.docs.g1 = 'Doc text';
  const workDir = await fs.mkdtemp(path.join(os.tmpdir(), 'feed-test-'));
  const run = makeRun(w);
  assert.equal(await extractFileText({ run, account: 'northwind', file: { id: 'g1', name: 'n', mimeType: 'application/vnd.google-apps.document' }, workDir }), 'Doc text');
  assert.equal(await extractFileText({ run, account: 'northwind', file: { id: 'z', name: 'a.zip', mimeType: 'application/zip' }, workDir }), '');
  await fs.rm(workDir, { recursive: true, force: true });
});

test('cleanSiteText drops countdowns and a bare "today" stamp but keeps dates in sentences', () => {
  const out = cleanSiteText('Enrolment opens Thursday\n3 days left\n00:12:09\n30 October 2026\nOpening 30 October at 9am\nbuild 0123456789abcdef0123456789', T1);
  assert.equal(out, 'Enrolment opens Thursday\nOpening 30 October at 9am\nbuild #');
});

test('sites: a chatty page reports a real change only once it has been seen on two passes', async () => {
  const { w, pass, done } = await setup();
  const url = 'https://g.test/a';
  let n = 0, price = '€240';
  w.pages[url] = () => ({ url, status: 200, text: page(`Price ${price}`, `Featured product ${n++ % 2}`) });
  w.pages['https://g.test/b'] = page('About');
  await pass(T1);
  price = '€220';
  assert.deepEqual((await pass(T2)).items, []);
  const r = await pass(new Date('2026-10-30T10:00:00Z'));
  assert.equal(r.items.length, 1);
  assert.match(r.items[0].diff, /\+ Price €220\n- Price €240/);
  await done();
});

// ---------------------------------------------------------------------------------------
const hour = (n) => new Date(T1.getTime() + n * 3600_000);

test('sites (review 1): a slowly changing counter does not hide a real price change, and chatty mode decays', async () => {
  const { w, pass, done } = await setup();
  const url = 'https://g.test/a';
  let reviews = 100, price = '€240';
  w.pages[url] = () => ({ url, status: 200, text: page(`Price ${price}`, `Reviews ${reviews}`) });
  w.pages['https://g.test/b'] = page('About');
  await pass(hour(0));
  let counterItems = 0;
  for (let h = 1; h <= 8; h++) { reviews++; counterItems += (await pass(hour(h))).items.length; }
  assert.ok(counterItems <= 3, `counter produced ${counterItems} items`); // the first changes report, then the page goes chatty
  reviews++;
  assert.deepEqual((await pass(hour(9))).items.filter((i) => /Price/.test(i.diff ?? '')), []);
  reviews++; price = '€220';
  const first = (await pass(hour(10))).items.filter((i) => /Price/.test(i.diff ?? ''));
  assert.deepEqual(first, []); // seen on one pass only
  reviews++;
  const second = (await pass(hour(11))).items.filter((i) => /Price/.test(i.diff ?? ''));
  assert.equal(second.length, 1); // seen on two passes in a row: reported
  assert.match(second[0].diff, /\+ Price €220\n- Price €240/);
  // 48 h later the page is no longer chatty, so a change is reported straight away
  w.pages[url] = page('Price €220', 'Reviews 200');
  await pass(hour(12));
  w.pages[url] = page('Price €200', 'Reviews 200');
  const later = await pass(hour(12 + 49));
  assert.equal(later.items.filter((i) => /Price €200/.test(i.diff ?? '')).length, 1);
  await done();
});

test('sites (review 2): spec table cells and "7:30" survive; countdown tiles are dropped', () => {
  const out = cleanSiteText(['Width', '310', 'Rooms', '2', 'Starts', '7:30', '51', 'Hours', '07', 'Minutes', 'Days', '12:03:44'].join('\n'), T1);
  assert.equal(out, ['Width', '310', 'Rooms', '2', 'Starts', '7:30'].join('\n'));
});

test('sites (review 8): "today" is also stripped in the site\'s own time zone; stored text is not truncated', async () => {
  const evening = new Date('2031-07-30T23:30:00Z');
  assert.equal(cleanSiteText('31 July 2031\nHello', evening, ['Europe/Lisbon']), 'Hello');
  assert.equal(cleanSiteText('31 July 2031\nHello', evening), '31 July 2031\nHello');
  const { w, pass, done } = await setup();
  const big = (last) => Array.from({ length: 9000 }, (_, i) => `Line number ${i}`).concat(last).join('\n'); // ~130 KB, over the old 50 KB store cap
  w.pages['https://g.test/a'] = big('The end v1'); w.pages['https://g.test/b'] = page('About');
  await pass(T1);
  w.pages['https://g.test/a'] = big('The end v2');
  const r = await pass(T2);
  assert.equal(r.items.length, 1);
  assert.ok(r.items[0].diff.split('\n').length < 12, 'diff should be a few lines, not the whole tail');
  assert.match(r.items[0].diff, /\+ The end v2\n- The end v1/);
  await done();
});

test('deploys (review 3): version bumps are never lost; failures and caps keep the scan window', async () => {
  const { w, pass, done } = await setup();
  const bump = (sha, v) => ({ sha, html_url: `u/${sha}`, commit: { message: `bump ${v}`, committer: { date: '2026-10-30T08:30:00Z' } }, author: { login: 'alex' } });
  const detail = (v) => ({ files: [{ filename: 'apps/web/VERSION', patch: `@@\n-1.0.0\n+${v}` }] });
  await pass(T1);
  w.commits = [bump('cccc', '1.0.3'), bump('bbbb', '1.0.2'), bump('aaaa', '1.0.1')];
  w.commitDetail = { aaaa: detail('1.0.1'), cccc: detail('1.0.3') }; // bbbb's detail fetch fails
  const r1 = await pass(T2);
  assert.deepEqual(r1.items.map((i) => i.title.match(/web (\S+)/)[1]).sort(), ['1.0.1', '1.0.3']);
  assert.ok(r1.errors.some((e) => /version/.test(e)));
  w.commitDetail.bbbb = detail('1.0.2');
  const r2 = await pass(new Date('2026-10-30T10:00:00Z')); // the failed commit is retried, the others are not repeated
  assert.deepEqual(r2.items.map((i) => i.title.match(/web (\S+)/)[1]), ['1.0.2']);
  assert.deepEqual((await pass(new Date('2026-10-30T11:00:00Z'))).items, []);
  // more than 5 releases/deployments in one pass: none dropped
  w.releases = Array.from({ length: 8 }, (_, i) => ({ tagName: `v${i}`, publishedAt: '2026-10-30T08:00:00Z' }));
  w.deployments = Array.from({ length: 8 }, (_, i) => ({ id: 100 + i }));
  assert.equal((await pass(new Date('2026-10-30T12:00:00Z'))).items.length, 16);
  assert.ok(w.ghCalls.some((c) => /--limit 30/.test(c)) && w.ghCalls.some((c) => /per_page=30/.test(c)));
  await done();
});

test('drive (review 4): wind-down defers files, pages are followed, mime filter is in the query', async () => {
  const { w, pass, done } = await setup();
  await pass(T1);
  const doc = (id, mt) => ({ id, name: `Doc ${id}`, mimeType: 'application/vnd.google-apps.document', createdTime: '2026-10-30T08:10:00Z', modifiedTime: mt });
  w.files.northwind = [doc('a', '2026-10-30T08:20:00Z')];
  w.files2 = { northwind: [doc('b', '2026-10-30T08:25:00Z')] };
  w.docs.a = 'A'; w.docs.b = 'B';
  const wound = await pass(T2, { budget: { softMs: -1 } }); // out of time before any file is read
  assert.deepEqual(wound.items, []);
  const p = w.driveParams[0];
  assert.match(p.q, /mimeType='application\/vnd\.google-apps\.document'/);
  assert.equal(p.orderBy, 'modifiedTime');
  const later = await pass(new Date('2026-10-30T09:05:00Z')); // lastPass was held back, so both files are still found
  assert.deepEqual(later.items.map((i) => i.title.match(/"Doc (\w)"/)[1]).sort(), ['a', 'b']);
  assert.deepEqual((await pass(new Date('2026-10-30T10:00:00Z'))).items, []);
  await done();
});

test('drive (review 8): a Bluebird Books file found in the northwind account is filed under bluebird-books', async () => {
  const { w, pass, done } = await setup();
  await pass(T1);
  w.files.northwind = [{ id: 'j', name: 'Bluebird Books catalogue', mimeType: 'application/vnd.google-apps.spreadsheet', createdTime: '2026-10-01T00:00:00Z', modifiedTime: '2026-10-30T08:30:00Z' }];
  assert.equal((await pass(T2)).items[0].business, 'bluebird-books');
  await done();
});

test('calendar (review 5): an old event rescheduled into the window is a change; one that leaves it is reported', async () => {
  const { w, pass, done } = await setup();
  const ev = (o) => ({ id: 'e1', status: 'confirmed', summary: 'Launch', start: { dateTime: '2026-11-04T08:00:00Z' }, end: { dateTime: '2026-11-04T09:00:00Z' }, created: '2026-09-01T00:00:00Z', updated: '2026-09-01T00:00:00Z', ...o });
  w.events.northwind = [ev({ id: 'stay' })];
  await pass(T1);
  w.events.northwind = [ev({ id: 'stay' }), ev({ id: 'moved-in', updated: '2026-10-30T08:30:00Z' }), ev({ id: 'rolled-in' })];
  const r2 = await pass(T2);
  assert.deepEqual(r2.items.map((i) => i.id.split(':')[2]), ['moved-in']);
  assert.match(r2.items[0].title, /now in the next 7 days/);
  w.events.northwind = [ev({ id: 'stay' }), ev({ id: 'rolled-in' })];
  const r3 = await pass(new Date('2026-10-30T10:00:00Z'));
  assert.equal(r3.items.length, 1);
  assert.match(r3.items[0].title, /"Launch".*left the next 7 days/);
  await done();
});

test('hard stop (review 6): a hung source is abandoned and reported, temp dirs are removed, others still return', async () => {
  const { w, pass, done } = await setup();
  const count = async () => (await fs.readdir(os.tmpdir())).filter((n) => n.startsWith('notice-feed-')).length;
  const before = await count();
  await pass(T1);
  w.files.northwind = [{ id: 'h', name: 'Hung', mimeType: 'application/vnd.google-apps.document', createdTime: '2026-10-30T08:10:00Z', modifiedTime: '2026-10-30T08:20:00Z' }];
  w.beforeExport = () => new Promise(() => {}); // the export never finishes
  w.releases = [{ tagName: 'v9', publishedAt: '2026-10-30T08:30:00Z' }];
  const t0 = Date.now();
  const r = await pass(T2, { budget: { softMs: 300, hardMs: 600 } });
  assert.ok(Date.now() - t0 < 5000);
  assert.ok(r.errors.some((e) => /^drive: .*timed out/.test(e)));
  assert.equal(r.items.filter((i) => i.source === 'deploy').length, 1);
  assert.equal(await count(), before);
  await done();
});

test('exec (review 6): a timed-out command is killed together with its children', async () => {
  const { _exec } = await import('../feed.mjs');
  const pidFile = path.join(os.tmpdir(), `feed-pid-${process.pid}`);
  await assert.rejects(_exec('sh', ['-c', `sleep 30 & echo $! > ${pidFile}; wait`], { timeout: 400 }), /timed out/);
  const pid = Number(await fs.readFile(pidFile, 'utf8'));
  await new Promise((r) => setTimeout(r, 200));
  assert.throws(() => process.kill(pid, 0), /ESRCH/);
  await fs.rm(pidFile, { force: true });
});

test('isolation (review 7): one bad event, message or page does not fail its source; failed mail is retried', async () => {
  const { w, pass, done } = await setup();
  await pass(T1);
  // calendar: an event whose description is not a string
  const ok = { id: 'ok', summary: 'Fine', start: { dateTime: '2026-11-02T08:00:00Z' }, end: { dateTime: '2026-11-02T09:00:00Z' }, created: '2026-10-30T08:30:00Z' };
  w.events.northwind = [{ ...ok, id: 'bad', description: { not: 'a string' } }, ok];
  // email: the first message cannot be read
  w.mail.northwind = ['m1', 'm2'];
  w.messages.m1 = undefined;
  w.messages.m2 = mail('m2', 'Second campaign', 'Wed, 30 Oct 2026 08:30:00 +0000');
  // pages: one throws
  w.pages['https://g.test/a'] = () => { throw new Error('page boom'); };
  w.pages['https://g.test/b'] = page('About');
  const r = await pass(T2);
  assert.ok(r.items.some((i) => /Fine/.test(i.title)));
  assert.ok(r.items.some((i) => i.source === 'email' && /Second campaign/.test(i.title)));
  for (const re of [/calendar northwind event bad/, /email northwind\/northwind m1/, /site https:\/\/g\.test\/a: page boom/]) assert.ok(r.errors.some((e) => re.test(e)), String(re));
  w.messages.m1 = mail('m1', 'First campaign', 'Wed, 30 Oct 2026 08:40:00 +0000'); // fixed: retried because it was never marked seen
  const r2 = await pass(new Date('2026-10-30T10:00:00Z'));
  assert.deepEqual(r2.items.filter((i) => i.source === 'email').map((i) => i.title.match(/"([^"]+)"/)[1]), ['First campaign']);
  await done();
});

test('baseline (review 8): a failed baseline is not recorded; unexpected list responses keep state', async () => {
  const { w, stateDir, pass, done } = await setup();
  w.failReleases = true;
  w.mail.northwind = ['m1']; w.messages.m1 = mail('m1', 'Hello', 'Wed, 30 Oct 2026 08:30:00 +0000');
  w.fail = (key) => key === 'gmail users messages get';
  w.calRaw = { error: 'nope' }; // calendar returns something that is not a list
  const r1 = await pass(T1);
  assert.ok(r1.errors.length >= 3);
  const files = await fs.readdir(stateDir);
  assert.equal(JSON.parse(await fs.readFile(path.join(stateDir, 'email.json'), 'utf8')).baselined['northwind/northwind'], undefined, 'a broken account is not marked baselined');
  assert.deepEqual(JSON.parse(await fs.readFile(path.join(stateDir, 'calendar.json'), 'utf8')).accounts, {}, 'no account is baselined from a bad response');
  assert.ok(!JSON.parse(await fs.readFile(path.join(stateDir, 'deploy.json'), 'utf8')).repos['o/northwind'], 'repo with a failed baseline stays unbaselined');
  // once everything works, the first good pass is the baseline: silent, and the campaign it saw is not "new" later
  w.failReleases = false; w.fail = null; w.calRaw = null;
  const r2 = await pass(T2);
  assert.deepEqual(r2.items, []);
  assert.deepEqual((await pass(new Date('2026-10-30T10:00:00Z'))).items, []);
  await done();
});

test('sites (re-review): a second real edit on a chatty page is reported on its own schedule, not hidden', async () => {
  const { w, pass, done } = await setup();
  const url = 'https://g.test/a';
  let wobble = true, n = 0, starts = 'Starts November', refund = null;
  w.pages[url] = () => ({ url, status: 200, text: page(starts, ...(refund ? [refund] : []), ...(wobble ? [`Tile ${n++ % 2}`] : [])) });
  w.pages['https://g.test/b'] = page('About');
  await pass(hour(0)); // wobbles at baseline: chatty
  wobble = false;
  starts = 'Starts December';
  assert.deepEqual((await pass(hour(1))).items, []); // first sight: pending
  refund = 'Refund window 14 days'; // a second edit lands while the first is still pending
  const r2 = await pass(hour(2));
  assert.equal(r2.items.length, 1);
  assert.match(r2.items[0].diff, /\+ Starts December\n- Starts November/);
  assert.doesNotMatch(r2.items[0].diff, /Refund window/);
  const r3 = await pass(hour(3));
  assert.equal(r3.items.length, 1);
  assert.match(r3.items[0].diff, /\+ Refund window 14 days/);
  assert.deepEqual((await pass(hour(4))).items, []);
  await done();
});

test('calendar (re-review): all-day events are not reported as "left the next 7 days"', async () => {
  const { w, pass, done } = await setup();
  const allDay = { id: 'ad', summary: 'Stay', start: { date: '2026-11-01' }, end: { date: '2026-11-03' }, created: '2026-09-01T00:00:00Z', updated: '2026-09-01T00:00:00Z' };
  w.events.northwind = [allDay];
  await pass(T1);
  w.events.northwind = []; // no longer listed (e.g. calendar-local midnight passed)
  assert.deepEqual((await pass(T2)).items, []);
  await done();
});

test('email (re-review): a broken account does not keep the others on baseline', async () => {
  const { w, pass, done } = await setup();
  w.fail = (key, account) => account === 'acme' && key === 'gmail users messages list';
  const r1 = await pass(T1);
  assert.ok(r1.errors.some((e) => /email acme\/acme/.test(e)));
  const d = 'Wed, 30 Oct 2026 08:30:00 +0000';
  w.mail.northwind = ['m1']; w.messages.m1 = mail('m1', 'Northwind campaign', d);
  const r2 = await pass(T2);
  assert.deepEqual(r2.items.filter((i) => i.source === 'email').map((i) => i.business), ['northwind']);
  await done();
});

test('deploys (re-review): version-bump scan looks back 24 h', async () => {
  const { w, pass, done } = await setup();
  await pass(T1);
  w.commits = [];
  await pass(T2);
  const since = w.ghCalls.filter((c) => /commits\?/.test(c)).at(-1).match(/since=([^&]+)/)[1];
  assert.equal(Date.parse(since), T1.getTime() - 24 * 3600_000); // last complete scan (T1) minus 24 h
  await done();
});

test('zonesFor maps a country domain to its zone and leaves other hosts and bad URLs empty', () => {
  const cases = {
    'https://www.example.co.uk/a': 'Europe/London',
    'https://example.ie/': 'Europe/Dublin',
    'https://example.co.nz/': 'Pacific/Auckland',
    'https://example.de/': 'Europe/Berlin',
    'https://example.fr/': 'Europe/Paris',
    'https://example.com.au/x': 'Australia/Sydney',
    'https://example.ca/': 'America/Toronto',
    'https://example.jp/': 'Asia/Tokyo',
  };
  for (const [url, zone] of Object.entries(cases)) assert.deepEqual(zonesFor(url), [zone], url);
  assert.deepEqual(zonesFor('https://example.com/'), []);
  assert.deepEqual(zonesFor('https://notau.example.org/'), []);
  assert.deepEqual(zonesFor('not a url'), []);
});
