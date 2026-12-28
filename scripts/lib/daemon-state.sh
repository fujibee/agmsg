#!/usr/bin/env bash
# Read-only daemon health, shared by ordinary operations, the shim and doctor.
# Resolve from this install, never from the message-storage override.
[ -n "${_AGMSG_DAEMON_STATE_SH:-}" ] && return 0
_AGMSG_DAEMON_STATE_SH=1
# Where the Linux boot id is read from; a test points it at a file it can remove.
_AGMSG_BOOT_ID_FILE=/proc/sys/kernel/random/boot_id
# The kernel release is injectable so WSL's clock-evidence path is testable.
_AGMSG_OS_RELEASE_FILE=/proc/sys/kernel/osrelease
_AGMSG_DAEMON_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
# shellcheck disable=SC1091
source "$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/instance-id.sh"
# shellcheck disable=SC1091
source "$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/down-notice.sh"
# shellcheck disable=SC1091
source "$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/shquote.sh"
# shellcheck disable=SC1091
source "$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/sqlite-output.sh"
_agmsg_ds_dir="${BASH_SOURCE[0]%/*}"; [ "$_agmsg_ds_dir" != "${BASH_SOURCE[0]}" ] || _agmsg_ds_dir=.
# shellcheck source=daemon-intent.sh
. "$_agmsg_ds_dir/daemon-intent.sh"
unset _agmsg_ds_dir

# The daemon's own liveness judgement for a recorded executor (the one
# `agmsg daemon status` gives), taken through the node it runs on. Prints alive,
# dead, unknown, or unavailable when that node cannot be run from here.
_agmsg_daemon_node_verdict() {   # <pid> <boot-id> [<claimed-at>]
  local node_path verdict
  node_path="$(agmsg_sqlite_capture_ro "$_AGMSG_DAEMON_ROOT/run/install.db" -cmd '.timeout 100' 'SELECT node_path FROM meta;')" || node_path=""
  if [ -z "$node_path" ] || [ ! -x "$node_path" ] || [ ! -f "$_AGMSG_DAEMON_ROOT/scripts/daemon/liveness.mjs" ]; then
    echo unavailable
    return 0
  fi
  verdict="$("$node_path" "$_AGMSG_DAEMON_ROOT/scripts/daemon/liveness.mjs" "$1" "$2" "${3:-}" 2>/dev/null | LC_ALL=C tr -d '\r')" || verdict=""
  case "$verdict" in alive|dead) echo "$verdict" ;; *) echo unknown ;; esac
}

agmsg_daemon_read_state() {
  AGMSGD_DESIRED=unknown; AGMSGD_HEALTH=unknown; AGMSGD_REASON="install record unavailable"
  local row state pid boot recorded_start current_boot process_start started_epoch boot_epoch start_unreliable="" node_path positive
  [ -f "$_AGMSG_DAEMON_ROOT/run/install.db" ] || return 0
  # One sqlite invocation, read-only, bounded when another writer is busy. A
  # start refusal only explains the present state when it is newer than both the
  # last end and this owner's own claim: a running owner has no last end, so
  # without the claim bound every refusal ever recorded would qualify.
  if ! row="$(agmsg_sqlite_capture_ro "$_AGMSG_DAEMON_ROOT/run/install.db" -cmd '.timeout 100' -separator $'\t' "
    SELECT COALESCE(i.desired,'unset'), o.state, COALESCE(o.executor_pid,0),
      COALESCE(o.executor_boot_id,'-'), COALESCE(o.executor_started_at,'-'),
      replace(replace(replace(COALESCE(
        (SELECT reason FROM daemon_start_attempts WHERE at > MAX(COALESCE(o.last_end_at,''), COALESCE(o.started_at,'')) ORDER BY at DESC, rowid DESC LIMIT 1),
        o.last_end_reason, 'executor unavailable'),char(9),' '),char(10),' '),char(13),' '), COALESCE(m.node_path,'-')
    FROM daemon_owner o CROSS JOIN daemon_intent i CROSS JOIN meta m;
  ")"; then
    # A failed read is never taken as "off" or "stopped": AGMSGD_DESIRED stays
    # the "unknown" default this function started with, with the real reason
    # in AGMSGD_REASON instead of the generic "install record unavailable".
    # $row carries the reason here (the function's own failure-path stdout).
    AGMSGD_REASON="install.db did not answer: $row"
    return 0
  fi
  [ -n "$row" ] || return 0
  IFS=$'\t' read -r AGMSGD_DESIRED state pid boot recorded_start AGMSGD_REASON node_path <<< "$row"
  AGMSGD_HEALTH=stopped
  [ "$state" = ready ] || { AGMSGD_REASON="$state: $AGMSGD_REASON"; return 0; }
  # Ask the owner first. A sandbox's PID view cannot contradict a control
  # response or a recent heartbeat from the recorded owner.
  if [ -x "$node_path" ] && [ -f "$_AGMSG_DAEMON_ROOT/scripts/daemon/heartbeat.mjs" ]; then
    positive="$("$node_path" --disable-warning=ExperimentalWarning "$_AGMSG_DAEMON_ROOT/scripts/daemon/heartbeat.mjs" "$_AGMSG_DAEMON_ROOT" 2>/dev/null)" || positive=""
    case "$positive" in
      running:*) AGMSGD_HEALTH=ready; AGMSGD_REASON=""; return 0 ;;
    esac
  fi
  case "$pid" in ''|*[!0-9]*|0|1) return 0 ;; esac
  case "$(uname -s)" in
    Darwin)
      current_boot="$(sysctl -n kern.bootsessionuuid 2>/dev/null)" || current_boot=""
      process_start="$(LC_ALL=C ps -p "$pid" -o lstart= 2>/dev/null)" || process_start=""
      started_epoch="$(LC_ALL=C date -j -f '%a %b %e %T %Y' "$process_start" +%s 2>/dev/null)" || started_epoch=""
      ;;
    Linux)
      # The kernel's boot_id is fixed for the whole boot. btime is "now minus
      # uptime", which a stepped wall clock (WSL2's host time sync) moves, so it
      # only stands in for the id when that cannot be read, and gives the boot
      # time that the process start time below is counted from.
      boot_epoch="$(sed -n 's/^btime //p' /proc/stat 2>/dev/null)"
      current_boot=""
      read -r current_boot 2>/dev/null < "$_AGMSG_BOOT_ID_FILE" || true
      [ -n "$current_boot" ] || current_boot="$boot_epoch"
      local proc_stat ticks hz
      proc_stat="$(cat "/proc/$pid/stat" 2>/dev/null)" || proc_stat=""
      ticks="$(printf '%s' "${proc_stat##*) }" | awk '{print $20}')"
      hz="$(getconf CLK_TCK 2>/dev/null)" || hz=""
      started_epoch=""
      case "$ticks:$hz:$boot_epoch" in *[!0-9:]*|:*|*::*|*:) ;; *)
        [ "$hz" -gt 0 ] && started_epoch=$((boot_epoch + ticks / hz)) ;;
      esac
      # A stepped clock also moves that start time, by as much as the step, so
      # there it cannot say a pid was reused after the owner's claim.
      local osrelease=""
      read -r osrelease 2>/dev/null < "$_AGMSG_OS_RELEASE_FILE" || true
      case "$osrelease" in
        *[Mm]icrosoft*) start_unreliable=1 ;;
      esac
      ;;
    MINGW*|MSYS*|CYGWIN*)
      # Git Bash has no boot id or process start time to read. Ask the daemon's
      # own judgement (the one `agmsg daemon status` gives) through the node it
      # runs on, instead of repeating that evidence in shell.
      case "$(_agmsg_daemon_node_verdict "$pid" "$boot" "$recorded_start")" in
        unavailable)
          AGMSGD_HEALTH=unchecked
          AGMSGD_REASON="the daemon's node cannot be run from here to check it" ;;
        alive) AGMSGD_HEALTH=ready; AGMSGD_REASON="" ;;
        dead) AGMSGD_REASON="executor missing or boot/start evidence does not match ($AGMSGD_REASON)" ;;
        *) AGMSGD_HEALTH=unchecked; AGMSGD_REASON="the executor's liveness cannot be read from here" ;;
      esac
      return 0
      ;;
    *) AGMSGD_REASON="platform liveness check unavailable"; return 0 ;;
  esac
  # What this check could read, next to what the record says, so a verdict that
  # disagrees with the daemon's own status can be traced to the value that differed.
  local evidence
  evidence="pid $pid; boot id recorded ${boot:-none}, read ${current_boot:-unreadable}; process started ${process_start:-${started_epoch:-unreadable}}, claimed ${recorded_start:-none}"
  # A macOS record written before the boot id became kern.bootsessionuuid
  # holds kern.boottime seconds, and a Linux record written before it became
  # boot_id holds btime seconds; the kernel shifts both when the clock is
  # stepped. While its pid still exists it can be neither confirmed nor
  # refuted.
  # On Linux the same holds the other way round when boot_id cannot be read
  # now and btime stands in for it, against a record that holds the UUID.
  local ids_mixed="" boot_numeric="" current_numeric=""
  case "$boot" in ''|*[!0-9]*) ;; *) boot_numeric=1 ;; esac
  case "$current_boot" in ''|*[!0-9]*) ;; *) current_numeric=1 ;; esac
  case "$(uname -s)" in
    Darwin) ids_mixed="$boot_numeric" ;;
    Linux) [ "$boot_numeric" = "$current_numeric" ] || ids_mixed=1 ;;
  esac
  if [ -n "$ids_mixed" ] && [ -n "$current_boot" ] && [ "$current_boot" != "$boot" ]; then
    if _agmsg_pid_alive "$pid"; then
      AGMSGD_HEALTH=unverifiable
      return 0
    fi
  fi
  # Evidence that could not be gathered is not evidence of a mismatch. A
  # sandboxed caller (an app that runs commands in its own sandbox) may be
  # denied the boot id, the process start time and even the liveness signal;
  # unless the pid is clearly gone, say the check is unavailable, not stopped.
  # A boot id that can be read and differs from the record is proof, whatever
  # else cannot be read: that executor is from another boot.
  if [ -n "$current_boot" ] && [ "$current_boot" != "$boot" ]; then
    AGMSGD_REASON="executor missing or boot/start evidence does not match ($evidence; $AGMSGD_REASON)"
    return 0
  fi
  # Likewise a readable start time later than the owner's claim: a reused pid.
  local claim_epoch
  case "$recorded_start" in
    ????-??-??T??:??:??*)
      case "$(uname -s)" in
        Darwin) claim_epoch="$(TZ=UTC date -j -f '%Y-%m-%dT%H:%M:%S' "${recorded_start:0:19}" +%s 2>/dev/null)" || claim_epoch="" ;;
        Linux) claim_epoch="$(date -u -d "$recorded_start" +%s 2>/dev/null)" || claim_epoch="" ;;
      esac ;;
    *) claim_epoch="" ;;
  esac
  if [ -z "$start_unreliable" ] && [ -n "$started_epoch" ] && [ -n "$claim_epoch" ] && [ "$started_epoch" -gt "$claim_epoch" ]; then
    AGMSGD_REASON="executor start evidence does not match ($evidence; $AGMSGD_REASON)"
    return 0
  fi
  local node_alive=""
  if [ -z "$current_boot" ] || { [ -z "$started_epoch" ] && [ -z "$start_unreliable" ]; }; then
    case "$(_agmsg_pid_signal_presence "$pid")" in
      gone)
        # Either the boot id or the start time could not be read here, and this
        # shell's own signal says the pid is gone. Before saying the daemon is
        # not running, take the judgement `agmsg daemon status` gives (one node,
        # only on this path): a caller whose view of the pid space is cut down
        # must not contradict it. Its answer is only that the pid is there in
        # this boot, so the process-state check below still decides whether it
        # is running, and a stopped or exited process it can read still is not.
        [ "$(_agmsg_daemon_node_verdict "$pid" "$boot" "$recorded_start")" != alive ] || node_alive=1 ;;
      *)
        AGMSGD_HEALTH=unchecked
        AGMSGD_REASON="the boot id or process start time cannot be read from here"
        return 0 ;;
    esac
  fi
  if [ -z "$node_alive" ] && { [ -z "$current_boot" ] || [ "$current_boot" != "$boot" ] || { [ -z "$started_epoch" ] && [ -z "$start_unreliable" ]; }; }; then
    AGMSGD_REASON="executor missing or boot/start evidence does not match ($evidence; $AGMSGD_REASON)"
    return 0
  fi
  if [ -z "$node_alive" ] && [ -z "$start_unreliable" ] && { [ -z "$claim_epoch" ] || [ "$started_epoch" -gt "$claim_epoch" ]; }; then
    AGMSGD_REASON="executor start evidence does not match ($evidence; $AGMSGD_REASON)"
    return 0
  fi
  local process_state
  process_state="$(ps -p "$pid" -o stat= 2>/dev/null)" || process_state=""
  case "$process_state" in
    *Z*|*T*) AGMSGD_REASON="executor exited or suspended ($AGMSGD_REASON)"; return 0 ;;
    # ps unreadable: the daemon's own judgement stands where it was taken.
    '')
      if [ -z "$node_alive" ]; then
        case "$(_agmsg_pid_signal_presence "$pid")" in
          gone) AGMSGD_REASON="executor exited or suspended ($AGMSGD_REASON)"; return 0 ;;
          *)
            AGMSGD_HEALTH=unchecked
            AGMSGD_REASON="the executor's process state cannot be read from here"
            return 0 ;;
        esac
      fi ;;
  esac
  AGMSGD_HEALTH=ready
  AGMSGD_REASON=""
}

agmsg_daemon_recovery_text() {
  if [ "$AGMSGD_HEALTH" = unchecked ]; then
    printf 'agmsgd (Codex notices) could not be checked from this environment (%s). It may be running; nothing needs to be done unless notices stop arriving.\n' "$AGMSGD_REASON"
    return 0
  fi
  if [ "$AGMSGD_HEALTH" = unverifiable ]; then
    printf 'agmsgd (Codex notices) was recorded by an older version, so whether it is still running cannot be checked. Run agmsg daemon stop and then agmsg daemon start to update the record. Unread messages are preserved. If agmsg is not found, use "%s/scripts/agmsg" daemon stop.\n' "$_AGMSG_DAEMON_ROOT"
    return 0
  fi
  printf 'agmsgd (Codex notices) is stopped while enabled (reason: %s).' "$AGMSGD_REASON"
  case "$AGMSGD_REASON" in
    *[Dd]igest*)
      # A digest mismatch means the installed files and the completion record
      # disagree -- restarting with the same files only fails again.
      # shellcheck source=update-command.sh
      . "$_AGMSG_DAEMON_ROOT/scripts/lib/update-command.sh" 2>/dev/null || true
      _agmsg_upd="$(agmsg_update_command "$_AGMSG_DAEMON_ROOT" 2>/dev/null)" || _agmsg_upd=""
      if [ -n "$_agmsg_upd" ]; then
        printf ' Run install.sh --update (or %s), then agmsg daemon start.' "$_agmsg_upd"
      else
        printf ' Run install.sh --update, then agmsg daemon start.'
      fi ;;
    *Node*|*node*)
      printf ' Run agmsg daemon start (recommended), or agmsg daemon disable and restart your Codex sessions. Install Node >= 22.13.0 from https://nodejs.org/en/download, then run agmsg daemon enable.' ;;
    *)
      printf ' Run agmsg daemon start (recommended), or agmsg daemon disable and restart your Codex sessions.' ;;
  esac
  printf ' Unread messages are preserved. If agmsg is not found, use "%s/scripts/agmsg" daemon start (replace start with disable or enable as needed).\n' "$_AGMSG_DAEMON_ROOT"
}

# down_notice_clear's own rm is unconditional (-f, so harmless either way),
# but calling it on every ready/off observation would cost one exec per
# call even when there was never a record to clear. Skip it when the file
# plainly is not there.
_agmsg_down_notice_clear_if_present() {
  local dir
  dir="$(_down_notice_dir 2>/dev/null)" || return 0
  [ -n "$dir" ] && [ -f "$dir/$1.json" ] || return 0
  # A notice is diagnostic, not load-bearing: an I/O failure clearing it
  # (rc 1, per the shared contract) must never fail or abort the caller.
  down_notice_clear "$1" || :
}

# ONE detached, best-effort retry of `agmsg daemon start`, scoped to the
# exact op_gen read at this instant (never a stale one from an earlier
# observation) via --only-if-op-gen -- the same guard cmd_start already
# uses, so a stop/disable that happens during the wait is honored rather
# than undone. AGMSG_DAEMON_SELF_HEAL=1 is exported into the child so
# anything IT calls (including its own on-failure
# `agmsg_daemon_warn_if_stopped always`) never spawns a second one:
# self-healing never re-triggers itself, by construction, not just
# because of where this call site sits.
_agmsg_daemon_self_heal() {
  [ "${AGMSG_DAEMON_SELF_HEAL:-0}" != 1 ] || return 0
  [ -f "$_AGMSG_DAEMON_ROOT/scripts/daemon.sh" ] || return 0
  local gen
  # Not read (busy past the wait, or damaged) is not a generation: nothing is started on it.
  gen="$(agmsg_daemon_intent_read "$_AGMSG_DAEMON_ROOT/run/install.db" 100 op_gen)" || return 0
  case "$gen" in ''|*[!0-9]*) return 0 ;; esac
  AGMSG_DAEMON_SELF_HEAL=1 bash "$_AGMSG_DAEMON_ROOT/scripts/daemon.sh" start --only-if-op-gen "$gen" \
    </dev/null >/dev/null 2>&1 3>&- 4>&- &
  disown 2>/dev/null || true
}

agmsg_daemon_warn_if_stopped() {
  # Keep health state local without forking a shell that inherits caller FDs.
  local AGMSGD_DESIRED AGMSGD_HEALTH AGMSGD_REASON
  local now last=0 marker slot updating=0
  marker="$_AGMSG_DAEMON_ROOT/run/agmsgd-warning-at"
  # install --update is restarting the daemon right now (see
  # agmsg_install_restart_daemon): it is not stopped, so say nothing. The
  # marker is only believed for two minutes; after that, or once the update
  # removes it, a daemon that did not come back warns as usual.
  if [ -f "$_AGMSG_DAEMON_ROOT/run/agmsgd-updating" ]; then
    IFS= read -r updating < "$_AGMSG_DAEMON_ROOT/run/agmsgd-updating" || updating=0
    case "$updating" in ''|*[!0-9]*) updating=0 ;; esac
    now="$(date +%s)" || now=0
    # Only a readable clock and a timestamp not in the future count.
    if [ "$now" -gt 0 ] && [ "$updating" -gt 0 ] \
      && [ "$((now - updating))" -ge 0 ] && [ "$((now - updating))" -lt 120 ]; then
      return 0
    fi
  fi
  if [ "${1:-}" != always ]; then
    now="$(date +%s)" || return 0
    [ ! -f "$marker" ] || IFS= read -r last < "$marker" || last=0
    case "$last" in ''|*[!0-9]*) last=0 ;; esac
    # Already warned: skip SQLite and process liveness checks entirely.
    [ "$((now - last))" -ge 600 ] || return 0
  fi
  agmsg_daemon_read_state
  # Clear the record only on a POSITIVE observation -- confirmed ready, or
  # confirmed never-enabled/explicitly off. "unknown" (no install.db, a
  # SQLite read failure, anything agmsg_daemon_read_state could not
  # determine) is "cannot tell", never grounds to erase an existing
  # record someone else is relying on (review finding: an unreadable
  # install.db was silently treated as "recovered").
  if [ "$AGMSGD_HEALTH" = ready ] || [ "$AGMSGD_DESIRED" = off ]; then
    _agmsg_down_notice_clear_if_present agmsgd
    return 0
  fi
  [ "$AGMSGD_DESIRED" = on ] || return 0
  # Not being able to look is not a stop: say nothing on ordinary commands.
  [ "$AGMSGD_HEALTH" != unchecked ] || [ "${1:-}" = always ] || return 0
  # Record it (doctor / status / session-start show this) whenever the
  # state is unambiguously "stopped" -- not for "unchecked"/"unverifiable",
  # which are "cannot tell", not "down" (#1821, #1872's own distinction).
  # A recovery command naming THIS install's own agmsg wrapper: the bare
  # word "agmsg" would name whichever install owns that name on PATH, not
  # necessarily this one -- a --cmd side install's own copy is the one
  # that must actually recover it (same reasoning as #1927). Quoted with
  # agmsg_shq (single quotes): down_notice_set now JSON-escapes free text
  # rather than rewriting it (#1929), so a backslash-escaped path survives
  # the round trip either way -- single quotes are kept here for their own
  # sake (one escape rule, portable across bash versions), not to dodge a
  # sanitizer bug.
  [ "$AGMSGD_HEALTH" != stopped ] || down_notice_set agmsgd down "$AGMSGD_REASON" \
    "$(agmsg_shq "$_AGMSG_DAEMON_ROOT/scripts/agmsg") daemon start" || :
  if [ "${1:-}" = always ]; then
    agmsg_daemon_recovery_text >&2
    return 0
  fi
  # Atomic claim per time window; reread the rolling timestamp after claiming.
  # Concurrent claims across a boundary can still emit twice (beta limitation).
  # A killed claimant can suppress at most this window, never all future ones.
  slot="$_AGMSG_DAEMON_ROOT/run/agmsgd-warning-slot.$((now / 600))"
  mkdir "$slot" 2>/dev/null || return 0
  [ ! -f "$marker" ] || IFS= read -r last < "$marker" || last=0
  case "$last" in ''|*[!0-9]*) last=0 ;; esac
  if [ "$((now - last))" -ge 600 ]; then
    printf '%s\n' "$now" > "$slot/at" || return 0
    mv "$slot/at" "$marker" || return 0
    agmsg_daemon_recovery_text >&2
    # The one guaranteed retry beyond install.sh's own single restart
    # attempt (decision 11-04, S01/S14, scope ruling): bounded by this
    # same 600s claim, so ordinary traffic triggers it at most once per
    # window. Only for a CONFIRMED stopped daemon -- unchecked/unverifiable
    # never reach here (the "unchecked" skip above already excluded them,
    # and this whole branch is guarded by AGMSGD_HEALTH=stopped below).
    # Tried even when the reason is already "no usable Node": a cheap,
    # non-executing "did Node actually change" pre-check was tried and
    # dropped on review -- it cannot see every path agmsg_resolve_node's
    # own fallback chain (AGMSG_CODEX_NODE, nvm/fnm/volta/system) tries,
    # and a replacement binary at the same path with the same mtime looks
    # unchanged to an mtime check even when its content is not -- either
    # gap means a real fix could be excluded from recovery indefinitely.
    # No exclusions: every reason gets the same one bounded try per window,
    # through the real resolver, same as any other stopped reason.
    [ "$AGMSGD_HEALTH" != stopped ] || _agmsg_daemon_self_heal
  fi
  # The claimed window remains as an empty directory. Only past windows are
  # removed; none of them can grant a fresh claim in the current window.
  local old old_window
  for old in "$_AGMSG_DAEMON_ROOT/run/"agmsgd-warning-slot.*; do
    [ -d "$old" ] || continue
    old_window="${old##*.}"
    case "$old_window" in ''|*[!0-9]*) continue ;; esac
    [ "$old_window" -lt "$((now / 600))" ] && rmdir "$old" 2>/dev/null || true
  done
  return 0
}

# A project's explicit delivery choice, written only by `agmsg delivery <value>`
# as a line "<type><TAB><canonical project><TAB><value>" in run/delivery-choice.
# No line means nobody chose (an install updated from before, or a project that
# never saw the choice screen): agmsgd delivers as it always has. A value other
# than "agmsgd" (monitor, turn, both, off) is a decision not to use agmsgd for
# that project.
agmsg_delivery_choice_get() {   # <type> <project>
  local file="$_AGMSG_DAEMON_ROOT/run/delivery-choice" project="$2"
  [ -r "$file" ] && [ -n "$project" ] || return 0
  project="$(cd -- "$project" 2>/dev/null && pwd -P)" || project="$2"
  awk -F'\t' -v t="$1" -v p="$project" '$1 == t && $2 == p { c = $3 } END { if (c != "") print c }' "$file" 2>/dev/null
}

# Make this project read as agmsgd-off when it chose something other than agmsgd,
# so every caller that asks "does agmsgd deliver here" gets the project's answer.
# Call right after agmsg_daemon_read_state, in the same scope.
agmsg_daemon_apply_project_choice() {   # <type> <project>
  local choice
  choice="$(agmsg_delivery_choice_get "$1" "${2:-}")"
  case "$choice" in
    ''|agmsgd) return 0 ;;
  esac
  AGMSGD_DESIRED=off
  AGMSGD_HEALTH=stopped
  AGMSGD_REASON="this project chose $choice, not agmsgd"
}

# 0 when this (type, project)'s delivery mode IS agmsgd, by run/delivery-choice
# alone (2026-11-20 decision) -- the single source of truth every caller
# (delivery.sh status, team.sh, watch.sh) reads to decide this, in place of
# each type's own rule-file/hooks-file marker (antigravity's monitor marker,
# grok-build's own hooks_json grep used to independently claim "mode:
# agmsgd" even once the project's own choice had moved elsewhere) or of
# checking whether agmsgd is actually alive/reachable for the seat.
#   - chosen == "agmsgd": always agmsgd.
#   - chosen == "" (never chosen): agmsgd only while AGMSGD_DESIRED=on, same
#     as today's claude-code status fallback -- kept in exactly this one
#     function because the policy for a never-chosen project is still being
#     decided; a change there is a one-line edit here, not a sweep across
#     every caller.
#   - any other recorded choice (monitor/turn/both/off): never agmsgd.
agmsg_type_mode_is_agmsgd() {   # <type> <project>
  local chosen AGMSGD_DESIRED AGMSGD_HEALTH AGMSGD_REASON
  chosen="$(agmsg_delivery_choice_get "$1" "${2:-}")"
  case "$chosen" in
    agmsgd) return 0 ;;
    '') ;;
    *) return 1 ;;
  esac
  agmsg_daemon_read_state
  [ "${AGMSGD_DESIRED:-}" = on ]
}
