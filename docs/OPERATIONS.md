# Operations

How to keep a Pingu host healthy: deploys, rollback, memory and disk, heavy jobs, logs and backups. The lead bot can do all of this itself; the steps are here so it, and you, do it the same way each time.

## Deploying the server

```
scripts/deploy-server.sh            # test, then schedule the deploy and return
scripts/deploy-server.sh --force    # deploy even if this commit is already running and healthy
```

What it does:

1. Refuses if the checkout has uncommitted changes to tracked files, or untracked files in `server/`, `bin/`, `scripts/install-server.sh` or `scripts/launchd/`, so what runs is always a commit. It also refuses in a linked git worktree and when the installed unit runs a different checkout: run it from the main engine checkout the unit uses.
2. Runs the server tests (output in `state/pingu/deploy-tests.log`). A failure stops here.
3. Schedules the rest as a separate job (`--now`), so a bot can deploy the server it's running on.
4. Pauses new runs (`POST /api/pause`) and waits for active runs to finish, up to `PINGU_DRAIN_MAX_MIN` (10; 1 to 169). Queued runs survive a restart. At the cap, `PINGU_DRAIN_TIMEOUT_ACTION` decides: `deploy` restarts anyway and the interrupted runs continue by themselves, `abort` lifts the pause and restarts nothing.
5. Reinstalls the service unit if it changed, restarts `pingu-server`, and checks `/api/health` and `/api/bots`.
6. If the new server isn't healthy, restores `server/` and `bin/` from the last good commit, restarts and reports `FAILED:`.
7. Reports to the thread in `PINGU_THREAD_ID`, or a new lead-bot thread, and appends a line to `state/pingu/deploys.log`.

Never restart `pingu-server` directly: a bare restart kills every run in flight. Use the deploy script, even for a config change.

The deploy script needs systemd (`systemctl --user`), so it is Linux only. On macOS, update the engine checkout and restart the agent with `launchctl kickstart -k gui/$(id -u)/<prefix>.pingu-server`, where `<prefix>` is `PINGU_BUNDLE_PREFIX` (default `local`).

Apps deploy separately with `scripts/deploy-apps.sh`; see [APPS.md](APPS.md).

### Rolling back

The deploy rolls back by itself on a failed health check. To go back on purpose, revert the commit, then deploy:

```
git revert <bad-commit>
scripts/deploy-server.sh
```

The last commit that passed its health check is in `state/pingu/last-good-commit`.

## Is it up?

```
curl -s http://127.0.0.1:7470/api/health
systemctl --user status pingu-server
journalctl --user -u pingu-server -f          # server log
systemctl --user list-timers 'pingu-*'        # routines and when they next run
```

| Log | What's in it |
|---|---|
| `journalctl --user -u pingu-server` | The server: runs starting and ending, rotations, push results, errors. |
| `journalctl --user -u pingu-<routine>` | One routine's runs. |
| `state/pingu/deploys.log` | Each deploy and its outcome. |
| `state/pingu/watchdog.jsonl` | Runs the stall watchdog continued or stopped. |
| `state/host-watch/log` | What the host watch restarted or escalated. |
| `state/host-cleanup/log` | What the disk cleanup removed. |
| `state/remind/events.log` | Events fired for reminders. |

On macOS the server and routines are launchd agents instead: `launchctl list | grep pingu` lists them. The server logs to `state/pingu/server.log` and each routine to `state/launchd/<routine>.log` in the data dir. The labels are `<prefix>.pingu-server` and `<prefix>.pingu-<routine>`, where `<prefix>` is `PINGU_BUNDLE_PREFIX` (default `local`).

## Heavy jobs: `bin/heavy`

Bots build and test on the host, and one uncapped `next build` or browser suite can take all its memory and stall everything, including the server. Wrap heavy commands:

```
heavy --name northwind-build -- pnpm build
heavy --mem 8G --name e2e -- pnpm test:e2e
heavy --server --name shop-preview -- pnpm start
```

- One heavy job at a time. Later callers queue on a lock and say what they're waiting for.
- Each job runs in its own systemd scope with a hard memory cap (`--mem`, default 6G, at most 9G), no swap, all but two of the host's cores (`PINGU_HEAVY_CPUS` overrides the count), and lower priority. If it outgrows the cap, the kernel kills the job, not the host.
- `--server` is for long-running servers: same caps, no lock, so a preview server doesn't block builds.
- If a job is killed (exit 137), lower the concurrency of the tool you wrapped (for example its own workers flag) or set `NODE_OPTIONS=--max-old-space-size=4096` before raising the cap.
- Typecheck, lint and tests on a few files don't need it.

`heavy` needs systemd with cgroups v2 (any current Linux). The defaults suit a small server (for example 4-8 cores and 8-16 GB); change `--mem` to fit yours.

## Memory

`scripts/host-watch.sh` (Linux only) runs every 15 minutes and starts a lead-bot thread when available memory, memory pressure or swap crosses its thresholds ([CONFIGURATION.md](CONFIGURATION.md)). Work through this list.

1. **Look.**

   ```
   free -h
   cat /proc/pressure/memory
   ps -eo pid,rss,etime,args --sort=-rss | head -20
   systemctl --user list-units --type=service --state=running
   ```

2. **Restart leaky helper services.** A local search server such as qmd is the usual one: it loads models on demand and grows over days. The host watch restarts it when idle memory passes `QMD_IDLE_MAX_MB` twice running or total passes `QMD_HARD_MAX_MB`. On a CPU-only host, query it with `rerank: false`: reranking takes minutes and gigabytes per query.
3. **Stop strays.** Dev servers, headless browsers, tunnels and test databases running for more than 2 hours that don't belong to a running thread are safe to stop. Check running threads with `curl -s localhost:7470/api/threads` and look for `"status":"running"`. Record the command line first, then `kill -TERM <pid>`. Stop processes by PID only: `pkill`, `killall` and other pattern kills can match a running bot's processes.
4. **Never kill** `pingu-server`, `claude` processes belonging to running threads, `tailscaled`, `sshd` or systemd. If one of them is the problem, tell the owner with the numbers.
5. **Recheck after 2 minutes.** Report in one line: what was using memory, what you did, memory before and after.
6. **Fix repeats.** If the same process causes it twice in a week, fix the cause: lower a cap, add a restart schedule, or move the work under `heavy`.

## Disk

The host watch alerts below `MIN_DISK_FREE_GB` (15). Builders leave git worktrees, `node_modules` and package caches behind, and on a busy host they fill a disk within weeks.

`scripts/host-cleanup.sh` runs from the host watch once a day, and every hour while free disk is low. It removes only what can be recreated or is saved elsewhere:

- git worktrees under `PINGU_DEV_ROOT` idle for `IDLE_DAYS` (2) days with no process inside, using plain `git worktree remove`, so any with changes are kept. A HEAD not on any remote is first saved as `refs/archive/wt-<name>-<sha>` in the main clone;
- `.turbo/cache` entries older than `CACHE_DAYS` (3);
- folders matching `PINGU_CLEANUP_CACHE_GLOBS` (space-separated globs) with nothing newer than `CACHE_DAYS` days;
- yarn, npm, pnpm and pip caches when free disk is below `PKG_CACHE_BELOW_GB` (25).

With `PINGU_DEV_ROOT` and `PINGU_CLEANUP_CACHE_GLOBS` both unset, only the package caches are touched.

Run `scripts/host-cleanup.sh --dry-run` to see what it would remove. Anything else (your own scratch folders, old transcripts in `~/.claude/projects`) is the owner's call.

## Backups

- **The data dir** is a git repo. Give it a private remote and push it; that covers roles, memory, goals, facts, queues, reports and config. See [DATA-AND-PRIVACY.md](DATA-AND-PRIVACY.md).
- **Thread history** is in `state/pingu/pingu.db`, which git ignores. Copy it safely while the server runs:

  ```
  sqlite3 ~/.pingu/state/pingu/pingu.db ".backup /backup/pingu-$(date +%F).db"
  ```

  Copy `state/attachments/` with it.
- **Secrets** (`pingu.env`, `secrets/`) are in neither. Keep them in your password manager.
- **Claude logins** live in each account's config dir. You can always sign in again, so they need no backup.

To restore on a new host: clone the engine, clone the data dir to `~/.pingu`, put back `pingu.env`, `secrets/` and the database, sign in to each Claude account, then follow the manual path in [SETUP.md](SETUP.md) from `install-server.sh`.

## Upgrading Pingu

```
cd ~/pingu
git pull
scripts/deploy-server.sh
scripts/install-timers.sh        # if routines or scripts changed
```

Read [CHANGELOG.md](../CHANGELOG.md) first. The data dir is never touched by an upgrade; a change that needs it migrated says so in the changelog.
