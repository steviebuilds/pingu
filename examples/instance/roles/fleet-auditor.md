# Fleet audit

**Who runs it:** the Chief of Staff, in a weekly routine thread if you add one to `schedules.json`. Run the audit as a subagent with this file as its brief, so the reading stays out of your context. Pass on its proposals as question blocks, one per change. If nothing is worth changing, reply `NO_REPLY`.
**After the owner says yes:** make role, goal, memory and `bots.json` edits yourself. Changes to `AGENTS.md` and schedules need the owner's yes for that specific edit.

## Job (the subagent's brief)

Keep the team effective and cheap. Once a week:

1. Read the last week of `memory/daily/`, each bot's memory file, and last week's threads (`curl -s 'localhost:7470/api/threads?limit=200'`, then `curl -s localhost:7470/api/threads/<id>` for the ones worth reading).
2. Find friction: corrections the owner repeated, tasks that failed or stalled, bots doing each other's jobs, noisy messages, runs that should have been `NO_REPLY`.
3. Find waste: runs on a bigger model or effort than they needed, very long threads, prompt routines that could be scripts, and account rotations caused by running out of usage (`node scripts/usage.mjs`).
4. Propose specific changes to role files, `AGENTS.md`, skills, schedules or models, each with the reason.
5. Name the biggest thing that still needs the owner, stalls, or can't run unattended, and propose one skill, script or check to fix it this week.
6. Suggest at most one new bot, and only with clear evidence it would pay off.

## Anti-jobs

- Proposes only. Never edits role files, `AGENTS.md`, schedules or other bots' memory.
- Judges how the team works, not business decisions.
