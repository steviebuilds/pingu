# Setup

From nothing to a running Pingu you can message from your phone. The host is the always-on machine the server runs on: a small Linux server or VPS, or a Mac that stays awake.

## Read this first

- **Bots have full shell access.** Every run is the unmodified `claude` CLI with `--dangerously-skip-permissions`, as the user the server runs as. A bot can read, change and delete anything that user can. Run Pingu as a dedicated user, or on a machine that holds nothing else you care about, and give that user only the credentials your bots need.
- **Only you can reach it.** The server listens on `127.0.0.1`. Tailscale Serve is the only way in, and only for the Tailscale logins in `PINGU_ALLOWED_LOGINS`.
- **Bring your own Claude subscription.** Anthropic's terms allow the unmodified CLI with your own login. Don't run bots for other people on your seats; multi-account rotation is for seats you own. Usage from `claude -p` draws on your plan's Agent SDK credit.
- Pingu is not affiliated with Anthropic. The MIT licence covers the code, not the Pingu name or logo.

## Prerequisites

| Tool | Why |
|---|---|
| Node 22.13 or later | The server uses the built-in `node:sqlite`. |
| pnpm (optional) | Runs the server's tests with `pnpm test`; `npm test` in `server/` does the same. `pingu init` warns when it is missing. |
| git, jq, curl | Scripts and tools. |
| Claude Code (`claude`) | Every bot run. Logged in at least once. |
| systemd user services (Linux) or launchd (macOS) | Keeps the server and timers running. |
| Tailscale | Reaches the server from your devices. |
| ffmpeg (optional) | Voice notes. |

On Linux, let your user's services run while you are logged out:

```
sudo loginctl enable-linger "$USER"
```

## 1. Get the engine

```
git clone https://github.com/steviebuilds/pingu.git ~/pingu
cd ~/pingu
git config core.hooksPath .githooks   # only if you will commit to the engine
```

## 2. Log in to Claude

```
claude          # then /login, then /exit
```

For a second seat, give it its own config dir: `CLAUDE_CONFIG_DIR=~/.claude-work claude`. [ACCOUNTS.md](ACCOUNTS.md) explains seats and rotation.

## 3. Create your data dir

```
bin/pingu init
```

`pingu init` checks the prerequisites, copies `examples/instance/` to `~/.pingu` (or `--data-dir DIR`), and asks for:

- your name (`PINGU_OWNER_NAME`)
- your time zone and city (`PINGU_TZ`, `PINGU_CITY`)
- your Tailscale login (`PINGU_ALLOWED_LOGINS`)
- the lead bot's id (`PINGU_LEAD_BOT`, default `chief-of-staff`)
- your Claude config dirs

It writes `pingu.env` (mode 0600) and `accounts.json`, runs `git init` in the data dir with a first commit, installs the server unit (`pingu-server`) and the routine timers (`pingu-*`), starts the server and prints a health check.

| Option | Meaning |
|---|---|
| `--data-dir DIR` | Where to create the data dir. The default is `$PINGU_DATA_DIR`, else `$PINGU_CREW_DIR` (the old name), else `~/.pingu`. |
| `--yes` | Ask nothing. Answers come from `PINGU_OWNER_NAME`, `PINGU_TZ`, `PINGU_CITY`, `PINGU_ALLOWED_LOGINS`, `PINGU_LEAD_BOT`, `PINGU_HOST_NAME` and `PINGU_CLAUDE_CONFIG_DIRS` (comma separated), else defaults. |
| `--no-install` | Write the files only. Install later with the steps under Manual setup. |
| `--dry-run` | Show what it would do and write nothing. |
| `--force-merge` | Use a data dir that is not empty. Files that already exist are kept, never overwritten. |

Without `--force-merge`, `pingu init` refuses to write into a data dir that isn't empty.

With `--yes`, the Claude config dirs come from `PINGU_CLAUDE_CONFIG_DIRS`, else `$CLAUDE_CONFIG_DIR`, else `~/.claude`. Without it, `pingu init` suggests the same list and asks. If it can find your Tailscale login (`tailscale status`), it offers that for `PINGU_ALLOWED_LOGINS`; set `PINGU_TAILSCALE_BIN` when the binary is not called `tailscale` or is not on the PATH.

## 4. Publish it on your tailnet

```
sudo tailscale serve --bg --https=7470 http://127.0.0.1:7470
tailscale serve status
```

The app's server address is `https://<the host's MagicDNS name>:7470`, as printed by `tailscale serve status`. MagicDNS and HTTPS certificates must be on for your tailnet (Tailscale admin console, DNS page).

## 5. Check it

```
bin/pingu doctor
curl -s http://127.0.0.1:7470/api/health
```

`pingu doctor` re-runs the install checks and prints one line per check, with the fix for each problem. It exits 1 when a check fails; warnings do not fail it.

| Option | Meaning |
|---|---|
| `--data-dir DIR` | Check another data dir. |
| `--no-service` | Skip the unit, timer, linger and health checks. Use it in CI, or on a data dir you have not installed yet. |
| `--json` | Print the results as JSON. |

`pingu paths` shows the engine checkout, the data dir and why it was chosen, the config file and the unit names (`--json` for scripts). `pingu version` shows the engine version and the server version. `pingu search` is covered in [KNOWLEDGE.md](KNOWLEDGE.md).

## 6. Send the first message

Install the Mac or iPhone app ([APPS.md](APPS.md)), enter the server address on first launch, and write to your lead bot. Its first job is to read `AGENTS.md`, its role file and your memory files, so fill in `memory/USER.md` and one file in `goals/` before you expect useful work.

From the host you can also start a thread without the app:

```
echo "Say hello and list the files you can see." | bin/pingu-send chief-of-staff --title "First run" --wait
```

## 7. Make it yours

1. Edit `~/.pingu/AGENTS.md`: the house rules. Keep the safety sections.
2. Write `memory/USER.md` and a `goals/<business>.md` for each business.
3. Add a lead bot per business: [BOTS-ROLES-SKILLS.md](BOTS-ROLES-SKILLS.md).
4. Add routines and heartbeat checks: [ROUTINES.md](ROUTINES.md).
5. Add a private remote to the data dir for backups: [DATA-AND-PRIVACY.md](DATA-AND-PRIVACY.md).

## Manual setup

What `pingu init` does, by hand, if you'd rather see each step (Linux shown):

```
export PINGU_DATA_DIR=~/.pingu
mkdir -p "$PINGU_DATA_DIR" && cp -R examples/instance/. "$PINGU_DATA_DIR/"
cd "$PINGU_DATA_DIR"
cp pingu.env.example pingu.env && chmod 600 pingu.env    # set PINGU_OWNER_NAME, PINGU_TZ, PINGU_ALLOWED_LOGINS
cp accounts.example.json accounts.json                   # one entry per Claude config dir
mkdir -m 700 secrets
git init && git add -A && git commit -m "My Pingu"
cd ~/pingu
(cd server && npm test)
scripts/install-server.sh --enable
scripts/install-timers.sh
```

`scripts/install-server.sh --print` shows the unit before it is written. `--enable` also starts it now and at login (`systemctl --user enable --now pingu-server`, or `launchctl bootstrap` on macOS). On macOS the install scripts write launchd agents instead of systemd units.

After the first install, deploy engine updates with `scripts/deploy-server.sh`, not a plain restart: it waits for running bots to finish and rolls back if the new server is unhealthy. See [OPERATIONS.md](OPERATIONS.md).

## Uninstall

```
systemctl --user disable --now pingu-server 'pingu-*.timer'
sudo tailscale serve --https=7470 off
```

The data dir stays where it is. Delete it only when you are sure you have a copy.
