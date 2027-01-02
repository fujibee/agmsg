#!/usr/bin/env bash
# A team that syncs on demand (`remote.sh sync-mode <team> fetch`) has no engine:
# send and inbox run one bounded round trip themselves. This is the shared part.
# Everything here is a shell builtin except the `remote.sh fetch` call (twice at
# most, when another fetch of the team was running) and a `sleep` a second while
# waiting for that one.

_AGMSG_FETCH_TEAM_SRC="${BASH_SOURCE[0]:-$0}"
case "$_AGMSG_FETCH_TEAM_SRC" in */*) _AGMSG_FETCH_TEAM_DIR="${_AGMSG_FETCH_TEAM_SRC%/*}" ;; *) _AGMSG_FETCH_TEAM_DIR=. ;; esac
unset _AGMSG_FETCH_TEAM_SRC

# agmsg_team_syncs_on_demand <team> -> 0 when the team's mode record says fetch.
agmsg_team_syncs_on_demand() {
  local root="${AGMSG_SYNC_CONNECTION_DIR:-$_AGMSG_FETCH_TEAM_DIR/../..}" mode=""
  [ -f "$root/run/remote-sync.$1.mode" ] && { IFS= read -r mode < "$root/run/remote-sync.$1.mode" || true; }
  [ "${mode%$'\r'}" = fetch ]
}

# agmsg_fetch_lock_live <lock-file> -> 0 while the lock names a process that is
# still running (the pid read from the lock's JSON, then the shared liveness check:
# a signal the sandbox refuses counts as alive, and ps must agree before a pid is
# called gone). A lock whose holder is gone is stale; remote.sh fetch replaces it
# itself. The check is loaded here, the one place that needs it, so a send or an
# inbox that never meets another fetch does not read it; a live holder costs no
# process, only a holder that looks gone is asked of ps.
agmsg_fetch_lock_live() {
  local doc="" pid=""
  [ -f "$1" ] || return 1
  IFS= read -r doc < "$1" 2>/dev/null || [ -n "$doc" ] || return 1
  [[ "$doc" =~ \"pid\":([0-9]+) ]] || return 1
  pid="${BASH_REMATCH[1]}"
  if ! declare -F _agmsg_pid_alive_local >/dev/null 2>&1; then
    # shellcheck source=instance-id.sh
    . "$_AGMSG_FETCH_TEAM_DIR/instance-id.sh" 2>/dev/null || { ps -p "$pid" >/dev/null 2>&1; return; }
  fi
  _agmsg_pid_alive_local "$pid"
}

# How long the key step may run, in seconds. A plain shell variable assigned at load, not read from the
# environment: a test shell sets it after sourcing this file.
_agmsg_key_step_limit=25

# The key step runs as its own process group (job control gives a background job its own group). The group
# holds the step AND a sleeper that kills the whole group at the limit, so the limit holds whoever dies: the
# caller only waits for the group's end, and if the caller is stopped (agmsgd stops a delivery after its own
# timeout) the sleeper still ends the step. No daemon and no file are kept; a group that finished early
# takes its sleeper down with it. KILL, not TERM: the install is atomic (temp + link or rename), so a cut
# leaves no half key, and a step that ignores TERM cannot outlive its limit.
_agmsg_run_key_step() {
  local remote="$1" team="$2" limit="$3"
  bash -c '
    AGMSG_FETCH_KEY_WAIT=1 bash "$1" escrow-sync "$2" --fetch 3>&- 4>&- & step=$!
    ( trap '"'"'kill "$nap" 2>/dev/null; exit 0'"'"' TERM; sleep "$3" 3>&- 4>&- & nap=$!; wait "$nap"; kill -KILL 0 ) 3>&- 4>&- & dog=$!
    wait "$step"; rc=$?
    kill "$dog" 2>/dev/null; wait "$dog" 2>/dev/null
    exit "$rc"
  ' _ "$remote" "$team" "$limit"
}

# agmsg_fetch_round <team> <seconds>
# One bounded round trip. Sets AGMSG_FETCH_REASON (one line, no address). Returns 0
# only when the round trip finished AND the store itself reports nothing left
# unsent ("queued here: 0"): then everything stored before the call, including the
# message that was just sent, is on the server. Anything else is "not acknowledged",
# with the reason.
agmsg_fetch_round() {
  local team="$1" seconds="$2" remote="$_AGMSG_FETCH_TEAM_DIR/../remote.sh" out="" err_file rc=0 line=""
  local root="${AGMSG_SYNC_CONNECTION_DIR:-$_AGMSG_FETCH_TEAM_DIR/../..}" started="$SECONDS" left
  AGMSG_FETCH_REASON=""
  AGMSG_FETCH_MARKS_OWED=0
  [ -f "$remote" ] || { AGMSG_FETCH_REASON="remote.sh is not installed here"; return 1; }
  err_file="$(mktemp "${TMPDIR:-/tmp}/agmsg-fetch-round.XXXXXX")" || { AGMSG_FETCH_REASON="no temporary file could be made"; return 1; }
  local flags_file
  flags_file="$(mktemp "${TMPDIR:-/tmp}/agmsg-fetch-flags.XXXXXX")" || flags_file=""
  export AGMSG_FETCH_FLAGS_FILE="$flags_file"
  out="$(bash "$remote" fetch "$team" --bound "$seconds" --no-keys 2>"$err_file")" || rc=$?
  # Another fetch of this team (agmsgd's tick, another seat) holds the team's
  # fetch lock: wait, within this call's own bound, for it to finish, then run
  # this round trip once. One `sleep` a second while waiting, never past the
  # bound; nothing extra runs when the lock was free.
  if [ "$rc" -eq 75 ]; then
    while agmsg_fetch_lock_live "$root/run/remote-fetch.$team.lock" && [ $((SECONDS - started)) -lt "$seconds" ]; do
      sleep 1
    done
    left=$((seconds - (SECONDS - started)))
    if [ "$left" -ge 1 ]; then
      rc=0
      out="$(bash "$remote" fetch "$team" --bound "$left" --no-keys 2>"$err_file")" || rc=$?
    fi
  fi
  # 18: the one-shot engine says a newer team key is needed. This round trip left the key step out for speed,
  # so run it once, here, and repeat the round trip once. The key step has its OWN limit (25 s, not part of
  # the command's bound: a read with 5 s would stop it every time and the host would never get the key),
  # and the repeated round trip gets a fresh bound of the command's own size. It runs only on that stated
  # status, so an ordinary round trip pays nothing for it. No approval page
  # is opened from here (escrow-sync --fetch never asks for one). When the key step fails, its own
  # reason is what the person reads.
  local key_reason="" key_err="" key_rc=0
  if [ "$rc" -eq 18 ]; then
    if key_err="$(mktemp "${TMPDIR:-/tmp}/agmsg-fetch-key.XXXXXX")"; then
      # It runs in the background and is stopped at its own limit (its own network calls end by their own
      # limits afterwards).
      set -m
      _agmsg_run_key_step "$remote" "$team" "$_agmsg_key_step_limit" >/dev/null 2>"$key_err" 3>&- 4>&- &
      local key_pid=$!
      set +m
      wait "$key_pid" || key_rc=$?
      # Killed by its own sleeper at the limit: say so.
      if [ "$key_rc" -eq 137 ]; then
        key_rc=124
        echo "the key step did not finish within its limit (${_agmsg_key_step_limit} s)" >> "$key_err"
      fi
      while IFS= read -r line || [ -n "$line" ]; do [ -z "$line" ] || key_reason="$line"; done < "$key_err"
      rm -f "$key_err"
      key_reason="${key_reason#agmsg: }"
      case "$key_reason" in *agsy_*) key_reason="${key_reason%%agsy_*}(address withheld)" ;; esac
      if [ "$key_rc" -eq 10 ]; then
        rc=0
        out="$(bash "$remote" fetch "$team" --bound "$seconds" --no-keys 2>"$err_file")" || rc=$?
        key_reason=""
      elif [ "$key_rc" -ne 0 ] && [ -z "$key_reason" ]; then
        key_reason="the key step failed (exit $key_rc)"
      fi
    fi
  fi
  while IFS= read -r line || [ -n "$line" ]; do [ -z "$line" ] || AGMSG_FETCH_REASON="$line"; done < "$err_file"
  rm -f "$err_file"
  AGMSG_FETCH_REASON="${AGMSG_FETCH_REASON#agmsg: }"
  # The mail was read to the end but the bound ran out while this machine's read marks were on their way:
  # they go with the next round trip, and a caller does not start another bounded step for them. Read for
  # the two successful endings (0, and 3 with outgoing mail still queued).
  if [ -n "$flags_file" ]; then
    if [ -s "$flags_file" ] && { [ "$rc" -eq 0 ] || [ "$rc" -eq 3 ]; }; then
      AGMSG_FETCH_MARKS_OWED=1
      AGMSG_FETCH_REASON="timed out after ${seconds} s (bound ${seconds} s)"
    fi
    rm -f "$flags_file"
  fi
  unset AGMSG_FETCH_FLAGS_FILE
  case "$rc" in
    0)
      case "$out" in
        *"queued here: 0."*) return 0 ;;
      esac
      AGMSG_FETCH_REASON="the round trip finished but did not confirm that nothing is left unsent"
      return 1 ;;
    75) AGMSG_FETCH_REASON="another fetch of this team is running" ;;
    # 4: the server was reached; this computer is still reading older messages (a long backlog, read a page at a
    # time inside the bound). AGMSG_FETCH_BEHIND is the number still to read.
    4) AGMSG_FETCH_BEHIND=""
       [[ "$AGMSG_FETCH_REASON" =~ about\ ([0-9]+)\ to\ go ]] && AGMSG_FETCH_BEHIND="${BASH_REMATCH[1]}"
       AGMSG_FETCH_REASON="this computer first reads what it missed (about ${AGMSG_FETCH_BEHIND:-many} messages to go)" ;;
    14) AGMSG_FETCH_REASON="timed out after ${seconds} s (bound ${seconds} s)" ;;
    18) if [ -n "$key_reason" ]; then
          case "$key_rc:$key_reason" in
            11:*|16:*|1:"This computer needs a newer key for this team. If the team keeps its own key, on a computer that has it, run: bash <that-install>/scripts/key.sh handoff "*) AGMSG_FETCH_REASON="$key_reason" ;;
            *) AGMSG_FETCH_REASON="a newer team key is needed and could not be fetched: $key_reason" ;;
          esac
        fi ;;
    *) [ -n "$AGMSG_FETCH_REASON" ] || AGMSG_FETCH_REASON="the round trip failed (exit $rc)" ;;
  esac
  return "$rc"
}

# agmsg_read_flush <team> <seconds>
# Sends this machine's read marks to the server and nothing else: one `remote-sync.sh
# read-flush` (one Node process; no push, no pull, no roster). Returns 0 when the server
# took them. Otherwise sets AGMSG_FETCH_REASON (one line, no address) and returns non-zero;
# the marks stay here and go out with the next round trip.
agmsg_read_flush() {
  local team="$1" seconds="$2" sync="$_AGMSG_FETCH_TEAM_DIR/../remote-sync.sh" err_file rc=0 line=""
  AGMSG_FETCH_REASON=""
  [ -f "$sync" ] || { AGMSG_FETCH_REASON="remote-sync.sh is not installed here"; return 1; }
  err_file="$(mktemp "${TMPDIR:-/tmp}/agmsg-read-flush.XXXXXX")" || { AGMSG_FETCH_REASON="no temporary file could be made"; return 1; }
  bash "$sync" read-flush --team "$team" --max-seconds "$seconds" >/dev/null 2>"$err_file" || rc=$?
  while IFS= read -r line || [ -n "$line" ]; do [ -z "$line" ] || AGMSG_FETCH_REASON="$line"; done < "$err_file"
  rm -f "$err_file"
  AGMSG_FETCH_REASON="${AGMSG_FETCH_REASON#agmsg: }"
  case "$AGMSG_FETCH_REASON" in *agsy_*) AGMSG_FETCH_REASON="${AGMSG_FETCH_REASON%%agsy_*}(address withheld)" ;; esac
  [ "$rc" -eq 0 ] && return 0
  case "$rc" in
    14) AGMSG_FETCH_REASON="timed out after ${seconds} s (bound ${seconds} s)" ;;
    *) [ -n "$AGMSG_FETCH_REASON" ] || AGMSG_FETCH_REASON="the upload failed (exit $rc)" ;;
  esac
  return "$rc"
}

# agmsg_unattended_host -> 0 when this install's recorded terminal is woken by its own runtime or
# routine (terminal.conf wake=hook: muse, grokbot, dots). Nobody waits at a prompt there, and a
# check runs every few minutes, so a fetch may take longer. Builtins only.
agmsg_unattended_host() {
  local root="${AGMSG_SYNC_CONNECTION_DIR:-$_AGMSG_FETCH_TEAM_DIR/../..}" t="" line
  { IFS= read -r t < "$root/run/install-terminal"; } 2>/dev/null || true
  t="${t%$'\r'}"
  case "$t" in ''|*[!a-z0-9_-]*) return 1 ;; esac
  [ -f "$_AGMSG_FETCH_TEAM_DIR/../drivers/terminals/$t/terminal.conf" ] || return 1
  while IFS= read -r line || [ -n "$line" ]; do
    [ "${line%$'\r'}" = "wake=hook" ] && return 0
  done < "$_AGMSG_FETCH_TEAM_DIR/../drivers/terminals/$t/terminal.conf"
  return 1
}

# agmsg_fetch_bound <variable name> <default> -> a whole number of seconds, 1..60; on a host nobody
# waits at (agmsg_unattended_host) the default is 120 and the most 600.
agmsg_fetch_bound() {
  local value="${!1:-}" def="$2" max=60
  if agmsg_unattended_host; then def=120; max=600; fi
  case "$value" in ''|*[!0-9]*) value="$def" ;; esac
  { [ "$value" -ge 1 ] && [ "$value" -le "$max" ]; } || value="$def"
  printf '%s' "$value"
}
