import { spawn } from 'node:child_process';
import { promises as fs, rmSync } from 'node:fs';
import os from 'node:os';
import path from 'node:path';
import { pathToFileURL } from 'node:url';
import { loadConfig, stateDir } from './util.mjs';
import { fetchPage as defaultFetchPage, htmlToText, lineDiff as textLineDiff, normalize, sha } from './text.mjs';

export const DEFAULT_STATE_DIR = path.join(stateDir(), 'feed');

export const TEXT_CAP = 60_000;          // max characters of extracted text per item
const SOFT_BUDGET_MS = 55_000;           // wind down: start no new work, keep what is unfinished for the next pass
const SOURCE_BUDGET_MS = 80_000;         // hard stop: a source still running is abandoned (and reported)
const OVERLAP_MS = 10 * 60_000;          // Drive/Gmail look-back overlap; (id, modifiedTime) dedupes it
const DRIVE_ITEM_CAP = 10;               // items per account per pass
const DOWNLOAD_FILE_CAP = 3;             // binary downloads per pass
const DOWNLOAD_BYTE_CAP = 80 * 1024 * 1024;
const SHEET_COOLDOWN_MS = 6 * 3600_000;  // a busy spreadsheet is reported at most once per 6 h
const SITE_CONCURRENCY = 6;
const SITE_TEXT_STORE_CAP = 200_000;     // the same cap fetchPage applies, so stored text is never a truncated copy of what is diffed
const CHATTY_MS = 48 * 3600_000;         // how long a wobbly page stays "chatty" after it last wobbled

// ---------------------------------------------------------------------------------------
// Site noise rules. Lines matching these are dropped before hashing (and before diffing), so a
// ticking countdown or a rotating id doesn't count as a change. Kept deliberately small; the
// adaptive learning in siteSource (learnVolatile) handles whatever these miss.
export const SITE_IGNORE = [
  /\b\d+\s*(?:days?|hours?|hrs?|minutes?|mins?|seconds?|secs?)\s+(?:left|remaining|to go)\b/i, // "51 hours left"
  /^\d{1,2}\s*:\s*\d{2}\s*:\s*\d{2}$/,                                                       // bare clock with seconds "12:03:44" ("7:30" is real content)
  /\bsold out in \d+/i,
  /\b(?:only )?\d+ (?:left in stock|people (?:are )?(?:viewing|looking))/i,                  // live stock / viewer counters
  /\b(?:csrf|nonce|sessionid|cache[-_ ]?bust)\b/i,                                            // rotating tokens that leak into text
];
// Countdown tiles render as "51" / "Hours" / "07" / "Minutes", one per line. A bare 1-3 digit
// line is only dropped next to such a label (spec table cells like "370" or "2" stay), and a
// label line only next to a number or another label.
const TILE_LABEL = /^(?:days?|hours?|hrs?|minutes?|mins?|seconds?|secs?)$/i;
const TILE_NUMBER = /^\d{1,3}$/;
// Long hex/uuid-like tokens (cache-busting ids, build ids) are replaced with "#" rather than dropping the line.
const TOKEN_RE = /\b(?:[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}|[0-9a-f]{20,})\b/gi;

export function cleanSiteText(text, now = new Date(), zones = []) {
  const todayForms = todayDateForms(now, zones);
  const raw = String(text).split('\n').map((l) => l.replace(TOKEN_RE, '#')).filter(Boolean);
  return raw
    .filter((l, i) => {
      if (SITE_IGNORE.some((re) => re.test(l)) || isTodayStamp(l, todayForms)) return false;
      const near = (re) => re.test(raw[i - 1] ?? '') || re.test(raw[i + 1] ?? '');
      if (TILE_NUMBER.test(l) && near(TILE_LABEL)) return false;
      if (TILE_LABEL.test(l) && (near(TILE_NUMBER) || near(TILE_LABEL))) return false;
      return true;
    })
    .join('\n');
}

// A line that is only today's date (or a "last updated <today>" style stamp) is dropped. A
// date inside a longer sentence ("launching 30 October") is kept.
function todayDateForms(now, zones = []) {
  const months = ['january', 'february', 'march', 'april', 'may', 'june', 'july', 'august', 'september', 'october', 'november', 'december'];
  const forms = [];
  for (const zone of ['UTC', ...zones]) {
    let parts;
    try { parts = new Intl.DateTimeFormat('en-GB', { timeZone: zone, year: 'numeric', month: 'numeric', day: 'numeric' }).formatToParts(new Date(now)); } catch { continue; }
    const get = (t) => Number(parts.find((p) => p.type === t)?.value);
    const day = get('day'), mon = get('month') - 1, yr = get('year');
    const M = months[mon], m3 = M.slice(0, 3);
    forms.push(`${day} ${M} ${yr}`, `${M} ${day}, ${yr}`, `${M} ${day} ${yr}`, `${day} ${m3} ${yr}`, `${m3} ${day}, ${yr}`,
      `${String(day).padStart(2, '0')}/${String(mon + 1).padStart(2, '0')}/${yr}`, `${day}/${mon + 1}/${yr}`,
      `${yr}-${String(mon + 1).padStart(2, '0')}-${String(day).padStart(2, '0')}`);
  }
  return forms.map((f) => normalize(f));
}
function isTodayStamp(line, forms) {
  const n = normalize(line).replace(/^(?:last )?(?:updated|modified|as of|today(?: is)?)[:\s-]*/, '').replace(/[.,]$/, '');
  return n.length < 40 && forms.includes(n);
}
const TLD_ZONES = { uk: 'Europe/London', ie: 'Europe/Dublin', nz: 'Pacific/Auckland', de: 'Europe/Berlin', fr: 'Europe/Paris', au: 'Australia/Sydney', ca: 'America/Toronto', jp: 'Asia/Tokyo' };
export const zonesFor = (url) => {
  try {
    const zone = TLD_ZONES[new URL(url).hostname.split('.').pop()];
    return zone ? [zone] : [];
  } catch { return []; }
};

// ---------------------------------------------------------------------------------------
// Runners (injected in tests).
// Children run in their own process group: the gws wrapper is a zsh script that does not exec
// gws, so killing only the wrapper would leave the real process running.
const children = new Set();
const TEMP_DIRS = new Set(); // download dirs in use; removed on every exit path (incl. timeout, and SIGTERM in the CLI)
export function killChildren() {
  for (const c of children) { try { process.kill(-c.pid, 'SIGKILL'); } catch { try { c.kill('SIGKILL'); } catch { /* gone */ } } }
  children.clear();
}
function exec(cmd, args, { timeout = 60_000, maxBuffer = 64 * 1024 * 1024, cwd } = {}) {
  return new Promise((resolve, reject) => {
    let child;
    try { child = spawn(cmd, args, { cwd, detached: true, stdio: ['ignore', 'pipe', 'pipe'] }); } catch (e) { reject(e); return; }
    children.add(child);
    const out = [], err = [];
    let outLen = 0, errLen = 0, done = false, timer;
    const label = `${path.basename(cmd)} ${args.slice(0, 4).join(' ')}`;
    const kill = () => { try { process.kill(-child.pid, 'SIGKILL'); } catch { try { child.kill('SIGKILL'); } catch { /* gone */ } } };
    const finish = (fn, v) => { if (done) return; done = true; clearTimeout(timer); children.delete(child); fn(v); };
    timer = setTimeout(() => { kill(); finish(reject, new Error(`${label}: timed out after ${timeout / 1000} s`)); }, timeout);
    child.stdout.on('data', (d) => { outLen += d.length; if (outLen > maxBuffer) { kill(); finish(reject, new Error(`${label}: output too large`)); } else out.push(d); });
    child.stderr.on('data', (d) => { if (errLen < 65_536) { err.push(d); errLen += d.length; } });
    child.on('error', (e) => finish(reject, new Error(`${label}: ${e.message}`)));
    child.on('close', (code, signal) => {
      if (code === 0) return finish(resolve, Buffer.concat(out).toString('utf8'));
      const stderr = Buffer.concat(err).toString('utf8');
      const first = stderr.split('\n').find((l) => l.trim() && !/keyring backend/i.test(l)) ?? `exit ${code ?? signal}`;
      finish(reject, new Error(`${label}: ${first.slice(0, 300)}`));
    });
  });
}
export const _exec = exec; // test hook
function parseJson(out) {
  const t = String(out).trim();
  if (!t) return null;
  try { return JSON.parse(t); } catch { /* maybe leading log lines */ }
  const i = t.search(/[[{]/);
  if (i >= 0) { try { return JSON.parse(t.slice(i)); } catch { /* fall through */ } }
  return t;
}

export function defaultRunners() {
  const GWS = process.env.PINGU_GWS_RUNNER || process.env.GWS;
  return {
    async gws(account, args, { output } = {}) {
      if (!GWS) throw new Error('PINGU_GWS_RUNNER is not set (the Google Workspace CLI account runner, called as <runner> run <alias> ...)');
      const a = ['run', account, ...args];
      if (output) a.push('--output', output);
      const parsed = parseJson(await exec(GWS, a, { timeout: 60_000, cwd: output ? path.dirname(output) : undefined }));
      if (parsed && typeof parsed === 'object' && parsed.error && !parsed.files && !parsed.items && !parsed.messages) {
        throw new Error(`gws ${args.slice(0, 3).join(' ')}: ${JSON.stringify(parsed.error).slice(0, 300)}`);
      }
      return parsed;
    },
    async gh(args) { return parseJson(await exec('gh', args, { timeout: 30_000 })); },
    fetchPage: (url) => defaultFetchPage(url, { timeoutMs: 15_000 }),
  };
}

// ---------------------------------------------------------------------------------------
// Small utilities.
const iso = (d) => new Date(d).toISOString();
const cap = (s, n = TEXT_CAP) => (String(s).length > n ? String(s).slice(0, n) : String(s));
// A list response whose list is missing or not an array means the call did not really work
// (an error body, a changed API): throw so the source keeps its state instead of recording "nothing".
function listOf(res, key, what) {
  if (!res || typeof res !== 'object' || !Array.isArray(res[key])) throw new Error(`${what}: unexpected response (no "${key}" array)`);
  return res[key];
}

async function readJson(file) {
  try { return JSON.parse(await fs.readFile(file, 'utf8')); } catch { return null; }
}
async function writeJsonAtomic(file, data) {
  await fs.mkdir(path.dirname(file), { recursive: true });
  const tmp = `${file}.${process.pid}.${Date.now()}.tmp`;
  await fs.writeFile(tmp, JSON.stringify(data));
  await fs.rename(tmp, file);
}
async function pool(list, n, fn) {
  const out = new Array(list.length);
  let next = 0;
  await Promise.all(Array.from({ length: Math.min(n, list.length) }, async () => {
    while (next < list.length) { const i = next++; out[i] = await fn(list[i], i); }
  }));
  return out;
}
function limiter(n) {
  let active = 0;
  const queue = [];
  const release = () => { active--; queue.shift()?.(); };
  return async (fn) => {
    if (active >= n) await new Promise((r) => queue.push(r));
    active++;
    try { return await fn(); } finally { release(); }
  };
}
// lineDiff from text.mjs gives up on big inputs (rows × columns > 4 M), listing the whole new text
// as added. Pages and decks can be that big, so trim the lines both sides share (keeping two lines
// of context) and diff only the part in the middle.
function lineDiff(before, after, opts) {
  const a = String(before).split('\n'), b = String(after).split('\n');
  let p = 0;
  while (p < a.length && p < b.length && a[p] === b[p]) p++;
  let s = 0;
  while (s < a.length - p && s < b.length - p && a[a.length - 1 - s] === b[b.length - 1 - s]) s++;
  if (p === a.length && p === b.length) return '';
  const lo = Math.max(0, p - 2), hi = Math.min(s, 2);
  const mid = textLineDiff(a.slice(lo, a.length - s + hi).join('\n'), b.slice(lo, b.length - s + hi).join('\n'), opts);
  return [lo > 0 ? '…' : null, mid, a.length - s + hi < a.length ? '…' : null].filter((x) => x !== null && x !== '').join('\n');
}
const emailOf = (s) => (String(s ?? '').match(/[\w.+'-]+@[\w.-]+\.\w+/)?.[0] ?? '').toLowerCase();

// Which accounts to read, and which business each belongs to.
function accountMap(config) {
  const map = new Map(); // account → business
  for (const [biz, b] of Object.entries(config.businesses ?? {})) for (const a of b.accounts ?? []) if (!map.has(a)) map.set(a, biz);
  if (!map.has('personal')) map.set('personal', 'personal');
  return map;
}
function businessFor(config, file, account, fallback) {
  const name = String(file.name ?? '').toLowerCase().replace(/[-_]+/g, ' ');
  const squashed = name.replace(/\s+/g, '');
  const hits = Object.keys(config.businesses ?? {}).filter((biz) => {
    if (biz === 'personal') return false;
    const words = biz.replace(/-/g, ' ').toLowerCase();
    return name.includes(words) || squashed.includes(words.replace(/\s+/g, ''));
  });
  return hits.length === 1 ? hits[0] : fallback;
}

// ---------------------------------------------------------------------------------------
// Text extraction from Drive files.
const GDOC = 'application/vnd.google-apps.document';
const GSLIDES = 'application/vnd.google-apps.presentation';
const GSHEET = 'application/vnd.google-apps.spreadsheet';
const PPTX = 'application/vnd.openxmlformats-officedocument.presentationml.presentation';
const DOCX = 'application/vnd.openxmlformats-officedocument.wordprocessingml.document';

export function fileKind(file) {
  const mt = file.mimeType ?? '';
  const name = (file.name ?? '').toLowerCase();
  if (mt === GDOC) return 'gdoc';
  if (mt === GSLIDES) return 'gslides';
  if (mt === GSHEET) return 'gsheet';
  if (mt === PPTX || name.endsWith('.pptx')) return 'pptx';
  if (mt === DOCX || name.endsWith('.docx')) return 'docx';
  if (mt === 'application/pdf' || name.endsWith('.pdf')) return 'pdf';
  if (mt === 'text/plain' || mt === 'text/markdown' || /\.(txt|md)$/.test(name)) return 'text';
  return null; // folders, images, CAD files, zips, drawio … are not text-ish
}

const xmlUnescape = (s) => s.replace(/&(#x[0-9a-f]+|#\d+|amp|lt|gt|quot|apos);/gi, (m, e) => {
  if (e[0] === '#') { const c = e[1].toLowerCase() === 'x' ? parseInt(e.slice(2), 16) : parseInt(e.slice(1), 10); return Number.isFinite(c) && c >= 0 && c <= 0x10ffff ? String.fromCodePoint(c) : m; }
  return { amp: '&', lt: '<', gt: '>', quot: '"', apos: "'" }[e.toLowerCase()];
});
const unzipList = async (file) => (await exec('unzip', ['-Z1', file], { timeout: 30_000 })).split('\n').filter(Boolean);
const unzipRead = (file, entry) => exec('unzip', ['-p', file, entry], { timeout: 30_000 });

export function pptxSlideText(xml, n) {
  const hidden = / show="0"/.test(xml.slice(0, 800));
  const lines = [];
  for (const m of xml.matchAll(/<a:p[ >][\s\S]*?<\/a:p>/g)) {
    const t = xmlUnescape([...m[0].replace(/<a:br\s*\/>/g, '<a:t>\n</a:t>').matchAll(/<a:t(?:\s[^>]*)?>([^<]*)<\/a:t>/g)].map((r) => r[1]).join('')).replace(/\s+/g, ' ').trim();
    if (t) lines.push(t);
  }
  return `--- Slide ${n}${hidden ? ' (hidden)' : ''}\n${lines.join('\n')}`;
}
async function pptxText(file) {
  const names = await unzipList(file);
  const slideNames = names.filter((n) => /^ppt\/slides\/slide\d+\.xml$/.test(n));
  // Display order comes from presentation.xml (file numbers drift after reordering slides).
  let ordered = slideNames.slice().sort((a, b) => parseInt(a.match(/\d+/)[0], 10) - parseInt(b.match(/\d+/)[0], 10));
  try {
    const pres = await unzipRead(file, 'ppt/presentation.xml');
    const rels = await unzipRead(file, 'ppt/_rels/presentation.xml.rels');
    const target = new Map([...rels.matchAll(/<Relationship\b[^>]*>/g)].map((m) => [m[0].match(/\bId="([^"]+)"/)?.[1], m[0].match(/\bTarget="([^"]+)"/)?.[1]]));
    const order = [...pres.matchAll(/<p:sldId\b[^>]*\br:id="([^"]+)"/g)]
      .map((m) => target.get(m[1])).filter(Boolean)
      .map((t) => `ppt/${t.replace(/^\/?(?:ppt\/)?/, '')}`).filter((n) => slideNames.includes(n));
    if (order.length === slideNames.length) ordered = order;
  } catch { /* keep file-number order */ }
  const out = [];
  let total = 0;
  for (let i = 0; i < ordered.length && total < TEXT_CAP * 1.2; i++) {
    const block = pptxSlideText(await unzipRead(file, ordered[i]), i + 1);
    out.push(block);
    total += block.length;
  }
  return out.join('\n');
}
async function docxText(file) {
  const xml = await unzipRead(file, 'word/document.xml');
  const lines = [];
  for (const m of xml.matchAll(/<w:p[ >][\s\S]*?<\/w:p>/g)) {
    const t = xmlUnescape([...m[0].replace(/<w:tab\s*\/>/g, '<w:t> </w:t>').replace(/<w:br\s*\/>/g, '<w:t>\n</w:t>').matchAll(/<w:t(?:\s[^>]*)?>([^<]*)<\/w:t>/g)].map((r) => r[1]).join('')).replace(/[ \t]+/g, ' ').trim();
    if (t) lines.push(t);
  }
  return lines.join('\n');
}
async function pdfText(file) {
  try { return (await exec('pdftotext', ['-layout', '-q', file, '-'], { timeout: 30_000 })).replace(/\f/g, '\n'); } catch { return ''; } // no pdftotext → no text
}

// extractFileText({ run, account, file, workDir, budget? }) → text (≤ 60 KB) or ''.
// `file` is a Drive files.list entry. Never throws. `budget` ({files, bytes}) caps binary downloads.
export async function extractFileText({ run, account, file, workDir, budget }) {
  try {
    const kind = fileKind(file);
    if (!kind || kind === 'gsheet') return '';
    await fs.mkdir(workDir, { recursive: true });
    const base = path.join(workDir, String(file.id).replace(/[^\w-]/g, '_'));
    const readOut = async (p, res) => {
      try { return await fs.readFile(p, 'utf8'); } catch { return typeof res === 'string' ? res : ''; }
    };
    if (kind === 'gdoc' || kind === 'gslides') {
      const out = `${base}.txt`;
      const res = await run.gws(account, ['drive', 'files', 'export', '--params', JSON.stringify({ fileId: file.id, mimeType: 'text/plain' })], { output: out });
      return cap(clean(await readOut(out, res)));
    }
    const size = Number(file.size ?? 0);
    if (budget) {
      if (budget.files >= DOWNLOAD_FILE_CAP || budget.bytes + size > DOWNLOAD_BYTE_CAP) return '';
      budget.files++; budget.bytes += size;
    }
    const out = `${base}.${kind === 'text' ? 'txt' : kind}`;
    try {
      const res = await run.gws(account, ['drive', 'files', 'get', '--params', JSON.stringify({ fileId: file.id, alt: 'media', supportsAllDrives: true })], { output: out });
      let text = '';
      if (kind === 'pptx') text = await pptxText(out);
      else if (kind === 'docx') text = await docxText(out);
      else if (kind === 'pdf') text = await pdfText(out);
      else text = await readOut(out, res);
      return cap(clean(text));
    } finally {
      await fs.rm(out, { force: true });
    }
  } catch {
    return '';
  }
}
const clean = (t) => String(t).replace(/\r/g, '').replace(/[ \t]+\n/g, '\n').replace(/\n{3,}/g, '\n\n').trim();

// ---------------------------------------------------------------------------------------
// Drive
// Text-ish mime types, also put in the list query so folders, images and CAD files don't fill the page.
// (A .md/.txt stored as application/octet-stream is not asked for; fileKind still accepts one by name.)
const DRIVE_MIMES = [GDOC, GSLIDES, GSHEET, PPTX, DOCX, 'application/pdf', 'text/plain', 'text/markdown', 'text/x-markdown'];
const DRIVE_PAGES = 3; // × 100 files per account per pass; the rest waits for the next pass

async function listDriveFiles(ctx, account, since) {
  const q = `modifiedTime > '${iso(since)}' and trashed=false and (${DRIVE_MIMES.map((m) => `mimeType='${m}'`).join(' or ')})`;
  const files = [];
  let pageToken;
  for (let page = 0; page < DRIVE_PAGES; page++) {
    const res = await ctx.run.gws(account, ['drive', 'files', 'list', '--params', JSON.stringify({
      q, fields: 'nextPageToken,files(id,name,mimeType,modifiedTime,createdTime,owners(emailAddress),lastModifyingUser(emailAddress),webViewLink,parents,size)',
      supportsAllDrives: true, includeItemsFromAllDrives: true, corpora: 'allDrives', orderBy: 'modifiedTime', pageSize: 100, ...(pageToken ? { pageToken } : {}),
    })]);
    files.push(...listOf(res, 'files', `drive ${account}`));
    pageToken = res.nextPageToken;
    if (!pageToken) break;
  }
  // Oldest first, so anything not reached is simply picked up from where this pass stopped.
  return { files: files.filter((f) => fileKind(f)), reachedUntil: pageToken ? files.at(-1)?.modifiedTime : null };
}

async function driveSource(ctx, prev) {
  const items = [];
  const errors = [];
  const state = { accounts: { ...(prev?.accounts ?? {}) } };
  const budget = { files: 0, bytes: 0 };
  const claimed = new Set(); // a file shared into several accounts is reported once (first account in config order)
  const workDir = await fs.mkdtemp(path.join(os.tmpdir(), 'notice-feed-'));
  ctx.tempDirs.add(workDir);
  const accounts = [...ctx.accounts.keys()];
  try {
    // Phase 1: list every account in parallel.
    const listed = await pool(accounts, 3, async (account) => {
      const st = prev?.accounts?.[account];
      const lastPass = st?.lastPass ? Date.parse(st.lastPass) : null;
      const since = st ? lastPass - OVERLAP_MS : ctx.now.getTime() - 24 * 3600_000;
      try {
        return { account, st, since, ...(await listDriveFiles(ctx, account, since)) };
      } catch (e) {
        errors.push(`drive ${account}: ${e.message}`);
        return null;
      }
    });
    // Phase 2: in account order, pick what is new, extract text, build items.
    for (const L of listed) {
      if (!L) continue;
      const { account, st, since, files, reachedUntil } = L;
      const baseline = !st;
      const seen = { ...(st?.seen ?? {}) };
      const texts = { ...(st?.texts ?? {}) };
      const emitted = { ...(st?.emitted ?? {}) };
      let take = files.filter((f) => seen[f.id] !== f.modifiedTime);
      let deferred = [];
      if (baseline) {
        for (const f of files) seen[f.id] = f.modifiedTime;
        take = [];
      } else {
        // Busy spreadsheets: at most one item per 6 h per file.
        const quiet = take.filter((f) => fileKind(f) === 'gsheet' && emitted[f.id] && Date.parse(f.modifiedTime) - Date.parse(emitted[f.id]) <= SHEET_COOLDOWN_MS);
        for (const f of quiet) seen[f.id] = f.modifiedTime;
        take = take.filter((f) => !quiet.includes(f));
        // Already reported through another account.
        for (const f of take.filter((g) => claimed.has(`${g.id}:${g.modifiedTime}`))) seen[f.id] = f.modifiedTime;
        take = take.filter((f) => !claimed.has(`${f.id}:${f.modifiedTime}`));
        deferred = take.slice(DRIVE_ITEM_CAP);
        take = take.slice(0, DRIVE_ITEM_CAP);
      }
      for (const f of take) claimed.add(`${f.id}:${f.modifiedTime}`);
      const done = new Set();
      await pool(take, 3, async (f) => {
        if (ctx.expired()) return; // wind-down: this file stays unseen and holds lastPass back
        try {
          const kind = fileKind(f);
          const isNew = Date.parse(f.createdTime ?? 0) > since;
          const who = (isNew ? f.owners?.[0]?.emailAddress : f.lastModifyingUser?.emailAddress) ?? f.lastModifyingUser?.emailAddress ?? f.owners?.[0]?.emailAddress;
          const text = await extractFileText({ run: ctx.run, account, file: f, workDir, budget });
          const before = texts[f.id]?.text;
          let diff;
          if (!isNew && before !== undefined && text) diff = lineDiff(before, text);
          seen[f.id] = f.modifiedTime;
          if (text) texts[f.id] = { mt: f.modifiedTime, text };
          if (kind === 'gsheet') emitted[f.id] = f.modifiedTime;
          if (diff === '') return; // formatting-only edit: nothing a reader could see changed
          items.push({
            id: `drive:${account}:${f.id}:${f.modifiedTime}`, source: 'drive', business: businessFor(ctx.config, f, account, ctx.accounts.get(account)), kind: isNew ? 'new' : 'changed',
            title: `Drive (${account}): ${isNew ? 'new' : 'changed'} "${f.name}"${who ? ` by ${who}` : ''}${kind === 'gsheet' ? ' (spreadsheet, no text)' : ''}`,
            url: f.webViewLink, when: f.modifiedTime, ...(who ? { owner: who } : {}),
            ...(text ? { text } : {}), ...(diff ? { diff } : {}),
          });
        } catch (e) {
          errors.push(`drive ${account} "${f?.name}": ${e.message}`);
        } finally {
          done.add(f.id);
        }
      });
      deferred.push(...take.filter((f) => !done.has(f.id)));
      // Keep state small: recent seen ids and the 40 most recent extracted texts.
      for (const [id, mt] of Object.entries(seen)) if (Date.parse(mt) < ctx.now.getTime() - 3 * 86400_000) delete seen[id];
      const keepText = Object.entries(texts).sort((a, b) => Date.parse(b[1].mt) - Date.parse(a[1].mt)).slice(0, 40);
      // lastPass never jumps past a file that was deferred or not yet listed.
      let lastPassNext = ctx.now.getTime();
      if (!baseline && deferred.length) lastPassNext = Math.min(lastPassNext, ...deferred.map((f) => Date.parse(f.modifiedTime)) );
      if (!baseline && reachedUntil) lastPassNext = Math.min(lastPassNext, Date.parse(reachedUntil));
      state.accounts[account] = { lastPass: iso(lastPassNext), seen, texts: Object.fromEntries(keepText), emitted };
    }
  } finally {
    await fs.rm(workDir, { recursive: true, force: true });
    ctx.tempDirs.delete(workDir);
  }
  return { items, errors, state };
}

// ---------------------------------------------------------------------------------------
// Calendar (next 7 days)
const eventTime = (t) => t?.dateTime ?? t?.date ?? '';
function renderEvent(e) {
  let desc = e.description ?? '';
  if (/<[a-z][\s\S]*>/i.test(desc)) desc = htmlToText(desc);
  return [`title: ${e.summary ?? '(no title)'}`, `start: ${eventTime(e.start)}`, `end: ${eventTime(e.end)}`,
    ...(e.location ? [`location: ${e.location}`] : []), ...(desc ? [`description: ${cap(desc.replace(/\s+/g, ' ').trim(), 1500)}`] : [])].join('\n');
}

async function calendarSource(ctx, prev) {
  const items = [];
  const events = [];
  const errors = [];
  const state = { accounts: { ...(prev?.accounts ?? {}) } };
  const timeMin = iso(ctx.now), timeMax = iso(ctx.now.getTime() + 7 * 86400_000);
  await pool([...ctx.accounts.keys()], 3, async (account) => {
    const business = ctx.accounts.get(account);
    const st = prev?.accounts?.[account];
    const lastPass = st?.lastPass ? Date.parse(st.lastPass) : null;
    const newsSince = lastPass - OVERLAP_MS;
    try {
      const all = [];
      let pageToken;
      for (let page = 0; page < 4; page++) {
        const res = await ctx.run.gws(account, ['calendar', 'events', 'list', '--params', JSON.stringify({
          calendarId: 'primary', timeMin, timeMax, singleEvents: true, orderBy: 'startTime', showDeleted: true, maxResults: 250, ...(pageToken ? { pageToken } : {}),
        })]);
        all.push(...listOf(res, 'items', `calendar ${account}`));
        pageToken = res.nextPageToken;
        if (!pageToken) break;
      }
      const known = { ...(st?.events ?? {}) };
      const nextEvents = {};
      const present = new Set();
      for (const e of all) {
        try {
          if (!e.id) continue;
          present.add(e.id);
          const before = known[e.id];
          if (e.status === 'cancelled') {
            if (before && !before.cancelled) {
              items.push({
                id: `cal:${account}:${e.id}:cancelled`, source: 'calendar', business, kind: 'changed',
                title: `Calendar (${account}): cancelled "${before.summary}" (was ${before.start})`,
                when: e.updated ?? iso(ctx.now), text: before.render, diff: lineDiff(before.render, 'status: cancelled'),
              });
              nextEvents[e.id] = { ...before, cancelled: true };
            }
            continue;
          }
          const render = renderEvent(e);
          const h = sha(render, 12);
          events.push({ account, business, id: e.id, start: eventTime(e.start), end: eventTime(e.end), summary: e.summary ?? '(no title)', ...(e.location ? { location: e.location } : {}) });
          nextEvents[e.id] = { hash: h, summary: e.summary ?? '(no title)', start: eventTime(e.start), end: eventTime(e.end), render };
          if (!st) continue; // baseline: record, no items
          const title = e.summary ?? '(no title)';
          if (!before) {
            // Recurring and long-standing events roll into the 7-day window every day, which is not
            // news. News is an event created since the last pass, or one edited since the last pass
            // that has only now come into view (rescheduled into the window).
            if (Date.parse(e.created ?? 0) >= newsSince) {
              items.push({
                id: `cal:${account}:${e.id}:${h}`, source: 'calendar', business, kind: 'new',
                title: `Calendar (${account}): new "${title}" ${eventTime(e.start)}`,
                url: e.htmlLink, when: e.updated ?? e.created ?? iso(ctx.now), text: cap(render),
                ...(e.creator?.email ? { owner: e.creator.email.toLowerCase() } : {}),
              });
            } else if (Date.parse(e.updated ?? 0) >= newsSince) {
              items.push({
                id: `cal:${account}:${e.id}:${h}`, source: 'calendar', business, kind: 'changed',
                title: `Calendar (${account}): "${title}" is now in the next 7 days (edited or rescheduled) ${eventTime(e.start)}`,
                url: e.htmlLink, when: e.updated ?? iso(ctx.now), text: cap(render),
              });
            }
          } else if (before.hash !== h) {
            items.push({
              id: `cal:${account}:${e.id}:${h}`, source: 'calendar', business, kind: 'changed',
              title: `Calendar (${account}): changed "${title}" ${eventTime(e.start)}`,
              url: e.htmlLink, when: e.updated ?? iso(ctx.now), text: cap(render), diff: lineDiff(before.render, render),
            });
          }
        } catch (err) {
          errors.push(`calendar ${account} event ${e?.id}: ${err.message}`);
          if (e?.id && known[e.id]) nextEvents[e.id] = known[e.id];
        }
      }
      // An event we knew, that has not ended, and is neither listed nor reported cancelled has been
      // moved out of the 7-day window (or deleted). Skipped when the listing was cut short.
      if (st && !pageToken) {
        for (const [id, before] of Object.entries(known)) {
          // All-day events (date-only end) are skipped: Google stops listing them at the calendar's local
          // midnight, which UTC arithmetic gets wrong.
          if (present.has(id) || before.cancelled || /^\d{4}-\d\d-\d\d$/.test(before.end) || !(Date.parse(before.end) > ctx.now.getTime())) continue;
          items.push({
            id: `cal:${account}:${id}:gone:${before.hash}`, source: 'calendar', business, kind: 'changed',
            title: `Calendar (${account}): "${before.summary}" (was ${before.start}) has left the next 7 days (moved or removed)`,
            when: iso(ctx.now), text: before.render,
          });
        }
      }
      // Events not in this window any more (past, or moved far away) are forgotten.
      state.accounts[account] = { lastPass: iso(ctx.now), events: nextEvents };
    } catch (e) {
      errors.push(`calendar ${account}: ${e.message}`);
    }
  });
  return { items, events, errors, state };
}

// ---------------------------------------------------------------------------------------
// Campaign emails
function header(msg, name) {
  return (msg.payload?.headers ?? []).find((h) => h.name.toLowerCase() === name)?.value ?? '';
}
function b64(d) { return Buffer.from(String(d).replace(/-/g, '+').replace(/_/g, '/'), 'base64').toString('utf8'); }
export function emailBody(msg) {
  let plain, html;
  const walk = (p) => {
    const d = p.body?.data;
    if (d && p.mimeType === 'text/plain' && plain === undefined) plain = b64(d);
    if (d && p.mimeType === 'text/html' && html === undefined) html = b64(d);
    (p.parts ?? []).forEach(walk);
  };
  if (msg.payload) walk(msg.payload);
  const text = plain && plain.trim() ? plain : html ? htmlToText(html) : '';
  return cap(clean(text.replace(/[͏​‌‍­﻿]/g, '').split('\n').map((l) => l.trim()).join('\n')));
}

async function emailSource(ctx, prev) {
  const items = [];
  const errors = [];
  // Each (business, account) search is baselined on its own, so one broken account doesn't keep the
  // others (or itself, once fixed) from ever starting. State from before this field existed counts as baselined.
  const baselined = { ...(prev?.baselined ?? {}) };
  const msgs = { ...(prev?.msgs ?? {}) };       // message id → first seen
  const campaigns = { ...(prev?.campaigns ?? {}) }; // dedupe key → first seen
  for (const [biz, b] of Object.entries(ctx.config.businesses ?? {})) {
    const senders = b.campaignSenders ?? [];
    if (!senders.length) continue;
    const accounts = [...new Set([...(b.accounts ?? []), 'personal'])];
    await pool(accounts, 3, async (account) => {
      const pairKey = `${biz}/${account}`;
      const baseline = prev ? (prev.baselined ? !prev.baselined[pairKey] : false) : true;
      let pairOk = true;
      try {
        const q = `from:(${senders.join(' OR ')}) newer_than:3d`;
        const list = await ctx.run.gws(account, ['gmail', 'users', 'messages', 'list', '--params', JSON.stringify({ userId: 'me', q, maxResults: 30 })]);
        // Gmail leaves "messages" out when nothing matches, so only a non-object or a non-array is an error.
        if (!list || typeof list !== 'object' || (list.messages !== undefined && !Array.isArray(list.messages))) throw new Error('unexpected response from messages.list');
        const fresh = (list.messages ?? []).filter((m) => !msgs[m.id]);
        await pool(fresh, 4, async (m) => {
          if (ctx.expired()) { errors.push(`email ${biz}/${account}: wound down before reading ${m.id}`); return; }
          try {
            const msg = await ctx.run.gws(account, ['gmail', 'users', 'messages', 'get', '--params', JSON.stringify({ userId: 'me', id: m.id, format: 'full' })]);
            if (!msg || typeof msg !== 'object' || !msg.payload) throw new Error('unexpected response from messages.get');
            // Transactional mail (order confirmations, notifications) has no List-Unsubscribe header.
            const from = emailOf(header(msg, 'from'));
            if (!header(msg, 'list-unsubscribe') || !senders.map((s) => s.toLowerCase()).includes(from)) { msgs[m.id] = iso(ctx.now); return; }
            const subject = header(msg, 'subject').replace(/\s+/g, ' ').trim();
            const dateMs = Date.parse(header(msg, 'date')) || Number(msg.internalDate) || ctx.now.getTime();
            // Same campaign arrives once per alias: dedupe on subject + send day.
            const key = sha(`${normalize(subject)}|${iso(dateMs).slice(0, 10)}`, 12);
            if (!campaigns[key] && !baseline) {
              items.push({
                id: `email:${biz}:${key}`, source: 'email', business: biz, kind: 'new',
                title: `Email (${biz}): campaign "${subject}" sent ${iso(dateMs).slice(0, 10)} from ${from}`,
                when: iso(dateMs), owner: from, text: emailBody(msg),
              });
            }
            // Only now is the message "seen": a failure above leaves it for the next pass.
            campaigns[key] = campaigns[key] ?? iso(ctx.now);
            msgs[m.id] = iso(ctx.now);
          } catch (e) {
            pairOk = false;
            errors.push(`email ${biz}/${account} ${m.id}: ${e.message}`);
          }
        });
      } catch (e) {
        pairOk = false;
        errors.push(`email ${biz}/${account}: ${e.message}`);
      }
      if (pairOk && !ctx.expired()) baselined[pairKey] = true;
    });
  }
  const cutoff = ctx.now.getTime() - 14 * 86400_000;
  for (const m of [msgs, campaigns]) for (const [k, t] of Object.entries(m)) if (Date.parse(t) < cutoff) delete m[k];
  const state = { lastPass: iso(ctx.now), msgs, campaigns, baselined };
  return { items, errors, state };
}

// ---------------------------------------------------------------------------------------
// Live site pages
const lines = (t) => String(t).split('\n');
const failed = (r) => !r || r.status === 0 || r.status >= 500 || r.status === 403 || r.status === 429 || (r.text ?? '').length < 20;
const VOLATILE_CAP = 300;
const strip = (t, vol) => (vol.size ? lines(t).filter((l) => !vol.has(l)).join('\n') : t);
const PENDING_CAP = 200;
// Ordered diff operations ('  ' same, '+ ' added, '- ' removed), trimming shared head and tail first.
function diffOps(a, b) {
  let p = 0;
  while (p < a.length && p < b.length && a[p] === b[p]) p++;
  let t = 0;
  while (t < a.length - p && t < b.length - p && a[a.length - 1 - t] === b[b.length - 1 - t]) t++;
  const A = a.slice(p, a.length - t), B = b.slice(p, b.length - t);
  if (A.length * B.length > 4_000_000) return null;
  const n = A.length, m = B.length;
  const dp = Array.from({ length: n + 1 }, () => new Uint32Array(m + 1));
  for (let i = n - 1; i >= 0; i--) for (let j = m - 1; j >= 0; j--) dp[i][j] = A[i] === B[j] ? dp[i + 1][j + 1] + 1 : Math.max(dp[i + 1][j], dp[i][j + 1]);
  const ops = a.slice(0, p).map((l) => ['  ', l]);
  let i = 0, j = 0;
  while (i < n || j < m) {
    if (i < n && j < m && A[i] === B[j]) { ops.push(['  ', A[i]]); i++; j++; }
    else if (j < m && (i === n || dp[i][j + 1] >= dp[i + 1][j])) { ops.push(['+ ', B[j]]); j++; }
    else { ops.push(['- ', A[i]]); i++; }
  }
  for (const l of a.slice(a.length - t)) ops.push(['  ', l]);
  return ops;
}
// `before` with every change to `after` applied except those touching a line in `hide`: hidden
// additions are left out and hidden removals stay in, at their original place.
function applyAllowed(before, after, hide) {
  const a = lines(before), b = lines(after);
  const ops = diffOps(a, b);
  if (!ops) return b.filter((l) => !hide.has(l)).join('\n');
  return ops.filter(([t, l]) => t === '  ' || (t === '+ ' ? !hide.has(l) : hide.has(l))).map(([, l]) => l).join('\n');
}
function changeSets(before, text) {
  const b = new Set(lines(before)), t = new Set(lines(text));
  return { added: [...t].filter((l) => !b.has(l)), removed: [...b].filter((l) => !t.has(l)) };
}
function capVolatile(vol) { while (vol.size > VOLATILE_CAP) vol.delete(vol.values().next().value); }

// Adaptive noise: fetch the page twice more and treat every line that is not in all fetches
// (A/B variants, rotating carousels, shuffled product tiles) as volatile; volatile lines are
// remembered per page and ignored on both sides of every later comparison.
async function learnVolatile(ctx, url, text, vol, clean) {
  const more = (await Promise.all([ctx.run.fetchPage(url), ctx.run.fetchPage(url)])).filter((r) => !failed(r)).map((r) => clean(r.text));
  if (!more.length) return;
  const sets = [text, ...more].map((t) => new Set(lines(t)));
  const union = new Set(sets.flatMap((s) => [...s]));
  for (const l of union) if (!sets.every((s) => s.has(l))) vol.add(l);
  capVolatile(vol);
}

// One page, one pass. Normal pages report a change straight away. A "chatty" page (lines wobbled
// between fetches, or it changed 3 times in 24 h: review counts, "N sold this week", shuffled tiles)
// is held to a stricter rule for CHATTY_MS after it last wobbled: only the individual LINES that
// are added/removed on two passes in a row are reported. Lines that moved once and did not stay
// become volatile, so a ticking counter drops out after two passes while a real price change
// (which persists) is reported on the second pass.
async function checkPage(ctx, { biz, url }, pages, items) {
  const r = await ctx.run.fetchPage(url);
  if (failed(r)) return; // health is the heartbeat's job: keep old state
  const zones = zonesFor(url);
  const clean = (t) => cleanSiteText(t, ctx.now, zones);
  const nowMs = ctx.now.getTime();
  const old = pages[url];
  const vol = new Set(old?.volatile ?? []);
  const cleaned = clean(r.text);
  if (!old) { // baseline for this page: also learn which lines wobble
    await learnVolatile(ctx, url, cleaned, vol, clean);
    const text = strip(cleaned, vol);
    pages[url] = { hash: sha(text), text: cap(text, SITE_TEXT_STORE_CAP), volatile: [...vol], at: iso(nowMs), ...(vol.size ? { chattyUntil: iso(nowMs + CHATTY_MS) } : {}) };
    return;
  }
  if (sha(strip(cleaned, vol)) === old.hash) {
    if (old.pending) pages[url] = { ...old, pending: undefined }; // back to the reported version: nothing stayed
    return;
  }
  const knownVolatile = vol.size;
  await learnVolatile(ctx, url, cleaned, vol, clean);
  let chattyUntil = Date.parse(old.chattyUntil ?? 0) || 0;
  if (vol.size > knownVolatile) chattyUntil = nowMs + CHATTY_MS;
  const text = strip(cleaned, vol);
  let before = strip(old.text, vol);
  const base = { volatile: [...vol], at: iso(nowMs) };
  if (sha(text) === sha(before)) { // only volatile lines moved
    pages[url] = { ...old, ...base, hash: sha(before), text: cap(before, SITE_TEXT_STORE_CAP), pending: undefined, ...(chattyUntil > nowMs ? { chattyUntil: iso(chattyUntil) } : {}) };
    return;
  }
  const hist = [...(old.hist ?? []), iso(nowMs)].filter((t) => Date.parse(t) > nowMs - 86400_000);
  if (hist.length >= 3) chattyUntil = Math.max(chattyUntil, nowMs + CHATTY_MS);
  let after = text;
  if (chattyUntil > nowMs) {
    const cur = changeSets(before, text);
    const pend = old.pending ?? { added: [], removed: [] };
    const pAdd = new Set(pend.added), pRem = new Set(pend.removed);
    const keepAdd = cur.added.filter((l) => pAdd.has(l)), keepRem = cur.removed.filter((l) => pRem.has(l));
    const keep = new Set([...keepAdd, ...keepRem]);
    // A line that was pending and is gone (or flipped) did not stay: volatile from now on. A line
    // that moved for the first time this pass is NOT volatile: it becomes pending for one more pass
    // (and is kept out of the stored text), so a second real edit is reported on its own schedule.
    const curAll = new Set([...cur.added, ...cur.removed]);
    const pendAll = [...pend.added, ...pend.removed];
    for (const l of pendAll) if (!keep.has(l)) vol.add(l);
    capVolatile(vol);
    const pendSet = new Set(pendAll);
    const fresh = { added: cur.added.filter((l) => !pendSet.has(l) && !vol.has(l)).slice(0, PENDING_CAP), removed: cur.removed.filter((l) => !pendSet.has(l) && !vol.has(l)).slice(0, PENDING_CAP) };
    if (!keep.size) {
      pages[url] = { ...old, ...base, volatile: [...vol], hist, chattyUntil: iso(chattyUntil), pending: fresh };
      return;
    }
    const hide = new Set([...fresh.added, ...fresh.removed]);
    before = strip(before, vol);
    after = applyAllowed(before, strip(text, vol), hide);
    base.volatile = [...vol];
    base.pending = hide.size ? fresh : undefined;
  }
  const diff = lineDiff(before, after);
  pages[url] = { hash: sha(after), text: cap(after, SITE_TEXT_STORE_CAP), ...base, hist, ...(chattyUntil > nowMs ? { chattyUntil: iso(chattyUntil) } : {}) };
  if (!diff) return;
  const plus = lines(diff).filter((l) => l.startsWith('+ ')).length, minus = lines(diff).filter((l) => l.startsWith('- ')).length;
  items.push({
    id: `site:${url}:${sha(after, 12)}`, source: 'site', business: biz, kind: 'changed',
    title: `Site (${biz}): changed ${url} (+${plus} −${minus} lines)`, url, when: iso(nowMs), text: cap(after), diff,
  });
}

async function siteSource(ctx, prev) {
  const items = [];
  const errors = [];
  const pages = { ...(prev?.pages ?? {}) };
  const urls = [];
  for (const [biz, list] of Object.entries(ctx.config.sites ?? {})) for (const url of list) urls.push({ biz, url });
  await pool(urls, SITE_CONCURRENCY, async (u) => {
    if (ctx.expired()) return;
    try { await checkPage(ctx, u, pages, items); } catch (e) { errors.push(`site ${u.url}: ${e.message}`); }
  });
  return { items, errors, state: { lastPass: iso(ctx.now), pages } };
}

// ---------------------------------------------------------------------------------------
// Deploys and releases
const KNOWN_CAP = 200;       // release tags / deployment ids / commit shas remembered per repo
const GH_LIST = 30;          // look at the latest 30 releases and deployments each pass, not 5
const VERSION_OVERLAP_MS = 24 * 3600_000; // remembered shas stop repeats, so a wide overlap is safe
const VERSION_PAGES = 5;     // × 100 commits since the last good scan
const VERSION_DETAIL_CAP = 30; // commit detail fetches per pass; the rest waits for the next pass

async function ghArray(ctx, args, what) {
  const r = await ctx.run.gh(args);
  if (!Array.isArray(r)) throw new Error(`${what}: unexpected response (not a list)`);
  return r;
}

async function deploySource(ctx, prev) {
  const items = [];
  const errors = [];
  const repos = { ...(prev?.repos ?? {}) };
  const pairs = [];
  for (const [biz, b] of Object.entries(ctx.config.businesses ?? {})) for (const repo of b.repos ?? []) pairs.push({ biz, repo });
  const surfacesFor = (biz) => (ctx.config.surfaces ?? []).filter((s) => s.business === biz && s.kind === 'pages').map((s) => s.id);
  const nowMs = ctx.now.getTime();
  await pool(pairs, 3, async ({ biz, repo }) => {
    const st = prev?.repos?.[repo];
    const baseline = !st;
    const marks = surfacesFor(biz);
    const next = { releases: [...(st?.releases ?? [])], deployments: [...(st?.deployments ?? [])], versionShas: [...(st?.versionShas ?? [])], versionSince: st?.versionSince ?? iso(nowMs) };
    const found = [];
    let ok = true;
    try {
      const releases = await ghArray(ctx, ['release', 'list', '-R', repo, '--limit', String(GH_LIST), '--json', 'tagName,publishedAt,name'], `releases ${repo}`);
      for (const r of releases) {
        if (next.releases.includes(r.tagName)) continue;
        next.releases.push(r.tagName);
        found.push({ id: `deploy:${repo}:release:${r.tagName}`, source: 'deploy', business: biz, kind: 'new', title: `Release (${repo}): ${r.name || r.tagName} (${r.tagName})`, url: `https://github.com/${repo}/releases/tag/${r.tagName}`, when: r.publishedAt ?? iso(nowMs), marks });
      }
    } catch (e) { ok = false; errors.push(`deploy releases ${repo}: ${e.message}`); }
    try {
      const deps = await ghArray(ctx, ['api', `repos/${repo}/deployments?per_page=${GH_LIST}`], `deployments ${repo}`);
      for (const d of deps) {
        if (next.deployments.includes(d.id)) continue;
        next.deployments.push(d.id);
        found.push({
          id: `deploy:${repo}:${d.id}`, source: 'deploy', business: biz, kind: 'new',
          title: `Deployment (${repo}): ${d.environment ?? 'env'} ${d.ref ?? ''} ${String(d.sha ?? '').slice(0, 7)}${d.description ? ` — ${d.description}` : ''}`.replace(/\s+/g, ' '),
          when: d.created_at ?? iso(nowMs), ...(d.creator?.login ? { owner: d.creator.login } : {}), marks,
        });
      }
    } catch (e) { ok = false; errors.push(`deploy deployments ${repo}: ${e.message}`); }
    if ((ctx.config.versionRepos ?? []).includes(repo)) {
      try {
        // Every commit touching apps/ since the last complete scan, oldest first. A commit is only
        // remembered once its detail has been read, and the scan start only moves forward when
        // every commit has been dealt with, so a failure or a cap never loses a bump.
        const since = iso((st?.versionSince ? Date.parse(st.versionSince) : nowMs) - VERSION_OVERLAP_MS);
        const commits = [];
        let full = false;
        for (let page = 1; page <= VERSION_PAGES; page++) {
          const batch = await ghArray(ctx, ['api', `repos/${repo}/commits?sha=main&path=apps&since=${since}&per_page=100&page=${page}`], `commits ${repo}`);
          commits.push(...batch);
          full = batch.length === 100;
          if (!full) break;
        }
        const done = new Set(next.versionShas);
        let complete = !full, details = 0;
        for (const c of commits.reverse()) {
          if (done.has(c.sha)) continue;
          if (baseline) { done.add(c.sha); continue; }
          if (ctx.expired() || details >= VERSION_DETAIL_CAP) { complete = false; break; }
          details++;
          try {
            const detail = await ctx.run.gh(['api', `repos/${repo}/commits/${c.sha}`]);
            if (!detail || !Array.isArray(detail.files)) throw new Error('unexpected commit detail');
            const bumps = detail.files.filter((f) => /^apps\/[^/]+\/VERSION$/.test(f.filename))
              .map((f) => `${f.filename.split('/')[1]} ${(f.patch ?? '').split('\n').filter((l) => /^\+[^+]/.test(l)).map((l) => l.slice(1).trim()).join('')}`.trim());
            if (bumps.length) {
              found.push({
                id: `deploy:${repo}:version:${c.sha.slice(0, 10)}`, source: 'deploy', business: biz, kind: 'new',
                title: `Version bump (${repo}): ${bumps.join(', ')} — ${String(c.commit?.message ?? '').split('\n')[0].slice(0, 100)}`,
                url: c.html_url, when: c.commit?.committer?.date ?? iso(nowMs), ...(c.author?.login ? { owner: c.author.login } : {}), marks,
              });
            }
            done.add(c.sha);
          } catch (e) { complete = false; errors.push(`deploy version ${repo} ${String(c.sha).slice(0, 7)}: ${e.message}`); }
        }
        next.versionShas = [...done].slice(-KNOWN_CAP);
        if (complete) next.versionSince = iso(nowMs);
      } catch (e) { ok = false; errors.push(`deploy versions ${repo}: ${e.message}`); }
    }
    next.releases = next.releases.slice(-KNOWN_CAP);
    next.deployments = next.deployments.slice(-KNOWN_CAP);
    if (baseline && !ok) return; // don't record an empty or half baseline: try again next pass
    if (!baseline) items.push(...found);
    repos[repo] = next;
  });
  return { items, errors, state: { repos } };
}

// ---------------------------------------------------------------------------------------
const SOURCES = [
  ['drive', driveSource],
  ['calendar', calendarSource],
  ['email', emailSource],
  ['site', siteSource],
  ['deploy', deploySource],
];

// collectFeed(...) → { items, events, errors }. Never throws.
export async function collectFeed({ config, stateDir = DEFAULT_STATE_DIR, now = new Date(), dryRun = false, run, log = () => {}, budget = {} } = {}) {
  const items = [];
  const events = [];
  const errors = [];
  const softMs = budget.softMs ?? SOFT_BUDGET_MS, hardMs = budget.hardMs ?? SOURCE_BUDGET_MS;
  const tempDirs = TEMP_DIRS;
  try {
    const defaults = defaultRunners();
    const gwsLimit = limiter(4);
    const base = { ...defaults, ...(run ?? {}) };
    const runners = { ...base, gws: (...a) => gwsLimit(() => base.gws(...a)) };
    const startedAt = Date.now();
    const ctx = {
      config, now: new Date(now), run: runners, log, accounts: accountMap(config), tempDirs, aborted: false,
      // Soft deadline: start no new work and let each source finish what is in flight (the hard
      // stop below is the backstop).
      expired: () => ctx.aborted || Date.now() - startedAt > softMs,
    };
    const results = await Promise.all(SOURCES.map(async ([name, fn]) => {
      const t0 = Date.now();
      let timer;
      try {
        const prev = await readJson(path.join(stateDir, `${name}.json`));
        const res = await Promise.race([
          fn(ctx, prev),
          new Promise((_, rej) => { timer = setTimeout(() => { ctx.aborted = true; rej(new Error(`${name} source timed out after ${hardMs / 1000} s; state kept`)); }, Math.max(100, hardMs - (Date.now() - startedAt))); }),
        ]);
        log(`${name}: ${res.items.length} item(s) in ${Date.now() - t0} ms`);
        return { name, res };
      } catch (e) {
        errors.push(`${name}: ${e.message}`);
        return { name, res: null };
      } finally {
        clearTimeout(timer);
      }
    }));
    if (ctx.aborted) killChildren(); // a source was abandoned: don't leave its gws/unzip processes running
    for (const { name, res } of results) {
      if (!res) continue;
      items.push(...res.items);
      events.push(...(res.events ?? []));
      errors.push(...(res.errors ?? []));
      if (!dryRun && res.state) {
        try { await writeJsonAtomic(path.join(stateDir, `${name}.json`), res.state); } catch (e) { errors.push(`${name}: could not write state: ${e.message}`); }
      }
    }
  } catch (e) {
    errors.push(`feed: ${e.message}`);
  } finally {
    for (const d of tempDirs) await fs.rm(d, { recursive: true, force: true }).catch(() => {}); // download dirs, even after a timeout
  }
  return { items, events, errors };
}

// ---------------------------------------------------------------------------------------
// CLI: node scripts/notice/feed.mjs [--dry-run] [--state DIR]
if (process.argv[1] && import.meta.url === pathToFileURL(process.argv[1]).href) {
  const args = process.argv.slice(2);
  const sIdx = args.indexOf('--state');
  const stateDir = sIdx >= 0 ? path.resolve(args[sIdx + 1]) : DEFAULT_STATE_DIR;
  const verbose = args.includes('--verbose');
  const cleanup = () => { killChildren(); for (const d of TEMP_DIRS) { try { rmSync(d, { recursive: true, force: true }); } catch { /* best effort */ } } };
  process.on('exit', cleanup);
  for (const sig of ['SIGINT', 'SIGTERM', 'SIGHUP']) process.on(sig, () => { cleanup(); process.exit(130); });
  const config = loadConfig();
  const { items, events, errors } = await collectFeed({ config, stateDir, dryRun: args.includes('--dry-run'), log: verbose ? (m) => console.error(m) : () => {} });
  for (const i of items) console.log(`${i.source} ${i.business} ${i.title}`);
  for (const e of errors) console.error(`error: ${e}`);
  if (verbose) console.error(`${events.length} calendar event(s) in the next 7 days`);
  process.exit(0);
}
