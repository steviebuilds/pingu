# Brief template

Use this shape for every hand-off: bot to bot (`pingu-send`) and to subagents. Skip a heading only when it truly doesn't apply.

GOAL: one sentence, the outcome, not the activity.
SCOPE: what's in and what's explicitly out.
CONTEXT: what the receiver can't know: links, thread ids, files, what's been tried, who else is working nearby.
ACCEPTANCE: how we'll know it's done (observable, checkable).
VERIFY: how to prove it in the real app or system (screenshot, API call, logs), not just tests.
TIMEBOX: when to stop and report back even if unfinished. No sleep or poll loops and no repeated "is it done yet?" checks: wait for builds, deploys and check runs with one command that returns when they finish (`wait-job`).
FORBIDDEN: actions not allowed in this task, beyond the house rules.
REPORT: what to send back, and in what shape (outcome first, links, questions with provisional ids `Q?1`). Before reporting, remove any worktree you created once its branch is pushed or merged (`git worktree remove <path>`) and delete scratch files the report doesn't link; `scripts/host-cleanup.sh` sweeps leftovers after two idle days.
STANDING: paste the relevant lines from `preferences.md` word for word.
