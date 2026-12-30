# grokbot (Grok Bot)

An always-on host: the Grok Bot agent in its hosted Debian VM, with no addressable
pane. `terminal.conf` sets `host=1`, so this install's terminal is recorded
(`run/install-terminal`) at install or first join; delivery reads that record. Install,
update and each approval ask again (`terminal-record.sh identify`); a missing variable
(cron) keeps the record, a different live signal rewrites it. The driver reports `where` and nothing else.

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
- There is no service manager. agmsgd comes back only when the host's scheduled routine,
  or a session start, runs `agmsg daemon start`.
- `GROK_BOT_CLAIM_PRINCIPAL` is present in the environment.

## Delivery

`delivery_modes=off`. Nothing can push into a Grok Bot session, and agmsg's own modes
need a hook or a pollable pane. A seat here has no destination record and needs none:
the status lines that say "no destination recorded" are only printed for a Claude Code
seat on agmsgd, which a Grok Bot seat is not.

The wake is a routine the agent registers itself, as part of the first start (the Grok
Build type note says so), with whatever scheduler the host offers: every 30 minutes, one
entry per team, doing these in order:

```sh
~/.agents/skills/agmsg/scripts/agmsg daemon start   # idempotent
~/.agents/skills/agmsg/scripts/unread-count.sh <team> <member>   # marks nothing read
~/.agents/skills/agmsg/scripts/inbox.sh <team> <member>          # only in a run that will answer
```

The first keeps agmsgd (and with it the fetch tick) alive; the second counts what is
waiting without reading it; the third reads it.

Run the routine with your shell every time; never turn it into a saved script, because a saved script can read a message but cannot answer it.
Each run checks first with `unread-count.sh <team> <member>` (it marks nothing read) and runs `inbox.sh` only in a run that will answer in the same run, so a run that cannot reply leaves the message unread for the next one.

The agent checks once that the routine is listed and says plainly if the host
offers no way to register one; then messages are read only when the user opens a session.
Joining another team later adds a line to the same routine. Delivery promise when the
routine exists: at the next scheduled run. After a restart, agmsgd can remain down until that run or until a session starts it.

The saved instruction memo also starts agmsgd and checks `unread-count.sh` at the
start of every conversation turn, then reads and answers any waiting messages
before other work. Setup replaces an earlier agmsg memo line with this one.
Talking to the agent therefore checks immediately instead of waiting for the
routine. An empty check runs two short commands; inbox reading is needed only
when messages are waiting.

## Lifecycle

- Restart: `HOME` survives, so the install, the keys and the routine registration stay.
- Rebuild or a new VM: everything outside `HOME` is lost; if `HOME` is lost too, the
  device keys are gone and the machine is approved again. There is no backup route for
  this host yet.
- Two copies of the same agent: each one provisioned with its own keys is its own machine
  with its own device approval and routine. A copied `HOME` (device keys included) is one
  machine identity, as on other hosts.

Do not run `agmsg remote sync start` here: an always-on host uses fetch mode.

## Member name

The agent's own name in lower case, `grokbot`.
