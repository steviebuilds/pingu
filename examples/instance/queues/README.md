# Queues

Buffers for signals and findings, so they're grouped and fixed by root cause instead of one at a time as they arrive.

- One file per business, for example `northwind.md`, `acme.md`, plus `general.md` for anything without a home.
- **Who appends:** the heartbeat (non-urgent signals such as new issues), every bot (bugs, ideas, bad patterns, repeated review comments, customer reports), and the Chief of Staff (anything the owner mentions in passing).
- **Format:** one line under `## New`: `- YYYY-MM-DD source [from: owner|user|bot]: what was seen (link)`. The `from` tag says whose idea it is, so a bot's idea isn't built as if the owner asked for it. Don't fix, reply or group while appending.
- **How to append:** `queue-add <business> '<line>'`. It puts the line at the end of `## New`. Don't append to the end of the file by hand: the end is `## Done`, and lines there are missed when the queue is grouped.
- **Grouping:** the business's bot, twice a week. Move related lines under a `## Group: <root cause>` heading, start one piece of work per group, and note the thread or pull request next to it. Delete noise; move finished groups to `## Done` with a date and prune them after two weeks.
- **Noticer lines:** when a bot fixes, drops or dismisses an `[N-xxxxxx]` line, it also runs `node "$PINGU_ENGINE/scripts/notice/notice.mjs" feedback <id> fixed|ignore|useful`, so the noticer's thresholds can be tuned.
- **Urgent things never wait here:** production down, payments failing, security, a deadline today. Those go straight to the lead bot.

## A queue file

```markdown
# Northwind queue

## New
- 2026-03-02 heartbeat [from: bot]: new issue shop#41, postcode check rejects BT postcodes (https://git.example.org/northwind/shop/issues/41)

## Done
```
