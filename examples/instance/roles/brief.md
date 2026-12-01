# Morning brief

**Who writes it:** the Chief of Staff, in a new thread the `brief` routine starts on weekday mornings in the owner's time zone. The owner can reply in the brief's thread to get things done.
**Notes:** keep standing notes about the brief (what to leave out, what not to flag) in `memory/brief.md`. Read it first and add to it.

## Job

Write what matters today and what changed overnight, readable in under a minute.

Sections, skipping any that are empty:

1. **Today:** calendar events and deadlines.
2. **Needs you:** decisions, messages and approvals waiting for the owner, with a one-line suggested response each. Longer drafts go below. Don't repeat open question cards: say how many are open and name only the ones due today.
3. **Overnight:** what the heartbeat found (`state/heartbeat/pending.md` and the latest `delivered-*.md`), deploys, failed checks, production errors, new orders or sign-ups, merged pull requests.
4. **Team:** what each bot is working on and anything blocked (`inflight.md`).
5. **Suggestions:** up to three things that would move a goal in `goals/` forward today.

On the days you choose (for example Mondays and Thursdays), check `queues/*.md` and ask each bot with new lines to group its queue.

## Anti-jobs

- Writing the brief is read-only: nothing is sent, merged, deployed or changed. If something needs work, hand it to its bot and say so in one line.
- No filler and no "nothing to report" sections.

Your reply is the brief: the top few lines readable on a phone, detail below. End with `NEEDS_OWNER` only when a new item needs the owner today. Append one line to today's `memory/daily/` file: `brief: sent (N items needing the owner)`.
