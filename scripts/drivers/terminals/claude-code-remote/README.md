# claude-code-remote (Claude Duet / CCR)

An always-on host: a Claude Code session running inside a Claude Duet (CCR)
remote-session container, with no addressable pane. `terminal.conf` sets
`host=1`, so this install's terminal is recorded (`run/install-terminal`) at install
or first join; delivery reads that record. Install, update and each approval ask again
(`terminal-record.sh identify`), and a live signal that differs rewrites it.

## Detection

Env-only: `CLAUDE_CODE_REMOTE` marks a CCR surface. `CLAUDE_CODE_REMOTE_ENVIRONMENT_TYPE`
and `CLAUDE_CODE_CCR_SURFACE` were also observed (`cloud_default` / `tag`,
measured 2026-11-30) but are not required — they are host detail, not part of
detection, since not every CCR surface need carry the same values.

## Prerequisites

The container image this was measured on (Ubuntu 24.04, bash 5.2, node 22.23,
python 3.13, age 1.1.1) is **missing sqlite3**. Install it once per container
lifetime (it does not survive a rebuild — see Persistence):

```sh
apt-get update && apt-get install -y sqlite3
```

`agmsg install`/`restore` below check this before doing anything else.

## Persistence

`/root` (this measurement's `HOME`) is wiped on every container rebuild.
`/mnt/project-files` persists, but it is an rclone FUSE mount: no symlinks,
and every file reads back mode 644 regardless of what was written — agmsg's
sync trust and key files refuse a world/group-readable mode, so agmsg's own
state cannot live there directly. Run the install on `/root` as usual, and
back up onto the mount instead of running from it.

## No Claude Code hooks run here

Measured 2026-11-30: a CCR container's `~/.claude/settings.json` and any
project `.claude/settings.local.json` carry no `hooks` key, so `SessionStart`
never fires — unlike an ordinary terminal session, nothing here runs
`session-start.sh` automatically, and `monitor`/`turn`/`both` delivery (all
three need either a hook or a pollable pane) do not apply. This terminal's
`delivery_modes=agmsgd off` reflects that: agmsgd's native `claude-code`
channel (over `CLAUDE_CODE_MESSAGING_SOCKET`) is the only way messages reach
a session here, and nothing starts agmsgd on its own.

## What "always on" means here: a read at the start of each turn

Measured 2026-12-05: the container restarts around each turn, so agmsgd lives
only within a turn, and agmsgd's native notice into an idle web session is
accepted without starting a turn. So an agent on this host is not woken by a
message: it reads its agmsg messages at the start of each turn.

What starts a turn by itself is one hourly scheduled task in the project that
only posts the line "Check your agmsg inbox." to the project's channel; that
post starts a turn in the resting agent, which reads its inbox. Host setup asks
the agent to make it once and to say so plainly; "stop the hourly check"
removes it, and a second `CLAUDE.md` line keeps it from coming back. This was
seen on one account only, on one older version: see the PR that added it for
what is not yet proven. Where the task cannot be made, the user is told that
messages reach the agent when it next works (each turn); it does not start by
itself.

## Life support (do this, each turn, from the CLAUDE.md line)

Because there is no hook, the agent itself is the life support. The first
start writes one line into the project's `CLAUDE.md` (every session loads it)
naming what to run at the start of every turn:

```sh
agmsg daemon start   # idempotent: does nothing if agmsgd is already up
actas-claim.sh "$(pwd)" claude-code <member> "$CLAUDE_CODE_SESSION_ID"
inbox.sh <team> <member>   # then answer what is there before anything else
```

The commands an agent runs in a turn also do this part themselves: `inbox.sh`,
`send.sh`, `actas-claim.sh`, `whoami.sh` and `team.sh` start agmsgd when it is
turned on and not running (`scripts/lib/duet-life.sh`). They check at most once a
minute, and skip the check while agmsgd's heartbeat is newer than the last one. A
deliberate `agmsg daemon stop` or `disable` (turned off) is left alone. A start
that fails is one line on stderr naming the command to run. So a container that
restarted between turns gets agmsgd back at the first agmsg command, even when
the agent skipped the `daemon start` line.

That is the whole step. **Do not run `agmsg remote sync start`** (or let a
reinstalled script do it): always-on hosts run in fetch mode, not the
resident per-team sync engine — agmsgd's own fetch tick (and `send`/`inbox`'s
own one-shot fetch) do the round trip once fetch mode ships (rc.3). Starting
the resident engine here would be a second, competing writer for no benefit,
since this host is never the one keeping a long poll loop alive.

Delivery promise: immediate while this container and agmsgd are both up;
otherwise, at the next session where this step runs. There is no scheduler
here that could keep agmsgd alive between sessions (measured 2026-11-30: a
scheduled routine runs in a *separate* container with no access to this
one's `/root` or processes) — so, unlike muse, there is no floor shorter than
"the next time someone opens a session."

## Backup and restore

### Automatic

On this terminal agmsg backs itself up and restores itself; the manual
scripts below stay as they are.

- **Where.** `/mnt/project-files/.agmsg/<install name>/<locator>/`. The locator is
  16 random hex characters (not a secret), made at the first backup and kept in
  `run/duet-locator`; it is printed once, and `remote.sh status` shows it. A
  rebuilt container may pass it to the install line (`--locator <id>`); without
  it the install uses the one backup under the mount, and when several exist it
  lists them (with the time of each one's newest generation) and stops, rather
  than make a new machine next to a valid backup. With no backup at all it is a
  new machine with its own locator. Where exactly one backup exists, a fresh
  container deliberately takes it over and reuses its locator (that is how a
  rebuild keeps its machine); a second container that should be its own machine
  is installed while no backup of that name exists, or from a different install
  name. Each backup is a generation: `g<N>.tgz` and `g<N>.manifest` (written last, with a
  checksum of the archive and of every file in it). The two newest are kept. One
  lock covers a whole backup, so a command and agmsgd never write at once.
- **What it holds, plainly.** This machine's device private keys, the team
  keys and the server credentials. On `/mnt/project-files` every file reads
  back mode 644: anyone who can read this project's files can read them. agmsg
  cannot narrow that on the mount; the restored copies under `/root` are made
  private again.
- **When it backs up.** At the end of `connect`, `pull`, `join`, `rename`,
  `leave`, `disconnect`, `escrow-install`, `unlock`, `reapprove`, `grant-add`,
  `forget`, `set-endpoint` and the key commands `generate`, `import` and
  `rotate`, and from agmsgd for the message store (read marks), at most every 10 minutes
  and only when a store file changed. If a backup fails the command still
  succeeds and prints one line saying so; `remote.sh status` shows the time of
  the last good backup.
- **When it restores.** `install --locator <id>` on a fresh `/root` restores the
  newest generation that verifies (manifest, checksums, the device keys present)
  before anything else is set up: same device, same slot, no new approval, no
  join. A damaged newest generation falls back to the one before. A backup that
  cannot be restored, or that a newer agmsg wrote, stops the install with that said; it does not fall
  back to a fresh machine, because a fresh install next to a valid backup is a
  second machine. Messages written after the last backup on the old container
  are lost.
- **Who runs the restore after a rebuild.** `/mnt/project-files/agmsg-setup.sh`,
  written by the host step of the first start and rewritten by every install and
  update with the installed version (never to an older one). It installs sqlite3
  and runs `npx -y agmsg@<version> install --terminal claude-code-remote --locator <id>`.
  Two things run it: the per-turn line in the project's `CLAUDE.md`, which starts
  with `[ -f <scripts>/agmsg ] || bash /mnt/project-files/agmsg-setup.sh --turn`,
  so the first turn after a rebuild brings agmsg back and then reads what arrived
  without asking the owner again: the saved line records that the owner agreed
  during setup to run it, including reinstalling agmsg after a rebuild. Setup
  replaces an earlier agmsg line and tells the owner about this automatic reinstall.
  The other way, if the owner chose it, is the environment's
  Setup script (Edit cloud environment, Setup script), which does the same before
  the first turn. A restore that fails prints why; with `--turn` it exits 1 and the
  rest of the line does not run, so the agent tells the owner that line. As the
  Setup script it exits 0, so the environment still starts and the next turn tries
  again. A copy pasted into the Setup script field keeps the version it was pasted
  at; after an update, paste the file from the mount again (only the mount file
  follows the installed version).
- **Start over as a new machine.** Move the `.agmsg/<install name>/` folder
  aside, then run the install line again.

### By hand

A rebuild wipes `/root`. Back up before any step that might trigger one
(an update, a long idle period), and after every `connect`/`join`:

```sh
./backup.sh <dest-dir>     # e.g. a directory under /mnt/project-files
```

and restore after a fresh `agmsg install` on a rebuilt container:

```sh
./restore.sh <backup-dir>
```

Both scripts live beside this README (`scripts/drivers/terminals/claude-code-remote/`).
`backup.sh` uses `sqlite3 <db> ".backup <dest>"` (never `cp` on a live WAL
database — a plain copy can be torn mid-write) for every `db/*.sqlite*` file,
and `tar` for `teams/`, `run/remote-credentials/`, `run/remote-trust/`, the
device keys under `run/device/` and the other durable `run/` records (device
name and grants, sync mode, each team's connection mode and pinned server
certificate) — kept intact. Per-process records under `run/` (locks, pids,
session and pane records) are left out: they belong to the old container.

**What the backup holds, plainly:** this machine's device private keys, the
team keys and the server credentials. With the device keys, a restored
container is the same machine to the server (no new approval, no second
slot); without them it would be a new one. On `/mnt/project-files` every file
reads back mode 644, so anyone who can read this project's files can read
these keys. agmsg cannot narrow that on the mount; `restore.sh` makes the
restored copies under `/root` private again.

What a restore is, and is not:

- **It brings back this machine, once.** Restore after the old container is
  gone (a rebuild or a move). The restored install is the same device to the
  server: same device id, keys, cached token and machine name, same member in
  each team, the same slot. No new approval.
- **Not a second machine.** Restoring the same backup into a second container
  while the first still runs, or into two containers, gives two copies of one
  device: the server cannot tell them apart, both act as the same member, and
  their local stores and read marks drift apart. agmsg does not detect this.
  Keep one running copy. To add a second Duet agent, do not restore: install
  fresh and approve it; it gets its own device and slot.
- **Revoked or released since the backup.** If the owner removed this machine
  in the console, or it went unused for 90 days and was released, the
  restored keys are refused at their next token exchange (the restore cannot
  bring back an approval). `remote.sh status` says so. A plain `connect` does
  not repair it: the restored binding is still live, so connect skips the
  approval. Recovery is `remote.sh reapprove <team>`: it runs the device
  approval again at the approval address recorded in the binding and
  replaces only the credential (binding, cursors, unsent messages, read state
  and installed keys stay). The owner approves it, and it takes a slot under
  the plan as it is then; sync or fetch resumes after it. A binding with no
  recorded approval address (an older binding made by the agmsg cloud CLI;
  bindings it has made since its device-endpoint change record the approval
  origin) is approved again by signing in through that CLI.
- **Older than later changes.** A backup holds what was true when it was
  taken. Team keys rotated afterwards come back from the server's copy
  (escrow teams) on the next fetch, or need a key handoff from another member
  (teams with keys held on devices only); a team joined or connected after the
  backup is missing and needs `pull` again. Back up again after `connect`,
  `join`, `pull` or a key change.
- **Nothing else moves.** Other machines (laptops, other agents) and the
  org's slot counts are untouched by a backup or a restore. `restore.sh` checks `sqlite3` is installed first, copies everything
back, then `chmod -R go-rwx` the restored state so the credential and trust
directories are not left group/other-readable the way the FUSE mount would
otherwise force them to be. Restore is for the SAME member on the SAME
device after a rebuild — do not `join` again on a fresh install before
restoring; `restore.sh` finishes by printing the member and team it restored
so you can confirm before anything else runs.
