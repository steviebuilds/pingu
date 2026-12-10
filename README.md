# Pingu

[![CI](https://github.com/steviebuilds/pingu/actions/workflows/ci.yml/badge.svg)](https://github.com/steviebuilds/pingu/actions/workflows/ci.yml)
[![Licence: MIT](https://img.shields.io/badge/licence-MIT-blue.svg)](LICENSE)

Pingu is a team of Claude Code bots that run your businesses' busywork on your own always-on machine. You talk to them through a native Mac, iPhone and Apple Watch app, and everything they know lives in plain files you own.

<p>
  <img src="docs/images/app-mac.png" alt="Pingu on the Mac: threads grouped by bot, an open thread with a question card" width="68%">
  <img src="docs/images/app-iphone.png" alt="Pingu on the iPhone: the Inbox" width="28%">
</p>

```
git clone https://github.com/steviebuilds/pingu.git && cd pingu
claude                                                        # log in, then /exit
bin/pingu init                                                # makes ~/.pingu, installs the server and timers
sudo tailscale serve --bg --https=7470 http://127.0.0.1:7470  # reachable from your devices only
bin/pingu doctor
```

Then build the app ([docs/APPS.md](docs/APPS.md)) and message your lead bot. The full walkthrough is [docs/SETUP.md](docs/SETUP.md).

You need an always-on Linux or macOS machine with Node 22.13+, a paid Claude plan, Tailscale on the host and your devices, and a Mac with Xcode 26 and an Apple developer account to build the apps. There is no App Store build.

**Before you install:** every bot run is `claude --dangerously-skip-permissions`, with full shell access as the user the server runs as. Give Pingu a dedicated user or machine. Bring your own Claude subscription; see [Terms](#terms).

## What you get

- **A thread per job.** Each conversation is a thread backed by one `claude` session, resumed on every reply, so a bot keeps its context for the life of a ticket. Threads are grouped by bot, and an Inbox collects the ones waiting for you.
- **Decisions as one-tap cards.** A bot that needs you ends its reply with a small JSON block. The apps show it as a card with the options and the bot's recommendation, and the iPhone notification carries the options as buttons. The bot carries on with a sensible default until you answer.
- **An hourly heartbeat that costs nothing when nothing happened.** It's a shell script, not a model run. It checks CI on your default branches, failed routines, host memory and disk, customer-facing health checks and any `checks.d/` scripts you add, and wakes the lead bot only when something changed.
- **Routines** from one `schedules.json`: a weekday morning brief, a weekly audit of how the bots work, anything else on a timer. They're installed as systemd timers or launchd agents and follow your time zone when you travel.
- **Noticing.** A model-free feed watches Google Drive, calendars, your sites' pages and deploys. When something changed, the business's lead gets a read-only run to look for contradictions with its facts sheet, and only findings with quotes from two sources reach you.
- **Event reminders.** "Remind me when that PR merges" or "when I get to the office": the bot registers the event with a brief, and the reminder fires once. Arrival comes from a small Wi-Fi hook on a Mac laptop.
- **Push from your own host.** APNs straight from the server with your key. Alarms (`🚨 SITE DOWN: …`) are time-sensitive; a reply that lands within ten minutes of your own message only updates the badge; iPhone alerts wait while you're using the Mac.
- **Voice notes**, transcribed on the host by a local model. No audio leaves the machine.
- **Several Claude seats.** List the seats you own in `accounts.json`. Runs go to the least-used seat, move on when one hits its limit, and keep each thread on its seat. A login that's about to expire raises an alert, and you can sign in again from the app.
- **Bots that hand work to each other.** A lead per business takes briefs from the lead bot, reports back in hourly batches, and can't loop with another bot past a turn cap.

## How it's built

- **Server** (`server/`): Node 22, no npm dependencies, SQLite through `node:sqlite`. It listens on `127.0.0.1:7470`; Tailscale Serve is the only way in, and the caller's Tailscale identity is the authentication. Each run is the unmodified `claude -p` with stream-JSON input and output.
- **Apps** (`apps/pingu/`): SwiftUI for macOS, iOS and watchOS 26. You build and sign them under your own Apple developer account.
- **Two directories.** This repo is the engine and holds no personal data. Your bots' roles, memory, goals, config and secrets live in a separate data dir (`~/.pingu`), which is its own private git repo. A leak guard keeps personal data out of the engine. See [docs/DATA-AND-PRIVACY.md](docs/DATA-AND-PRIVACY.md).

[docs/ARCHITECTURE.md](docs/ARCHITECTURE.md) has the diagram.

## Docs

| | |
|---|---|
| [SETUP](docs/SETUP.md) | Install, first message, manual setup |
| [CONFIGURATION](docs/CONFIGURATION.md) | Every `pingu.env` key, grouped |
| [SHARING](docs/SHARING.md) | Board artifacts and read-only share links for a browser |
| [DATA-AND-PRIVACY](docs/DATA-AND-PRIVACY.md) | Where your data lives, secrets, the leak guard, backups |
| [ARCHITECTURE](docs/ARCHITECTURE.md) | How a message becomes a run and a reply |
| [BOTS-ROLES-SKILLS](docs/BOTS-ROLES-SKILLS.md) | Adding bots, writing roles, skills, question cards |
| [KNOWLEDGE](docs/KNOWLEDGE.md) | How the bots' knowledge is filed, search, the noticer |
| [ROUTINES](docs/ROUTINES.md) | Schedules, the heartbeat, `checks.d`, quiet hours, away mode |
| [REMINDERS](docs/REMINDERS.md) | `due-add`, `remind-on`, Wi-Fi events |
| [APPS](docs/APPS.md) | Building the apps, push, TestFlight |
| [ACCOUNTS](docs/ACCOUNTS.md) | Claude logins and rotation |
| [OPERATIONS](docs/OPERATIONS.md) | Deploys, rollback, memory, disk, logs, backups |
| [API](docs/API.md) | The server's HTTP and SSE API |

## Terms

- Pingu runs the unmodified `claude` CLI with your own login, which Anthropic's terms allow. Usage from `claude -p` draws on your plan's Agent SDK credit.
- Use your own seats. Don't run bots for other people on your subscription; rotation across several accounts is for seats that are yours.
- Pingu is not affiliated with or endorsed by Anthropic. "Claude" and "Claude Code" are Anthropic's trademarks.

## Contributing

Read [CONTRIBUTING.md](CONTRIBUTING.md) before opening a pull request; coding agents should also read [AGENTS.md](AGENTS.md). Report security issues privately as described in [SECURITY.md](SECURITY.md).

## Licence

[MIT](LICENSE). The licence covers the code and docs. The Pingu name and logo are not covered by it.
