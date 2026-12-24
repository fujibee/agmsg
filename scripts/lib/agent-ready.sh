# agmsg_agent_role_ready -- make sure agmsgd is up and answering, right
# before an always-on host's own agent-role client call (inbox.sh's
# always-on --check and its --wait, both via agent-wait-client.mjs), not at
# the top of every run. On 1, a start was attempted (or skipped only for the
# once-a-minute backoff after one) and did not produce a ready agmsgd: the
# caller prints its own one-line fallback and takes today's direct path. On
# 2, agmsgd is off on purpose (daemon_intent.desired is not 'on') and nothing
# was attempted: the caller takes the direct path SILENTLY -- a line saying
# agmsgd "did not come up" would be false on a host where nobody asked it
# to. This function itself never prints anything.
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
# Process cost per call, measured under /bin/bash 3.2.57 on a Mac host (every
# case pays agmsg_terminal_get's own grep+head pipeline -- 2 processes -- and
# bash 3.2's date fallback for `now`, since it has no printf '%(%s)T' -- 1
# more; both are paid before readiness is even checked, and the liveness
# probe, node heartbeat.mjs, runs before the backoff is ever consulted):
#   agmsgd already up:             2 + 1 + 1 (node heartbeat.mjs, one
#                                   status round trip)                 = 4
#   agmsgd down, inside the once-a-minute start backoff: 2 + 1 + 1       = 4
#   intent off (no start attempted):               2 + 1 + 1 + 3 (the ro
#                                   helper's own sqlite3 + mktemp + rm)  = 7
#   agmsgd down, first try:        2 + 1 + 1 (node heartbeat.mjs,
#                                   reports not_running)
#                                     + 3 (the ro helper's sqlite3 +
#                                       mktemp + rm, reading daemon_intent)
#                                     + 1 (agmsg daemon start)
#                                     + 1 (node heartbeat.mjs --start; its
#                                       own internal 5s recheck is one more
#                                       wait, not one more process)       = 9,
#                                   plus the up-to-5s bound that
#                                   heartbeat.mjs --start itself waits out

agmsg_agent_role_ready() {   # <skill_dir>
  local sd="$1" t="" host stamp now last intent
  [ -n "$sd" ] && [ -f "$sd/run/install-terminal" ] || return 1
  { IFS= read -r t < "$sd/run/install-terminal"; } 2>/dev/null || true
  [ -n "$t" ] || return 1
  host="$(agmsg_terminal_get "$t" host 0 2>/dev/null)" || host=0
  [ "$host" = 1 ] || return 1

  command -v node >/dev/null 2>&1 || return 1
  if node "$sd/scripts/daemon/heartbeat.mjs" "$sd" 2>/dev/null | grep -q '^running:'; then
    return 0
  fi

  stamp="$sd/run/agent-ready-backoff"
  printf -v now '%(%s)T' -1 2>/dev/null || now="$(date +%s)"
  { IFS= read -r last < "$stamp"; } 2>/dev/null || true
  case "$last" in ''|*[!0-9]*) last=0 ;; esac
  [ $((now - last)) -ge 60 ] || return 1

  command -v sqlite3 >/dev/null 2>&1 || { printf '%s\n' "$now" > "$stamp" 2>/dev/null || true; return 1; }
  intent="$(agmsg_sqlite_capture_ro "$sd/run/install.db" "SELECT desired FROM daemon_intent;")" || intent=""
  if [ "$intent" != on ]; then
    return 2
  fi

  bash "$sd/scripts/agmsg" daemon start >/dev/null 2>&1 || true
  if node "$sd/scripts/daemon/heartbeat.mjs" "$sd" --start 2>/dev/null | grep -q '^running:'; then
    return 0
  fi
  printf '%s\n' "$now" > "$stamp" 2>/dev/null || true
  return 1
}
