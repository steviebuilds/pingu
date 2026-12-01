# Claude accounts

Every bot run uses the `claude` CLI logged in to a Claude subscription you own. `accounts.json` in the data dir lists your logins in order of preference; the server picks one for each run and moves to the next when one hits its limit.

## Terms

- Bring your own subscription. Anthropic's terms allow the unmodified CLI with your own login, which is all Pingu runs.
- Don't run bots for other people on your seats, and don't share a Pingu install with people who aren't on your plan. Rotation is for seats that are yours, such as several seats on your own team plan.
- Usage from `claude -p` draws on your plan's Agent SDK credit, as any scripted use of the CLI does.
- Pingu never asks for API keys and removes `ANTHROPIC_API_KEY` and similar variables from every run, so runs always use a subscription login.

## One account

`pingu init` sets this up. By hand: log in once with the default config dir, and list it.

```
claude          # /login, then /exit
```

```json
{
  "pool": [
    { "name": "main", "plan": "max", "configDir": "~/.claude", "enabled": true }
  ]
}
```

`pingu doctor` checks that every enabled `configDir` in `pool` has a login.

## More than one seat

Give each seat its own config dir and log in to each:

```
CLAUDE_CONFIG_DIR=~/.claude-team2 claude      # /login as the second seat
```

```json
{
  "pool": [
    { "name": "team1", "plan": "team", "group": "team", "configDir": "~/.claude-team1", "enabled": true },
    { "name": "team2", "plan": "team", "group": "team", "configDir": "~/.claude-team2", "enabled": true },
    { "name": "personal", "plan": "max", "configDir": "~/.claude", "enabled": true, "note": "Last resort" }
  ]
}
```

| Field | Meaning |
|---|---|
| `name` | Short id, used in logs and alerts. |
| `configDir` | The `CLAUDE_CONFIG_DIR` runs use for this seat. |
| `enabled` | `false` takes the seat out. |
| `group` | Seats with the same group form one tier. |
| `plan`, `email`, `note` | For you and the alerts. |
| `switchBy` | Stop using the seat on this date (for a plan you've cancelled). |
| `onlyFor` | Limit the seat to some bots. |

One key sits beside `pool`, not inside a seat: `"cooldownMinutes": 60` sets how long a limit error benches a seat when the CLI gives no reset time (default 60).

The server reads `accounts.json` on every run; no restart needed. The file holds paths and names only. Logins stay in each config dir's own credentials file.

## How a seat is chosen

- **Tiers** follow `pool` order. Seats with the same `group` are one tier; any other seat is a tier of its own.
- **Least used first** within a tier. Every run records the seat's plan use from the CLI (the 5-hour and 7-day windows and when they reset) in `state/usage-limits.json`. `node scripts/usage.mjs` shows it, and the heartbeat flags a seat at 80% of a window once per reset.
- **90% skip.** A seat at 90% of a window is passed over until the window resets, and only tried when nothing else is left. Seats with a `switchBy` date are used up to their real limit.
- **Threads stay put.** A thread keeps its seat while that seat is in the first tier with room. When it has to move, its conversation is copied to the new config dir so `--resume` still works.
- **Limit errors** ("usage limit", HTTP 429 and similar) cool the seat until its reset time (`state/accounts.json`) and retry the run on the next seat.
- **Transient errors** (overloaded, timeouts, 5xx) don't rotate.

## Dead and expiring logins

A CLI login's refresh token lasts about 28 days, and refreshing doesn't extend it, so each seat needs a fresh sign-in roughly monthly.

- The server reads each seat's expiry and warns `PINGU_LOGIN_WARN_DAYS` (5) and 2 days ahead, in one `🚨 CLAUDE LOGIN EXPIRING` thread.
- When a run fails with an expired session, the seat is benched (`login: true` in `state/accounts.json`), runs move on, and a `🚨 CLAUDE LOGIN EXPIRED` thread tells you which seat to fix.
- The heartbeat probes benched seats with one small call (`POST /api/accounts/probe`) and clears the bench when it passes.
- Fix it in the app: the banner's **Re-sign-in** runs the CLI's login on the host and takes the code you paste. Or on the host: `CLAUDE_CONFIG_DIR=<configDir> claude /login`, using the seat's `configDir` from `accounts.json`. The alert thread shows this command with `ssh -t <host>` in front.
- Don't trust `claude auth status` for this: it reports a dead login as logged in.

## Long-lived token seats (optional)

`claude setup-token` makes a token that lasts a year instead of about 28 days. It has inference scope only, so the seat loses claude.ai connectors (bots don't use them).

1. Run `claude setup-token` in a throwaway config dir (`CLAUDE_CONFIG_DIR=$(mktemp -d) claude setup-token`), signing in as the seat.
2. Save it as `<PINGU_TOKEN_DIR>/<name>.env` (default `~/.config/pingu/claude-tokens/`, folder 0700, file 0600):

   ```
   CREATED=2026-03-01T10:00:00Z
   CLAUDE_CODE_OAUTH_TOKEN=sk-ant-oat01-…
   ```

The server reads the file on every run, so the seat switches at its next run; delete the file to go back to the normal login. A file readable by group or others is ignored. The server hands the token to the CLI over an inherited socket, not an environment variable, so a bot's shell doesn't see it in its environment. Warnings come 30, 14 and 3 days before `CREATED` plus `PINGU_TOKEN_DAYS` (365).

## What the lead bot does

The example lead-bot role covers this: note each rotation in the daily log, tell you when every seat is cooling (with the earliest reset), and never retry in a loop. To take a seat out by hand, set `"enabled": false`, or give it a `coolingUntil` time in `state/accounts.json`.
