This driver's own capability notes (#1082) — read only after `where.sh` names
this session's terminal as `muse`. Its manifest ceiling (`terminal.conf`) is
`where`. There is no pane to peek, poke, spawn, despawn, arrange or name: the
whole hosted VM is the terminal, so every pane verb exits 13 (unsupported) and
says "hosted Muse VM".

## Detection and record

Muse is detected by `JARVIS_HATCHLING_ID` in the environment, with
`/opt/muse/skills` as a second check. The machine is the terminal (`host=1`), so
it is recorded once at install in `run/install-terminal` and never re-detected.

## Delivery modes

Only `off`. agmsg's own modes (monitor, turn, agmsgd) need a hook in the agent
or a resident process Muse cannot give. New mail reaches Muse through the
runtime's own event hook instead.

## How Muse is woken

`scripts/muse-hook.sh install --surface <surface> --to <destination>` writes the
`agmsg-inbox` hook:

- `~/hooks/definitions/agmsg-inbox.json`: `version`, `enabled`, `script_path`,
  `poll_interval_secs` (the runtime polls the script this often, 30 by default;
  `--interval <secs>`, minimum 10), `script_timeout_secs` (`--timeout <secs>`,
  default 300), `delivery: {"surface": ..., "to": ...}` (where a "wake" result
  is actually delivered — required, there is no safe guess), `presentation_locale`
  (from the host's own locale, or `--locale`), `created_at_ms`/`updated_at_ms`.
- `~/hooks/scripts/agmsg-inbox.sh`, which asks `unread-count.sh` for each `muse`
  member of this install and prints `HATCH_HOOK_RESULT:{"decision":"wake",...}`
  when anything is unread, `silent` otherwise. It sources `$HATCH_HOOK_RUNTIME`
  and uses its own `silent`/`wake` helpers when the host sets that variable, so
  the result always matches whatever the host's current runtime expects;
  without it (e.g. run by hand) it prints the same shape itself.

`install.sh`'s fresh-install step runs it when the recorded terminal is `muse`,
taking `--surface`/`--to`/`--locale` from
`AGMSG_MUSE_HOOK_SURFACE`/`AGMSG_MUSE_HOOK_TO`/`AGMSG_MUSE_HOOK_LOCALE` in its
environment when they are set. With neither surface nor destination it writes
`delivery: {"surface":"main"}`, which the runtime accepts without a `to` and
which wakes the agent; any other surface (for example `side_chat`) needs `--to`
and is refused with the reason without one. If the hook cannot be written, the
install goes on and prints one line with the command to run. `install.sh`'s
update step re-runs `install` with no flags, which carries
`delivery.surface`/`delivery.to` forward from the install's own existing
definition, and rewrites an old string-form `delivery` of ours (the runtime
rejects a string, so it never ran). `status` reports installed only when the
definition's `delivery` is an object. The script reads the local store only: no network, nothing is marked
read, and it needs neither agmsgd nor a sync engine to notice mail. The promise
is "within the hook interval" of the message reaching the local store. On a
wake, Muse runs `inbox.sh <team> <name>` and acts.

A destination-carrying definition is never written half-updated: `install`
builds and fully validates the whole JSON definition before touching either
real file, so a build failure (e.g. node missing) leaves both the script and
the definition exactly as they were. `HATCH_HOOK_RUNTIME` named but unreadable
is reported as a fault (non-zero exit, a stated line on stderr), never read as
"no runtime given" — a dead or misconfigured runtime must not look like a
normal silent tick.

`muse-hook.sh status` shows whether it is installed; `muse-hook.sh remove`
deletes both files. A file at that path that agmsg did not write is never
overwritten or removed.

## Keeping the store current (not the wake)

The hook only reads what is already in the store. Getting mail into the store is
sync's job: on an always-on host the team runs in fetch mode, driven by agmsgd,
and `send.sh` / `inbox.sh` fetch for themselves. Muse has no `systemctl --user`;
run agmsgd as a system unit (`agmsg daemon enable --system`). The runtime's 5-minute
job is life support only: it starts agmsgd if it is not running (it does not start
a sync engine and does not read the inbox). Where the system-unit privilege is
missing, that job runs `remote.sh fetch <team>` (one round trip) instead.

## An existing cron + inbox.sh setup keeps working

A scheduler job that runs `inbox.sh` every few minutes still works unchanged; it
just is no longer needed to notice mail. To move over: install the hook, check a
message from another machine wakes Muse within the interval, then reduce the job
to the life-support role above.
