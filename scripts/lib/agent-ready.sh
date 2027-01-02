# agmsg_agent_role_ready -- make sure agmsgd is up and answering, right
# before an always-on host's own agent-role client call (inbox.sh's
# always-on --check and its --wait, both via agent-wait-client.mjs), not at
# the top of every run. On 1, a start was attempted (or skipped only for the
# once-a-minute backoff after one) and did not produce a ready agmsgd: the
# caller prints its own one-line fallback and takes today's direct path. On
# 2, agmsgd is off on purpose and nothing was attempted: the caller takes
# the direct path SILENTLY -- a line saying agmsgd "did not come up" would
# be false on a host where nobody asked it to. This covers two cases that
# both mean "off": no run/install.db at all (agmsgd was never turned on),
# and an existing install.db whose daemon_intent.desired was SUCCESSFULLY
# read and is not 'on'. A read that FAILS against an existing install.db
# (corrupt/unreadable file, a query error) is NOT silent -- it is unknown,
# not off, and returns 1 with the fallback line like any other
# could-not-confirm case, and no start is guessed (#2361's
# no-read-failure-as-off contract). This function itself never prints
# anything.
#
# Readiness is the established liveness contract in heartbeat.mjs
# (install_id/gen match, a 20s bound, a proved-dead pid check), reused via
# its own CLI entry point rather than re-read from a bare file mtime: a
# heartbeat file left behind by a killed-but-not-dead-by-mtime agmsgd must
# not read as ready. `node heartbeat.mjs <root>` also opens the control
# socket (role control, a status round trip) when the owner record says
# ready, which is a real answer from the same listener the agent role runs
# on, not a guess from a file alone.
#
# A deliberate stop or disable is left alone, same as lib/duet-life.sh
# ("A deliberate stop or disable (intent off) is left alone"): this
# function never starts agmsgd when run/install.db's daemon_intent.desired
# is not 'on', read with the read-only sqlite helper (lib/sqlite-output.sh,
# agmsg_sqlite_capture_ro -- query_only, never creates the db).
#
# Liveness is checked FIRST, before the backoff: an agmsgd that comes back
# up on its own (launchd/systemd restart) is used at once, not held behind
# a stale backoff window. After a failed START attempt (agmsgd did not come
# up within the bound), a once-a-minute stamp (same technique as
# duet-life.sh's own, the only file this function writes:
# run/agent-ready-backoff, one line, overwritten in place) applies ONLY to
# the start: every call inside that window still probes liveness, but skips
# the intent read and the start itself, with no multi-second wait -- a host
# where agmsgd cannot come up (no node, a broken install, a refused start)
# must not pay a start attempt plus a wait on every single inbox/wait call.
#
# Requires: lib/terminal-registry.sh (agmsg_terminal_get) and
# lib/sqlite-output.sh (agmsg_sqlite_capture_ro), sourced by the caller
# before this file.
#
# Process cost per call, measured under /bin/bash 3.2.57 on a Mac host. Every
# case pays agmsg_terminal_get's own grep+head pipeline -- 2 processes --
# before readiness is even checked. Each liveness probe is one `node
# heartbeat.mjs` call, matched against its captured output with a bash
# `case` rather than a piped `grep` -- 1 process, not 2. The READY case
# returns on that probe alone, before bash 3.2's date fallback for `now`
# (no printf '%(%s)T') is ever reached; every other case pays that date
# call (1 process) for the backoff check:
#   agmsgd already up:             2 + 1 (node heartbeat.mjs, one status
#                                   round trip)                           = 3
#   agmsgd down, inside the once-a-minute start backoff: 2 + 1 + 1 (date) = 4
#   agmsgd off (no install.db at all -- never turned on): 2 + 1 + 1       = 4
#   agmsgd off (install.db exists, intent successfully read as not on):
#                                   2 + 1 + 1 + 3 (the ro helper's own
#                                   sqlite3 + mktemp + rm)                = 7
#   intent read fails (install.db exists but is unreadable/corrupt):
#                                   2 + 1 + 1 + 3                        = 7
#   agmsgd down, first try (intent on):  2 + 1 + 1 (node heartbeat.mjs,
#                                   reports not_running)
#                                     + 3 (the ro helper's sqlite3 +
#                                       mktemp + rm, reading daemon_intent)
#                                     + 1 (agmsg daemon start)
#                                     + 1 (node heartbeat.mjs --start; its
#                                       own internal 5s recheck is one more
#                                       wait, not one more process)       = 9,
#                                   plus the up-to-5s bound that
#                                   heartbeat.mjs --start itself waits out
#
# A stop run within 60s of a failed start attempt still prints the fallback
# line on every call until the backoff ends: the backoff gates the intent
# read too, so the newly-off intent is not noticed until then. Accepted
# (tl3): reading the intent ahead of the backoff would fix it, at the cost
# of paying the ro helper's 3 processes on every call inside the window.

agmsg_agent_role_ready() {   # <skill_dir>
  # `last` starts empty: with no backoff stamp yet the read below fails and leaves it as it was, and
  # the callers run under set -u, where reading an unset one aborts the whole send or inbox.
  local sd="$1" t="" host stamp now last="" intent hb
  [ -n "$sd" ] && [ -f "$sd/run/install-terminal" ] || return 1
  { IFS= read -r t < "$sd/run/install-terminal"; } 2>/dev/null || true
  [ -n "$t" ] || return 1
  host="$(agmsg_terminal_get "$t" host 0 2>/dev/null)" || host=0
  [ "$host" = 1 ] || return 1

  command -v node >/dev/null 2>&1 || return 1
  hb="$(node "$sd/scripts/daemon/heartbeat.mjs" "$sd" 2>/dev/null)" || true
  case "$hb" in running:*) return 0 ;; esac

  stamp="$sd/run/agent-ready-backoff"
  printf -v now '%(%s)T' -1 2>/dev/null || now="$(date +%s)"
  { IFS= read -r last < "$stamp"; } 2>/dev/null || true
  case "$last" in ''|*[!0-9]*) last=0 ;; esac
  [ $((now - last)) -ge 60 ] || return 1

  # No install.db at all means agmsgd was never turned on for this install
  # -- that is "off", the same as a successfully read desired != 'on', not
  # an unknown read failure.
  [ -f "$sd/run/install.db" ] || return 2

  command -v sqlite3 >/dev/null 2>&1 || { printf '%s\n' "$now" > "$stamp" 2>/dev/null || true; return 1; }
  # A read failure against an EXISTING install.db (corrupt/unreadable file,
  # a query error) is not the same as a successfully read, actually-off
  # intent: only the latter is silent. A read that failed is unknown, not
  # off, and must still surface the fallback line like any other
  # could-not-confirm case (#2361's no-read-failure-as-off contract).
  if intent="$(agmsg_sqlite_capture_ro "$sd/run/install.db" "SELECT desired FROM daemon_intent;")"; then
    if [ "$intent" != on ]; then
      return 2
    fi
  else
    printf '%s\n' "$now" > "$stamp" 2>/dev/null || true
    return 1
  fi

  bash "$sd/scripts/agmsg" daemon start >/dev/null 2>&1 || true
  hb="$(node "$sd/scripts/daemon/heartbeat.mjs" "$sd" --start 2>/dev/null)" || true
  case "$hb" in running:*) return 0 ;; esac
  printf '%s\n' "$now" > "$stamp" 2>/dev/null || true
  return 1
}
