# Working on the Pingu engine

Instructions for coding agents (and people) changing this repository. This file is about the engine. The `AGENTS.md` that bots read at run time is a different file, in each owner's data dir; its template is `examples/instance/AGENTS.md`.

## Layout

| Path | What |
|---|---|
| `server/` | The Node server. Entry `index.mjs`; config in `config.mjs`; tests in `server/test/`. No npm dependencies. |
| `apps/pingu/` | SwiftUI apps for macOS, iOS and watchOS. Generated project (`Tools/xcodegen.sh`); per-builder settings in the gitignored `Config/Local.xcconfig`. |
| `bin/` | `pingu` (the CLI) and the tools bots call: `pingu-send`, `due-add`, `remind-on`, `heavy`, … |
| `scripts/` | Heartbeat, routines, deploys, installers, host watch. `lib/paths.sh` resolves the engine and data dir; `notice/` is the noticer; `checks/` are reminder checks; `asr/` is voice transcription; `laptop-wifi/` is the Wi-Fi hook. |
| `examples/instance/` | The template data dir that `pingu init` copies. Fictional data only. |
| `docs/` | User documentation. `docs/API.md` is the server API. |
| `tools/leak-guard.sh` | Fails on personal data in the tree. |

Code finds the engine from its own location and the data dir from `PINGU_DATA_DIR` (see `scripts/lib/paths.sh` and `server/config.mjs`). Never hard-code either, and never write engine files from a run: run-time state belongs in the data dir's `state/`.

## Tests

```
cd server && npm test                      # server (pnpm test also works)
scripts/test-heartbeat.sh                  # and the other scripts/test-*.sh
node --disable-warning=ExperimentalWarning --test scripts/notice/test/*.test.mjs scripts/pingu/test/*.test.mjs   # noticer and pingu CLI; needs the glob
apps/pingu/Tests/run.sh                    # apps, macOS only
tools/leak-guard.sh --all                  # personal data
```

Tests use temporary directories, fake units and fake `claude` binaries. A test must never touch a real data dir, start or stop real systemd units, or call the real CLI. Run whole suites and builds through `bin/heavy --name <label> -- <command>` on a shared machine.

## Rules

- **No personal data, ever.** No real names, emails, phone numbers, hostnames, IPs, Tailscale names, Apple team IDs, bundle prefixes or home-directory paths in code, tests, fixtures, docs or commit messages. Use the owner "Alex", the businesses "Northwind Bakery" and "Acme Robotics", the host `pingu-box` and `example.com`. The pre-commit hook and CI run `tools/leak-guard.sh`; a hit means fix the content, not the guard.
- **Comments.** Don't add comments that narrate the code. Allowed: licence headers, URLs to issues or docs, public API doc comments, usage headers on scripts, and comments starting `external:` for behaviour forced by a dependency, platform or protocol. The why goes in the commit message. `scripts/check-comments.mjs` enforces this in the pre-commit hook, for staged files under `server/`, `scripts/`, `bin/` and `apps/pingu/`.
- **Never bypass hooks** (`--no-verify`). Enable them with `git config core.hooksPath .githooks`.
- **Wire protocol v1 is frozen.** Field names such as `source: "steve"`, `steveWaiting` and `lastSteveMessageAt`, and the `NEEDS_STEVE` reply token, stay as they are for compatibility with installed apps. New fields are additive.
- **No new server dependencies** without a strong reason.
- **Docs follow code.** A change to a command, a config key or behaviour updates `docs/` and `CHANGELOG.md` in the same pull request.
- Small commits; the message says why.
