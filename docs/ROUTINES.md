# Routines and the heartbeat

Routines are work on a timer: a morning brief, an hourly check, a weekly audit. They are listed in `schedules.json` in the data dir, installed as systemd user timers (launchd agents on macOS), and shown in the apps' Routines view.

## `schedules.json`

```json
{
  "heartbeat": {
    "name": "Heartbeat",
    "bot": "chief-of-staff",
    "description": "Model-free checks; wakes the lead bot only when something changed.",
    "when": "hourly",
    "anyZone": true,
    "randomDelaySec": 120,
    "timeoutSec": 540,
    "script": "scripts/heartbeat.sh"
  },
  "brief": {
    "name": "Morning brief",
    "bot": "chief-of-staff",
    "description": "Today, what needs Alex, what changed overnight.",
    "when": "Mon..Fri 07:30",
    "title": "Morning brief",
    "deliver": "list",
    "prompt": "Write the morning brief, following roles/brief.md.",
    "follows": "roles/brief.md"
  }
}
```

| Field | Meaning |
|---|---|
| key | The routine id: lower case, digits and hyphens. The unit is `pingu-<id>`. |
| `name`, `description` | Shown in the apps. |
| `bot` | The bot the routine belongs to. |
| `when` | A systemd calendar expression: `hourly`, `07:30`, `Mon..Fri 07:30`, `Mon 09:00`, `*:0/15`. |
| `anyZone` | `true`: run on the host's clock. Otherwise times are in your zone (`PINGU_TZ`) and timers are rewritten when it changes. |
| `randomDelaySec`, `timeoutSec` | Spread the start; stop the run after this many seconds (default 120 for scripts). |
| `script` | A model-free script. Looked up in the data dir first, then the engine. |
| `prompt`, `title` | Instead of a script: a prompt sent to `bot` as a new thread with this title. |
| `model`, `effort` | For prompt routines. Effort defaults to `medium`. |
| `deliver` | `"list"`: the thread goes straight into the bot's list instead of Routines. |
| `follows` | The file the routine follows, shown in the apps. |

After editing, run `scripts/install-timers.sh`. It writes one service and timer per routine, disables and removes the units of routines you took out, and reloads systemd. Check them with `systemctl --user list-timers 'pingu-*'`.

### Routine threads

A thread a routine starts sits in the Routines view, not in your lists, until it needs you. It moves to the bot's list and your Inbox when the reply ends with `NEEDS_OWNER`, asks a question card, or fails, or when you write in it. A bot can surface a thread that's worth seeing but needs nothing from you with `pingu-promote`. A reply of exactly `NO_REPLY` deletes the thread.

Keep routines cheap. Prefer a script that checks for change and wakes a bot only when there is something to do, over a prompt that runs a model every hour.

## The heartbeat

`scripts/heartbeat.sh` is the hourly routine everything else hangs off. It runs no model. It compares cheap signals with the last run and sorts what's new:

- **Wake signals** go into a digest that starts (or continues) a lead-bot thread: failed checks on default branches, host memory, deploy alerts, failed routine units, a time-zone change, broken customer checks, and anything your `checks.d/` scripts report.
- **Queue signals** (new issues, review requests on watched repos) are appended to `queues/<queue>.md` and wake nobody.

Each run also sends due reminders (`due-check.sh`), runs event-reminder checks (`remind-check.sh`), records the Claude plan gauge, and asks the server to hand over batched reports (`/api/drain`).

Try it without side effects:

```
scripts/heartbeat.sh --dry-run
```

### `heartbeat.json`

| Key | Meaning |
|---|---|
| `repos` | `{"acme/robot-firmware": "acme"}`: GitHub repos to watch and the queue their issues and review requests go to. Needs `gh` logged in. |
| `defaultQueue` | Queue for repos not listed (default `general`). |
| `healthUrls` | Production URLs checked by `scripts/site-health.sh`. |
| `memoryRunbook` | The doc named in the host-memory digest line. |
| `tzSourceLabel` | What to call the zone source in the time-zone message. |
| `triageNote`, `untrustedNote` | Closing lines of the heartbeat's prompt to the lead bot. |

### Customer checks

Checks that tell you customers are affected right now go in `scripts/customer-checks.local.sh` in the data dir, one line each:

```bash
check shop-up fast 10 curl -fsS -o /dev/null https://shop.example.com/
check orders-flowing hourly 60 "$PINGU_DATA/scripts/orders-in-last-hour.sh"
```

`check <id> <fast|hourly> <timeout seconds> <command…>`. A command prints nothing when healthy and `BROKEN: <What>: <details>` when customers are affected. The lead bot is woken at once to get the owning bot fixing it; after two hours without a verified fix the thread turns into a loud `🚨 CUSTOMERS BROKEN: <WHAT>` alarm, flagged and pushed to you. One thread follows each problem for its whole life. `URGENT: <text>` wakes the lead bot without opening a problem. `fast` checks can also run every 10 minutes through `scripts/fast-probe.sh` if you add it as a routine. The full contract is at the top of `scripts/lib/customer-broken.sh`.

## `checks.d/`: your own heartbeat checks

Business-specific checks are small executable scripts in `checks.d/` in the data dir. The heartbeat runs each one and files its output as if it had found the signal itself. The full contract, with every input variable and helper, is in [`examples/instance/checks.d/README.md`](../examples/instance/checks.d/README.md). In short:

- Files named `[0-9]*.sh` with the executable bit run in name order. `# stage: first|early|mid|late` and `# timeout: <seconds>` near the top set when and how long.
- Print nothing when there's nothing to report. Print `DIGEST: <text>` to wake the lead bot, `URGENT: <text>` to wake it in quiet hours too, `QUEUE: <queue><TAB><line>` to file a queue line.
- Source `scripts/lib/hb-check.sh` for helpers (`hb_digest`, `hb_urgent`, `hb_queue`, `hb_new_ids`).
- With `HEARTBEAT_DRY=1`, have no side effects.

```bash
#!/usr/bin/env bash
# stage: mid
# timeout: 30
. "$PINGU_ENGINE/scripts/lib/hb-check.sh"; hb_init
count=$(curl -fsS https://shop.example.com/api/orders/pending-count) || exit 0
[ "$count" -gt 20 ] && hb_digest "Northwind: $count orders waiting to ship"
exit 0
```

## Quiet hours and away mode

- **Quiet hours** run from `QUIET_FROM` to `QUIET_TO` in your zone (default 22 to 7). The heartbeat still runs and records signals, but only urgent ones wake the lead bot. Due reminders still go out.
- **Away mode**: while the file `PINGU_AWAY_FILE` exists (default `~/.pingu-away`), the morning brief is skipped and the heartbeat wakes the lead bot only for urgent signals. Your house rules should also tell bots to keep scheduled runs read-only and reply `NO_REPLY` unless something is urgent; the example `AGENTS.md` does. `touch ~/.pingu-away` to go away, `rm ~/.pingu-away` to come back.
- **Travel**: set `PINGU_TZ_SOURCE_HOST` to an ssh host whose clock follows you (your laptop). Each hour the heartbeat reads its zone; when it changes, it rewrites `PINGU_TZ` and `PINGU_CITY` in `pingu.env`, reinstalls the timers, and tells the lead bot.

## The host watch

`scripts/host-watch.sh` runs every 15 minutes as its own routine. It checks free memory, memory pressure, swap and disk, restarts a bloated qmd, notices a heartbeat that has stopped, and starts a lead-bot thread only for what it can't fix. With `WATCH_REMOTES` set it also reads other machines over ssh, report-only. Thresholds are in [CONFIGURATION.md](CONFIGURATION.md); what to do when it fires is in [OPERATIONS.md](OPERATIONS.md).
