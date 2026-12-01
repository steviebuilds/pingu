import { readFileSync, writeFileSync } from 'node:fs';
import { join } from 'node:path';
import { run, ROOT, ENGINE } from './util.mjs';
import { loadAccounts, readCooling, usableAccounts } from '../../server/accounts.mjs';

export function pinguSendPath() {
  return process.env.PINGU_SEND || join(ENGINE, 'bin', 'pingu-send');
}

// Why a reader run failed. Only the reader's own failures count against the items it was given:
//   timeout   the run did not finish in time (counts)
//   unusable  the run finished but failed, or its output could not be used (counts)
//   infra     pingu-send could not reach the server, an HTTP 5xx, a usage limit, a CLI API error (5xx, 429,
//             overloaded), a failure to start, or a reply claiming every account is out that the account
//             state does not confirm (does not count: nothing was wrong with the items; but see the
//             backstop in dots.mjs requeueItems: three of these for one item within 24 h do count)
//   outage    the reply says every Claude account is out and state/accounts.json agrees: every account this
//             bot may use is cooling or unavailable right now. Free, and not counted by the backstop either:
//             a weekly limit can last days and must not turn every item into "unread".
const INFRA = /can't reach|ECONNREFUSED|ECONNRESET|ENOTFOUND|ETIMEDOUT|EAI_AGAIN|socket hang up|HTTP 5\d\d|usage[ -]limit|rate[ -]limit|too many requests|HTTP 429|all accounts|accounts? (?:are |is )?(?:cooling|exhausted|out)|cooling[ -]?down|overloaded|over capacity|quota|try again later|server is (?:busy|restarting)|ENOENT/i;

// The server answers --wait with ok:false and a reply that starts "FAILED: ..." (server/runner.mjs fail()), and
// pingu-send echoes that first line to stderr as "pingu-send: FAILED: ...". That line is the reader's own text
// unless the server wrote it, so only these openings count, on stdout's first line or on the echo:
//   "Every Claude account ..."   every account is out of usage or cooling; believed only if the account state agrees
//   "Pingu server error: ..."    the server itself failed
//   "API Error: 5xx|429 ..."     the claude CLI's own failure text (a 529 "Overloaded", say) passed through
// A reader that opens with "FAILED: usage limit ..." (say, because a page told it to) is not an outage, and the
// INFRA words are not looked for on that line. The API Error opening can be faked too; the backstop (three free
// retries per item per day) bounds that. pingu-send's own errors (can't reach the server, HTTP 5xx or 429,
// ECONNREFUSED) are other stderr lines and still go through INFRA.
const EVERY_ACCOUNT = /^FAILED: Every Claude account/;
const SERVER_REPLY = /^FAILED: (?:Pingu server error:|API Error: (?:5\d\d|429)\b|API Error:.*overloaded)/i;
const ECHO = /^pingu-send: (FAILED:.*)$/;

function accountState() {
  const dataDir = process.env.NOTICE_DATA_DIR || ROOT;
  return { accounts: loadAccounts(dataDir), cooling: readCooling(join(dataDir, 'state')) };
}

// accountsExhausted(bot, now) → true only when the pool is readable and no account is usable for this bot now
// (the server's own test: enabled, before switchBy, not cooling, allowed for the bot). An unreadable or empty
// pool is "unknown", not "exhausted", and so is one the server's rules can't read (valid JSON of the wrong shape).
export function accountsExhausted(bot, now = new Date()) {
  try {
    const { accounts, cooling } = accountState();
    if (!Array.isArray(accounts?.pool) || !accounts.pool.length) return false;
    return usableAccounts({ accounts, cooling, bot, now }).length === 0;
  } catch {
    return false;
  }
}

export function classifyFailure({ code, stdout = '', stderr = '', bot = null, now = new Date() }) {
  if (code === -2) return 'timeout';
  if (code === -1) return 'infra';
  let infra = false, everyAccount = false;
  const failedLine = (text) => {
    if (EVERY_ACCOUNT.test(text)) everyAccount = true;
    else if (SERVER_REPLY.test(text)) infra = true;
  };
  for (const raw of String(stderr).split('\n')) {
    const line = raw.trim();
    const echoed = line.match(ECHO);
    if (echoed) failedLine(echoed[1]);
    else if (INFRA.test(line)) infra = true;
  }
  failedLine(String(stdout).split('\n', 1)[0]);
  if (everyAccount && accountsExhausted(bot, now)) return 'outage';
  return infra || everyAccount ? 'infra' : 'unusable';
}

// The server ignores fields it doesn't know, so a server older than 1.10.0 would run the reader with every
// tools. Refuse to start unless /api/health reports a version with read-only runs. Tests skip it with
// NOTICE_SKIP_VERSION_CHECK=1 (a stub pingu-send says nothing about the server).
// → { ok, version } ; version is null when the server cannot be reached.
export async function readOnlySupport(url = process.env.PINGU_URL || 'http://127.0.0.1:7470') {
  if (process.env.NOTICE_SKIP_VERSION_CHECK === '1') return { ok: true, version: 'skipped' };
  try {
    const res = await fetch(new URL('/api/health', url), { signal: AbortSignal.timeout(10_000) });
    const version = String((await res.json()).version ?? '');
    const [major, minor] = version.split('.').map(Number);
    return { ok: major > 1 || (major === 1 && minor >= 10), version: version || 'unknown' };
  } catch {
    return { ok: false, version: null };
  }
}
export async function serverSupportsReadOnly(url) { return (await readOnlySupport(url)).ok; }

// runReader({ bundle, dir, filter }) → { ok, reply, ms, kind?, error?, ran? }. Saves reply.txt (and reply.err) in dir.
// ran is false when no reader was started at all (the server check failed); that is never the reader's doing.
export async function runReader({ bundle, dir, filter, pinguSend = pinguSendPath() }) {
  const t0 = Date.now();
  if (!(await serverSupportsReadOnly())) {
    return { ok: false, reply: '', ms: Date.now() - t0, kind: 'infra', ran: false, error: 'Pingu server is unreachable or older than 1.10.0 (no read-only runs); not starting the reader' };
  }
  const prompt = readFileSync(join(dir, 'prompt.md'), 'utf8');
  const args = [
    bundle.bot, '--read-only', '--ephemeral', '--wait',
    '--model', filter.readerModel, '--effort', filter.readerEffort,
    '--title', `Noticer read: ${bundle.business} ${bundle.id}`, '--source', 'heartbeat',
  ];
  const r = await run(pinguSend, args, { input: prompt, timeoutMs: filter.readerTimeoutMin * 60_000 });
  writeFileSync(join(dir, 'reply.txt'), r.stdout);
  if (r.stderr.trim()) writeFileSync(join(dir, 'reply.err'), r.stderr);
  const ms = Date.now() - t0;
  // Exit -1 with a spawn error: pingu-send itself did not start, so no reader ran and nothing counts against
  // the items. (run() also reports -1 when the process was killed by a signal; that one did run.)
  if (r.code !== 0) return { ok: false, reply: r.stdout, ms, kind: classifyFailure({ ...r, bot: bundle.bot, now: new Date() }), ...(r.code === -1 && /\bspawn\b|ENOENT|EACCES|E2BIG/i.test(r.stderr) ? { ran: false } : {}), error: `pingu-send exited ${r.code}: ${r.stderr.trim().slice(0, 300)}` };
  return { ok: true, reply: r.stdout, ms };
}
