# Architecture

Pingu has three parts: a Node server on an always-on machine (the **host**), shell scripts that systemd or launchd run on timers, and native apps for Mac, iPhone and Apple Watch. Every bot turn is one run of the real `claude` CLI. Everything a bot knows lives as plain files in the **data dir**.

```mermaid
flowchart LR
  subgraph Devices
    Mac[Mac app]
    Phone[iPhone app]
    Watch[Watch app] -- WatchConnectivity --> Phone
  end
  Mac -- HTTPS over Tailscale Serve --> Server
  Phone -- HTTPS over Tailscale Serve --> Server
  subgraph Host
    Server[pingu-server<br/>127.0.0.1:7470]
    Server --> DB[(SQLite<br/>state/pingu/pingu.db)]
    Server -- one process per run --> CLI[claude -p<br/>cwd = data dir]
    CLI --> Data[data dir<br/>roles, memory, goals, facts, queues]
    Timers[systemd timers / launchd] --> HB[heartbeat.sh<br/>routines]
    HB -- pingu-send --> Server
    CLI -- pingu-send, pingu-react --> Server
  end
  Server -- APNs --> Phone
  Server -- APNs --> Mac
```

## The pieces

| Piece | Where | What it does |
|---|---|---|
| Server | `server/` | HTTP API, auth, live updates over SSE, the run queue, push. Plain Node 22.13+, no npm dependencies. |
| Store | `server/store.mjs` | SQLite through `node:sqlite`: threads, messages, devices, questions. |
| Runner | `server/runner.mjs`, `server/claude.mjs` | Queues runs, starts `claude`, parses its stream, applies the reply rules. |
| Accounts | `server/accounts.mjs` | Picks the Claude login for each run and rotates when one hits its limit. See [ACCOUNTS.md](ACCOUNTS.md). |
| Push | `server/push.mjs` | Sends alerts and badge counts through APNs. |
| Tools for bots | `bin/` | `pingu-send`, `pingu-report`, `pingu-react`, `pingu-promote`, `pingu-artifact`, `pingu-note`, `next-q`, `queue-add`, `due-add`, `remind-on`, `wait-job`, `heavy`. |
| Heartbeat | `scripts/heartbeat.sh` | Hourly, model-free. Wakes the lead bot only when something changed. See [ROUTINES.md](ROUTINES.md). |
| Routines | `schedules.json` in the data dir | Timers written by `scripts/install-timers.sh`. |
| Noticing | `scripts/notice/` | A change feed that looks for contradictions across sources. |
| Apps | `apps/pingu/` | SwiftUI apps for macOS, iOS and watchOS. See [APPS.md](APPS.md). |

The engine (this repo) holds no personal data. The data dir holds all of it. [DATA-AND-PRIVACY.md](DATA-AND-PRIVACY.md) explains the split.

## Threads and runs

A thread is one conversation with one bot, backed by one `claude` session. The first run starts the session with `--session-id`; later runs use `--resume`, so the bot keeps its context across messages and restarts.

A run is started like this:

```
claude -p --output-format stream-json --verbose --include-partial-messages \
  --input-format stream-json --replay-user-messages \
  --dangerously-skip-permissions --model <model> --effort <effort> \
  --append-system-prompt <which bot you are, who sent the message, the reply rules>
```

- The working directory is the data dir, so the bot reads the data dir's `AGENTS.md`, its `.claude/` settings and skills, and its own `roles/<bot>.md`.
- `CLAUDE_CONFIG_DIR` points at the chosen account's config dir. API keys and OAuth token variables are removed from the environment, so a run always uses a subscription login.
- `PINGU_BOT`, `PINGU_THREAD_ID` and `PINGU_URL` tell the `bin/` tools who is calling.
- A message sent while a run is going is fed into the running process (`PINGU_LIVE_INPUT`), so the bot sees it mid-task.
- Read-only threads (the noticer's checks, `pingu-send --read-only`) get `--tools Read,Grep,Glob --strict-mcp-config`.

When a run ends, the runner reads the final reply:

| Reply | Effect |
|---|---|
| `NO_REPLY` (the whole reply) | Nothing to say. A thread whose only exchange this was is deleted. |
| Last line `NEEDS_OWNER` | Flags the thread for the owner: Inbox, push alert. (The legacy owner alias is still accepted; see `API.md`.) |
| Starts with `FAILED:` | Marks the run failed. |
| A ```` ```question ```` block | Becomes a question card the owner answers with one tap. |

[BOTS-ROLES-SKILLS.md](BOTS-ROLES-SKILLS.md) covers these from the bot's side.

## Threads between bots

A bot hands work to another bot with `pingu-send`. Inside a run, the new thread records its parent and source, and its result goes back to the parent thread instead of to the owner. Reports to the lead bot are held and handed over together once an hour (`PINGU_BATCH_REPORT_BOTS`, `POST /api/drain`), unless they are urgent or the owner wrote in the last few hours (`PINGU_OWNER_ACTIVE_HOURS`). Only the lead bot talks to the owner by default. With `PINGU_OWNER_FLAG_BOTS` set to the lead bot, anything another bot's own thread would flag (a question, `NEEDS_OWNER`, `FAILED:`, a crash) goes to the lead bot as an escalation thread instead of the owner's Inbox.

## Keeping runs healthy

- **Concurrency.** At most `PINGU_MAX_RUNS` runs at once (default 6), at most `PINGU_MAX_RUNS_PER_BOT` per bot (4), with a slot kept free for `PINGU_RESERVED_BOTS` (the lead bot).
- **Memory.** New runs wait while free memory, the lower of the host's and the server cgroup's headroom, is under `PINGU_MIN_AVAILABLE_MB` (1536); each run started in the last `PINGU_RUN_MEM_WINDOW_S` seconds (90) counts `PINGU_RUN_MEM_MB` (500) against it until it has allocated.
- **Time.** A run is stopped after two hours (`PINGU_RUN_TIMEOUT_MS`).
- **Stalls.** A watchdog stops a run that has been silent for 20 minutes, only sleeping for 30, or stuck on background tasks for 45, continues it once, then fails it. Actions are logged to `state/pingu/watchdog.jsonl`.
- **Usage limits.** Limit errors cool the account and the run moves to the next one.
- **Restarts.** Runs cut off by a restart are continued when the server comes back (`PINGU_RESUME_INTERRUPTED`).
- **One server per database.** Before it opens the database the server takes `<PINGU_DB>.server.lock`, which holds its pid. A second server pointed at the same file prints `pingu: another server (pid N) is using <file>; refusing to start` and exits 1 before `recover()` can touch any thread. A lock whose pid is dead (or is no longer a node process) is taken over, so a systemd restart works, and a clean shutdown removes the lock only if it still names that server. A server started inside a bot run (`PINGU_THREAD_ID` set) with an inherited `PINGU_STATE_DIR` or `PINGU_DB` outside its data dir is refused as well; start throwaway servers with `env -i` and a state dir inside the throwaway data dir.
- **Context size.** Sessions auto-compact past `PINGU_COMPACT_TOKENS` (150,000), and a long-idle thread is compacted before it resumes (`PINGU_RESUME_COMPACT_TOKENS`).
- **Titles.** A small model names new threads (`PINGU_TITLE_MODEL`).

## Access

The server listens on `127.0.0.1:7470` only. Tailscale Serve publishes it on your tailnet over HTTPS and adds a `Tailscale-User-Login` header; the server accepts a request only when that login is in `PINGU_ALLOWED_LOGINS`, and refuses to start when the list is empty. Requests from the host itself without the header are trusted, which is how the `bin/` tools and scripts talk to it. The apps hold no tokens.

## Routines, heartbeat and noticing

Timers start routines from `schedules.json`: either a script, or a prompt that becomes a thread for a bot. The hourly heartbeat is a shell script that checks for change without a model (failed CI, host memory, deploy alerts, failed routines, the owner's own `checks.d/` scripts) and wakes the lead bot with a digest only when something needs a look. From a heartbeat check, the noticer (`scripts/notice/`) builds a feed of what changed in documents, calendars, sites and deploys, gives each business's lead a read-only run with the changes and its facts sheet, and keeps only findings backed by quotes from two sources. Details in [ROUTINES.md](ROUTINES.md) and [KNOWLEDGE.md](KNOWLEDGE.md).

## Apps

The Mac and iPhone apps talk to the server over HTTPS and keep a live connection open (SSE) for new messages. The watch app talks only to the iPhone. Push goes through APNs with your own Apple key. The full API is in [API.md](API.md).

## Code map

| File | Job |
|---|---|
| `server/index.mjs` | Entry point. |
| `server/config.mjs` | Reads `pingu.env` and the environment; resolves the engine and data dirs. |
| `server/app.mjs` | HTTP routes, auth, SSE. |
| `server/runner.mjs` | Queue, runs, reply rules, child threads, batched reports. |
| `server/claude.mjs` | Starts the CLI and parses `stream-json`. |
| `server/accounts.mjs` | Account choice, rotation, transcript copy between accounts. |
| `server/stall.mjs` | Stall watchdog. |
| `server/questions.mjs` | Question cards. |
| `server/routines.mjs` | Routines view and routine threads. |
| `server/push.mjs`, `server/watch.mjs` | APNs and the watch summary. |
| `server/voice.mjs` | Voice notes: levelling and transcription. |
| `server/titles.mjs` | Thread titles. |
| `server/login-alerts.mjs` | Expiring and dead Claude logins. |
