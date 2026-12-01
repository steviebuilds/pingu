# Goals

One file per business or area, for example `goals/northwind.md`. Bots read the relevant file before working on that area and use it to decide: work towards the objectives, follow the decision principles, and respect what's allowed and what needs the owner.

- Facts change. If something here is out of date, fix it in the same run and log the change in `memory/daily/`.
- Mark guesses "(inferred, confirm)". Ask the owner about them as question blocks when they matter.
- A repo's own `AGENTS.md` and docs win on technical detail. These files win on priorities.

## A goal file

```markdown
# Northwind Bakery

## Objectives
1. Online orders up to 400 a week by the end of June (now about 250).
2. Same-day dispatch for every order placed before 11:00.

## Decision principles
- Delivery reliability beats new features.

## Allowed without asking
- Fixes to the shop site that pass checks and review.

## Needs the owner
- Prices, delivery charges, anything sent to customers.

## Key people
- Sam (head baker): supplier and stock questions.

## Signals
- Shop orders API, hourly via checks.d/30-orders.sh, feeds objective 1, owned by northwind-lead.
```

## Goals first, then signals

Set the goals first, then treat each data source as a signal that moves work towards them. The `## Signals` section lists one line per source: which objective it feeds, how often it's read, who owns it, and the check or skill that reads it. A signal earns its place by changing what the team builds next. Findings go into `queues/<business>.md` and are ranked against the objectives, not fixed on sight.
