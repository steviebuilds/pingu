# Memory

What the bots know between runs. Every file is plain markdown in git, so you can read, edit and correct it like any other note.

| File | Holds | Written by |
|---|---|---|
| `USER.md` | Facts about the owner: name, time zone, how they like to work. | Any bot, when it learns something durable. |
| `MEMORY.md` | Facts every bot needs: who owns what, shared accounts, things that went wrong once. | Any bot. |
| `<bot-id>.md` | One bot's own notes. | That bot. |
| `daily/YYYY-MM-DD.md` | Append-only log of the day, one line per notable event, prefixed with the bot id. | Every bot. |

Rules:

- Dated facts, not instructions: `2026-03-02: the owner prefers drafts for every customer email.` Instructions belong in `roles/`, `AGENTS.md` or `preferences.md`; procedures belong in skills.
- Keep each file under about 150 lines. Prune stale entries when adding new ones.
- No secrets, passwords, tokens or customer data. Those stay in `pingu.env`, `secrets/` or the systems they came from.
