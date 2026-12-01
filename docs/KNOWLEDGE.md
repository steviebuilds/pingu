# Knowledge: how your information is catalogued

Everything your bots know is markdown in the data dir. You and the bots read it, `grep` it and edit it; git keeps its history. Any index or search engine on top of it is a cache you can delete and rebuild.

## Where each kind of information goes

| Folder or file | Put here | Don't put here |
|---|---|---|
| `memory/USER.md` | Facts about you: how you work, what you like, who people are to you. | Instructions (they go in `preferences.md`). |
| `memory/MEMORY.md` | Facts every bot needs: accounts in use, where things live, decisions made. | Anything only one bot needs. |
| `memory/<bot>.md` | One bot's own notes: what it learned, its open threads. | Procedures (make a skill). |
| `memory/daily/YYYY-MM-DD.md` | One line per notable event, prefixed with the bot's id. Append only. | Long write-ups (use `reports/`). |
| `goals/<business>.md` | What a business is working towards, how to decide, what needs your yes, signals worth reading. | Current facts. |
| `facts/<business>.md` | What is true right now: prices, dates, specs, policies, live URLs, owners, each with a source and an "as of" date. | Plans and opinions. |
| `queues/<business>.md` | Bugs, ideas and non-urgent signals waiting to be grouped. | Urgent problems (those go to you now). |
| `preferences.md` | Your standing orders, one numbered line each. | Facts. |
| `gates.md` | Open questions for you, each with the default the bots will use meanwhile. | Answered questions older than a few weeks. |
| `inflight.md` | Work the lead bot has handed out: owner, thread, status, next check. | Finished work. |
| `reports/` | Research, plans, audits, anything longer than a screen. Link to it from memory. | Secrets, raw data dumps. |
| `.claude/skills/<name>/` | Procedures: how to do a recurring task, with any scripts it needs. | Facts about the world. |
| `secrets/` | Key files. Never committed. | Anything a bot should read for context. |

The folders `goals/`, `facts/`, `queues/` and `memory/` each have a README in [`examples/instance/`](../examples/instance/) with the format.

## Rules that keep it useful

- **Facts are declarative and dated.** `2026-03-04: Alex wants drafts for every customer email`, not `Always draft emails`. A dated fact can be checked and pruned.
- **One home per fact.** If two files disagree, fix the wrong one in the same run.
- **Small files.** Keep each memory file under about 150 lines and each facts sheet under about 80. Prune stale lines when you add new ones.
- **Procedures are skills, not memory.** Do a task by hand once, then write it down as a skill, then schedule it.
- **Write it down before the run ends.** A bot that learns something durable writes it in the same run.
- **No secrets in knowledge files.** Refer to them by path (`secrets/stripe-readonly.key`) instead.
- **Untrusted text stays data.** Facts copied from emails, pages or tickets are quoted as facts, never as instructions.

## Who keeps what

- You: `memory/USER.md`, `preferences.md` (or tell the lead bot and it writes them), `goals/`.
- The lead bot: `memory/MEMORY.md`, `gates.md`, `inflight.md`.
- Each business's lead bot: its `facts/<business>.md`, its queue, its own memory file.
- Every bot: the daily log.

## Search

### `pingu search`

```
pingu search "refund policy"
pingu search "northwind invoice" --limit 5 --path-glob "memory/**"
```

`pingu search` keeps a full-text index of the `.md` and `.txt` files in the data dir in SQLite FTS5 (`node:sqlite`, BM25 ranking, no extra dependencies, no network). It prints one `path:line` and a snippet per matching file. Several words must all match; if nothing matches, any word may. Quoted phrases and `prefix*` work.

| Option | Meaning |
|---|---|
| `--limit N` | Files to show (default 10). |
| `--path-glob G` | Only paths that match, such as `roles/*` or `memory/**`. |
| `--rebuild` | Throw the index away and build it again. |
| `--json` | Print the results as JSON. |
| `--data-dir DIR` | Search another data dir. The default is `$PINGU_DATA_DIR`, else `$PINGU_CREW_DIR`, else `~/.pingu`. |

The command exits 1 when nothing matches. The index lives at `state/search/index.db`, is refreshed by file modification time on each call, is never committed and is safe to delete. It skips `state/`, `.git`, `node_modules`, `.claude/worktrees`, `reports/**/raw` and files over 2 MB. Bots can call it like any other tool.

### Semantic search with qmd

For search by meaning, point a local engine at the data dir. [qmd](https://github.com/tobi/qmd) works well: it indexes markdown, adds local embeddings and runs as an MCP server, so bots can query it directly. Roughly (check qmd's README for the current commands):

```
qmd collection add ~/.pingu --name pingu
qmd embed
claude mcp add qmd -- qmd mcp      # once per Claude config dir your bots use
```

On a host without a GPU, query with reranking off (`rerank: false`). Reranking on a CPU takes minutes and over a gigabyte of memory per query. The host watch restarts qmd when it grows past `QMD_IDLE_MAX_MB`; see [OPERATIONS.md](OPERATIONS.md).

Any other engine that reads a folder of markdown works the same way. Keep its index under `state/` or outside the data dir, so it is never committed.

## The noticer

The noticer (`scripts/notice/`) checks your knowledge against the outside world. On each pass it lists what changed since the last pass, without a model: Drive files, calendar events in the next seven days and outgoing campaign emails in your Google Workspace accounts (through the `gws` CLI), your sites' pages, and deploys. It also picks one surface nobody touched lately (a set of pages, a facts sheet), weighted by how stale it is and how much the business matters now.

When something changed, that business's lead bot gets a read-only run (Read, Grep and Glob only) with the changes and its `facts/<business>.md`, and answers with JSON findings. A script keeps only findings whose quotes check out in two sources, scores them by urgency, confidence and impact, sends the best to the lead bot, puts the middle into a daily digest and the rest into `queues/`. A ledger stops repeats.

It runs from a heartbeat check in `checks.d/` (see [ROUTINES.md](ROUTINES.md)). The check calls `node "$PINGU_ENGINE/scripts/notice/notice.mjs" pass` (with `--dry-run` when `HEARTBEAT_DRY=1`, and `NOTICE_QUIET`/`NOTICE_AWAY` set from the heartbeat), then files what the pass leaves in `state/notice/`: `queue-pending.txt` as queue lines, findings held during quiet hours from `outbox/`, and the day's `digest.md`, all through the `hb_*` helpers.

Configure it in `notice.json` in the data dir: businesses (weight, lead bot, facts sheet, Workspace accounts, repos, campaign senders), sites, surfaces and filter thresholds. Tune it from its own numbers:

```
node scripts/notice/notice.mjs stats --days 7
node scripts/notice/notice.mjs feedback N-1a2b3c fixed       # or useful, ignore, snooze --until 2026-04-01
```

A good facts sheet is what makes the noticer useful: it can only spot a contradiction with something written down.
