# Reminders

Two tools let a bot set something up now and act on it later, without keeping a run open or polling: `due-add` for a time, `remind-on` for an event. Both send a brief to a bot when the moment comes, as a new thread or as a message in an existing one.

You don't usually call them yourself. Tell the lead bot "remind me to chase the Northwind invoice on Friday morning" or "when I get to the office, remind me to post the parcels", and it registers the reminder.

## At a time: `due-add`

```
due-add 2026-03-06T09:00:00+00:00 chief-of-staff - briefs/chase-invoice.md
due-add --until 2026-03-06T12:00:00+00:00 2026-03-06T09:00:00+00:00 northwind-lead thr_abc123 briefs/check-stock.md
due-add --list
```

`due-add [--until <ISO>] <when-ISO> <bot> <thread-id|-> <brief-path> [flags]`

- `<when-ISO>` includes the offset. `-` starts a new thread; a `thr_…` id continues one.
- `--until` sets a window: a step found past it is reported, not sent.
- Flags passed on to the send: `--model`, `--effort`, `--fast`, `--no-fast`, `--force`.

Steps are kept in `state/due.tsv`. The hourly heartbeat sends the ones that are due (`scripts/due-check.sh`), including during quiet hours and away mode, so the resolution is one hour: a step due at 09:00 goes out on the 10:00 heartbeat at the latest.

## On an event: `remind-on`

```
remind-on 'wifi:Office*' chief-of-staff - briefs/post-parcels.md
remind-on --check 'scripts/checks/pr-merged.sh acme/robot-firmware 42' --days 14 acme-lead - briefs/release-notes.md
remind-on --list
```

`remind-on [--days N | --expires <ISO>] <event-pattern> <bot> <thread-id|-> <brief-path> [flags]`

`remind-on --check '<command>' [--timeout <s>] [--days N | --expires <ISO>] <bot> <thread-id|-> <brief-path> [flags]`

- A reminder fires once, then it's done.
- It gives up after 7 days by default (`--days`, at most 30, or `--expires`). At expiry the bot gets a short note instead of the brief.
- Entries live in `state/remind.tsv`. `--list` shows what's pending, with each check's last result.

### Pushed events

An `<event-pattern>` is a glob matched, case-insensitively, against an event key when something calls:

```
scripts/remind-fire.sh '<event-key>'
```

Nothing runs until the event fires. Any script, webhook handler or other machine that can reach the host over ssh can fire events, for example `ssh pingu-box '~/pingu/scripts/remind-fire.sh "deploy:northwind-shop"'`. Events are logged in `state/remind/events.log`.

### Polled checks

For events with no hook, `--check` takes a read-only command. The heartbeat runs pending checks every hour (`scripts/remind-check.sh`, 60 seconds in total, set by `REMIND_BUDGET`). Each check may run for 30 seconds unless you pass `--timeout <s>` (1 to 120). Exit 0 means the event has happened; anything else means not yet. The check also runs once when you register it, so you see straight away whether it works.

Ready-made checks in `scripts/checks/`:

| Check | True when |
|---|---|
| `pr-merged.sh <owner/repo> <number>` | The pull request is merged. |
| `url-ok.sh <url> [text]` | The URL answers with success (and contains the text). |
| `host-online.sh <tailscale-hostname> [--offline]` | A machine is online (or offline) on your tailnet. |
| `email-from.sh <account> <sender> <since-ISO>` | A message from the sender has arrived (Google Workspace, through `gws`). |
| `scripts/laptop-wifi/check-wifi.sh <name-substring>` | The laptop is on a Wi-Fi network whose name contains the text (see below). |

## Wi-Fi events from a Mac laptop

`scripts/laptop-wifi/` turns "remind me when I get to the office" into a pushed event. A small launchd agent on your Mac notices when it joins a different Wi-Fi network and runs, over ssh to the host:

```
scripts/remind-fire.sh "wifi:<network name>"
```

so a reminder registered with `remind-on 'wifi:Office*' …` fires within seconds of you arriving.

If you would rather poll than install an agent, `remind-on --check 'scripts/laptop-wifi/check-wifi.sh Office' …` asks the laptop over ssh on each heartbeat. It needs only `PINGU_LAPTOP_HOST`, and writes what it saw to `state/checks/wifi.log` (`PINGU_WIFI_LOG` changes the path).

Install it from the host:

```
PINGU_LAPTOP_HOST=my-laptop PINGU_SSH_HOST=pingu-box scripts/laptop-wifi/install.sh --dry-run
PINGU_LAPTOP_HOST=my-laptop PINGU_SSH_HOST=pingu-box scripts/laptop-wifi/install.sh
```

It copies `wifi-hook.sh` to `~/.pingu-wifi/` on the laptop (`PINGU_WIFI_DIR` changes the directory) and loads a launchd agent named `<PINGU_BUNDLE_PREFIX>.pingu-wifi-hook` (prefix `local` unless you set it). `--dry-run` prints the agent and the steps without connecting. You need:

- `PINGU_LAPTOP_HOST`: the laptop's ssh alias as the host reaches it, and `PINGU_SSH_HOST`: the host's alias as the laptop reaches it (both can live in `pingu.env`);
- key-based ssh in both directions, which is simplest with both machines on your tailnet.

macOS hides the current network name from unprivileged processes, so the hook reads the most recently joined network from `networksetup -listpreferredwirelessnetworks`. Its log is `~/.pingu-wifi/wifi-hook.log` on the laptop. The installer's header says how to remove it.

## Writing the brief

The brief is a normal prompt file. Write it as if to someone who knows nothing about the conversation it came from: what to do, why, which thread or file it relates to, and what to report. Keep briefs in the data dir (for example `state/briefs/`) so the path is still valid when the reminder fires.
