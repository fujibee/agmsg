#!/usr/bin/env bash
# Shared helpers for the grok-build SessionStart/Stop hooks (agmsgd delivery
# mode, #1973-follow-on grok-queue channel). Sourced, never executed.
#
# The channel (grok-queue.mjs) needs three things per registered grok-build
# seat before it will attempt a nudge: a live grok tool-call process, its
# leader socket path, and whether this session is past its first turn
# (first_turn_done). A TUI that opened on the welcome screen runs a turn it
# did not submit itself but does not DISPLAY it until its own first turn
# moves it onto the chat screen (measured live, grok 1.0.89, 2026-11-20), so a
# nudge before that would be answered invisibly. A session reopened with
# --resume / --continue / the /resume picker starts on the chat screen, which
# SessionStart reports as source "load" and records as first_turn_done=true at
# once. session/resume replays nothing; only session/load replays the prior
# transcript, and the channel uses resume.
#
# That state is recorded here, in one small JSON file per seat, written by
# SessionStart and updated by Stop -- not read back through agmsg's own
# actas-lock path-encoding scheme, which exists for a different job (resuming
# a CLAUDE CODE session as a role across /clear) and would have to be
# reimplemented byte-for-byte in the daemon's Node code to stay in agreement.
# Keyed instead by a plain SHA-1 of "<team>\x1f<agent>" -- computed the same
# way (agmsg_sha1 here, node:crypto in the channel) on both sides, and this
# key is ours alone, so there is no legacy format to stay compatible with.

# scripts/lib/instance-id.sh is the one file that owns every kill -0 in this
# codebase (enforced by .github/scripts/check-instance-id-ownership.sh);
# liveness here goes through its own _agmsg_pid_alive rather than a second,
# independent kill -0. Guarded so a caller that already sourced it (or will,
# for its own reasons) does not pay for a second source.
declare -F _agmsg_pid_alive >/dev/null 2>&1 || source "${SCRIPT_DIR:?SCRIPT_DIR is not set}/lib/instance-id.sh"

_agmsg_grok_witness_key() {
  printf '%s\x1f%s' "$1" "$2" | agmsg_sha1
}

# Prints the witness file path for (team, agent). RUN_DIR must be set by the
# caller (both session-start.sh and session-end.sh already export it).
agmsg_grok_witness_path() {
  printf '%s/grok-seat.%s.json\n' "$RUN_DIR" "$(_agmsg_grok_witness_key "$1" "$2")"
}

# Prints the path for a seat's own "could not establish a witness" reason
# (Linux real-machine round, 2026-11-15): SessionStart's bounded
# active_sessions.json retry, and grok-stop.sh's own one at the end of the
# first turn, can both still come up empty. This is the ONE place that
# reason is recorded so `agmsg daemon status` can show it (class D) instead
# of only the stderr line grok itself discards for a passive hook. Removed
# by either hook the moment a witness is actually written successfully.
agmsg_grok_pending_path() {
  printf '%s/grok-seat-pending.%s\n' "$RUN_DIR" "$(_agmsg_grok_witness_key "$1" "$2")"
}

# Resolve the SINGLE (team, agent) pair this grok-build session is for, the
# same narrowing session-start.sh's own ROLE_NAME resolution uses for the
# common case: a project registered under exactly one (team, agent) pair for
# type grok-build. A project with more than one grok-build seat is left
# unresolved here (prints nothing, rc 1) rather than guessed at -- the
# channel then sees no witness file and reports the seat unaddressable with
# a plain reason, never silently attached to the wrong seat's session.
agmsg_grok_resolve_seat() {
  local project="$1" pairs pair team agent n
  pairs="$("${SCRIPT_DIR:?SCRIPT_DIR is not set}/identities.sh" "$project" grok-build 2>/dev/null || true)"
  n="$(printf '%s\n' "$pairs" | grep -c '.' || true)"
  [ "${n:-0}" -eq 1 ] || return 1
  pair="$(printf '%s\n' "$pairs" | head -1)"
  team="${pair%%	*}"
  agent="${pair#*	}"
  [ -n "$team" ] && [ -n "$agent" ] && [ "$team" != "$agent" ] || return 1
  printf '%s\t%s\n' "$team" "$agent"
}

# agmsg_grok_resolve_seat_for_session <project> <session_id>
#
# Same job as agmsg_grok_resolve_seat, plus one real narrowing step for the
# case that function gives up on: more than one grok-build registration for
# this project. A session's own witness file already names the one
# session_id it belongs to (written by a prior SessionStart/Stop for this
# very session, e.g. a hook re-fire) -- if exactly one candidate's witness
# already carries THIS session id, that candidate is a confirmed fact, not
# a guess, and is returned. If none do (the ordinary first-event case) or
# more than one somehow does (should not happen; treated the same as none,
# never picked between), this is genuinely undecidable with what is known
# right now.
#
# On that undecidable path, with 2+ candidates, this ALSO records why on
# every candidate's own pending-reason file (review on #1979-followup: the
# previous behavior was silent here -- SEAT came back empty and neither
# hook wrote anything, so `agmsg daemon status` could not say more than
# "not on agmsgd delivery, or no SessionStart has run" for any of them,
# indistinguishable from a project that simply never configured grok-build
# at all). Naming the candidates, never picking one, keeps the fix itself
# from becoming the kind of guess it exists to rule out.
#
# Prints "<team>\t<agent>" and returns 0 only when resolved (uniquely
# registered, or uniquely narrowed by session id); prints nothing, returns
# 1, otherwise -- including the zero-registrations case, which is a
# different situation (not ambiguous, just absent) and gets no pending
# reason written here.
agmsg_grok_resolve_seat_for_session() {
  local project="$1" sid="${2:-}" pairs n pair t a wpath wsid match="" names=""
  pairs="$("${SCRIPT_DIR:?SCRIPT_DIR is not set}/identities.sh" "$project" grok-build 2>/dev/null || true)"
  n="$(printf '%s\n' "$pairs" | grep -c '.' || true)"
  if [ "${n:-0}" -eq 1 ]; then
    pair="$(printf '%s\n' "$pairs" | head -1)"
    t="${pair%%	*}"
    a="${pair#*	}"
    [ -n "$t" ] && [ -n "$a" ] && [ "$t" != "$a" ] || return 1
    printf '%s\t%s\n' "$t" "$a"
    return 0
  fi
  [ "${n:-0}" -ge 2 ] || return 1

  if [ -n "$sid" ]; then
    while IFS= read -r pair; do
      [ -n "$pair" ] || continue
      t="${pair%%	*}"
      a="${pair#*	}"
      [ -n "$t" ] && [ -n "$a" ] && [ "$t" != "$a" ] || continue
      wpath="$(agmsg_grok_witness_path "$t" "$a")"
      [ -f "$wpath" ] || continue
      wsid="$(sed -n 's/.*"session_id"[[:space:]]*:[[:space:]]*"\([^"]*\)".*/\1/p' "$wpath" 2>/dev/null | head -1)"
      [ -n "$wsid" ] && [ "$wsid" = "$sid" ] || continue
      if [ -n "$match" ]; then
        match=""
        break
      fi
      match="$t"$'\t'"$a"
    done <<EOF_GROK_PAIRS
$pairs
EOF_GROK_PAIRS
    if [ -n "$match" ]; then
      printf '%s\n' "$match"
      return 0
    fi
  fi

  names="$(printf '%s\n' "$pairs" | awk -F'\t' '{ printf "%s%s/%s", (NR>1?", ":""), $1, $2 }')"
  while IFS= read -r pair; do
    [ -n "$pair" ] || continue
    t="${pair%%	*}"
    a="${pair#*	}"
    [ -n "$t" ] && [ -n "$a" ] || continue
    agmsg_write_atomic "$(agmsg_grok_pending_path "$t" "$a")" \
      "this project has more than one grok-build registration ($names) and nothing yet distinguishes which one this session belongs to; remove the extra registration to resolve" || true
  done <<EOF_GROK_PAIRS
$pairs
EOF_GROK_PAIRS
  return 1
}

# agmsg_grok_active_session_lookup <active_sessions.json> <session_id>
#
# Real-machine round, 2026-11-15 (NG1): a hook's own pid ($$) is the hook
# SCRIPT's pid, which exits the moment the hook returns -- the channel's
# own pid-liveness check then always reads the seat as process_gone. The
# session's REAL process (and its start time, for a future PID-reuse
# guard) is recorded by grok itself in GROK_HOME/active_sessions.json, a
# flat JSON array of per-session objects -- one of which matches this
# SESSION_ID.
#
# Not JSON-parsed in general (no jq/python3 dependency wanted in a hook
# that fires on every turn boundary -- python3 risks the macOS CLT
# trampoline dialog, see lib/require-python3.sh). Instead: scan character
# by character for top-level `{...}` objects (one nesting level -- each
# session record is assumed flat, no nested object/array values; accepted
# risk, flagged for the next real-machine round if active_sessions.json
# turns out to nest), find the one containing this session id as a quoted
# string, and print its whole text verbatim so the caller can pull
# cwd/pid/pid_start out of it (confirmed live, 2026-11-15: the element's
# keys are exactly cwd, opened_at, pid, pid_start, session_id).
#
# Prints the matched object's raw text (one line, newlines stripped) on
# success; nothing, rc 1, if the file is absent/unreadable or no object
# contains this session id.
# True (rc 0) only when <pid> is CONFIRMED gone. Built on instance-id.sh's
# own pid machinery (the file that owns kill -0 and already forces LC_ALL=C
# on a subshell -- not a bare prefix, which misses bash 3.2's builtin --
# around its own error-text match, plus a ps cross-check before calling
# anything gone), never a second, independent kill -0 here, but NOT a bare
# `! _agmsg_pid_alive`: that call answers "is this usable as a liveness
# token at all", and a NO there (an invalid pid shape, or MSYS where it
# cannot ask tasklist at all without a real pid to hand it) is "I don't
# know", not "confirmed dead" -- the review on #1979 caught both: pid "0"
# read back as CONFIRMED DEAD, and a broken `tasklist` on MSYS did too.
# Conservative in the same direction grok-queue.mjs's own pidAlive takes
# (EPERM/unresolvable -> treated as alive). Used by grok-stop.sh to decide
# whether a DIFFERENT session's own stale witness may safely be replaced
# (review on #1979, finding (1)): only when that witness's own recorded
# owner is definitely gone, never merely because this Stop event's
# session_id does not match it.
# The verdict for a session with no leader child of its own, read from the
# grok config ([cli] use_leader) and, when that is on, from whether THIS
# session's process is actually connected to the leader that listens at
# <grok_home>/leader.sock.
#   use_leader false / absent / no config     -> none (not in leader mode)
#   use_leader true, this pid is connected to that leader -> found (shared)
#   use_leader true, connections readable, none is to it  -> none (e.g. a TUI
#     started without a leader, config turned on afterwards)
#   anything unreadable (config, lsof)       -> unknown, with the reason
# The witness is filled once the socket is resolved; while it stays empty (an
# unknown), every Stop re-runs this, so "once per session" holds only when it resolves.
# A leader socket existing is not the evidence: another TUI's leader can
# listen there while this session never attached to it.
# True when every given lsof device address is all zeros (hidden by the kernel).
_agmsg_grok_addresses_hidden() {
  local a
  [ "$#" -gt 0 ] || return 1
  for a in "$@"; do
    case "$a" in 0x*) a="${a#0x}" ;; esac
    case "$a" in ''|*[!0]*) return 1 ;; esac
  done
  return 0
}

# Whether <pid> holds the other end of a connection the leader accepted on
# <sock>, by socket inode: this session's sockets come from <proc>/<pid>/fd
# (socket:[N]), the leader side's peers from `ss -xn`, whose accepted lines read
# "<sock> <inode> * <peer inode>". The path is matched as a whole, so one with
# spaces is still found. 0 connected, 1 not connected, 2 could not tell.
_agmsg_grok_leader_peer_by_inode() {   # <session_pid> <sock>
  local pid="$1" sock="$2" procdir="${AGMSG_GROK_PROC_DIR:-/proc}" fds ss_out line rest inode peer mine=" "
  [ -d "$procdir/$pid/fd" ] || return 2
  command -v ss >/dev/null 2>&1 || return 2
  fds="$(ls -l "$procdir/$pid/fd" 2>/dev/null)" || return 2
  while IFS= read -r line; do
    case "$line" in *"socket:["*"]"*) rest="${line##*socket:[}"; mine="$mine${rest%%]*} " ;; esac
  done <<FDS_END
$fds
FDS_END
  ss_out="$(ss -xn 2>/dev/null)" || return 2
  local local_addr _netid _state _rq _sq re='^(.*[^ ]) +([0-9]+) +\* +([0-9]+) *$'
  while IFS= read -r line; do
    # Netid, State, Recv-Q and Send-Q are fixed single tokens; what follows is
    # "<local address> <local inode> <peer address> <peer inode>". A connection
    # the leader accepted has "*" as its peer address, so the last three tokens
    # are "<inode> * <peer inode>" and everything before them is the local
    # pathname, compared whole (a name that merely ends or starts with the
    # leader's path is another socket).
    read -r _netid _state _rq _sq rest <<EOF_SS
$line
EOF_SS
    [[ $rest =~ $re ]] || continue
    local_addr="${BASH_REMATCH[1]}"
    inode="${BASH_REMATCH[2]}"
    peer="${BASH_REMATCH[3]}"
    [ "$local_addr" = "$sock" ] || continue
    [ -n "$inode" ] || continue
    case "$mine" in *" $peer "*) return 0 ;; esac
  done <<SS_END
$ss_out
SS_END
  return 1
}

_agmsg_grok_shared_leader_socket() {   # <session_pid> <grok_home>
  local pid="$1" grok_home="$2" cfg scan rc=0 sock own own_rc=0 peers all dev line leader_devs="" p name
  declare -F agmsg_grok_use_leader_scan >/dev/null 2>&1 || source "${SCRIPT_DIR:?SCRIPT_DIR is not set}/lib/grok-config.sh"
  cfg="$grok_home/config.toml"
  sock="$grok_home/leader.sock"
  scan="$(agmsg_grok_use_leader_scan "$cfg" 2>/dev/null)" || rc=$?
  if [ "$rc" -ne 0 ]; then
    printf 'unknown\ncould not read use_leader from %s to tell whether grok is in leader mode\n' "$cfg"
    return 0
  fi
  case "$scan" in
    false|absent) printf 'none\n\n'; return 0 ;;
    true) ;;
    *) printf 'unknown\nuse_leader in %s is not a plain true/false (%s), so whether grok is in leader mode cannot be told\n' "$cfg" "$(printf '%s' "$scan" | tr '\t' ' ')"; return 0 ;;
  esac
  if [ ! -S "$sock" ]; then
    printf 'unknown\nuse_leader is on in %s but no grok leader is listening at %s yet\n' "$cfg" "$sock"
    return 0
  fi
  command -v lsof >/dev/null 2>&1 || { printf 'unknown\nlsof is not available to tell whether this grok session is connected to the leader at %s\n' "$sock"; return 0; }
  # This session's unix sockets: the peer of each is "->0x<address>".
  # Where "nothing to list" is told from "could not read": lsof exits 1 both when
  # a process holds no unix socket at all and when a read was denied or failed.
  # stdout and stderr are read together: exit 0 is a listing; exit 1 with
  # NOTHING printed (no stderr either) is the clean "no sockets" case, so no
  # peer; any other exit, or exit 1 with text (a warning or a denial), is
  # "could not tell" -- never folded into "not connected".
  # -w: lsof's own warnings about unrelated file systems (fuse, overlay, nsfs on
  # a Linux desktop) would otherwise read as "could not tell" here.
  own="$(lsof -w -a -p "$pid" -U -Fn 2>&1)" || own_rc=$?
  if [ "$own_rc" -gt 1 ] || { [ "$own_rc" -eq 1 ] && [ -n "$own" ]; }; then
    printf 'unknown\ncould not read this grok session'"'"'s own sockets (lsof exit %s) to tell whether it is connected to the leader at %s\n' "$own_rc" "$sock"
    return 0
  fi
  # lsof 4.95 and later print a unix socket's name with a " type=STREAM" suffix
  # (#2074), so only the address before any space is the peer.
  peers="$(printf '%s\n' "$own" | sed -n 's/^n->\([^ ]*\).*$/\1/p')"
  # Every unix socket: the ones NAMED the leader's socket path, by their own
  # address (the leader's accepted connections; one is each client's peer).
  all="$(lsof -w -U -Fdn 2>/dev/null)" || all=""
  if [ -z "$all" ]; then
    printf 'unknown\ncould not list unix sockets (lsof) to tell whether this grok session is connected to the leader at %s\n' "$sock"
    return 0
  fi
  dev=""
  while IFS= read -r line; do
    case "$line" in
      f*) dev="" ;;
      d*) dev="${line#d}" ;;
      n*) name="${line#n}"; name="${name% type=*}"
          if [ "$name" = "$sock" ] && [ -n "$dev" ]; then leader_devs="$leader_devs $dev "; fi ;;
    esac
  done <<LSOF_END
$all
LSOF_END
  [ -n "$leader_devs" ] || { printf 'unknown\nno process was found holding %s, so this grok session cannot be shown connected to a leader\n' "$sock"; return 0; }
  # Kernel socket addresses hidden (kernel.kptr_restrict, the Ubuntu default):
  # every address reads 0x0, so matching them would call any session connected
  # whenever any leader runs (#2074). The connection is then told by socket
  # inode instead, from this session's own fds and the leader side's peers.
  if _agmsg_grok_addresses_hidden $leader_devs; then
    local by_inode=0
    _agmsg_grok_leader_peer_by_inode "$pid" "$sock" || by_inode=$?
    case "$by_inode" in
      0) printf 'found\n%s\n' "$sock" ;;
      1) printf 'none\n\n' ;;
      *) printf 'unknown\nsocket addresses are hidden on this host (kernel.kptr_restrict), and this grok session'"'"'s sockets could not be matched to the leader at %s by inode (/proc or ss unavailable)\n' "$sock" ;;
    esac
    return 0
  fi
  for p in $peers; do
    case "$leader_devs" in *" $p "*) printf 'found\n%s\n' "$sock"; return 0 ;; esac
  done
  printf 'none\n\n'
}

# agmsg_grok_leader_socket_for <session_pid> <grok_home>
#
# The leader socket a grok-build session is attached to, for the witness.
# Prints two lines: a verdict, then a value.
#   found    <socket>   the socket to record
#   none     (empty)    confirmed: this session has no leader of its own
#   unknown  <reason>   could not tell -- the caller records the reason
#
# GROK_LEADER_SOCKET first: a TUI started with --leader/--leader-socket
# passes it to its hooks. A TUI that reached leader mode through
# `use_leader = true` in config.toml (what `agmsg delivery agmsgd` writes)
# passes nothing (measured live on Grok Build 1.0.77: neither the TUI, its
# leader nor the hook shell carries it), so without this every such seat's
# witness recorded an empty socket and agmsgd never delivered to it.
#
# Otherwise: the leader the TUI itself started is its own child. One
# `ps -A -o pid= -o ppid= -o comm=` lists children by separate pid/ppid
# columns with the command last (so a path with spaces stays whole); a
# child counts only when its executable's basename is exactly `grok` and
# its argv begins exactly `agent leader` -- read from /proc/<pid>/cmdline
# where it exists (NUL-separated, exact), else from `ps -o args=` checked
# against the exact executable path ps gave as its prefix. Its
# --leader-socket is read without splitting on spaces: from cmdline, or on
# macOS from the leader's own bound unix socket (`lsof -U`, one call, only
# when the flag is present). With no flag, grok's default
# GROK_HOME/leader.sock.
#
# No child leader is not yet "none". With use_leader = true, the second and
# later TUIs on one GROK_HOME attach to the leader the first one started
# (GROK_HOME/leader.sock) and have no leader child of their own; it is this
# session's leader when the session's own process is connected to it
# (_agmsg_grok_shared_leader_socket). A TUI that is not in leader mode stays
# "none": the witness keeps an empty socket, so agmsgd still never connects to
# (or has a leader started for) a seat that is not in leader mode. Recording a
# socket nothing listens on starts nothing either: the channel probes the
# socket before it spawns anything and stops at leader_not_running. Not on
# Windows.
agmsg_grok_leader_socket_for() {
  local pid="$1" grok_home="$2" table rc=0 cpid cppid comm args rest sock="" found_leader=0 arg prev="" lsof_out
  # The /proc root, overridable only so a test can stand in for it on any OS.
  local proc="${AGMSG_GROK_PROC_DIR:-/proc}"
  if [ -n "${GROK_LEADER_SOCKET:-}" ]; then
    printf 'found\n%s\n' "$GROK_LEADER_SOCKET"
    return 0
  fi
  case "$pid" in ''|*[!0-9]*) printf 'unknown\nno session process id to look for its leader under\n'; return 0 ;; esac
  case "${MSYSTEM:-}" in MINGW*|MSYS*|UCRT*|CLANG*) printf 'unknown\nfinding grok'"'"'s leader by its process is not supported on Windows; start grok with --leader-socket\n'; return 0 ;; esac
  table="$(LC_ALL=C ps -A -o pid= -o ppid= -o comm= 2>&1)" || rc=$?
  if [ "$rc" -ne 0 ] || [ -z "$table" ]; then
    printf 'unknown\ncould not list processes to find grok'"'"'s leader (ps exit %s: %s)\n' "$rc" "$(printf '%s\n' "$table" | head -1)"
    return 0
  fi
  while read -r cpid cppid comm; do
    [ "$cppid" = "$pid" ] || continue
    [ "${comm##*/}" = grok ] || continue
    if [ -r "$proc/$cpid/cmdline" ]; then
      # Exact argv, one element per line (NUL-separated in the kernel).
      # A grok child whose argv cannot be read is "could not tell", never
      # silently skipped into "no leader".
      if ! args="$(tr '\0' '\n' < "$proc/$cpid/cmdline" 2>/dev/null)" || [ -z "$args" ]; then
        printf 'unknown\ncould not read the arguments of grok process %s to tell whether it is the leader\n' "$cpid"
        return 0
      fi
      [ "$(printf '%s\n' "$args" | sed -n '2p')" = agent ] || continue
      [ "$(printf '%s\n' "$args" | sed -n '3p')" = leader ] || continue
      found_leader=1
      while IFS= read -r arg; do
        case "$prev" in --leader-socket) sock="$arg"; break ;; esac
        case "$arg" in --leader-socket=*) sock="${arg#--leader-socket=}"; break ;; esac
        prev="$arg"
      done <<ARGV_END
$args
ARGV_END
    else
      if ! args="$(LC_ALL=C ps -p "$cpid" -o args= 2>/dev/null)" || [ -z "$args" ]; then
        printf 'unknown\ncould not read the arguments of grok process %s to tell whether it is the leader\n' "$cpid"
        return 0
      fi
      case "$args" in "$comm agent leader"|"$comm agent leader "*) ;; *) continue ;; esac
      found_leader=1
      rest="${args#"$comm agent leader"}"
      case " $rest " in
        *" --leader-socket "*|*" --leader-socket="*)
          lsof_out="$(lsof -a -p "$cpid" -U -Fn 2>/dev/null | sed -n 's/^n\(\/.*\)$/\1/p' | sort -u)" || lsof_out=""
          if [ -n "$lsof_out" ] && [ "$(printf '%s\n' "$lsof_out" | grep -c .)" -eq 1 ]; then
            sock="$lsof_out"
          else
            printf 'unknown\ngrok'"'"'s leader (pid %s) was started with --leader-socket, but its socket path could not be read\n' "$cpid"
            return 0
          fi
          ;;
      esac
    fi
    break
  done <<TABLE_END
$table
TABLE_END
  if [ "$found_leader" -eq 0 ]; then
    _agmsg_grok_shared_leader_socket "$pid" "$grok_home"
    return 0
  fi
  [ -n "$sock" ] || sock="$grok_home/leader.sock"
  printf 'found\n%s\n' "$sock"
}

# Reads agmsg_grok_leader_socket_for's two lines into LEADER_SOCKET and
# LEADER_SOCKET_UNKNOWN (the reason, when the verdict was "unknown").
# shellcheck disable=SC2034  # LEADER_SOCKET / LEADER_SOCKET_UNKNOWN are read by the sourcing hook
agmsg_grok_resolve_leader_socket() {   # <session_pid> <grok_home>
  local out verdict value
  out="$(agmsg_grok_leader_socket_for "$1" "$2" 2>/dev/null || true)"
  verdict="$(printf '%s\n' "$out" | sed -n '1p')"
  value="$(printf '%s\n' "$out" | sed -n '2p')"
  LEADER_SOCKET=""
  LEADER_SOCKET_UNKNOWN=""
  case "$verdict" in
    found) LEADER_SOCKET="$value" ;;
    none) ;;
    *) LEADER_SOCKET_UNKNOWN="${value:-could not tell whether grok has a leader for this session}" ;;
  esac
}

agmsg_grok_pid_definitely_dead() {
  local pid="$1"
  _agmsg_pid_valid "$pid" || return 1
  # MSYS liveness goes through tasklist, not a signal -- a failure there is
  # "could not observe", never "observed gone". Recovery stays withheld
  # (status shows the pending reason) rather than guessed at.
  case "${MSYSTEM:-}" in MINGW*|MSYS*|UCRT*|CLANG*) return 1 ;; esac
  ! _agmsg_pid_alive_local "$pid"
}

agmsg_grok_active_session_lookup() {
  local path="$1" sid="$2"
  [ -f "$path" ] || return 1
  awk -v sid="\"$sid\"" '
    BEGIN { depth = 0; buf = "" }
    {
      line = $0
      for (i = 1; i <= length(line); i++) {
        c = substr(line, i, 1)
        if (c == "{") {
          depth++
          if (depth == 1) buf = ""
        }
        if (depth >= 1) buf = buf c
        if (c == "}") {
          if (depth == 1 && index(buf, sid) > 0) { print buf; found = 1; exit }
          depth--
        }
      }
    }
    END { exit (found ? 0 : 1) }
  ' "$path"
}
