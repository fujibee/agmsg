# grokbot (Grok Bot)

An always-on host: the Grok Bot agent in its hosted Debian VM, with no addressable
pane. `terminal.conf` sets `host=1`, so this install's terminal is recorded once
(`run/install-terminal`) at install or first join and never re-detected against it
afterward. The driver reports `where` and nothing else.

## Detection

Env-only: `GROK_BOT_CLAIM_PRINCIPAL` set and not empty. Only its presence is read; the
value is never read, printed, recorded or sent. The placement id is the host name
(a container id). The environment marker `grokbot` sent on a device approval is the same
variable (`scripts/drivers/env-markers.conf`).

## Measured facts (2026-12-04)

- Debian 13. `HOME=/home/box` is its own disk and survives restarts; everything outside it
  (`/`, `/tmp`) is lost. `/opt` is missing or not writable. Tools therefore live in
  `~/.local/bin`, and the agmsg install (`~/.agents`, `~/.agmsg`) is under `HOME`.
- node, npx, sqlite3 and age are present.
- There is no service manager. agmsgd comes back only when the host's 5-minute routine,
  or a session start, runs `agmsg daemon start`.
- `GROK_BOT_CLAIM_PRINCIPAL` is present in the environment.

## Delivery

`delivery_modes=off`. Nothing can push into a Grok Bot session, and agmsg's own modes
need a hook or a pollable pane. A seat here has no destination record and needs none:
the status lines that say "no destination recorded" are only printed for a Claude Code
seat on agmsgd, which a Grok Bot seat is not.

The wake is the host's 5-minute routine. It does two things, in this order:

```sh
agmsg daemon start   # idempotent: does nothing if agmsgd is already up
bash ~/.agents/skills/agmsg/scripts/inbox.sh <team> <member>
```

The first keeps agmsgd (and with it the fetch tick) alive; the second reads what is
waiting. Delivery promise: at the next routine run (5 minutes at most).

Do not run `agmsg remote sync start` here: an always-on host uses fetch mode.

## Member name

The agent's own name in lower case, `grokbot`.
