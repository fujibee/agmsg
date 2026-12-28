#!/usr/bin/env bash
# agmsgd's CLI ("agmsg daemon start|stop|status|enable|disable").
# Takes the subcommand as its first argument so the `agmsg` dispatcher
# wraps this file directly. User-facing instructions use `agmsg daemon ...`
# and give the installed dispatcher's absolute path when PATH is not set.
#
# No Node is required for `status` on the fast path: it reads
# install.db directly with sqlite3 first, and only shells out to Node
# (status.mjs) for the fuller decision text when Node is available and
# the record even suggests it's worth asking.
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
SKILL_DIR="$(cd "$SCRIPT_DIR/.." && pwd)"
INSTALL_DB="$SKILL_DIR/run/install.db"
LOCK_DB="$SKILL_DIR/.install-op/lock.db"
LAUNCHER="$SCRIPT_DIR/daemon/agmsgd-launch.sh"
# shellcheck source=lib/daemon-state.sh
source "$SCRIPT_DIR/lib/daemon-state.sh"
# shellcheck source=lib/storage.sh
source "$SCRIPT_DIR/lib/storage.sh"
# shellcheck source=lib/daemon-env.sh
source "$SCRIPT_DIR/lib/daemon-env.sh"
# shellcheck source=lib/daemon-seats.sh
source "$SCRIPT_DIR/lib/daemon-seats.sh"
# shellcheck source=lib/install-db.sh
source "$SCRIPT_DIR/lib/install-db.sh"
# shellcheck source=lib/sqlpath.sh
source "$SCRIPT_DIR/lib/sqlpath.sh"
# shellcheck source=lib/node.sh
source "$SCRIPT_DIR/lib/node.sh"
# shellcheck source=lib/hash.sh
source "$SCRIPT_DIR/lib/hash.sh"
# shellcheck source=lib/update-command.sh
source "$SCRIPT_DIR/lib/update-command.sh"
# shellcheck source=lib/down-notice.sh
source "$SCRIPT_DIR/lib/down-notice.sh"
# shellcheck source=lib/daemon-tools.sh
source "$SCRIPT_DIR/lib/daemon-tools.sh"
# shellcheck source=lib/shquote.sh
source "$SCRIPT_DIR/lib/shquote.sh"

# A scheduler starts this with its own minimal PATH (cron: /usr/bin:/bin), where the user's
# ~/.local/bin and version-manager directories are missing. Find sqlite3 and node the way the
# last `agmsg daemon start` did before anything below needs them.
agmsg_daemon_extend_path "$SKILL_DIR"

_path_hint() {
  printf 'If agmsg is not found, use "%s/scripts/agmsg" daemon %s.\n' "$SKILL_DIR" "$1"
}

# Overridable so tests never register anything into the REAL resident
# manager (the real gui launchd domain, the real systemd --user, the real
# Task Scheduler) -- a test that killed a hung process outright, bypassing
# its own teardown, left exactly one real launchd unit behind on this
# machine. Tests point these at fake stand-ins; real registration is
# exercised only by hand and always torn down right after.
AGMSGD_LAUNCHCTL="${AGMSGD_LAUNCHCTL:-launchctl}"
AGMSGD_SYSTEMCTL="${AGMSGD_SYSTEMCTL:-systemctl}"
AGMSGD_SCHTASKS="${AGMSGD_SCHTASKS:-schtasks}"
AGMSGD_TASKLIST="${AGMSGD_TASKLIST:-tasklist}"
# Empty selects the absolute native whoami.exe under the Windows system root.
AGMSGD_WHOAMI="${AGMSGD_WHOAMI:-}"

_usage() {
  cat >&2 <<'EOF'
usage: agmsg daemon start|stop|status|enable|disable|offer <type>|env clear
status options: --json (machine-readable), --all (include older destinations)
EOF
}

_require_install_db() {
  if [ ! -f "$INSTALL_DB" ]; then
    echo "agmsg daemon: run/install.db does not exist -- run install.sh first" >&2
    exit 1
  fi
  if ! command -v sqlite3 >/dev/null 2>&1; then
    echo "agmsg daemon: sqlite3 was not found (searched: $(agmsg_daemon_tools_searched), the directories recorded by an earlier agmsg daemon start, and the usual user and package-manager directories). Nothing was changed. Run this from a shell where sqlite3 works, or put its directory on PATH, then run it again." >&2
    exit 1
  fi
}

# An install.db made by an older install.sh lacks meta's node columns and the
# daemon tables; bring it up to schema.sql. Only the commands that change
# daemon state call this -- status stays a read.
_ensure_install_db_schema() {
  _require_install_db
  agmsg_install_db_apply_schema "$INSTALL_DB" "$SCRIPT_DIR/daemon/schema.sql" || {
    echo "agmsg daemon: could not bring run/install.db up to date" >&2
    exit 1
  }
}

# Runs $1 (one or more SQL statements against install.db's tables,
# unqualified names -- see below) inside the operation lock. Optional
# remaining arguments name one resident-manager action that must share the
# same lock (enable/register or disable/unregister).
#
# The EXCLUSIVE lock belongs to $LOCK_DB (an empty file, PR 2's own
# design -- the lock IS the file, nothing is ever written into it
# directly). $1's statements target install.db, so install.db is ATTACHed
# into the SAME connection/transaction that holds the lock: a bare
# `sqlite3 "$LOCK_DB" "...UPDATE daemon_intent..."` would run that UPDATE
# against $LOCK_DB itself, which has no such table at all -- caught
# exactly this way while testing (`no such table: daemon_intent` even
# though install.db plainly has the table). ATTACH keeps the lock where
# PR 2 says it lives while still writing to the file that actually holds
# the data, in one real cross-file transaction.
_install_generation() {
  local install_id manifest_path_sql manifest_id manifest_gen manifest_pair
  install_id="$(agmsg_sqlite "$INSTALL_DB" "SELECT install_id FROM meta;" 2>/dev/null)" || return 1
  manifest_path_sql="$(agmsg_sql_readfile_path "$SKILL_DIR/run/install-manifest.json")"
  # Captured on its own line, THEN split -- not `IFS='|' read ... < <(agmsg_sqlite ...)`
  # (review on #1668/#1631): a temporary assignment on a simple command's own
  # line is visible to every word expansion on that same line, including a
  # process substitution's subshell, so IFS='|' was still in effect inside
  # agmsg_sqlite() there. storage.sh's agmsg_sqlite() relies on the DEFAULT
  # IFS to word-split $_AGMSG_ESCAPE_FLAG ('-escape off') into two argv for
  # sqlite3; under IFS='|' that string stayed one argument, and `sqlite3
  # '-escape off' -cmd ...` failed outright on any sqlite3 build that
  # supports -escape (3.50+) -- enable never got past this read on such a
  # build, let alone to lock acquisition.
  manifest_pair="$(agmsg_sqlite :memory: "SELECT json_extract(CAST(readfile('$manifest_path_sql') AS TEXT), '\$.install_id') || '|' || json_extract(CAST(readfile('$manifest_path_sql') AS TEXT), '\$.gen');" 2>/dev/null)" || return 1
  IFS='|' read -r manifest_id manifest_gen <<<"$manifest_pair"
  [ -n "$install_id" ] && [ "$manifest_id" = "$install_id" ] && [ -n "$manifest_gen" ] || return 1
  printf '%s:%s' "$install_id" "$manifest_gen"
}

# Hold the SQLite installation lock across the database change and the
# resident-manager operation. The install generation is captured before
# acquisition and rechecked while the lock is held, so an upgrade between
# those points cannot register an obsolete launcher.
_with_op_lock() {
  # A lock helper that exits early must show up as "could not acquire", not as
  # this shell dying silently on a write to a closed pipe (exit 141).
  trap '' PIPE
  local rc=0
  # Set by _with_op_lock_run when it gave up before holding the lock, so a
  # caller can tell "nothing ran" from "the action ran and failed".
  OP_LOCK_NOT_ACQUIRED=0
  _with_op_lock_run "$@" || rc=$?
  trap - PIPE
  return "$rc"
}

# True while an install or update of THIS install is alive: its incomplete-
# operation record exists and the pid it names is still running. A record left by
# an operation that was killed is not "running".
_install_operation_running() {
  local record="$SKILL_DIR/run/install-op-incomplete.json" pid
  [ -f "$record" ] || return 1
  pid="$(sed -n 's/.*"actor_pid"[[:space:]]*:[[:space:]]*\([0-9][0-9]*\).*/\1/p' "$record" 2>/dev/null | head -n 1)"
  case "$pid" in ''|0|1) return 1 ;; esac
  _agmsg_pid_alive_local "$pid"
}

_with_op_lock_run() {
  local statements="$1" expected_generation current_generation ready applied lock_pid attach_path lock_dir
  local AGMSGD_LOCK_INSTALL_ID
  shift
  expected_generation="$(_install_generation)" || {
    # While an install or update runs, the completion record is moved aside and
    # does not match install.db yet: nothing is broken, and the update starts an
    # enabled agmsgd again when it is done.
    if _install_operation_running; then
      echo "agmsg daemon: another agmsg install or update is running; agmsgd will start when it finishes." >&2
      return 1
    fi
    echo "agmsg daemon: could not read this install's record (run/install-manifest.json does not match run/install.db, or one of them cannot be read). Repair it with: $(agmsg_update_command "$SKILL_DIR"), then try again." >&2
    return 1
  }
  AGMSGD_LOCK_INSTALL_ID="${expected_generation%%:*}"
  # The lock lives in .install-op/ at the install root; the installer makes it,
  # and an install that predates it gets it here.
  mkdir -p "${LOCK_DB%/*}" 2>/dev/null || true
  lock_dir="$(mktemp -d "$SKILL_DIR/run/daemon-op-lock.XXXXXX")" || return 1
  if [ "$(_os)" = windows ] && [ "${BASH_VERSINFO[0]}" -ge 4 ]; then
    # The native sqlite3 on Windows cannot be driven through an MSYS FIFO (it
    # never answers), so talk to it over a coprocess's anonymous pipes. eval
    # keeps the coproc syntax out of the parse for shells that lack it (bash
    # 3.2 has no coproc; Git Bash ships bash 5).
    eval 'coproc agmsgd_lock_sql { sqlite3 -batch "$LOCK_DB" 3>&- 4>&-; }'
    lock_pid="${agmsgd_lock_sql_PID:-}"
    if [ -z "$lock_pid" ] || [ -z "${agmsgd_lock_sql[0]:-}" ] || [ -z "${agmsgd_lock_sql[1]:-}" ]; then
      rmdir "$lock_dir" 2>/dev/null || true
      echo 'agmsg daemon: could not start sqlite3 to hold the install operation lock' >&2
      return 1
    fi
    exec 8>&"${agmsgd_lock_sql[1]:-}" 9<&"${agmsgd_lock_sql[0]:-}"
    eval "exec ${agmsgd_lock_sql[1]:-}>&- ${agmsgd_lock_sql[0]:-}<&-"
  else
    mkfifo "$lock_dir/in" "$lock_dir/out"
    sqlite3 -batch "$LOCK_DB" < "$lock_dir/in" > "$lock_dir/out" 3>&- 4>&- &
    lock_pid=$!
    exec 8> "$lock_dir/in"
    exec 9< "$lock_dir/out"
  fi
  attach_path="$(agmsg_sql_readfile_path "$INSTALL_DB")"
  # A holder that releases within a short bound (another daemon command, an
  # installer finishing) is waited out instead of failing on the first
  # "database is locked".
  printf '%s\n' '.bail on' ".timeout ${AGMSGD_LOCK_WAIT_MS:-5000}" "ATTACH DATABASE '$attach_path' AS installdb;" 'BEGIN EXCLUSIVE;' '.print LOCKED' >&8
  if ! IFS= read -r -t 10 ready <&9 || [ "${ready%$'\r'}" != "LOCKED" ]; then
    printf 'ROLLBACK;\n.quit\n' >&8 2>/dev/null || true
    exec 8>&-
    exec 9<&-
    wait "$lock_pid" 2>/dev/null || true
    rm -f "$lock_dir/in" "$lock_dir/out"
    rmdir "$lock_dir"
    OP_LOCK_NOT_ACQUIRED=1
    echo "agmsg daemon: could not acquire the install operation lock (another agmsg install or daemon command holds it). Nothing was changed; try again in a moment." >&2
    return 1
  fi
  local generation_row generation_marker manifest_sql
  manifest_sql="$(agmsg_sql_readfile_path "$SKILL_DIR/run/install-manifest.json")"
  printf '%s\n' "SELECT CASE WHEN json_extract(CAST(readfile('$manifest_sql') AS TEXT), '\$.install_id') = (SELECT install_id FROM installdb.meta) THEN (SELECT install_id FROM installdb.meta) || ':' || json_extract(CAST(readfile('$manifest_sql') AS TEXT), '\$.gen') ELSE '' END;" '.print GENERATION_END' >&8
  IFS= read -r -t 10 generation_row <&9 || generation_row=""
  IFS= read -r -t 10 generation_marker <&9 || generation_marker=""
  current_generation="${generation_row%$'\r'}"
  if [ "${generation_marker%$'\r'}" != "GENERATION_END" ] || [ "$current_generation" != "$expected_generation" ]; then
    printf 'ROLLBACK;\n.quit\n' >&8
    exec 8>&-
    exec 9<&-
    wait "$lock_pid" 2>/dev/null || true
    rm -f "$lock_dir/in" "$lock_dir/out"
    rmdir "$lock_dir"
    echo "agmsg daemon: install generation changed while acquiring the operation lock; try again" >&2
    return 1
  fi
  if [ -n "$statements" ]; then
    # Upgrade rc.1 inside this connection's operation lock and transaction.
    local has_codex_path
    printf '%s\n' "SELECT count(*) FROM pragma_table_info('meta', 'installdb') WHERE name='codex_path';" >&8
    IFS= read -r -t 10 has_codex_path <&9 || has_codex_path=""
    has_codex_path="${has_codex_path%$'\r'}"
    if [ "$has_codex_path" = 0 ]; then
      printf '%s\n' 'ALTER TABLE installdb.meta ADD COLUMN codex_path TEXT;' >&8
    elif [ "$has_codex_path" != 1 ]; then
      printf 'ROLLBACK;\n.quit\n' >&8 2>/dev/null || true
      exec 8>&-
      exec 9<&-
      wait "$lock_pid" 2>/dev/null || true
      rm -f "$lock_dir/in" "$lock_dir/out"
      rmdir "$lock_dir"
      echo 'agmsg daemon: could not inspect the Codex executable column' >&2
      return 1
    fi
    printf '%s\n.print APPLIED\n' "$statements" >&8
    if ! IFS= read -r -t 10 applied <&9 || [ "${applied%$'\r'}" != "APPLIED" ]; then
      printf 'ROLLBACK;\n.quit\n' >&8 2>/dev/null || true
      exec 8>&-
      exec 9<&-
      wait "$lock_pid" 2>/dev/null || true
      rm -f "$lock_dir/in" "$lock_dir/out"
      rmdir "$lock_dir"
      echo "agmsg daemon: install database update failed" >&2
      return 1
    fi
  fi
  local action_status=0
  if [ "$#" -gt 0 ]; then
    "$@" || action_status=$?
  fi
  if [ "$action_status" -eq 0 ]; then
    printf 'COMMIT;\n' >&8
  else
    printf 'ROLLBACK;\n' >&8
  fi
  printf '.quit\n' >&8
  exec 8>&-
  exec 9<&-
  wait "$lock_pid" || action_status=1
  rm -f "$lock_dir/in" "$lock_dir/out"
  rmdir "$lock_dir"
  return "$action_status"
}

# A short, stable id for this install's resident-manager unit name,
# derived from the install anchor (realpath + install_id). Beta uses two
# of the three (root path, install_id); the record DB's own path is
# already implied by being run/install.db under this same root, so it is
# not a third independent input here.
_unit_id() {
  local install_id="${AGMSGD_LOCK_INSTALL_ID:-}"
  if [ -z "$install_id" ]; then
    install_id="$(agmsg_sqlite "$INSTALL_DB" "SELECT install_id FROM meta;" 2>/dev/null)"
  fi
  # shasum is absent from Git Bash; agmsg_sha256 falls back to sha256sum.
  printf '%s:%s' "$SKILL_DIR" "$install_id" | agmsg_sha256 | cut -c1-12
}

_os() {
  case "$(uname -s)" in
    Darwin) echo darwin ;;
    Linux) echo linux ;;
    MINGW*|MSYS*|CYGWIN*) echo windows ;;
    *) echo unknown ;;
  esac
}

# ---------------------------------------------------------------------------
# Resident registration. One function per OS; enable/
# disable call whichever applies. Only the darwin path has been run for
# real in this environment -- linux (systemd --user) and windows (Task
# Scheduler) use the same contract and are shellchecked, but need
# their own hands-on confirmation on those platforms, flagged in the PR
# rather than claimed here.
# ---------------------------------------------------------------------------

_launchd_label() { printf 'cc.agmsg.agmsgd.%s' "$(_unit_id)"; }
_launchd_plist_path() { printf '%s/Library/LaunchAgents/%s.plist' "$HOME" "$(_launchd_label)"; }

_register_darwin() {
  local node_path="$1" label plist
  label="$(_launchd_label)"
  plist="$(_launchd_plist_path)"
  mkdir -p "$(dirname "$plist")"
  local plist_new="$plist.new.$$"
  cat > "$plist_new" <<EOF
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>Label</key><string>$label</string>
  <key>ProgramArguments</key>
  <array>
    <string>$LAUNCHER</string>
  </array>
  <key>RunAtLoad</key><false/>
  <key>KeepAlive</key>
  <dict>
    <key>SuccessfulExit</key><false/>
  </dict>
  <key>ThrottleInterval</key><integer>60</integer>
  <key>StandardErrorPath</key><string>$SKILL_DIR/run/agmsgd.stderr.log</string>
</dict>
</plist>
EOF
  # The unit does not name Node or Codex (the launcher reads them from
  # install.db), so a re-enable that only changes those leaves the loaded unit
  # as it is: re-registering it would stop a running agmsgd for nothing.
  # Only when launchd really has it loaded: a plist file can outlive its
  # registration (bootout, a new login session), and then it must be loaded.
  if [ -f "$plist" ] && cmp -s "$plist" "$plist_new" \
    && { "$AGMSGD_LAUNCHCTL" print "gui/$(id -u)/$label" >/dev/null 2>&1 || "$AGMSGD_LAUNCHCTL" list "$label" >/dev/null 2>&1; }; then
    rm -f "$plist_new"
    return 0
  fi
  mv "$plist_new" "$plist"
  "$AGMSGD_LAUNCHCTL" bootstrap "gui/$(id -u)" "$plist" 2>/dev/null || "$AGMSGD_LAUNCHCTL" load "$plist"
}

_unregister_darwin() {
  local label plist
  label="$(_launchd_label)"
  plist="$(_launchd_plist_path)"
  if [ -f "$plist" ]; then
    if ! "$AGMSGD_LAUNCHCTL" bootout "gui/$(id -u)/$label" 2>/dev/null && ! "$AGMSGD_LAUNCHCTL" unload "$plist" 2>/dev/null; then
      echo "agmsg daemon: could not unregister launchd service $label" >&2
      return 1
    fi
    rm -f "$plist"
  fi
}

# False on a machine with no systemd user manager (a container, WSL1, a
# minimal image): no systemctl at all, or one that cannot reach a user bus.
_systemd_user_usable() { "$AGMSGD_SYSTEMCTL" --user show-environment >/dev/null 2>&1; }

_systemd_unit_path() { printf '%s/.config/systemd/user/agmsgd-%s.service' "$HOME" "$(_unit_id)"; }

# The system unit (agmsg daemon enable --system), for hosts that have no systemd user
# manager. Written only when asked for, and only where this user can write system units;
# otherwise nothing is changed and the exact admin commands are printed.
AGMSGD_SYSTEM_UNIT_DIR="${AGMSGD_SYSTEM_UNIT_DIR:-/etc/systemd/system}"
_systemd_system_unit_path() { printf '%s/agmsgd-%s.service' "$AGMSGD_SYSTEM_UNIT_DIR" "$(_unit_id)"; }
_systemd_system_unit_registered() { [ -f "$(_systemd_system_unit_path)" ]; }
# False where there is no systemd system manager to talk to (a container, WSL1).
_systemd_system_usable() { "$AGMSGD_SYSTEMCTL" show-environment >/dev/null 2>&1; }

# The PATH a systemd --user service gets: the directories holding sqlite3 and
# the recorded Node, then systemd's own default. systemd --user starts units
# with a minimal PATH (no ~/.local/bin, no version-manager shims), and the
# launcher needs sqlite3 before it can read anything. Directories that cannot
# be written into a quoted unit line (a quote, backslash or control character)
# are left out. $1 is the Node enable resolved.
_systemd_unit_path_dirs() {
  local node_path="$1" dir out="" tool
  for tool in "$(command -v sqlite3 2>/dev/null || true)" "$node_path"; do
    case "$tool" in */*) dir="${tool%/*}" ;; *) continue ;; esac
    [ -n "$dir" ] || dir=/
    case "$dir" in /*) ;; *) continue ;; esac
    case "$dir" in *[\\\"[:cntrl:]]*) continue ;; esac
    case ":$out:" in *":$dir:"*) continue ;; esac
    out="${out:+$out:}$dir"
  done
  printf '%s' "${out:+$out:}/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin"
}

# NOT YET RUN ON LINUX in this environment -- configured with
# (Restart=on-failure, RestartSec=30s) and shellchecked only.
#
# StartLimitBurst=0 turns off systemd's own restart-rate limiting (its
# default is 5 restarts within a 10s window when unset -- not "no limit").
# agmsgd is a resident a user expects to come back on its own; a crash loop
# giving up and sitting dead until someone manually runs `systemctl --user
# reset-failed` is exactly the terminal stop class B/C work (1.7.2, decision
# 11-04) is removing. RestartSec=30s already bounds the retry rate (one
# attempt per 30s, same as before), so this keeps backoff while dropping the
# burst cap that used to end it permanently (S04).
_register_linux() {
  local node_path="$1" unit_path unit_name unit_env
  unit_path="$(_systemd_unit_path)"
  unit_name="$(basename "$unit_path")"
  # systemd expands %-specifiers in Environment= values.
  unit_env="$(_systemd_unit_path_dirs "$node_path")"
  unit_env="${unit_env//%/%%}"
  mkdir -p "$(dirname "$unit_path")"
  cat > "$unit_path" <<EOF
[Unit]
Description=agmsgd ($SKILL_DIR)
StartLimitIntervalSec=600
StartLimitBurst=0

[Service]
ExecStart=$LAUNCHER
Environment="PATH=$unit_env"
Restart=on-failure
RestartSec=30s

[Install]
WantedBy=default.target
EOF
  "$AGMSGD_SYSTEMCTL" --user daemon-reload
  "$AGMSGD_SYSTEMCTL" --user enable "$unit_name"
}

# The text of the system unit: the same ExecStart, PATH and restart policy as the user
# unit, run as the user that enabled it. User and home are written as plain values; one
# that cannot be written into a quoted unit line is refused rather than altered.
_system_unit_text() {
  local node_path="$1" run_user run_home unit_env
  run_user="$(id -un)"
  run_home="$HOME"
  case "$run_user" in ''|*[!A-Za-z0-9._-]*) echo "agmsg daemon enable --system: the user name '$run_user' cannot be written into a unit; nothing was changed" >&2; return 1 ;; esac
  case "$run_home" in /*) ;; *) echo "agmsg daemon enable --system: HOME is not an absolute path; nothing was changed" >&2; return 1 ;; esac
  case "$run_home" in *[\\\"%[:cntrl:]]*) echo "agmsg daemon enable --system: HOME contains a character a unit cannot hold; nothing was changed" >&2; return 1 ;; esac
  unit_env="$(_systemd_unit_path_dirs "$node_path")"
  unit_env="${unit_env//%/%%}"
  cat <<EOF
[Unit]
Description=agmsgd ($SKILL_DIR)
StartLimitIntervalSec=600
StartLimitBurst=0

[Service]
User=$run_user
Environment="HOME=$run_home"
Environment="PATH=$unit_env"
ExecStart=$LAUNCHER
Restart=on-failure
RestartSec=30s

[Install]
WantedBy=multi-user.target
EOF
}

# Can this user write system units: the directory is writable. Anything else is a refusal
# that names what an administrator would run.
_system_unit_dir_writable() { [ -d "$AGMSGD_SYSTEM_UNIT_DIR" ] && [ -w "$AGMSGD_SYSTEM_UNIT_DIR" ]; }

# Root, or passwordless sudo, is enough to manage the system unit. `sudo -n` never prompts, so
# a host that would ask for a password counts as "cannot" here and the command goes on to the
# next way of keeping agmsgd alive instead of waiting on a prompt. AGMSGD_SUDO exists so tests
# never run the real sudo.
AGMSGD_SUDO="${AGMSGD_SUDO:-sudo}"
AGMSGD_CRONTAB="${AGMSGD_CRONTAB:-crontab}"
_sudo_passwordless() { command -v "$AGMSGD_SUDO" >/dev/null 2>&1 && "$AGMSGD_SUDO" -n true >/dev/null 2>&1; }
_system_unit_can_write() { _system_unit_dir_writable || { [ -d "$AGMSGD_SYSTEM_UNIT_DIR" ] && _sudo_passwordless; }; }
# Runs a command that changes the system unit: as this user where the directory is writable
# (root), otherwise through passwordless sudo.
_priv() { if _system_unit_dir_writable; then "$@"; else "$AGMSGD_SUDO" -n "$@"; fi; }

_system_unit_admin_enable_commands() {
  local staged="$1" unit_path unit_name
  unit_path="$(_systemd_system_unit_path)"; unit_name="$(basename "$unit_path")"
  echo "  An administrator completes it (this is the only step that needs root):" >&2
  echo "    sudo install -m 644 '$staged' '$unit_path' && sudo systemctl daemon-reload && sudo systemctl enable --now '$unit_name'" >&2
  echo "  Until then 'agmsg daemon status' reports agmsgd stopped while enabled. To cancel instead: agmsg daemon disable. Running 'agmsg daemon enable --system' again after the administrator is done is safe: it accepts the installed unit." >&2
}

# Registers the system unit. An administrator may already have installed it (the commands
# a refusal prints): a unit identical to what this would write and already enabled is
# accepted as it is, so the user can finish the enable (Node, intent) without write access.
# Every step is checked, and a unit this run wrote is removed again if a later step fails.
_register_linux_system() {
  local node_path="$1" unit_path unit_name staged
  unit_path="$(_systemd_system_unit_path)"; unit_name="$(basename "$unit_path")"
  mkdir -p "$SKILL_DIR/run"
  staged="$SKILL_DIR/run/$unit_name.tmp.$$"
  _system_unit_text "$node_path" > "$staged" || { rm -f "$staged"; return 1; }
  if [ -f "$unit_path" ] && cmp -s "$staged" "$unit_path" && "$AGMSGD_SYSTEMCTL" is-enabled "$unit_name" >/dev/null 2>&1; then
    rm -f "$staged"
    return 0
  fi
  # A unit that was already there is put back if a later step fails; one this run created
  # is removed. Either way a failure leaves the registration as it was before.
  local previous=""
  if [ -f "$unit_path" ]; then
    previous="$SKILL_DIR/run/$unit_name.previous.$$"
    cp "$unit_path" "$previous" || { rm -f "$staged" "$previous"; echo "agmsg daemon enable --system: could not keep a copy of the existing $unit_path; nothing was changed" >&2; return 1; }
  fi
  # Puts the registration back; says what happened and never claims a restore that did not.
  # If the old unit cannot be written back, its copy is KEPT and named.
  local undo_note=""
  _system_unit_undo() {
    undo_note=""
    if [ -n "$previous" ]; then
      if _priv cp "$previous" "$unit_path.tmp.$$" && _priv mv -f "$unit_path.tmp.$$" "$unit_path"; then
        undo_note="the previous unit file was put back as it was"
      else
        _priv rm -f "$unit_path.tmp.$$"
        undo_note="the previous unit file could NOT be put back; its copy is kept at $previous, and $unit_path now holds the new one. To restore it: sudo cp '$previous' '$unit_path' && sudo systemctl daemon-reload"
        keep_previous=1
      fi
    elif _priv rm -f "$unit_path" 2>/dev/null && [ ! -e "$unit_path" ]; then
      undo_note="the unit file was removed again"
    else
      undo_note="the unit file this run wrote could NOT be removed; remove it with: sudo rm '$unit_path' && sudo systemctl daemon-reload"
    fi
    _priv "$AGMSGD_SYSTEMCTL" daemon-reload >/dev/null 2>&1 || true
    rm -f "$staged"
    [ "${keep_previous:-0}" = 1 ] || rm -f "$previous"
  }
  local keep_previous=0
  if ! { _priv cp "$staged" "$unit_path.tmp.$$" && _priv mv -f "$unit_path.tmp.$$" "$unit_path"; }; then
    _priv rm -f "$unit_path.tmp.$$" 2>/dev/null || true
    rm -f "$staged" "$previous"
    echo "agmsg daemon enable --system: could not write $unit_path; the registration is as it was" >&2
    return 1
  fi
  if ! _priv "$AGMSGD_SYSTEMCTL" daemon-reload; then
    _system_unit_undo
    echo "agmsg daemon enable --system: systemctl daemon-reload failed; $undo_note; nothing new is registered" >&2
    return 1
  fi
  if ! _priv "$AGMSGD_SYSTEMCTL" enable "$unit_name"; then
    _system_unit_undo
    echo "agmsg daemon enable --system: systemctl enable $unit_name failed; $undo_note; nothing new is registered" >&2
    return 1
  fi
  rm -f "$staged" "$previous"
}

_unregister_linux_system() {
  local unit_path unit_name
  unit_path="$(_systemd_system_unit_path)"; unit_name="$(basename "$unit_path")"
  [ -f "$unit_path" ] || return 0
  if ! _system_unit_can_write; then
    echo "agmsg daemon: the system unit $unit_name is registered but this user cannot remove it; nothing was changed. An administrator can run:" >&2
    echo "    sudo systemctl disable --now '$unit_name' && sudo rm '$unit_path' && sudo systemctl daemon-reload" >&2
    return 1
  fi
  if ! _priv "$AGMSGD_SYSTEMCTL" disable --now "$unit_name"; then
    echo "agmsg daemon: could not disable the system unit $unit_name (it may need an administrator: sudo systemctl disable --now '$unit_name')" >&2
    return 1
  fi
  _priv rm -f "$unit_path"
  _priv "$AGMSGD_SYSTEMCTL" daemon-reload
}

# A unit registered before this fix (StartLimitBurst=5) can still be sitting
# "failed" (systemd gave up restarting it) when this code runs. One
# self-heal attempt per status/doctor check: clear the failure latch and
# start it again. Desired=off is never looked at here by design -- an
# explicitly disabled unit has no unit file at all (_unregister_linux
# removes it), so there is nothing for "systemctl is-failed" to ever match
# in that case; this never fights an explicit `agmsg daemon disable`.
# Leaves a down_notice only when the self-heal attempt itself fails, cleared
# the moment the unit is next seen running.
_linux_recover_if_failed() {
  _systemd_user_usable || return 0
  local unit_path unit_name
  unit_path="$(_systemd_unit_path)"
  [ -f "$unit_path" ] || return 0
  unit_name="$(basename "$unit_path")"
  if [ "$("$AGMSGD_SYSTEMCTL" --user is-active "$unit_name" 2>/dev/null)" = active ]; then
    # A notice is diagnostic, not load-bearing: an I/O failure here
    # (rc 1, per the shared down-notice.sh contract) must never abort
    # this function or the command that called it.
    down_notice_clear agmsgd || :
    return 0
  fi
  [ "$("$AGMSGD_SYSTEMCTL" --user is-failed "$unit_name" 2>/dev/null)" = failed ] || return 0
  "$AGMSGD_SYSTEMCTL" --user reset-failed "$unit_name" >/dev/null 2>&1 || true
  if "$AGMSGD_SYSTEMCTL" --user start "$unit_name" >/dev/null 2>&1; then
    down_notice_clear agmsgd || :
  else
    down_notice_set agmsgd down \
      "systemd gave up restarting agmsgd and the automatic reset-failed + start retry also failed" \
      "systemctl --user reset-failed $unit_name && agmsg daemon start" || :
  fi
}

_unregister_linux() {
  local unit_path unit_name
  unit_path="$(_systemd_unit_path)"
  unit_name="$(basename "$unit_path")"
  if [ -f "$unit_path" ]; then
    # With no systemd user manager there is nothing registered with it to
    # undo; drop the unit file so disable can still finish.
    if _systemd_user_usable; then
      if ! "$AGMSGD_SYSTEMCTL" --user disable --now "$unit_name"; then
        echo "agmsg daemon: could not disable systemd user service $unit_name" >&2
        return 1
      fi
      rm -f "$unit_path"
      "$AGMSGD_SYSTEMCTL" --user daemon-reload
    else
      rm -f "$unit_path"
    fi
  fi
}

_schtasks_name() { printf 'agmsgd-%s' "$(_unit_id)"; }

_service_registered() {
  case "$(_os)" in
    darwin) [ -f "$(_launchd_plist_path)" ] ;;
    linux) [ -f "$(_systemd_unit_path)" ] || _systemd_system_unit_registered ;;
    windows) [ -f "$SKILL_DIR/run/$(_schtasks_name).xml" ] ;;
    *) return 1 ;;
  esac
}

_start_registered_service() {
  case "$(_os)" in
    darwin) "$AGMSGD_LAUNCHCTL" kickstart "gui/$(id -u)/$(_launchd_label)" ;;
    linux)
      if [ -f "$(_systemd_unit_path)" ]; then
        "$AGMSGD_SYSTEMCTL" --user start "$(basename "$(_systemd_unit_path)")"
      elif ! "$AGMSGD_SYSTEMCTL" start "$(basename "$(_systemd_system_unit_path)")"; then
        echo "agmsg daemon start: could not start the system unit $(basename "$(_systemd_system_unit_path)") as this user. An administrator can run: sudo systemctl start '$(basename "$(_systemd_system_unit_path)")'" >&2
        return 1
      fi
      ;;
    windows) _schtasks /Run /TN "$(_schtasks_name)" ;;
    *) echo "agmsg daemon start: unsupported resident manager" >&2; return 1 ;;
  esac
}

# A Muse VM (the recorded install terminal; one file read, no process).
_is_muse_host() {
  local t=""
  [ -f "$SKILL_DIR/run/install-terminal" ] && IFS= read -r t < "$SKILL_DIR/run/install-terminal" || true
  [ "$t" = muse ]
}

# A system unit left by an older agmsg on a Muse VM: it runs as root without the shell's
# proxy settings, and it is not ours to remove silently. Said plainly, with the exact line.
_muse_old_unit_registered() {
  _is_muse_host && [ "$(_os)" = linux ] && _systemd_system_unit_registered
}
_muse_old_unit_note() {
  local agmsg_cmd
  agmsg_cmd="$(printf '%q' "$SCRIPT_DIR/agmsg")"
  echo "agmsg daemon: a system service from an older agmsg is registered here ($(basename "$(_systemd_system_unit_path)")); it runs without your proxy settings, and /etc does not survive a recycle. It was left as it is. To switch to agmsgd running as this user, run: bash $agmsg_cmd daemon disable && bash $agmsg_cmd daemon enable"
}

# daemon env clear: forget the recorded proxy and CA environment (run/agmsgd-env). A shell with
# new values rewrites it on the next start; a shell with no proxy keeps the old record until this.
cmd_env() {
  case "${1:-}" in
    clear)
      [ $# -eq 1 ] || { _usage; return 2; }
      if [ -e "$SKILL_DIR/run/agmsgd-env" ] || [ -L "$SKILL_DIR/run/agmsgd-env" ]; then
        rm -f -- "$SKILL_DIR/run/agmsgd-env" || { echo "agmsg daemon env clear: could not remove $SKILL_DIR/run/agmsgd-env" >&2; return 1; }
        echo "agmsg daemon env clear: the recorded proxy environment was removed; the next start uses only the environment it is run with"
      else
        echo "agmsg daemon env clear: nothing was recorded"
      fi ;;
    *) _usage; return 2 ;;
  esac
}

_start_unregistered_launcher() {
  local stderr_log="${AGMSGD_TEST_LAUNCH_STDERR_LOG:-/dev/null}"
  bash "$LAUNCHER" </dev/null >/dev/null 2>"$stderr_log" 3>&- 4>&- &
  disown 2>/dev/null || true
}

# Task Scheduler registration uses XML for per-user, headless operation and
# resident settings that plain /Create flags cannot express.
# schtasks takes /Create-style switches; without this Git Bash rewrites a
# leading-slash argument into a path ("C:/Program Files/Git/Create").
_schtasks() {
  MSYS2_ARG_CONV_EXCL='*' "$AGMSGD_SCHTASKS" "$@"
}

# The task is registered "Interactive only": Task Scheduler runs it only while
# this user is signed in to Windows, at the console or over Remote Desktop. A
# machine used only over SSH has no such session, so the task never runs and
# `schtasks /Run` still reports SUCCESS. Say so when that is the case (#2024).
# A signed-in desktop has an explorer.exe of this user in a session other than
# 0 (SSH and services run in session 0). One tasklist call; prints nothing when
# it cannot tell.
_windows_no_logon_note() {
  local rows
  rows="$(MSYS2_ARG_CONV_EXCL='*' "$AGMSGD_TASKLIST" /FI "IMAGENAME eq explorer.exe" /FI "USERNAME eq ${USERNAME:-}" /FO CSV /NH 2>/dev/null)" || return 0
  rows="${rows//$'\r'/}"
  # Decide from recognised output only. A desktop session (an explorer.exe row
  # with Session# other than 0) means signed in. Rows all in session 0, or the
  # no-match INFO line alone (English tasklist), mean no one is signed in. Anything else -- an
  # unrecognised line, or no output -- says nothing.
  printf '%s\n' "$rows" | awk '
    /^[[:space:]]*$/ { next }
    /^"explorer\.exe","[0-9]+","[^"]*","[0-9]+",/ {
      split($0, f, "\",\""); rows++
      if (f[4] != "0") desktop = 1
      next
    }
    /^INFO: No tasks are running which match the specified criteria\.[[:space:]]*$/ { info++; next }
    { other = 1 }
    END { exit (other || desktop || (rows == 0 && info != 1) || (rows > 0 && info > 0)) ? 1 : 0 }
  ' || return 0
  echo "agmsg daemon: agmsgd's scheduled task runs only while you are signed in to Windows, and no one is signed in now (this machine is used only over SSH), so Task Scheduler does not start it. Sign in at the console or over Remote Desktop and it starts within a minute."
}

# Paths go into the task XML as text; a "&" in a user name would otherwise
# make the task impossible to create.
_xml_escape() {
  printf '%s' "$1" | sed -e 's/&/\&amp;/g' -e 's/</\&lt;/g' -e 's/>/\&gt;/g' -e 's/"/\&quot;/g'
}

# Query the Windows account token, not USERDOMAIN (which can say WORKGROUP).
# Git Bash's POSIX whoami is deliberately never searched on PATH.
_windows_task_user() {
  local identity domain user
  identity="$("$1" 2>/dev/null)" || return 1
  identity="${identity%$'\r'}"
  case "$identity" in ''|*$'\n'*|*$'\r'*) return 1 ;; esac
  domain="${identity%%\\*}"
  user="${identity#*\\}"
  [ "$domain" != "$identity" ] && [ -n "$domain" ] && [ -n "$user" ] || return 1
  case "$user" in *\\*) return 1 ;; esac
  printf '%s' "$identity"
}

_register_windows() {
  local node_path="$1" name xml
  name="$(_schtasks_name)"
  xml="$SKILL_DIR/run/${name}.xml"
  # A bare `bash.exe` in the task is resolved by CreateProcess, which looks in
  # System32 first and finds WSL's launcher there, not Git Bash. Name the Git
  # Bash that is running this script by its full path instead.
  local git_root git_bash native_bash native_launcher
  git_root="$(cygpath -m / 2>/dev/null || true)"
  git_root="${git_root%/}"
  git_bash="$git_root/bin/bash.exe"
  if [ -z "$git_root" ] || [ ! -f "$git_bash" ]; then
    echo "agmsg daemon: cannot find Git Bash's bin/bash.exe (looked for '$git_bash'); not registering the scheduled task" >&2
    return 1
  fi
  native_bash="$(cygpath -w "$git_bash" 2>/dev/null || printf '%s' "$git_bash")"
  native_launcher="$(cygpath -w "$LAUNCHER" 2>/dev/null || printf '%s' "$LAUNCHER")"
  # An unqualified logon trigger means every user and requires elevation.
  # Do not silently broaden the trigger when the current identity is missing.
  local task_user system_root native_conhost arguments identity_command
  system_root="${SYSTEMROOT:-${SystemRoot:-${WINDIR:-}}}"
  if [ -z "$system_root" ]; then
    echo "agmsg daemon: cannot determine the Windows system directory (SystemRoot is required); not registering the scheduled task" >&2
    return 1
  fi
  system_root="${system_root%\\}"
  system_root="${system_root%/}"
  identity_command="$AGMSGD_WHOAMI"
  if [ -z "$identity_command" ]; then
    identity_command="$(cygpath -u "$system_root\\System32\\whoami.exe" 2>/dev/null || true)"
  fi
  if [ -z "$identity_command" ] || ! task_user="$(_windows_task_user "$identity_command")"; then
    echo "agmsg daemon: cannot determine the Windows task user from native whoami.exe; not registering the scheduled task" >&2
    return 1
  fi
  task_user="$(_xml_escape "$task_user")"
  native_conhost="$(_xml_escape "$system_root\\System32\\conhost.exe")"
  arguments="$(_xml_escape "--headless \"$native_bash\" \"$native_launcher\"")"
  local xml_utf8="$xml.utf8" xml_pending="$xml.pending"
  cat > "$xml_utf8" <<EOF
<?xml version="1.0" encoding="UTF-16"?>
<Task version="1.2" xmlns="http://schemas.microsoft.com/windows/2004/02/mit/task">
  <Triggers>
    <LogonTrigger><Enabled>true</Enabled><UserId>$task_user</UserId></LogonTrigger>
    <TimeTrigger>
      <Repetition><Interval>PT1M</Interval><StopAtDurationEnd>false</StopAtDurationEnd></Repetition>
      <StartBoundary>2000-01-01T00:00:00</StartBoundary>
      <Enabled>true</Enabled>
    </TimeTrigger>
  </Triggers>
  <Principals>
    <Principal id="agmsgd-user">
      <UserId>$task_user</UserId>
      <LogonType>InteractiveToken</LogonType>
      <RunLevel>LeastPrivilege</RunLevel>
    </Principal>
  </Principals>
  <Settings>
    <MultipleInstancesPolicy>IgnoreNew</MultipleInstancesPolicy>
    <DisallowStartIfOnBatteries>false</DisallowStartIfOnBatteries>
    <StopIfGoingOnBatteries>false</StopIfGoingOnBatteries>
    <ExecutionTimeLimit>PT0S</ExecutionTimeLimit>
    <RestartOnFailure>
      <Interval>PT1M</Interval>
      <Count>3</Count>
    </RestartOnFailure>
  </Settings>
  <Actions Context="agmsgd-user">
    <Exec>
      <Command>$native_conhost</Command>
      <Arguments>$arguments</Arguments>
    </Exec>
  </Actions>
</Task>
EOF
  if ! { printf '\xff\xfe'; iconv -f UTF-8 -t UTF-16LE "$xml_utf8"; } > "$xml_pending"; then
    rm -f "$xml_utf8" "$xml_pending"
    echo "agmsg daemon: could not encode the scheduled task XML" >&2
    return 1
  fi
  rm -f "$xml_utf8"
  local native_xml create_status=0
  native_xml="$(cygpath -w "$xml_pending" 2>/dev/null || printf '%s' "$xml_pending")"
  _schtasks /Create /TN "$name" /XML "$native_xml" /F || create_status=$?
  if [ "$create_status" -ne 0 ]; then
    # Only a successful registration may leave the service marker behind.
    rm -f "$xml_pending" "$xml"
    return "$create_status"
  fi
  mv -f "$xml_pending" "$xml"
}

_unregister_windows() {
  local name xml
  name="$(_schtasks_name)"
  xml="$SKILL_DIR/run/$name.xml"
  if [ ! -f "$xml" ]; then
    return 0
  fi
  if ! _schtasks /Delete /TN "$name" /F; then
    echo "agmsg daemon: could not delete scheduled task $name" >&2
    return 1
  fi
  rm -f "$xml"
}

_register() {
  case "$(_os)" in
    darwin) _register_darwin "$1" ;;
    linux) if [ "${AGMSGD_ENABLE_SYSTEM:-0}" = 1 ]; then _register_linux_system "$1"; else _register_linux "$1"; fi ;;
    windows) _register_windows "$1" ;;
    *) echo "agmsg daemon: unsupported OS for resident registration" >&2; return 1 ;;
  esac
}

_unregister() {
  case "$(_os)" in
    darwin) _unregister_darwin ;;
    linux) _unregister_linux && _unregister_linux_system ;;
    windows) _unregister_windows ;;
    *) return 0 ;;
  esac
}

# ---------------------------------------------------------------------------
# Subcommands
# ---------------------------------------------------------------------------

# Confirms Node by actually running it, the same check
# agmsgd-launch.sh itself does -- enable/start both need this before
# recording node_path/node_version.
_node_usable() {
  local resolved="$1"
  [ -n "$resolved" ] && [ -x "$resolved" ] || return 1
  "$resolved" --disable-warning=ExperimentalWarning -e '
    const [maj, min] = process.versions.node.split(".").map(Number);
    if (maj < 22 || (maj === 22 && min < 13)) process.exit(1);
    require("node:sqlite");
  ' 2>/dev/null || return 1
}

# Prints the first Node that passes _node_usable. Candidates, in order:
# the node_path recorded in install.db, AGMSG_NODE, then what
# agmsg_resolve_node finds (PATH, then version-manager and system
# locations). A shell whose PATH starts with an older Node still reaches the
# Node agmsgd was enabled with. `fresh-first` puts the recorded path last, for
# enable, which must record the Node it is run with rather than the old one.
_resolve_node() {
  local order="${1:-recorded-first}" recorded="" fresh candidate
  recorded="$(agmsg_sqlite "$INSTALL_DB" "SELECT node_path FROM meta;" 2>/dev/null || true)"
  recorded="${recorded%$'\r'}"
  fresh="$(agmsg_resolve_node 2>/dev/null || true)"
  if [ "$order" = fresh-first ]; then
    set -- "${AGMSG_NODE:-}" "$fresh" "$recorded"
  else
    set -- "$recorded" "${AGMSG_NODE:-}" "$fresh"
  fi
  for candidate in "$@"; do
    [ -n "$candidate" ] || continue
    # A bare name (agmsg_resolve_node's last resort) is looked up on PATH.
    case "$candidate" in */*) ;; *) candidate="$(command -v "$candidate" 2>/dev/null)" || continue ;; esac
    if _node_usable "$candidate"; then
      printf '%s' "$candidate"
      return 0
    fi
  done
  return 1
}

_resolve_codex() {
  local candidate dir rest="${PATH:-}:" override="${AGMSG_REAL_CODEX:-}"
  while :; do
    if [ -n "$override" ]; then
      candidate="$override"
      override=""
    elif [ -n "$rest" ]; then
      dir="${rest%%:*}"
      rest="${rest#*:}"
      [ -n "$dir" ] || dir=.
      candidate="$dir/codex"
    else
      return 1
    fi
    case "$candidate" in *[[:cntrl:]]*) continue ;; esac
    # npm puts an extensionless shim beside codex.exe on Windows; the queue
    # gate only accepts the native executable, so record that when it exists.
    if [ "$(_os)" = windows ]; then
      case "$candidate" in *.[eE][xX][eE]) ;; *) [ ! -f "$candidate.exe" ] || candidate="$candidate.exe" ;; esac
    fi
    [ -f "$candidate" ] && [ -x "$candidate" ] || continue
    if head -c 4096 "$candidate" 2>/dev/null | grep -q 'Optional Codex entrypoint shim for agmsg monitor mode'; then
      continue
    fi
    dir="$(cd "$(dirname "$candidate")" && pwd -P)" || continue
    candidate="$dir/$(basename "$candidate")"
    if command -v cygpath >/dev/null 2>&1; then
      candidate="$(cygpath -m "$candidate")" || continue
    fi
    printf '%s\n' "$candidate"
    return 0
  done
}

# Returns 0 when ready, 1 on timeout, 2 when a launcher declined because the
# intent moved on after it read it (a unit that just registered can launch in
# the gap before this run's own op_gen bump); the caller starts once more.
_wait_for_ready() {
  local target_op_gen="$1" since="${2:-}" waited=0
  while [ "$waited" -lt 100 ]; do
    local state op_gen owner_row started_at
    owner_row="$(agmsg_sqlite "$INSTALL_DB" "SELECT state || '|' || COALESCE(started_at, '') FROM daemon_owner;" 2>/dev/null || true)"
    state="${owner_row%%|*}"
    started_at="${owner_row#*|}"
    op_gen="$(agmsg_sqlite "$INSTALL_DB" "SELECT op_gen FROM daemon_intent;" 2>/dev/null || true)"
    # op_gen is the intent this start itself just wrote, so it always matches.
    # What ties a ready owner to this start is that it claimed ownership after
    # the start began: a row left ready by an executor that died with the
    # machine (no clean end is recorded) is older than that (#2024).
    if [ "$state" = "ready" ] && [ "$op_gen" = "$target_op_gen" ] && { [ -z "$since" ] || [[ ! "$started_at" < "$since" ]]; }; then
      return 0
    fi
    if [ -n "$since" ] && [ "$state" != "ready" ] && [ "$(agmsg_sqlite "$INSTALL_DB" "SELECT count(*) FROM daemon_start_attempts WHERE at >= '$since' AND reason = 'intent changed since the launcher read it';" 2>/dev/null || echo 0)" != 0 ]; then
      return 2
    fi
    waited=$((waited + 1))
    sleep 0.1
  done
  return 1
}

# `start --only-if-op-gen N` is what an update uses to bring a daemon back: it
# starts only if the intent is still the "on" at op_gen N the update saw, so a
# stop/disable/start made by a person in the meantime is never undone.
# The directories holding the terminal CLIs agmsgd's channels drive, as the
# shell running this command finds them: each bundled terminal driver names
# its CLI in terminal.conf's `bin=`. A resident manager starts agmsgd with a
# minimal PATH (launchd: /usr/bin:/bin:/usr/sbin:/sbin) where herdr or tmux
# from ~/.local/bin or Homebrew is not found, and every seat in such a pane
# then goes undelivered. agmsgd appends these to its own PATH at startup
# (scripts/daemon/tool-path.mjs). Recorded on every start, so an update (which
# runs start) refreshes it; a CLI not found now keeps a directory recorded
# earlier as long as that directory still exists. One grep for the manifests,
# then one `command -v` builtin per CLI -- no per-driver process.
_tool_path_file() { printf '%s/run/agmsgd-tool-path' "$SKILL_DIR"; }
_record_tool_path() {
  local file bins bin found dir out="" old=""
  file="$(_tool_path_file)"
  bins="$(grep -h -E '^[[:space:]]*bin[[:space:]]*=' "$SCRIPT_DIR"/drivers/terminals/*/terminal.conf 2>/dev/null | LC_ALL=C sed -E 's/^[^=]*=[[:space:]]*//; s/[[:space:]]+$//; s/^"(.*)"$/\1/' || true)"
  # The directories of sqlite3 and node as THIS run found them: a scheduler's own PATH lacks them,
  # and the next run finds them here (scripts/lib/daemon-tools.sh reads this record).
  for bin in $bins sqlite3 node; do
    case "$bin" in */*|'') continue ;; esac
    found="$(command -v "$bin" 2>/dev/null || true)"
    case "$found" in /*) ;; *) continue ;; esac
    dir="${found%/*}"
    [ -n "$dir" ] || dir=/
    case "$dir" in *:*|*[[:cntrl:]]*) continue ;; esac
    case ":$out:" in *":$dir:"*) continue ;; esac
    out="${out:+$out:}$dir"
  done
  if [ -f "$file" ] && [ -r "$file" ]; then
    IFS= read -r old < "$file" || true
    local IFS=:
    for dir in $old; do
      case "$dir" in /*) ;; *) continue ;; esac
      [ -d "$dir" ] || continue
      case ":$out:" in *":$dir:"*) continue ;; esac
      out="${out:+$out:}$dir"
    done
    unset IFS
  fi
  TOOL_PATH_RECORDED="$out"
  # A failed write never fails start (agmsgd runs either way), but it is
  # said, not swallowed: a seat in a herdr/tmux pane can stay unreachable.
  # The temp file is one mktemp just created (so it is ours and a regular
  # file); it is the only path ever removed here, and a removal that fails is
  # reported with the rest instead of ending start under errexit.
  local why="" tmp=""
  if ! mkdir -p "$SKILL_DIR/run" 2>/dev/null; then
    why="could not create $SKILL_DIR/run"
  elif [ -e "$file" ] && [ ! -f "$file" ]; then
    why="$file is not a regular file"
  elif ! tmp="$(mktemp "$SKILL_DIR/run/.agmsgd-tool-path.XXXXXX" 2>/dev/null)" || [ -z "$tmp" ]; then
    tmp=""
    why="could not create a temporary file in $SKILL_DIR/run"
  elif ! printf '%s\n' "$out" > "$tmp" 2>/dev/null; then
    why="could not write $tmp"
  elif ! mv -f "$tmp" "$file" 2>/dev/null; then
    why="could not replace $file"
  else
    tmp=""
  fi
  if [ -n "$tmp" ] && [ -f "$tmp" ]; then
    rm -f -- "$tmp" 2>/dev/null || why="$why (and $tmp could not be removed)"
  fi
  if [ -n "$why" ]; then
    echo "agmsg daemon start: the terminal CLI directories (herdr, tmux) were not recorded: $why. agmsgd started by launchd/systemd may then not find them, and seats in those panes are not reached." >&2
  fi
  return 0
}

# Run after start found agmsgd already running: agmsgd applies the record only
# when it starts, and writes what it applied to run/agmsgd-tool-path.applied.
# A record that now differs from that is not in effect until a restart; say
# so with the commands that actually apply it.
_tool_path_restart_hint() {
  local applied=""
  [ -n "${TOOL_PATH_RECORDED+x}" ] || return 0
  [ -r "$SKILL_DIR/run/agmsgd-tool-path.applied" ] && { IFS= read -r applied < "$SKILL_DIR/run/agmsgd-tool-path.applied" || true; }
  [ "$applied" = "$TOOL_PATH_RECORDED" ] && return 0
  echo "agmsg daemon start: the running agmsgd uses the terminal CLI directories it read when it started ('${applied:-none}'); the ones found now ('${TOOL_PATH_RECORDED:-none}') take effect after: agmsg daemon stop, then agmsg daemon start"
}

cmd_start() {
  local only_gen="" not_off=0
  case "${1:-}" in
    --only-if-op-gen)
      only_gen="${2:-}"
      case "$only_gen" in ''|*[!0-9]*) _usage; return 2 ;; esac ;;
    --unless-off-at-op-gen)
      # For an agmsgd that was running while its intent was not on: the update starts it again
      # unless the intent is off now, or any operation (a stop, a disable) bumped op_gen since the
      # update looked. Decided under the operation lock, like --only-if-op-gen.
      only_gen="${2:-}"; not_off=1
      case "$only_gen" in ''|*[!0-9]*) _usage; return 2 ;; esac ;;
    '') ;;
    *) _usage; return 2 ;;
  esac
  _require_install_db
  # On a Muse VM the shell's proxy environment is recorded first, before any early return, so
  # an agmsgd that already runs (or one started later by the runtime hook) can be given it.
  local muse_old_unit=0
  if _is_muse_host; then
    agmsg_daemon_env_record "$SKILL_DIR" || echo "agmsg daemon start: could not record the proxy environment in $SKILL_DIR/run/agmsgd-env" >&2
    ! _muse_old_unit_registered || muse_old_unit=1
  fi
  local running_node observed=""
  running_node="$(_resolve_node 2>/dev/null || true)"
  if [ -n "$running_node" ]; then
    observed="$("$running_node" --disable-warning=ExperimentalWarning "$SCRIPT_DIR/daemon/heartbeat.mjs" "$SKILL_DIR" --start)" || observed=""
  fi
  case "$observed" in
    running:*)
      echo "agmsg daemon start: already running (${observed#running:}); nothing was changed"
      [ "$muse_old_unit" = 0 ] || _muse_old_unit_note >&2
      _path_hint status
      return 0 ;;
  esac
  if [ "$muse_old_unit" = 1 ]; then
    # Not started and not touched: the registered unit is not ours to restart without the proxy.
    _muse_old_unit_note >&2
    echo "agmsg daemon start: agmsgd was not started" >&2
    return 1
  fi
  _ensure_install_db_schema
  # Record tool paths only when actually starting. A live no-op above must
  # not change the configuration a future daemon would read.
  [ "$(_os)" = windows ] || _record_tool_path

  # A install that was never enabled (enable refuses without a service
  # manager) has no Node recorded, and the launcher cannot start without
  # one. Find it here the way enable does, and stop before touching the
  # intent when there is none.
  local recorded_node found_node found_version record_node_sql=""
  recorded_node="$(agmsg_sqlite "$INSTALL_DB" "SELECT node_path FROM meta;" 2>/dev/null || true)"
  if ! _node_usable "$recorded_node"; then
    found_node="$(_resolve_node)" || {
      echo "agmsg daemon start: no usable Node found (need >= 22.13.0 with node:sqlite), so agmsgd cannot start. Nothing was changed. Install Node from https://nodejs.org/en/download, then run agmsg daemon start." >&2
      _path_hint start >&2
      # A real daemon_start_attempts row, same as every other refusal here
      # -- this one was simply missing before. "no usable Node" keys
      # daemon-state.sh's existing *Node*/*node* recovery text.
      agmsg_sqlite "$INSTALL_DB" "INSERT INTO daemon_start_attempts VALUES (strftime('%Y-%m-%dT%H:%M:%fZ','now'), 'no usable Node found', $$);" 2>/dev/null || true
      return 1
    }
    found_version="$("$found_node" -e 'console.log(process.versions.node)')"
    record_node_sql="UPDATE meta SET node_path = '$(printf '%s' "$found_node" | LC_ALL=C sed "s/'/''/g")', node_version = '$found_version';"
  fi

  # An install enabled by an earlier version (or updated before Codex was on
  # PATH) can hold an empty meta.codex_path, which blocks every Codex seat:
  # fill it from the current PATH, never overwriting a path already there.
  local codex_fill="" codex_path
  codex_path="$(_resolve_codex 2>/dev/null || true)"
  if [ -n "$codex_path" ]; then
    codex_fill="UPDATE meta SET codex_path = '$(printf '%s' "$codex_path" | LC_ALL=C sed "s/'/''/g")' WHERE COALESCE(codex_path, '') = '';"
  fi
  local new_op_gen
  local start_where=""
  if [ -n "$only_gen" ]; then
    if [ "$not_off" -eq 1 ]; then start_where=" WHERE COALESCE(desired, '') <> 'off' AND op_gen = $only_gen"
    else start_where=" WHERE desired = 'on' AND op_gen = $only_gen"; fi
  fi
  # A guarded start writes its own token as set_by: when several guarded starts of the same op_gen
  # race, only the one whose UPDATE applied finds its token afterwards (the others find the same
  # "on" at op_gen+1, written by somebody else's start).
  local set_by="start"
  [ -z "$only_gen" ] || set_by="start:$$.$RANDOM"
  _with_op_lock "$record_node_sql $codex_fill UPDATE daemon_intent SET desired = 'on', op_gen = op_gen + 1, set_by = '$set_by', set_at = strftime('%Y-%m-%dT%H:%M:%fZ','now')$start_where;"
  new_op_gen="$(agmsg_sqlite "$INSTALL_DB" "SELECT op_gen FROM daemon_intent;")"
  # The guarded UPDATE applied only if it left "on" at op_gen+1 written by start.
  if [ -n "$only_gen" ] && [ "$(agmsg_sqlite "$INSTALL_DB" "SELECT desired || '|' || op_gen || '|' || set_by FROM daemon_intent;")" != "on|$((only_gen + 1))|$set_by" ]; then
    echo "agmsg daemon start: agmsgd was turned off or changed while waiting; left as it is now"
    return 0
  fi
  local attempt=1 ready_rc=0 since
  while :; do
    since="$(date -u +%Y-%m-%dT%H:%M:%S.000Z)"
    if _service_registered; then
      if ! _start_registered_service; then
        echo "agmsg daemon start: the registered service manager could not start agmsgd" >&2
        return 1
      fi
    else
      # On a Muse VM the shell has the egress proxy and CA variables and the runtime
      # hook that restarts agmsgd does not: remember the shell's, hand them on.
      if _is_muse_host; then
        agmsg_daemon_env_load "$SKILL_DIR"
        # Which proxy/CA variables this start hands agmsgd (names only), so `daemon status`
        # can say what the running one was started with.
        { printf '%s\n' "$(agmsg_daemon_env_names)" > "$SKILL_DIR/run/agmsgd-started-env"; } 2>/dev/null || true
      fi
      _start_unregistered_launcher
    fi
    ready_rc=0
    _wait_for_ready "$new_op_gen" "$since" || ready_rc=$?
    # Ready in the record is not yet running: the executor must be alive and
    # answer, the same check the "already running" answer above uses.
    if [ "$ready_rc" = 0 ] && [ -n "$running_node" ] && ! "$running_node" "$SCRIPT_DIR/daemon/status.mjs" "$SKILL_DIR" >/dev/null 2>&1; then
      ready_rc=1
    fi
    # A launcher that read the intent just before this run bumped it declined;
    # the intent is final now, so one more start settles it.
    if [ "$ready_rc" = 2 ] && [ "$attempt" = 1 ]; then
      attempt=2
      sleep 1
      continue
    fi
    break
  done
  if [ "$ready_rc" = 0 ]; then
    echo "agmsg daemon start: running"
    _agmsg_down_notice_clear_if_present agmsgd
    agmsg_daemon_seat_report start
    _path_hint status
  else
    echo "agmsg daemon start: did not become ready in time -- check 'agmsg daemon status'" >&2
    if [ "$(_os)" = windows ] && _service_registered; then
      echo "agmsg daemon start: the scheduled task $(_schtasks_name) was created and started, but agmsgd never reported ready. Task Scheduler's own record of the run follows; 'agmsg daemon disable' removes the task." >&2
      _schtasks /Query /TN "$(_schtasks_name)" /V /FO LIST 2>&1 | grep -E 'Status|Last Run Time|Last Result|Task To Run' >&2 || true
      _windows_no_logon_note >&2
    fi
    agmsg_daemon_warn_if_stopped always
    _path_hint status >&2
    return 1
  fi
}

# Best-effort courtesy nudge over the control socket -- NOT what confirms
# a stop; the caller's own polling of daemon_owner.state does that. A hard
# 5s ceiling: relying on the socket's own close/error events alone left
# this able to hang the whole command indefinitely if the daemon never
# answers (observed while testing: a daemon that had already started
# stepping aside for an unrelated reason at the same moment left this
# connection open with neither event firing).
_request_stop_over_socket() {
  local socket="$1"
  [ -n "$socket" ] || return 0
  local stop_node
  stop_node="$(_resolve_node 2>/dev/null || true)"
  [ -n "$stop_node" ] || return 0
  "$stop_node" -e '
    const net = require("node:net");
    const s = net.createConnection(process.argv[1]);
    const done = () => { try { s.destroy(); } catch {} process.exit(0); };
    setTimeout(done, 5000);
    s.on("connect", () => {
      s.write(JSON.stringify({type:"hello",protocol:1,role:"control"}) + "\n");
      s.write(JSON.stringify({type:"stop"}) + "\n");
    });
    s.on("close", done);
    s.on("error", done);
  ' "$socket" 2>/dev/null || true
}

# The sync engines agmsgd started that may still run after it stopped (it could not end them):
# agmsgd records each as state "stopping" with a reason that names the pid and how to end it.
# Prints one line per team; nothing when there is none. File reads only.
_engines_left_running() {
  local dir f body team reason
  dir="${AGMSG_SYNC_CONNECTION_DIR:-$SKILL_DIR}/run/sync-supervisor"
  for f in "$dir"/*.json; do
    [ -f "$f" ] || continue
    body="$(<"$f")" || continue
    case "$body" in *'"state":"stopping"'*'"reason":"agmsgd stopped, but '*) ;; *) continue ;; esac
    team="${f##*/}"; team="${team%.json}"
    reason="${body#*\"reason\":\"}"; reason="${reason%%\"*}"
    printf '  ! %s: %s\n' "$team" "$reason"
  done
}

# "stopped", or, when a sync engine agmsgd started may still run, a line saying so and naming each.
_say_stopped() {   # <command name>
  local left
  left="$(_engines_left_running)"
  if [ -z "$left" ]; then echo "agmsg daemon $1: stopped"; return 0; fi
  echo "agmsg daemon $1: agmsgd stopped, but a sync engine it started may still be running:"
  printf '%s\n' "$left"
}

cmd_stop() {
  _ensure_install_db_schema
  # Stop takes no operation lock.
  local desired
  desired="$(agmsg_sqlite "$INSTALL_DB" "SELECT desired FROM daemon_intent;" 2>/dev/null || true)"
  if [ "$desired" != "on" ]; then
    rm -f -- "$SKILL_DIR/run/agmsgd-heartbeat.json" || echo "agmsg daemon stop: could not remove the heartbeat file" >&2
    echo "agmsg daemon stop: already stopped"
    return 0
  fi
  agmsg_sqlite "$INSTALL_DB" "UPDATE daemon_intent SET desired = 'off', op_gen = op_gen + 1, set_by = 'stop', set_at = strftime('%Y-%m-%dT%H:%M:%fZ','now');"
  rm -f -- "$SKILL_DIR/run/agmsgd-heartbeat.json" || echo "agmsg daemon stop: could not remove the heartbeat file" >&2
  local socket
  socket="$(agmsg_sqlite "$INSTALL_DB" "SELECT socket FROM daemon_owner WHERE state = 'ready';" 2>/dev/null || true)"
  _request_stop_over_socket "$socket"
  local waited=0
  while [ "$waited" -lt 100 ]; do
    local state
    state="$(agmsg_sqlite "$INSTALL_DB" "SELECT state FROM daemon_owner;" 2>/dev/null || true)"
    [ "$state" = "none" ] && { _say_stopped stop; return 0; }
    waited=$((waited + 1))
    sleep 0.1
  done
  echo "agmsg daemon stop: requested, but it has not confirmed stopping yet -- check 'agmsg daemon status'" >&2
  return 1
}

cmd_status() {
  _require_install_db
  local json=false AGMSG_DAEMON_ALL=0 option
  for option in "$@"; do
    case "$option" in
      --json) json=true ;;
      --all) AGMSG_DAEMON_ALL=1 ;;
      *) _usage; return 2 ;;
    esac
  done
  if [ "$(_os)" = linux ]; then _linux_recover_if_failed || true; fi
  if [ "$json" != true ] && [ "$(_os)" = linux ] && _systemd_system_unit_registered; then
    echo "agmsgd service: system unit $(basename "$(_systemd_system_unit_path)") (runs as $(sed -n 's/^User=//p' "$(_systemd_system_unit_path)" 2>/dev/null | head -n 1)); 'agmsg daemon disable' removes it"
  fi
  # Show agmsgd's own down_notice record (if any) in the TEXT output only --
  # the JSON contract (status.mjs's object, or the K14 fallback's
  # json_object(...) below) is unchanged (review round 2). The record
  # outlives any single call site that set it (install.sh's own failed
  # restart attempt, this function's own _linux_recover_if_failed above),
  # so this is the one place "agmsg daemon status" always surfaces it.
  if [ "$json" != true ]; then
    down_notice_list 2>/dev/null | awk -F'\t' '$1 == "agmsgd"' | _down_notice_text
  fi
  if [ "$json" != true ] && _muse_old_unit_registered; then _muse_old_unit_note; fi
  if [ "$json" != true ] && _is_muse_host && [ -f "$SKILL_DIR/run/agmsgd-started-env" ]; then
    local started_env=""
    IFS= read -r started_env < "$SKILL_DIR/run/agmsgd-started-env" || true
    if [ -n "$started_env" ]; then
      echo "agmsgd was last started with these proxy/CA variables (names only): $started_env"
    else
      echo "agmsgd was last started with no proxy/CA variables; no proxy variables were handed on (run agmsg daemon start from a shell that has them, then agmsg daemon stop and start)"
    fi
  fi
  local owner_tables
  # Only a database that answers and has no daemon_owner table is "not in use
  # yet"; a query that fails (corrupt, locked) falls through to the normal
  # read below and is reported as unknown.
  if owner_tables="$(agmsg_sqlite "$INSTALL_DB" "SELECT count(*) FROM sqlite_master WHERE type='table' AND name='daemon_owner';" 2>/dev/null)" && [ "$owner_tables" = 0 ] && [ "$json" != true ]; then
    echo "agmsg daemon status: agmsgd is not in use yet (turn it on with 'agmsg daemon enable')"
    return 0
  fi
  local node_path
  node_path="$(_resolve_node 2>/dev/null || true)"
  if [ -n "$node_path" ]; then
    local status_rc=0
    if [ "$json" = true ]; then
      "$node_path" --disable-warning=ExperimentalWarning "$SCRIPT_DIR/daemon/status.mjs" "$SKILL_DIR" --json || status_rc=$?
    else
      if [ "$AGMSG_DAEMON_ALL" = 1 ]; then
        "$node_path" --disable-warning=ExperimentalWarning "$SCRIPT_DIR/daemon/status.mjs" "$SKILL_DIR" --all || status_rc=$?
      else
        "$node_path" --disable-warning=ExperimentalWarning "$SCRIPT_DIR/daemon/status.mjs" "$SKILL_DIR" || status_rc=$?
      fi
      if [ "$status_rc" != 0 ] && [ "$(_os)" = windows ] && _service_registered; then
        _windows_no_logon_note
      fi
      agmsg_daemon_seat_report status
    fi
    return "$status_rc"
  fi
  agmsg_daemon_read_state
  local health_rc=0
  if [ "${AGMSGD_DESIRED:-unknown}" = on ] && [ "${AGMSGD_HEALTH:-unknown}" != ready ]; then
    [ "$json" = true ] || agmsg_daemon_recovery_text
    health_rc=1
  elif [ "${AGMSGD_HEALTH:-unknown}" = unknown ]; then
    [ "$json" = true ] || echo 'agmsg daemon status: install record could not be read; health is unknown'
    health_rc=1
  fi
  if [ "$json" = true ]; then
    agmsg_sqlite "$INSTALL_DB" "SELECT json_object('state',state,'intent',(SELECT desired FROM daemon_intent),'health','${AGMSGD_HEALTH:-unknown}','detail','no usable Node') FROM daemon_owner;"
    return "$health_rc"
  fi
  # K14 fallback: no usable Node at all -- a minimal, honest read straight
  # from install.db rather than the fuller status.mjs decision text.
  local state desired
  state="$(agmsg_sqlite "$INSTALL_DB" "SELECT state FROM daemon_owner;" 2>/dev/null || echo "unknown")"
  desired="$(agmsg_sqlite "$INSTALL_DB" "SELECT desired FROM daemon_intent;" 2>/dev/null || echo "unknown")"
  echo "agmsg daemon status: state=$state intent=$desired (no usable Node -- a fuller check needs 'agmsg daemon enable')"
  agmsg_daemon_seat_report status
  _path_hint enable
  return "$health_rc"
}

# Is any Codex seat registered? Only then does a missing Codex executable
# matter. An unreadable inventory counts as yes, so the warning is not lost.
_has_codex_seat() {
  local cfg cfg_sql n
  for cfg in "$SKILL_DIR/teams/"*/config.json; do
    [ -f "$cfg" ] || continue
    cfg_sql="$(agmsg_sql_readfile_path "$cfg")"
    n="$(sqlite3 :memory: "SELECT count(*) FROM json_each(CAST(readfile('$cfg_sql') AS TEXT),'\$.agents') a, json_each(a.value,'\$.registrations') r WHERE json_extract(r.value,'\$.type')='codex';" 2>/dev/null)" || return 0
    [ "${n%$'\r'}" = 0 ] || return 0
  done
  return 1
}

# Keeps ~/.agents/bin/codex in step with who delivers Codex notices (see
# codex-shim-install.sh sync): not needed while agmsgd delivers, put back when
# it stops. Reports what it did; a failure is shown and never fails the command.
_codex_shim_sync() {
  local installer="$SCRIPT_DIR/drivers/types/codex/codex-shim-install.sh" out
  [ -f "$installer" ] || return 0
  if out="$(bash "$installer" sync 2>&1)"; then
    case "$out" in removed:*|installed:*) printf 'agmsg daemon: %s\n' "$out" ;; esac
  else
    printf 'agmsg daemon: could not update the Codex shim: %s\n' "$out" >&2
  fi
  return 0
}

# The statements `enable` runs under the operation lock to record Node and turn agmsgd on.
_enable_record_sql() {
  local node_path="$1" node_version codex_path
  node_version="$("$node_path" -e 'console.log(process.versions.node)')"
  codex_path="$(_resolve_codex 2>/dev/null || true)"
  printf "UPDATE meta SET node_path = '%s', node_version = '%s', codex_path = '%s'; UPDATE daemon_intent SET desired = 'on';" \
    "$(printf '%s' "$node_path" | LC_ALL=C sed "s/'/''/g")" "$node_version" "$(printf '%s' "$codex_path" | LC_ALL=C sed "s/'/''/g")"
}

# --system: everything that can be refused is refused before anything is changed.
_enable_system_precheck() {
  local node_path staged unit_path
  if [ "$(_os)" != linux ]; then
    echo "agmsg daemon enable --system: system units are for Linux with systemd; nothing was changed." >&2
    return 1
  fi
  if [ -f "$(_systemd_unit_path)" ]; then
    echo "agmsg daemon enable --system: agmsgd is registered as a systemd user unit; registering a system unit as well would run it twice. Nothing was changed. Use 'agmsg daemon disable' first." >&2
    return 1
  fi
  if ! _systemd_system_usable; then
    echo "agmsg daemon enable --system: there is no systemd system manager to talk to here (systemctl show-environment does not work); nothing was changed." >&2
    return 1
  fi
  node_path="$(_resolve_node fresh-first)" || {
    echo "agmsg daemon enable --system: no usable Node found (need >= 22.13.0 with node:sqlite). Nothing was changed." >&2
    return 1
  }
  unit_path="$(_systemd_system_unit_path)"
  if ! _system_unit_can_write; then
    staged="$SKILL_DIR/run/$(basename "$unit_path")"
    mkdir -p "$SKILL_DIR/run"
    _system_unit_text "$node_path" > "$staged" || { rm -f "$staged"; return 1; }
    # An administrator already installed exactly this unit and enabled it: nothing is
    # written, and the rest of enable (Node, intent, start) goes ahead as this user.
    if [ -f "$unit_path" ] && cmp -s "$staged" "$unit_path" && "$AGMSGD_SYSTEMCTL" is-enabled "$(basename "$unit_path")" >/dev/null 2>&1; then
      rm -f "$staged"
      return 0
    fi
    # What needs no administrator is done now: Node is recorded and agmsgd is turned on for
    # this install, so the unit an administrator installs starts working at once.
    if _with_op_lock "$(_enable_record_sql "$node_path")" :; then
      echo "agmsg daemon enable --system: this user cannot write system units in $AGMSGD_SYSTEM_UNIT_DIR, so the unit is NOT registered yet. Done for this install: Node recorded and agmsgd turned on. The unit it would use is written to $staged." >&2
    else
      echo "agmsg daemon enable --system: this user cannot write system units in $AGMSGD_SYSTEM_UNIT_DIR, so nothing was registered, and the install could not be updated either. The unit it would use is written to $staged." >&2
    fi
    _system_unit_admin_enable_commands "$staged"
    return 1
  fi
}

# How agmsgd is kept alive on this host, chosen without asking. Prints system, user or
# scheduler:
#   - Linux with a reachable systemd and root or passwordless sudo -> a system unit (it
#     survives logout and reboot with no linger setting);
#   - an already registered unit of either kind is kept as it is;
#   - systemd --user, launchd or the Windows task scheduler where they exist -> the
#     registration those already had (user);
#   - anywhere else -> scheduler: nothing can be registered, so the one line to put in the
#     host's scheduler is printed.
# --system and --user on the command line force the first two; they are overrides, not the
# documented path.
_enable_auto_mode() {
  # A Muse VM never gets a system unit: /etc is wiped by a recycle, which left agmsgd
  # down with nothing to start it. Its own life support starts it from $HOME.
  if _is_muse_host; then echo muse; return 0; fi
  case "$(_os)" in
    linux)
      if [ -f "$(_systemd_unit_path)" ]; then echo user; return 0; fi
      if _systemd_system_unit_registered; then echo system; return 0; fi
      if _systemd_system_usable && _system_unit_can_write; then echo system; return 0; fi
      if _systemd_user_usable; then echo user; return 0; fi
      echo scheduler ;;
    darwin|windows) echo user ;;
    *) echo scheduler ;;
  esac
}

# The one crontab line that keeps agmsgd up. The PATH value and the script path are shell-quoted
# (a tool or install directory may hold a space), and a % is escaped because cron turns an
# unescaped % into a newline. The line is what the user pastes, so it has to run as printed.
_scheduler_cron_line() {   # <node_path>
  local line
  line="*/5 * * * * PATH=$(agmsg_shq "$(_systemd_unit_path_dirs "$1")") $(agmsg_shq "$SKILL_DIR/scripts/agmsg") daemon start"
  printf '%s' "${line//%/\\%}"
}

# A host with no service manager agmsg can register with: agmsgd is turned on and started now,
# and the one line that keeps it alive from the host's scheduler is printed. A host with no
# scheduler either is restarted by the next session start (the self-heal), and says so.
_enable_scheduler() {
  local node_path
  node_path="$(_resolve_node fresh-first)" || {
    echo "agmsg daemon enable: no usable Node found (need >= 22.13.0 with node:sqlite). Install one and try again." >&2
    echo 'Install Node from https://nodejs.org/en/download, then run agmsg daemon enable.' >&2
    _path_hint enable >&2
    return 1
  }
  _with_op_lock "$(_enable_record_sql "$node_path")" : || return 1
  _codex_shim_sync
  cmd_start || return 1
  if command -v "$AGMSGD_CRONTAB" >/dev/null 2>&1; then
    echo "agmsg daemon enable: this host has no service manager agmsg can register with, so agmsgd is running now but nothing restarts it after a reboot or a crash. Add this one line to your crontab (crontab -e):"
    echo "  $(_scheduler_cron_line "$node_path")"
  else
    echo "agmsg daemon enable: this host has no service manager or scheduler agmsg can use. agmsgd is running now, and the next session start in this install starts it again by itself if it has stopped; nothing else to set up."
  fi
}

# A Muse VM: agmsgd runs as this user, from $HOME, started now; the runtime hook's life
# support (muse-hook.sh) starts it again whenever it is down. No unit is written anywhere.
_enable_muse() {
  local node_path
  node_path="$(_resolve_node fresh-first)" || {
    echo "agmsg daemon enable: no usable Node found (need >= 22.13.0 with node:sqlite). Install one and try again." >&2
    _path_hint enable >&2
    return 1
  }
  _with_op_lock "$(_enable_record_sql "$node_path")" : || return 1
  echo "agmsg daemon enable: this is a Muse VM, so agmsgd runs as this user from $HOME and no system unit is written (/etc does not survive a recycle). The runtime hook starts it again whenever it is down: bash $(printf '%q' "$SCRIPT_DIR/muse-hook.sh") install"
  cmd_start
}

cmd_enable() {
  local AGMSGD_ENABLE_SYSTEM=0 option forced="" mode
  for option in "$@"; do
    case "$option" in
      --system) AGMSGD_ENABLE_SYSTEM=1; forced=system ;;
      --user) forced=user ;;
      *) _usage; return 2 ;;
    esac
  done
  _ensure_install_db_schema
  if _is_muse_host; then
    if _muse_old_unit_registered; then
      agmsg_daemon_env_record "$SKILL_DIR" || true
      _muse_old_unit_note >&2
      echo "agmsg daemon enable: nothing was changed" >&2
      return 1
    fi
    if [ "$forced" = system ]; then
      echo "agmsg daemon enable --system: this is a Muse VM; a system unit lives in /etc, which a recycle wipes, so nothing restarts agmsgd afterwards. Nothing was changed. Run: agmsg daemon enable" >&2
      return 1
    fi
    if [ -z "$forced" ]; then _enable_muse; return $?; fi
  fi
  if [ -z "$forced" ]; then
    mode="$(_enable_auto_mode)"
    case "$mode" in
      system) AGMSGD_ENABLE_SYSTEM=1 ;;
      scheduler) _enable_scheduler; return $? ;;
    esac
  fi
  if [ "$AGMSGD_ENABLE_SYSTEM" = 1 ]; then
    _enable_system_precheck || return 1
  elif [ "$(_os)" = linux ] && _systemd_system_unit_registered; then
    echo "agmsg daemon enable: agmsgd is registered as a system unit ($(basename "$(_systemd_system_unit_path)")); registering a user unit as well would run it twice. Nothing was changed. Use 'agmsg daemon disable' first, or 'agmsg daemon enable --system' to keep the system unit." >&2
    return 1
  elif [ "$(_os)" = linux ] && ! _systemd_user_usable; then
    echo "agmsg daemon enable: systemd user services are not available here (systemctl --user does not work), so agmsgd cannot be registered to start on its own. Nothing was changed. 'agmsg daemon start' runs it for this session only." >&2
    echo "  On a host without systemd --user, 'agmsg daemon enable --system' registers a system unit that runs as this user (it needs permission to write system units, or it prints the commands an administrator would run)." >&2
    _path_hint start >&2
    return 1
  fi
  local node_path
  node_path="$(_resolve_node fresh-first)" || {
    echo "agmsg daemon enable: no usable Node found (need >= 22.13.0 with node:sqlite). Install one and try again." >&2
    echo 'Install Node from https://nodejs.org/en/download, then run agmsg daemon enable.' >&2
    _path_hint enable >&2
    return 1
  }
  local node_version
  node_version="$("$node_path" -e 'console.log(process.versions.node)')"
  local codex_path
  codex_path="$(_resolve_codex 2>/dev/null || true)"
  if [ -z "$codex_path" ] && _has_codex_seat; then
    echo 'agmsg daemon enable: no usable Codex executable found; Codex seats stay blocked until enabled again with Codex available.' >&2
  fi
  # Whether a unit was already registered decides what a failure may undo: a
  # unit that was there before this run (and may be running agmsgd) is left
  # alone; only one this run created is removed.
  local was_registered=0
  ! _service_registered || was_registered=1
  _with_op_lock "
    UPDATE meta SET node_path = '$(printf '%s' "$node_path" | LC_ALL=C sed "s/'/''/g")', node_version = '$node_version', codex_path = '$(printf '%s' "$codex_path" | LC_ALL=C sed "s/'/''/g")';
    UPDATE daemon_intent SET desired = 'on';
  " _register "$node_path" || {
    if [ "$OP_LOCK_NOT_ACQUIRED" = 1 ]; then
      # Nothing ran, so there is nothing to clean up -- and unregistering now
      # would stop the daemon that is running.
      return 1
    fi
    if [ "$was_registered" = 1 ]; then
      echo "agmsg daemon enable: could not update the registered service; the previous registration was left in place" >&2
    elif ! _with_op_lock "" _unregister; then
      echo "agmsg daemon enable: could not clean up the partially registered service" >&2
    fi
    return 1
  }
  _codex_shim_sync
  cmd_start
}

# Reads daemon_owner.state, waiting up to ~10s for it to become "none".
_wait_owner_none() {
  local waited=0 state
  while [ "$waited" -lt 100 ]; do
    state="$(agmsg_sqlite "$INSTALL_DB" "SELECT state FROM daemon_owner;" 2>/dev/null || true)"
    [ "$state" = "none" ] && break
    waited=$((waited + 1))
    sleep 0.1
  done
  printf '%s' "$state"
}

# Runs on the connection _with_op_lock holds (fds 8/9): one value from install.db.
_lock_query() {
  local row marker
  printf '%s\n.print Q_END\n' "$1" >&8
  IFS= read -r -t 10 row <&9 || return 1
  IFS= read -r -t 10 marker <&9 || return 1
  [ "${marker%$'\r'}" = Q_END ] || return 1
  printf '%s' "${row%$'\r'}"
}

# Turns the intent off and records what it was and which op_gen this disable
# owns, so the later steps touch only their own change.
_disable_commit_intent() {
  DISABLE_PREV_INTENT="$(_lock_query "SELECT desired FROM installdb.daemon_intent;")" || return 1
  printf '%s\n' "UPDATE installdb.daemon_intent SET desired = 'off', op_gen = op_gen + 1, set_by = 'disable', set_at = strftime('%Y-%m-%dT%H:%M:%fZ','now');" >&8
  DISABLE_GEN="$(_lock_query "SELECT op_gen FROM installdb.daemon_intent;")" || return 1
}

# Unregisters only while the intent is still the one this disable wrote; a
# later enable/start owns the service now and is left alone.
_disable_unregister_if_current() {
  local now
  now="$(_lock_query "SELECT desired || '|' || op_gen FROM installdb.daemon_intent;")" || return 1
  if [ "$now" != "off|$DISABLE_GEN" ]; then
    DISABLE_SUPERSEDED=1
    return 0
  fi
  _unregister
}

# After a failed unregister: put the intent back as it was, but only if it is
# still the one this disable wrote.
_disable_restore_intent() {
  local now
  now="$(_lock_query "SELECT desired || '|' || op_gen FROM installdb.daemon_intent;")" || return 1
  [ "$now" = "off|$DISABLE_GEN" ] || return 0
  printf '%s\n' "UPDATE installdb.daemon_intent SET desired = '$DISABLE_PREV_INTENT', op_gen = op_gen + 1, set_by = 'disable', set_at = strftime('%Y-%m-%dT%H:%M:%fZ','now');" >&8
}

# A registered system unit this user cannot remove is refused BEFORE agmsgd is touched:
# disable stops the daemon and turns the intent off first, so a refusal found afterwards
# would already have changed things.
_disable_system_precheck() {
  [ "$(_os)" = linux ] && _systemd_system_unit_registered || return 0
  _system_unit_can_write && return 0
  local unit_path unit_name
  unit_path="$(_systemd_system_unit_path)"; unit_name="$(basename "$unit_path")"
  echo "agmsg daemon disable: agmsgd is registered as the system unit $unit_name and this user cannot remove it, so nothing was changed (agmsgd was not stopped and stays on)." >&2
  echo "  1. An administrator removes it:" >&2
  echo "       sudo systemctl disable --now '$unit_name' && sudo rm '$unit_path' && sudo systemctl daemon-reload" >&2
  echo "  2. Then, as this user, run 'agmsg daemon disable' again to turn agmsgd off for this install." >&2
  return 1
}

cmd_disable() {
  _disable_system_precheck || return 1
  _ensure_install_db_schema
  # The daemon writes stopping -> none into install.db on its way out, so it
  # must stop while no operation holds that database: commit the intent and
  # release the lock first, let the daemon finish, and only then unregister
  # the service under the lock. Stopping the service from inside the lock
  # made the dying daemon fail with "database is locked" and left the record
  # at ready.
  local DISABLE_PREV_INTENT="" DISABLE_GEN="" DISABLE_SUPERSEDED=0
  _with_op_lock "" _disable_commit_intent || return 1
  local socket state
  socket="$(agmsg_sqlite "$INSTALL_DB" "SELECT socket FROM daemon_owner WHERE state = 'ready';" 2>/dev/null || true)"
  _request_stop_over_socket "$socket"
  state="$(_wait_owner_none)"
  [ "$state" != "none" ] || _engines_left_running
  if ! _with_op_lock "" _disable_unregister_if_current; then
    _with_op_lock "" _disable_restore_intent || true
    return 1
  fi
  if [ "$DISABLE_SUPERSEDED" = 1 ]; then
    echo "agmsg daemon disable: the service was changed by another command while disable was waiting; it was left as that command set it -- check 'agmsg daemon status'" >&2
    return 1
  fi
  if [ "$state" != "none" ]; then
    state="$(_wait_owner_none)"
  fi
  if [ "$state" != "none" ]; then
    # A record written by an older version cannot be checked against this
    # boot. Disable is the deliberate way out of it: the daemon was asked to
    # stop above, so drop the unverifiable record instead of leaving it to
    # block every later start.
    local AGMSGD_DESIRED AGMSGD_HEALTH AGMSGD_REASON seen_gen seen_pid seen_boot seen_triple
    # Captured first, split after (same reason as _install_generation above,
    # #1668 review): IFS='|' on this line would otherwise still be in effect
    # inside agmsg_sqlite()'s own process-substitution subshell and break its
    # `-escape off` argv splitting.
    seen_triple="$(agmsg_sqlite "$INSTALL_DB" "SELECT gen, COALESCE(executor_pid,0), COALESCE(executor_boot_id,'') FROM daemon_owner;" 2>/dev/null || true)"
    IFS='|' read -r seen_gen seen_pid seen_boot <<<"$seen_triple"
    agmsg_daemon_read_state
    # Only the exact record that was just judged unverifiable may be dropped:
    # a daemon started since then has a different gen, and is left alone.
    case "$seen_gen|$seen_pid|$seen_boot" in
      *[!0-9\|]*|''|'||'*) ;;
      *)
        if [ "${AGMSGD_HEALTH:-}" = unverifiable ]; then
          _with_op_lock "UPDATE daemon_owner SET state = 'none', socket = NULL, last_end_reason = 'record from an older version discarded by disable', last_end_at = strftime('%Y-%m-%dT%H:%M:%fZ','now') WHERE gen = $seen_gen AND executor_pid = $seen_pid AND executor_boot_id = '$seen_boot' AND state = 'ready';"
          state="$(agmsg_sqlite "$INSTALL_DB" "SELECT state FROM daemon_owner;" 2>/dev/null || true)"
        fi ;;
    esac
  fi
  if [ "$state" != "none" ]; then
    echo "agmsg daemon disable: service was unregistered but agmsgd has not confirmed stopping -- check 'agmsg daemon status'" >&2
    return 1
  fi
  _codex_shim_sync
  echo 'agmsg daemon disable: agmsgd turned off. Existing bridges continue to deliver notices; new Codex launches get a bridge.'
  echo 'Codex sessions without a bridge must be restarted. Until then they receive no new notices; unread messages are preserved. Restart with codex resume, then enter $agmsg actas <name> in that Codex session.'
  echo 'Notices already accepted by the Codex queue are not cancelled and may appear once more.'
  agmsg_daemon_seat_report disable
  _path_hint disable
}

# `agmsg daemon offer <type>` -- read-only. One line saying whether the delivery
# choice screen should offer agmsgd for this agent type:
#   agmsgd=on                       turned on and running; do not ask again
#   agmsgd=not-running reason=...   turned on, but not confirmed running
#   agmsgd=available                enable would go ahead
#   agmsgd=unavailable reason=...   enable would refuse (or does not apply)
# It changes nothing, and never enables anything.
cmd_offer() {
  local type="${1:-}" desired node_path found
  # agmsgd delivers to a type one of two ways: a native channel written
  # specifically for it (claude-code, codex, grok-build -- the grok-queue
  # channel, #1973/#1979), or terminal-poke, which reaches any OTHER type
  # whose own type.conf has not turned poke delivery off and names a
  # verified input_prompt_marker (the same two checks the terminal-poke
  # channel itself applies when building its own roster -- see
  # terminal-poke-store.mjs's NATIVE_CHANNEL_TYPES and
  # terminal-poke-types.mjs's pokeDeliveryEnabled/hasVerifiedInputBox).
  # Offering unavailable to every non-claude-code/codex type regardless
  # (the previous behavior here) meant grok-build and antigravity -- both
  # of which agmsgd already has a working delivery path for -- showed
  # "agmsgd does not deliver to <type> sessions" even though
  # delivery-cli.sh's own agmsgd branch is reachable and correct for them;
  # this offer gate was the one place still out of step with it.
  case "$type" in
    claude-code|codex|grok-build) ;;
    *)
      node_path="$(_resolve_node)" || {
        echo "agmsgd=unavailable reason=agmsgd needs Node 22.13 or newer with node:sqlite, and none was found"
        return 0
      }
      # review on #1989: a hand-built 'file://'+native-path URL breaks for
      # any install path containing a character '#' (or other URL-special
      # bytes) must-encode-in-a-URL, and never converts a Windows native
      # path at all (the codex/Windows branch below handles that with its
      # own pwd -W -- this one did not). Both failures used to surface as
      # the GENERIC "agmsgd does not deliver to <type> sessions", silently
      # regressing an already-supported type's offer to unavailable with a
      # misleading reason. Node receives the plain native path as an
      # argument and converts it itself via pathToFileURL, which handles
      # the encoding; any import/check failure is reported by its own
      # message, not folded into the "unsupported type" case.
      #
      # pathToFileURL on win32 only does the right thing with an actual
      # Windows path (C:\... or the C:/... mixed form) -- SCRIPT_DIR and
      # SKILL_DIR under Git Bash are MSYS paths (/c/Users/...), which
      # win32 Node's own path rules read as drive-relative, landing on
      # something like file:///C:/c/Users/... instead (review, round 2).
      # installRoot needs the SAME conversion: typeConfGet's own
      # readFileSync(join(installRoot, ...)) runs under the same native
      # node, so an unconverted installRoot fails to read type.conf and
      # misreports every type as having no verified input box, not merely
      # the module import. Converted here, same way the codex/Windows
      # branch below already does it (prefer cygpath -w; cd+pwd -W when
      # it is absent) -- never attempted off Windows, where these paths
      # are already native.
      local mod_path="$SCRIPT_DIR/daemon/channels/terminal-poke-types.mjs" install_root="$SKILL_DIR" _native
      if [ "$(_os)" = windows ]; then
        if command -v cygpath >/dev/null 2>&1; then
          _native="$(cygpath -w "$SCRIPT_DIR/daemon/channels" 2>/dev/null)" && [ -n "$_native" ] && mod_path="$_native\\terminal-poke-types.mjs"
          _native="$(cygpath -w "$SKILL_DIR" 2>/dev/null)" && [ -n "$_native" ] && install_root="$_native"
        else
          _native="$(cd "$SCRIPT_DIR/daemon/channels" 2>/dev/null && pwd -W 2>/dev/null)" && [ -n "$_native" ] && mod_path="$_native/terminal-poke-types.mjs"
          _native="$(cd "$SKILL_DIR" 2>/dev/null && pwd -W 2>/dev/null)" && [ -n "$_native" ] && install_root="$_native"
        fi
      fi
      found="$("$node_path" --input-type=module -e '
        const { pathToFileURL } = await import("node:url");
        const [modPath, installRoot, type] = process.argv.slice(1);
        let mod;
        try {
          mod = await import(pathToFileURL(modPath).href);
        } catch (error) {
          console.log("import_failed:" + String(error?.message ?? error).replace(/[\r\n]+/g, " "));
          process.exit(0);
        }
        try {
          if (!mod.pokeDeliveryEnabled(installRoot, type)) { console.log("no_poke_delivery"); process.exit(0); }
          if (!mod.hasVerifiedInputBox(installRoot, type)) { console.log("no_input_box"); process.exit(0); }
          console.log("ok");
        } catch (error) {
          console.log("check_failed:" + String(error?.message ?? error).replace(/[\r\n]+/g, " "));
        }
      ' "$mod_path" "$install_root" "$type" 2>/dev/null | LC_ALL=C tr -d '\r')" || found=""
      case "$found" in
        ok) ;;
        no_poke_delivery) echo "agmsgd=unavailable reason=$type has turned off poke delivery (poke_delivery=no in its type.conf)"; return 0 ;;
        no_input_box) echo "agmsgd=unavailable reason=$type has no verified input box yet, so agmsgd has no way to deliver to it"; return 0 ;;
        import_failed:*|check_failed:*) echo "agmsgd=unavailable reason=${found#*:}"; return 0 ;;
        *) echo "agmsgd=unavailable reason=agmsgd does not deliver to $type sessions"; return 0 ;;
      esac
      ;;
  esac
  # No install.db at all means agmsgd was never turned on here: that is off, the same as a
  # successfully read desired != on, not a read that failed (agmsg_agent_role_ready reads it the
  # same way). Only a record that exists and cannot be read is "could not tell".
  desired=""
  if { [ -e "$INSTALL_DB" ] || [ -L "$INSTALL_DB" ]; } && ! desired="$(agmsg_sqlite_capture_ro "$INSTALL_DB" -cmd '.timeout 100' 'SELECT desired FROM daemon_intent;')"; then
    echo "agmsgd=unavailable reason=could not tell whether agmsgd is turned on: $desired"
    return 0
  fi
  if [ "$desired" = on ]; then
    # Turned on is an intent, not proof that notices are being delivered:
    # a failed start or a stopped executor leaves it on with nothing running.
    local AGMSGD_DESIRED AGMSGD_HEALTH AGMSGD_REASON
    agmsg_daemon_read_state
    if [ "${AGMSGD_HEALTH:-}" = ready ]; then
      echo "agmsgd=on"
    else
      echo "agmsgd=not-running reason=${AGMSGD_REASON:-agmsgd is turned on but is not confirmed running}"
    fi
    return 0
  fi
  if [ "$(_os)" = linux ] && ! _systemd_user_usable && ! _systemd_system_unit_registered; then
    echo "agmsgd=unavailable reason=systemd user services are not available here, so agmsgd cannot start on its own (agmsg daemon enable --system registers a system unit)"
    return 0
  fi
  node_path="$(_resolve_node)" || {
    echo "agmsgd=unavailable reason=agmsgd needs Node 22.13 or newer with node:sqlite, and none was found"
    return 0
  }
  if ! "$node_path" "$SCRIPT_DIR/daemon/channels/storage-gate.mjs" >/dev/null 2>&1; then
    echo "agmsgd=unavailable reason=agmsgd reads only the sqlite message storage, and this install uses another storage"
    return 0
  fi
  if [ "$type" = codex ] && [ "$(_os)" = windows ]; then
    found="$("$node_path" --input-type=module -e '
      const { checkWindowsCodexQueueGate } = await import(process.argv[1]);
      const gate = checkWindowsCodexQueueGate({ executable: "codex" });
      console.log(gate.state === "ok" ? "ok" : gate.reason);
    ' "file://$(cd "$SCRIPT_DIR/daemon/channels" && pwd -W 2>/dev/null || pwd)/windows-codex-queue.mjs" 2>/dev/null | LC_ALL=C tr -d '\r')" || found="windows_codex_version_unreadable"
    if [ "$found" != ok ]; then
      echo "agmsgd=unavailable reason=agmsgd needs Codex 0.157 or newer on Windows ($found)"
      return 0
    fi
  fi
  echo "agmsgd=available"
}

case "${1:-}" in
  start) shift; cmd_start "$@" ;;
  stop) cmd_stop ;;
  status) shift; cmd_status "$@" ;;
  enable) shift; cmd_enable "$@" ;;
  disable) cmd_disable ;;
  offer) shift; cmd_offer "$@" ;;
  env) shift; cmd_env "$@" ;;
  *) _usage; exit 2 ;;
esac
