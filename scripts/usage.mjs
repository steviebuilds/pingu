#!/usr/bin/env node
// Token-usage gauge: model-free. Reads the `claude` CLI transcripts and
// reports how many tokens the team burns, per day, model, account, bot and thread, so the burn rate is
// known. Long resumed threads
// (a big context re-read from cache on every turn) are the main cost, so the top-threads table is the point.
//
// Usage: node scripts/usage.mjs [--days N] [--json] [--summary] [--tz Europe/London]
//   --days N     window of N local days ending today (default 7; today counts as a day, so it is partial)
//   --summary    one line for yesterday, for the heartbeat; reads only files modified since yesterday began
//   --pct        plan usage % per account over the window, from state/usage-history.jsonl (no transcripts read)
//   --json       the same data as JSON (raw numbers, not human units)
//   --tz ZONE    day boundaries; default env PINGU_TZ, else UTC
//
// Sources (read-only, nothing is written):
//   Transcripts  $USAGE_PROJECTS (colon-separated dirs) or ~/.claude/projects/**/*.jsonl, including
//                */subagents/*.jsonl. ~/.claude-<account>/projects are symlinks to the same place, so the
//                account can NOT come from the path. Files are filtered by mtime first and streamed line
//                by line. Assistant lines are deduplicated by message.id across all files (one API response
//                is split over several lines; the last line's usage wins, the first line's time and session
//                stay); <synthetic> models are skipped. Message content is never read out or printed.
//   Thread store state/pingu/pingu.db of the MAIN checkout (found via `git rev-parse --git-common-dir`,
//                state/ is gitignored), opened read-only with node:sqlite. sessionId -> threads.sessionId
//                gives thread and bot. Account is the thread's assistant message meta.account nearest
//                before the line's time, else threads.account. Sessions not in the store are bot and
//                account "other" (the owner's own Claude Code or Codex use). If the store can't be opened
//                everything is "unmapped".
//   Plan gauge   state/usage-limits.json of the main checkout ($USAGE_LIMITS overrides): the latest
//                utilisation per account and window that the Pingu server saw in the CLI's rate_limit_event
//                (server/accounts.mjs recordGauge). Windows past their reset show as reset.
// "Context" is one call's whole prompt (input + cache read + cache write): what the model re-read for that call.
// The per-day context table counts Pingu thread sessions only (their subagents' calls included, as they carry the
// parent's session id); "over" counts calls above the server's compact threshold, and never reaches zero because one
// turn's tool output can carry a call past it before the next call compacts, so p90 and max are the health signals.
// "Resumes" is the number of distinct local days the thread made calls on (a thread used on 4 days was resumed 3 times).
// Env overrides: PINGU_TZ (default zone), PINGU_DATA_DIR (the data dir), USAGE_PROJECTS (transcript dirs), USAGE_DB (thread store path), USAGE_LIMITS (gauge file),
// USAGE_NOW (ISO time to pretend it is, for tests). Exit 0 unless the arguments are invalid.
import { createReadStream, readdirSync, readFileSync, statSync, existsSync, realpathSync } from 'node:fs';
import { createInterface } from 'node:readline';
import { join, resolve } from 'node:path';
import { homedir } from 'node:os';

const DATA = resolve(process.env.PINGU_DATA_DIR || process.env.PINGU_CREW_DIR || join(homedir(), '.pingu'));
const args = process.argv.slice(2);
const flag = (f) => args.includes(f);
const opt = (f, d) => { const i = args.indexOf(f); return i >= 0 && i + 1 < args.length ? args[i + 1] : d; };
const SUMMARY = flag('--summary');
const JSON_OUT = flag('--json');
const TZ = opt('--tz', process.env.PINGU_TZ || 'UTC');
const DAYS = SUMMARY ? 2 : Number(opt('--days', 7));
if (!Number.isInteger(DAYS) || DAYS < 1 || DAYS > 400) { console.error('usage: usage.mjs [--days N] [--json] [--summary] [--pct] [--tz ZONE]'); process.exit(2); }
try { new Intl.DateTimeFormat('en-CA', { timeZone: TZ }); } catch { console.error(`unknown time zone: ${TZ}`); process.exit(2); }

if (flag('--pct')) {
  const { usagePct } = await import('./lib/usage-pct.mjs');
  const r = usagePct({ root: DATA, days: DAYS, tz: TZ, now: process.env.USAGE_NOW ? Date.parse(process.env.USAGE_NOW) : Date.now(), limitsFile: process.env.USAGE_LIMITS });
  console.log(JSON_OUT ? JSON.stringify(r.rows, null, 2) : r.text);
  process.exit(0);
}

const NOW = process.env.USAGE_NOW ? Date.parse(process.env.USAGE_NOW) : Date.now();
const dayFmt = new Intl.DateTimeFormat('en-CA', { timeZone: TZ, year: 'numeric', month: '2-digit', day: '2-digit' });
const dayOf = (ms) => dayFmt.format(ms);                       // YYYY-MM-DD in TZ
const dayCache = new Map();                                    // minute -> day, so 400k lines don't each format
const localDay = (iso) => {
  const k = iso.slice(0, 16);
  let d = dayCache.get(k);
  if (d === undefined) { const ms = Date.parse(iso); d = Number.isNaN(ms) ? null : dayOf(ms); dayCache.set(k, d); }
  return d;
};
const DAY_LIST = [];                                           // oldest first
for (let i = DAYS - 1; i >= 0; i--) DAY_LIST.push(dayOf(NOW - i * 86400e3));
const FIRST_DAY = DAY_LIST[0];
const TODAY = DAY_LIST[DAY_LIST.length - 1];
const YESTERDAY = dayOf(NOW - 86400e3);
// Files untouched since before the window began can't hold lines in it (14 h covers every zone offset).
const MTIME_MIN = Date.parse(`${FIRST_DAY}T00:00:00Z`) - 14 * 3600e3;

// ---------- transcripts ----------
const roots = (process.env.USAGE_PROJECTS ? process.env.USAGE_PROJECTS.split(':') : [join(homedir(), '.claude', 'projects')]).filter((p) => p && existsSync(p));
const files = [];
const seenReal = new Set();
const walk = (dir) => {
  let ents;
  try { ents = readdirSync(dir, { withFileTypes: true }); } catch { return; }
  for (const e of ents) {
    const p = join(dir, e.name);
    if (e.isDirectory()) walk(p);
    else if (e.isFile() && e.name.endsWith('.jsonl')) {
      try {
        const st = statSync(p);
        if (st.mtimeMs < MTIME_MIN) continue;
        const real = realpathSync(p);
        if (seenReal.has(real)) continue;
        seenReal.add(real);
        files.push({ p, mtime: st.mtimeMs });
      } catch { /* vanished mid-scan */ }
    }
  }
};
for (const r of roots) walk(r);
files.sort((a, b) => a.mtime - b.mtime);                       // older files first: a copied history keeps its original session

const calls = new Map();                                       // message.id -> {ts, sid, model, i, o, cr, cw}
const compacts = new Map();                                    // uuid -> {day, sid, trigger} per compact boundary
let lines = 0;
for (const f of files) {
  const rl = createInterface({ input: createReadStream(f.p, { encoding: 'utf8' }), crlfDelay: Infinity });
  for await (const line of rl) {
    if (line.includes('"subtype":"compact_boundary"')) {
      // A compaction of the main conversation: auto (the 150k cap) or manual (the server's /compact before a resume).
      // Anything else that merely mentions it (a tool call's input, say) falls through to the usage check.
      let j;
      try { j = JSON.parse(line); } catch { continue; }
      if (j.type === 'system' && j.subtype === 'compact_boundary') {
        if (j.timestamp && !j.isSidechain && !compacts.has(j.uuid ?? line)) compacts.set(j.uuid ?? line, { day: localDay(j.timestamp), sid: j.sessionId || '', trigger: j.compactMetadata?.trigger === 'manual' ? 'manual' : 'auto' });
        continue;
      }
    }
    // Cheap pre-filter: only assistant lines carry usage. Everything else is skipped unparsed.
    if (line.length < 60 || !line.includes('"usage"') || !line.includes('"assistant"')) continue;
    let j;
    try { j = JSON.parse(line); } catch { continue; }
    const m = j.message;
    if (j.type !== 'assistant' || !m || !m.usage || !m.model || m.model === '<synthetic>' || !j.timestamp) continue;
    const day = localDay(j.timestamp);
    if (!day || day < FIRST_DAY || day > TODAY) continue;
    lines++;
    const u = m.usage;
    const id = m.id || j.uuid;
    if (!id) continue;
    const prev = calls.get(id);
    const rec = {
      ts: prev ? prev.ts : j.timestamp, sid: prev ? prev.sid : (j.sessionId || ''), model: m.model,
      i: u.input_tokens || 0, o: u.output_tokens || 0, cr: u.cache_read_input_tokens || 0, cw: u.cache_creation_input_tokens || 0,
    };
    calls.set(id, rec);
  }
}

// ---------- thread store ----------
let mapped = false;

// Plan gauge rows: [{ account, window, utilization, resetsAt, seenAt, live }], fullest first.
const gaugeRows = (() => {
  let g = {};
  try { g = JSON.parse(readFileSync(process.env.USAGE_LIMITS || join(DATA, 'state', 'usage-limits.json'), 'utf8')); } catch { return []; }
  const out = [];
  for (const [account, windows] of Object.entries(g && typeof g === 'object' ? g : {})) {
    for (const [window, v] of Object.entries(windows && typeof windows === 'object' ? windows : {})) {
      const utilization = Number(v?.utilization);
      if (!Number.isFinite(utilization)) continue;
      const live = !Number.isFinite(Date.parse(v.resetsAt)) || Date.parse(v.resetsAt) > NOW;
      out.push({ account, window, utilization, resetsAt: v.resetsAt ?? null, seenAt: v.seenAt ?? null, live });
    }
  }
  return out.sort((a, b) => (b.live ? b.utilization : -1) - (a.live ? a.utilization : -1));
})();
const shortWindow = (w) => ({ five_hour: '5h', seven_day: '7d' })[w] ?? w;
const pct = (u) => `${Math.round(u * 100)}%`;
const whenFmt = new Intl.DateTimeFormat('en-GB', { timeZone: TZ, weekday: 'short', day: 'numeric', month: 'short', hour: '2-digit', minute: '2-digit', hour12: false });
const when = (iso) => (Number.isFinite(Date.parse(iso)) ? whenFmt.format(Date.parse(iso)) : '-');
const gaugeLine = () => gaugeRows.length
  ? `plan gauge ${gaugeRows.map((r) => `${r.account} ${shortWindow(r.window)} ${r.live ? pct(r.utilization) : 'reset'}${r.live && r.resetsAt ? ` (resets ${when(r.resetsAt)})` : ''}`).join(', ')}`
  : 'plan gauge not seen yet';

const threadBySid = new Map();                                 // sessionId -> {id, bot, title, account}
const acctByThread = new Map();                                // thread id -> [[ms, account], ...] ascending
try {
  let dbPath = process.env.USAGE_DB;
  if (!dbPath) dbPath = join(DATA, 'state', 'pingu', 'pingu.db');
  if (existsSync(dbPath)) {
    process.removeAllListeners('warning');                     // node:sqlite's ExperimentalWarning would land in the heartbeat's stderr
    const { DatabaseSync } = await import('node:sqlite');
    const db = new DatabaseSync(dbPath, { readOnly: true });
    for (const t of db.prepare('SELECT id, bot, title, sessionId, account FROM threads').all()) threadBySid.set(t.sessionId, { id: t.id, bot: t.bot, title: t.title, account: t.account || null });
    for (const r of db.prepare("SELECT threadId, createdAt, json_extract(meta, '$.account') AS account FROM messages WHERE role = 'assistant' AND json_extract(meta, '$.account') IS NOT NULL ORDER BY threadId, createdAt").all()) {
      let a = acctByThread.get(r.threadId);
      if (!a) acctByThread.set(r.threadId, (a = []));
      a.push([Date.parse(r.createdAt), r.account]);
    }
    db.close();
    mapped = true;
  }
} catch { /* carry on unmapped */ }

const accountAt = (thread, ms) => {
  const a = acctByThread.get(thread.id);
  if (!a || !a.length) return thread.account || 'unknown';
  let lo = 0, hi = a.length - 1, best = -1;                    // last entry at or before ms
  while (lo <= hi) { const mid = (lo + hi) >> 1; if (a[mid][0] <= ms) { best = mid; lo = mid + 1; } else hi = mid - 1; }
  return best >= 0 ? a[best][1] : thread.account || a[0][1];
};
const family = (model) => { const mm = /(opus|sonnet|haiku)/i.exec(model); return mm ? mm[1][0].toUpperCase() + mm[1].slice(1).toLowerCase() : model; };

// ---------- aggregate ----------
const blank = () => ({ calls: 0, input: 0, output: 0, cacheRead: 0, cacheWrite: 0, maxContext: 0 });
const ctxOf = (r) => r.i + r.cr + r.cw;
const add = (t, r) => { t.calls++; t.input += r.i; t.output += r.o; t.cacheRead += r.cr; t.cacheWrite += r.cw; t.maxContext = Math.max(t.maxContext, ctxOf(r)); };
const ctxByDay = new Map();                                    // day -> contexts of Pingu thread calls
const COMPACT_AT = (() => {
  let v = process.env.PINGU_COMPACT_TOKENS;
  for (const f of ['pingu.env', 'crew.env']) {
    if (v !== undefined) break;
    try { v = /^PINGU_COMPACT_TOKENS=["']?(\d+)/m.exec(readFileSync(join(DATA, f), 'utf8'))?.[1]; } catch { v = undefined; }
  }
  const n = Number(v ?? 150_000);
  return Number.isFinite(n) && n > 0 ? Math.max(80_000, n) : 150_000;
})();
const byDayModel = new Map(), byModel = new Map(), byAccount = new Map(), byBot = new Map(), byThread = new Map();
const bump = (map, key, r) => { let t = map.get(key); if (!t) map.set(key, (t = blank())); add(t, r); return t; };
for (const r of calls.values()) {
  const ms = Date.parse(r.ts);
  const day = localDay(r.ts);
  const fam = family(r.model);
  const th = threadBySid.get(r.sid);
  const account = th ? accountAt(th, ms) : mapped ? 'other' : 'unmapped';
  const bot = th ? th.bot : mapped ? 'other' : 'unmapped';
  bump(byDayModel, `${day}\t${fam}`, r);
  if (th) { let c = ctxByDay.get(day); if (!c) ctxByDay.set(day, (c = [])); c.push(ctxOf(r)); }
  bump(byModel, fam, r);
  bump(byAccount, account, r);
  bump(byBot, bot, r);
  const tkey = th ? th.id : `session ${r.sid.slice(0, 8) || '?'}`;
  const t = bump(byThread, tkey, r);
  if (!t.bot) { t.id = tkey; t.bot = bot; t.title = th ? th.title : ''; t.days = new Set(); t.sid = r.sid; }
  t.days.add(day);
}
const rows = (map) => [...map.entries()].map(([k, v]) => ({ key: k, ...v })).sort((a, b) => b.cacheRead - a.cacheRead);
const threadRows = [...byThread.values()].sort((a, b) => b.cacheRead - a.cacheRead).map((t) => ({ id: t.id, bot: t.bot, title: t.title, calls: t.calls, output: t.output, cacheRead: t.cacheRead, cacheWrite: t.cacheWrite, maxContext: t.maxContext, activeDays: t.days.size, resumes: Math.max(0, t.days.size - 1) }));

const ctxStats = (list) => {
  const v = [...list].sort((a, b) => a - b);
  const q = (p) => v[Math.min(v.length - 1, Math.floor(p * v.length))];
  return { calls: v.length, median: q(0.5), p90: q(0.9), max: v[v.length - 1], over: v.filter((n) => n > COMPACT_AT).length };
};
const compactsOn = (day) => {
  const mine = [...compacts.values()].filter((c) => c.day === day && threadBySid.has(c.sid));
  return { auto: mine.filter((c) => c.trigger === 'auto').length, manual: mine.filter((c) => c.trigger === 'manual').length };
};
const contextPerDay = [...ctxByDay.entries()].sort().map(([day, list]) => ({ day, ...ctxStats(list), compacts: compactsOn(day) }));

// ---------- output ----------
const human = (n) => {
  const f = (v, s) => (v >= 100 ? Math.round(v) : Math.round(v * 10) / 10) + s;
  if (n >= 1e9) return f(n / 1e9, 'B');
  if (n >= 1e6) return f(n / 1e6, 'M');
  if (n >= 1e3) return f(n / 1e3, 'k');
  return String(n);
};

if (SUMMARY) {
  const ys = [...byDayModel.entries()].filter(([k]) => k.startsWith(`${YESTERDAY}\t`)).map(([k, v]) => ({ model: k.split('\t')[1], ...v })).sort((a, b) => b.calls - a.calls);
  const yThreads = new Map();
  for (const r of calls.values()) {
    if (localDay(r.ts) !== YESTERDAY) continue;
    const th = threadBySid.get(r.sid);
    const key = th ? `${th.id} (${th.bot})` : `session ${r.sid.slice(0, 8) || '?'} (${mapped ? 'other' : 'unmapped'})`;
    yThreads.set(key, (yThreads.get(key) || 0) + r.cr);
  }
  const top = [...yThreads.entries()].sort((a, b) => b[1] - a[1])[0];
  if (!ys.length) console.log(`Usage ${YESTERDAY}: no calls; ${gaugeLine()}`);
  else {
    const c = ctxByDay.has(YESTERDAY) ? ctxStats(ctxByDay.get(YESTERDAY)) : null;
    const ctx = c ? `; thread context per call median ${human(c.median)}, max ${human(c.max)}, ${c.over} calls over ${human(COMPACT_AT)}` : '';
    console.log(`Usage ${YESTERDAY}: ${ys.map((m) => `${m.model} ${human(m.calls)} calls, ${human(m.output)} out, ${human(m.cacheRead)} cache-read`).join('; ')}; top thread ${top[0]} ${human(top[1])} cache-read${ctx}; ${gaugeLine()}`);
  }
  process.exit(0);
}

if (JSON_OUT) {
  const obj = (map) => Object.fromEntries([...map.entries()].map(([k, v]) => [k, v]));
  const perDay = [...byDayModel.entries()].sort().map(([k, v]) => { const [day, model] = k.split('\t'); return { day, model, ...v }; });
  console.log(JSON.stringify({
    window: { days: DAYS, from: FIRST_DAY, to: TODAY, tz: TZ }, mapped, files: files.length, apiCalls: calls.size,
    perDayModel: perDay, contextPerDay, compactAt: COMPACT_AT, models: obj(byModel), accounts: obj(byAccount), bots: obj(byBot),
    topThreads: threadRows.slice(0, 10), planGauge: gaugeRows, resumesMeaning: 'distinct local days with calls, minus one',
  }, null, 2));
  process.exit(0);
}

const table = (head, body, left = 1) => {
  const all = [head, ...body];
  const w = head.map((_, c) => Math.max(...all.map((r) => String(r[c]).length)));
  return all.map((r, ri) => r.map((v, c) => (c < left ? String(v).padEnd(w[c]) : String(v).padStart(w[c]))).join('  ') + (ri === 0 ? '\n' + w.map((n) => '-'.repeat(n)).join('  ') : '')).join('\n');
};
const cols = ['calls', 'input', 'output', 'cache read', 'cache write'];
const stat = (t) => [human(t.calls), human(t.input), human(t.output), human(t.cacheRead), human(t.cacheWrite)];
const totalOf = (map) => { const t = blank(); for (const v of map.values()) for (const k of Object.keys(t)) t[k] += v[k]; return t; };

console.log(`Token usage, ${FIRST_DAY} to ${TODAY} (${DAYS} days, today partial), zone ${TZ}. ${files.length} transcript files, ${calls.size} API calls.${mapped ? '' : ' Thread store not readable: unmapped.'}\n`);
console.log('Per day per model');
console.log(table(['day', 'model', ...cols], [...byDayModel.entries()].sort((a, b) => (a[0] < b[0] ? -1 : 1)).map(([k, v]) => [...k.split('\t'), ...stat(v)]), 2));
console.log('\nTotals per model');
console.log(table(['model', ...cols], [...rows(byModel).map((r) => [r.key, ...stat(r)]), ['all', ...stat(totalOf(byModel))]]));
console.log('\nPer account');
console.log(table(['account', ...cols], rows(byAccount).map((r) => [r.key, ...stat(r)])));
console.log('\nPer bot');
console.log(table(['bot', ...cols], rows(byBot).map((r) => [r.key, ...stat(r)])));
console.log(`\nContext per call, Pingu threads (whole prompt per API call; over = calls above ${human(COMPACT_AT)})`);
console.log(table(['day', 'calls', 'median', 'p90', 'max', 'over', 'compacts auto/resume'], contextPerDay.map((c) => [c.day, human(c.calls), human(c.median), human(c.p90), human(c.max), c.over, `${c.compacts.auto}/${c.compacts.manual}`])));
console.log('\nPlan gauge (latest the server saw per account and window; skip at 90%, flag at 80%)');
console.log(gaugeRows.length
  ? table(['account', 'window', 'used', 'resets', 'seen'], gaugeRows.map((r) => [r.account, shortWindow(r.window), r.live ? pct(r.utilization) : 'reset', when(r.resetsAt), when(r.seenAt)]), 2)
  : 'not seen yet (the server records it from each run)');
console.log('\nTop 10 threads by cache read (resumes = distinct days with calls, minus one)');
console.log(table(['thread', 'bot', 'title', 'calls', 'cache read', 'max context', 'output', 'resumes'],
  threadRows.slice(0, 10).map((t) => [t.id, t.bot, (t.title.length > 50 ? t.title.slice(0, 49) + '…' : t.title) || '-', human(t.calls), human(t.cacheRead), human(t.maxContext), human(t.output), t.resumes]), 3));
