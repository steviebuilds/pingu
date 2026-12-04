# Pingu server

The Node service behind the Pingu apps. It stores threads in SQLite, runs each bot turn through the `claude` CLI and
serves the HTTP API described in [docs/API.md](../docs/API.md). Node 22.13 or later, no dependencies.

## Layout

- `index.mjs` starts the server. `config.mjs` resolves the engine and data directories and reads the settings.
- `app.mjs` holds the routes, `runner.mjs` runs bots, `store.mjs` owns the database, `routines.mjs` reads the schedules.
- `reply-check.mjs` and `bin/pingu-reply-check` are the reply check: a Stop hook that, once per reply, asks a bot to fix four format mistakes (a NO_REPLY line mixed with text, times written in UTC, a rejected question block or table, a provisional question id in a thread that reaches the owner). It never drops a reply, skips read-only runs and is off with `PINGU_REPLY_CHECK=0`.
- `test/` holds the `node:test` suite. `test/fake-claude.mjs` stands in for the `claude` CLI and `test/helpers.mjs`
  starts a server against a temporary data directory.

## Tests

```sh
cd server
../bin/heavy --name server-tests -- node --disable-warning=ExperimentalWarning --test test/*.test.mjs
```

`bin/heavy` is the repository's wrapper that caps memory and runs one heavy job at a time. A single file can be run
directly with `node --disable-warning=ExperimentalWarning --test test/<file>.test.mjs`.

## Running against a scratch data directory

```sh
dir=$(mktemp -d)
echo '{"chief-of-staff":{"name":"Chief of Staff"}}' > "$dir/bots.json"
printf 'PINGU_ALLOWED_LOGINS=me@example.com\nPINGU_PORT=18080\n' > "$dir/pingu.env"
PINGU_DATA_DIR="$dir" node server/index.mjs
curl -s localhost:18080/api/health
```

The data directory is `PINGU_DATA_DIR`, else `PINGU_CREW_DIR`, else `~/.pingu`. Environment variables win over
`pingu.env`. See `docs/API.md` for every setting and endpoint.
