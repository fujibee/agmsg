#!/usr/bin/env bash
# codex SessionStart plug — hand the session off to the Codex bridge.
#
# Sourced by session-start.sh in its global context (so it sees TYPE, PROJECT,
# RUN_DIR, SKILL_DIR, SCRIPT_DIR, PAIRS and the helpers agmsg_sha1,
# agmsg_sqlite_mem, agmsg_resolve_node, agmsg_canonical_path, agmsg_agent_pid).
# Defines agmsg_session_start, overriding session-start.sh's default no-op.
#
# Codex has no Monitor tool. When launched through codex-monitor.sh, the TUI is
# attached to a shared app-server. Hand the bridge off so incoming agmsg rows
# become turns in the current Codex thread without exposing socket/thread
# plumbing to the user. With AGMSG_CODEX_BRIDGE_LAUNCHER=1 (set by
# codex-monitor.sh) we only write a request file and let the out-of-sandbox
# launcher start the bridge — a hook-launched bridge cannot connect to the unix
# socket from inside the Codex sandbox (#41).

# Newest-N rollout files under $sessions_dir, sorted by mtime descending.
# `ls -t "$dir"/*/*/*/rollout-*.jsonl` is unreliable on Windows/Git Bash --
# reported to intermittently return an empty/truncated list with no
# filesystem changes in between (root cause unconfirmed, possibly an
# MSYS2 glob/large-arglist interaction), which silently starves
# agmsg_resolve_codex_thread of any candidate: the SessionStart hook just
# no-ops and the bridge never launches, with no error output at all. `find`
# is reported reliable there; do the mtime sort ourselves with the existing
# portable compat_file_mtime, since `find -printf` is GNU-only (no
# `-printf` on macOS/BSD find, which this repo also has to support). See #416.
agmsg_newest_rollout_files() {
  local dir="$1" limit="$2"
  # Batch the mtime lookup (compat_files_mtime_0) instead of running
  # `mtime=$(compat_file_mtime "$f")` in a per-file loop: that substitution
  # forks a subshell + uname + stat for EVERY rollout, and on Windows/MSYS2
  # -- where process creation is orders of magnitude costlier than a Linux
  # fork -- the scan measured ~12 minutes against 2582 accumulated rollouts.
  # This function runs inside the synchronous SessionStart hook, and
  # agmsg_resolve_codex_thread calls it up to 3 times, so the per-file form
  # blocks Codex startup for tens of minutes once a machine has real rollout
  # history. One stat per argv batch resolves the same list in seconds.
  #
  # `head -n "$limit"` here would close its read end after $limit lines while
  # `sort` may still be writing -- under this caller's `set -euo pipefail`,
  # that SIGPIPEs `sort` (status 141) and pipefail surfaces it as the whole
  # pipeline's status even though head/cut both still exit 0. With enough
  # rollout files to exceed the pipe buffer (confirmed at ~20k candidate
  # lines in review), that silently starves the caller of a result -- the
  # exact class of bug this function exists to fix, reintroduced by a
  # different mechanism. awk reads its input through to EOF regardless of
  # `n` (only *printing* stops early), so `sort` is always fully drained and
  # never SIGPIPEd.
  #
  # A rollout that `find` listed but that Codex deletes or rotates before
  # the stat batch reaches it no longer needs special handling here:
  # compat_files_mtime_0 suppresses the per-file error and still prints
  # every surviving file, so a dead file can't starve the caller of the
  # whole candidate list.
  find "$dir" -type f -name 'rollout-*.jsonl' -print0 2>/dev/null \
    | compat_files_mtime_0 \
    | sort -t "$(printf '\t')" -k1,1rn | awk -F'\t' -v n="$limit" 'NR<=n { sub(/^[^\t]*\t/, ""); print }'
}

# Resolve the current Codex thread id. CODEX_THREAD_ID is only exported on the
# interactive --remote path; fresh and `codex exec` sessions never export it, so
# fall back to the newest rollout file whose session_meta cwd matches the
# project. Codex writes that rollout ~1s before SessionStart, so it is already
# present; a short bounded retry covers the race if it is not. See #41.
agmsg_resolve_codex_thread() {
  local project="$1"
  if [ -n "${CODEX_THREAD_ID:-}" ]; then
    printf '%s' "$CODEX_THREAD_ID"
    return 0
  fi
  # Hook input identifies this session directly; a rollout lookup only infers it.
  if [[ "${SESSION_ID:-}" =~ ^[[:xdigit:]]{8}-[[:xdigit:]]{4}-[[:xdigit:]]{4}-[[:xdigit:]]{4}-[[:xdigit:]]{12}$ ]]; then
    printf '%s' "${SESSION_ID:-}"
    return 0
  fi
  local sessions_dir="${CODEX_HOME:-$HOME/.codex}/sessions"
  [ -d "$sessions_dir" ] || return 0
  # Compare PHYSICAL paths. agmsg may open the project via a symlinked/logical
  # path (e.g. a workspace under a symlinked home) while Codex records the
  # canonical cwd in session_meta. A raw string compare then misses every
  # rollout, so the thread is never resolved and the bridge never starts. See
  # #160. Canonicalize the project once; canonicalize each rollout cwd per row.
  local project_phys
  project_phys=$(agmsg_canonical_path "$project")
  local waited=0 f first esc cwd cwd_phys tid
  while :; do
    while IFS= read -r f; do
      [ -f "$f" ] || continue
      first=$(head -1 "$f" 2>/dev/null)
      case "$first" in *'"session_meta"'*) ;; *) continue ;; esac
      esc=$(printf '%s' "$first" | LC_ALL=C sed "s/'/''/g")
      cwd=$(agmsg_sqlite_mem "SELECT COALESCE(json_extract('$esc','\$.payload.cwd'),'')" 2>/dev/null)
      cwd_phys=$(agmsg_canonical_path "$cwd")
      [ "$cwd_phys" = "$project_phys" ] || continue
      tid=$(agmsg_sqlite_mem "SELECT COALESCE(json_extract('$esc','\$.payload.id'),'')" 2>/dev/null)
      if [ -n "$tid" ]; then
        printf '%s' "$tid"
        return 0
      fi
    done <<INNER_EOF
$(agmsg_newest_rollout_files "$sessions_dir" 20)
INNER_EOF
    [ "$waited" -ge 2 ] && break
    waited=$((waited + 1))
    sleep 1
  done
  return 0
}

# A restart gets a new thread. Prefer this project's sole registration rather
# than keeping an old conversation merely because its rollout is still on disk.
# With several registrations nothing here can say which seat this is: the hook
# runs under the profile's shared app-server daemon, whose environment (the
# pane it names, the pid it has) belongs to whichever TUI started the daemon,
# not to this seat (#1112, #1468). So no seat is chosen then; the session is
# reported as unseated and the user runs actas.
agmsg_codex_refresh_destination() {
  local thread="$1" project="$2" pairs="$3" count chosen_team='' chosen_name=''
  AGMSG_CODEX_REFRESHED_PAIR=''
  [[ "$thread" =~ ^[[:xdigit:]]{8}-[[:xdigit:]]{4}-[[:xdigit:]]{4}-[[:xdigit:]]{4}-[[:xdigit:]]{12}$ ]] || return 1
  # Never bind a role to the newest rollout inference from another session.
  [ "$thread" = "${CODEX_THREAD_ID:-}" ] || [ "$thread" = "${SESSION_ID:-}" ] || return 1
  pairs="$(printf '%s\n' "$pairs" | sort -u)"
  count="$(printf '%s\n' "$pairs" | grep -c . || true)"
  [ "$count" = 1 ] || return 1
  IFS=$'\t' read -r chosen_team chosen_name <<< "$pairs"
  [ -n "$chosen_team" ] && [ -n "$chosen_name" ] || return 1
  local profile owner
  # shellcheck disable=SC1091
  . "${SKILL_DIR:-}/scripts/drivers/types/codex/_profile.sh"
  profile="$(agmsg_codex_profile_from_env)" || return 1
  owner="$(agmsg_instance_id "$thread" codex 2>/dev/null)" || return 1
  agmsg_role_session_record "$chosen_team" "$chosen_name" "$thread" "$project" codex "$owner" "$profile" inactive || return 1
  agmsg_role_session_load "$chosen_team" "$chosen_name"
  [ "${AGMSG_ROLE_SESSION_UUID:-}" = "$thread" ] \
    && [ "$(_agmsg_role_session_field "$_AGMSG_ROLE_SESSION_PATH" codex_home)" = "$profile" ] || return 1
  AGMSG_CODEX_REFRESHED_PAIR="$chosen_team"$'\t'"$chosen_name"
}

agmsg_codex_unseated_notice() {
  source "${SKILL_DIR:-}/scripts/lib/boot-command.sh"
  printf 'AGMSG delivery: this session is not connected to a seat yet. Run %s in Codex to receive messages.\n' "$(agmsg_actas_prompt codex '<name>')"
}

agmsg_session_start() {
  # #1947: this plug has no path that keeps the generic Monitor directive --
  # codex has no Monitor tool at all (top-of-file comment) -- so it always
  # skips that directive. It used to do that with `exit 0`, which, because
  # this function is SOURCED and CALLED in session-start.sh's own top-level
  # shell rather than a subshell, ended session-start.sh itself and silently
  # skipped every type-agnostic block written below the plug call too (the
  # #774 sync-autostart trigger and the down_notice print among them), for
  # every single Codex session start, unconditionally. RETURN instead, with
  # this flag set, so the caller still runs those blocks before deciding
  # (correctly, every time here) to skip its own directive.
  AGMSG_SESSION_START_SKIP_DIRECTIVE=1
  # #1477: report, once, if this profile's Codex config is missing this
  # install's writable_roots (Codex installed after agmsg, so
  # configure_codex_sandbox never saw a config to write into). Read-only,
  # and unconditional — runs before every other branch below, several of
  # which `exit 0` early, so the notice would otherwise never be reached on
  # a fresh/no-bridge-needed session.
  if ! declare -F agmsg_codex_writable_roots_notice >/dev/null 2>&1; then
    # shellcheck disable=SC1091
    . "$SKILL_DIR/scripts/lib/codex-config.sh"
  fi
  agmsg_codex_writable_roots_notice "$SKILL_DIR"
  if ! declare -F down_notice_set >/dev/null 2>&1; then
    source "${SKILL_DIR:-}/scripts/lib/down-notice.sh"
  fi
  local destination_notice notice_project_hash
  notice_project_hash="$(printf '%s' "$(agmsg_canonical_path "${PROJECT:-}" 2>/dev/null || printf '%s' "${PROJECT:-}")" | agmsg_sha1)"
  destination_notice="codex-thread.$notice_project_hash.$(printf '%s\n%s\n%s' "${PROJECT:-}" "${AGMSG_CODEX_SEAT_KEY:-}" "${SESSION_ID:-}" | agmsg_sha1)"
  thread_id="$(agmsg_resolve_codex_thread "$PROJECT")"
  if [ -z "$thread_id" ]; then
    # The finite hook does not guess a destination or end the resident launcher.
    # Recovery needs this session to publish a trustworthy thread via actas.
    down_notice_set "$destination_notice" degraded \
      "Codex thread destination is missing; delivery cannot attach" 'In Codex: $agmsg actas <name>' || :
    agmsg_codex_unseated_notice
    return 0
  fi
  down_notice_clear "$destination_notice" || :
  # A recorded role belongs to its recorded Codex thread. The in-sandbox
  # fallback has no launcher to arbitrate this, so exclude a mismatched role
  # rather than ever injecting it into this session's thread (#150/#350).
  # shellcheck source=../../../lib/role-session.sh
  source "$SKILL_DIR/scripts/lib/role-session.sh"
  project_phys="$(agmsg_canonical_path "$PROJECT" 2>/dev/null || printf '%s' "$PROJECT")"
  # #1468: /clear starts a new thread inside the same Codex process. No
  # seat is chosen here by the process: the tool shells run under the
  # profile's shared app-server daemon, so every seat of a profile resolves to
  # the same pid and a pid match could move another seat's record. The only
  # move left is agmsg_codex_refresh_destination's: the project's sole
  # registration, never over a live owner.
  # The hook runs in the TUI's environment; tool shells may not (see _profile.sh).
  if [ "$thread_id" = "${CODEX_THREAD_ID:-}" ] || [ "$thread_id" = "${SESSION_ID:-}" ]; then
    # shellcheck disable=SC1091
    . "${SKILL_DIR:-}/scripts/drivers/types/codex/_profile.sh"
    agmsg_codex_thread_home_publish "${RUN_DIR:-}" "$thread_id"
  fi
  agmsg_codex_refresh_destination "$thread_id" "$project_phys" "$PAIRS" || true
  safe_pairs=""
  while IFS=$'\t' read -r candidate_team candidate_name; do
    [ -n "$candidate_team" ] || continue
    if [ -n "${AGMSG_CODEX_REFRESHED_PAIR:-}" ] \
      && [ "$candidate_team"$'\t'"$candidate_name" != "$AGMSG_CODEX_REFRESHED_PAIR" ]; then continue; fi
    candidate_thread="$(agmsg_role_session_uuid "$candidate_team" "$candidate_name" 2>/dev/null || true)"
    if [ -n "$candidate_thread" ]; then
      candidate_project="$(agmsg_role_session_get "$candidate_team" "$candidate_name" project 2>/dev/null || true)"
      candidate_project_phys="$(agmsg_canonical_path "$candidate_project" 2>/dev/null || printf '%s' "$candidate_project")"
      { [ "$candidate_project_phys" = "$project_phys" ] && [ "$candidate_thread" = "$thread_id" ]; } || continue
    else
      # No recorded seat means no live TUI for this role; leave its inbox unread.
      continue
    fi
    safe_pairs="${safe_pairs:+$safe_pairs$'\n'}${candidate_team}"$'\t'"${candidate_name}"
  done <<< "$PAIRS"
  PAIRS="$safe_pairs"
  if [ "$(printf '%s\n' "$PAIRS" | grep -c . || true)" != 1 ] \
    || { [ "$thread_id" != "${CODEX_THREAD_ID:-}" ] && [ "$thread_id" != "${SESSION_ID:-}" ]; }; then
    agmsg_codex_unseated_notice
  fi
  # A request is an authority hand-off, not a best-effort hint. Never derive a
  # path from an absent RUN_DIR or publish a record whose type is empty: callers
  # that cannot provide either input must leave the previous request untouched.
  if [ -z "${TYPE:-}" ] || [ -z "${RUN_DIR:-}" ]; then
    echo "codex SessionStart: missing TYPE or RUN_DIR; refusing bridge request publication" >&2
    return 0
  fi
  request_type_value="${TYPE:-}"
  request_run_dir="${RUN_DIR:-}"
  pair_count=$(printf '%s\n' "${PAIRS:-}" | grep -c . || true)
  app_server="${AGMSG_CODEX_BRIDGE_APP_SERVER:-}"
  if [ -z "$app_server" ]; then
    agent_pid=$(agmsg_agent_pid "$TYPE" 2>/dev/null || true)
    if [ -n "$agent_pid" ]; then
      agent_cmd=$(compat_get_cmdline "$agent_pid" 2>/dev/null || true)
      # A `unix://` with a path. The managed daemon's own command line carries a
      # bare `--listen unix://` (its default control socket); that is not an
      # address a bridge can connect to, so it is resolved below instead.
      app_server=$(printf '%s\n' "$agent_cmd" \
        | sed -n 's/.*\(unix:\/\/[^[:space:]][^[:space:]]*\).*/\1/p' \
        | head -1)
      if [ -z "$app_server" ]; then
        case " $agent_cmd " in
          *" unix:// "*|*"=unix:// "*)
            default_socket="${CODEX_HOME:-$HOME/.codex}/app-server-control/app-server-control.sock"
            if [ -S "$default_socket" ]; then
              app_server="unix://$default_socket"
            fi
            ;;
        esac
      fi
    fi
  fi
  if [ -z "$app_server" ]; then
    project_hash=$(printf '%s' "$PROJECT" | agmsg_sha1)
    socket_path="$RUN_DIR/codex-app-server.$project_hash.sock"
    if [ -S "$socket_path" ] || [ "${AGMSG_TEST_ASSUME_CODEX_SOCKET:-}" = "$socket_path" ]; then
      app_server="unix://$socket_path"
    fi
  fi
  if [ -z "$app_server" ]; then
    # A ws:// (TCP) app-server has no socket file to find, and codex-monitor.sh
    # passes the URL to `codex --remote`, not as a `unix://` token this script can
    # scrape — so none of the three probes above can see it. The port file does
    # carry the URL; reuse the helper codex-record-session.sh already uses for it.
    #
    # Refuse rather than source an empty path or look up an empty project: an
    # unset SKILL_DIR or PROJECT here would not fail loudly, it would just
    # never find the app-server and fall through to the "no app_server" exit
    # below for the wrong reason (#1234 review).
    [ -n "${SKILL_DIR:-}" ] && [ -n "${PROJECT:-}" ] || return 0
    if ! command -v _agmsg_codex_app_server_url >/dev/null 2>&1; then
      # shellcheck disable=SC1091
      . "$SKILL_DIR/scripts/drivers/types/codex/_app-server.sh"
    fi
    app_server="$(_agmsg_codex_app_server_url "$PROJECT")"
  fi
  if [ "${AGMSG_CODEX_BRIDGE_LAUNCHER:-}" = "1" ]; then
    # #1254: the request file is this SEAT's own, never a project-wide one --
    # AGMSG_CODEX_SEAT_KEY reaches this hook the same way AGMSG_CODEX_BRIDGE_
    # APP_SERVER does (inherited from the app-server's own environment under
    # --remote). Validated before it touches a path, same as everywhere else
    # a seat key arrives from the environment (design review).
    if ! command -v _agmsg_codex_seat_key_ok >/dev/null 2>&1; then
      # shellcheck disable=SC1091
      . "$SKILL_DIR/scripts/drivers/types/codex/_seat-key.sh"
    fi
    seat_key="${AGMSG_CODEX_SEAT_KEY:-}"
    _agmsg_codex_seat_key_ok "$seat_key" || return 0
    request_file="$request_run_dir/codex-bridge-request.$seat_key"
    tmp_request="$request_file.$$"
    mkdir -p "$request_run_dir" 2>/dev/null || true
    request_pair_count="$pair_count"
    if [ "$request_pair_count" -eq 1 ] && [ -n "$app_server" ]; then
      IFS=$'\t' read -r request_team request_name <<EOF
$PAIRS
EOF
      printf '%s\t%s\t%s\t%s\t%s\n' "$request_type_value" "$thread_id" "$app_server" \
        "$request_team" "$request_name" > "$tmp_request"
    else
      # A seat with zero or multiple matching roles has no unambiguous pair;
      # when the endpoint is unavailable, a single matching role is also held
      # back. Publish the thread and an empty pair so a stale role is retired;
      # the dispatcher waits instead of fanning out project roles.
      printf '%s\t%s\t%s\t\n' "$request_type_value" "$thread_id" "$app_server" > "$tmp_request"
    fi
    mv "$tmp_request" "$request_file"
    return 0
  fi

  # The direct path below starts a bridge from this hook. With agmsgd turned on
  # for this project, agmsgd delivers Codex notices (codex-shim.sh and
  # codex-monitor.sh already start plain Codex for the same reason), so a bridge
  # here would deliver the same notice a second time. Step aside and say so.
  # Turning agmsgd off, or the project choosing another delivery, restores the
  # bridge at the next session start; an unknown state changes nothing. The
  # launcher branch above only writes a request file and is not touched.
  if ! declare -F agmsg_daemon_read_state >/dev/null 2>&1; then
    # shellcheck disable=SC1091
    . "$SKILL_DIR/scripts/lib/daemon-state.sh"
  fi
  agmsg_daemon_read_state
  agmsg_daemon_apply_project_choice codex "$PROJECT"
  if [ "${AGMSGD_DESIRED:-unknown}" = on ]; then
    # The bridge stays off whether or not agmsgd is up (no implicit fallback),
    # so the line says which state it is: only a ready agmsgd delivers, only a
    # stopped one is "not running", and one whose state cannot be established
    # (unchecked / unverifiable) is reported as unchecked. Every command names
    # THIS install's own scripts/agmsg, never a bare `agmsg`, which on a --cmd
    # install would operate the default one.
    gate_cmd="\"$SKILL_DIR/scripts/agmsg\""
    gate_back="To use the bridge instead, run: $gate_cmd daemon disable (or choose another delivery for this project)."
    case "${AGMSGD_HEALTH:-}" in
      ready)
        echo "AGMSG delivery: agmsgd delivers notices for this session; no Codex bridge is started. $gate_back" ;;
      stopped)
        # Silent when this session start has just launched agmsgd itself (a failed start is told later).
        [ "${AGMSG_AGMSGD_START_LAUNCHED:-0}" != 1 ] || return 0
        echo "AGMSG delivery: agmsgd is on for this project but is not running (${AGMSGD_REASON:-no reason recorded}), so notices are NOT delivered to this session and no Codex bridge is started. Start it with: $gate_cmd daemon start. $gate_back" ;;
      *)
        echo "AGMSG delivery: agmsgd is on for this project and no Codex bridge is started, but agmsgd's state could not be checked (${AGMSGD_REASON:-no reason recorded}), so delivery to this session is not confirmed. Check it with: $gate_cmd daemon status. $gate_back" ;;
    esac
    return 0
  fi

  [ -n "$app_server" ] || return 0

  mkdir -p "$RUN_DIR" 2>/dev/null || true
  # #1470 review round 5: derived through the one shared function
  # (agmsg_codex_bridge_key), not recomputed here from $PAIRS/$pair_count --
  # self-fix.sh's own state check calls the SAME function for the SAME
  # (project, thread_id), so the two can never land on different keys the
  # way two independent re-derivations of "the safe set" eventually would.
  if ! declare -F agmsg_codex_bridge_key >/dev/null 2>&1; then
    # shellcheck disable=SC1091
    . "$SKILL_DIR/scripts/drivers/types/codex/_bridge-key.sh"
  fi
  bridge_key="$(agmsg_codex_bridge_key "$PROJECT" "$thread_id")"
  [ -n "$bridge_key" ] || return 0
  bridge_pairs=()
  while IFS=$'\t' read -r candidate_team candidate_name; do
    bridge_pairs+=(--pair "$candidate_team"$'\t'"$candidate_name")
  done <<< "$PAIRS"
  pidfile="$RUN_DIR/codex-bridge.$bridge_key.pid"
  # Same name the out-of-sandbox launcher uses for its own per-bridge thread
  # record (codex-bridge-launcher.sh's thread_file) -- not shared machinery,
  # just the same convention, so a reader who knows one knows the other, and
  # so self-fix.sh's own state check (#1470 review) can read the truth for
  # either architecture from one place.
  #
  # A live pidfile here is left ALONE even when its bound thread is stale
  # (#1470 review round 4): "alive" only proves a pid is running, never that
  # it is THIS bridge -- a reused pid could belong to something else
  # entirely -- and this path, unlike the launcher, has no lease/start-token
  # reaper to prove the old writer is actually gone before a replacement is
  # spawned beside it (#935's hazard). Production arms the launcher
  # (codex-monitor.sh sets AGMSG_CODEX_BRIDGE_LAUNCHER=1), which DOES have
  # that reaper and already self-heals a thread change on its own polling
  # cadence; this direct path's job is only to stand down safely, not to
  # retry. self-fix.sh reads the stale thread_file it leaves behind and
  # reports the seat as needing another pass, rather than this hook
  # guessing at a repair it cannot safely make.
  if [ -f "$pidfile" ]; then
    bridge_pid=$(cat "$pidfile" 2>/dev/null || true)
    if [ -n "$bridge_pid" ] && _agmsg_pid_alive "$bridge_pid"; then
      return 0
    fi
  fi
  thread_file="$RUN_DIR/codex-bridge.$bridge_key.thread"

  log="$RUN_DIR/codex-bridge.$bridge_key.log"
  # An explicit AGMSG_CODEX_BRIDGE_CMD is a complete runnable (tests, custom
  # wrappers) — run it as-is. Only the default codex-bridge.js is launched
  # through a resolved Node, since its env-node shebang fails in shells where a
  # version-manager Node is not on PATH (#170).
  if [ -n "${AGMSG_CODEX_BRIDGE_CMD:-}" ]; then
    bridge_run=("$AGMSG_CODEX_BRIDGE_CMD")
  else
    bridge_run=("$(agmsg_resolve_node)" "$SKILL_DIR/scripts/drivers/types/codex/codex-bridge.js")
  fi
  local storage_dir
  storage_dir="$(agmsg_storage_dir)"
  # The bridge outlives this hook, so it must not carry the harness's
  # descriptors — the same leak that hung a macOS CI shard from the launcher.
  #
  # This file is SOURCED into session-start.sh's global context, so calling the
  # close here directly would shut descriptors belonging to the shell that
  # sourced us. The subshell is what makes it safe: the close applies to the
  # forked child, which is the process that goes on to become the bridge, and
  # the parent keeps everything it had (review P1).
  #
  # The `3>&- 4>&-` stays on the spawn line as well. test_spawn_fd_guard.bats
  # requires it there and says why: a file-level close can sit inside a
  # function, inside a branch that never runs, or after the spawn it is meant
  # to cover, so the guard is checked per line and the redundancy is deliberate.
  # The subshell close is the part that reaches the descriptors bats numbered.
  (
    agmsg_close_inherited_fds
    nohup "${bridge_run[@]}" \
      --project "$PROJECT" \
      --workspace-root "$(agmsg_real_dir "$storage_dir")" \
      --workspace-root "$(agmsg_real_dir "$SKILL_DIR/teams")" \
      --workspace-root "$(agmsg_real_dir "$SKILL_DIR/run")" \
      --type "$TYPE" \
      "${bridge_pairs[@]}" \
      --thread "$thread_id" \
      --app-server "$app_server" \
      --inline-inbox \
      >>"$log" 2>&1 3>&- 4>&- &
  )
  printf '%s' "$thread_id" > "$thread_file" 2>/dev/null || true
  return 0
}
