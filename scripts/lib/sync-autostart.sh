# Start a connected team's sync engine when an agent turns up (#774).
#
# A machine restart leaves every sync engine dead and nothing restarts one. The
# agent keeps working, `send` keeps committing locally, and nothing reaches the
# other machines until a person happens to type `remote sync start`. #765 made
# that visible; a warning still asks a person to do what the machine can do.
#
# Sourced by the two places an agent establishes what it is:
#   scripts/session-start.sh   — where the monitor is started
#   scripts/actas-claim.sh     — where a session takes on a role, and a team
#
# ONE ENGINE PER (MACHINE, TEAM) IS NOT ENFORCED HERE, AND MUST NOT BE.
#
# `cmd_sync_start` already takes `agmsg_lock_acquire "$TEAMS_DIR/<team>"`, and
# under that lock it answers `Sync engine already running (pid N).` and returns
# 0. The pidfile is per team. So the invariant holds by construction in the
# command, and this calls the command.
#
# The alternative — checking the pidfile here and starting only when it looks
# dead — puts a SECOND answer to "is it running?" in the tree, outside the lock
# that makes the first one true. Two answers to that question diverge exactly
# when several sessions open at once, which is the case this exists for: they
# race for the lock, one starts the engine, the rest are told `already running`
# and carry on. That behaviour is the command's, and it is inherited rather than
# reproduced.
#
# THE BINDING CHECK IS INHERITED TOO. `cmd_sync_start` refuses a team with no
# active binding and a disconnected team, by name, before it starts anything.
# Filtering on the binding here would be the same duplication one level up.
#
# NOTHING HERE MAY FAIL A SESSION, AND FAILING INCLUDES BEING SLOW.
#
# Returning 0 on every path is only half of it — the first version did that and
# still ran `sync start` synchronously, which means `actas` did not print
# `status=ok` and session start did not emit the Monitor directive until the
# engine was ready. `cmd_sync_start` waits for a readiness nonce (~16s of its
# own before it gives up), takes a per-team lock others may be holding, and can
# be stuck for as long as its child is. Multiplied by the number of connected
# teams, in the critical path of an agent opening. A release-blocker fix that
# can stop a session from starting is not a fix (raised in review).
#
# So each start runs in the BACKGROUND and this waits, at most, for a whole-call
# budget shared by every team. When the budget runs out the child is LEFT
# RUNNING rather than killed: it may be seconds from having started the engine,
# and killing it could leave a half-made pidfile behind. What stops is the
# WAITING. The session goes on and the line says a start is still in flight.

# The recorded start (set_by "start:<pid>.<n>", written by a guarded `daemon.sh start`) is under
# way only if that pid is alive AND its command line is `<shell> <this install's scripts/daemon.sh>
# start ...`: after a reboot the same number can belong to anything. The path must be the whole
# argument right after the shell (a similarly named script, another install whose path ends the same
# way, or a process that only mentions the path does not count); the command line is read as text, so
# a path with spaces works, and both sides are compared as physical directories. Where the command
# line cannot be read (Git Bash has no `ps -o`) the answer is "not ours": the guarded start that
# follows cannot double an owner.
_agmsg_start_process_is_ours() {   # <set_by> <install root>
  local pid="${1#start:}" cmd rest path want got
  pid="${pid%%.*}"
  case "$pid" in ''|*[!0-9]*|0|1) return 1 ;; esac
  # The shared liveness check (a refused signal is not "gone"); loaded here when the caller has
  # not read the daemon state yet, which is what normally brings it in.
  if ! declare -F _agmsg_pid_alive_local >/dev/null 2>&1; then
    # shellcheck source=instance-id.sh
    . "${BASH_SOURCE[0]%/*}/instance-id.sh" || return 1
  fi
  _agmsg_pid_alive_local "$pid" || return 1
  # -ww: a ps that is not on a terminal may cut the command to the terminal width.
  cmd="$(ps -ww -o command= -p "$pid" 2>/dev/null)" || return 1
  cmd=" $cmd "
  # <shell> <path>/scripts/daemon.sh start ...: the path is the whole argument after the shell.
  rest="${cmd#*sh }"
  case "$rest" in *"/scripts/daemon.sh start "*) ;; *) return 1 ;; esac
  path="${rest%%/scripts/daemon.sh start *}"
  # The same directory, whatever way each side spelled it (a symlinked skills directory).
  want="$(cd -P -- "$2" 2>/dev/null && pwd -P)" || return 1
  got="$(cd -P -- "$path" 2>/dev/null && pwd -P)" || return 1
  [ "$got" = "$want" ]
}

# Under sync mode agmsgd starting the engines is agmsgd's job, and a down agmsgd is brought back
# here. Returns 1 when this install is not in agmsgd mode (nothing done). Sets
# AGMSG_AGMSGD_BRINGBACK_DONE=1 once it has looked, and AGMSG_AGMSGD_START_LAUNCHED=1 when it has
# just launched a start, so the delivery section of the same session start does not say "not
# running" about an agmsgd that is on its way up. Prints a line only for a failed earlier start
# or when agmsgd is down and not started.
agmsg_agmsgd_bring_back() {   # <remote.sh path>
  local remote_sh="$1" _mode_file _mode=""
  _mode_file="${remote_sh%/scripts/remote.sh}/run/sync-mode"
  # Read with builtins: no head or tr process at session start.
  if [ -f "$_mode_file" ]; then IFS= read -r _mode < "$_mode_file" || true; _mode="${_mode//[ $'\r']/}"; fi
  [ "$_mode" = agmsgd ] || return 1
  AGMSG_AGMSGD_BRINGBACK_DONE=1
  AGMSG_AGMSGD_START_LAUNCHED=0
  if ! declare -F agmsg_close_inherited_fds >/dev/null 2>&1; then
    local _lib_dir="${BASH_SOURCE[0]%/*}"
    [ -r "$_lib_dir/close-fds.sh" ] && . "$_lib_dir/close-fds.sh"
  fi
  if ! declare -F agmsg_daemon_read_state >/dev/null 2>&1; then
    # shellcheck source=daemon-state.sh
    . "${BASH_SOURCE[0]%/*}/daemon-state.sh"
  fi
  agmsg_daemon_read_state
  # Test-only stand-in for the health this machine would read (a sandbox's "unchecked").
  [ -z "${AGMSG_TEST_SESSION_DAEMON_HEALTH:-}" ] || AGMSGD_HEALTH="$AGMSG_TEST_SESSION_DAEMON_HEALTH"
  # A state that cannot be read from here is not called down: no line, no start.
  [ "${AGMSGD_HEALTH:-unknown}" != unchecked ] || return 0
  local _root="${remote_sh%/scripts/remote.sh}"
  if [ "${AGMSGD_HEALTH:-unknown}" = ready ]; then
    # Up again: a record of an earlier failed start is stale now, so a later crash does not
    # print "could not be started" before any new start has failed.
    [ ! -f "$_root/run/down/agmsgd.json" ] || AGMSG_DOWN_NOTICE_ROOT="$_root" down_notice_clear agmsgd 2>/dev/null || true
    return 0
  fi
  # agmsgd is confirmed down and not turned off (on, or never written on an agmsgd-mode
  # install): bring it back, detached, without waiting, saying nothing when it works. The start
  # is decided under the install operation lock: with ten sessions opening at once after a
  # reboot the first one moves op_gen and the rest do nothing; an intent of off is never started.
  # No login service is registered. A start that fails leaves the down notice that `daemon
  # start` or this child records, and the next session start says so (below).
  if [ "${AGMSGD_HEALTH:-}" = stopped ] && [ "${AGMSGD_DESIRED:-}" != off ] && [ -f "$_root/scripts/daemon.sh" ]; then
    local _gen _flag _row _by _age _ostate _opid _oage _upd=0 _now _out
    # An update is stopping and restarting agmsgd right now (the marker it writes, believed for
    # two minutes like the "stopped while enabled" warning): the update's own restart starts it,
    # and a start here would move op_gen under it. A killed update cannot hold this for good.
    if [ -f "$_root/run/agmsgd-updating" ]; then
      IFS= read -r _upd < "$_root/run/agmsgd-updating" || _upd=0
      case "$_upd" in ''|*[!0-9]*) _upd=0 ;; esac
      _now="$(date +%s)" || _now=0
      if [ "$_upd" -gt 0 ] && [ "$_now" -gt 0 ] && [ "$((_now - _upd))" -ge 0 ] && [ "$((_now - _upd))" -lt 120 ]; then return 0; fi
    fi
    # One read: the generation, who wrote the intent last and how many seconds ago. A start by
    # `daemon start` less than 30 s ago is under way even if the owner has not claimed yet, so a
    # session opening in that gap does not start a second one -- but only while that start's
    # process is alive and really is this install's daemon.sh (see _agmsg_start_process_is_ours).
    # A normal open with query_only, not -readonly: a -readonly connection cannot open the live WAL
    # file after its last writer died uncleanly (lib/sqlite-output.sh), which would read as no row
    # and skip the start. The file is checked first, so a missing install.db is never created.
    _row=""
    [ ! -f "$_root/run/install.db" ] || _row="$(sqlite3 -batch -cmd '.timeout 100' -separator ' ' "$_root/run/install.db" "pragma query_only=1; SELECT i.op_gen, COALESCE(i.set_by,'-'), COALESCE(CAST(strftime('%s','now') - strftime('%s', i.set_at) AS INTEGER), 9999), o.state, COALESCE(o.executor_pid,0), COALESCE(CAST(strftime('%s','now') - strftime('%s', o.started_at) AS INTEGER), 9999) FROM daemon_intent i CROSS JOIN daemon_owner o;" 2>/dev/null)" || _row=""
    read -r _gen _by _age _ostate _opid _oage <<< "$_row"
    case "$_gen" in ''|*[!0-9]*) _gen="" ;; esac
    case "$_age" in ''|*[!0-9]*) _age=9999 ;; esac
    if [ "${_by%%:*}" = start ] && [ "$_age" -lt 30 ] && _agmsg_start_process_is_ours "$_by" "$_root"; then _gen=""; fi
    # A start or stop under way is left alone only while it is young AND its executor is alive
    # (a record a reboot or a kill left behind is neither, and goes to the guarded start).
    case "$_ostate" in
      starting|stopping)
        case "$_opid:$_oage" in
          *[!0-9:]*|0:*|1:*|:*) ;;
          *) if [ "${_oage:-9999}" -lt 60 ] && _agmsg_pid_alive_local "$_opid"; then return 0; fi ;;
        esac ;;
    esac
    if [ -n "$_gen" ]; then
      if [ "${AGMSGD_DESIRED:-}" = on ]; then _flag=--only-if-op-gen; else _flag=--unless-off-at-op-gen; fi
      (
        agmsg_close_inherited_fds
        _out="$(bash "$_root/scripts/daemon.sh" start "$_flag" "$_gen" </dev/null 2>&1)" || {
          # An install or update holding the operation lock (or a lock another command holds for
          # a moment) is not a failed start: nothing is recorded, the update starts agmsgd itself.
          case "$_out" in
            *"install or update is running"*|*"could not acquire the install operation lock"*) ;;
            *) [ -f "$_root/run/down/agmsgd.json" ] ||
                 AGMSG_DOWN_NOTICE_ROOT="$_root" down_notice_set agmsgd down "agmsgd could not be started at session start" \
                   "$(agmsg_shq "$_root/scripts/agmsg") daemon start" 2>/dev/null || true ;;
          esac
        }
      ) </dev/null >/dev/null 2>&1 3>&- 4>&- &
      disown 2>/dev/null || true
      AGMSG_AGMSGD_START_LAUNCHED=1
    fi
    # An earlier start that failed: say so once per session start, with the one command.
    [ ! -f "$_root/run/down/agmsgd.json" ] || echo "agmsg: sync mode is agmsgd but agmsgd could not be started, so no team is syncing. Start it: bash $(printf '%q' "$_root/scripts/agmsg") daemon start"
    return 0
  fi
  echo "agmsg: sync mode is agmsgd but agmsgd is not running, so no team is syncing. Start it: agmsg daemon start"
  return 0
}

# Usage: agmsg_sync_autostart <remote.sh path> <team>...
#
# Prints, at most, one block: the teams whose engines this call started, and the
# teams it could not start. A team whose engine was already running produces no
# output at all — starting is a side effect the person did not ask for in this
# moment, and "nothing changed" is not news.
agmsg_sync_autostart() {
  local remote_sh="$1"; shift
  # Sourced here rather than at file scope: this file is sourced by two hooks,
  # and pulling in a second file at their top level is a cost they pay whether
  # or not anything is started.
  if ! declare -F agmsg_close_inherited_fds >/dev/null 2>&1; then
    local _lib_dir="${BASH_SOURCE[0]%/*}"
    # shellcheck source=scripts/lib/close-fds.sh
    [ -r "$_lib_dir/close-fds.sh" ] && . "$_lib_dir/close-fds.sh"
  fi
  [ -x "$remote_sh" ] || return 0
  [ $# -gt 0 ] || return 0
  # Under agmsgd mode starting is agmsgd's job (and `sync stop` there is respected); a down
  # agmsgd is brought back by agmsg_agmsgd_bring_back, which session-start.sh has already run
  # before the delivery section (it is not run twice).
  local _mode_file="${remote_sh%/scripts/remote.sh}/run/sync-mode" _mode=""
  if [ -f "$_mode_file" ]; then IFS= read -r _mode < "$_mode_file" || true; _mode="${_mode//[ $'\r']/}"; fi
  if [ "$_mode" = agmsgd ]; then
    [ "${AGMSG_AGMSGD_BRINGBACK_DONE:-0}" = 1 ] || agmsg_agmsgd_bring_back "$remote_sh"
    return 0
  fi
  if ! declare -F _agmsg_dir_take >/dev/null 2>&1; then
    # shellcheck source=registry-lock.sh
    . "${BASH_SOURCE[0]%/*}/registry-lock.sh"
  fi

  # Seconds, for the whole call. Overridable so a test can drive the deadline
  # without waiting for it, and so an operator on a slow machine can raise it.
  local budget="${AGMSG_SYNC_AUTOSTART_TIMEOUT_S:-5}"
  local elapsed_start=$SECONDS

  local team out rc tmp started="" failed="" slow=""
  # A team that syncs on demand has no engine to start: skipped here, by reading
  # its mode record (a shell builtin, no process), before anything is spawned.
  local _mode_root="${AGMSG_SYNC_CONNECTION_DIR:-${remote_sh%/scripts/remote.sh}}" _mode_line
  for team in "$@"; do
    [ -n "$team" ] || continue
    _mode_line=""
    [ -f "$_mode_root/run/remote-sync.$team.mode" ] && { IFS= read -r _mode_line < "$_mode_root/run/remote-sync.$team.mode" || true; }
    [ "${_mode_line%$'\r'}" = fetch ] && continue
    # WHY THERE IS NO REFUSAL CHECK HERE, having had one (#773).
    #
    # The version of this that read `remote.sh status` before each start
    # existed to stop a restart loop: the engine used to EXIT when the server
    # refused, so auto-start would raise it again on the next session and it
    # would exit again.
    #
    # #792 removed that. The engine now records the refusal, backs off to its
    # longest interval and keeps the loop — `sleepCall(MAX_BACKOFF_MS);
    # continue;` — so starting a refused team costs one quiet process that
    # reports the reason through `status`, and there is no loop to prevent.
    #
    # The check was not free. It put a second command in the path where a
    # session prints its Monitor directive, and bounding it correctly took a
    # background wrapper, a watchdog, a shared deadline, a grace period and a
    # reaping rule — seven review rounds of machinery to make a lookup safe
    # that the thing it protected against no longer needs. Reading the engine
    # is what settled it, not the review count.
    # A START THAT DID NOT HAPPEN IS A FAILED START, AND IS SAID SO (#810).
    #
    # This used to `return 0` here. Three things went with it: no engine was
    # started, NOTHING was printed — the started/slow/failed blocks are all
    # built after the loop, so leaving early skips every one of them — and the
    # teams after this one were abandoned without being tried.
    #
    # The cost is specific. #761/#765 exist so that "connected, and not
    # syncing" is never silent, and #775 replaced their warning with this
    # function on the stated grounds that the warning survives whenever a start
    # fails. On this path it did not: the operator was told nothing, which is
    # the exact state those issues were opened about, reachable by another door.
    #
    # `mktemp` failing is not a missing binary — it is `TMPDIR` unset to a path
    # that does not exist, or not writable, or a full filesystem. The last one
    # is uncomfortable here, because a start that outruns its budget
    # deliberately leaves its two temp files behind, so this feature can
    # contribute to the condition that used to silence it.
    tmp="$(mktemp 2>/dev/null)" || tmp=""
    if [ -z "$tmp" ]; then
      failed="$failed$team	could not create a temporary file (is the temp filesystem full or unwritable?)"$'\n'
      continue
    fi
    # stderr folded in: `cmd_sync_start` says why it refused on stderr, and that
    # sentence is the useful half of a failure. Swallowing it would leave this
    # printing "could not start" with the reason on the floor.
    # THE QUESTION IS "HAS IT FINISHED?", NOT "IS IT ALIVE?".
    #
    # The child writes its exit status to a sentinel as its last act, and this
    # polls for the sentinel. No pid is examined, so no liveness check is made
    # — which is what `scripts/lib/instance-id.sh`'s `_agmsg_pid_alive` exists
    # to own, and what a bare `kill -0` here would have duplicated badly (a
    # repo-wide check catches that; mine reached CI before I did).
    #
    # It is also the more exact question. `kill -0` succeeds for a child that
    # has exited and not been reaped, so polling liveness would have waited
    # past the moment the answer was available.
    # DETACHED FROM THIS CALLER'S STREAMS, and that is not tidiness.
    #
    # The child is deliberately allowed to outlive this function. If it still
    # holds the caller's stdout, anything that CAPTURES that output — `run` in
    # a test, `$(...)`, a hook whose output is piped — waits for EOF, and a
    # start that hangs then hangs the session. That is the requirement this
    # whole budget exists for, broken in a way no exit code and no timeout
    # here could see: I measured it as a suite that stopped finishing.
    #
    # stdin too: a child left on a terminal can stop for input.
    (
      # EVERY INHERITED DESCRIPTOR, not just 0/1/2.
      #
      # Detaching stdin/stdout/stderr was necessary and not sufficient: bats
      # hands a harness pipe down on fd 3 and 4, and a child that keeps them
      # open holds the shard after every case has passed. `scripts/lib/close-fds.sh`
      # exists because that exact leak hung a shard once already, from a
      # different spawn path — and a repo-wide check found mine.
      #
      # Called INSIDE the subshell so it closes the child's copies and leaves
      # this shell's own descriptors alone, which is the pattern that file's
      # own comment prescribes.
      agmsg_close_inherited_fds
      "$remote_sh" sync start "$team" >"$tmp" 2>&1
      printf '%s\n' "$?" > "$tmp.rc"
      # One noclobber owner marker decides which side reached cleanup first;
      # mkdir alone can report a racing EEXIST as success on both sides.
      # If the child loses, the caller has stopped waiting and delegates cleanup
      # to this child. If the child wins, leave the results for the caller,
      # unless its fast path has already read and removed them. In that case
      # the child also removes the marker the caller may have missed.
      if _agmsg_dir_take "$tmp.gaveup" 2>/dev/null; then
        [ -f "$tmp.rc" ] || _agmsg_dir_drop "$tmp.gaveup" 2>/dev/null
      else
        rm -f "$tmp" "$tmp.rc"
        _agmsg_dir_drop "$tmp.gaveup" 2>/dev/null
      fi
    ) </dev/null >/dev/null 2>&1 3>&- 4>&- &
    # The literal `3>&- 4>&-` as well as the call inside, because the repo-wide
    # check reads the spawn LINE (tests/test_spawn_fd_guard.bats). Belt and
    # braces is the right answer here anyway: the call closes whatever the
    # runtime handed down, and the redirections say so where a reader — and
    # that check — can see it without following a function.
    while [ ! -f "$tmp.rc" ] && [ $((SECONDS - elapsed_start)) -lt "$budget" ]; do
      sleep 0.1
    done
    if [ ! -f "$tmp.rc" ]; then
      # Budget spent, but NOT necessarily "the child has not finished" --
      # the write ($tmp.rc) and this check are not atomic with each other,
      # so the child may finish in the gap between them. The owner claim below is
      # what actually answers "did the child already get here first", not
      # this -f test (see the matching one in the child above):
      if _agmsg_dir_take "$tmp.gaveup" 2>/dev/null; then
        # Got there first. The child has not reached its own owner claim
        # yet (has not finished, or has not reached that line even if it
        # has), so it still owns removing $tmp/$tmp.rc once it does.
        slow="$slow$team"$'\n'
        continue
      fi
      # The child's owner claim got there first, which only happens once it has
      # already written $tmp.rc -- so despite the budget, this reads
      # exactly like the fast path below, just a little later.
    fi
    rc="$(cat "$tmp.rc" 2>/dev/null || printf '1')"
    out="$(cat "$tmp" 2>/dev/null)"
    # Order matters here, and is NOT interchangeable with the rmdir right
    # below: this rm must run FIRST. The child's own self-correction (see
    # its ownership-succeeded branch above) only removes the marker when it
    # finds $tmp.rc already gone -- if this rm ran AFTER that rmdir instead,
    # a child that is still between its mkdir and that re-check would see
    # the marker gone, assume this side already finished, and never clean
    # up $tmp/$tmp.rc itself, leaking both.
    rm -f "$tmp" "$tmp.rc"
    # Covers BOTH ways this line is reached: the budget-exceeded branch just
    # above, where the child's owner claim winning is what sent this here instead
    # of to `continue`, and the plain fast path (the while loop above exited
    # because $tmp.rc already existed, never entering that branch at all) --
    # on the fast path the child's own owner claim almost always wins (the caller
    # never tried its own), leaving the marker owned by nobody once the
    # child's "do nothing further" half of the protocol is reached; cleaned
    # up here rather than left as a new kind of leaked empty directory. A
    # no-op either way if the child got here first and already removed it.
    _agmsg_dir_drop "$tmp.gaveup" 2>/dev/null
    if [ "$rc" -eq 0 ] && case "$out" in *"already running"*) true ;; *) false ;; esac; then
      continue
    fi
    if [ "$rc" -eq 0 ]; then
      started="$started$team"$'\n'
      continue
    fi
    # A TEAM THAT WAS NEVER BOUND IS NOT "CONNECTED, BUT NOT SYNCING".
    #
    # `cmd_sync_start` refuses a local-only team with "has no active remote
    # binding". There is nothing to sync and nothing for a person to start, so
    # the failure block (and its `sync start` line, which an agent would relay
    # as an instruction) would be wrong. A team that WAS bound and is now
    # disconnected gets a different refusal and keeps its note.
    case "$out" in
      *"has no active remote binding"*) continue ;;
    esac
    # The team name AND what the command said. A bare "could not start <team>"
    # sends the reader to a log to find a sentence this already had.
    failed="$failed$team	$(printf '%s' "$out" | tr '\n' ' ')"$'\n'
  done

  if [ -n "$started" ]; then
    # Written as a loop rather than a joined string: a team name may contain
    # characters that make a one-line join ambiguous, and one line per team is
    # what the #765 block already established as this hook's voice.
    printf '%s\n' 'AGMSG: no sync engine was running; started one for:'
    printf '%s' "$started" | while IFS= read -r t; do
      [ -n "$t" ] || continue
      printf '  %s\n' "$t"
    done
    printf '\n'
  fi

  if [ -n "$slow" ]; then
    printf '%s\n' "AGMSG: a sync engine start is still in flight after ${budget}s; not waiting for it:"
    printf '%s' "$slow" | while IFS= read -r t; do
      [ -n "$t" ] || continue
      printf '  %s\n' "$t"
    done
    printf '%s\n' 'The session continues. Check it with:' ''
    printf '%s' "$slow" | while IFS= read -r t; do
      [ -n "$t" ] || continue
      printf '  bash %q status %q\n' "$remote_sh" "$t"
    done
    printf '\n'
  fi

  if [ -n "$failed" ]; then
    printf '%s\n' 'AGMSG: connected, but not syncing.' ''
    printf '%s\n' \
      'No sync engine is running for the team(s) below and starting one failed,' \
      'so messages from other machines are not arriving. The session continues.' ''
    printf '%s' "$failed" | while IFS=$'\t' read -r t reason; do
      [ -n "$t" ] || continue
      printf '  %s: %s\n' "$t" "$reason"
      # The runnable line, UNCHANGED FROM #765 — including its two-space
      # indent. That prefix is part of the contract: `test_delivery.bats`
      # extracts the command with `sed -n 's/^  bash //p'` and runs it, so a
      # deeper indent leaves the operator's remedy unrunnable by the check that
      # proves it is runnable (measured: it failed on exactly that).
      printf '  bash %q sync start %q\n' "$remote_sh" "$t"
    done
    printf '\n'
  fi

  return 0
}
