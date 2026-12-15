# Configuration

Pingu reads one config file: `pingu.env` in the data dir. Plain `KEY=value` lines, `#` for comments. Environment variables win over the file. If `pingu.env` is missing, an older `crew.env` in the same place is read instead.

The full list, with defaults and a comment on every key, is [`examples/instance/pingu.env.example`](../examples/instance/pingu.env.example). This page groups the keys and says which ones you are likely to touch.

`pingu.env` may hold secrets. Keep it at mode 0600, never commit it, never paste it into a thread.

## Paths

| Key | Default | Notes |
|---|---|---|
| `PINGU_DATA_DIR` | `~/.pingu` | The data dir. Environment only: it must be known before the file is read. `PINGU_CREW_DIR` is the old name and still works. Without either, a tool run through a symlink in a data dir uses that data dir; see [DATA-AND-PRIVACY.md](DATA-AND-PRIVACY.md). |
| `PINGU_STATE_DIR` | `<data dir>/state` | Thread database, attachments, logs. |
| `PINGU_DB` | `<state>/pingu/pingu.db` | One server per database file: the server locks `<db>.server.lock` (its pid) and a second one refuses to start. Inside a bot run (`PINGU_THREAD_ID` set), a `PINGU_STATE_DIR` or `PINGU_DB` from the environment that lies outside the data dir is refused; see [ARCHITECTURE.md](ARCHITECTURE.md). |
| `PINGU_AWAY_FILE` | `~/.pingu-away` | While this file exists, scheduled work stays read-only. |
| `PINGU_LEAK_DENYLIST` | `<data dir>/leak-denylist.txt` | Private patterns for the leak guard. Read from the environment, not from `pingu.env`. See [DATA-AND-PRIVACY.md](DATA-AND-PRIVACY.md). |
| `LEAK_DENYLIST` | | More denylist patterns, one per line, from the environment. CI sets it from a repository secret. |
| `PINGU_LEAK_ALLOWLIST` | `tools/leak-allowlist.txt` | Another allowlist file for the leak guard. |

## Who and where (set these)

| Key | Default | Notes |
|---|---|---|
| `PINGU_OWNER_NAME` | `the owner` | Your name, as bots refer to you. |
| `PINGU_TZ`, `PINGU_CITY` | `UTC`, the zone name | Times shown to you and routine timers. |
| `PINGU_ALLOWED_LOGINS` | none (**required**) | Comma-separated Tailscale logins allowed in. The server won't start when it's empty. |
| `PINGU_LEAD_BOT` | `chief-of-staff` | The bot that talks to you and receives the other bots' reports. |
| `PINGU_HOST_NAME` | the OS hostname | The host's name in prompts, health and alerts. |
| `PINGU_SSH_HOST` | `PINGU_HOST_NAME` in lower case | The ssh target printed in fix commands, and used by the laptop Wi-Fi hook. |
| `PINGU_LAPTOP_HOST` | | The ssh alias of your Mac laptop as the host reaches it, for installing the Wi-Fi hook. |
| `PINGU_TZ_SOURCE_HOST` | unset | An ssh host (your laptop) whose clock the heartbeat follows when you travel. |
| `PINGU_OWNER_ACTIVE_HOURS` | `3` | Hours after your last message in which reports reach you straight away. |

## Server

`PINGU_HOST` and `PINGU_PORT` (127.0.0.1, 7470), `PINGU_LOCAL_URL` and `PINGU_URL` (how bots and scripts reach it), `PINGU_CLAUDE_BIN` (`claude`), `PINGU_SYSTEMCTL_BIN` (`systemctl`), and for the unit file `PINGU_NODE_BIN` and `PINGU_SERVER_PATH_EXTRA` (extra folders on the bots' PATH, read by `scripts/install-server.sh`).

## Boards and share links

Off unless set. See [SHARING.md](SHARING.md).

| Key | Default | Notes |
|---|---|---|
| `PINGU_SHARE_PORT` | unset (off) | Port of the share listener, always bound to 127.0.0.1. Needs a restart. |
| `PINGU_SHARE_BASE_URL` | unset | What share links start with: an `https://` origin with no path (`http://` only for 127.0.0.1). Without it, creating a link fails with a message naming the key. |
| `PINGU_BOARD_UPSTREAMS` | unset (none) | Comma-separated loopback ports a board may proxy to. Re-read from `pingu.env` on every request. Pingu's own ports are always refused. |

## The `pingu` command

`pingu init` and `pingu doctor` read these from the environment, because `pingu.env` may not exist yet. The server reads `PINGU_CLAUDE_BIN` and `PINGU_SYSTEMCTL_BIN` from either place.

| Key | Default | Notes |
|---|---|---|
| `PINGU_CLAUDE_CONFIG_DIRS` | `$CLAUDE_CONFIG_DIR`, else `~/.claude` | Comma-separated Claude config dirs `pingu init --yes` writes into `accounts.json`. Without `--yes` it is the suggested answer. |
| `PINGU_TAILSCALE_BIN` | `tailscale` | The Tailscale command `pingu init` uses to suggest your login and `pingu doctor` looks for. |
| `PINGU_CLAUDE_BIN`, `PINGU_SYSTEMCTL_BIN` | `claude`, `systemctl` | The commands `pingu doctor` checks for. |

`pingu init --yes` also takes `PINGU_OWNER_NAME`, `PINGU_TZ`, `PINGU_CITY`, `PINGU_ALLOWED_LOGINS`, `PINGU_LEAD_BOT` and `PINGU_HOST_NAME` from the environment. See [SETUP.md](SETUP.md).

## Runs

| Key | Default | Notes |
|---|---|---|
| `PINGU_MAX_RUNS` | `6` | Bot runs at once. Size it to the host: each run is a Node process of a few hundred MB, plus whatever it builds. Re-read live from `pingu.env`: a change applies at the next time the queue is checked (a run ends or a message arrives; `kill -HUP` on the server's main process forces it; with systemd use `systemctl --user kill -s HUP --kill-whom=main pingu-server`, since the default signals every bot run in the unit too), with no restart. |
| `PINGU_MAX_RUNS_PER_BOT` | `4` | Re-read live from `pingu.env`, like `PINGU_MAX_RUNS`. A value that is not a whole number of at least 1 is ignored. An environment variable of the same name still beats the file, and only a restart changes that. |
| `PINGU_RESERVED_BOTS` | the lead bot | Always get a free slot. |
| `PINGU_MIN_AVAILABLE_MB` | `1536` | New runs wait below this much free memory: the lower of the host's `MemAvailable` and the server's cgroup headroom (`memory.max` − `memory.current` + `inactive_file`). |
| `PINGU_MEM_CGROUP` | the server's own cgroup | cgroup v2 directory whose headroom the memory check reads; empty turns the cgroup check off. |
| `PINGU_RUN_MEM_MB` | `500` | Memory counted for each run started within the last `PINGU_RUN_MEM_WINDOW_S` seconds, before it has allocated. |
| `PINGU_RUN_MEM_WINDOW_S` | `90` | How long a started run is counted against the memory check. |
| `PINGU_RUN_TIMEOUT_MS` | two hours | |
| `PINGU_LIVE_INPUT` | `1` | Messages sent mid-run go into the running bot. |
| `PINGU_RESUME_INTERRUPTED` | `1` | Continue runs a restart cut off. |
| `PINGU_OWNER_FLAG_BOTS` | `*` (every bot) | Bots whose threads may flag the owner's Inbox. Set it to the lead bot and any other bot's flag (`NEEDS_OWNER`, `FAILED:`, a question block, a crash, an alert note) becomes an escalation thread with the lead bot instead, which decides whether the owner hears about it. Threads the owner started or wrote in still flag the owner. |
| `PINGU_BATCH_REPORT_BOTS` | the lead bot | Bots whose incoming reports are held and handed over together each hour. |

Also: `PINGU_MEMINFO`, `PINGU_MEM_RETRY_MS`, `PINGU_LIVE_IDLE_MS`, `PINGU_BG_WAIT_CEILING_MS`.

**Stall watchdog:** `PINGU_STALL_WATCHDOG`, `PINGU_STALL_MIN` (20), `PINGU_STALL_BG_MIN` (45), `PINGU_WAIT_LOOP_MIN` (30), `PINGU_LIMIT_STALL_MIN`, `PINGU_STALL_CHECK_MS`, `PINGU_TASKS_TMP`, `PINGU_WATCHDOG_LOG`.

**Usage log:** `PINGU_USAGE_LOG` (state/pingu/usage-runs.jsonl): one JSON line per settled turn with model, effort, account and token usage by billing class.

**Context size:** `PINGU_COMPACT_TOKENS` (150000), `PINGU_RESUME_COMPACT_TOKENS` (150000), `PINGU_RESUME_COMPACT_IDLE_MIN` (60).

**Titles:** `PINGU_GENERATE_TITLES`, `PINGU_TITLE_MODEL` (`claude-haiku-5-5`), `PINGU_TITLE_TIMEOUT_MS`.

## Claude logins

`PINGU_LOGIN_WARN_DAYS` (5) sets when an expiring login raises an alert. `PINGU_TOKEN_DIR`, `PINGU_TOKEN_DAYS` and `PINGU_TOKEN_WARN_DAYS` cover long-lived token seats. Which accounts exist and in what order lives in `accounts.json`, not here. See [ACCOUNTS.md](ACCOUNTS.md).

## Push notifications

`PINGU_APNS_KEY_PATH`, `PINGU_APNS_KEY_ID` and `PINGU_APNS_TEAM_ID` turn push on. Without all three the server stores devices and sends nothing. Timing: `PINGU_PUSH_DELAY_MS`, `PINGU_QUIET_REPLY_MS` (a reply within 10 minutes of your own message is badge-only), `PINGU_PRESENCE_TTL_MS` and `PINGU_PRESENCE_CHECK_MS` (iPhone alerts wait while your Mac is in use), `PINGU_BADGE_DELAY_MS`. Test hosts: `PINGU_APNS_HOST`, `PINGU_APNS_SANDBOX_HOST`. See [APPS.md](APPS.md).

## Voice notes

`PINGU_TRANSCRIBE_CMD` (default `scripts/asr/transcribe.sh`), `PINGU_TRANSCRIBE_TIMEOUT_MS`, `PINGU_VOICE_LEVEL_CMD` (default `scripts/asr/level.sh`; empty turns levelling off). The bundled transcriber runs on the host; `scripts/asr/setup.sh` installs it (about 770 MB) and `scripts/asr/README.md` documents its own `PINGU_ASR_*` keys. Any command that takes an audio file and prints `{"text": "…"}` works.

## Uploads and video

`PINGU_MAX_UPLOAD_BYTES` (default 4 GiB) is the largest chunked upload; `PINGU_MIN_FREE_DISK_BYTES` (default 5 GiB) is the free space on the state volume that must remain after an upload is accepted (otherwise `507`). `PINGU_FFPROBE` and `PINGU_FFMPEG` (defaults `ffprobe` and `ffmpeg` on PATH) are used for video attachments' probe data and poster frames; without them the fields are left out. See [API.md](API.md#chunked-uploads-and-video-server-210).

## Heartbeat and host watch

| Key | Default | Notes |
|---|---|---|
| `QUIET_FROM`, `QUIET_TO` | `22`, `7` | Quiet hours in your zone. Only urgent signals wake the lead bot. |
| `HEARTBEAT_CONFIG` | `<data dir>/heartbeat.json` | Repos to watch and other heartbeat settings. |
| `CHECKS_DIR` | `<data dir>/checks.d` | Your own heartbeat checks. |
| `HEARTBEAT_UNIT_SECS`, `HEARTBEAT_CHECKS_BUDGET`, `HEARTBEAT_CHECKS_MIN_LEFT` | 540, 420, 15 | Time budget for checks. |
| `HEARTBEAT_STALE_MIN` | `120` | The host watch raises an alarm when the heartbeat hasn't run for this long. |
| `MIN_AVAIL_MB`, `CRIT_AVAIL_MB` | 2048, 1024 | Free memory that wakes the lead bot, and the urgent level. |
| `MIN_DISK_FREE_GB`, `MAX_SWAP_PCT` | 15, 80 | Free disk on `/` and swap use that raise an alarm. |
| `WATCH_REMOTES` | | Other machines the host watch reads over ssh each run, report-only, as `Name=ssh-target` pairs separated by spaces (`Anton=anton`). Same thresholds; alerts name the machine. |
| `REMOTE_MIN_DISK_FREE_GB`, `REMOTE_REPEAT_MIN` | `MIN_DISK_FREE_GB`, 360 | Free disk on a remote's `/` that raises an alarm, and how often the same kinds of remote problem repeat. An unreachable remote alerts once per outage. |
| `CLEANUP_BELOW_GB` | `25` | `host-cleanup.sh` runs once a day, and hourly while free disk is below this. |
| `USAGE_CMD` | `scripts/usage.mjs` | The command that writes the heartbeat's daily usage line. |
| `QMD_IDLE_MAX_MB`, `QMD_HARD_MAX_MB` | 1500, 3600 | When the host watch restarts a bloated qmd. |
| `QMD_TIGHT_MIN_MB`, `QMD_BUSY_PCT`, `QMD_COOLDOWN_MIN`, `QMD_UNIT` | 800, 50, 30, `qmd-mcp.service` | Under tight memory the host watch restarts qmd when it is the biggest process and above the first value; it counts qmd as busy above the second (CPU % of one core); restarts are at least the third value apart in minutes; the last is the systemd user unit to restart (skipped when it does not exist). |
| `USAGE_PROJECTS`, `USAGE_DB`, `USAGE_LIMITS` | | Inputs for `scripts/usage.mjs`. |

`NOTICE_CONFIG` points the noticer at a config other than `<data dir>/notice.json`.

## Deploys

`PINGU_DRAIN_MAX_MIN` (10), `PINGU_DRAIN_TIMEOUT_ACTION` (`deploy` or `abort`), `PINGU_DRAIN_POLL_SECONDS`, `PINGU_DEPLOY_STATE`, `PINGU_DEPLOY_API`. See [OPERATIONS.md](OPERATIONS.md).

## Apps

`PINGU_APPLE_TEAM_ID`, `PINGU_BUNDLE_PREFIX`, `PINGU_DEFAULT_SERVER_URL` and `PINGU_COPYRIGHT` go into the apps' `Config/Local.xcconfig`. `PINGU_BUILD_HOST`, `PINGU_IOS_BUNDLE`, `PINGU_IOS_DEVICE`, `PINGU_ASC_ENV` and `PINGU_TESTFLIGHT_TESTER` drive `scripts/deploy-apps.sh` and `scripts/testflight-setup.sh`. See [APPS.md](APPS.md).

## Other files in the data dir

Config that isn't a single value lives in JSON next to `pingu.env`:

| File | What |
|---|---|
| `bots.json` | Your bots: name, model, effort, emoji. [BOTS-ROLES-SKILLS.md](BOTS-ROLES-SKILLS.md) |
| `schedules.json` | Routines. [ROUTINES.md](ROUTINES.md) |
| `accounts.json` | Claude logins in order of preference. [ACCOUNTS.md](ACCOUNTS.md) |
| `businesses.json` | Business ids and labels for question cards. |
| `heartbeat.json` | Repos the heartbeat watches, health URLs. [ROUTINES.md](ROUTINES.md) |
| `notice.json` | What the noticer watches. [KNOWLEDGE.md](KNOWLEDGE.md) |
| `skills-hidden.txt` | Skills hidden from bot runs, one name per line. |
