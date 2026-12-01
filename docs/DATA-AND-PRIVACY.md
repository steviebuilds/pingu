# Data and privacy

Pingu keeps code and your information in two separate directories. The engine is this public repo and holds no personal data. The data dir is yours: it holds everything your bots know, it is its own private git repository, and nothing in it is ever needed by the engine's git history.

| | Engine | Data dir |
|---|---|---|
| What | `server/`, `apps/pingu/`, `bin/`, `scripts/`, `docs/`, `examples/instance/` | Roles, memory, goals, facts, queues, reports, `gates.md`, `inflight.md`, `preferences.md`, `bots.json`, `schedules.json`, `accounts.json`, `businesses.json`, `heartbeat.json`, `notice.json`, `checks.d/`, your own scripts, tools and skills, `pingu.env`, `state/`, `secrets/` |
| Where | Any checkout. Code finds itself from its own path. | `$PINGU_DATA_DIR`, else `$PINGU_CREW_DIR` (old name), else the data dir a tool was called from through a symlink (see below), else `~/.pingu` |
| Git | This public repo | A private repo of its own. `state/`, `secrets/`, `pingu.env` and `crew.env` are gitignored. |
| Secrets | Never | Only in untracked files: `pingu.env` (mode 0600) and `secrets/` (mode 0700) |

Run `pingu paths` to see which engine and data dir a shell resolves to.

The third rule is for data dirs that keep compatibility symlinks (for example `bin/` or `scripts/` entries pointing into the engine): a tool run through such a link looks one and then two folders above the link's own location (the link itself is not followed), and uses the first that holds `pingu.env` or `crew.env`. `pingu paths` says which rule applied.

## Why two directories

- You can update the engine with `git pull` without merging anyone's memory files.
- You can send a pull request without your customers' names ending up in it.
- Your data dir can be backed up, diffed and rolled back with git, and read by any tool that reads markdown.
- Bots run with the data dir as their working directory, so what they can see by default is your information and the tools on their PATH, not the engine's source.

The data dir path is resolved with `realpath` before use. Claude Code stores session transcripts by working directory, so moving the data dir breaks the resume of open threads. If you must move it, leave a symlink at the old path.

## What goes where in the data dir

| Path | Holds | Committed |
|---|---|---|
| `AGENTS.md` | House rules every bot follows | Yes |
| `roles/<bot>.md` | One file per bot: its job, what it must not do | Yes |
| `memory/` | `USER.md` (facts about you), `MEMORY.md` (facts every bot needs), `<bot>.md` (a bot's own notes), `daily/YYYY-MM-DD.md` (what happened) | Yes |
| `goals/`, `facts/`, `queues/` | Objectives, current facts and buffered findings per business | Yes |
| `reports/` | Longer write-ups bots produce | Yes |
| `preferences.md`, `gates.md`, `inflight.md` | Standing orders, open questions, delegated work | Yes |
| `*.json` | Bots, routines, accounts, businesses, heartbeat and noticer config | Yes (`accounts.json` holds paths and names only, no tokens) |
| `bin/`, `scripts/`, `checks.d/`, `.claude/skills/` | Your own tools, checks and skills | Yes |
| `pingu.env` | Config, including keys and tokens | **No**, mode 0600 |
| `secrets/` | Key files (`.p8`, service-account JSON, cookies) | **No**, mode 0700 |
| `state/` | Thread database, attachments, logs, locks, the search index | **No** |

[KNOWLEDGE.md](KNOWLEDGE.md) goes through the knowledge folders in detail.

## How secrets stay out of git

1. **Gitignore.** `pingu init` copies `examples/instance/.gitignore` into the data dir. It ignores `state/`, `secrets/`, `pingu.env`, `crew.env`, `*.p8` keys, `node_modules/`, `__pycache__/`, worktrees under `.claude/worktrees/`, and images, videos, crash logs and `raw/` folders under `reports/`. Check it before your first commit: `git -C ~/.pingu status --ignored`.
2. **File modes.** `pingu.env` is written 0600 and `secrets/` 0700, readable only by the user the server runs as. Keep it that way: `chmod 600 ~/.pingu/pingu.env; chmod 700 ~/.pingu/secrets`.
3. **One place for each secret.** Point config keys at files in `secrets/` (for example `PINGU_APNS_KEY_PATH=~/.pingu/secrets/AuthKey_ABC123DEFG.p8`) instead of pasting keys into memory files, roles or threads. Tell your bots the same in your `AGENTS.md`; the example one already does.
4. **Claude logins stay in Claude's own config dirs** (`~/.claude`, `~/.claude-work`, …), outside both repos. Long-lived tokens go in `PINGU_TOKEN_DIR` (default `~/.config/pingu/claude-tokens`, folder 0700, files 0600). See [ACCOUNTS.md](ACCOUNTS.md).
5. **The leak guard** (below) checks every engine commit.

## The leak guard

`tools/leak-guard.sh` scans files for things that should never be in the public engine:

- email addresses outside `example.com`, `example.org`, `example.net` (and their subdomains), `users.noreply.github.com` and the reserved TLDs `.test`, `.invalid`, `.localhost` and `.example`. Names that end in an image or PDF extension, such as `icon@2x.png`, are not treated as addresses
- home directory paths (`/home/<user>`, `/Users/<user>`) other than the example users listed in the allowlist, such as `/home/alex`
- Tailscale MagicDNS machine names (`*.ts.net`) and Tailscale IP addresses (`100.64.0.0/10`)
- phone numbers in international format
- Apple team IDs in `DEVELOPMENT_TEAM` or `TeamID` settings
- private keys

```
tools/leak-guard.sh --staged     # what you are about to commit (the pre-commit hook runs this)
tools/leak-guard.sh --all        # every tracked file (CI runs this)
tools/leak-guard.sh docs/ server/app.mjs
```

Give it a mode or paths, not both. A finding prints as `file:line: rule (abc***)`, with the match masked to its first three characters. Exit codes: 0 clean, 1 findings, 2 a usage error or an unusable denylist. Binary files are skipped. With `--staged`, any image you stage is listed so you can check it by eye.

Generic patterns can't know your customers' names. Keep a **private denylist**: one case-insensitive extended regular expression per line, `#` for comments. List your businesses, customers, staff, family and anything else that must never leave the data dir. The guard reads it from the file named by `PINGU_LEAK_DENYLIST`, else `leak-denylist.txt` in your data dir, and adds any lines in the environment variable `LEAK_DENYLIST`. A denylist hit prints `file:line: denylist` and never the pattern. The file lives in your data dir, so the list itself is never published. If `PINGU_LEAK_DENYLIST` names a file that is missing, or a pattern is invalid, the guard exits 2.

CI runs the guard with `LEAK_DENYLIST` set from a repository secret of the same name, when you have added one, and also runs gitleaks over the history and the working tree.

To accept a deliberate fake (a test fixture, a documented example), add the exact string to `tools/leak-allowlist.txt`: one literal per line, `#` for comments, optionally scoped as `path-glob :: literal`. A finding is ignored when its text sits inside an allowed literal that appears on the same line. Keep entries narrow, because each one is a hole in the guard. `PINGU_LEAK_ALLOWLIST` points the guard at another allowlist file.

Turn the hook on once per clone:

```
git config core.hooksPath .githooks
```

## Backups

The data dir is a git repo, so back it up by giving it a **private** remote and pushing:

```
cd ~/.pingu
git remote add origin https://github.com/alex/pingu-data.git   # a private repo
git push -u origin main
```

Bots commit their memory and notes as they work; push on a timer or from a routine if you want offsite copies. `state/` is not in git. To keep thread history too, copy `state/pingu/pingu.db` with `sqlite3 state/pingu/pingu.db ".backup /path/to/pingu.db"` while the server runs, and `state/attachments/` alongside it.

Never make the data dir's remote public, and never add it as a remote of the engine.

## Never commit to the engine

- anything from your data dir: roles, memory, goals, facts, queues, reports, JSON config
- `pingu.env`, `crew.env`, `.p8` keys, service-account files, tokens, cookies
- real names, emails, phone numbers, hostnames, tailnet names, IP addresses, Apple team IDs or bundle IDs
- screenshots that show real threads (use made-up data)
- `apps/pingu/Config/Local.xcconfig` (gitignored)

If something slips through, rewrite the commit before you push. Once pushed, treat the secret as public: rotate it, then clean the history.

## What leaves the host

- Each bot run sends its prompt and the files it reads to Anthropic through the `claude` CLI, under your own account and Anthropic's terms.
- Push alerts go through Apple's APNs: the bot's name, the thread title, the start of the reply and any question card's text.
- Voice notes are transcribed on the host by default (`scripts/asr/`); no audio leaves it.
- Tools your bots use (GitHub, email, MCP servers) send what you let them send.

Pingu itself has no telemetry and no hosted service.
