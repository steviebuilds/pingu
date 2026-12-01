// Plan-usage summary from state/usage-history.jsonl (written by server/accounts.mjs appendHistory) and the
// latest gauge in state/usage-limits.json. Model-free, read-only. Used by `scripts/usage.mjs --pct`.
import { readFileSync } from 'node:fs';
import { join } from 'node:path';

const readJson = (file, fallback) => { try { return JSON.parse(readFileSync(file, 'utf8')); } catch { return fallback; } };
const readLines = (file) => {
  try { return readFileSync(file, 'utf8').split('\n').flatMap((l) => { try { return l ? [JSON.parse(l)] : []; } catch { return []; } }); } catch { return []; }
};
const pct = (u) => (typeof u === 'number' ? `${Math.round(u * 100)}%` : '-');

// Returns { rows, text }. Each row: { account, active, peakWeekly, latestWeekly, weeklyResetsAt, weeklyLive, windows5h, ge80, full }.
export function usagePct({ root, stateDir = join(root, 'state'), days = 7, tz = 'UTC', now = Date.now(), historyFile, limitsFile }) {
  const since = now - days * 86400e3;
  const history = readLines(historyFile || join(stateDir, 'usage-history.jsonl')).filter((r) => Date.parse(r.t) >= since);
  const gauge = readJson(limitsFile || join(stateDir, 'usage-limits.json'), {});
  const pool = readJson(join(root, 'accounts.json'), {});
  const poolList = Array.isArray(pool) ? pool : (pool.pool ?? pool.accounts ?? []);
  const enabled = new Map(poolList.map((a) => [a.name, a.enabled !== false]));
  const names = [...new Set([...enabled.keys(), ...Object.keys(gauge), ...history.map((r) => r.account)])];
  const fmt = new Intl.DateTimeFormat('en-GB', { timeZone: tz, weekday: 'short', day: 'numeric', month: 'short', hour: '2-digit', minute: '2-digit', hour12: false });
  const when = (iso) => (Number.isFinite(Date.parse(iso)) ? fmt.format(Date.parse(iso)) : '-');

  const rows = names.map((account) => {
    const mine = history.filter((r) => r.account === account);
    const weekly = mine.filter((r) => r.window === 'seven_day');
    const latest = gauge[account]?.seven_day;
    // The gauge may hold a reading newer than the last history line (or predate history), so it counts toward the peak.
    const readings = weekly.map((r) => r.utilization);
    if (latest && Date.parse(latest.seenAt) >= since && Number.isFinite(latest.utilization)) readings.push(latest.utilization);
    const byWindow = new Map(); // five-hour window (its reset time) -> peak
    for (const r of mine.filter((x) => x.window === 'five_hour')) byWindow.set(r.resetsAt, Math.max(byWindow.get(r.resetsAt) ?? 0, r.utilization));
    const peaks = [...byWindow.values()];
    return {
      account, active: enabled.get(account) ?? false,
      peakWeekly: readings.length ? Math.max(...readings) : null,
      latestWeekly: latest?.utilization ?? null, weeklyResetsAt: latest?.resetsAt ?? null,
      weeklyLive: latest ? !(Date.parse(latest.resetsAt) <= now) : false,
      windows5h: peaks.length, ge80: peaks.filter((p) => p >= 0.8).length, full: peaks.filter((p) => p >= 1).length,
    };
  }).filter((r) => r.active || r.peakWeekly !== null || r.windows5h).sort((a, b) => Number(b.active) - Number(a.active) || a.account.localeCompare(b.account));

  const header = ['account', 'peak weekly', 'latest weekly', 'weekly resets', '5h windows', '>=80%', '100%'];
  const body = rows.map((r) => [
    r.account + (r.active ? '' : ' (off)'), pct(r.peakWeekly),
    r.latestWeekly === null ? '-' : r.weeklyLive ? pct(r.latestWeekly) : `${pct(r.latestWeekly)} (reset since)`,
    r.weeklyLive ? when(r.weeklyResetsAt) : '-', String(r.windows5h), String(r.ge80), String(r.full),
  ]);
  const widths = header.map((h, i) => Math.max(h.length, ...body.map((b) => b[i].length)));
  const line = (cells) => cells.map((c, i) => c.padEnd(widths[i])).join('  ').trimEnd();
  const text = [`Plan usage, last ${days} days (times ${tz}; history from ${history.length ? when(history[0].t) : 'no data yet'})`, line(header), ...body.map(line)].join('\n');
  return { rows, text };
}
