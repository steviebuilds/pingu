# Contributing

Thanks for helping. Pingu is a small project with one maintainer, so the fastest route to a merged change is a focused pull request that's easy to review.

## Before you start

- **Bugs:** open an issue with the bug template. Include what you ran, what happened, the server version (`curl -s http://127.0.0.1:7470/api/health`) and your OS. Remove anything personal from logs first.
- **Features:** open an issue first and describe the problem you want solved. Pingu stays small on purpose; a feature that only one setup needs usually belongs in your data dir (a skill, a `checks.d/` script, a routine) rather than the engine.
- **Security issues:** don't open an issue. See [SECURITY.md](SECURITY.md).

## Set up

```
git clone https://github.com/steviebuilds/pingu.git && cd pingu
git config core.hooksPath .githooks
```

The pre-commit hook runs the leak guard (`tools/leak-guard.sh --staged`) on what you stage, and the comment check (`scripts/check-comments.mjs --staged`) when the commit touches `server/`, `scripts/`, `bin/` or `apps/pingu/`. It does nothing during a merge, cherry-pick or revert. Don't bypass it with `--no-verify`.

CI (`.github/workflows/ci.yml`) runs five jobs on every push and pull request: `server` (server tests), `scripts` (every `scripts/test-*.sh`, then the Node tests), `lint` (`bash -n` and shellcheck on shell scripts, `node --check` on `.mjs` files), `leaks` (gitleaks over the history and the tree, then the leak guard) and `init` (`pingu init`, `doctor` and `search` against a temporary data dir).

You don't need a running Pingu to work on most of the engine. Tests use temporary directories and fake binaries.

## Tests

| Area | Command | Needs |
|---|---|---|
| Server | `cd server && npm test` (or `pnpm test`) | Node 22.13+ |
| Scripts | `for t in scripts/test-*.sh; do "$t"; done` (or one, such as `scripts/test-heartbeat.sh`) | bash, jq |
| Noticer and `pingu` CLI | `node --disable-warning=ExperimentalWarning --test scripts/notice/test/*.test.mjs scripts/pingu/test/*.test.mjs` | Node |
| Apps | `apps/pingu/Tests/run.sh` | macOS, `swiftc` |
| Leak guard | `tools/leak-guard.sh --all` | bash |

`node --test` needs the `*.test.mjs` glob as above; given a directory it finds nothing.

Add or update tests for behaviour you change. Prefer one test that proves the behaviour over several that restate the code.

## Pull requests

- One change per pull request. Say what it fixes and why in the description; link the issue.
- Keep the diff to what the change needs. No drive-by reformatting.
- Update the docs in `docs/` when behaviour, a command or a config key changes, and add a line to `CHANGELOG.md` under `Unreleased`.
- Server changes that alter the HTTP API keep the wire protocol compatible, or bump it and say so in `docs/API.md`.
- Commit messages explain why. The code says what.

## Code style

- Comments: none that narrate what the code does. Allowed are licence headers, links to issues or docs, public API doc comments, usage headers at the top of scripts, and comments starting `external:` for behaviour forced by a dependency, platform or protocol. `scripts/check-comments.mjs` enforces this on `server/`, `scripts/`, `bin/` and `apps/pingu/`.
- The server has no npm dependencies. Adding one needs a strong reason in the pull request.
- Shell scripts: `bash`, a usage header and, in new scripts, `set -uo pipefail` or stricter.
- Plain English in docs and messages. British spelling.

## Keep personal data out

The engine is public and holds no one's data. Never commit:

- names, emails, phone numbers, hostnames, IP addresses or paths from a real setup;
- anything from a data dir (`~/.pingu`): roles, memory, config, `state/`, `secrets/`;
- Apple team IDs, bundle prefixes, API keys or tokens.

Use the fictional owner "Alex", the businesses "Northwind Bakery" and "Acme Robotics", the host `pingu-box` and `example.com` addresses in tests, examples and docs. The leak guard catches the common cases; [docs/DATA-AND-PRIVACY.md](docs/DATA-AND-PRIVACY.md) explains how to add a private denylist of your own names (`PINGU_LEAK_DENYLIST`).

## Code of conduct

Everyone taking part follows the [Code of Conduct](CODE_OF_CONDUCT.md).

## Licence

By contributing you agree that your contribution is licensed under the [MIT licence](LICENSE).
