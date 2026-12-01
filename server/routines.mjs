// Routines (GET /api/routines): schedules.json plus each timer's next and last run from
// systemd and the last thread the routine started (state/routines/<id>.json).
import { execFile } from 'node:child_process';
import { existsSync, readFileSync } from 'node:fs';
import { isAbsolute, join } from 'node:path';
import { ENGINE_DIR, identity } from './config.mjs';

const ID = /^[a-z0-9-]+$/;
const WEEKDAYS = { Mon: 'Mondays', Tue: 'Tuesdays', Wed: 'Wednesdays', Thu: 'Thursdays', Fri: 'Fridays', Sat: 'Saturdays', Sun: 'Sundays' };

const readJson = (file) => {
  try {
    return JSON.parse(readFileSync(file, 'utf8'));
  } catch {
    return null;
  }
};

// "hourly" → "Every hour", "Mon..Fri 07:30" → "Mon–Fri at 07:30", "Mon 09:00" → "Mondays at 09:00".
export function scheduleLabel(when) {
  const named = { hourly: 'Every hour', daily: 'Every day at 00:00', weekly: 'Mondays at 00:00' };
  if (typeof when !== 'string') return '';
  if (Object.hasOwn(named, when)) return named[when];
  const match = /^(?:(\S+)\s+)?(\d{1,2}:\d{2})$/.exec(when.trim());
  if (!match) return when;
  const [, days, time] = match;
  if (!days) return `Every day at ${time}`;
  if (Object.hasOwn(WEEKDAYS, days)) return `${WEEKDAYS[days]} at ${time}`;
  return `${days.replace(/\.\./g, '–').replace(/,/g, ', ')} at ${time}`;
}

// systemctl show --timestamp=unix prints "@<seconds>", or nothing / "n/a" when there's none.
const unixToIso = (value) => {
  const seconds = /^@(\d+)$/.exec(value ?? '')?.[1];
  return seconds ? new Date(Number(seconds) * 1000).toISOString() : null;
};

export const TIMER_PREFIXES = ['pingu-', 'crew-'];

function showTimer(systemctl, unit) {
  return new Promise((resolve) => {
    execFile(
      systemctl,
      ['--user', 'show', `${unit}.timer`, '--timestamp=unix', '-p', 'LoadState', '-p', 'ActiveState', '-p', 'NextElapseUSecRealtime', '-p', 'LastTriggerUSec'],
      { timeout: 5000 },
      (error, stdout) => {
        if (error) return resolve({ loaded: false, active: false, nextRun: null, lastRun: null });
        const props = Object.fromEntries(String(stdout).split('\n').filter(Boolean).map((l) => [l.slice(0, l.indexOf('=')), l.slice(l.indexOf('=') + 1)]));
        resolve({ loaded: props.LoadState !== 'not-found', active: props.ActiveState === 'active', nextRun: unixToIso(props.NextElapseUSecRealtime), lastRun: unixToIso(props.LastTriggerUSec) });
      },
    );
  });
}

export async function timerState(systemctl, id) {
  let state = { loaded: false, active: false, nextRun: null, lastRun: null };
  for (const prefix of TIMER_PREFIXES) {
    state = await showTimer(systemctl, `${prefix}${id}`);
    if (state.loaded) break;
  }
  const { active, nextRun, lastRun } = state;
  return { active, nextRun, lastRun };
}

/** A routine's `script` path: the data dir first (instance scripts), then the engine; null when neither has it. */
export function resolveRoutineScript(script, { dataDir, engineDir }) {
  if (typeof script !== 'string' || !script.trim() || isAbsolute(script) || script.split('/').includes('..')) return null;
  for (const root of [dataDir, engineDir]) {
    const path = join(root, script);
    if (root && existsSync(path)) return path;
  }
  return null;
}

// One schedules.json entry by id (a non-`_` key that is a routine), or null: what a routine thread may be tagged with.
export function routineEntry(dataDir, id) {
  if (typeof id !== 'string' || !ID.test(id)) return null;
  const entry = readJson(join(dataDir, 'schedules.json'))?.[id];
  return entry && typeof entry === 'object' && !Array.isArray(entry) ? entry : null;
}

export function routineTitle(dataDir, id, entry, at = new Date(), tz) {
  const timeZone = tz ?? identity({ PINGU_DATA_DIR: dataDir }).tz;
  let time;
  try {
    time = new Intl.DateTimeFormat('en-GB', { hour: '2-digit', minute: '2-digit', hourCycle: 'h23', timeZone }).format(at);
  } catch {
    time = at.toISOString().slice(11, 16);
  }
  return `${entry?.name ?? id} ${time}`;
}

export async function listRoutines({ dataDir, engineDir = ENGINE_DIR, stateDir, systemctl, store, tz }) {
  const schedules = readJson(join(dataDir, 'schedules.json')) ?? {};
  const timeZone = tz ?? identity({ PINGU_DATA_DIR: dataDir }).tz;
  const entries = Object.entries(schedules).filter(([id, r]) => !id.startsWith('_') && ID.test(id) && r && typeof r === 'object');
  return Promise.all(
    entries.map(async ([id, r]) => {
      const last = readJson(join(stateDir, 'routines', `${id}.json`));
      const lastThread = typeof last?.threadId === 'string' ? store.getThread(last.threadId) : undefined;
      return {
        id,
        name: r.name ?? id,
        bot: r.bot ?? null,
        description: r.description ?? '',
        kind: r.script ? 'script' : 'prompt',
        follows: r.script ?? r.follows ?? null,
        scriptPath: r.script ? resolveRoutineScript(r.script, { dataDir, engineDir }) : null,
        prompt: r.script ? null : (r.prompt ?? null),
        schedule: scheduleLabel(r.when),
        onCalendar: r.when ?? null,
        timeZone: r.anyZone ? null : timeZone,
        ...(await timerState(systemctl, id)),
        lastThreadId: lastThread ? lastThread.id : null,
        lastThreadAt: typeof last?.at === 'string' ? last.at : null,
        unread: store.unreadInRoutine(id), // In-Routines threads of this routine that are unread and not archived (server 1.30.0)
      };
    }),
  );
}
