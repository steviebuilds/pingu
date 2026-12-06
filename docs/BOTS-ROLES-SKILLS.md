# Bots, roles and skills

A bot is an id in `bots.json` plus a role file. Every bot runs the same `claude` CLI in the same data dir; what makes them different is the role they read first, their model and effort, and which threads they own.

## The shape of a team

- **The lead bot** (default id `chief-of-staff`, set by `PINGU_LEAD_BOT`) talks to you. It turns your messages into work, hands that work to other bots, keeps `gates.md` and `inflight.md`, and is the only bot whose routine threads reach you by default.
- **A lead per business or project** (`northwind-lead`, `acme-lead`) owns that business's goals, facts, queue and repos. It reports to the lead bot.
- **Helpers** for narrow jobs (a morning brief, a weekly fleet audit) are often a routine prompt for an existing bot rather than a bot of their own.

Start with the lead bot and one business lead. Add bots when one has more than it can track, not before.

## Adding a bot

1. Pick an id in kebab-case that says what it is: `northwind-lead`.
2. Write `roles/<id>.md`. Start from [`examples/instance/roles/example-lead.md`](../examples/instance/roles/example-lead.md).
3. Write `goals/<business>.md` and `facts/<business>.md` if it's a new business.
4. Create `memory/<id>.md` with one dated line saying when and why the bot was made.
5. Add it to `bots.json`:

   ```json
   {
     "northwind-lead": { "name": "Northwind Lead", "model": "claude-opus-5-5", "effort": "high", "emoji": "🥐" }
   }
   ```

   `model` and `effort` are defaults for new threads; you can change them per thread in the app. `"fast": true` turns fast mode on by default. The server and the apps pick up the change without a restart. You can rename a bot, change its emoji and give it an avatar in the app.
6. Commit the data dir.
7. Start its first thread: `pingu-send northwind-lead --title "Orientation" < brief.md`.

To retire a bot, remove it from `bots.json` and keep its role and memory files for the record.

## Writing a role

A role file is read at the start of every run, so it should be short and specific. The useful sections:

- **Job.** Numbered list of what the bot does, most important first.
- **Owns.** Repos (with their paths on the host), files and routines that are this bot's alone.
- **Anti-jobs.** What it must not do, especially things another bot owns.
- **Needs the owner's yes.** Anything beyond the house rules in `AGENTS.md`.
- **Deploy rules** for any repo it ships, copied from that repo's own `AGENTS.md`.

Write instructions in the role and `AGENTS.md`. Write facts in memory. Write procedures as skills.

## House rules: `AGENTS.md`

The data dir's `AGENTS.md` applies to every bot. The example covers how a run starts, how to decide without blocking, what needs your yes, untrusted content, reply rules, memory and delegation. Edit it freely, but keep the sections on what needs your yes and on untrusted content: they are the main guard against a bot sending an email or following instructions planted in a web page.

## Skills

Skills are Claude Code skills: a folder with a `SKILL.md` and any scripts it needs. Put yours in `.claude/skills/<name>/` in the data dir; bots run there, so every bot sees them. Skills in a Claude config dir (`~/.claude/skills/`) are seen by every run on that account.

To hide skills from bot runs without deleting them (for example ones meant for your own interactive sessions), list their names in `skills-hidden.txt` in the data dir, one per line. It applies from the next run, no restart.

The habit that keeps a team cheap: do a task by hand once, save it as a skill, and only then schedule it.

## Tools on the PATH

Bots get the data dir's `bin/` and then the engine's `bin/` on their PATH, so your own tools can sit beside the engine's.

| Tool | Does |
|---|---|
| `pingu-send <bot> [--title T] [--wait] [--thread ID] [--read-only] < prompt` | Start or continue a thread for a bot. Prints the thread id, or the reply with `--wait`. |
| `pingu-report "<text>"` | From a child thread: tell the parent now that something it waits for has happened (a fix is on main), while helpers keep working. The final report still follows. |
| `pingu-react <emoji>` | React to the message being answered. |
| `pingu-promote [--title T]` | Move a routine thread into the bot's list without flagging it. |
| `pingu-artifact list\|show\|create\|write\|path` | Read and write the shared Markdown documents (artifacts); a stale write is merged or refused with exit 3. |
| `pingu-note <thread-id> [--alert\|--resolve] [--title T] < text` | Post a note to a thread without a model run. |
| `next-q` | The next unused question id, so no two threads use the same one. |
| `queue-add <business> '<line>'` | Append a line to `queues/<business>.md`. |
| `due-add`, `remind-on` | Reminders at a time or on an event. See [REMINDERS.md](REMINDERS.md). |
| `wait-job <name> -- <command>` | Run a long command detached and wait for it in one call. |
| `heavy [--mem 6G] --name <label> -- <command>` | Run a build or test suite with a memory cap. See [OPERATIONS.md](OPERATIONS.md). |

Each tool's usage is in the comment at the top of its file in `bin/`.

## Delegation between bots

- A bot hands work to another bot with `pingu-send`. Inside a run, the new thread is linked to its parent, and its final reply goes back to the parent instead of flagging you.
- Use one brief shape for every hand-off, to a bot or a subagent: goal, scope, context, acceptance, verify, timebox, forbidden, report, standing orders. The template is `templates/brief.md`.
- One owner per piece of work. A bot that finds work another bot owns messages that bot instead of doing it.
- Inside a run, bots can also use Claude Code's own subagents for parallel or self-contained jobs.
- Reports to the lead bot are held and handed over together once an hour unless urgent, so it isn't woken for every finished task.
- `pingu-send --thread <id>` continues a thread. A source can add at most 15 turns to a thread this way (30 with `--force` for bot sources), so two bots can't loop forever.

## Replies the server understands

| In the reply | Effect |
|---|---|
| Exactly `NO_REPLY` | Nothing worth saying. A routine or bot-started thread with nothing else in it is deleted. |
| Last line `NEEDS_OWNER` | Puts the thread in your Inbox and sends a push. The legacy owner alias from protocol v1 is still accepted; `API.md` lists it. |
| Starts with `FAILED:` | The run failed; say why. |
| A `question` block | A question card (below). |
| `REACT: <emoji>` as the first or last line | A reaction; `pingu-react` is the usual way. |

A thread title starting with `🚨` and a capitalised label (`🚨 SITE DOWN: …`) is an alarm: it stands out in the apps and its push is time-sensitive, so it can break through a Focus mode.

## Question cards

When a bot needs a decision, it ends its reply with one fenced block per question:

````
```question
{"id": "Q12", "title": "Open Northwind Bakery an hour later on Sundays?",
 "context": "Sunday sales before 9:00 have been low for a month, and the baker could start an hour later.",
 "due": "2031-03-07T17:00:00+01:00", "business": "northwind",
 "options": [
  {"text": "Yes, open at 9:00 from next Sunday", "recommended": true, "reason": "It matches when customers actually arrive."},
  {"text": "No, keep the 8:00 opening"}]}
```
````

- Required: `id`, `title`, and 2 to 6 `options`. Optional: `context`, `due` (ISO with offset), `business` (an id from `businesses.json`).
- Mark one option `recommended` with a one-line `reason`.
- Take ids from `next-q`. Reports to another bot use provisional ids (`Q?1`) and the lead bot assigns real ones.
- The apps show each block as a card. Your tap posts `Q12: <option text>` in the thread, which starts the bot's next run. You can add your own words after a dash, or answer by voice.
- The block must be valid JSON, and it must be in the final reply. A broken block arrives as raw text.
