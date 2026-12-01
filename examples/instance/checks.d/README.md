# checks.d: your own heartbeat checks

`scripts/heartbeat.sh` is the model-free alarm path. Its core is generic: customer-check alarms,
failed `pingu-*` routines, deploy alerts, the plan gauge and usage line, GitHub failed checks and
review requests (driven by `heartbeat.json`), the `/api/drain` call, quiet hours, away mode and the
digest. Everything specific to one owner's business lives here as small executable scripts that the
core runs and whose output it files as if it had made the signal itself.

The directory is `$CHECKS_DIR` (default `<data dir>/checks.d`). A missing or empty directory is fine.

## Running

- Every executable regular file named `[0-9]*.sh` runs once per heartbeat, in name order inside its
  stage. Use a number prefix (`10-`, `20-`) to order them. Anything else is skipped: this README,
  a disabled check (no executable bit), editor backups (`10-x.sh~`) and `.orig` copies.
- Stages keep the digest order stable. Put `# stage: first|early|mid|late` near the top (first 30 lines):
  - `first`: before the due steps and the customer checks.
  - `early`: right after the customer checks.
  - `mid`: after the usage line and plan gauge, before GitHub. The default.
  - `late`: after the notes backup, before the drain (good for daily and weekly wake-ups).
- `# timeout: <seconds>` (same header block) bounds the run; the default is 120. The core kills a
  check that overruns it. Set it a little above the check's own inner time-outs.
- The whole heartbeat is killed by its unit at 540 s (`schedules.json`), so checks share a time budget:
  they may use the run until `HEARTBEAT_CHECKS_BUDGET` seconds (default 420) after it started. A check's
  time-out is cut to what is left, and a check that cannot start with at least 15 s left
  (`HEARTBEAT_CHECKS_MIN_LEFT`) is skipped; one digest line names the skipped checks. Order checks so the
  important ones come first.
- A check that exits non-zero (124 means it timed out) is reported once in the digest, again every
  20 hours while it keeps failing, and once more after it has passed in between. Its stderr goes to `state/heartbeat/checks.err` (last 200
  lines). Failures inside a check that should not raise this must be handled by the check itself;
  end with `exit 0`.

## Inputs (environment)

| Variable | Meaning |
| --- | --- |
| `HEARTBEAT_STATE` | State directory for the heartbeat (`state/heartbeat`). Keep your own files here. |
| `HEARTBEAT_DRY` | `1` on `heartbeat.sh --dry-run`, else `0`. |
| `HEARTBEAT_QUIET` | `1` in quiet hours (`QUIET_FROM` to `QUIET_TO`, in the owner's zone). |
| `HEARTBEAT_AWAY` | `1` while the away file (`PINGU_AWAY_FILE`) exists. |
| `HEARTBEAT_HOUR` | The owner's current hour, `00` to `23`. |
| `HEARTBEAT_TZ` | The owner's time zone, after the zone follower has run. |
| `PINGU_ENGINE` | The engine checkout. |
| `PINGU_DATA`, `PINGU_DATA_DIR` | The data dir. |
| `PINGU_ENV_FILE` | The config file (`pingu.env`). |

The core does not pass on the keys in `pingu.env`. A check that wants them (`PINGU_*` keys, secrets)
loads them through `scripts/lib/hb-check.sh`:

```bash
. "$PINGU_ENGINE/scripts/lib/hb-check.sh"; hb_init
```

`hb_init` keeps the core's expanded `PINGU_AWAY_FILE` (`pingu.env` may hold a raw `~/...`). It sets `PINGU_TZ`, `STATE`, `DRY`, `QUIET`, `AWAY`, `HOUR` (and `hour`) from the variables
above. Helpers for the other direction are below.

## Output: protocol lines on stdout

Print nothing for "nothing to report". Only lines starting with one of these prefixes count; anything
else on stdout is ignored. The `hb_*` functions in `scripts/lib/hb-check.sh` print them correctly
(line breaks become spaces).

| Line | Effect | Helper |
| --- | --- | --- |
| `DIGEST: <text>` | One digest line. It joins the WAKE signals and wakes the lead bot (outside quiet hours and away mode, unless urgent). | `hb_digest text` |
| `URGENT: <text>` or `URGENT` | Marks the digest urgent, so it is sent in quiet hours and away mode too. With text it is also a digest line. | `hb_urgent [text]` |
| `QUEUE: <queue><TAB><line>` | Appends `<line>` to `queues/<queue>.md` (under "## New"). Never wakes anyone. `<queue>` is lower case letters, digits and hyphens. | `hb_queue queue line` |
| `DRY_DIGEST: <text>` | Dry run only: a digest line the WAKE section prints in its place among the digest lines, without recording it as pending. | `hb_dry_digest text` |
| `DRY_WAKE: <text>` | Dry run only: extra lines the WAKE section prints (last), without recording them as pending. | `hb_dry_wake text` |
| `REPORT <LABEL>: <text>` | Dry run only: a block printed at the end under `LABEL:`. | `hb_report LABEL text` |

`hb_new_ids <key> <ids...>` prints the ids not seen before for a key and remembers them in
`$HEARTBEAT_STATE/<key>.seen` (last 500), the usual way to avoid repeating a signal.

A check may also write straight into `$HEARTBEAT_STATE/pending.md` when it must not lose text
if a later step times out. The core delivers whatever sits in `pending.md`.

## Dry run

`heartbeat.sh --dry-run` must have no outside effects. When `HEARTBEAT_DRY=1` a check must not
send messages, start work, or advance state that would hide a signal from the next real run. It
should still read, and it may emit digest and queue lines (the core files them like a real run,
except `DRY_WAKE` and `REPORT` lines, which are print-only). Say what a real run would have done
through `hb_report` or `hb_dry_wake`.

## Config: `heartbeat.json`

`$HEARTBEAT_CONFIG` (default `<data dir>/heartbeat.json`), all keys optional:

| Key | Meaning |
| --- | --- |
| `repos` | `{"owner/repo": "queue"}`: GitHub repos to watch and the queue file their issues and review requests go to. |
| `defaultQueue` | Queue for a repo not listed in `repos` (default `general`). |
| `healthUrls` | Production URLs for `scripts/site-health.sh` (`HEALTH_URLS` overrides). |
| `memoryRunbook` | Runbook named in the host-memory digest line. |
| `tzSourceLabel` | Name for the zone source in the time-zone message (default: the `PINGU_TZ_SOURCE_HOST` value). |
| `triageNote`, `untrustedNote` | The closing lines of the heartbeat prompt (defaults are generic). |

## Examples

- `10-example.sh` is a complete small check to copy.
- `20-noticer.sh` runs the noticer (`scripts/notice/`, see `docs/KNOWLEDGE.md`) on each heartbeat and files what it leaves behind: queue lines, findings held in quiet hours and the daily digest. It needs a `notice.json` in the data dir; without one the pass has nothing to watch. Delete the file if you don't use the noticer.

A check that watches a shop's order backlog:

```bash
#!/usr/bin/env bash
# stage: mid
# timeout: 30
. "$PINGU_ENGINE/scripts/lib/hb-check.sh"; hb_init
count=$(curl -fsS https://shop.example.com/api/orders/pending-count) || exit 0
[ "$count" -gt 20 ] && hb_digest "Northwind: $count orders waiting to ship"
exit 0
```
