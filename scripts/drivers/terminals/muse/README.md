This driver's own capability notes (#1082) — read only after `where.sh` names
this session's terminal as `muse`. Its manifest ceiling (`terminal.conf`) is
`where`. There is no pane to peek, poke, spawn, despawn, arrange or name: the
whole hosted VM is the terminal, so every pane verb exits 13 (unsupported) and
says "hosted Muse VM".

## Detection and record

Muse is detected by `JARVIS_HATCHLING_ID` in the environment, with
`/opt/muse/skills` as a second check. The machine is the terminal (`host=1`), so
it is recorded at install in `run/install-terminal`, which delivery reads. Install,
update and each approval ask again (`terminal-record.sh identify`); Muse comes before
claude-code-remote when both match.

The environment marker `muse` (`scripts/drivers/env-markers.conf`) is named by either of two lines: the directory `/opt/muse/skills`, or the install's own record `muse` in `run/install-terminal`. Either alone is enough, so a Muse whose directory is ever missing is still counted as one.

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
and `send.sh` / `inbox.sh` fetch for themselves. While agmsgd runs it fetches every
team every 60 seconds (`sync.fetch_interval_seconds`, 10 to 3600). So a message from
another machine normally wakes Muse within about 90 seconds: up to 60 for the fetch,
up to 30 for the hook's next poll, then Muse's own turn. The 5 minutes below is only
how soon the hook starts agmsgd again after it went down; it is not a fetch interval. Muse has no `systemctl --user`, and a system unit is the wrong answer: `/etc` does
not survive a VM recycle, so nothing restarts agmsgd afterwards, and a unit run as root
has none of the shell's environment. agmsgd therefore runs as the user, from `$HOME`:

- `agmsg daemon enable` on Muse turns agmsgd on and starts it now; it never writes a
  system unit (`enable --system` is refused with the reason).
- The runtime hook is the life support. At most once every 5 minutes (a stamp in
  `run/muse-life-support`), and only while agmsgd is turned on, it runs
  `agmsg daemon start`, which does nothing when agmsgd is already running. A deliberate
  `daemon stop` is left alone. If the start fails the hook says so on stderr.
- The hook also fetches by itself. When agmsgd's heartbeat (`run/agmsgd-heartbeat.json`)
  is more than 90 s old, it fetches each connected team, at most once a minute, bounded to
  30 s, with the recorded proxy and CA variables. Measured on Muse: agmsgd stopped while the
  VM was idle and came back only when a person started a turn, so this is what keeps
  messages arriving. With agmsgd turned off on purpose there is no heartbeat either, so the
  hook keeps fetching once a minute (the team's sync mode is fetch either way). A failed
  fetch is one line in `run/muse-hook-fetch.log`, which keeps its last 100 lines once it
  passes 64 KB; it never wakes Muse.
- The egress proxy and CA variables (`HTTPS_PROXY`, `HTTP_PROXY`, `ALL_PROXY`,
  `NO_PROXY`, their lower-case forms, `SSL_CERT_FILE`, `SSL_CERT_DIR`,
  `NODE_EXTRA_CA_CERTS`, `CURL_CA_BUNDLE`, `REQUESTS_CA_BUNDLE`, `NODE_USE_ENV_PROXY`)
  exist in the agent's shell but not in the runtime's hook. `agmsg daemon start` run
  from the shell records the ones that are set in `run/agmsgd-env` (mode 0600, never
  printed), and every start on Muse, including the hook's, hands the recorded ones to
  agmsgd for any variable it does not already have. Without them every fetch failed
  with a TLS "wrong version number" while the same fetch from the shell worked.
- A new value from a shell rewrites the record on the next `daemon start` (changed or
  removed credentials). A shell with no proxy keeps the old record; `agmsg daemon env
  clear` (or deleting `run/agmsgd-env`) forgets it. A variable the caller has set, even
  to nothing, is never replaced by the record.
- A system service left by an older agmsg on this VM is not removed or restarted behind
  anyone's back. `daemon start`, `daemon enable` and `daemon status` say that it runs
  without the proxy settings and give the line that switches over:
  `agmsg daemon disable && agmsg daemon enable`. After a recycle the unit is gone anyway
  and the user-level start takes over.
- `agmsg daemon status` says plainly when agmsgd is not running. A VM recycle leaves it
  down until the next hook tick (5 minutes at most) or the next session start runs
  `agmsg daemon start`.

The life support does not start a sync engine and does not read the inbox. Where agmsgd
cannot be started at all, run `remote.sh fetch <team>` (one round trip) instead.

## An existing cron + inbox.sh setup keeps working

A scheduler job that runs `inbox.sh` every few minutes still works unchanged; it
just is no longer needed to notice mail. To move over: install the hook, check a
message from another machine wakes Muse within the interval, then reduce the job
to the life-support role above.
