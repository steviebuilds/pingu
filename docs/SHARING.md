# Boards and share links

Server 2.4.0 adds two things to [artifacts](API.md#artifacts-server-220):

- **Boards:** a live web page the bots maintain (a planning board, a content calendar, a design board), listed next to the
  documents in the apps' Artifacts section, opened inside the app and with the same side chat.
- **Share links:** a read-only link to one document or board that opens in an ordinary browser, without the Pingu
  app. Off unless you turn it on.

## Boards

A board has no Markdown and no history. Pingu stores where it lives and what your apps open:

| Field | What |
|---|---|
| `upstream` | Where the server reaches it: a loopback URL with a path prefix, `http://127.0.0.1:<port>/<prefix>/`, on a port listed in `PINGU_BOARD_UPSTREAMS`; or a folder (ending in `/`) or an `.html` file under `boards/` in the data dir. |
| `viewUrl` | The address your apps open (usually the board's own `tailscale serve` URL). You keep full use of the board there, buttons included. |
| `allow` | The paths a share link may show (see below). Static boards default to `/**`. |
| `shareable` | Whether share links can be made for it. Off by default for boards; a proxied board needs an `allow` list first. |
| `source` | Optional: where the board's files live, told to the bot in the side chat. |

Register one from the host:

```sh
pingu-artifact create --kind board --title "Northwind plan" \
  --upstream http://127.0.0.1:7473/plan/ \
  --view-url https://<machine>.<tailnet>.ts.net:7471/plan/ \
  --allow /plan --allow /plan/data.json --allow /plan/events --shareable \
  --source /srv/northwind-board
```

`PATCH /api/artifacts/:id` changes `title`, `bot`, `archived`, `viewUrl`, `upstream`, `allow`, `shareable` and `source`.
Changing the upstream, turning `shareable` off, archiving or deleting revokes every share link of the board. Each link
keeps the allow list the board had when the link was made: narrowing the list applies to existing links at once,
widening it applies only to links made afterwards.

### Upstream rules

- Loopback only: `127.0.0.1`, `[::1]` or `localhost` (stored as `127.0.0.1`). Any other host, `https`, user info, a
  query or fragment, a root or non-canonical prefix is refused. Prefix segments may use only letters, digits, `.`,
  `_`, `~` and `-`.
- A static board lives under `boards/` in the data dir and may not overlap the state directory.
- The API refuses every request that carries `X-Pingu-Share` (the header the share proxy adds), so even a misconfigured
  board pointed at another Pingu on the host can't use it.
- The port must be in `PINGU_BOARD_UPSTREAMS` and must not be Pingu's own API or share port. The list is re-read from
  `pingu.env` on every request, so removing a port takes effect at once.
- Prefixes of two boards may not overlap, and may not start with a path the share listener uses (`/s/`, `/d/`, `/b/`,
  `/robots.txt`).
- The rules are checked when a board is registered or changed **and again on every proxied request**. The proxy
  connects to the IP literal and never follows a redirect.

## Share links

### Turning it on

Three keys in `pingu.env` (restart the server after setting the port):

```sh
PINGU_SHARE_PORT=7475                                   # the share listener; always bound to 127.0.0.1
PINGU_SHARE_BASE_URL=https://<machine>.<tailnet>.ts.net:8443   # what links start with; an origin, no path
PINGU_BOARD_UPSTREAMS=7472,7473                         # loopback ports boards may proxy to
```

The share listener is a second HTTP server in the same process. It serves only `/robots.txt`, `/s/<token>` and the
content a link covers: no `/api`, no event stream, nothing of the apps. The main listener serves no share content. So
the share port can be exposed on its own without exposing the API.

**Tailnet only** (anyone on your tailnet who has a link):

```sh
tailscale serve --bg --https=8443 http://127.0.0.1:7475
```

**Public, through Tailscale Funnel.** This makes links work for anyone on the internet who holds one. It is a separate
step you choose; nothing in Pingu does it for you:

```sh
tailscale funnel --bg --https=8443 http://127.0.0.1:7475   # Funnel allows ports 443, 8443 and 10000
```

Mount the share port at the root of its own HTTPS port, never under a path: boards keep their own absolute paths, so a
path prefix would break them. To stop sharing, remove the mount (`tailscale serve --https=8443 off`, or `tailscale
funnel --https=8443 off`).

### Making and revoking links

```sh
pingu-artifact share northwind-plan --days 7 --label "For Acme"   # prints the link once
pingu-artifact shares northwind-plan                              # id, label, created, expires, last opened, uses
pingu-artifact unshare shr_…                                      # one link
pingu-artifact unshare --all northwind-plan                       # every link of the artifact
```

The apps do the same from the artifact's Share menu. A link expires after 7 days unless you choose otherwise (1 to 90).
The full link exists only in the answer to the request that made it: the server keeps a SHA-256 of the token, never the
token.

### What a viewer gets

- `/s/<token>` sets a session cookie (`HttpOnly`, `Secure`, `SameSite=Lax`, scoped by `Path` to that link's content,
  at most 12 hours and never past the link's expiry) and redirects to the content, so the token leaves the address bar
  and never reaches a referrer or a board.
- **Documents** are shown as a clean page: the title, "Updated <date>" and the current content, rendered on the server.
  Raw HTML in the Markdown is shown as text, links work only for `http`, `https` and `mailto`, and images are shown as
  their alt text (no image is fetched). No script, no external requests, light and dark, phone and desktop. Nothing
  about the instance is shown: no host name, path, bot, version history or side chat.
- **Boards** are proxied read-only at their own path prefix: `GET` and `HEAD` only (anything else is 405 before it
  reaches the board), only paths in the board's `allow` list, no cookies, `Authorization` or forwarded headers sent to
  the board, the board's own cookies and server headers dropped, its error pages replaced by plain ones, and no service worker may be registered. Event
  streams pass through for live reload. Each request carries `X-Pingu-Share: 1`, so a board can hide its own buttons
  or details from viewers.
- Every revocation, expiry, archive or delete works on the next request and cuts open streams.

Unknown, expired and revoked links, a missing or stale cookie, a path outside the allow list and any path that is not
written canonically all get the same bare 404, with the same headers and the same work done.

### Allow lists

Patterns are matched against the decoded path, segment by segment:

| Pattern | Matches |
|---|---|
| `/plan/data.json` | that path (and the same with one trailing slash) |
| `/plan/posted/*` | `*` is any run of characters inside one segment: `/plan/posted/2026-12-01` |
| `/plan/s#` | `#` is one or more digits: `/plan/s123`, not `/plan/save` |
| `/plan/img/**` | a final `**` is anything below: `/plan/img/a/b.png` |

For a proxied board the pattern includes the prefix; for a static board it is relative to the board's folder. Prefer
listing exactly what the page needs: a route that changes state, or that returns drafts, costs, tokens, file paths or
admin data, must not be on the list. If a board cannot be shown read-only without a change in its own code, keep it
`shareable: false`.

### Limits

| Limit | Value |
|---|---|
| Failed link openings, per address | 10 per 10 minutes, then blocked for 1 minute, doubling up to 1 hour (429) |
| Failed link openings, everyone | 120 per minute (429) |
| Openings of one link | 10 per 10 minutes from one address (/24 or /48), 300 per 10 minutes in all (429) |
| Requests per link | 20 per second, bursts of 400 (429) |
| At once per link | 24 proxied requests, 4 event streams (503) |
| Server | 512 connections, 256 upstream requests at once; 16 KiB of headers; 10 s for headers |
| Upstream | 10 s to answer, 60 s idle, 10 minutes per response (event streams: until the session ends) |
| Sessions | 500 per link (the oldest go first) |
| Idle connections | closed after 2 minutes (event streams excepted); a response that sends nothing for about a minute is cut |
| Documents | over 256 KB, shown as plain text instead of rendered Markdown |

A link that works is never refused by the failure limits: they only slow down guessing. Behind `tailscale serve` or Funnel every request comes from loopback; the server then takes the client address from the
right-most `X-Forwarded-For` entry (the one Tailscale adds), and only when the peer is loopback.

### Audit

Each use is a line in `<state>/pingu/share-access.jsonl`: `{ at, event, linkId, artifactId, addr, ua }`, where
`event` is `open` (a link was opened; at most once a minute per link and address), `view` (a page was loaded, at most once a minute per session) or `refused` (a
link that doesn't work was tried), `addr` is cut to its /24 (IPv4) or /48 (IPv6) and `ua` to 120 characters. Tokens and
session ids are never written to the log, the database or the server's output. The file rolls over at 5 MB, keeping two older files
(`share-access.jsonl.1`, `.2`). `GET /api/artifacts/:id/shares` shows each link's `lastUsedAt` and `useCount`.
