import assert from 'node:assert/strict';
import { chmodSync, mkdirSync, mkdtempSync, realpathSync, writeFileSync } from 'node:fs';
import { tmpdir } from 'node:os';
import { join } from 'node:path';
import { test } from 'node:test';
import { resolveRoutineScript, scheduleLabel, timerState } from '../routines.mjs';
import { startServer } from './helpers.mjs';

test('routines: schedule labels', () => {
  assert.equal(scheduleLabel('hourly'), 'Every hour');
  assert.equal(scheduleLabel('Mon..Fri 07:30'), 'Mon–Fri at 07:30');
  assert.equal(scheduleLabel('Mon 09:00'), 'Mondays at 09:00');
  assert.equal(scheduleLabel('Mon,Wed 18:00'), 'Mon, Wed at 18:00');
  assert.equal(scheduleLabel('08:15'), 'Every day at 08:15');
  assert.equal(scheduleLabel('*-*-01 06:00:00'), '*-*-01 06:00:00');
});

test('GET /api/routines merges schedules.json, timer state and the last thread', async () => {
  const s = await startServer();
  try {
    // Fake systemctl: the brief timer is active and has run; the audit timer isn't installed.
    const systemctl = join(s.root, 'systemctl');
    writeFileSync(
      systemctl,
      `#!/bin/sh
case "$3" in
  pingu-brief.timer) printf 'NextElapseUSecRealtime=@1936506600\\nLastTriggerUSec=@1936420246\\nActiveState=active\\n' ;;
  *) printf 'NextElapseUSecRealtime=\\nLastTriggerUSec=n/a\\nActiveState=inactive\\n' ;;
esac
`,
    );
    chmodSync(systemctl, 0o755);
    s.config.systemctlBin = systemctl;
    writeFileSync(join(s.dataDir, 'pingu.env'), 'PINGU_TZ=Europe/Lisbon\n');
    mkdirSync(join(s.dataDir, 'scripts'), { recursive: true });
    writeFileSync(join(s.dataDir, 'scripts', 'heartbeat.sh'), '#!/bin/sh\n');
    writeFileSync(
      join(s.dataDir, 'schedules.json'),
      JSON.stringify({
        _note: 'x',
        heartbeat: { name: 'Heartbeat', bot: 'brief', description: 'Checks things.', when: 'hourly', anyZone: true, script: 'scripts/heartbeat.sh' },
        brief: { name: 'Morning brief', bot: 'brief', description: 'Writes the brief.', when: 'Mon..Fri 07:30', title: 'Morning brief', prompt: 'Write it.', follows: 'roles/brief.md' },
      }),
    );
    const { body: thread } = await s.api('POST', '/api/runs', { bot: 'brief', text: 'Write it.', source: 'schedule' });
    mkdirSync(join(s.stateDir, 'routines'), { recursive: true });
    writeFileSync(join(s.stateDir, 'routines', 'brief.json'), JSON.stringify({ threadId: thread.threadId, at: '2031-05-13T06:30:47Z' }));
    writeFileSync(join(s.stateDir, 'routines', 'heartbeat.json'), JSON.stringify({ threadId: 'thr_deleted', at: '2031-05-12T10:00:00Z' }));

    const { status, body } = await s.api('GET', '/api/routines');
    assert.equal(status, 200);
    assert.deepEqual(body, [
      {
        id: 'heartbeat', name: 'Heartbeat', bot: 'brief', description: 'Checks things.', kind: 'script', follows: 'scripts/heartbeat.sh', prompt: null, scriptPath: join(realpathSync(s.dataDir), 'scripts', 'heartbeat.sh'),
        schedule: 'Every hour', onCalendar: 'hourly', timeZone: null, active: false, nextRun: null, lastRun: null, lastThreadId: null, lastThreadAt: '2031-05-12T10:00:00Z', unread: 0,
      },
      {
        id: 'brief', name: 'Morning brief', bot: 'brief', description: 'Writes the brief.', kind: 'prompt', follows: 'roles/brief.md', prompt: 'Write it.', scriptPath: null,
        schedule: 'Mon–Fri at 07:30', onCalendar: 'Mon..Fri 07:30', timeZone: 'Europe/Lisbon', active: true,
        nextRun: '2031-05-14T06:30:00.000Z', lastRun: '2031-05-13T06:30:46.000Z', lastThreadId: thread.threadId, lastThreadAt: '2031-05-13T06:30:47Z', unread: 0,
      },
    ]);
  } finally {
    await s.close();
  }
});

const tree = () => {
  const root = mkdtempSync(join(tmpdir(), 'pingu-routine-script-'));
  const dataDir = join(root, 'data');
  const engineDir = join(root, 'engine');
  for (const dir of [dataDir, engineDir]) mkdirSync(join(dir, 'scripts'), { recursive: true });
  return { dataDir, engineDir };
};

test('routine script paths resolve against the data dir first, then the engine', () => {
  const { dataDir, engineDir } = tree();
  writeFileSync(join(engineDir, 'scripts', 'shared.sh'), '#!/bin/sh\n');
  writeFileSync(join(engineDir, 'scripts', 'both.sh'), '#!/bin/sh\n');
  writeFileSync(join(dataDir, 'scripts', 'both.sh'), '#!/bin/sh\n');
  writeFileSync(join(dataDir, 'scripts', 'mine.sh'), '#!/bin/sh\n');
  const where = { dataDir, engineDir };
  assert.equal(resolveRoutineScript('scripts/mine.sh', where), join(dataDir, 'scripts', 'mine.sh'));
  assert.equal(resolveRoutineScript('scripts/shared.sh', where), join(engineDir, 'scripts', 'shared.sh'), 'only the engine has it');
  assert.equal(resolveRoutineScript('scripts/both.sh', where), join(dataDir, 'scripts', 'both.sh'), 'the data dir wins');
  assert.equal(resolveRoutineScript('scripts/missing.sh', where), null);
  assert.equal(resolveRoutineScript('../outside.sh', where), null, 'no climbing out');
  assert.equal(resolveRoutineScript('/etc/passwd', where), null, 'no absolute paths');
});

test('GET /api/routines reports where a routine script resolves from', async () => {
  const s = await startServer();
  try {
    const engine = s.config.engineDir;
    writeFileSync(join(s.dataDir, 'schedules.json'), JSON.stringify({
      mine: { name: 'Mine', bot: 'brief', when: 'hourly', script: 'scripts/mine.sh' },
      shipped: { name: 'Shipped', bot: 'brief', when: 'hourly', script: 'scripts/heartbeat.sh' },
      gone: { name: 'Gone', bot: 'brief', when: 'hourly', script: 'scripts/not-there.sh' },
    }));
    mkdirSync(join(s.dataDir, 'scripts'), { recursive: true });
    writeFileSync(join(s.dataDir, 'scripts', 'mine.sh'), '#!/bin/sh\n');
    const { body } = await s.api('GET', '/api/routines');
    const byId = Object.fromEntries(body.map((r) => [r.id, r.scriptPath]));
    assert.equal(byId.mine, join(realpathSync(s.dataDir), 'scripts', 'mine.sh'));
    assert.equal(byId.gone, null);
    assert.ok(byId.shipped === null || byId.shipped.startsWith(engine), 'a script only the engine ships comes from the engine');
  } finally {
    await s.close();
  }
});

test('timer state looks at the pingu- unit first and falls back to the legacy unit', async () => {
  const root = mkdtempSync(join(tmpdir(), 'pingu-timers-'));
  const systemctl = join(root, 'systemctl');
  writeFileSync(
    systemctl,
    `#!/bin/sh
case "$3" in
  pingu-new.timer) printf 'LoadState=loaded\\nActiveState=active\\nNextElapseUSecRealtime=@1936506600\\nLastTriggerUSec=n/a\\n' ;;
  crew-old.timer) printf 'LoadState=loaded\\nActiveState=active\\nNextElapseUSecRealtime=@1936506600\\nLastTriggerUSec=n/a\\n' ;;
  *) printf 'LoadState=not-found\\nActiveState=inactive\\nNextElapseUSecRealtime=\\nLastTriggerUSec=n/a\\n' ;;
esac
`,
  );
  chmodSync(systemctl, 0o755);
  assert.equal((await timerState(systemctl, 'new')).active, true);
  assert.equal((await timerState(systemctl, 'old')).active, true, 'a unit not yet renamed still counts');
  assert.equal((await timerState(systemctl, 'none')).active, false);
});
