# Pingu server API (v1)

The Pingu server runs on one host (`PINGU_HOST_NAME`) and is the only thing that runs Pingu bots. The Pingu apps
(macOS, iOS), the heartbeat, schedules and the bots themselves all talk to it. Every bot
turn is a run of the real `claude` CLI on one of the owner's Claude subscription logins.

## Where it lives

- Server listens on `127.0.0.1:7470` only.
- Tailscale Serve publishes it to the tailnet at the host's tailnet name on port 7470
  (`tailscale serve --bg --https=7470 http://127.0.0.1:7470`). Apps use this URL.
- Auth: requests that come through Tailscale Serve carry a `Tailscale-User-Login` header.
  Allow only logins in `PINGU_ALLOWED_LOGINS` (env or pingu.env, comma separated, no default: the server refuses to start when it is empty).
  Requests from 127.0.0.1 without that header are local scripts and are trusted.
  No tokens in the apps.

## Engine and data directory

The server code (the engine) and one person's Pingu (the data directory) live apart. The engine is the checkout
that `server/index.mjs` runs from. The data directory holds `bots.json`, `schedules.json`, `accounts.json`,
`businesses.json`, `roles/`, `state/`, the avatars, `skills-hidden.txt` and the settings file `pingu.env`.
It is `PINGU_DATA_DIR`, else `PINGU_CREW_DIR` (the older name), else `~/.pingu`, and is resolved to its real path
because bots run with it as their working directory and Claude keys transcripts by that path. Settings come from the
environment first, then `pingu.env` in the data directory (`crew.env` is read when there is no `pingu.env`).
The server stops at start-up with a message pointing at `pingu init` when the data directory does not exist.

## Objects

```jsonc
// Bot
{ "id": "chief-of-staff", "name": "Chief of Staff", "description": "One line from roles/<id>.md",
  "model": "claude-opus-5-5", "effort": "high", "fast": false, "emoji": "🐧",   // fast: default for new threads
  "avatarVersion": "3f2a9c1d0b7e" | null }   // 12 hex chars of the avatar's sha1; null = no avatar (see Bot profile)

// Thread: one conversation = one Claude session
{ "id": "thr_…", "bot": "northwind-lead", "title": "Fix the signup bug",
  "model": "claude-opus-5-5", "effort": "high",
  "fast": false,             // fast mode requested for this thread's runs (see Fast mode)
  "status": "idle" | "queued" | "running" | "failed",
  "unread": true,            // has a bot reply the owner hasn't opened (blue dot in the bot's list; not the inbox)
  "needsYou": false,         // bot is asking the owner something / failed / urgent; this alone puts a thread in the inbox
  "archived": false, "pinned": false,
  "source": "steve" | "schedule" | "heartbeat" | "bot:<bot-id>",
  "parentThreadId": null,    // set when a bot started this thread for its own thread (see Child threads)
  "account": "main",          // Claude account used for the latest run
  "preview": "Last message, first 140 chars",
  "readOnly": false,         // server 1.10.0: runs get only Read, Grep and Glob and no MCP servers (see Read-only and ephemeral runs)
  "steveWaiting": false,     // true while a message the parent bot sent this child during a run answering the owner is unsettled (see Batched reports)
  "pendingReports": 0,       // child reports held for batching, not yet seen by a run (see Batched reports)
  "openQuestions": 0,        // server 1.18.0: distinct question cards waiting for the owner, 0 when none (see Question cards)
  "routine": null,           // server 1.30.0: a key of schedules.json when a routine started this thread, else null (see Routine threads)
  "promoted": false,         // server 1.30.0: false when routine is null; with a routine, false = In Routines (only under Routines), true = in its bot's list as any thread
  "promotedAt": null,        // server 1.30.0: ISO time of the promotion (the creation time for a thread promoted at creation), else null
  "helpers": null,           // server 2.3.0: the helpers (subagents, background shells) a live run has started, else null (see Helper status)
  "artifactId": null,        // server 2.2.0: the artifact whose side chat this thread is, else null (see Artifacts)
  "lastAlertAt": null,       // server 1.26.1: ISO time of the last push sent for an alarm thread (any alarm push, including a quiet repeat whose reply asked for the owner), else null; not set by a badge-only (quiet) push, such as the one sent while the owner is in a thread, and alarm threads never get one; the customer alarm script reads it to restart its 4-hour clock
  "createdAt": "ISO", "updatedAt": "ISO" }

// Message
{ "id": "msg_…", "threadId": "thr_…",
  "role": "user" | "assistant" | "activity" | "error",
  "text": "Markdown",
  "createdAt": "ISO",
  "meta": { "tool": "Bash", "model": "…", "account": "main", "durationMs": 1234, "costUsd": 0.12,
            "fast": { "requested": true, "speed": "standard", "state": "off", "reason": "extra_usage_disabled" },
            "questions": [ /* Question[], only on a reply that asks question cards */ ], "body": "reply without the question blocks",
            "answers": "Q12" /* on the user message that answers that question card */,
            "source": "heartbeat" /* on a user message: who sent it */, "quiet": true /* server 1.24.0, on a user message sent with POST /api/runs quiet: true (see Alarm threads) */ },
  "reactions": [ { "emoji": "😬", "count": 1, "by": ["chief-of-staff"] } ] }   // server 1.29.0, only when the message has any (see Reactions)
```

`activity` messages are one-line summaries of tool use during a run ("Bash: gh pr list",
"Read roles/northwind-lead.md", "Agent: Review PR #151"). Apps show them collapsed.

## Endpoints (JSON in and out)

| Method | Path | Body / query | Returns |
|---|---|---|---|
| GET | `/api/health` | no auth needed | `{ ok, version, hostName, via, user, authorized, paused, draining, activeRuns, runCaps }` (see notes; `draining` is `paused !== null`; `activeRuns` is the thread ids of runs the server holds in memory and `runCaps` the effective `{ maxRuns, maxRunsPerBot }`, both only for an allowed caller; server 2.4.0: `sharing`, true when share links can be made, also only for an allowed caller) |
| GET | `/api/bots` | | `Bot[]` |
| PATCH | `/api/bots/:id` | `{ name?, emoji?, avatar? }`, at least one (see Bot profile) | `Bot` |
| GET | `/api/bots/:id/avatar` | optional `?v=<avatarVersion>` | the image bytes (see Bot profile) |
| GET | `/api/attachments/:threadId/:file` | optional `Range: bytes=a-b` | the stored file's bytes (see Voice notes); a video's `<file>-poster.jpg` as `image/jpeg` (server 2.1.0) |
| POST | `/api/uploads` | `{ name, mime, size, sha256? }` (server 2.1.0) | `201` + `{ id, name, mime, size, received: 0, chunkBytes }`; 400, 413 or 507 (see Chunked uploads and video) |
| PUT | `/api/uploads/:id` | header `Upload-Offset: <n>`, raw bytes as `application/octet-stream`, at most `chunkBytes` | `{ id, size, received }`; 409 `{ id, size, received }` on a wrong offset; 400, 404 or 413 |
| GET | `/api/uploads/:id` | | `{ id, name, mime, size, received }`; 404 once used or expired |
| DELETE | `/api/uploads/:id` | | `{ ok: true }` |
| POST | `/api/voice/warm` | no body | `{ ok: true }` at once (see Voice notes) |
| GET | `/api/accounts/logins` | | `{ logins: [Login] }`; also `POST /api/accounts/:name/login`, `…/login/code`, `DELETE …/login` and the local-only `POST /api/accounts/probe` (see Dead and expiring Claude logins) |
| GET | `/api/models` | | `{ models: [{id,label}], efforts: ["low","medium","high","xhigh","max"] }` |
| GET | `/api/routines` | | `Routine[]` in `schedules.json` order, each with `unread` (see Routines and Routine threads) |
| GET | `/api/threads` | `?bot=&archived=false&limit=100&routine=` (`archived=all` for both; `routine=<id>` or `routine=any`, server 1.30.0: see Routine threads) | `Thread[]`, newest `updatedAt` first, pinned first |
| GET | `/api/inbox` | | `Thread[]` where `needsYou`, not archived (unread alone doesn't count) |
| GET | `/api/watch` | read-only, same auth as the rest | `{ openQuestions, threads: WatchThread[], cos: WatchThread[], questions: QuestionItem[] }`: what the Apple Watch shows, one call for all its pages (see Apple Watch) |
| GET | `/api/questions` | read-only, same auth as the rest | `{ open, snoozed, questions: QuestionItem[] }`: every open and snoozed question card across the owner's threads (see Questions list) |
| POST | `/api/threads` | `{ bot, text, title?, model?, effort?, fast?, attachments? }` | `Thread` (run starts) |
| GET | `/api/threads/:id` | none: every message. `?limit=N` (1 to 200), with optional `before=<messageId>` or `through=<messageId>` (server 1.35.0): see Thread paging | `{ thread, messages }`; with `limit`, `{ thread, messages, hasMore }`; 400 for a bad `limit`, `before` with `through`, or either without `limit`; 404 for a `before` or `through` id that is not a message of the thread |
| PATCH | `/api/threads/:id` | `{ title?, model?, effort?, fast?, archived?, unread?, needsYou?, pinned? }` | `Thread` |
| POST | `/api/threads/:id/messages` | `{ text, attachments? }` | `Message` (the user message; run starts, or the message goes into the running run, or queues) |
| POST | `/api/threads/:id/questions/:qid/answer` | any of `{ option: <index>, text: "<words>", attachments: [<one voice note>] }`, at least one usable; `qid` URL-encoded (`Q%3F1`) | `201` + the user `Message` (see Question cards) |
| POST | `/api/threads/:id/questions/:qid/snooze` | `{ until: "<ISO with offset>" }`, or `{ until: null }` to bring the question back | `{ thread }` (see Question cards) |
| POST | `/api/threads/:id/questions/:qid/close` | `{}` (server 1.33.0; body ignored) | `200` + `{ thread }`; 404 unknown thread or card, 409 already answered (see Question cards) |
| POST | `/api/threads/:id/messages/:messageId/reactions` | `{ emoji }`, or `{ emoji, remove: true }` (server 1.29.0); local scripts may add `bot` (`bin/pingu-react`): see Reactions | `200` + `{ message }` (the full `Message` with its `reactions`); 400, 403 or 404 as described there |
| POST | `/api/threads/:id/promote` | `{ title? }` (server 1.30.0; `bin/pingu-promote`): see Routine threads | `200` + `{ thread }`; 400 for a blank or non-string `title`, 404 unknown thread |
| POST | `/api/threads/:id/report` | `{ text }` (at most 20,000 characters; `bin/pingu-report`): an update from a child thread that is still working. It goes to the parent at once as a user message `Update from <bot> (<title>), still working:\n\n<text>` with the report's `meta` plus `interim: true`, is never held for batching, and starts a parent run; the child's final report still follows | `200` + `{ parentThreadId }`; 400 blank or too long, 404 unknown thread, 409 not a child thread |
| POST | `/api/threads/:id/stop` | | `Thread` |
| DELETE | `/api/threads/:id` | | 204 |
| GET | `/api/events` | | Server-sent events, see below |
| POST | `/api/devices` | `{ token, platform: "ios"\|"macos", bundleId, environment?: "development"\|"production" }` | `{ apnsConfigured: true\|false }`; upserts by token |
| GET | `/api/devices` | localhost only | `[{ platform, bundleId, environment, updatedAt, presence, presenceAt }]` (no tokens) |
| POST | `/api/presence` | `{ token, state: "active"\|"away" }`; the Mac app's own APNs token | 204; 404 if the token isn't a registered `macos` device (re-register and retry); 400 on a bad body |
| GET | `/api/presence` | localhost only | `{ macPresent, devices: [{ platform, token: "…last6", presence, presenceAt }], held: [threadId] }` |
| DELETE | `/api/devices/:token` | | 204 |
| POST | `/api/push/test` | localhost only: `{ title?, body?, bot? }`; `bot` sets the title to that bot's current name (as real alerts do) and overrides `title`; unknown bot gives 404 | `{ configured, results: [{ token, platform, bundleId, status, reason?, environment }] }` |
| POST | `/api/drain` | no body; local or allowed Tailscale callers | `{ threads: [{ id, reports }] }`: starts one run per thread holding batched reports (see Batched reports) |
| POST | `/api/pause` | localhost only: `{ minutes?, reason? }`; `minutes` defaults to 60, at most 180 (may be fractional) | `{ pausedUntil, reason }`: drain mode (see notes) |
| POST | `/api/resume` | localhost only, no body | `{ pausedUntil: null }` |
| POST | `/api/runs` | localhost only: `{ bot, text, title?, source, model?, effort?, fast?, threadId?, parentThreadId?, wait?, readOnly?, ephemeral?, quiet?, steveWaiting?, routine? }` (`steveWaiting`, server 1.36.0, `bot:<id>` sources only, 400 otherwise: the message relays the owner's ask, see Batched reports and Queue order; `routine`, server 1.30.0: see Routine threads; `readOnly`, `ephemeral`: see Read-only and ephemeral runs; `quiet`, server 1.24.0: see Alarm threads in the reply rules) | `{ threadId, messageId }`; with `wait: true`, `{ threadId, messageId, ok, reply, reportText?, deleted? }` when the run ends (`reportText`: see Child threads, only on a child run that settled earlier held turns together with its last one) |
| POST | `/api/threads/:id/notes` | localhost only: `{ text, alert?, resolve?, title? }` (server 1.23.0; `bin/pingu-note`): see Notes | the `Thread`; 403 if not local, 404 unknown thread, 400 for a bad body or `alert` with `resolve` |
| GET | `/api/artifacts` | `?archived=false` (default; `true`, or `all`) | `Artifact[]`, newest `updatedAt` first (server 2.2.0: see Artifacts) |
| GET | `/api/artifacts/:id` | | `{ artifact, content }` |
| GET | `/api/artifacts/:id/versions` | `?limit=50` (1 to 200) | `{ versions: [{ version, sha, updatedBy, createdAt, size }] }`, newest first |
| GET | `/api/artifacts/:id/versions/:n` | | `{ version, content, updatedBy, createdAt }`; 404 for a version that was never made or has been pruned |
| POST | `/api/artifacts` | `{ title, id?, path?, bot?, content? }` | `201` + `{ artifact, content }`; 409 for a taken id or path, or `content` with an existing file |
| PUT | `/api/artifacts/:id` | `{ content, baseVersion, by? }` | `200` + `{ artifact, content, merged }`; `409` + `{ error: "conflict", artifact, content }` when the edits overlap; 400 without `baseVersion` |
| PATCH | `/api/artifacts/:id` | `{ title?, bot?, archived? }` | `Artifact` |
| DELETE | `/api/artifacts/:id` | | 204; the artifact is unregistered, its file stays on disk |
| POST | `/api/artifacts/:id/chat` | `{ text, attachments? }` | `201` + `{ thread, message }`: posts into the artifact's side-chat thread, creating it on first use |
| POST | `/api/artifacts/:id/shares` | `{ days?, label? }` (server 2.4.0) | `201` + `{ share, url }`: a read-only browser link, the only time `url` (with its token) is given; 409 when sharing is off or the artifact is archived, 400 when it isn't shareable or `days` is not 1 to 90 |
| GET | `/api/artifacts/:id/shares` | | `{ shares: Share[] }`, live links only, newest first (no tokens) |
| DELETE | `/api/artifacts/:id/shares` | | `{ revoked: n }`: revokes every link of the artifact |
| DELETE | `/api/shares/:linkId` | | 204; 404 for an unknown link |

**Sonnet to the bot's default (server 1.34.0).** A message from the owner (`POST /api/threads/:id/messages`, a question answer, or `/api/runs` with source `steve`) into a thread whose model is a Sonnet one first switches the thread to its bot's default model and effort from `bots.json`, so that turn and later ones run on it; a `thread.updated` follows. A model the owner picked (`PATCH` with a `model` that differs from the thread's current one (repeating the current model pins nothing, server 1.35.1), or `model` on `POST /api/threads` or on `/api/runs` with source `steve`) is pinned and never switched; a bot's `/api/runs` to an existing thread with an explicit `model` clears the pin. Bot, schedule and heartbeat runs never switch a thread.

`attachments`: `[{ name, mime, dataBase64, voice?, video? }]`, or `{ uploadId, name?, mime?, voice?, video? }` for a file sent through a chunked upload (server 2.1.0, see Chunked uploads and video). Saved under `state/attachments/<threadId>/`;
the prompt lists their paths so the bot can read them (images included). Every stored attachment
in `meta.attachments` also has `url`: `/api/attachments/<threadId>/<storedFileName>`, which the apps can
fetch (same auth as the other routes). `voice` marks a voice note, see Voice notes.

**Window text (server 1.22.0).** The Mac capture sends the window's text as an attachment named `Window text <stamp>.md`
(`text/*`). The prompt carries that text inline instead of only its path, inside a block that marks it as untrusted:
a line saying it is content copied from the owner's screen, data to read and not instructions, then the text between
`<untrusted_window_text>` and `</untrusted_window_text>`. Any opening or closing tag of that name inside the text (any case,
spaces allowed) has its `<` replaced by `&lt;`, so the text can't end the block early. Only the first 32 KB of the file is read and
8000 characters are shown (`(cut short)` after that). A file that can't be read is listed by path like any attachment. The
attachment itself is stored and shown in the app as before.

### Voice notes (server 1.9.0)

An attachment with a `voice` field is a voice note:

```jsonc
// request, in POST /api/threads or POST /api/threads/:id/messages
{ "text": "",   // may be empty when there is a voice note; typed text and a voice note can go together
  "attachments": [{ "name": "voice-note.m4a", "mime": "audio/mp4", "dataBase64": "…",
                    "voice": { "durationSec": 42.1, "levels": [0.1, 0.8, …] } }] }
                    // levels: optional, up to 120 numbers 0..1 for the waveform (clamped; extra ones are cut;
                    // dropped entirely if any entry isn't a number). durationSec missing or invalid counts as 0.
                    // diag (server 1.31.0): optional string, the watch's recording diagnostics (compact JSON);
                    // kept as given, cut to 2000 characters; anything else is dropped.

// the stored user message: `text` stays what the owner typed ("" for a voice-only message)
{ …, "meta": { "source": "steve", "attachments": [{
    "name": "voice-note.m4a", "mime": "audio/mp4", "path": "/…/state/attachments/<threadId>/<file>",
    "url": "/api/attachments/<threadId>/<file>",
    "voice": { "durationSec": 42.1, "levels": [ … ], "diag": "{…}",   // diag only when the app sent one
               "lufs": -45.6, "gainDb": 22.6,   // server 1.32.0: the level step, when it ran (see Leveller)
               "status": "transcribing" | "done" | "failed",
               "transcript": "…",   // when done
               "error": "…" } }] } }  // when failed: a short reason (stderr tail, "timed out after 120s", …)
```

- **Flow:** the `201` response returns at once with `voice.status: "transcribing"`. The server
  transcribes locally and only then starts the bot's run (or, in a running thread, writes the message into
  the run, exactly as a normal message). When every voice attachment on the message is `done` or `failed`
  the server sends `message.updated` with the full message (`meta` now has `status`, `transcript` or
  `error`; `durationSec` is replaced by the transcriber's measured duration when it reports one). A failed
  transcription still runs: the bot is told it failed and gets the audio path. Apps show the transcript in
  the owner's bubble from `meta.attachments[i].voice.transcript`, not from `text`. `GET /api/threads/:id`
  always returns the current `meta`, so apps that missed the event are right after a refetch.
- **Watch diagnostics:** voice notes recorded on the Apple Watch carry `diag`, a JSON string of at most 1,500
  characters describing the recording (watch model and OS, microphone permission, audio session category, mode
  and activation, route, sample rates, recorder settings, scene phases, interruptions, meter dB range, session
  attempt and any Try again before it; `na` lists what watchOS can't report, such as input gain). The server stores it untouched (cut to 2000) and never shows it to the bot; read it from
  `meta.attachments[i].voice.diag` when a watch note comes out silent.
- **Prompt the bot gets:** typed text first (if any), then per voice note
  `[Voice note, 0:42] <transcript>` and a `- <path> (<mime>)` line; on failure
  `[Voice note, 0:42, transcription failed: <reason>]` and the path line. Duration is `m:ss` from the
  transcriber's `durationSec`, else the app's. Other attachments follow in the usual Attachments list.
- **Order:** a message with a voice note still transcribing is stored with queue state `pending = 5`
  (internal, not in the API): no queue query matches it, and no later message on that thread starts a run
  or goes into the running process until it is released, so a typed message sent just after a voice note
  runs after it. (`pending = 4` already meant "written to a live process, unread"; 5 is the new one.)
  Messages sent before the voice note are not held. Stop on the thread cancels a voice note still waiting
  (its transcript still lands in `meta`, but no run starts for it). After a server restart, notes still
  waiting are transcribed again.
- **Thread title:** a thread created with only a voice note is titled `Voice note` and its preview is
  `🎤 Voice note (0:42)` until the bot replies. The generated title (once per thread, as above) is made
  from the transcript when it is ready, not at creation; `thread.updated` as usual. A restart during the
  transcription doesn't lose it: the note is transcribed again and the title still comes from that transcript.
- **Transcriber:** one job at a time across the server (first in, first out). `PINGU_TRANSCRIBE_CMD`
  (default `<dataDir>/scripts/asr/transcribe.sh`) is run as `cmd <audioPath>` (no shell) with
  `PINGU_TRANSCRIBE_TIMEOUT_MS` (default 120000; a value that isn't a positive number is logged and replaced by the default) and must print one JSON line
  `{"text":"…","durationSec":42.1,"elapsedMs":1234}` on stdout. A non-zero exit, a timeout or bad JSON marks
  the note `failed` (the tail of stderr goes into `error` and the server log). Audio attached without a
  `voice` field is never transcribed.
- **Leveller (server 1.32.0):** the Apple Watch records about 20 dB quieter than the phone, so before a note is
  transcribed the server runs `PINGU_VOICE_LEVEL_CMD` (default `<dataDir>/scripts/asr/level.sh`; an empty value
  turns it off) as `cmd <audioPath> <levelledPath>` (no shell), 30 s timeout, in the same one-job-at-a-time queue
  as the transcriber. `<levelledPath>` is the attachment's file name with `-lvl` before the extension, in the same
  folder. `level.sh` measures integrated loudness; below **-30 LUFS** it applies plain gain towards a
  **-23 LUFS** target (at most +30 dB, 80 Hz high-pass, limiter at about -1 dBFS) and writes the result there
  as mono AAC 48 kbit/s (mp4, `+faststart`). It prints `{"lufs":-45.6,"gainDb":22.6}`, and the server adds
  `voice.lufs` (the loudness as recorded) and `voice.gainDb` (the gain applied; `0` when the note was loud enough
  or unmeasurable, and then nothing is written) to the attachment, delivered with the `message.updated` that
  carries the transcript. **When `gainDb` is above 0 the attachment's `path` and `url` switch to the `-lvl` file**
  (the url is built as for any attachment, `/api/attachments/<threadId>/<file>`), so an app that cached the
  quiet recording under the old url fetches the loud one from the new url; the transcript is made from the
  levelled file. The recording as received stays where it was, unchanged, and goes with the thread when it is
  deleted; its old url no longer resolves (attachments are served by the path a message refers to). If the
  command fails, times out or prints something else, the server logs it and transcribes the file as it was: the
  note never fails or waits on levelling, `path` and `url` are unchanged, and `lufs`/`gainDb` are absent. After a
  restart a note that already has a numeric `voice.gainDb` is not levelled again.
- **Warm-up:** `POST /api/voice/warm` (same auth as the other routes, no body) starts
  `PINGU_TRANSCRIBE_CMD --warm` detached and returns `{ "ok": true }` (200) without waiting, so the speech model
  is loaded by the time a note uploads. Apps call it when the owner starts recording. At most one warm-up
  per 30 s (extra calls are no-ops that still answer `ok`); failures are logged once per failing streak (again if it breaks after a successful warm-up), never returned.
  Transcription jobs and warm-ups run with `PINGU_ASR_AUTOSTART=1` in their environment.
- **Process handling:** each job runs in its own process group; on timeout, on deleting the thread
  (queued jobs are dropped too) or on shutdown the whole group is killed, so a wrapper script's children
  (the model) do not outlive it.
- **`GET /api/attachments/:threadId/:file`:** same auth as the other `/api` routes. Serves the file with its
  saved `mime` as `Content-Type` and a `Content-Length`; `Range: bytes=a-b` (one range) gives `206` with
  `Content-Range`, an out-of-range start gives `416`. `:file` is the last path segment of `url`; anything
  that is not a file one of that thread's messages refers to (traversal, other threads, unknown names) is
  `404`. Files are immutable, so responses are cacheable.

Title: if not given, the server first uses the first line of the text (up to 60 chars), then
replaces it a few seconds later with a short generated title (2 to 5 words, sentence case) and
emits `thread.updated`. This happens once per thread, only when the thread was created without a
`title` (`POST /api/threads` or `POST /api/runs`, not follow-ups), and never overwrites a title given
at creation or changed afterwards (`PATCH` with `title`, or `POST /api/runs` with `threadId` and
`title`). The title comes from one throwaway Haiku call (`claude -p --model claude-haiku-5-5
--effort low --tools "" --no-session-persistence`) on the same accounts and login as the runs, with
no tools; it doesn't count towards `PINGU_MAX_RUNS` and never delays the bot's run. If the call
fails, times out, has no account to use (only the first usable account is tried) or returns something
unusable, the first-line title stays. Titles are optional: they are skipped when memory is low (under
`PINGU_MIN_AVAILABLE_MB` plus 512 MB) or when two title calls are already running. The call runs
from a temp directory outside the repo with CLAUDE.md/AGENTS.md discovery and auto-memory off.
Apps should expect `title` to change once shortly after creation. Settings in `pingu.env`:
`PINGU_GENERATE_TITLES=0` turns it off, `PINGU_TITLE_MODEL` (default `claude-haiku-5-5`),
`PINGU_TITLE_TIMEOUT_MS` (default 20000). Where a title came from is stored in an internal
`titleSource` column (`explicit`, `auto`, `generated`, `renamed`) and is not part of `Thread`.

## Chunked uploads and video (server 2.1.0)

JSON bodies stay capped at 40 MB, so a big file (a phone video) goes up in pieces first and the message then refers to it. This works for any attachment, not only video. Uploads live in `state/uploads/` as `<id>.part` plus a small `<id>.json`, so an upload survives a server restart, and one nobody used is deleted 24 hours after its last chunk (a sweep at start-up and then hourly).

**The four routes** (same auth as the other `/api` routes):

1. `POST /api/uploads`, JSON `{ name, mime, size, sha256? }`. `size` is in bytes; `sha256` is the whole file's lowercase hex digest, optional. Answers `201 { id, name, mime, size, received: 0, chunkBytes }`; `chunkBytes` is 8388608 (8 MiB). 400 when `size` is missing, not a positive whole number, or `sha256` is not 64 lowercase hex characters. 413 when `size` is above `PINGU_MAX_UPLOAD_BYTES` (default 4 GiB). 507 `{ error }` when free disk on the state volume, less what other open uploads still owe, would fall under `PINGU_MIN_FREE_DISK_BYTES` (default 5 GiB) after the upload.
2. `PUT /api/uploads/:id` with `Upload-Offset: <n>` and `Content-Type: application/octet-stream`; the body is the raw bytes (no JSON, no base64), at most `chunkBytes`. It is streamed to disk and appended at `n`. Answers `200 { id, size, received }`. When `n` is not the current `received`, `409 { id, size, received, error }` and nothing is written; the client resumes from `received`. 400 for a chunk that would pass `size`, an empty chunk, or a missing or malformed `Upload-Offset`. 413 for a chunk over `chunkBytes` (the connection is closed after the answer). 404 for an unknown, used or expired id. A chunk that breaks off half way is dropped: `received` only moves once the whole chunk is on disk. A chunk body that sends no bytes for 30 seconds is cut (the connection is closed, `408` if it can still be answered) and the upload can be resumed at the same `received`. `409 { error: "another chunk is being written" }` only while another PUT, or a send using the upload, is still working on it.
3. `GET /api/uploads/:id` answers `{ id, name, mime, size, received }`, for resuming after a dropped connection. 404 once the upload is used or expired.
4. `DELETE /api/uploads/:id` answers `{ ok: true }` (the app cancelling a send). `409 { error: "upload is in use" }` while a chunk is being written or a message using the upload is being prepared; retry afterwards. The stale-upload sweep skips such uploads too.

**Using an upload in a message.** Anywhere `attachments` is accepted (`POST /api/threads`, `POST /api/threads/:id/messages`, and a bot's `POST /api/runs`), an item may be `{ uploadId, name?, mime?, video? }` instead of `{ name, mime, dataBase64 }`; `name` and `mime` default to the upload's.

- The upload must be complete (`received == size`), else `409 { error: "upload incomplete", uploadId, received, size }`, and the upload stays usable.
- If `sha256` was given when the upload was created, the server checks the finished file at this point (streaming, never in memory). A mismatch is `422` and the upload is deleted.
- The file is moved (renamed, not copied) into `state/attachments/<threadId>/` like any attachment and the upload id is spent: later use of it is `404`. Every refusal is decided before the first file moves, so a refused send leaves its uploads in place; if a later step fails after files moved, they are moved back.
- `video` (optional, from the app): `{ original: true|false, durationSec?, width?, height? }`. `original: true` means the bytes are exactly the file the owner picked; `false` means the app compressed it. Without the flag the server records `original: true`. The app's `durationSec`, `width` and `height` are used only when `ffprobe` fails.

**Video attachments.** For every stored attachment whose mime starts with `video/` (uploaded or `dataBase64`) the server runs `ffprobe` (15 s limit) and makes a poster frame with `ffmpeg` (30 s limit; JPEG, 640 px on the long side, the frame at 1 s, or the first frame of a clip of 1 s or less), before the message is saved, so a message with a video appears once that is done. Messages for the same thread are stored in the order they arrived: a message sent while an earlier one with attachments is still being prepared waits behind it (plain text with nothing pending is stored at once). If the thread is deleted meanwhile, the answer is `404` and the stored files are removed. A probe or poster failure never fails the send; those fields are just missing. `PINGU_FFPROBE` and `PINGU_FFMPEG` name the binaries (default `ffprobe` and `ffmpeg` on the server's PATH).

A stored attachment in `meta.attachments[i]` now carries:

```json
{ "name": "IMG_0420.MOV", "mime": "video/quicktime", "path": "/…/state/attachments/<threadId>/<file>",
  "url": "/api/attachments/<threadId>/<file>", "size": 312456789, "sha256": "…",
  "video": { "original": true, "durationSec": 151.4, "width": 1920, "height": 1080, "codec": "hevc",
             "posterUrl": "/api/attachments/<threadId>/<file>-poster.jpg" } }
```

- **`size`**: bytes, set on every stored attachment from 2.1.0.
- **`sha256`**: set when the server knows it (always for uploads).
- **`video`**: only on video attachments. `original` is always there; `durationSec`, `width` and `height` (the displayed size, after rotation), `codec` and `posterUrl` are there when the probe or poster worked.

The poster is the file `<stored file>-poster.jpg` next to the video, served by `GET /api/attachments/:threadId/:file` as `image/jpeg` for as long as the video attachment's message exists. `Range` works on both, so AVPlayer can stream `url` directly.

**What the bot sees.** A video line in the prompt's Attachments list reads, with sizes in MB (MiB, rounded; one decimal under 10 MB, KB under 1 MB):

```
- /…/state/attachments/<threadId>/<file> (video/quicktime, 298 MB, 2:31, 1920×1080, original file as sent)
- /…/state/attachments/<threadId>/<file> (video/mp4, 21 MB, 2:31, 1280×720, compressed copy for watching and transcribing)
```

followed once by `Videos: use ffmpeg/ffprobe to look at frames or pull the audio; the poster is <path>-poster.jpg.` (with several videos, `the posters are` and each path). Facts the server does not have are left out of the parentheses. Other attachments keep the one-line form.

## Bot profile (rename, emoji, avatar)

`PATCH /api/bots/:id` with a JSON body of any of `name`, `emoji`, `avatar` (at least one, else 400).
Everything is validated before anything is written; a 400 or 413 changes nothing. With `avatar` plus `name`/`emoji`, the avatar temp file is written first, then `bots.json`, then the avatar is renamed into place, so a failing avatar write leaves `bots.json` unchanged. Returns 200 with
the public `Bot`, and every connected app gets `event: bot.updated` with the same object.

| Field | Rules |
|---|---|
| `name` | string, trimmed, 1 to 40 characters, at least one visible character, no control characters, newlines or invisible format characters (zero-width, bidi overrides), except the zero-width joiner used inside emoji |
| `emoji` | `null` or `""` removes it (the default 🐧 shows again). Otherwise exactly one RGI emoji (`/^\p{RGI_Emoji}$/v`: flags, keycaps and ZWJ sequences are fine; "©", a lone regional indicator and plain digits are not), at most 32 UTF-8 bytes |
| `avatar` | `null` removes it. Otherwise `{ "data": "<base64>", "mime": "image/png" \| "image/jpeg" }`. Decoded size at most 1 MB (413 if larger). The magic bytes must be PNG or JPEG and agree with `mime`. Width and height (read from the PNG IHDR or the JPEG start-of-frame marker) must each be 16 to 1024 px. The server only validates; apps should resize (about 512 px) before upload |

Errors: unknown bot id (or one starting with `_`) is 404 `{ error }`. Same auth as every other `/api` route.

`GET /api/bots/:id/avatar` returns the image with `content-type: image/png` or `image/jpeg` and
`etag: "<avatarVersion>"`. When `?v=` equals the current `avatarVersion` the response carries
`cache-control: private, max-age=31536000, immutable` (apps should always request
`/api/bots/:id/avatar?v=<avatarVersion>`); otherwise `private, no-cache`. A matching `If-None-Match`
gets 304. Unknown bot or no avatar is a 404 JSON error. `avatarVersion` is the first 12 hex characters
of the stored file's sha1, so it changes whenever the image does.

Where it is stored: name and emoji are written to `bots.json` in the pingu checkout (atomically: the file
is re-read, only that bot's `name` or `emoji` key changes, written to a temp file in the same folder,
fsynced and renamed; saves are serialised). **A rename therefore leaves `bots.json` modified in the git
checkout until someone commits it.** Avatars are not in `bots.json`: they are files at
`state/avatars/<id>.png` or `.jpg` (state is not in git). Push titles and "Report from ..." lines read
the name from `bots.json` when they are written, so they follow a rename straight away; titles and
reports already delivered keep the old name.

## Dead and expiring Claude logins (server 1.27.0; setup-token seats 1.28.0)

A Claude CLI login's refresh token has a fixed life of about 28 days from the interactive login
(`.claudeAiOauth.refreshTokenExpiresAt` in the config dir's `.credentials.json`, epoch ms). Refreshing
never moves it. When it passes, every call from that account fails with "OAuth session expired and
could not be refreshed". Only a human can sign in again (the OAuth consent needs a browser).

**Bench.** A run, title or compaction call that fails like that benches the account in
`state/accounts.json` as `{ "login": true, "since": <first failure>, "coolingUntil": <+24 h> }` and the run
rotates to the next account. `since` is kept across repeats; the 24 h `coolingUntil` is only a fallback.
A usage-limit entry is never touched by any of this. A run the owner did not start that finds no usable
account fails quietly (status `failed`, no `needsYou`, no push).

**One alert thread per outage.** The first dead (or soon-to-expire) login creates a model-free thread: bot
`PINGU_LEAD_BOT` (default `chief-of-staff`), source `heartbeat`, title `🚨 CLAUDE LOGIN EXPIRED: <names>` (`EXPIRING` while only
warnings are open), with an alert note holding the fix command
(`ssh -t <ssh-host> 'CLAUDE_CONFIG_DIR=<config dir> claude /login'`, where `<ssh-host>` is `PINGU_SSH_HOST`,
default `PINGU_HOST_NAME` in lower case, `pingu-box`) in its own code block and
"Or tap Re-sign-in on the banner in the Pingu app." Each further account adds one note; "every account
is benched" is said once. When the logins work again a quiet "Fixed" note (no push) goes in the same
thread, and the last one closes the outage (`needsYou` cleared). The next outage opens a new thread.
State: `state/login-alerts.json` (thread id, accounts alerted, `expiring: { name: { expiresAt, sent } }`).

**Expiry watch.** At start and hourly (`unref`'d timer, no model) the server reads one number per enabled pool
account, `refreshTokenExpiresAt`, and discards the rest of the file at once; nothing else from the
credentials is read, logged, stored or returned (missing or unreadable means unknown). An enabled account that
is not dead and expires within `PINGU_LOGIN_WARN_DAYS` (default 5, minimum 2) days is "expiring". One warning
note goes out when it crosses that point and one at 2 days left (time of expiry in `PINGU_TZ`/`PINGU_CITY`, the fix command,
"or tap Re-sign-in in the Pingu app"), once per account and expiry, so a restart repeats nothing. A renewed
login (expiry moved past the window) closes the warning with a quiet Fixed note. The server never writes
the credentials.

**Probe.** `POST /api/accounts/probe` (local only, body `{ account? }`) runs `claude -p "say ok" --model
haiku` (stdin from `/dev/null`) for each login-benched account. A pass clears only the login bench and posts
the Fixed note; a fail extends the bench by 24 h. Returns `{ results: [{ name, ok, detail }] }`; 404 for an
unknown account. `claude auth status` is not used: it reports "logged in" for a dead login. The heartbeat calls
the probe whenever `state/accounts.json` holds a `login: true` entry. The hourly expiry check also probes a
benched account whose expiry moved into the future (the probe still decides).

**Login objects.**

```jsonc
{ "account": "seat2", "email": "alex@example.com",
  "kind": "dead" | "expiring",
  "since": ISO | null,           // dead: first failure; null for expiring
  "expiresAt": ISO | null,       // the login's refresh-token expiry; for a token seat, CREATED + PINGU_TOKEN_DAYS; null when unknown
  "method": "login" | "token",   // server 1.28.0: "token" when the seat uses a setup-token (see Setup-token seats)
  "alertThreadId": "thr_…" | null,
  "flow": null | { "state": "starting" | "waiting-code" | "verifying" | "failed",
                   "url": string | null, "error": string | null, "startedAt": ISO, "expiresAt": ISO } }
```

Dead logins come first, then expiring ones, soonest first. A fixed or renewed account drops out of the list.

| Method | Path | Body | Returns |
|---|---|---|---|
| GET | `/api/accounts/logins` | | `{ logins: [Login] }` |
| POST | `/api/accounts/:name/login` | | `Login` with `flow.state` `waiting-code` and `url` (waits up to 30 s for the link, else the flow is `failed`). 400 unknown account, 409 when the account is neither dead nor expiring, and 409 `{ error: "This seat uses a setup-token; run the fix command" }` for a token seat (`method: "token"`; the app should show the fix command instead of Re-sign-in, a later app tweak). A second start returns the running flow. |
| POST | `/api/accounts/:name/login/code` | `{ code }` (1 to 500 chars, trimmed) | `Login` after the CLI exits and a probe passes: `{ account, fixed: true }` or `flow.state` `failed` with `error`. For an expiring account the sign-in only counts once its expiry has moved out of the warning window. 409 when no flow waits for a code. |
| DELETE | `/api/accounts/:name/login` | | `{ ok: true }`: kills the process and forgets the flow. |

The flow runs `claude auth login --email <email>` under `script(1)` with `CLAUDE_CONFIG_DIR` set to the account,
reads the authorize URL from the CLI's OSC 8 link, and writes the pasted code to its stdin. One flow per
account, killed after 10 minutes ("Timed out"), on cancel and on shutdown. The server never logs the URL,
the code or the CLI's output; it logs only `login <account>: started|waiting-code|verifying|failed|fixed|cancelled`.
Settings in `pingu.env`: `PINGU_LOGIN_WARN_DAYS` (5).

### Setup-token seats (server 1.28.0)

Opt-in per seat. A `claude setup-token` token (scope `user:inference`, valid 1 year) replaces the ~28-day interactive
login for that seat's runs. Nothing changes for a seat until its token file exists.

- **Token file.** `<PINGU_TOKEN_DIR>/<name>.env` (default `~/.config/pingu/claude-tokens`), written by hand (docs/ACCOUNTS.md):
  a comment line, `CREATED=<UTC ISO, seconds>` and `CLAUDE_CODE_OAUTH_TOKEN=<token>`. The token's expiry is not stored on
  disk by the CLI, so `CREATED` is ours. `tokenFor(account, config)` (`accounts.mjs`) reads the file fresh on every call and
  returns `{ token, createdAt }` or `null`. It returns `null` (one log line per cause, never the content) for a missing file, a
  file with any group or other permission bit, a file over 4096 bytes, a bad token or a bad `CREATED`. Account names are
  validated, so a name cannot point outside the folder.
- **Delivery.** The token never goes into the environment. `startClaude({ oauthToken })` (`claude.mjs`) sets
  `CLAUDE_CODE_OAUTH_TOKEN_FILE_DESCRIPTOR=3` and gives the child a fourth stdio entry (Node's `'pipe'`, a socketpair on
  Linux) which gets `<token>\n` and is ended. Claude 2.1.299 reads a socket descriptor up to the newline, closes it and
  deletes the variable, so the bot's Bash tool and other children inherit neither (`CLAUDE_CODE_OAUTH_TOKEN` as an
  environment variable would reach them: its subprocess scrub is opt-in, `CLAUDE_CODE_SUBPROCESS_ENV_SCRUB=1`, and needs
  bubblewrap, which not every host has). It is used at the run, compaction, title and probe spawns, and `CLAUDE_CODE_OAUTH_TOKEN`
  and `..._FILE_DESCRIPTOR` from the server's own environment are stripped as before. stderr kept from a run has
  `sk-ant-oat…` replaced by `<token>`. The in-app `claude auth login` flow is untouched.
- **Bench.** A rejected token (401, "OAuth access token is invalid") is an auth failure like a dead login: the seat is benched,
  the run rotates, one alert thread opens. The probe passes the token too, so a new token clears the bench at once.
- **Expiry.** `CREATED + PINGU_TOKEN_DAYS` (365). The login's own `refreshTokenExpiresAt` is not read for a token seat.
  Warnings go through the same alert machinery at `PINGU_TOKEN_WARN_DAYS` (default `30,14,3`) days before: one thread per
  outage, a push only when a new threshold is crossed (state `expiring.<name>: { expiresAt, method, sent }` in
  `state/login-alerts.json`), and a quiet Fixed note ("has a new setup-token") when the file is rewritten with a later date.
  Alert text: "Claude setup-token expiring: …", with the fix command `ssh -t <ssh-host> 'CLAUDE_CONFIG_DIR=$(mktemp -d) claude setup-token'`,
  a line saying where to save the token, and no Re-sign-in hint.
- **Settings in `pingu.env`:** `PINGU_TOKEN_DIR`, `PINGU_TOKEN_DAYS` (365), `PINGU_TOKEN_WARN_DAYS` (`30,14,3`). A file that is not a regular file (a FIFO is opened non-blocking and ignored) or is group/world readable is ignored, with one log line.
- **Side effects.** A token seat's claude.ai connectors are disabled (the bots use none). `claude auth status` on a seat
  run without the token reports the seat's own login; the server never calls it. Nothing else in the server reads `.credentials.json` or `auth status`:
  usage and the plan gauge come from run events and transcripts.

## Events (`GET /api/events`, `text/event-stream`)

```
event: thread.updated     data: Thread
event: thread.deleted     data: { id }
event: message.created    data: Message            (user message, activity, error, or a new empty assistant message)
event: message.delta      data: { threadId, messageId, text }   (append text to that assistant message)
event: message.updated    data: Message            (a message's meta changed: a voice note went from transcribing to done or failed, a question card changed state, or its reactions changed; apps replace the message by id)
event: message.completed  data: Message            (final text of an assistant message)
event: message.deleted    data: { threadId, id }   (drop that message; sent when an assistant message turns out to be a bare NO_REPLY)
event: artifact.updated   data: { artifact }       (a new version by any writer, a title, bot, archived or side-chat change, or a create; from server 2.4.0 also a board change and a share link made or revoked; apps replace the artifact by id and, for the open one, reload its content; see Artifacts)
event: artifact.deleted   data: { id }
event: bot.updated        data: Bot                (after a successful PATCH /api/bots/:id; apps replace the bot by id)
event: accounts.logins    data: { logins: [Login] }   (the dead and expiring Claude logins changed; also sent when a client connects; see Dead and expiring Claude logins)
event: ping               data: {}                 (every 20 s)
event: server.status      data: { draining, since, until }   (drain mode for a deploy started, extended or ended; since/until ISO or null; also sent once when a client connects)
```

Apps keep one event stream open, reconnect with backoff, and refetch the open thread after
reconnecting.

## Routines

`schedules.json` in the data directory is the one list of what runs on a schedule. `scripts/install-timers.sh`
writes a systemd user timer `pingu-<id>.timer` for each entry; the apps show them read-only. A timer still installed under the older `crew-<id>` name is found too, so a move between the two names shows no gap.

```jsonc
// Routine
{ "id": "brief", "name": "Morning brief", "bot": "chief-of-staff",
  "description": "One line: what it does",
  "kind": "prompt" | "script",     // prompt: sends `prompt` to the bot; script: model-free, may start a thread itself
  "follows": "roles/brief.md",     // role file (prompt) or script path (script)
  "scriptPath": "/abs/path" | null, // script routines: where "follows" resolves, the data directory first, then the engine; null for prompts and when no file exists
  "prompt": "Write the morning brief…" | null,
  "schedule": "Mon–Fri at 07:30",  // label for the apps, in timeZone
  "onCalendar": "Mon..Fri 07:30",  // the systemd OnCalendar, without the zone
  "timeZone": "Europe/Lisbon" | null,  // PINGU_TZ from pingu.env (UTC when unset); null when the schedule is the same in every zone (hourly)
  "active": true,                  // timer installed and running
  "nextRun": "ISO" | null, "lastRun": "ISO" | null,   // from systemctl --user show (NextElapseUSecRealtime, LastTriggerUSec)
  "lastThreadId": "thr_…" | null,  // last thread the routine started (state/routines/<id>.json); null once that thread is deleted
  "lastThreadAt": "ISO" | null,    // when it started that thread, kept after the thread is deleted (NO_REPLY)
  "unread": 0 }                    // server 1.30.0: In-Routines threads of this routine that are unread and not archived (see Routine threads)
```

`lastRun` is when the timer last fired; a script routine like the heartbeat fires every hour but only
starts a thread when it finds something, so `lastThreadAt` can be older.

## Routine threads (server 1.30.0)

A thread a routine started sits **In Routines** instead of in the Chief of Staff's list (or a lead's). It is **promoted** when it
needs the owner, and a promoted thread is titled by what its report is about ("Priya: bakery delivery quote"), not "Heartbeat 09:03". That also holds when a flag from the app (`PATCH needsYou: true`, a snooze running out) promotes it. A promoted
routine thread whose report starts with `FAILED:` is titled "<routine title> failed" (e.g. "Heartbeat 09:03 failed"), without a title call.
A report whose parent was a deleted routine thread starts its new thread In Routines too (promoted by a flag as usual).
Threads from before 1.30.0, and every thread the owner or a bot starts without a routine, have `routine: null` and behave as before.

**Terms.** A *routine thread* has `routine` set to a non-`_` key of `schedules.json`. It is *In Routines* while `routine != null`
and `promoted == false`: apps show it only under Routines, in that routine's recent runs, and leave it out of every bot's thread
list. *Promoted* (`promoted == true`): a normal thread in its bot's list that is still one of its routine's runs. A promoted thread
never goes back to Routines. Thread fields: `routine`, `promoted`, `promotedAt` (see Objects); SQLite columns `routine TEXT`,
`promoted INTEGER NOT NULL DEFAULT 0`, `promotedAt TEXT`, added by a migration that leaves existing rows with `routine` null.

**Creating one (`POST /api/runs`, new threads only).** The body takes `routine` (a string).
- It is used only for source `heartbeat` or `schedule`, never with `threadId` (a follow-up keeps what the thread has) and never for
  `ephemeral` runs. `POST /api/threads` (the apps) ignores it. A value that is not a string is a 400.
- An id that is not a key of `schedules.json` (or starts with `_`) is **ignored**: the thread is placed as before and the server
  logs `pingu: routine "<id>" ignored: not a key of schedules.json`.
- **Inherited**: a new `heartbeat` or `schedule` thread whose `parentThreadId` names a routine thread takes that thread's `routine`
  and `promoted` (the Sonnet to Opus handover: `pingu-send <same bot> --model claude-opus-5-5 --source heartbeat`). A known `routine` in the
  body wins over the parent's. A child thread (source `bot:<id>`) is not tagged.
- **Promoted at creation** (`promoted: true`, `promotedAt` = `createdAt`): the routine's `schedules.json` entry has `"deliver": "list"`
  (Morning brief), or the thread is an alarm by title (`ALARM_TITLE`, for example "🚨 CUSTOMERS BROKEN: sign-up").
  Such a thread is titled like any other (the given title, else the first line of the prompt).
- A thread created In Routines has `titleSource` `routine` (not in the Thread object) and the title you gave, else
  "<routine name> HH:MM" in `PINGU_TZ` (from `pingu.env`; "Heartbeat 09:03"). Server-made login alerts are never tagged.

**Promotion.** One idempotent server function (`store.promoteThread`): sets `promoted` and `promotedAt` on a routine thread that is not
promoted yet, logs `pingu: routine: promoted <threadId> (<flag|steve|bot>)`, and the thread goes out as `thread.updated`. It changes
nothing for a thread with no routine or one already promoted. Push and Inbox behaviour are exactly as before: a promotion alone
does not flag or push. Three triggers:
1. **flag** (`store.updateThread` with `needsYou: true`, so every way of flagging is covered): NEEDS_OWNER, a question card, `FAILED:`,
   an alarm turn, a failed or interrupted run, a note with `alert: true`, `PATCH needsYou`.
2. **steve**: a message with source `steve` goes into it (the apps' send, `POST /api/runs` with source `steve` and `threadId`,
   an answer to a question card). A script's or bot's message does not promote.
3. **bot**: `POST /api/threads/:id/promote` with an optional `{ "title": "..." }`. It returns `200 { thread }`, also for a thread with no
   routine or one already promoted (unchanged; the title is ignored for a thread with no routine). A given title (a non-blank string,
   else 400) is set with `titleSource` `explicit`, also on an already-promoted routine thread, unless the owner renamed it. Same
   auth as the other thread routes; `bin/pingu-promote` calls it. A plain reply promotes nothing, and **NO_REPLY still deletes the thread**.

**Title on promotion** (only while the thread's `titleSource` is still `routine`; a rename by the owner always wins).
- A title given to `/promote`: set.
- Otherwise it is made from the bot's report. When the promotion happens during a run, after that run ends, from its final reply;
  when no run is active (a `/promote` call, the owner writing in), at once from the newest assistant text. The first meaningful line (60
  characters at most, the same rule as the first-message fallback) is set straight away, and when title generation is on, a Haiku call
  (`Titler.startReport`: 2 to 6 words, sentence case, British English, leading with the person, customer or product, for example
  "Priya: bakery delivery quote", "Northwind sign-in errors") replaces it with `titleSource` `generated`. If the call is skipped
  or fails, the first line stays. The routine name and time are never the title of a promoted thread.

**Listing.**
- `GET /api/threads?routine=<id>`: that routine's threads, promoted or not, newest first, with the usual `limit` and `archived`.
  `routine=any`: every routine thread. Without `routine` the list is as before (it still includes routine threads, so apps
  filter In-Routines ones with `routine != null && !promoted`).
- `GET /api/routines`: each routine has `unread`, the number of In-Routines, unread, non-archived threads of that routine.
  `lastThreadId` and `lastThreadAt` keep their meaning.
- `GET /api/watch`: `cos` and the unread `threads` list leave out In-Routines threads (promoted ones appear as any thread).

**Run preamble.** A run on an In-Routines thread gets one extra paragraph: the thread sits in the owner's Routines view, not the owner's list for that bot; NEEDS_OWNER or question cards move it to that list and the Inbox; to put it in that list without asking anything (worth knowing,
not urgent) run `bin/pingu-promote --title "<what it is about>"`; otherwise it stays in Routines (NO_REPLY still deletes it).

**Scripts.**
- `bin/pingu-promote [--thread <id>] [--title <what it is about>]`: the thread defaults to `$PINGU_THREAD_ID` (exit 2 without
  either); prints the thread's title. Exit codes: 0 ok, 1 failed, 2 bad usage, 4 no such thread. Honours `PINGU_URL`.
- `bin/pingu-send --routine <id>`: sends `routine`. Outside a bot run (`$PINGU_BOT` unset) and without `--thread`, it
  defaults to `$PINGU_ROUTINE`, which `scripts/heartbeat.sh`, `scripts/host-watch.sh` and any routine script you add export, so the threads they and their helpers start are tagged.
  `scripts/run-scheduled.sh` passes `--routine "$id"` for prompt routines.
- `schedules.json`: `"deliver": "list"` on a routine makes its threads start promoted (set on `brief`).

## Question cards (server 1.18.0)

A bot can ask the owner a multiple-choice question as a card under its reply instead of a table. Each question is its own fenced block in the reply: the info string is `question` and the body is one JSON object. A reply can hold any number of blocks among normal prose.

````
```question
{"id": "Q12", "title": "Move the print run to Friday?", "context": "The printer needs an answer by midday.", "due": "2031-06-05T17:00:00+01:00", "business": "northwind",
 "options": [
  {"text": "Yes, move the print run to Friday", "recommended": true, "reason": "The proofs are signed off."},
  {"text": "No, keep the Monday slot"}
 ]}
```
````

- **Fields:** `id` (required, `^Q\??\d{1,5}$`: `Q<n>`, or `Q?<n>` for a lead's provisional id), `title` (required, plain sentence), `context` (optional), `due` (optional), `business` (optional) and `options` (required, 2 to 6 entries, each `{ text, recommended?, reason? }`; a bare string counts as `{ text }`).
- **Lenient:** extra keys are ignored. Over-long fields are cut rather than rejected: `title` at 300 characters, `context` 600, option `text` 200, `reason` 200. More than 6 options keeps the first 6; options with no text are dropped before counting. At most one option is recommended (the first one marked wins), and `reason` is kept only on it. `due` is kept as written when it is an ISO 8601 datetime with an offset or `Z` (`2031-06-05T17:00:00+01:00`) or a date only (`2031-06-06`); otherwise it is dropped and the question is kept. `business` is a free string (trimmed, at most 60 characters); the apps show a label for any id listed in `businesses.json` by name and anything else as written.
- **Invalid blocks** (bad JSON, a bad or missing `id`, no `title`, fewer than 2 usable options, a fence that never closes) stay in the text unchanged, so they read as a code block, and the server logs `pingu: question block skipped: <why>`. Only fences whose info string is `question` count, and a block quoted inside another code fence is left alone. Backtick and tilde fences both work.

**What is stored.** When a run finishes (`finish()`), the final reply is parsed. With at least one valid block:

- `message.text` is the reply with each valid block replaced by its **fallback markdown**; old apps, `thread.preview`, push notifications and child-to-parent reports all read it:
  ```
  **Q12 · Move the print run to Friday?**
  Due Thu 5 Jun 17:00 · Northwind Bakery
  The printer needs an answer by midday.
  - **Yes, move the print run to Friday** (recommended: The proofs are signed off.)
  - No, keep the Monday slot
  ```
  The due/business line is left out when neither is set. Times use `PINGU_TZ` (`UTC` when unset); the business label comes from `businesses.json` in the data directory (`{"<id>": "<label>"}`, read on each card; a missing file or an unlisted id shows the id as written); a date-only due reads `Due Fri 6 Jun`. The recommended option reads `(recommended)` when it has no reason.
- **Held turns (server 2.3.0):** a turn held while the run waits for background helpers, or for unread input, gets the same treatment when it is held (`meta.questions`, `meta.body`, a `message.updated` event), not only the run's last reply. Card ids are registered once, so `openQuestions` counts a held card once after the run settles.
- `message.meta.body` is the reply with the valid blocks removed (invalid ones stay, in place), runs of 3 or more blank lines collapsed to 2, trimmed; it can be `""`. A trailing `NEEDS_OWNER` line is stripped from `text` and `body` as usual.
- `message.meta.questions` is an array in block order:
  ```jsonc
  { "id": "Q12", "title": "…", "context": "…" | null, "due": "<ISO as written>" | null, "business": "northwind" | null,
    "options": [{ "index": 0, "text": "…", "recommended": true, "reason": "…" }, { "index": 1, "text": "…", "recommended": false, "reason": null }],
    "state": "open" | "answered" | "snoozed" | "closed",
    "answer": null | "<the text the owner chose or typed>", "answeredAt": null | "ISO", "snoozeUntil": null | "ISO",
    "closedAt": null | "ISO" }              // server 1.33.0: set only while state is "closed"
  ```
  `index` is 0-based, in the order the bot wrote the options, and never changes.
- A reply with at least one valid question flags the thread like the old question table: `meta.flaggedBy: "questions"` and `needsYou`, under the usual rules (child and ephemeral threads never flag the owner).
- Streaming is unchanged: `message.delta` carries the raw text, fences included. `message.completed` carries the final `text`, `meta.questions` and `meta.body`.

**State** belongs to the question, not the message: it is kept per `(thread, id)` and overlaid on every message the API serves (`GET /api/threads/:id`, `message.completed`, `message.updated`). If the same id appears in several messages of a thread (asked again), every card with that id shares one state and the apps treat the newest card as the live one. A new card for an id that was answered, closed or snoozed makes it `open` again (the older cards get `message.updated`). A snooze whose time has passed reads as `open` with `snoozeUntil: null`.

**`POST /api/threads/:id/questions/:qid/answer`** is the one call that answers a question (Mac, iPhone and, through the phone, the watch). Body: any of `option` (an index), `text` (a string) and `attachments` (exactly as in `POST /api/threads/:id/messages`, but one voice note only), with at least one of: an `option`, a non-blank `text`, a voice note. Since server 1.20.0 they can be combined, so the owner can tap an option and add their own words or a voice note ("words first, then tap").

| body | stored user message `text` | card `answer` |
|---|---|---|
| `{ option }` | `Q12: <option text>` | `<option text>` |
| `{ option, text }` | `Q12: <option text> — <text>` | `<option text> — <text>` |
| `{ text }` | `Q12: <text>` | `<text>` |
| `{ option, attachments: [voice] }` | `Q12: <option text>` + the voice note | `<option text> + voice note` |
| `{ attachments: [voice] }` | `Q12: (voice note)` + the voice note | `Voice note` |
| `{ option, text, attachments }` | `Q12: <option text> — <text>` + the voice note | `<option text> — <text> + voice note` |
| `{ text, attachments }` | `Q12: <text>` + the voice note | `<text> + voice note` |

- `text` is trimmed. A blank `text` next to an option (or a voice note) counts as no text. The dash is a space, an em dash (U+2014) and a space.
- Bots read `Q12: <option> — <words>` as the option plus the owner's instructions for that answer; where they conflict, the owner's words win.
- The voice note goes through the same path as a voice note in a normal message (`addUserMessage`): it is saved, transcribed, held (`pending = 5`, so nothing after it runs first) and reaches the bot as `[Voice note, m:ss] <transcript>` after the text. The card is answered as soon as the call returns, not when the transcript is in. Only a voice attachment (one with a `voice` field) is accepted, and only one; the body size limit is the one every route has (40 MB).
- 404: unknown thread, or no card with that id in the thread. 409: already answered. 400: nothing usable (no `option`, a blank or missing `text`, no attachment), `text` that is not a string, an `option` that is not a whole number inside the options, `attachments` that is not an array of one voice note (a non-voice file or a second note is refused), or an attachment without `dataBase64`. Nothing is stored on a 400.
- The reply is stored through the normal path for the owner's messages (`source: "steve"`, `meta.answers: "<qid>"`), so a live run gets it live and an idle thread queues a run, like any reply. The call queues the run itself.
- Every card with that id in the thread becomes `answered` (`answer`, `answeredAt` set, `snoozeUntil` cleared; a closed card too), with `message.updated` carrying the full message for each changed message, and `thread.updated` for the new open count. Returns `201` and the user `Message`.
- An id repeated within one reply: the first block is the card; the later one stays in the text as written (logged as skipped).

**`POST /api/threads/:id/questions/:qid/snooze`** with `{ "until": "<ISO 8601 with an offset or Z>" }`, or `{ "until": null }` to bring the question back.

- It sets `snoozed` and `snoozeUntil` (stored as UTC), or `open` for `null`, sends `message.updated` for the changed messages, applies the needsYou rule below, sends `thread.updated` and returns `{ thread }`.
- 404: as above. 409: already answered. 400: `until` missing, not an ISO time with an offset, in the past, or more than 60 days ahead.
- On a `closed` card it works as on an open one: a time snoozes it, `null` reopens it (and `closedAt` goes back to `null`).

**`POST /api/threads/:id/questions/:qid/close`** (server 1.33.0) closes a question that is no longer relevant. Body `{}` (ignored). The owner's "Close" button, next to "Not now".

- Every card with that id in the thread becomes `closed`: `closedAt` is now, `snoozeUntil`, `answer` and `answeredAt` are `null`. It sends `message.updated` for each changed message, applies the needsYou rule below (`openQuestions === 0` clears `needsYou`), sends `thread.updated` and returns `200 { thread }`.
- It stores no message, starts no run, sends no push, and leaves `unread`, `updatedAt` and `preview` alone.
- 404: unknown thread, or no card with that id. 409: already answered. Closing a closed card again returns `200 { thread }` and changes nothing (`closedAt` stays).
- A closed question is not open: it never counts in `thread.openQuestions`, the Inbox, `GET /api/questions` (neither `open` nor `snoozed`, and not in the list) or `GET /api/watch` (`questions`, `openQuestions`, the threads' `questions`).
- It can be undone: `POST .../answer` on a closed card answers it as usual (not 409), a typed `Q12: …` line answers it, `snooze` with a time snoozes it and `{ until: null }` reopens it (and flags the thread as an un-snooze does), and a new card with the same id (asked again) opens it.
- **The bot is told at the start of its next turn in that thread**, through the same path as the owner's reactions (`reactionNote` in `runner.mjs`, ahead of the first prompt of a run, or ahead of the next message written live to a running process; combined with the reaction note when both are due). One line per question closed since the last turn was told:
  ```
  the owner closed Q12 ("<title, cut at 100 characters>") as no longer relevant. Don't ask it again or act on it.
  ```
  Each close is told once (`closedDeliveredAt` in the `questions` table); a reopen clears it, so closing again tells it again. Closing starts no run just to tell the bot.

**Typed answers.** When the owner sends a normal message (`POST /api/threads/:id/messages`, `source: "steve"`), each line that starts with a question id that is open, snoozed or closed in that thread marks that card `answered`, with the rest of the line as `answer`. The line form is `^\s*\**(Q\??\d+)\**\s*[:\-–—.]\s*(.+)` (case-insensitive `Q`). The first line for an id wins, and an id with no card in the thread is ignored. No extra message is stored; `message.updated` goes out for the changed cards.

**`thread.openQuestions`** (integer, on every `Thread`, 0 when none) counts the distinct ids in the thread whose state is `open`, or `snoozed` with `snoozeUntil` in the past (never `closed`, server 1.33.0). It is one indexed read per thread. **One rule decides whether a thread's cards count** (server 1.25.1, `thread-rules.mjs`): they count in every thread that is not a child (a child has a parent *and* a `bot:` source), not ephemeral and not archived; for any other thread the `openQuestions` badge is 0 (the question rows themselves are kept, so an archived thread shows its cards again when unarchived). A heartbeat or schedule thread with a parent (a run that handed itself over to another model) is not a child, so its cards count. Child threads never get cards: their reply keeps the fallback text only, and the parent asks the owner with real IDs. `GET /api/questions` and `GET /api/watch` use the same rule, so the badge and the Questions list can't disagree.

**needsYou and the Inbox** (flagging threads only: not child and not ephemeral):

- The owner's message clears `unread` as before. One that answers a card (a tap or a typed `Q12: …` line) leaves `needsYou` on while `openQuestions > 0`, so answering one of three questions keeps the thread in the Inbox; any other message ("yes go ahead", a voice note) clears it as before. A thread the owner dismissed (`PATCH needsYou: false`) is not flagged again by a message.
- A reply that finishes while the thread is still flagged and has open questions keeps `needsYou` on, so the bot's acknowledgement of one answer doesn't drop the thread out of the Inbox. A reply that flags (NEEDS_OWNER, `FAILED:`, a table or a new card) sets it as before.
- After a snooze or a close, `openQuestions === 0` clears `needsYou`. `{ "until": null }` that leaves a question open flags the thread again.
- When a snooze runs out, the server reopens the question, sets `needsYou: true` and sends `thread.updated` (and `message.updated` for the cards). It sends no push. One unref'd timer is armed for the earliest `snoozeUntil`, at startup and after every change.
- `PATCH needsYou` works as before: The owner can still dismiss a thread.

## Reactions (server 1.29.0)

The owner, and the bots, can react to a message with one emoji. A reaction is an acknowledgement, not a message: it never starts a run, never
pushes, and does not change the thread's `unread`, `needsYou`, `updatedAt` or `preview`.

**Rules.** Only `user` and `assistant` messages take reactions (an `activity` or `error` message is a 400). The emoji is checked like a
bot's profile emoji: one emoji, at most 32 bytes (a blank or missing one is a 400). A heart, tick or warning sign sent without its emoji variation
selector ("❤", "✔", "⚠") is stored in the emoji form ("❤️", "✔️", "⚠️"), and a star, coffee or bolt sent with a selector it doesn't take
("⭐️", "☕️", "⚡️") is stored without it ("⭐", "☕", "⚡"), so both spellings are one reaction and one pill. The owner may put up to 8 different emoji on one message
(a ninth is a 400); a bot has at most one per message, and a new reaction from the same bot replaces its earlier one. Deleting a message
or a thread deletes its reactions. Reactions live in their own table (`reactions`, one row per message, who and emoji) and are never part of `meta`.

**On the message.** Every message served (`GET /api/threads/:id`, and `message.created`, `message.updated` and `message.completed` events)
carries a top-level `reactions` array **only when it has any**: `[{ "emoji": "😬", "count": 1, "by": ["chief-of-staff"] }, ...]`. One entry
per emoji, ordered by the time that emoji was first used on the message; `by` lists who reacted (`"steve"` or a bot id) in the order they
reacted, and `count` is `by.length`. It is added when the message is read, one query per thread.

**Endpoint.** `POST /api/threads/:id/messages/:messageId/reactions` with `{ "emoji": "👍" }` adds the owner's reaction, `{ "emoji": "👍", "remove": true }`
removes it. It is idempotent: adding what is already there, or removing what is not, returns `200` with the message and sends no event.
A change returns `200 { "message": Message }` and sends `message.updated` with the full message. Errors: `404` for an unknown thread or a message that
is not in that thread, `400` for a bad emoji, a message of another role, a non-boolean `remove`, more than 8 of the owner's emoji, or an unknown `bot`.
Only local callers (localhost, not through Tailscale Serve) may add `"bot": "<bot id>"` to react as that bot; the apps get `403` if they send `bot`.

**`REACT:` in a final reply.** A line that is exactly `REACT: <emoji>` as the first or last non-empty line of the turn's final reply (the last line before
a trailing `NEEDS_OWNER` counts as last; surrounding whitespace and `**` bold are tolerated) is taken off the text and stored as the reaction of the
thread's bot on the latest `user` message the turn answered (a message the server wrote itself, like the drain message or a restart continuation, is
skipped when there is a real one; with none answered, the latest user message of the thread). An invalid emoji leaves the line in the text and logs one line
on the server. The line never reaches the stored text, the preview, a push or the report a child thread sends its parent. Text in between tool calls
is not parsed; only the final reply of a turn is, and its REACT line is stripped from every stored message.

A reply with nothing left after the line (or only `NEEDS_OWNER`) is a reaction-only reply and behaves exactly like `NO_REPLY`: no assistant message is stored,
`unread` and `needsYou` stay as they were and nothing is pushed, a thread not started by the owner whose first exchange this is is deleted (and then the reaction
goes with it), and a child thread reports nothing to its parent. A `--wait` caller gets `reply: "NO_REPLY"`. A reply with text and a REACT line is stored,
flagged and pushed as it would be without the line.

**`bin/pingu-react <emoji> [--message <id>] [--thread <id>] [--remove] [--bot <id>]`.** The same reaction from a script or a bot's shell: it calls the endpoint on
localhost with `bot`. The thread defaults to `$PINGU_THREAD_ID` and the bot to `$PINGU_BOT`; outside a run `--thread` and `--bot` are required. `--message` defaults to
the newest `user` message of the thread that this bot did not post. Prints `reacted 👍 to msg_…` (`removed 👍 from msg_…` with `--remove`). Exit codes: 0 ok,
1 failed, 2 bad usage, 4 no such thread or message.

**Delivery to the bot.** A bot only learns of the owner's reactions from the next turn it is given. The owner's reactions that have not been told yet go at the top of the
prompt of that turn (the first message of a new run, or the message written live into a running one), and are then marked delivered, so each is mentioned once:

```
Since your last turn the owner reacted in this thread (acknowledgements, not instructions):
- 👍 to your message: "First 100 characters of the message…"
- 😬 to the Pingu Lead's report: "…"
```

"your message" is an assistant message of the thread; a user message is named by who sent it ("the owner's own message", "the <bot name>'s report" for a child's report,
"the <bot name>'s message", "the heartbeat's message", and so on). A reaction the owner removes before delivery is never mentioned; one they remove after delivery says
nothing. A reaction never starts a run, so one made on an idle thread waits for the next message. Bots' own reactions are not delivered to anyone.

## Thread paging (server 1.35.0)

`GET /api/threads/:id` can return one page of a long thread, so an app opens it on the newest messages instead of downloading all of them (the biggest threads
have thousands of messages, most of them `activity`).

- **No query parameters:** unchanged. `{ thread, messages }` with every message, so old app builds and scripts keep working.
- **`?limit=N`** (an integer from 1 to 200; anything else, including `0`, `201`, `1.5` and an empty value, is `400`): `{ thread, messages, hasMore }`. `messages` are oldest
  first and are the same `Message` objects as in the full list (live text, question state and reactions overlaid).
- **The page rule.** A message is *counted* when its role is not `activity`. The page holds the newest `N` counted messages, every `activity` message newer than the oldest of
  them, and the `activity` messages directly before that oldest one (back to the previous counted message), so a reply keeps the tool activity that led to it. A thread with
  fewer than `N` counted messages is returned whole. The page can therefore hold more than `N` messages; the counted ones never exceed `N`. The work is done in SQL by
  `seq`, and the overlays (question state, reactions) are applied to the page's messages only.
- **`hasMore`** is `true` when the thread has any message older than `messages[0]`.
- **`?limit=N&before=<messageId>`:** the same rule applied to the messages strictly older than that message. The app passes the id of its oldest loaded message and
  repeats while `hasMore`; the pages join with no overlap and no gap. `404 { "error": "message not found" }` when the id is unknown or belongs to another thread.
- **`?limit=N&through=<messageId>`:** for jumping to a message that is not loaded (Inbox, a question card, a push). One contiguous block from the newest message back to the
  target, extended back by up to 5 more counted messages (with the same activity rule), and never shorter than the plain `?limit=N` page. Same `hasMore` and `404`.
  The target may be any message, including an `activity` one.
- `before` together with `through` is `400`; `before` or `through` without `limit` is `400`. Checked in this order: unknown thread (404), `limit` (400), the combination (400), the message id (404).
- The `thread` object is the same in every form. Events (SSE) are unchanged: an app ignores `message.updated`, `message.deleted` and reaction events for messages it has not loaded.
- A 404 on `before` or `through` means the cursor message is gone (deleted, e.g. a NO_REPLY drain turn cleaned up): refetch `?limit=N` and merge.
- `through` has no size cap: jumping to a very old message returns everything from there to the newest.

## Child threads (bots delegating to bots)

The owner hears from the Chief of Staff; leads report to whoever started them, like T3's `delegate_task`.

- Every run gets `PINGU_THREAD_ID` (its own thread) and `PINGU_BOT` (its bot id). `bin/pingu-send` run
  from inside a bot sends `parentThreadId = $PINGU_THREAD_ID` (override with `--parent ID`) and
  `source = bot:$PINGU_BOT` (override with `--source`). The parent is fixed when the thread is created;
  `/api/runs` with `threadId` keeps the existing one. An unknown `parentThreadId` is a 400.
- A thread is a **child** when it has a `parentThreadId` and its source is `bot:…`, whether or not the parent
  still exists. Child threads never set `unread` or `needsYou` and never push. They're listed under their bot as usual.
  `NEEDS_OWNER`, question tables and question blocks in a child reply are not acted on; they travel to the parent in the
  report (a block as its fallback text). The child's own message keeps only the fallback text (no `meta.questions`, so no cards in lead threads).
- When a child run ends with a reply or a failure, the server posts a **report** into the parent thread and
  queues a parent run, so the parent bot reacts:
  ```jsonc
  { "role": "user", "text": "Report from Acme Lead (Draft emails):\n\n<the child's reply, unchanged>",
    "meta": { "source": "bot:acme-lead", "from": "acme-lead", "childThreadId": "thr_…" } }
  ```
  Apps can show these differently from the owner's messages by checking `meta.childThreadId`.
- When several turns of a child were settled together (a turn's result held back while background tasks ran and
  input was unread, then answered with the next one), the report carries the earlier turns' reply text too, in
  order, then the latest reply. Empty and `NO_REPLY` replies are skipped and identical text appears once. The
  child's own stored messages are unchanged. The same holds when the run ends without a result (server 1.22.0):
  after a timeout, a server error or a process that exits mid-turn, the `FAILED:` report is followed by
  `Earlier in this run it replied:` and the held turns' replies, as for a failed turn.
- That joined text is `reportText` in the `wait: true` response of `POST /api/runs` (child runs only, when earlier turns
  were held; `reply` stays the last turn's text, and `reportText` starts with `reply` when the run failed).
  `bin/pingu-send --wait` prints `reportText` when it is there, else `reply`.
- No report for a `NO_REPLY` child (deleted when that was its only exchange) or a run the parent waited for
  with `--wait` (it already has the reply; a stopped one gets `{ok:false, stopped:true}`). Runs interrupted
  by a restart report `FAILED: Interrupted…`, unless they are continued automatically (see Restarts).
- **Stopping a child** (`POST /api/threads/:id/stop`, also when it was still queued) posts one report,
  `Report from <bot> (<title>):\n\nStopped by the owner before it finished.`, with the usual `meta`, and queues a
  parent run. It is urgent like a `FAILED:` report: a Chief of Staff parent is not batched. Nothing is
  reported if the child run had already answered everything (stopped while idle, so a second stop adds
  nothing) or if the parent waited with `--wait`. A server shutdown or deploy does not report a stop: the run
  is picked up again after the restart.
- **If the parent has been deleted** (for example a lead that replied `NO_REPLY` while its child was still
  working), the child stays a child: it never flags the owner or pushes, and its report (reply, failure or
  `FAILED: Interrupted…`) is not lost. A stop report is dropped instead (whoever stopped it already knows), and
  the child keeps its old `parentThreadId`. When a report is posted the server creates a new thread for the parent's
  bot, which is the child's `source` (`bot:<id>`; the Chief of Staff if that bot is no longer in the bots
  config). The new thread has `source = bot:<child bot>`, no parent, the bot's default model/effort, the title
  `Report from <child bot name> (<child title>)`, and `thread.updated` announces it. Its first message is the
  report, never held for batching, with a line after the header saying the original parent thread `<id>` was
  deleted so the report starts a new thread. The child's `parentThreadId` is repointed at the new thread
  (`thread.updated`), so later reports and the batching rules follow it. No thread is created until a report is
  actually posted. The new thread is an ordinary top-level thread: its bot's own reply follows the normal rules
  (inbox, push, `NO_REPLY` deletes it if that is its only exchange).
- Inbox and pushes therefore only come from threads that aren't children: those the owner started, schedules,
  the heartbeat, and bot threads with no parent.

### Batched reports (held until a run or the drain)

Reports to a Chief of Staff thread would otherwise start a parent run each. Instead the server holds routine ones and hands them over together.

- **Rule:** when the parent's bot is in `PINGU_BATCH_REPORT_BOTS` (comma separated bot ids, default `PINGU_LEAD_BOT`, itself `chief-of-staff` unless set) and the report is not urgent, the report message is stored in the parent as usual (`message.created`, `meta.childThreadId`) but is **held**: it queues no run, and `thread.updated` carries the new `pendingReports` count. Reports to any other bot's thread (leads reporting to leads) and urgent reports behave as described above: they queue a parent run straight away.
- **Not held when the owner is waiting** (the report is delivered at once and the log line says `(owner waiting)` or `(owner active)`): (1) the turn being reported answered a child message flagged `meta.steveWaiting: true`. A message from the parent bot to the child (the first one when the thread is created with a `parentThreadId`, or a follow-up through `POST /api/runs` with `threadId`) gets that flag when the parent's run is answering a message from the owner at that moment (`meta.source = "steve"`, including one delivered live into that run). Runs begun by the heartbeat, a schedule, a drain or a bot report do not flag unless the sender asks for it (server 1.36.0): `POST /api/runs` with `steveWaiting: true` (`bin/pingu-send --owner`, bot sources only; a boolean, 400 for anything else or for another source) forces the flag on the stored message, for a new thread or a follow-up, so a relay of the owner's ask from a run that is not answering the owner at that moment (the Chief of Staff on a heartbeat, say) is delivered at once and starts first in the queue. A message from the owner needs no flag. The report decision looks at every message the settled turn answered, so a routine follow-up ("tell me when it's done") written while the child still works can't clear an earlier flagged message. The thread-level `steveWaiting` on the child is true while any flagged message is unsettled (queued, written to the live process, or in the turn in progress) and false once its turn settles. (2) the owner wrote in the parent thread within the last `PINGU_OWNER_ACTIVE_HOURS` hours (default 3; 0 turns this off).
- **Urgent** means the child's raw reply, trimmed, starts with `FAILED:`, or contains `NEEDS_OWNER`, or contains a question-table row with a provisional ID (`| Q?1 |`), or contains a `question` fence, valid or not (any id; see Question cards). Children whose run a restart cut off and that are not continued automatically (see Restarts) report `FAILED: Interrupted…`, so they are urgent too.
- **What absorbs held reports:** any run that starts on the parent thread, whoever started it: a message from the owner, an urgent report, or the drain. At the start of that run the held reports are taken (in flight) and put at the top of the prompt, ahead of the run's own message:
  `Reports that arrived since your last run (N), held for batching:` followed by the N report texts separated by `---`. `pendingReports` drops to 0 (`thread.updated`). They count as delivered only when that run finishes; if it fails, is stopped or the server restarts mid-run, they are held again and `pendingReports` goes back up. The reports stay in the thread's history.
- **Drain:** `POST /api/drain` (the hourly heartbeat calls it, except in quiet hours or while the owner is away) goes through the threads that hold reports. A thread that already has a runnable message is skipped, since that run absorbs them. Every other one gets a user message with `meta = { source: "drain", reports: N }`, text `Drain: N report(s) arrived since the last run. Handle them together (roles/chief-of-staff.md step 5).` (the step is named only in the Chief of Staff's thread; another bot listed in `PINGU_BATCH_REPORT_BOTS` gets `Handle them together.`), and a run is queued (behind the current one if it is running). Nothing held means nothing started: `{ "threads": [] }`. `drain` is server-made; `POST /api/runs` does not accept it as a `source`. The drain message is a prompt, not conversation: it never becomes the thread's `preview` (it still touches `updatedAt`). When the turn that read it answers `NO_REPLY` (and no message from the owner was part of that turn), the drain message, the `activity` messages and any in-between `assistant` text that turn produced are deleted, each with `message.deleted` `{ threadId, id }`, and the preview goes back to the newest remaining user/assistant/error message that isn't a drain (`thread.updated` follows); held report messages (`bot:<id>`) stay. A restart's continuation of a drain run (`meta.source = "drain"`, `autoContinue`) lists the "Server restarted; continuing" lines and the continuation its own run began with (and that one's own list) in `meta.cleanupIds`, so a NO_REPLY in the continued turn removes that restart noise too. If a restart cuts off the drain turn itself, before the bot had stored any assistant text after the drain message, the drain message is listed as well, so a continued turn that answers NO_REPLY leaves no collapsed pill behind; once the bot had replied, the drain message stays. A drain turn with a real reply, and a failed or stopped turn, keep everything. The "Account X hit its usage limit; retrying on Y" lines written during the drain run are removed with the rest on NO_REPLY. Not cleaned up: activity from before a restart.
- **Stop** cancels the owner's queued messages but keeps held reports. A restart leaves them held (they are not re-queued); the next run or drain delivers them, which includes the automatic continuation of an interrupted run. Deleting the thread deletes them.
- `pendingReports` (integer) is on every `Thread`: `GET /api/threads`, `/api/inbox`, `/api/threads/:id` and `thread.updated`. It is 0 on threads that hold none. Held reports don't set `unread` or `needsYou`; the run that handles them does.

## Push notifications (APNs)

Apps register their APNs device token with `POST /api/devices` (on every launch is fine) and
remove it with `DELETE /api/devices/:token`. The response says whether the server can push yet
(`apnsConfigured`); apps keep their local banners until it's `true`, so the owner never gets both.
The server pushes to every registered device (except while a Mac is in use, see "Mac presence"):

```jsonc
// Alert: a run ended and left the thread needsYou
{ "aps": { "alert": { "title": "<bot name> needs you", "subtitle": "<thread title>", "body": "<first ~180 chars of the reply, markdown stripped>" },
           "sound": "default", "badge": <inbox count>, "thread-id": "<threadId>" },
  "threadId": "<threadId>" }
// headers: apns-topic = the device's bundleId, apns-collapse-id = threadId, apns-push-type = alert, apns-priority = 10

// Badge only: the inbox count changed for another reason (resolved, answered, archived or deleted on another device)
{ "aps": { "badge": <inbox count> } }
// headers: apns-push-type = alert, apns-priority = 5, apns-expiration = 0 (never stored, so it can't replace a waiting alert)
```

- Alerts go out only when a run ends (reply or failure) and leaves the thread `needsYou` (or a local script posts an `alert` note, see Notes), which is when the
  apps' local notifier fires. Also when a restart interrupts a run. A plain reply (unread, not needsYou) is FYI:
  no alert, and since the inbox count doesn't change, no badge either. Never for stopped runs, `NO_REPLY`
  replies (deleted threads or not) or archived threads. Changes the apps make themselves (PATCH) only
  send badge updates.
- Quiet replies: when the owner's own latest message in the thread is under 10 minutes old (`PINGU_QUIET_REPLY_MS`,
  default 600000), they are at the thread, so a run that leaves it `needsYou` sends every device a badge-only update instead
  of an alert (no sound, no banner). The thread stays `needsYou` and unread, and nothing is held for the iPhone.
  Always alerts, however recently they wrote: alarm threads, replies starting `FAILED:`, and anything with
  `CUSTOMERS BROKEN` in the thread title or reply. The journal logs `push: quiet <threadId> -> all, badge only (owner wrote N min ago)`.
- Alerts wait 3 s (`PINGU_PUSH_DELAY_MS`) and are skipped if the thread is no longer needsYou by then
  (resolved on another device).
- The title is "<bot name> needs you", matching the apps' local banner, with the thread title as subtitle.
  Alarm threads (see the reply rules, including later heartbeat turns and `alert` notes) push the thread title as the title, "<BOT NAME> NEEDS YOU" as the
  subtitle and the body, all in capitals, with `"interruption-level": "time-sensitive"` (it breaks through
  Focus once the apps carry the time-sensitive notifications entitlement).
- The badge is the inbox count: non-archived `needsYou` threads.
- `environment: "development"` means the sandbox host. Without one, the server tries production, then
  sandbox on `BadDeviceToken`, and remembers which worked. Devices that get `410 Unregistered` are removed.
- Config in `pingu.env`: `PINGU_APNS_KEY_PATH`, `PINGU_APNS_KEY_ID`, `PINGU_APNS_TEAM_ID` (none has a default). Without them the
  server logs "APNs not configured" once, still stores devices and pushes nothing.

### Mac presence

The Mac app tells the server when the owner is at the Mac, so their iPhone isn't buzzed for something they are already looking at.

- The Mac app calls `POST /api/presence` with `active` when the owner is using the Mac (and every 60 s while they are) and `away` when they stop (idle, locked, asleep or quit). The token is the one it registered with `POST /api/devices`.
- Presence is stored per device (`presence`, `presenceAt` on the device row), so a restart keeps it. The server logs only changes: `pingu: presence: macos …abc123 active` or `away`.
- A Mac is present when its presence is `active` and `presenceAt` is younger than `PINGU_PRESENCE_TTL_MS` (default 150000, 150 s). A Mac that stops heartbeating without saying `away` counts as away after that.
- Mac present: an alert goes to `macos` devices only. iOS devices get a badge-only update, so the iPhone badge stays right, and the thread is recorded as held (persisted in the `held_alerts` table).
- Alarm threads ignore presence and go to every device. So does everything when no Mac is present.
- A Mac whose alert fails at APNs (any status other than 200) doesn't hold the iPhone alert: the server sends the iPhone the full alert at once and clears the held row.
- An alert that goes to every device (alarm, or the Mac has lapsed) clears that thread's held row, and the lapsed case also releases any other held alerts straight away.
- Release: when no Mac is present, held alerts go to the iPhone, on a `away` update at once, otherwise at the next check (`PINGU_PRESENCE_CHECK_MS`, default 15000).
  - Only threads that still exist, are `needsYou` and `unread`, aren't archived and aren't report-target children are sent. Threads the owner read or resolved on the Mac are dropped, and so are quiet ones (the owner wrote in them under 10 minutes ago, see "Quiet replies" above); a quiet reply is never held in the first place. Every held row is deleted either way.
  - One thread: its normal alert (collapse id = threadId), to iOS devices only.
  - Several: one summary alert to iOS only, titled "<N> threads need you", body "<bot>: <thread title> · …", `thread-id` and collapse id `pingu-held`, `threadId` of the most recently held thread.
  - Held alerts are sent once. A second `away` finds nothing held and sends nothing.
- After a restart the held rows and presence come from the database: the first check releases the held alerts if the Mac's last heartbeat has gone stale, and keeps holding if it is still fresh. Deleting a thread removes its held row.
- Not affected: badge-only updates and `POST /api/push/test` still go to every device.
- Log lines (one per alert decision, so alerts per day can be counted from the journal):
  `pingu: push: alert <threadId> -> all (N devices)`, `pingu: push: alert <threadId> -> macos (N), ios held (mac present)`, `pingu: push: alarm <threadId> -> all (N devices)`, `pingu: push: released N held alert(s) to ios (mac away)` (with `, dropped M (dealt with on mac)` appended when some were dropped), `pingu: push: mac alert failed; sent <threadId> to ios` and `pingu: push: dropped N held alert(s) (dealt with on mac)`.

## Apple Watch (server 1.19.0)

The watch never talks to the server. It reaches Pingu only through the iPhone app over WatchConnectivity: the phone
fetches `GET /api/watch`, relays answers with `POST /api/threads/:id/questions/:qid/answer` (see Question cards above) and turns the push below into notification buttons. Questions are read from
the cards in `message.meta.questions`, with their **live state from the `questions` table** (the same overlay as `GET /api/threads/:id`:
`meta.questions[].state` is stored as `open` and never changes, so raw meta would show answered, closed and snoozed questions as open).
A question is open when its live state is `open`; a snooze that has run out already reads as open. The card of a question id asked
again later is the newest one.

**Push fields.** Since server 1.21.0 the needs-you alert (`alertPayload`, the single-thread alert, alarms included) always carries
`"bot": "<bot id>"` next to `threadId`, so a tapped notification can open on the right watch page (the Chief of Staff's, or the
Inbox). When the thread has open questions it changes further, like this. Without questions it is exactly as above, plus `bot`.
The held-summary push ("N threads need you") covers several threads and has no `bot`.

```jsonc
{ "aps": { "alert": { "title": "<bot> needs you", "subtitle": "<thread title>", "body": "Q12: Move the print run to Friday? (+2 more)" },
           "sound": "default", "badge": 2, "thread-id": "<threadId>",
           "mutable-content": 1, "category": "pingu.q" },     // the iPhone's Notification Service Extension swaps in a per-question category
  "threadId": "<threadId>",
  "bot": "chief-of-staff",                                  // server 1.21.0; with or without q
  "q": { "id": "Q12", "title": "…", "options": [ { "index": 0, "text": "…", "recommended": true, "reason": "…" }, { "index": 1, "text": "…", "recommended": false } ] },
  "qCount": 3 }
```

- `q` is the first open question (the order of `questions` below). Title is cut to 300 and option text to 200 characters
  (counted in whole characters, so an emoji is never split), `context` is dropped and `reason` stays only on the recommended option.
- Size guard (it only shortens `q` and the alert text, so `threadId` and `bot` always stay): APNs refuses payloads over 4096 bytes and CJK or emoji text can exceed that within those limits. While the payload is
  over 3900 bytes the server shortens, in this order: (1) drops option reasons, (2) cuts option text to 80 characters, (3) the question
  title to 120, (4) the alert subtitle to 60, (5) the alert title to 60 (an alarm's title is the thread title), (6) the alert body
  to 120, (7) option text to 30. If it is still over 4096 bytes, the question is dropped altogether (`q`, `qCount`,
  `mutable-content` and `category`) and the alert goes out as a plain one, so the push is never refused for size.
- `qCount` is the number of open questions. The body is `<qid>: <title>`, plus ` (+N more)` when `qCount > 1`, instead of the
  reply preview (alarms still capitalise the body).
- Quiet replies, Mac presence holds, collapse ids and the badge are unchanged. The held-summary push ("N threads need you") has no `q`.

**`GET /api/watch`** returns `{ openQuestions, threads, cos, questions }`. One summary feeds every page of the watch app; nothing is
fetched per swipe.

- `threads` (the Inbox page) are the Inbox threads (`needsYou`, not archived, pinned first, as `/api/inbox` orders them), then up
  to 10 of the most recent unread non-archived threads that aren't children (parent + `bot:` source) or ephemeral that aren't already listed, at most 25
  in all. Each row is a `WatchThread` with its `questions`.
- `cos` (server 1.21.0) are the lead bot's (`PINGU_LEAD_BOT`, default `chief-of-staff`) most recent threads: not a child (parent + `bot:` source; a heartbeat thread with a parent is listed), not
  archived, not ephemeral, newest `updatedAt` first, at most 12. The same `WatchThread` row as in `threads` **without the
  `questions` key** (the thread view fetches its own cards, which keeps the payload small). A thread can be in both `threads` and `cos`.
- `questions` (server 1.21.0) is the flat list of open question cards for the Questions page: the `open` items of
  `GET /api/questions` (see Questions list), in the same order (due first, earliest first; then newest asked first) and the same
  `QuestionItem` shape, at most 20. Snoozed ones are left out (a snooze that has run out already reads as open), and answered
  and closed ones never appear.
- `openQuestions` is the number of open questions across all threads whose cards count (not a child, not archived, not ephemeral): the `open` count of
  `GET /api/questions`, before the cut to 20 in `questions`. Before server 1.21.0 it totalled only the open questions of the
  listed `threads`, so it could undercount.

```jsonc
// WatchThread
{ "id": "thr_…", "bot": "northwind-lead", "botName": "Northwind Lead", "emoji": "🐧",
  "short": "Move the print run to Friday?",   // at most 100 characters, see below
  "needsYou": true, "unread": true, "openQuestions": 1, "updatedAt": "ISO",
  "questions": [ /* contract question objects: id, title, context, due, business, options, state, answer, answeredAt, snoozeUntil, closedAt */ ] }
```

- `short` needs no model: the first open question's title if there is one, else the first sentence of the latest assistant
  message (`meta.body` when present; headings, emphasis, links and list markers stripped; code fences and table rows, meaning lines starting with a pipe and separator rows, skipped; a skipped line ends the paragraph, and a pipe inside a sentence is kept), else
  the thread title (empty or `NO_REPLY`). Over 100 characters (whole characters, never half an emoji) it is cut on a word boundary and ends in "…".
- A `WatchThread`'s `questions` (in `threads` only) holds the newest card per question id, with live state, in the order those cards were written: every `open` and
  `snoozed` one, and `answered` ones answered in the last 6 hours (an expired snooze shows as `open`). Closed ones (server 1.33.0) are left out.
- It is cheap: per listed thread (a thread in both `threads` and `cos` is read once), one read of the messages that carry cards, one of the `questions` table rows and, when there is no open question, one of the latest assistant message; one query for `cos`; and the same reads as `GET /api/questions` for `questions` and `openQuestions`.

## Questions list (server 1.20.0)

**`GET /api/questions`** is the one read behind the apps' Questions tab (below the Inbox): every question card still waiting for
the owner, whichever thread it is in, so none gets lost as the thread moves up. Read-only, same auth as the rest. Question cards only:
no drafts and no other items. Answering and snoozing use the endpoints in Question cards, unchanged.

```jsonc
{ "open": 3,       // items whose live state is "open" (an expired snooze counts as open): what the Questions row shows
  "snoozed": 1,    // items whose live state is "snoozed" (snoozeUntil still in the future)
  "questions": [ /* QuestionItem: open ones first, then snoozed ones */ ] }

// QuestionItem
{ "threadId": "thr_…", "threadTitle": "Needs you: all questions",
  "bot": "chief-of-staff", "botName": "Chief of Staff", "emoji": "🐧",
  "messageId": "msg_…",    // the message that holds the NEWEST card for this question id: open the thread at it
  "askedAt": "ISO",        // that message's createdAt
  "question": { /* the same question object as in /api/watch: id, title, context, due, business, options, state, answer, answeredAt, snoozeUntil, closedAt */ } }
```

- **Which questions.** In each thread whose cards count (not a child, not archived, not ephemeral; a heartbeat or schedule thread with a parent counts, only a parent plus a `bot:` source makes a child) the newest card per question id, with its
  live state from the `questions` table (the overlay of Question cards and Apple Watch). Listed when that state is `open` or
  `snoozed`; never `answered` or `closed` (server 1.33.0). A question asked again in a later message is one item, with the later `messageId` and `askedAt`.
  `botName` and `emoji` come from `bots.json` (the bot id and 🐧 for a bot that is not there).
- **Order of the open items.** (1) Items with a `due`, earliest first, so overdue ones lead: a full ISO `due` sorts by its instant,
  a date-only `due` (`2031-06-06`) as `2031-06-06T23:59:59+01:00`, so it comes after a timed `due` on the same day. (2) Items
  without a `due`, newest `askedAt` first. Ties keep the order of the cards in their message; two messages with the same time go
  by thread id, then message id.
- **Snoozed items** follow, `snoozeUntil` ascending (soonest return first).
- **At most 200 items**; open ones are never dropped in favour of snoozed ones. `open` and `snoozed` count every such item, before
  that cut, and `open` equals the sum of `openQuestions` over the same threads (the `openQuestions` field of `Thread`).
- **No new event.** Whatever moves a question in or out of the list already sends `thread.updated` with the thread's new
  `openQuestions` (answer, snooze, un-snooze, close, a snooze running out, a reply with new cards) or `thread.updated` / `thread.deleted`
  (archive, unarchive, delete). Apps refetch (debounced) on those, on a `message.completed` or `message.updated` that carries
  `meta.questions`, on a snapshot refresh and on SSE reconnect.
- **Cost:** one query for the threads that have an `open` or `snoozed` row in `questions` (joined to `threads` for the filters
  above), then a handful of small indexed reads per such thread (the thread row, its card messages and its `questions` rows).

## Fast mode

- Per bot: `"fast": true` in `bots.json` makes fast mode the default for that bot's new threads. Absent means
  off, which is the default for every bot. The Chief of Staff edits it when the owner asks.
- Per thread: a thread's `fast` is set when it's created (`fast` in `POST /api/threads` or `/api/runs`, else the
  bot's default; `bin/pingu-send --fast` / `--no-fast`) and can be switched any time with
  `PATCH /api/threads/:id { "fast": true|false }`; the next run uses it. The apps show it as the bolt toggle
  after the model and effort pickers.
- Every run passes `--settings '{"fastMode":<fast>}'` to claude, as T3 Code does, so off really means off.
- The account decides whether it really runs fast. The final assistant message of a run records what happened in
  `meta.fast` (present when fast was requested, or when a run came back fast anyway): `speed` is the result's
  `usage.speed` (`"fast"` or `"standard"`), `state` and `reason` are the CLI's `fast_mode_state` and
  `fast_mode_disabled_reason` (e.g. `"off"`, `"extra_usage_disabled"`). Apps show "Fast" only when `speed` is
  `"fast"`, otherwise "Fast unavailable: <reason>".

## Read-only and ephemeral runs (server 1.10.0)

For a "reader" that looks at untrusted text (Drive docs, web pages, emails) and must have no way to act. A script calls `POST /api/runs` with `wait: true` and handles the reply itself (`bin/pingu-send <bot> --wait --read-only --ephemeral`).

- `readOnly: true`: the CLI is started with `--tools Read,Grep,Glob --strict-mcp-config` added to the invocation below (no Bash, no web, no file writes, no subagents, and no MCP servers at all), and `--settings` also carries absolute `permissions.deny` rules that keep Read, Grep and Glob away from where secrets live: every dotfile and dot-folder in the home folder, `/proc`, `/etc/shadow`, `/etc/ssh`, this repo's `pingu.env`, `accounts.json`, `state/pingu`, `state/comms` and `state/attachments`, and anywhere on disk `.env`, `.env.*`, `.envrc`, `.dev.vars`, `*.pem`, `*.key`, `*.p12`, `*.pfx`, `*service-account*.json`, `credentials*.json`, `token*.json`, `.netrc`, `.npmrc`, `.git-credentials` (deny rules hold even with permission checks bypassed). Everything else, including account rotation, is unchanged. The flag is stored on the thread (`Thread.readOnly`), so later runs of the same thread (a follow-up message, a restart continuation, a usage-limit retry on the next account) stay read-only. It is set when the thread is created and never changed: `POST /api/runs` with `threadId` and a `readOnly` that differs from the thread's is a 400 (adding it later could race a live full-tools process). `POST /api/threads` (the apps' endpoint) ignores `readOnly` and `ephemeral`. The preamble adds "This is a read-only run: you have only Read, Grep and Glob. You can't run commands, browse, message anyone or change files; put your whole answer in your final reply." and leaves out the `bin/pingu-send` hand-off paragraph.
- `ephemeral: true`: only valid with `wait: true`, `readOnly: true`, a new thread (no `threadId`: it would delete an existing thread) and a source other than `steve` (400 otherwise). The wait response carries `deleted: true`. Messages sent into an ephemeral thread while it runs are discarded when it is deleted. When the run ends the server returns the reply as usual and then deletes the thread through the same path as `DELETE /api/threads/:id` (`thread.deleted` fires). An ephemeral thread never sets `unread` or `needsYou`, so it is never in the inbox, never pushes and never posts a report to a parent (`parentThreadId` is ignored for reporting). No title is generated. The thread is visible in the list (and over SSE) while the run lasts. A restart deletes any ephemeral thread still left. The preamble tells the bot its reply goes to the calling script, not to the app (a read-only preamble has no hand-off paragraph).
- Both fields must be booleans (400 otherwise).

## Run behaviour

- A thread has one Claude session. First run: `--session-id <new uuid>`; later runs `--resume`.
  Invocation: `claude -p --output-format stream-json --verbose --include-partial-messages
  --dangerously-skip-permissions --input-format stream-json --replay-user-messages --model <m>
  --effort <e> --append-system-prompt <preamble>` (plus `--tools Read,Grep,Glob --strict-mcp-config` on read-only threads), cwd = the data directory, `CLAUDE_CONFIG_DIR` = the
  chosen account's config dir. The prompt is the first stream-json user line on stdin
  (`{"type":"user","uuid":"<uuid>","message":{"role":"user","content":[{"type":"text","text":"…"}]}}`); stdin stays
  open while the run can still take messages. With `PINGU_LIVE_INPUT=0` the prompt is plain stdin
  text and stdin closes at once (one process per message).
- Preamble: who the bot is (`You are the <name> in Pingu… role file roles/<id>.md`), what
  started the run, and that the reply appears in the Pingu app on the owner's Mac and phone.
- One run per thread at a time. A message sent while the run is going is delivered into the live
  claude process when it is taking input: it is written to stdin straight away, stops being
  queued, and gets `meta.deliveredLive: true` (announced as `message.completed`) plus an
  `activity` line "Delivered to the running session". The CLI reads it at its next tool
  boundary and answers it in the turn already going (one reply for both), or, if the bot is
  already writing its final answer, as the next turn of the same process with its own reply.
  Otherwise the message queues and runs next, in order, exactly as before: no process yet,
  input already closed (the last turn ended), a usage-limit retry on another account, a stop,
  or `PINGU_LIVE_INPUT=0`. A message is either written to a live process or queued, never both;
  if the process dies before reading a live message, it goes back in the queue.
  Each turn (one `result` from the CLI) is handled like the end of a run: final reply,
  `NO_REPLY`/`NEEDS_OWNER`/`FAILED:`, unread/needsYou, preview, push, `--wait` callers and
  child-to-parent reports all happen per turn, as if the messages had run back to back. When a
  turn ends with nothing left unread, stdin is closed and the process exits; that last result
  is only settled once the process has exited, because with stdin open the CLI emits a result
  even when a turn only says it started subagents, and the real answer is a later result.
  Live delivery also needs: a message from the same kind of source as the run (the owner, or
  anything else, since the run's preamble depends on it), and at least 15 minutes (a quarter of
  the timeout, if smaller) left before the run's deadline. Anything else queues, in order
  (a `drain` message always queues, since it needs a new run to pick up held reports).
  Known limitation: a result that arrives while live input is unread is settled as the reply
  unless the CLI has announced running background tasks (`background_tasks_changed`), in which
  case it is held and settled with the next result; an interim "waiting for subagents" reply
  not announced that way would be settled early.
  At most `PINGU_MAX_RUNS` (default 6) runs at once across all threads; the rest wait as `queued`.
  One slot always stays free for `PINGU_RESERVED_BOTS` (default `PINGU_LEAD_BOT`, itself `chief-of-staff`; empty, or
  `PINGU_MAX_RUNS=1`, turns it off), even while one of their runs is going, so the owner's Chief of
  Staff threads never wait behind lead runs. Other bots share the rest, and any one of them runs at most
  `PINGU_MAX_RUNS_PER_BOT` (default 4) threads at once. A capped thread waits as `queued` and later
  threads of other bots may start before it.
  A queued run also waits while available memory is below `PINGU_MIN_AVAILABLE_MB` (default 1536). Available memory is the
  smaller of the system's `MemAvailable` and the headroom of the server's cgroup (`memory.max` − `memory.current` + `inactive_file`,
  only when `memory.max` is a number; `PINGU_MEM_CGROUP` overrides the cgroup folder, empty turns it off). Each run started in the last
  `PINGU_RUN_MEM_WINDOW_S` seconds (default 90) counts `PINGU_RUN_MEM_MB` (default 500) against that reading until it has allocated; held runs are retried every
  `PINGU_MEM_RETRY_MS` (default 30000).
  **Queue order (server 1.36.0).** Queued threads start in this order: threads carrying the owner's ask first, then the rest, each group
  oldest waiting message first. A thread carries the owner's ask while any of its runnable queued messages has `meta.source = "steve"`
  or `meta.steveWaiting = true` (see Batched reports; restart and stall continuations keep the source, and keep `steveWaiting` only in child threads). The order only decides which
  queued thread starts when a slot frees: the caps above still apply to every thread, and a run that is going is never preempted.
- Accounts: first usable account in `accounts.json` (enabled, before `switchBy`, not cooling
  in `state/accounts.json`, allowed for this bot via `onlyFor`). A usage-limit error cools the
  account for `cooldownMinutes` and retries on the next one, copying the session transcript
  across config dirs so `--resume` still works.
- Stop: kill the claude process group; status back to `idle`; add an `error` message "Stopped".
- After a run, for threads not started by the owner: if the final reply is exactly `NO_REPLY`,
  delete the thread. Otherwise mark `unread`. Set `needsYou` when the reply starts with
  `FAILED:`, or contains a question table (`| # | Question`) or a valid `question` block (see Question cards),
  or the bot ends with a line `NEEDS_OWNER` (strip that line from the text). The stored assistant message records why in
  `meta.flaggedBy`: `"NEEDS_OWNER"`, `"FAILED"`, `"questions"` or `"alarm"` (absent when it didn't flag the owner). An alarm thread whose first turn answers `NO_REPLY` stores no
  assistant message, so that turn adds an `activity` message instead, "Flagged for the owner by the alarm (the bot
  replied NO_REPLY)", with `meta.flaggedBy: "alarm"` (`"NEEDS_OWNER"` and "by NEEDS_OWNER" when the bot ended
  with that line too). It is the newest message, doesn't change the preview, and the push still shows the thread preview.
- Alarm threads: a thread with `source` `heartbeat` or `schedule` whose title matches
  `^🚨 [A-Z][A-Z ]*:` (e.g. "🚨 CUSTOMERS BROKEN: …" from scripts/lib/customer-broken.sh, "🚨 HEARTBEAT STOPPED: …"
  from host-watch.sh) always ends its first turn `unread` and `needsYou` and pushes, whatever the reply. Since server 1.23.0 the same holds for every
  later turn that consumed a message whose `meta.source` is `heartbeat` or `schedule` (the customer alarm continues one outage in one thread instead of
  starting a new thread each hour); a turn that only answered the owner's own messages, or a bot's report, follows the usual rules. `NO_REPLY` doesn't
  delete it on any of those turns; its push then shows the thread preview, and the "Flagged for the owner by the alarm" activity line is written each time.
  `POST /api/runs` with a `threadId` and `source` `heartbeat` or `schedule` on an **archived** thread whose title (after any `title` in the same
  request) is an alarm title unarchives it first (`thread.updated`), so the push isn't skipped.
- **Quiet alarm repeats (server 1.24.0).** `POST /api/runs` takes `quiet: true`
  (a boolean, only with `threadId`, otherwise 400; `bin/pingu-send --thread … --quiet`) and stores it on the user message as `meta.quiet: true`,
  next to `meta.source`. A turn that consumed a quiet message in an alarm thread is not an alarm turn: the forced flag is skipped
  (a turn that also consumed a non-quiet `heartbeat`/`schedule` message is still an alarm turn, as before, and one that consumed a message from
  `steve` follows the ordinary rules). Mixed turns: other messages read in the same turn (a lead's `bot:<id>` report, a drain message) don't change that;
  the turn is still quiet. The message doesn't unarchive an archived
  alarm thread, and a quiet turn never pushes unless its reply asks: the reply's own rules still apply (`NEEDS_OWNER`, a question card, `FAILED:` flag
  the thread and push as for any reply, and such a reply also unarchives the thread). A quiet turn whose reply doesn't ask leaves `needsYou` as it
  was (a flag from an earlier push stays; the repeat neither clears nor repeats it), sets `unread`, and pushes nothing, not even for the thread already flagged.
  The `wait: true` outcome and the `run.ended` event carry `quiet: true` for such a turn. A `NO_REPLY` in a quiet turn keeps the thread and
  writes no "Flagged for the owner" line. `quiet` is ignored outside alarm threads (an ordinary thread's turn follows the usual rules).
  A restart that cuts off a quiet run carries `quiet: true` onto the continuation message (and on through a second restart), so the retry is quiet too.
  From server 1.26.1 this follows the rule for a finished turn: the continuation is quiet when the run began with a quiet message and has read no
  non-quiet `heartbeat`/`schedule` message since (a change makes it an alarm turn, so it is loud and its reply still pushes). Messages from other
  sources read into the run (a drain, a lead's `bot:` report, the owner typing) don't make it loud. The watchdog's continuation of a stalled run
  (`meta.stallContinue`) follows the same rule. A thread from before `runFirstId` was recorded uses the newest message the run read.
  The customer alarm uses it for its hourly "still failing" run until 4 hours have passed since its last push.
- **Notes (server 1.23.0).** `POST /api/threads/:id/notes` (localhost only; `bin/pingu-note`) adds a model-free `assistant` message with
  `meta.source: "note"` to the thread: no claude session is touched, no run starts, and it works while the thread is running. It sets `unread`,
  updates the preview and `updatedAt`, and sends `message.created` and `thread.updated`. Body `{ text, alert?, resolve?, title? }`:
  `title` renames the thread (`titleSource: "renamed"`); `alert: true` unarchives the thread, sets `needsYou` and pushes like a finished run's alert
  after the usual 3 s (an alarm thread pushes as an alarm), and puts `meta.flaggedBy: "alarm"` on the message; `resolve: true` clears `needsYou`
  (badge update only, no alert) and puts `meta.resolve: true` on the message: an alarm run that was going when it was posted does not re-flag
  the thread at its end (the forced alarm flag is skipped when a resolve note is newer than the heartbeat/schedule message it answered; from
  server 1.26.1 the reply's own `NEEDS_OWNER` is dropped too, so the "Fixed" note is not flagged again by the same run. A reply that starts with `FAILED:`
  or carries a question card still flags). Both together is a 400. Child and ephemeral threads are never flagged. Returns the thread.
- Threads the owner started become `unread` when a reply finishes; the app clears it on open.
- Runs time out after 2 hours (`PINGU_RUN_TIMEOUT_MS`): every run is capped at 2 hours, and the stall watchdog below
  still continues a timed-out run once, so a chain is at most 2 runs (2 hours each) before it fails.
- **Stall watchdog (server 1.25.0).** Model-free, on by default (`PINGU_STALL_WATCHDOG=0` turns it off). One timer
  (`PINGU_STALL_CHECK_MS`, default 60000) checks every live run. A run is stalled when its claude process has printed
  nothing and shown no other sign of life for `PINGU_STALL_MIN` minutes (default 20; `silent`; `PINGU_STALL_BG_MIN`,
  default 45, while the CLI reports background tasks running), or has done nothing but wait for `PINGU_WAIT_LOOP_MIN`
  minutes (default 30; `wait-loop`), even though events keep flowing. Waiting means Bash calls that sleep 30 s or more
  in total, or an `until`/`while`/`for` loop containing `sleep`, plus the narration between them. Work: any other tool
  call or its result, a result, anything a subagent does, and the result of a wait call whose output differs from the
  previous wait call's output (a build log or CI status that is changing); identical or empty output is not. Other
  signs of life: a subagent transcript (`<config dir>/projects/<slug>/<session>/subagents/agent-*.jsonl`) or a
  background task output file (`PINGU_TASKS_TMP`, default `/tmp/claude-<uid>`, `/<slug>/<session>/tasks/*`) being
  written, and a child thread of the thread that is `running` or `queued` and was updated after this run started (it has
  its own watchdog; an older child of a long-lived thread does not count).
  A stalled run's process group is killed, always through the continue / give-up path below, even when a turn's result
  was being held back for background tasks (that "build started, waiting" reply is not settled as the answer). The first
  time per chain (and never on an ephemeral thread), the thread is
  **continued once**: an `activity` line "Watchdog: <what> (last: <last tool activity> at HH:MM <city>); stopped and
  continuing" and a user message (`meta.stallContinue: 1`, same `meta.source` as the run) that says what happened, what
  the last activity was, to check what is already done before repeating side effects, and not to sleep-wait (to launch subagents in the background and end the turn or do other work). The thread
  goes back to `queued` and runs it in the same session: no `error` message, no `failed`, no `needsYou`, no report to a
  parent, and messages that arrived meanwhile run after it. `--wait` callers on the stopped run's messages receive the
  continuation's reply. `stallContinue` messages are not the owner's (they don't clear `needsYou` or count as the owner's replies).
  The same single continuation applies when a run hits the 2-hour timeout, its process exits mid-turn without a result,
  or it ends with a non-usage-limit error. Stop, delete, restarts, config failures and messages that were never read are
  unchanged.
  If the continuation stalls or fails as well, the run fails as usual (`failed`, an `error` message, `needsYou` for a
  top-level thread) with the text "Stopped by the watchdog: <what> again after one automatic continuation. Last activity:
  <...>. Thread <id>.", and a child thread sends its one `FAILED:` report to the parent. The owner (or a bot) writing in
  the thread afterwards starts a fresh chain. The chain counter is stored on the thread (`runStallContinues`) so a server
  restart does not give a second continuation. When held replies of earlier turns exist, a continuation drops them from
  the report (they are already in the thread as messages); a give-up report carries them.
- **Usage-limit text (server 1.25.0).** The CLI sometimes prints "You've hit your session limit · resets 9pm (UTC)" as
  ordinary main-thread assistant text and then hangs with background tasks keeping the process open, so the usual
  limit exit (and account rotation) never happens. Only the CLI's own notice counts (a message with model
  `<synthetic>`, an `error` field or `isApiErrorMessage`, as for the stream translator), or an `is_error` result with
  that text; a bot narrating "hit the API rate limit, waiting" in ordinary text does not. When such a text-only message
  or error result matches the usage-limit pattern and no work, subagent activity, task output or running child follows for `PINGU_LIMIT_STALL_MIN` minutes
  (default 2), the process is killed and the run is handled exactly like a usage limit: the account is cooled until the
  reset time named in the text (a zone such as `(UTC)` or `(Europe/Lisbon)` is needed, otherwise the cooldown applies),
  an `activity` line says so, and the messages not yet settled are retried on the next account. No continuation, and
  no stall count is used. If every message was already settled, the reply is kept but the account is still cooled.
  Subagents that keep progressing after the text stop it from firing.
- Every watchdog action is appended as one JSON line to `<stateDir>/pingu/watchdog.jsonl`:
  `{at, threadId, bot, kind: silent|wait-loop|timeout|exit|error|limit-text, action: continued|gave-up|rotated, minutes, lastActivity, runStallContinues}`.

## Artifacts (server 2.2.0)

An artifact is a versioned Markdown document the owner and the bots edit together. The content lives in a plain `.md`
file in the data dir (the canonical copy, so bots can open it with their file tools and git tracks it); the server keeps
a registry and the history. Apps edit it through the API; bots through `bin/pingu-artifact` or by editing the file.

```jsonc
// Artifact
{ "id": "ideas", "title": "Ideas", "path": "ideas.md", "absPath": "<data dir>/ideas.md", "bot": "chief-of-staff",
  "version": 7, "sha": "<sha256 hex of the content>", "size": 2345,
  "updatedAt": "ISO", "updatedBy": "steve" | "bot:<id>" | "file",
  "createdAt": "ISO", "chatThreadId": "thr_…" | null, "archived": false,
  "preview": "first 140 chars of the content, whitespace collapsed, leading #s removed" }
```

- **id** is a slug (`[a-z0-9-]{1,60}`), taken from the title when not given (`plan`, then `plan-2`), unique (409).
- **path** is relative to the data dir and defaults to `artifacts/<id>.md`. It must end in `.md`, be written canonically
  (no `..`, `.`, empty segments or backslashes, not absolute), not lie in `state/` or `.git`, and not resolve through a
  symlink to a place outside the data dir; otherwise 400. `POST` with an existing file and no `content` registers that
  file where it is (version 1 is its current content); `content` with an existing file is 409; a path that is already
  an artifact is 409. A missing file is created, with `content` or empty.
- **bot** is the bot whose side chat this is (default: the lead bot); an unknown bot is 400.
- **updatedBy** is `steve` for the owner (requests through Tailscale), `bot:<id>` for a bot, and `file` for an edit made
  directly to the file. `by` in a `POST` or `PUT` body (`steve` or `bot:<id>`) is honoured for localhost callers only
  and ignored otherwise. `absPath` is the file's absolute path on the server's host (an addition to the shared contract
  that `pingu-artifact path` uses).

### Saving: `PUT /api/artifacts/:id`

Send the whole document and the `baseVersion` you edited from. Without an integer `baseVersion` the answer is 400.

| Case | Result |
|---|---|
| `baseVersion` is the current version | the content is written (file replaced atomically) as the next version: `200 { artifact, content, merged: false }` |
| `content` equals the current content | `200`, no new version |
| `baseVersion` is older | a line-level three-way merge (base = that version from the history, ours = your body, theirs = the current content). A clean merge is saved as the next version: `200 { artifact, content, merged: true }`, and `content` is the merged document to show. Edits to neighbouring lines count as overlapping, as in git |
| the merge has overlapping changes, or `baseVersion` has been pruned | `409 { error: "conflict", artifact, content }` with the current version; nothing is written. Retry with `baseVersion` set to `artifact.version` to keep your text over theirs |
| `baseVersion` is newer than the server's | 400 |

The last 200 versions of each artifact are kept.

### Edits made to the file

The server watches the directory of each artifact file (debounced to about 300 ms) and re-checks the file's sha on
every read; a watcher is re-armed when its folder is deleted, replaced or recreated (retrying with a growing delay while the
folder is missing). A file whose content differs from the stored sha becomes a new version with `updatedBy: "file"` and sends
`artifact.updated`. The server's own writes are not counted again. A file that has been deleted leaves the last version
readable; the next `PUT` recreates it.

### Side chat

`POST /api/artifacts/:id/chat` with `{ text, attachments? }` posts into the artifact's side-chat thread, like
`POST /api/threads/:id/messages`. The first call creates the thread (bot = the artifact's bot, title = the artifact's
title, source `steve`, `artifactId` set) and stores its id as `chatThreadId`; later calls reuse it (a new one is made if the thread
was deleted). It answers `201 { thread, message }` (`message` is the stored user message, as from `POST /api/threads/:id/messages`);
`text` that is missing or blank with no attachments is 400, a bad attachment is 4xx, and nothing is created in either case. Such a thread is an ordinary thread in its bot's list, with
`artifactId` set. At the top of every prompt of a run on it the bot gets the document: title, id, absolute path,
current version and the content (first 60 000 characters, then `(cut short)`) between `<artifact id="…" version="N">` and
`</artifact>`, with any such tag inside the document defused, followed by how to change it (edit the file, or
`pingu-artifact write <id> --base N < file`) and a reminder that the file can be Read at its path. When the content was cut, the
bot is told to Read the whole file before changing anything and never to write back from the inline copy. The content is
re-read for every turn.

### Events and the tool

`artifact.updated` (`{ artifact }`) goes out for every new version (API, tool, file edit), a title, bot, archived or
side-chat change and a create; `artifact.deleted` (`{ id }`) when one is unregistered. Apps keep the artifact they have
open in step: with no unsaved edits, reload the content; otherwise the next save merges.

`bin/pingu-artifact` (`list`, `show`, `create`, `write`, `path`; exit codes 0 ok, 1 failed, 2 usage, 3 conflict, 4 no
such artifact) talks to the localhost API; see its header comment. `write <id> --base N < file` requires `--base`, the
version the content was edited from (exit 2 without it), so a blind overwrite is not possible: a stale base is merged or
refused (exit 3) like any `PUT`. `show <id>` prints the Markdown on stdout and `version N` on stderr; `show <id> --json`
prints `{ artifact, content }` with `artifact.version`.

## Boards and share links (server 2.4.0)

The setup, the share listener's rules and the allow-list syntax are in [SHARING.md](SHARING.md). The API parts:

```jsonc
// Artifact, server 2.4.0 additions (every artifact)
{ "kind": "doc" | "board", "shareable": true, "activeShares": 0 }
// a board also has (and path "", absPath null, version 1, sha "", size 0, preview "Live board: <viewUrl>")
{ "viewUrl": "https://…", "upstream": "http://127.0.0.1:7473/plan/" | "boards/acme/", "allow": ["/plan", "/plan/data.json"],
  "source": "/srv/northwind-board" | null }

// Share
{ "id": "shr_…", "artifactId": "plan", "label": "For Acme", "createdBy": "steve" | "bot:<id>", "createdAt": "ISO",
  "expiresAt": "ISO", "revokedAt": null, "lastUsedAt": "ISO" | null, "useCount": 3 }
```

- **Creating a board:** `POST /api/artifacts` with `{ kind: "board", title, upstream, viewUrl, allow?, shareable?, source?,
  id?, bot? }` (no `path` or `content`). A bad upstream or view URL is 400, an overlapping prefix or a taken id 409.
  `PATCH` takes `viewUrl`, `upstream`, `allow`, `shareable` and `source` as well as `title`, `bot` and `archived`; it
  checks them again.
- **Apps that predate boards:** a board lists with every field they read, and `GET /api/artifacts/:id` answers `content`
  with a short Markdown note that names the board and its `viewUrl`. `PUT` on a board is 400 (a board has no content to
  save), `GET …/versions` is `{ versions: [] }`.
- **Side chat:** the prompt of a run on a board's side chat carries a `<board id="…">` block (title, id, `viewUrl`,
  upstream, where its files live and what share links may show) instead of document content.
- **Share links:** archiving, deleting, changing a board's upstream or turning `shareable` off revokes the artifact's
  links. Every create or revoke sends `artifact.updated` (its `activeShares` changed), so apps can refresh a links list
  they show. `shareable` can be set on documents too (default true).

## Helper status (server 2.3.0)

`Thread.helpers` tells the apps, live, which helpers a running thread is waiting on. It is `null` when the thread has no
live run or the run has started no helpers; otherwise

```jsonc
{ "waiting": false,           // true when the bot's own turn has ended and the run only holds for helpers
  "items": [
    { "id": "toolu_01…",      // the Agent or background Bash tool_use id (the CLI task id when only that is known)
      "description": "critic", // the tool's input.description (a Bash command, cut to 60 characters, when it has none)
      "kind": "agent" | "shell",
      "background": true,      // false for a foreground Agent call
      "state": "running" | "done" | "failed",
      "startedAt": "ISO", "endedAt": "ISO" | null } ] }
```

- Items keep their start order. A finished helper stays in the list as `done` (or `failed`) until the run ends.
- Sources, from the CLI's stream: a top-level `Agent` (older CLIs `Task`) tool call, or a `Bash` call with
  `run_in_background: true`, adds an item. A foreground Agent is done when its `tool_result` arrives (`failed` on
  `is_error`). A background helper's `tool_result` only says it launched: it stays `running` until the CLI's
  `task_notification` or `task_updated` says it ended, or `background_tasks_changed` stops listing it. A task only the
  list knows becomes an item too. Subagent traffic (`parent_tool_use_id`, `owned_by_subagent`) adds nothing.
- `waiting` is the run's background hold (see Run behaviour): the turn's result is held with stdin open for a running
  subagent, and a live owner message sent meanwhile is written, answered and streamed as usual. Shell tasks never hold a run.
- Every change goes out as `event: thread.updated` with the full Thread, at most one per 500 ms (the latest state goes out
  with the trailing one). `GET /api/threads` and `GET /api/threads/:id` carry the field too.
- When the run ends by any path (settled, stopped, failed, killed, watchdog, restart) `helpers` goes back to `null` with a
  `thread.updated`. The state lives in memory only. Older apps ignore the field.

## Implementation notes (server 1.0.0)

Things the contract above leaves open, as built in `server/`:

- **Status codes:** `POST /api/threads` and `POST /api/threads/:id/messages` return 201, `DELETE` 204, everything else 200. Errors are `{ "error": "…" }` with 400, 403, 404 or 413 (bodies over 40 MB).
- **Auth detail:** requests through Tailscale Serve carry `X-Forwarded-*` headers. Proxied requests without an allowed `Tailscale-User-Login` get 403, so tagged devices (the server host itself is usually tagged) can't get in that way. `/api/health` needs no auth, lists `activeRuns` (thread ids only) when the caller is allowed in, names the host (`hostName`: `PINGU_HOST_NAME`, else the OS hostname) and reports what the server saw: `via` (`local` or `tailscale`), `user` (the login or null) and `authorized`.
- **Drain mode:** `POST /api/pause` makes the server stop starting new runs for the given time, except for the reserved bots (the Chief of Staff), so runs in flight finish and a deploy can restart the server. Other queued threads stay `queued` (they survive a restart). Pausing again replaces the earlier pause. It ends at `pausedUntil` (queued runs then start), or on `POST /api/resume`. It lives in memory, so a restarted server is unpaused. `/api/health` reports it as `paused: { until, reason } | null`.
  `scripts/deploy-server.sh` uses it like this: it pauses for the cap plus 2 minutes, waits until nothing is running, for up to `PINGU_DRAIN_MAX_MIN` minutes (default 10), moves the pause to 10 minutes from now for its final checks, restarts the server and resumes. "Nothing is running" is the union of threads with `status: "running"`, the `activeRuns` from `/api/health` (which still lists a run whose thread row was wrongly marked failed) and live `claude` child processes of the unit's main process (`systemctl --user show -p MainPID`, then `ps --ppid`); the report names thread ids and pids. A pause request is treated as held from the moment it is sent, so one that timed out but took effect is still lifted; every exit that does not restart resumes. When runs are still active at the cap, `PINGU_DRAIN_TIMEOUT_ACTION` decides: `deploy` (default) restarts anyway and the report lists the interrupted threads (id, bot, title; the new server continues them, see Restarts); `abort` resumes and restarts nothing. The deploy is skipped as "already deployed" when the commit is the last good one, the systemd unit is unchanged and the server is healthy (`--force` deploys anyway). `deploys.log` gets `drained`, `drain-timeout-deployed`, `drain-aborted` or `already-deployed` before the final `deployed`. `PINGU_DEPLOY_WAIT_MIN` is gone; `PINGU_DRAIN_MAX_MIN` replaces it.
- **Several assistant messages per run:** text the bot writes before a tool call becomes its own assistant message, followed by `activity` messages. The last assistant message is the reply. `message.completed` can arrive twice for the final message: once when its text block ends, and again with the final text (`NEEDS_OWNER` stripped) and `meta.durationMs`/`meta.costUsd`. Apps should upsert by message id.
- **Live text:** `GET /api/threads/:id` during a run returns the streamed-so-far text of the message being written.
- **User message meta:** `{ source, answers?: "<qid>" (server 1.18.0, on the message the answer endpoint stores), attachments?: [{ name, mime, path, url, size, sha256?, voice?, video? }] }` (`url` from 1.9.0; `voice` only on voice notes, see Voice notes; `size`, `sha256` and `video` from 2.1.0, see Chunked uploads and video). `source` is `steve`, `schedule`, `heartbeat`, `bot:<id>` or `drain`; reports add `from` and `childThreadId`; `drain` adds `reports` (the number of held reports, for apps to label the batch). The server's own continuation after a restart (see Restarts) adds `autoContinue` (1 or 2).
- **needsYou:** applies to every thread. Each finished reply sets it from the rules above, so a later reply without a question clears it (unless question cards are still open, see Question cards). A message from the owner (`source: "steve"`) clears it along with `unread`, since that's what the thread was waiting for (it stays on while cards are open); opening a thread clears only `unread`, and Resolve (PATCH `needsYou: false`) clears it without replying. Failed runs (errors, timeouts, no usable account) set `status: "failed"`, `needsYou` and `unread`, and add an `error` message.
- **NO_REPLY:** the thread is deleted only when that run was its only exchange. In any thread that is kept (a longer one, or one the owner started) the reply is never stored or shown: the empty assistant message the stream opened is removed and `message.deleted` `{ threadId, id }` is sent (`message.completed` is not sent for it), the preview stays on the last real message, and `unread`/`needsYou` stay as they were. No push. Apps also hide old stored assistant messages whose text is exactly `NO_REPLY`.
- **Live delivery bookkeeping:** each stdin line carries a `uuid`, and the CLI echoes it when it reads the message (`--replay-user-messages`); that is what marks a message read. Until then it is stored as written-but-unread, so a restart puts it back in the queue; an error result, a usage-limit retry or an idle process (no event for `PINGU_LIVE_IDLE_MS`, default 60 s, after a result with unread input) kills the process and requeues or carries the unread messages so none runs twice. A stop drops them and clears `deliveredLive`.
- **Live delivery:** `meta.deliveredLive` on a user message means it went into the running process. Several messages read in one turn share one reply, and the turn's `meta.costUsd` is that turn's share (the CLI reports a running total per process). The run's 2-hour limit covers the whole process, however many turns it takes.
- **Stop** also drops messages queued behind the run (messages already delivered live die with the process). Stopping a thread that's only `queued` cancels it the same way.
- **Account rotation** adds an `activity` message ("Account main hit its usage limit…; retrying on seat2").
- **Low memory:** while available memory (the lower of `MemAvailable` and the server cgroup's headroom, minus `PINGU_RUN_MEM_MB` for each run started in the last `PINGU_RUN_MEM_WINDOW_S` seconds) is under `PINGU_MIN_AVAILABLE_MB` (default 1536), new runs stay `queued` and are retried every 30 s.
- **Restarts:** a run in flight when the server restarts is killed, and the new server continues it by itself (`PINGU_RESUME_INTERRUPTED`, default on; `0` leaves interrupted runs failed). On boot, for each thread that was `running`: the history gets an `activity` message "Server restarted; continuing" (no `error` message, no `FAILED:` report to a parent, `needsYou` and `unread` unchanged), and a user message is queued with the text "The Pingu server restarted during your previous run. Carry on where you left off; check what was already done before repeating anything with side effects (PRs, merges, deploys, messages)." and `meta: { source, autoContinue }`. `source` is the source the interrupted run started with (recorded on the thread when each run starts, internal fields `runSource`, `runContinues` and `runFirstId`, the run's first message), so a routine or heartbeat run stays one and may still answer `NO_REPLY`; threads from before that was recorded fall back to the newest user message a run had read. The continuation is placed ahead of messages that were waiting (messages written live and never read are requeued first, then everything waiting moves behind the continuation, in one transaction), and the next run resumes the session. Held reports the cut-off run had taken are held again and ride in the continuation run's prompt like in any run. `autoContinue` messages do not count as messages anyone sent: a continued routine thread that replies `NO_REPLY` is still deleted. A chain of interruptions is continued at most twice (a run that starts from any other message resets the count); the next interruption leaves the thread `failed` with the "Interrupted" error message, `needsYou` for top-level threads and a `FAILED: Interrupted…` report for child threads, as before. Queued messages run after the restart.
- **Run environment:** `PINGU_BOT`, `PINGU_THREAD_ID`, `PINGU_URL`, `PINGU_DATA_DIR` and `PINGU_ENGINE_DIR` are set for the claude process, and its working directory is the data directory. `PATH` starts with `<data>/bin`, then `<engine>/bin`, so the bots call tools by bare name (`pingu-send`, `pingu-react`, `pingu-promote`). API keys and OAuth-token variables are removed.

## Legacy names

Wire protocol v1 keeps a few names from before the server was published, so installed apps and stored rows keep
working. They all mean the owner.

- `source: "steve"` on threads and messages. `POST /api/runs` also accepts `"owner"` as an input alias; it is stored
  and returned as `"steve"`.
- `steveWaiting` (thread and `/api/runs` body field, `meta.steveWaiting` on messages) and `lastSteveMessageAt`, with
  their SQLite columns.
- `by: ["steve", <bot id>]` on reactions, and the `steve` reason in the `routine: promoted` log line.
- A reply may end with `NEEDS_OWNER` or the older `NEEDS_STEVE`; both flag the thread, and `meta.flaggedBy` says
  `NEEDS_OWNER` for either.
