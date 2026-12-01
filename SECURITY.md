# Security

## Reporting a vulnerability

Report it privately through GitHub: on this repository's **Security** tab, choose **Report a vulnerability**. Please don't open a public issue, pull request or discussion for it.

Include what you found, how to reproduce it, and what an attacker could do with it. You'll get an acknowledgement within a week. Fixes are released as soon as they're ready, and you'll be credited in the advisory unless you'd rather not be.

## What's in scope

The engine in this repository: the server, the apps, the scripts and tools, and the example data dir. For example:

- reaching the API without a Tailscale identity in `PINGU_ALLOWED_LOGINS`;
- secrets from `pingu.env`, `secrets/` or Claude logins ending up in logs, push payloads, API responses or a bot's environment;
- untrusted input (email, web pages, webhooks, attachments) reaching a shell or file path unescaped through engine code;
- the leak guard missing a class of data it claims to catch.

## What isn't

- **What bots can do.** Bots run `claude --dangerously-skip-permissions` with full shell access as the server's user, by design. A bot that deletes files or runs commands it was talked into is the documented risk, not a vulnerability in Pingu. The mitigations are a dedicated user or machine, the house rules in your data dir, and treating untrusted content as data ([docs/SETUP.md](docs/SETUP.md)).
- Vulnerabilities in Claude Code, Tailscale, Node.js or Apple's platforms. Report those to their makers.
- Setups that open port 7470 to the network directly, or put another proxy in front of it, instead of Tailscale Serve.

## Supported versions

Only the latest release gets security fixes.
