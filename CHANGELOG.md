# Changelog

All notable changes to Pingu are recorded here. The format follows [Keep a Changelog](https://keepachangelog.com/en/1.1.0/), and Pingu uses [semantic versioning](https://semver.org/). The server reports its own version (`server/package.json`, `/api/health`), which moves separately from the release number.

## [Unreleased]

### Changed

- **Only the lead bot reaches the owner (opt in):** `PINGU_OWNER_FLAG_BOTS` lists the bots that may flag the owner's Inbox (default `*`). For any other bot, a thread the owner didn't start or write in no longer flags on `NEEDS_OWNER`, `FAILED:`, a question block, a crash, a restart cut-off or an alert note: the server opens an escalation thread with the lead bot (`source: bot:<id>`, held for the hourly drain unless urgent) and the lead decides whether the owner needs it.

- **Effective run caps are visible:** the startup log line names the per-bot cap too, and `/api/health` reports `runCaps` (`{ maxRuns, maxRunsPerBot }`) to an allowed caller.
- **Run caps apply live:** `PINGU_MAX_RUNS` and `PINGU_MAX_RUNS_PER_BOT` are re-read from `pingu.env` each time the queue is checked, so changing them no longer needs a restart (and no wait for live runs to finish). The server logs `run caps now N runs, M per bot (pingu.env)` when they change, and `SIGHUP` to the main process re-checks the queue at once (`systemctl --user kill -s HUP --kill-whom=main pingu-server`).
- **Run slots:** the defaults are now 6 runs at once (`PINGU_MAX_RUNS`) and 4 per bot (`PINGU_MAX_RUNS_PER_BOT`). The memory guard also reads the server's cgroup headroom (`memory.max` - `memory.current` + `inactive_file`, `PINGU_MEM_CGROUP`) and uses the lower of that and `MemAvailable`. Each run started in the last 90 seconds (`PINGU_RUN_MEM_WINDOW_S`) counts 500 MB (`PINGU_RUN_MEM_MB`) against the reading until it has allocated, so a burst of new runs cannot all pass the check on one reading.

### Fixed

- **Deploy and restart no longer cut off live runs.** The server takes a lock next to its database (`<db>.server.lock`) and a second server on the same file refuses to start, so a stray `node server/index.mjs` can no longer mark live threads failed through `recover()`. A server started inside a bot run with a `PINGU_STATE_DIR` or `PINGU_DB` outside its data dir is refused. `/api/health` reports `activeRuns` (thread ids), and `scripts/deploy-server.sh` waits for the union of running threads, `activeRuns` and live `claude` children of the unit, naming each in its report.

### Added

- **Board artifacts and share links (server 2.4.0):** an artifact can now be a board (`kind: "board"`), a live web page the bots maintain, registered by a loopback upstream on a port listed in `PINGU_BOARD_UPSTREAMS` (or a folder or `.html` file in the data dir) and the `viewUrl` the apps open. Boards list with the documents, keep the side chat (its prompt says where the board lives instead of carrying content) and are refused writes; older apps list them and show a note. Any shareable artifact can get read-only browser links (`POST /api/artifacts/:id/shares`, `pingu-artifact share|shares|unshare`), served by a second listener on `PINGU_SHARE_PORT` (127.0.0.1 only, off by default) that serves nothing but `/s/<token>`, a server-rendered document page and a read-only proxy to a board's allow-listed paths. Tokens are 32 random bytes stored only as SHA-256; a link opens into a path-scoped `HttpOnly` session cookie; unknown, expired and revoked links look the same; revocation, archive and delete apply on the next request and cut open streams; failed openings and per-link traffic are rate-limited; each use is audited in `state/pingu/share-access.jsonl`. `/api/health` tells apps `sharing`. See `docs/SHARING.md` and `docs/API.md`.
- **Updates from a child that is still working:** `bin/pingu-report "<text>"` (`POST /api/threads/:id/report`) sends the parent thread an "Update from <bot> (<title>), still working:" message at once, never held for batching, with `meta.interim: true`. A child that holds for background helpers (a critic after a merge) used to keep every reply until they finished, so "it's on main" reached the owner a median 17 minutes late. The child-thread preamble now tells bots to use it; the final report still follows.
- **Big attachments (server 2.1.0):** chunked, resumable uploads (`POST/PUT/GET/DELETE /api/uploads`, 8 MiB chunks, 4 GiB limit, a 24 h sweep and a free-disk guard) that a message refers to with `{ uploadId }`. Video attachments get `ffprobe` facts and a poster frame, every stored attachment gets `size`, and the bot is told a video's size, length, dimensions and whether it is the original file.
- **Artifacts (server 2.2.0):** versioned Markdown documents the owner and the bots edit together. Content stays in plain files in the data dir (an existing file can be registered where it is); SQLite keeps the registry and the last 200 versions. `PUT` takes a `baseVersion` and merges a stale write line by line, or answers `409` with the current document when the edits overlap. Edits made straight to the file are picked up as versions by `file`. A side-chat thread per artifact (`Thread.artifactId`, `POST /api/artifacts/:id/chat`) shows its runs the current document, `artifact.updated` and `artifact.deleted` events keep apps live, and `bin/pingu-artifact` (`list`, `show`, `create`, `write`, `path`) gives bots the same access: `write` requires `--base N`, and `show` prints the version on stderr. The side chat answers with the stored message and rejects blank text before creating a thread; a prompt whose document was cut tells the bot to Read the file in full before editing; the file watcher re-arms when its folder is deleted or recreated. See `docs/API.md`.
- **Helper status (server 2.3.0):** `Thread.helpers` tells the apps, live, which helpers (subagents and background shells) a running thread is waiting on: each item has a description, kind, background flag and `running`, `done` or `failed` state, and `waiting` is true while the run holds only for them. It comes from the CLI's own events, goes out as `thread.updated` (at most one per 500 ms) and is `null` again when the run ends. The watchdog's continuation text and the bg-killed text now tell bots to launch subagents in the background and end the turn or do other work (the completion notification wakes them) instead of running them in the foreground. See `docs/API.md`.
- **Held replies keep their question cards (server 2.3.0):** a reply held while background helpers run (or for unread input) now has its `question` blocks parsed at once, so the stored message carries `meta.questions` and `meta.body` and the apps show cards during the wait and after the run, not raw JSON. The final settle registers nothing twice: a card id counts once in `openQuestions`.
- **Background-helper status in the apps:** a running thread's bottom row shows what it is waiting on, from server 2.3.0's `Thread.helpers`. While the bot works, "Thinking…" gains a second line ("2 helpers: critic done, builder running"); while its text streams, that line shows on its own; once its turn has ended, the row reads "Waiting on 2 helpers: …" and the finished reply no longer shows streaming dots. The line is one line on the Mac and up to two on the iPhone, updates on `thread.updated`, and goes when the run ends. VoiceOver reads the row as one item ("Thinking. 2 helpers: …" or "Waiting on 2 helpers: …"), and on the Mac hovering shows the full line. Without the field (older servers) the row is unchanged.
- **Watch-face button:** a WidgetKit accessory widget (circular, corner, inline and rectangular, so the Smart Stack too). One tap opens the watch app on New chat with recording running (`pingu://new-chat?record=1`). A take already recording in a thread is never moved or dropped.

## 0.1.0 - 2026-12-01

First public release. Server 2.0.0, wire protocol v1.

### Added

- **Server** (`server/`): Node 22 with no npm dependencies and SQLite through `node:sqlite`. Threads backed by `claude -p` sessions with live input while a run streams, queued runs, a stall watchdog, context-size handling and automatic titles. HTTP and SSE API ([docs/API.md](docs/API.md)), served on localhost behind Tailscale Serve, with Tailscale identity as the authentication.
- **Two directories:** the engine holds code only; each owner's roles, memory, config, state and secrets live in a data dir (`~/.pingu` by default) that is its own private git repo.
- **`pingu` CLI:** `init` (with `--yes`, `--dry-run`, `--no-install` and `--force-merge`), `doctor` (with `--no-service` and `--json`), `paths`, `search` (a full-text index over the data dir) and `version`. `init`, `doctor`, `paths` and `search` take `--data-dir`.
- **Bot tools:** `pingu-send`, `pingu-react`, `pingu-promote`, `pingu-note`, `next-q`, `queue-add`, `due-add`, `remind-on`, `wait-job` and `heavy`.
- **Replies the server understands:** `NO_REPLY`, `NEEDS_OWNER` (the legacy owner alias works too, see `docs/API.md`), `FAILED:`, reactions, and question blocks shown as one-tap cards.
- **Routines** from `schedules.json`, installed as systemd user timers (`pingu-*`) or launchd agents, following the owner's time zone.
- **Heartbeat:** an hourly model-free check of CI, failed routines, deploys, host memory, customer checks and `checks.d/` scripts, waking the lead bot only on change; quiet hours and away mode.
- **Noticer:** a model-free change feed and read-only runs that report contradictions backed by quotes from two sources.
- **Reminders:** `due-add` at a time, `remind-on` on a pushed event, a polled check or a Wi-Fi change on a Mac laptop.
- **Claude accounts:** rotation across the owner's own seats by use and limits, threads that keep their seat, expired-login detection, re-sign-in from the app, and long-lived token seats.
- **Push** straight to APNs, with alarms, question buttons on iPhone notifications and quiet replies.
- **Voice notes** transcribed on the host.
- **Apps** (`apps/pingu/`): SwiftUI for macOS, iOS and watchOS 26, configured through a gitignored `Local.xcconfig`.
- **Operations:** safe server deploys with drain and rollback, `bin/heavy` for capped builds and tests, a host watch and disk cleanup.
- **Leak guard** (`tools/leak-guard.sh`) in the pre-commit hook and CI, with an optional private denylist.
- Example data dir (`examples/instance/`) and documentation (`docs/`).

[Unreleased]: https://github.com/steviebuilds/pingu/compare/v0.1.0...HEAD
