#!/usr/bin/env bash
set -euo pipefail

# agmsg — Agent Messaging installer
# Installs cross-agent messaging to ~/.agents/skills/<cmd>/
#
# Usage:
#   ./install.sh                    # Interactive (asks command name only)
#   ./install.sh --cmd m            # Non-interactive
#   ./install.sh --update           # Update scripts in place
#
# Options:
#   --cmd <name>        Command & skill folder name (default: agmsg)
#                       Claude Code: /<cmd>, Codex: $<cmd>
#   --update            Update skill scripts only (preserve DB and teams)
#
# Joining a team is done separately per-project, either by:
#   - Running /<cmd> in Claude Code (auto-detects if not in a team)
#   - Running: ~/.agents/skills/<cmd>/scripts/join.sh <team> <name> <type> <project>

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
# Relocates the command/skill destinations this installer writes outside
# $SCRIPT_DIR: .agents/skills/<cmd> and its Windows/sqlite3/agy-tui helpers,
# .claude/commands, and the Copilot/OpenCode/Hermes/Grok Build/Antigravity
# skill directories (plus each one's own existence gate -- see each use
# below). Unset, this is $HOME -- byte-for-byte the prior behavior for THOSE
# destinations. scripts/ itself locates SKILL_DIR from its own path (see each
# script's own SCRIPT_DIR), never from this. CLAUDE_CONFIG_DIR is deliberately
# not consulted here: a live Claude Code seat can run with CLAUDE_CONFIG_DIR
# pointed at a different profile than the one install.sh should write its
# command file for, and this override is about relocating where install.sh
# writes, not about matching a running seat's own profile. The Codex config
# moves too while CODEX_HOME is unset (agmsg_codex_config_paths, #2059); an
# explicit CODEX_HOME still wins. This does NOT move the install's
# runtime state root (state-root.sh's agmsg_state_base, $AGMSG_HOME or
# ~/.agmsg by default) -- that is a separate override with its own existing
# env var, outside what this change touches.
INSTALL_HOME="${AGMSG_INSTALL_HOME:-$HOME}"
# How the messages below name a location under INSTALL_HOME: "~" when it is the
# default (the text these messages always had), the real path once
# AGMSG_INSTALL_HOME relocates it.
INSTALL_HOME_SHOWN="${AGMSG_INSTALL_HOME:-~}"
AGENTS_DIR="$INSTALL_HOME/.agents"
# agmsg-launcher.sh's own default (~/.local/bin, or ~/bin on native Windows)
# is $HOME-rooted directly, not $AGENTS_DIR -- it already has its own
# override, AGMSG_BIN_DIR, so default THAT from INSTALL_HOME here rather than
# teach the launcher lib about this variable. A caller's own AGMSG_BIN_DIR
# (set before running this installer) always wins.
if [ -z "${AGMSG_BIN_DIR:-}" ]; then
  case "$(uname -s 2>/dev/null)" in
    MINGW*|MSYS*|CYGWIN*) AGMSG_BIN_DIR="$INSTALL_HOME/bin" ;;
    *)                    AGMSG_BIN_DIR="$INSTALL_HOME/.local/bin" ;;
  esac
  export AGMSG_BIN_DIR
fi

# Operation lock, install.db's meta row, and the completion manifest
# (agmsgd beta) -- the same lock uninstall.sh takes, and the record both a
# fresh install and an --update write around the scripts/ copy.
# shellcheck disable=SC1091
. "$SCRIPT_DIR/scripts/lib/install-op-lock.sh"
# shellcheck disable=SC1091
. "$SCRIPT_DIR/scripts/lib/install-db.sh"
# shellcheck disable=SC1091
. "$SCRIPT_DIR/scripts/lib/install-manifest.sh"
# shellcheck disable=SC1091
. "$SCRIPT_DIR/scripts/lib/agmsg-launcher.sh"
# shellcheck disable=SC1091
. "$SCRIPT_DIR/scripts/lib/down-notice.sh"
# shellcheck disable=SC1091
. "$SCRIPT_DIR/scripts/lib/daemon-intent.sh"
# shellcheck disable=SC1091
. "$SCRIPT_DIR/scripts/lib/update-command.sh"

# Type registry — resolve each type's SKILL command template from its manifest
# (scripts/drivers/types/<name>/template.md) instead of a hardcoded templates/ path. Read-only
# helpers; safe to source.
# shellcheck disable=SC1091
. "$SCRIPT_DIR/scripts/lib/type-registry.sh"
# type-registry.sh no longer computes $AGMSG_RENDERABLE_SKILL_TYPES at source
# time (it is also sourced from resolve-project.sh, on a hot path that never
# needs this list -- #631); install.sh runs once per invocation, so loading
# it eagerly here, right after sourcing, costs nothing and keeps every read
# below unchanged.
agmsg_load_renderable_skill_types
# shellcheck disable=SC1091
. "$SCRIPT_DIR/scripts/lib/skill-render.sh"
# agmsg_codex_config_paths — the Codex config.toml paths this install writes
# writable_roots entries to. Shared with uninstall.sh's own cleanup (#1469)
# so the two cannot silently disagree about which files exist again.
# shellcheck disable=SC1091
. "$SCRIPT_DIR/scripts/lib/codex-config.sh"
# Where an install keeps its run/, db/, teams/ (outside the watched skills dir).
# shellcheck disable=SC1091
. "$SCRIPT_DIR/scripts/lib/state-root.sh"
# shellcheck disable=SC1091
. "$SCRIPT_DIR/scripts/lib/stale-outcome-files.sh"
# Warning when an update adds a built-in that a trusted plugin already replaces.
# shellcheck disable=SC1091
. "$SCRIPT_DIR/scripts/lib/plugin-shadow.sh"

# Types that already get their OWN dedicated skill file, written elsewhere in
# this script -- always in that type's own format, unconditionally, gated
# only on whether that CLI's own directory exists, never on --agent-type:
#   claude-code  -> ~/.claude/commands/<cmd>.md
#   copilot      -> ~/.copilot/skills/<cmd>/SKILL.md
#   opencode     -> $OPENCODE_SKILL_DIR/SKILL.md
#   hermes       -> $HERMES_SKILL_DIR/SKILL.md
#   muse         -> $MUSE_SKILL_DIR/SKILL.md (~/workspace/custom-skills/<cmd>/ on a Muse VM, or AGMSG_MUSE_SKILLS_DIR)
#   grok-build   -> $GROK_SKILL_DIR/SKILL.md
#   antigravity  -> ~/.gemini/config/skills/<cmd>/SKILL.md (install_antigravity_skill)
#
# The shared ~/.agents/skills/<cmd>/SKILL.md can hold only ONE type's
# instructions at a time, and it is what any type NOT in this list reads as
# its ONLY instructions (today: codex, gemini, cursor, devin -- Codex in
# particular has no dedicated file of its own). So --agent-type may retype
# the shared file ONLY for a type not in this list; for a type that IS in
# this list, the shared file must stay at whatever it already is, since that
# type gets its own correctly-typed file regardless of what the shared file
# says (#1449 -- an --agent-type other than codex used to silently retype
# the shared file too, breaking Codex specifically, since Codex has no file
# of its own to fall back to).
#
# Adding a new type's OWN dedicated file at a new site below means adding
# that type here too, or it will keep silently retyping the shared file the
# way #1449 describes.
# agmsg_muse_skills_root -> sets MUSE_SKILLS_ROOT to the directory Muse loads user
# skills from, or "" when this is not a Muse VM and nothing names one.
agmsg_muse_skills_root() {
  MUSE_SKILLS_ROOT=""
  if [ -n "${AGMSG_MUSE_SKILLS_DIR:-}" ]; then
    [ -d "${AGMSG_MUSE_SKILLS_DIR%/}" ] && MUSE_SKILLS_ROOT="${AGMSG_MUSE_SKILLS_DIR%/}"
  elif [ -d "$INSTALL_HOME/side-chats" ] || [ -d "$INSTALL_HOME/dreams" ]; then
    MUSE_SKILLS_ROOT="$INSTALL_HOME/workspace/custom-skills"
  fi
  return 0
}

AGMSG_TYPES_WITH_OWN_SKILL_FILE="claude-code copilot opencode hermes muse grok-build antigravity"

# Resolve a provenance version for the source being installed, so an installed
# copy is uniquely identifiable even between tagged releases (the canonical
# VERSION only bumps at release). From a git checkout: `git describe` — tag +
# commits-since + abbreviated commit, plus `-dirty` when the source tree had
# uncommitted changes. Non-git (tarball via setup.sh/npx, no .git): fall back to
# the canonical VERSION file. See #117.
agmsg_source_version() {
  local v top native
  # Only describe when SCRIPT_DIR is ITS OWN git checkout. `git describe`
  # searches ancestors for a .git, so a non-git copy unpacked under some other
  # git repo would otherwise record that PARENT repo's describe instead of
  # agmsg's canonical VERSION. Requiring the toplevel to equal SCRIPT_DIR also
  # works for agmsg's own worktrees (install.sh sits at the worktree root).
  #
  # --match "v[0-9]*" restricts `describe` to core release tags (v1.1.8, ...);
  # unrestricted --tags also matches the co-located app-v* tag lineage
  # (app-v0.2.0, ...), and whichever lineage is closer in history wins. When
  # an app-v* tag was the most recent, installs recorded provenance like
  # "app-v0.2.0-26-g95d01ca" instead of "v1.1.8-27-g95d01ca" -- a string the
  # app's own version comparison (agmsg_core_version_status in agmsg.rs)
  # can't parse as semver, which it then treats as "outdated" unconditionally.
  top="$(git -C "$SCRIPT_DIR" rev-parse --show-toplevel 2>/dev/null || true)"
  # THE TWO SIDES ARE IN DIFFERENT PATH SPACES ON WINDOWS, so the equality was
  # always false there and every Git Bash install recorded the VERSION file
  # instead of the describe string (#830):
  #
  #   $SCRIPT_DIR            /tmp/tmp.XXXX/agmsg        MSYS form, from bash
  #   git --show-toplevel    C:/Users/.../tmp.XXXX/agmsg  native form, from git
  #
  # `cygpath -m` is the mixed form git reports — the same second chance this
  # file already takes for the writable paths below, and the same one
  # `agmsg_cmdline_names_path` takes in compat.sh, where the identical mismatch
  # made four watcher-ownership checks answer "not ours" on Windows.
  #
  # The condition below is a CAPABILITY, not an operating system: where cygpath
  # is not on PATH, `native` stays empty and this is the plain comparison and
  # nothing else. Saying "off Windows" instead would be wider than the code —
  # this file's own test drives the second branch on macOS and Linux by putting
  # a cygpath stub on PATH.
  #
  # Where cygpath is absent, fails, returns nothing, or returns a path unequal
  # to git's toplevel, the recorded value is the fallback, exactly as before.
  # A wrong answer that happened to equal the toplevel would still take the
  # describe branch, so this is a set of conditions and not a guarantee that
  # the worst case is the old behaviour.
  native=""
  if command -v cygpath >/dev/null 2>&1; then
    native="$(cygpath -m "$SCRIPT_DIR" 2>/dev/null || true)"
  fi
  if [ -n "$top" ] && { [ "$top" = "$SCRIPT_DIR" ] || { [ -n "$native" ] && [ "$top" = "$native" ]; }; } \
      && v="$(git -C "$SCRIPT_DIR" describe --tags --always --dirty --abbrev=7 --match 'v[0-9]*' 2>/dev/null)" \
      && [ -n "$v" ]; then
    printf '%s' "$v"
  elif [ -f "$SCRIPT_DIR/VERSION" ]; then
    tr -d '[:space:]' < "$SCRIPT_DIR/VERSION"
  else
    printf 'unknown'
  fi
}

# After an --update the running agmsgd notices the new files within one poll
# (5s), stops itself with "stepped_aside_for_update" (exit 0, so the service
# manager does not schedule a restart of its own) and nothing starts it again. When the install had the daemon turned on, wait for that step-aside
# (bounded) and start the new version, so an enabled daemon comes back by
# itself. A failure here never fails the update; it says how to start it.
# True only when the OS says the process does not exist (ESRCH). A process that
# exists but cannot be signalled (EPERM), or any other failure, is NOT gone:
# "cannot tell" stays unknown and goes the timeout way.
agmsg_install_pid_gone() {   # <pid>
  local out
  out="$(LC_ALL=C kill -0 "$1" 2>&1)" && return 1
  case "$out" in *"No such process"*) return 0 ;; esac
  return 1
}

# Asks a running agmsgd to stop before the update touches any file, and waits
# until it has gone (or a bound passes), so that in the normal case the old
# executor has left before the new files are written and the new one starts.
# It asks over the control socket -- the request `agmsg daemon stop` sends --
# and leaves the on/off intent alone, so the start after the update still
# comes back by itself. Runs after the operation has begun: from then on the
# completion record is not complete, so the launcher and agmsgd both refuse to
# start on a half-written tree. It never refuses the update: if the daemon has
# not gone after about AGMSG_UPDATE_STOP_WAIT seconds (default 30, measured on
# the clock, the stop request included) the update goes on, the old executor
# may still be running while the new files are written, and the message says
# what to do. Reads the installed (old) install.db only; uses no installed
# script.
agmsg_install_stop_daemon() {   # <skill_dir>
  local skill="$1" db="$1/run/install.db" state socket node pid bound deadline
  [ -f "$db" ] || return 0
  state="$(sqlite3 -cmd '.timeout 1000' "$db" "SELECT state FROM daemon_owner;" 2>/dev/null || true)"
  case "${state%$'\r'}" in ready|starting|stopping) ;; *) return 0 ;; esac
  AGMSG_DAEMON_STOPPED_BY_UPDATE=1
  # Tells the "stopped while enabled" warning that this gap is the update's own;
  # it expires by age, so a killed update cannot silence it for good.
  date +%s > "$skill/run/agmsgd-updating" 2>/dev/null || true
  bound="${AGMSG_UPDATE_STOP_WAIT:-30}"
  case "$bound" in ''|*[!0-9]*) bound=30 ;; esac
  deadline=$((SECONDS + bound))
  socket="$(sqlite3 -cmd '.timeout 1000' "$db" "SELECT COALESCE(socket,'') FROM daemon_owner;" 2>/dev/null || true)"
  node="$(sqlite3 -cmd '.timeout 1000' "$db" "SELECT COALESCE(node_path,'') FROM meta;" 2>/dev/null || true)"
  pid="$(sqlite3 -cmd '.timeout 1000' "$db" "SELECT COALESCE(executor_pid,0) FROM daemon_owner;" 2>/dev/null || true)"
  node="${node%$'\r'}"; socket="${socket%$'\r'}"; pid="${pid%$'\r'}"
  if [ -n "$socket" ] && [ -n "$node" ] && [ -x "$node" ]; then
    "$node" -e '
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
    ' "$socket" >/dev/null 2>&1 || true
  fi
  while :; do
    state="$(sqlite3 -cmd '.timeout 1000' "$db" "SELECT state FROM daemon_owner;" 2>/dev/null || true)"
    [ "${state%$'\r'}" = none ] && break
    # A record that still says ready for a process that is gone (it was killed)
    # is exited too -- only when the OS says there is no such process, and only
    # where kill -0 can see it (not Git Bash).
    case "$(uname -s)" in
      MINGW*|MSYS*|CYGWIN*) ;;
      *) case "$pid" in ''|*[!0-9]*|0|1) ;; *) if agmsg_install_pid_gone "$pid"; then state=none; break; fi ;; esac ;;
    esac
    [ "$SECONDS" -lt "$deadline" ] || break
    sleep 0.2
  done
  if [ "${state%$'\r'}" = none ]; then
    echo "  ~ agmsgd stopped before the update (exit confirmed)"
  else
    echo "  ! agmsgd has not exited after about ${bound}s; the update goes on, and the old one may still be running while the files are replaced." >&2
    echo "    If it is still running afterwards, run: bash $(printf '%q' "$skill/scripts/agmsg") daemon stop, then daemon start" >&2
  fi
  return 0
}

# Before anything is installed, on a Claude Duet container (the host answer is
# claude-code-remote), a fresh install that would be a second machine beside a valid backup is
# refused (class B), with nothing written: a locator that matches no backup, or no locator
# while several backups exist. One backup is used by itself; none means a new machine.
agmsg_install_duet_preflight() {   # <skill_dir>
  local skill="$1" lib="$SCRIPT_DIR/scripts/lib/duet-backup.sh" base found n loc t list=""
  [ -z "${AGMSG_DUET_BACKUP_ROOT:-}" ] && [ -f "$lib" ] || return 0
  # The same host answer as everywhere else (the package's own resolver, reading this
  # install's record if it has one), not a second look at the environment.
  case "$(SKILL_DIR="$skill" bash "$SCRIPT_DIR/scripts/terminal-record.sh" identify 2>/dev/null)" in
    "host: claude-code-remote "*) : ;;
    *) return 0 ;;
  esac
  [ ! -e "$skill/run/device" ] && [ ! -s "$skill/run/duet-locator" ] || return 0
  if grep -qs . "$skill"/teams/*/config.json 2>/dev/null; then return 0; fi
  # shellcheck source=/dev/null
  source "$lib" || return 0
  base="${AGMSG_DUET_BACKUP_BASE:-/mnt/project-files/.agmsg}/${skill##*/}"
  if [ -n "$INSTALL_LOCATOR" ]; then
    if [ "${#INSTALL_LOCATOR}" -ne 16 ] || [ -n "${INSTALL_LOCATOR//[0123456789abcdef]/}" ]; then
      echo "  ! --locator must be the 16 hex characters the first backup printed. Nothing was installed." >&2
      return 1
    fi
    if ! agmsg_duet_locators "$skill" | grep -q "^$INSTALL_LOCATOR "; then
      echo "  ! no backup for locator $INSTALL_LOCATOR was found under $base. Nothing was installed (a fresh install here would be a second machine). Check the locator; to start as a new machine, run the line without --locator." >&2
      return 1
    fi
    return 0
  fi
  found="$(agmsg_duet_locators "$skill")"
  n=0; [ -z "$found" ] || n="$(printf '%s\n' "$found" | wc -l | tr -d ' ')"
  if [ "$n" -gt 1 ]; then
    while read -r loc t; do
      list="$list $loc (newest generation: $(agmsg_duet_when "$t"))"
    done <<<"$found"
    echo "  ! $n backups of this install exist under $base:$list. None was restored and nothing was installed (a fresh install here would be a second machine). Run the line again with one of them: install --cmd ${skill##*/} --locator <id>" >&2
    return 1
  fi
  return 0
}

# Updates and restored installs need the same per-turn line refresh.
agmsg_install_duet_refresh_notice() {   # <skill_dir>
  echo "  agent: run  bash $1/scripts/host-setup.sh <team> <member>  once, with the team and member from the agmsg line in this project's CLAUDE.md, and do what it prints: it refreshes that line."
}

# On a Duet container: keep the setup script on the mount in step with this install's
# version (never moved to an older one; scripts/lib/duet-backup.sh), and on an update ask
# the agent to refresh its per-turn line, which is what runs that script after a rebuild.
agmsg_install_duet_setup_script() {   # <skill_dir> <fresh|update>
  local skill="$1" v path
  [ -f "$skill/scripts/lib/duet-backup.sh" ] || return 0
  # shellcheck source=/dev/null
  source "$skill/scripts/lib/duet-backup.sh" || return 0
  agmsg_duet_terminal_active "$skill" || return 0
  v="$(cat "$SCRIPT_DIR/VERSION" 2>/dev/null)"; v="${v#v}"
  case "$v" in ''|*[!0-9A-Za-z.-]*) return 0 ;; esac
  path="$(agmsg_duet_setup_path)"
  if agmsg_duet_write_setup "$skill" "$v"; then
    echo "  ✓ setup script at $path installs agmsg $(agmsg_duet_setup_version "$path")"
  else
    echo "  ! could not write the setup script to $path; after a rebuild this agent cannot bring agmsg back by itself until it is (run: bash $skill/scripts/host-setup.sh <team> <member>)" >&2
  fi
  if [ "$2" = update ]; then
    agmsg_install_duet_refresh_notice "$skill"
  fi
}

# On a Claude Duet container /root is wiped on a rebuild, so this install keeps
# a copy under /mnt/project-files (scripts/lib/duet-backup.sh). A fresh install
# there, with no teams and no device of its own yet, restores that copy before
# anything else is set up, so the machine keeps its keys and its slot. A copy
# that cannot be restored, or that a newer agmsg wrote, is a stated stop: a
# fresh install beside a valid copy would be a second machine. The stop is
# kept in AGMSG_INSTALL_RESTORE_STOP and reported once the install is whole.
agmsg_install_duet_restore() {   # <skill_dir>
  local skill="$1" root rc out
  [ -f "$skill/scripts/lib/duet-backup.sh" ] || return 0
  # shellcheck source=/dev/null
  source "$skill/scripts/lib/duet-backup.sh" || return 0
  agmsg_duet_terminal_active "$skill" || return 0
  # A restore that stopped half way leaves run/duet-restore-incomplete; a rerun retries it.
  if [ ! -e "$skill/run/duet-restore-incomplete" ]; then
    [ ! -e "$skill/run/device" ] || return 0
    if grep -qs . "$skill"/teams/*/config.json 2>/dev/null; then return 0; fi
  fi
  # The preflight (before anything was installed) already refused a wrong or missing
  # locator; here the locator is the one given, or the one backup found.
  if [ -z "${AGMSG_DUET_BACKUP_ROOT:-}" ] && [ ! -s "$skill/run/duet-locator" ]; then
    local found loc
    if [ -n "$INSTALL_LOCATOR" ]; then loc="$INSTALL_LOCATOR"; else
      found="$(agmsg_duet_locators "$skill")"; loc="${found%% *}"
    fi
    [ -n "$loc" ] && { mkdir -p "$skill/run" && printf '%s\n' "$loc" > "$skill/run/duet-locator" || return 0; }
  fi
  root="$(agmsg_duet_backup_root "$skill")"
  [ -d "$root" ] || return 0
  agmsg_duet_has_generation "$root" || return 0
  rc=0
  : > "$skill/run/duet-restore-incomplete" 2>/dev/null
  out="$(SKILL_DIR="$skill" bash "$skill/scripts/drivers/terminals/claude-code-remote/autobackup.sh" restore "$root" 2>&1)" || rc=$?
  { [ "$rc" -eq 0 ] || [ "$rc" -eq 11 ]; } && rm -f "$skill/run/duet-restore-incomplete"
  case "$rc" in
    0) echo "  ✓ restored this machine from the backup in $root (same device keys, teams and read marks as at the last backup); do not join or connect again"
       agmsg_install_duet_refresh_notice "$skill" ;;
    11) AGMSG_INSTALL_RESTORE_STOP="a backup of this agent's agmsg was found at $root, but $(printf '%s' "$out" | tail -n 1). Nothing from it was applied. To start over as a new machine instead, move that folder aside and run the line again." ;;
    *) AGMSG_INSTALL_RESTORE_STOP="a backup of this agent's agmsg was found at $root but could not be restored: $(printf '%s' "$out" | tail -n 1). It may be partly applied. Do not join or connect on this install. Fix the cause and run the install line again: it retries the restore (an older generation is tried when the newest does not verify). To start over as a new machine instead, move that folder aside and run the line again." ;;
  esac
  return 0
}

# The sync mode of this install, written once and never changed by an install or update.
#   - a mode file already exists          -> kept, whatever it says
#   - a connected team or one of our systemd units exists (an existing install, whether or
#     not an engine is running right now)   -> `standalone`, so nothing moves by itself; only
#     `remote.sh sync mode agmsgd` hands it over
#   - nothing connected, a NEW install       -> `agmsgd`: agmsgd runs the engines from the start
#   - nothing connected, an --update         -> left unwritten (no engine to move; the default
#     for a missing file stays standalone)
# Says which it chose. Best effort: nothing here may fail an install.
agmsg_install_pin_sync_mode() {
  local skill_dir="$1" kind="${2:-update}" chosen="" why="" quiet=0
  # On an update, a standalone mode is what the hand-over that runs next starts from, and that
  # step prints the mode as it ends (moved to agmsgd, kept, or left standalone and why): a line
  # here would say standalone just before it says agmsgd.
  [ "$kind" != update ] || [ ! -f "$skill_dir/scripts/remote.sh" ] || quiet=1
  if [ -f "$skill_dir/run/sync-mode" ]; then
    local _kept=""
    IFS= read -r _kept < "$skill_dir/run/sync-mode" 2>/dev/null || true
    _kept="${_kept//[ $'\r']/}"
    [ "$quiet" -eq 1 ] && [ "$_kept" = standalone ] && return 0
    echo "  ~ sync mode: $_kept (kept as it was)"
    return 0
  fi
  # A team counts when it has a binding that was connected and not disconnected (builtins only).
  local _cfg _body _syncs=0
  for _cfg in "$skill_dir"/teams/*/config.json; do
    [ -f "$_cfg" ] || continue
    _body="$(<"$_cfg")" || continue
    if [[ "$_body" =~ \"connected_at\"[[:space:]]*:[[:space:]]*\" ]] && ! [[ "$_body" =~ \"disconnected_at\"[[:space:]]*:[[:space:]]*\" ]]; then _syncs=1; break; fi
  done
  if [ "$_syncs" -eq 1 ] ||
     ls "${HOME:-/nonexistent}"/.config/systemd/user/agmsg-remote-sync-*.service >/dev/null 2>&1; then
    chosen=standalone; why="this install already syncs a team; move it with: remote.sh sync mode agmsgd"
  elif [ "$kind" = fresh ]; then
    chosen=agmsgd; why="new install; agmsgd runs the sync engines. Run them yourself instead with: remote.sh sync mode standalone"
  else
    echo "  ~ sync mode: not set (nothing is connected; standalone until set)"
    return 0
  fi
  if mkdir -p "$skill_dir/run" 2>/dev/null && printf '%s\n' "$chosen" > "$skill_dir/run/sync-mode" 2>/dev/null; then
    [ "$quiet" -eq 1 ] && [ "$chosen" = standalone ] && return 0
    echo "  ✓ sync mode: $chosen ($why)"
  else
    echo "  ! could not record the sync mode; it stays standalone (set it with: remote.sh sync mode $chosen)"
  fi
  return 0
}

# #963: a sync engine has no self-detection of a new install, so the update restarts the engine of
# every team the snapshot found running. Under agmsgd (the mode, or the hand-over just moved it)
# agmsgd runs the engine and starts it itself: nothing is restarted by hand and nothing is said
# about a team that is running. A line is printed only for a team that is still not running at the
# end, with what to run.
# One `remote.sh status` for every team (one process tree, however many teams). Prints the teams
# that are up: standalone says `engine running`; under agmsgd the team's row carries the
# supervisor's `state running` or `state held_elsewhere` (an engine the user started runs it).
agmsg_install_teams_up() {   # <skill>
  local skill="$1" line team="" row_team tab=$'\t'
  bash "$skill/scripts/remote.sh" status 2>/dev/null | while IFS= read -r line; do
    case "$line" in
      "$tab"*)
        # a continuation row of the team above
        case "$line" in
          *"state running"*|*"state held_elsewhere"*) [ -z "$team" ] || printf '%s\n' "$team" ;;
        esac
        ;;
      *"connected (engine running"*) row_team="${line%%$'\t'*}"; printf '%s\n' "$row_team"; team="" ;;
      *"$tab"*) team="${line%%$'\t'*}" ;;
      *) team="" ;;
    esac
  done
}
# A systemd user unit the user wrote for a team's engine (agmsg-remote-sync-<team>.service) is
# theirs, and agmsg never enables, disables or edits it. Its engine still sees the new files after
# an update and stands down with exit 0, which Restart=on-failure does not bring back. So the update
# notes the units of this install that are active before any file is touched, and starts exactly
# those again once the files are in place, before agmsgd may take the team. One systemctl call to
# list the units, one more per unit found. Prints the team names, one per line.
agmsg_install_active_user_units() {   # <skill>
  local skill="$1" systemctl_bin="${AGMSG_SYSTEMCTL:-systemctl}" unit team exec argv physical="" listed=""
  command -v "$systemctl_bin" >/dev/null 2>&1 || return 0
  physical="$(cd -P "$skill" 2>/dev/null && pwd)" || physical=""
  # This runs under the installer's errexit and pipefail: a systemctl that cannot answer (no user
  # bus in a container or an SSH session) means there is no unit to start again, never a stop.
  if ! listed="$("$systemctl_bin" --user list-units --type=service --state=active,activating,reloading --no-legend --plain 'agmsg-remote-sync-*.service' 2>/dev/null)"; then
    # systemctl could not answer here (su, sudo, cron, an SSH login without the user bus), so
    # whether a unit of ours runs is unknown. A team with this install's unit file is printed
    # as ?<team>; the update says it could not reach that unit, after the hand-over.
    agmsg_install_unit_file_teams "$skill" | sed 's/^/?/'
    return 0
  fi
  [ -n "$listed" ] || return 0
  while read -r unit _; do
    case "$unit" in agmsg-remote-sync-*.service) ;; *) continue ;; esac
    team="${unit#agmsg-remote-sync-}"; team="${team%.service}"
    [ -n "$team" ] && [ -f "$skill/teams/$team/config.json" ] || continue
    # Only a unit whose command runs this install's engine for exactly this team (another
    # install may have a team of that name, and a path merely mentioned is not enough).
    exec="$("$systemctl_bin" --user show "$unit" -p ExecStart 2>/dev/null)" || continue
    argv="${exec#*"argv[]="}"; [ "$argv" != "$exec" ] || continue
    argv="${argv%% ;*}"
    agmsg_install_argv_runs_engine "$argv" "$skill" "$team" ||
      { [ -n "$physical" ] && [ "$physical" != "$skill" ] && agmsg_install_argv_runs_engine "$argv" "$physical" "$team"; } ||
      continue
    printf '%s\n' "$team"
  done <<< "$listed"
  return 0
}

# The connected teams of this install that have a user unit file (agmsg-remote-sync-<team>.service
# under ${XDG_CONFIG_HOME:-~/.config}/systemd/user) whose own ExecStart= line runs this install's
# engine for that team (%h expanded). Files only, for when systemctl cannot be asked.
agmsg_install_unit_file_teams() {   # <skill>
  local skill="$1" dir cfg body team file line value physical=""
  dir="${XDG_CONFIG_HOME:-${HOME:-/nonexistent}/.config}/systemd/user"
  [ -d "$dir" ] || return 0
  physical="$(cd -P "$skill" 2>/dev/null && pwd)" || physical=""
  for cfg in "$skill"/teams/*/config.json; do
    [ -f "$cfg" ] || continue
    body="$(<"$cfg")" || continue
    [[ "$body" =~ \"connected_at\"[[:space:]]*:[[:space:]]*\" ]] || continue
    ! [[ "$body" =~ \"disconnected_at\"[[:space:]]*:[[:space:]]*\" ]] || continue
    team="${cfg%/config.json}"; team="${team##*/}"
    file="$dir/agmsg-remote-sync-$team.service"
    [ -f "$file" ] || continue
    while IFS= read -r line || [ -n "$line" ]; do
      line="${line#"${line%%[![:space:]]*}"}"
      [[ "$line" =~ ^ExecStart[[:space:]]*= ]] || continue
      value="${line#*=}"; value="${value#"${value%%[![:space:]]*}"}"
      while :; do case "$value" in [-@:+!]*) value="${value#?}" ;; *) break ;; esac; done
      # %h as systemd expands it, and %% as a literal %; other specifiers stay as written.
      value="${value//%%/$'\001'}"; value="${value//%h/${HOME:-}}"; value="${value//$'\001'/%}"
      if agmsg_install_argv_runs_engine "$value" "$skill" "$team" ||
         { [ -n "$physical" ] && [ "$physical" != "$skill" ] && agmsg_install_argv_runs_engine "$value" "$physical" "$team"; }; then
        printf '%s\n' "$team"; break
      fi
    done < "$file"
  done
  return 0
}

# Whether a command line (arguments joined by single spaces, as systemd prints argv[]) runs the
# engine of the install at <skill> for exactly <team>. The engine entry point (scripts/internal/
# remote-sync.mjs or scripts/remote-sync.sh, as a whole word) must be what runs: the first word, or
# the word after a node/bash/sh launcher (optionally through env). Its next word must be `run`, and
# `--team <team>` (or `--team=<team>`) must follow as whole words. A path that is only an argument
# of another program does not count. Text only; the entry point may contain a space.
agmsg_install_argv_runs_engine() {   # <argv> <skill> <team>
  local padded=" $1 " skill="$2" team="$3" script before rest word launcher_seen=0 ok
  local -a words
  for script in "$skill/scripts/internal/remote-sync.mjs" "$skill/scripts/remote-sync.sh"; do
    case "$padded" in *" $script run "*) ;; *) continue ;; esac
    before="${padded%%" $script run "*}"
    rest=" run ${padded#*" $script run "}"
    ok=1; launcher_seen=0; words=()
    read -r -a words <<< "$before" || true
    for word in ${words[@]+"${words[@]}"}; do
      case "${word##*/}" in
        env) [ "$launcher_seen" -eq 0 ] || ok=0 ;;
        node|nodejs|bash|sh) [ "$launcher_seen" -eq 0 ] || ok=0; launcher_seen=1 ;;
        *) ok=0 ;;
      esac
    done
    [ "$ok" -eq 1 ] || continue
    case "$rest" in *" --team $team "*|*" --team=$team "*) return 0 ;; esac
  done
  return 1
}

# For each team whose unit file of this install exists but systemctl --user could not be asked in
# this shell: the unit was not started again, its engine (on the old code) stood down, and the
# line says who runs the team now and the one command to give it back from a normal login.
agmsg_install_say_unreachable_units() {   # <skill> <teams, one per line>
  local skill="$1" teams="$2" team unit mode=""
  [ -n "$teams" ] || return 0
  mode="$(head -n 1 "$skill/run/sync-mode" 2>/dev/null | tr -d ' \r')" || mode=""
  while IFS= read -r team; do
    [ -n "$team" ] || continue
    unit="agmsg-remote-sync-$team.service"
    if [ "$mode" = agmsgd ]; then
      echo "  ! $team: your systemd unit $unit could not be reached from this shell (systemctl --user did not answer), so it was not started again; agmsgd takes this team (after up to a minute if the unit is enabled). To give it back to the unit, from a normal login run: bash $(printf '%q' "$skill/scripts/remote.sh") sync mode standalone && systemctl --user restart $unit" >&2
    else
      echo "  ! $team: your systemd unit $unit could not be reached from this shell (systemctl --user did not answer), so it was not started again; its engine ran the code from before the update and stops by itself. From a normal login run: systemctl --user restart $unit" >&2
    fi
  done <<< "$teams"
  return 0
}

# Starts again the units agmsg_install_active_user_units noted. `restart`, not `start`: the engine
# under it may still be running the code from before the update (it stands down at its next
# check), and a `start` of a unit that is still active does nothing. One bounded wait for all of
# them (up to 10 s). A unit that does not come up is said; the hand-over then names that team and
# agmsgd runs it, so messages keep moving.
agmsg_install_restart_user_units() {   # <teams, one per line>
  local teams="$1" systemctl_bin="${AGMSG_SYSTEMCTL:-systemctl}" team unit state pending="" waited=0 left
  [ -n "$teams" ] || return 0
  while IFS= read -r team; do
    [ -n "$team" ] || continue
    unit="agmsg-remote-sync-$team.service"
    if "$systemctl_bin" --user restart "$unit" >/dev/null 2>&1; then
      pending="$pending$team
"
    else
      echo "  ! $team: your systemd unit $unit was running before the update and could not be started again (systemctl --user restart failed); see: systemctl --user status $unit" >&2
    fi
  done <<< "$teams"
  while [ -n "$pending" ]; do
    left=""
    while IFS= read -r team; do
      [ -n "$team" ] || continue
      state="$("$systemctl_bin" --user show "agmsg-remote-sync-$team.service" -p ActiveState 2>/dev/null)" || state=""
      case "$state" in
        *=active) echo "  ~ $team: your systemd unit agmsg-remote-sync-$team.service runs its sync engine again on the updated code (started again, not changed)" ;;
        *) left="$left$team
" ;;
      esac
    done <<< "$pending"
    pending="$left"
    [ -n "$pending" ] || break
    waited=$((waited + 1))
    if [ "$waited" -gt 10 ]; then
      while IFS= read -r team; do
        [ -n "$team" ] || continue
        echo "  ! $team: your systemd unit agmsg-remote-sync-$team.service was running before the update and did not come up again; see: systemctl --user status agmsg-remote-sync-$team.service" >&2
      done <<< "$pending"
      break
    fi
    sleep 1
  done
  return 0
}

agmsg_install_restart_running_engines() {   # <skill> <teams, one per line>
  local skill="$1" teams="$2" team mode="" waited=0 up pending=""
  [ -n "$teams" ] || { echo "  ~ no sync engine was running before this update; nothing to restart"; return 0; }
  [ ! -f "$skill/run/sync-mode" ] || { IFS= read -r mode < "$skill/run/sync-mode" 2>/dev/null || true; mode="${mode//[ $'\r']/}"; }
  pending="$teams"
  if [ "$mode" != agmsgd ]; then
    while IFS= read -r team; do
      [ -n "$team" ] || continue
      bash "$skill/scripts/remote.sh" sync restart "$team" >/dev/null 2>&1 || true
    done <<< "$teams"
  fi
  # One bounded wait for the whole update (not one per team): up to 10 s, a `status` of every team
  # per round, and only the teams not yet up stay in the list.
  while :; do
    up="$(agmsg_install_teams_up "$skill")"
    local left="" t
    while IFS= read -r t; do
      [ -n "$t" ] || continue
      case "
$up
" in *"
$t
"*) ;; *) left="$left$t
" ;; esac
    done <<< "$pending"
    pending="$left"
    [ -n "$pending" ] || return 0
    waited=$((waited + 2))
    [ "$waited" -le 10 ] || break
    sleep 2
  done
  while IFS= read -r team; do
    [ -n "$team" ] || continue
    if [ "$mode" = agmsgd ]; then
      echo "  ! the sync engine for '$team' is not running yet; agmsgd starts it; check: bash $(printf '%q' "$skill/scripts/remote.sh") status $team" >&2
    else
      echo "  ! the sync engine for '$team' is not running; run: bash $(printf '%q' "$skill/scripts/remote.sh") sync restart $team" >&2
    fi
  done <<< "$pending"
}

# An install that syncs its teams with engines it starts itself (sync mode standalone) is moved
# to agmsgd by the update, so the user has nothing to decide or run. This is the same hand-over
# `remote.sh sync mode agmsgd` does (it stops each engine agmsg itself started and records it under run/sync-handover; a
# unit or engine the user wrote is left as it is), run once
# agmsgd has been restarted on the new code. One line says what happened. Nothing here may
# fail the update: when the hand-over cannot finish, the install is complete, the sync mode
# stays standalone, and the line says what is left.
agmsg_install_hand_over_to_agmsgd() {   # <skill_dir>
  local skill="$1" mode out rc=0 first rest
  [ -f "$skill/scripts/remote.sh" ] || return 0
  mode="$(head -n 1 "$skill/run/sync-mode" 2>/dev/null | tr -d ' \r')" || mode=""
  [ "$mode" = standalone ] || return 0
  # A standalone that was chosen on purpose (the marker only `remote.sh sync mode standalone`
  # writes) is kept, and the line says how to change it.
  if [ -f "$skill/run/sync-mode-chosen" ]; then
    echo "  ~ sync mode: standalone (kept: you chose it). To let agmsgd run the engines: bash $(printf '%q' "$skill/scripts/remote.sh") sync mode agmsgd"
    return 0
  fi
  # agmsgd was restarted just above; give it a moment to report ready, but only when it is turned
  # on (an install that never turned it on has nothing to wait for).
  local tries=1 attempt=1 intent="" read_ok=0 started=0 started_line=""
  # Only an install record that exists is read, and read-only: a plain open would create an empty
  # file where there was none, which later checks take for a real record. A read that FAILED is
  # not taken for "never turned on": nothing is started on it.
  if [ -f "$skill/run/install.db" ]; then
    if intent="$(agmsg_daemon_intent_read "$skill/run/install.db" 5000 desired)"; then
      read_ok=1
    else
      intent=""
    fi
  fi
  if [ "$intent" = off ]; then
    # Turned off by an explicit stop or disable: that choice is kept, and the line says how to undo it.
    echo "  ~ sync mode: standalone (agmsgd was turned off on purpose; to let it run the engines: bash $(printf '%q' "$skill/scripts/agmsg") daemon start, then bash $(printf '%q' "$skill/scripts/remote.sh") sync mode agmsgd)"
    return 0
  fi
  if [ -z "$intent" ] && [ "$read_ok" -eq 1 ] && [ -x "$skill/scripts/agmsg" ]; then
    # agmsgd was never turned on here: start it for this hand-over (no service is registered).
    # AGMSG_TEST_DAEMON_START names a stand-in for that start; with only a simulated health
    # (AGMSG_TEST_DAEMON_HEALTH) nothing is started.
    # The start is conditional under the install operation lock: it does nothing when the intent
    # is off now or any operation (a stop, a disable) moved op_gen since the read below.
    local gen=""
    gen="$(agmsg_daemon_intent_read "$skill/run/install.db" 5000 op_gen)" || gen=""
    case "$gen" in ''|*[!0-9]*) ;; *)
      started=1
      if [ -n "${AGMSG_TEST_DAEMON_START:-}" ]; then
        bash "$AGMSG_TEST_DAEMON_START" start --unless-off-at-op-gen "$gen" >/dev/null 2>&1 || true
      elif [ -z "${AGMSG_TEST_DAEMON_HEALTH:-}" ]; then
        bash "$skill/scripts/daemon.sh" start --unless-off-at-op-gen "$gen" >/dev/null 2>&1 || true
      fi ;;
    esac
    intent="$(agmsg_daemon_intent_read "$skill/run/install.db" 5000 desired)" || intent=""
  fi
  [ "$intent" != on ] || tries=8
  while :; do
    rc=0
    out="$(AGMSG_HANDOVER_FROM_UPDATE=1 bash "$skill/scripts/remote.sh" sync mode agmsgd 2>&1)" || rc=$?
    [ "$rc" -ne 0 ] || break
    case "$out" in *"agmsgd is not running"*) ;; *) break ;; esac
    [ "$attempt" -lt "$tries" ] || break
    attempt=$((attempt + 1))
    sleep 2
  done
  if [ "$rc" -eq 0 ]; then
    # Teams the hand-over left as they were (the user's own unit or engine) are named.
    printf '%s\n' "$out" | sed -n 's/^  ~ /  ~ /p'
    # agmsgd had never been turned on here and the update started it: said, with what that means.
    [ "$started" -eq 0 ] || [ "$intent" != on ] || started_line=" agmsgd was not running, so the update started it (not registered to start at login; opening a session starts it again)."
    echo "  ✓ sync mode: agmsgd.$started_line This install used to run its sync engines itself; agmsgd runs them now (a unit or engine you wrote yourself is left as it is). Going back: bash $(printf '%q' "$skill/scripts/remote.sh") sync mode standalone"
    return 0
  fi
  first="$(printf '%s\n' "$out" | sed -n '1p')"
  rest="$(printf '%s\n' "$out" | sed -n '2,$p' | sed -n '1,6p')"
  # The command writes the mode last and then removes the earlier explicit-standalone record, so
  # it can fail AFTER the hand-over finished. Read the mode as it is now: when it is agmsgd the
  # hand-over is done and nothing is put back; only the leftover record needs attention.
  mode="$(head -n 1 "$skill/run/sync-mode" 2>/dev/null | tr -d ' \r')" || mode=""
  if [ "$mode" = agmsgd ]; then
    echo "  ✓ sync mode: agmsgd. The hand-over finished, and agmsgd runs the engines now." >&2
    echo "  ! One leftover: ${first:-a record of an earlier explicit standalone could not be removed}" >&2
    if [ -n "$rest" ]; then printf '%s\n' "$rest" | sed 's/^/    /' >&2; fi
    return 0
  fi
  echo "  ! sync mode stays standalone for now (the hand-over to agmsgd did not finish): ${first:-it did not finish}" >&2
  if [ -n "$rest" ]; then printf '%s\n' "$rest" | sed 's/^/    /' >&2; fi
  agmsg_install_hand_over_recover "$skill"
  echo "    What is left: once that is fixed, bash $(printf '%q' "$skill/scripts/remote.sh") sync mode agmsgd" >&2
  return 0
}

# A hand-over that failed part way may already have stopped an engine, and in standalone mode agmsgd runs nothing, so such a team would be left with no
# sync. Every team the hand-over touched, or that was running before the update, gets its
# standalone engine started again, and what each one is now is printed.
agmsg_install_hand_over_recover() {   # <skill_dir>
  local skill="$1" team record teams="" seen=" "
  for team in ${AGMSG_RUNNING_TEAMS:-}; do teams="$teams $team"; done
  for record in "$skill"/run/sync-handover/*.json; do
    [ -f "$record" ] || continue
    case "$(sed -n 's/.*"state":"\([a-z]*\)".*/\1/p' "$record" 2>/dev/null | head -n 1)" in done|pending) teams="$teams $(basename "$record" .json)" ;; esac
  done
  for team in $teams; do
    case "$seen" in *" $team "*) continue ;; esac
    seen="$seen$team "
    # Standalone again: the record must not go on saying the hand-over is done or pending.
    record="$skill/run/sync-handover/$team.json"
    if [ -f "$record" ] && ! { ( umask 077; sed 's/"state":"[a-z]*"/"state":"reverted"/' "$record" > "$record.$$" ) 2>/dev/null && mv -f "$record.$$" "$record" 2>/dev/null; }; then
      rm -f "$record.$$" 2>/dev/null
      echo "    ! $team: the hand-over record $record could not be marked reverted, so it keeps its old state." >&2
    fi
    if bash "$skill/scripts/remote.sh" sync start "$team" >/dev/null 2>&1; then
      echo "    ~ $team: its sync engine is running (standalone), as before the update" >&2
    else
      echo "    ! $team: its sync engine could not be started; run: bash $(printf '%q' "$skill/scripts/remote.sh") sync start $team" >&2
    fi
  done
  return 0
}

# Installs the Muse runtime hook; a failure is stated with the recovery line and
# never stops the install.
agmsg_install_muse_hook() {   # <skill_dir>
  local skill_dir="$1"
  if ! bash "$skill_dir/scripts/muse-hook.sh" install; then
    echo "  ! the muse hook was not installed, so Muse is not woken by new mail; run:" >&2
    echo "      bash $skill_dir/scripts/muse-hook.sh install" >&2
  fi
}

# The record a failed agmsgd start after an update leaves (decision 11-04, S01/S14), so it is not
# only a line in this terminal: `agmsg doctor`, `agmsg daemon status` and the next session start
# all surface it. The command names THIS install's own agmsg wrapper, single-quoted to be run as is.
agmsg_install_record_daemon_down() {   # <skill_dir> <reason>
  local skill="$1" shq_agmsg
  shq_agmsg="'$(printf '%s' "$skill/scripts/agmsg" | sed "s/'/'\\\\''/g")'"
  AGMSG_DOWN_NOTICE_ROOT="$skill" down_notice_set agmsgd down "$2" "$shq_agmsg daemon start" || true
}

agmsg_install_restart_daemon() {   # <skill_dir>
  local skill="$1" db="$1/run/install.db" intent op_gen state waited=0
  [ -f "$db" ] || return 0
  # The intent as the update saw it; the start below only goes ahead if it is
  # still this one, so a stop or disable during the wait is not undone.
  # A record that cannot be read (held past the wait by another writer, or damaged) is not "off":
  # off stays silent and stays off, but here nobody knows, so the update says agmsgd was not
  # checked, gives the one command, and leaves the same record a failed start leaves.
  if ! intent="$(agmsg_daemon_intent_read "$db" 5000 "COALESCE(desired, '') || '|' || op_gen")"; then
    echo "  ! agmsgd was not checked after the update: its record could not be read; if it should be running, run: bash $(printf '%q' "$skill/scripts/agmsg") daemon start" >&2
    agmsg_install_record_daemon_down "$skill" "agmsgd was not checked after the update (its record could not be read)"
    return 0
  fi
  local -a guard=()
  case "$intent" in
    on\|[0-9]*) op_gen="${intent#on|}"; guard=(--only-if-op-gen "$op_gen") ;;
    off\|*) return 0 ;;
    \|[0-9]*)
      # An agmsgd that ran while its intent was not on (never written): this update stopped it, so
      # this update starts it again. Only an explicit off keeps it down, and the start itself is
      # conditional on that under the install operation lock (a stop or disable made after this
      # read moves op_gen, and the start, retry included, then does nothing).
      [ "${AGMSG_DAEMON_STOPPED_BY_UPDATE:-0}" = 1 ] || return 0
      op_gen="${intent#|}"; guard=(--unless-off-at-op-gen "$op_gen")
      ;;
    *) return 0 ;;
  esac
  # Tells the "stopped while enabled" warning that this gap is the update's own
  # restart. It expires by age, so a killed update cannot silence it for good.
  date +%s > "$skill/run/agmsgd-updating" 2>/dev/null || true
  # The old agmsgd is gone when its record says none: "ready" (it has not noticed the new
  # files yet; up to 25 s) and "stopping" (it noticed and is ending its engines; up to 30 s
  # more) both mean it still holds the install. Starting while it was "stopping" made the new
  # one wait out its own timeout against a process that was about to exit (Muse, rc.11 walk).
  local stopping_waited=0 intent_now
  while :; do
    state="$(sqlite3 "$db" "SELECT state FROM daemon_owner;" 2>/dev/null || true)"
    case "$state" in
      ready) [ "$waited" -lt 25 ] || break ;;
      stopping) [ "$stopping_waited" -lt 30 ] || break; stopping_waited=$((stopping_waited + 1)) ;;
      *) break ;;
    esac
    waited=$((waited + 1))
    sleep 1
  done
  if [ "${guard[0]}" = --only-if-op-gen ]; then
    echo "  ~ agmsgd is turned on; starting the updated version"
  else
    echo "  ~ agmsgd was running before the update; starting the updated version"
  fi
  # A transient lock contention (another agmsg command or install holds
  # the install operation lock right now) is worth one more try after a
  # short wait -- the op_gen is unchanged (the guarded UPDATE never
  # applied when the lock itself could not be acquired, so nothing about
  # the install moved between attempts) -- but a permanent failure (no
  # usable Node, a bind failure, ...) is not: retrying it immediately
  # would only repeat the same error.
  local start_output start_rc=0
  start_output="$(bash "$skill/scripts/daemon.sh" start ${guard[@]+"${guard[@]}"} 2>&1)" || start_rc=$?
  if [ "$start_rc" -ne 0 ]; then
    case "$start_output" in
      *"could not acquire the install operation lock"*)
        printf '%s\n' "$start_output" >&2
        echo "  ~ the install operation lock was busy; trying once more" >&2
        sleep 2
        start_rc=0
        start_output="$(bash "$skill/scripts/daemon.sh" start ${guard[@]+"${guard[@]}"} 2>&1)" || start_rc=$?
        ;;
      *"did not become ready in time"*)
        # The old agmsgd can still be on its way out when the first start gives up (a slow
        # stop): one more start, after waiting out a record that still says "stopping".
        printf '%s\n' "$start_output" >&2
        echo "  ~ agmsgd was not ready in time (the previous one may have been shutting down)" >&2
        stopping_waited=0
        while [ "$stopping_waited" -lt 30 ]; do
          state="$(sqlite3 "$db" "SELECT state FROM daemon_owner;" 2>/dev/null || true)"
          [ "$state" = stopping ] || break
          stopping_waited=$((stopping_waited + 1))
          sleep 1
        done
        # The first start already wrote its own intent (op_gen + 1, set_by "start:<token>") before it
        # waited, so the original guard can no longer match and would be skipped as "changed". Retry
        # only while that intent still stands untouched (on, the next generation, written by a
        # guarded start): guarded at that generation, so a stop, a disable or another start made in
        # between still wins. Otherwise keep the first attempt's failure, which is then reported.
        intent_now="$(agmsg_daemon_intent_read "$db" 5000 "COALESCE(desired, '') || '|' || op_gen || '|' || COALESCE(set_by, '')")" || intent_now="unreadable"
        case "$intent_now" in
          on\|"$((op_gen + 1))"\|start:*)
            echo "  ~ trying once more" >&2
            start_rc=0
            start_output="$(bash "$skill/scripts/daemon.sh" start --only-if-op-gen "$((op_gen + 1))" 2>&1)" || start_rc=$?
            ;;
          unreadable) echo "  ~ agmsgd's record could not be read; not trying again" >&2 ;;
          *) echo "  ~ agmsgd was changed meanwhile (stopped, turned off or started again); not trying again" >&2 ;;
        esac
        ;;
    esac
  fi
  printf '%s\n' "$start_output"
  # `start --only-if-op-gen` exits 0 both when it actually starts agmsgd
  # AND when it skips because the intent changed while it waited (the
  # exact guard that keeps a concurrent stop/disable from being undone,
  # scripts/daemon.sh's cmd_start) -- rc alone is not a positive
  # observation that agmsgd is actually up. Only its own "running" /
  # "already running" lines confirm that; anything else (including the
  # guarded-skip line) must leave an existing down record as it is.
  case "$start_output" in
    *'agmsg daemon start: running'*|*'agmsg daemon start: already running'*)
      start_rc=0
      ;;
    *)
      [ "$start_rc" -ne 0 ] || start_rc=3
      ;;
  esac
  if [ "$start_rc" -eq 0 ]; then
    # A later run (another --update, or a manual `agmsg daemon start`)
    # may be recovering from an EARLIER failed attempt; this success
    # clears that stale record. The root that matters here is the one
    # inside the install being updated ($skill), never this installer
    # script's own location (can be a world away: an npx tarball, this
    # dev repo, ...). AGMSG_DOWN_NOTICE_ROOT, not a re-source of a
    # different copy of the file: #1928 added this script's own top-level
    # `. "$SCRIPT_DIR/scripts/lib/down-notice.sh"`, which sets the file's
    # include guard before this ever runs, so a later `. "$skill/..."`
    # would be a silent no-op (the file's own top-level sourcing wins,
    # and `_AGMSG_DOWN_NOTICE_ROOT` stays whatever IT resolved to) even
    # from inside this subshell, which inherits that guard like any other
    # variable. The override is the same convention this file already
    # uses a few lines below for `state`.
    AGMSG_DOWN_NOTICE_ROOT="$skill" down_notice_clear agmsgd || true
  elif [ "$start_rc" -eq 3 ]; then
    : # guarded skip: desired/op_gen changed while waiting; nothing to report or record here
  else
    echo "  ! agmsgd did not start after the update; run: bash $(printf '%q' "$skill/scripts/agmsg") daemon start" >&2
    # This was the installer's one restart attempt (decision 11-04,
    # S01/S14): record it so it is not only a line in this terminal --
    # `agmsg doctor`, `agmsg daemon status`, and the next session-start
    # all surface it, so the enabled intent stays visibly recoverable
    # even once this terminal is gone. The recorded command names THIS
    # install's own agmsg wrapper ($skill), not the bare word "agmsg" --
    # a --cmd side install must recover itself, not whichever install
    # happens to own that name on PATH (same reasoning as #1927). Quoted
    # with single quotes (same scheme as lib/shquote.sh, inlined rather
    # than sourced since this function runs before this script is known
    # to be the up-to-date tree) -- down_notice_set now JSON-escapes free
    # text rather than rewriting it (#1929), so this would also survive
    # %q, but single quotes need no bash-version-dependent escaping of
    # their own and this recorded command is meant to actually be run,
    # not just read.
    agmsg_install_record_daemon_down "$skill" "agmsgd did not start after the update"
  fi
  rm -f "$skill/run/agmsgd-updating"
}

# Moves an install's run/ db/ teams/ ext-tools/ .trash/ out of the skills
# directory (scripts/lib/state-root.sh) and links them back. Codex watches
# ~/.agents/skills and rescans every skill about every 10 seconds while agmsg
# writes under it; writes through a symlinked directory are not reported.
#
# Called before the install operation begins. Whatever uses the files is stopped
# for the move and brought back by the existing update steps (sync engines:
# `sync restart` below; agmsgd: agmsg_install_stop_daemon here and
# agmsg_install_restart_daemon at the end). When the state
# cannot be moved, nothing is touched, one line names the install and the
# reason, and the install keeps working where it is.
#   $1 skill dir   $2 newline-separated teams with a running sync engine
# The same question agmsg_install_stop_daemon asks of the recorded owner:
# 0 = agmsgd is (still) starting, ready or stopping; 1 = confirmed not running
# (no record, no daemon table in an install older than agmsgd, or exactly one row
# that says none); 2 = unknown (unreadable, no row, several rows, another value).
agmsg_install_daemon_active() {   # <skill_dir>
  local db="$1/run/install.db" has row n state
  [ -f "$db" ] || return 1
  has="$(sqlite3 -cmd '.timeout 1000' "$db" "SELECT count(*) FROM sqlite_master WHERE name='daemon_owner';" 2>/dev/null)" || return 2
  case "${has%$'\r'}" in 0) return 1 ;; 1) ;; *) return 2 ;; esac
  # The table always holds exactly one row; anything else is not a record to trust.
  row="$(sqlite3 -cmd '.timeout 1000' "$db" "SELECT count(*) || '|' || coalesce(min(state), '') FROM daemon_owner;" 2>/dev/null)" || return 2
  row="${row%$'\r'}"
  n="${row%%|*}"
  state="${row#*|}"
  [ "$n" = 1 ] || return 2
  case "$state" in
    none) return 1 ;;
    ready|starting|stopping) return 0 ;;
  esac
  return 2
}

# The pid of <team>'s engine when it is ours to stop right now, judged by what is
# on the machine and asked afresh each time: the pidfile of this install names a
# live process whose command line is this install's engine script ending in
# "run --team <team>" (the comparison remote.sh's engine status makes, through
# the same compat functions), and the team has no systemd unit (a supervisor's
# engine is the supervisor's). Prints the pid and returns:
#   0 = that engine is running and is ours
#   1 = positively no engine of ours: no pidfile, no valid pid, the process is
#       gone, or its command line was read and is not the engine
#   2 = the team has a systemd unit: not ours to stop, not proof of anything
#   3 = unknown: the process is alive but its command line could not be read, or
#       an observation failed (the systemd probe that exists but errors, a pidfile
#       that is there and cannot be read)
agmsg_install_engine_owned_pid() {   # <skill_dir> <team>
  local skill="$1" team="$2" pid command load systemctl_bin="${AGMSG_SYSTEMCTL:-systemctl}" pidfile
  # Only a machine without systemctl is known to have no unit. A probe that is
  # there and fails (no user bus, no permission) or answers nothing readable is
  # not "no unit": a supervisor's engine has no pidfile of ours.
  if command -v "$systemctl_bin" >/dev/null 2>&1; then
    load="$("$systemctl_bin" --user show "agmsg-remote-sync-$team.service" -p LoadState 2>/dev/null)" || return 3
    case "$load" in
      *not-found*) ;;
      *LoadState=*) return 2 ;;
      *) return 3 ;;
    esac
  fi
  # An absent pidfile is "no engine"; one that is there and cannot be read is not.
  pidfile="$skill/run/remote-sync.$team.pid"
  [ -e "$pidfile" ] || [ -L "$pidfile" ] || return 1
  pid="$(cat "$pidfile" 2>/dev/null)" || return 3
  pid="${pid%$'\r'}"
  _agmsg_pid_valid "$pid" || return 1
  _agmsg_pid_alive_local "$pid" || return 1
  command="$(compat_get_cmdline "$pid" 2>/dev/null || true)"
  [ -n "$command" ] || return 3
  agmsg_cmdline_names_path "$command" "$skill/scripts/internal/remote-sync.mjs" || return 1
  case "$command" in *" run --team $team") ;; *) return 1 ;; esac
  printf '%s\n' "$pid"
}

# Stops the sync engine of <team> of the install that is on disk now. The installer
# cannot rely on the installed remote.sh to do it: releases up to 1.7.1 have no
# `sync stop`, so it does the stopping itself, under the same team lock `sync
# start` and `sync restart` take, so no engine is started or replaced while this
# runs.
#   0 = no engine of ours is running any more (there was none, or it was stopped
#       here and nothing took its place)
#   1 = it is running and could not be stopped, or a supervisor owns it, or it was
#       replaced: none of those is proof of stopped.
# Ownership is asked again before EACH signal, so a pid that was reused after the
# engine left is never signalled: TERM, up to about five seconds for it to leave,
# then (only if the same engine still runs) KILL, up to five more. The pidfile is
# removed only if it still names the process that was stopped.
agmsg_install_engine_stop() {   # <skill_dir> <team>
  local skill="$1" team="$2"
  (
    # shellcheck disable=SC1091
    . "$SCRIPT_DIR/scripts/lib/registry-lock.sh" || exit 1
    # shellcheck disable=SC1091
    . "$SCRIPT_DIR/scripts/lib/compat.sh" || exit 1
    # shellcheck disable=SC1091
    . "$SCRIPT_DIR/scripts/lib/instance-id.sh" || exit 1
    agmsg_lock_acquire "$skill/teams/$team" || exit 1
    rc=1
    _agmsg_install_engine_stop_locked "$skill" "$team" && rc=0
    agmsg_lock_release
    exit "$rc"
  )
}

_agmsg_install_engine_stop_locked() {   # <skill_dir> <team>
  local skill="$1" team="$2" pid current signal attempt rc=0
  pid="$(agmsg_install_engine_owned_pid "$skill" "$team")" || rc=$?
  case "$rc" in 0) ;; 1) return 0 ;; *) return 1 ;; esac
  for signal in TERM KILL; do
    rc=0
    current="$(agmsg_install_engine_owned_pid "$skill" "$team")" || rc=$?
    [ "$rc" -eq 0 ] || break
    [ "$current" = "$pid" ] || return 1
    [ "$signal" != KILL ] || echo "  ~ the sync engine for '$team' (pid $pid) did not exit within 5 s after TERM; stopping it with KILL"
    kill "-$signal" "$pid" 2>/dev/null || true
    attempt=0
    while [ "$attempt" -lt 100 ]; do
      agmsg_install_pid_gone "$pid" && break 2
      attempt=$((attempt + 1))
      sleep 0.05
    done
  done
  agmsg_install_pid_gone "$pid" || return 1
  # Gone is not enough: it has to be positively "no engine of ours" now. An
  # engine that took its place, a supervisor, or something that cannot be read
  # leaves the state where it is and the pidfile alone.
  rc=0
  agmsg_install_engine_owned_pid "$skill" "$team" >/dev/null || rc=$?
  [ "$rc" -eq 1 ] || return 1
  [ "$(cat "$skill/run/remote-sync.$team.pid" 2>/dev/null || true)" != "$pid" ] || rm -f "$skill/run/remote-sync.$team.pid"
  echo "  ~ stopped the sync engine for '$team' (pid $pid); the update starts it again"
  return 0
}

# A state that stays where Codex watches is shown where a person already looks
# (agmsg status, doctor, the start of a session), not only in this run's output.
# The record is cleared once the state has moved.
# AGMSG_UPDATE_STEP names the step an update is in, from "Updating ..." to its
# first progress line. When the script ends with a non-zero status while a step is
# named, one line says which step and the status. This is an exit trap, so it
# changes nothing about how or where the update ends: errexit, `exit 1` and every
# return keep their own status, and nothing here is part of a condition.
AGMSG_UPDATE_STEP=""
# Set to 1 by agmsg_install_stop_daemon when this update stops a running agmsgd. That function can
# run more than once in one update (the state move calls it first), so it only ever sets 1; the
# restart at the end reads it. A shell variable of this one run, so nothing outlives the update.
AGMSG_DAEMON_STOPPED_BY_UPDATE=0
agmsg_install_update_exit_note() {   # <exit status>
  [ "$1" -ne 0 ] && [ "$1" -ne 130 ] && [ "$1" -ne 143 ] || return 0
  [ -n "$AGMSG_UPDATE_STEP" ] || return 0
  # Best effort: this runs in the EXIT trap under errexit, and a failed write (stderr
  # closed, a full disk) must not end the trap before the cleanup that follows it or
  # change the status the script is exiting with.
  echo "  ! update stopped at: $AGMSG_UPDATE_STEP (exit status $1)" >&2 || true
}

agmsg_install_state_notice() {   # <skill_dir> <reason>
  AGMSG_DOWN_NOTICE_ROOT="$1" down_notice_set state degraded \
    "the state of '${1##*/}' is still in $1, a directory Codex watches (not moved: $2)" \
    "$(agmsg_update_command "$1") (the next update tries the move again)" || true
}

agmsg_install_move_state() {
  local skill="$1" teams="$2" root name part moved_any=false need=false team
  name="${skill##*/}"
  root="$(agmsg_state_root "$skill" "$AGENTS_DIR")"
  for part in $AGMSG_STATE_PARTS; do
    [ -L "$skill/$part" ] || need=true
    if [ -d "$skill/$part" ] && [ ! -L "$skill/$part" ]; then moved_any=true; fi
  done
  if [ "$need" = false ]; then
    # Already linked: only record who owns the root and where it is.
    local linked
    linked="$(readlink "$skill/run" 2>/dev/null)"
    case "$linked" in /*/run) root="${linked%/run}" ;; esac
    agmsg_state_adopt "$skill" "$root" || true
    AGMSG_DOWN_NOTICE_ROOT="$skill" down_notice_clear state || true
    [ ! -f "$skill/.agmsg" ] || agmsg_state_marker_write "$skill" || true
    return 0
  fi
  if ! agmsg_state_preflight "$skill" "$root"; then
    echo "  ! state of '$name' is not moved; it keeps working in place (Codex rescans its skills on writes there)" >&2
    agmsg_install_state_notice "$skill" "${AGMSG_STATE_REASON:-the target could not be prepared}"
    [ ! -f "$skill/.agmsg" ] || agmsg_state_marker_write "$skill" || true
    return 0
  fi
  if [ "$moved_any" = true ]; then
    # The caller holds the install operation lock (and has refused on an
    # unfinished operation record) from before this point to the end of the update.
    echo "  ~ moving the state of '$name' to $root (a link stays in $skill)"
    # Same stop the update uses before replacing scripts: the intent stays on, so
    # the update's own restart at the end brings agmsgd back. The move only goes
    # on when every writer is positively stopped; otherwise what was stopped is
    # started again and the state stays where it is.
    local stopped="" stop_failed=""
    agmsg_install_stop_daemon "$skill"
    local active=0
    agmsg_install_daemon_active "$skill" || active=$?
    if [ "$active" = 0 ]; then
      stop_failed="agmsgd did not confirm that it stopped"
    elif [ "$active" = 2 ]; then
      stop_failed="the state of agmsgd in $skill/run/install.db cannot be read"
    else
      while IFS= read -r team; do
        [ -n "$team" ] || continue
        if agmsg_install_engine_stop "$skill" "$team"; then
          stopped="$stopped
$team"
        else
          stop_failed="the sync engine for '$team' could not be stopped"
          break
        fi
      done <<< "$teams"
    fi
    if [ -n "$stop_failed" ]; then
      # shellcheck disable=SC2034  # read by agmsg_state_marker_write
      AGMSG_STATE_REASON="$stop_failed"
      echo "  ! state of '$name' is not moved: $stop_failed; it keeps working in place (Codex rescans its skills on writes there)" >&2
      agmsg_install_state_notice "$skill" "$stop_failed"
      # An update goes on from here and starts agmsgd and the engines it found
      # running itself once the new files and the completion record are in
      # place; starting them now would run the old scripts against a record that
      # is aside. Anything else (a plain install) puts back what it stopped.
      if [ "$UPDATE_ONLY" != true ]; then
        agmsg_install_restart_daemon "$skill"
        while IFS= read -r team; do
          [ -n "$team" ] || continue
          bash "$skill/scripts/remote.sh" sync restart "$team" >/dev/null 2>&1 \
            || echo "  ! could not restart the sync engine for '$team'; run: bash $(printf '%q' "$skill/scripts/remote.sh") sync restart $team" >&2
        done <<< "$stopped"
      fi
      [ ! -f "$skill/.agmsg" ] || agmsg_state_marker_write "$skill" || true
      return 0
    fi
  fi
  # The install operation lock (.install-op/lock.db, in the install directory,
  # which this move never touches) is already held by the caller from before the
  # checks above, so no other install, update or uninstall runs while run/ is
  # renamed and linked.
  local link_ok=false
  agmsg_state_link "$skill" "$root" && link_ok=true
  if [ "$link_ok" != true ]; then
    echo "  ! the state of '$name' was only partly moved; fix the lines above, then run the update again" >&2
    agmsg_install_state_notice "$skill" "the move stopped part way"
  else
    AGMSG_DOWN_NOTICE_ROOT="$skill" down_notice_clear state || true
  fi
  [ ! -f "$skill/.agmsg" ] || agmsg_state_marker_write "$skill" || true
  return 0
}

agmsg_install_restart_guidance() {
  echo '  Next: finish your current work, then close and reopen each running agent.'
  echo '    Resume the same conversation and run your messaging skill with actas <existing-agent-name> to refresh its destination.'
  printf '    Check notice delivery from that session with: bash %q status <type> <project>\n' "$SKILL_DIR/scripts/delivery.sh"
  printf '    If you use agmsgd, check it with: bash %q daemon status\n' "$SKILL_DIR/scripts/agmsg"
  echo '    An update starts an enabled agmsgd again by itself; if status still says it is stopped, run agmsg daemon start.'
  echo '    This installation does not register agmsgd to start at login or switch existing sessions automatically.'
}

# The running agent may still have the pre-update skill in its context.
agmsg_install_update_reading_hint() {   # <skill_dir> <release version>
  case "$2" in
    *-*)
      # A prerelease has no CHANGELOG.md section (cut-release.sh leaves the file alone for one).
      printf 'agmsg was updated to %s, a prerelease. This session still has the old skill loaded. Re-read "%s/SKILL.md". CHANGELOG.md has no section for a prerelease: its release notes, if any, are on the GitHub release for the tag v%s (https://github.com/fujibee/agmsg/releases/tag/v%s); tell the user what changed from them, or say there are none.\n' "$2" "$1" "$2" "$2" ;;
    *)
      printf 'agmsg was updated to %s. This session still has the old skill loaded. Re-read "%s/SKILL.md", read the %s section of "%s/CHANGELOG.md", and tell the user what changed and which settings it recommends.\n' "$2" "$1" "$2" "$1" ;;
  esac
}

# One line after an update when a team of this install is still bound by an agmsg 1.9 cloud address
# (`https://sync.<domain>/t/<secret>`), which the 1.10 service no longer serves: one command moves
# them all, with at most one approval for this machine. A grep over the team configs, nothing else.
agmsg_install_reapprove_hint() {   # <skill_dir>
  local f found=0
  for f in "$1"/teams/*/config.json; do
    grep -qsE '"endpoint"[[:space:]]*:[[:space:]]*"https://sync\.([a-z0-9-]+\.)?agmsg\.cloud/t/' "$f" || continue
    # A disconnected binding is not moved by reapprove --all.
    grep -qsE '"disconnected_at"[[:space:]]*:[[:space:]]*"' "$f" && continue
    found=1; break
  done
  [ "$found" -eq 1 ] || return 0
  printf '    Teams synced through agmsg cloud need this machine approved once on the new service; one command moves them all: bash %q reapprove --all\n' "$1/scripts/remote.sh"
}

# One line asking for a GitHub star, for a person at a terminal only, so no agent takes it as
# something to do. Not printed when stdout is not a terminal (most agent shell tools, scripts,
# CI), nor when an agent's own session marker is set: some agent shell tools run commands on a
# pty, so the terminal check alone does not tell a person from an agent. The markers are the
# built-in types' detect= names plus CLAUDECODE. A fresh install shows it; an update shows it
# once per install, remembered in run/star-ask-shown.
agmsg_install_star_ask() {   # <skill_dir> <fresh|update>
  [ -t 1 ] || return 0
  local rec="$1/run/star-ask-shown" line v _agmsg_star_toks
  [ "$2" != update ] || [ ! -e "$rec" ] || return 0
  [ -z "${CLAUDECODE:-}" ] || return 0
  while IFS= read -r line; do
    read -ra _agmsg_star_toks <<<"${line#*=}"
    for v in "${_agmsg_star_toks[@]}"; do
      case "$v" in explicit|*[!A-Za-z0-9_]*) continue ;; esac
      [ -z "${!v:-}" ] || return 0
    done
  done < <(grep -hE '^detect=' "$1"/scripts/drivers/types/*/type.conf 2>/dev/null || true)
  echo "  Enjoying agmsg? A star on GitHub helps: https://github.com/fujibee/agmsg"
  { mkdir -p "$1/run" && : > "$rec"; } 2>/dev/null || true
}

# One line pointing at agmsgd, only while it is off. Never turns it on. Kept in
# one place so the wording, and later a different default, change here only.
agmsg_install_daemon_hint() {   # <skill_dir>
  local skill="$1" desired="" rc=0
  desired="$(agmsg_daemon_intent_read "$skill/run/install.db" 5000 desired)" || rc=$?
  # No record yet (a fresh install) is off. A record that could not be read is not: no hint then.
  [ "$rc" -ne 2 ] || return 0
  [ "$desired" != on ] || return 0
  printf '    agmsgd (beta) delivers notices to Claude Code and Codex sessions directly. Turn it on with: bash %q daemon enable\n' "$skill/scripts/agmsg"
}

# --- Defaults ---
CMD_NAME=""
UPDATE_ONLY=false
RECOVER_ID=""
INTERACTIVE=true
INSTALL_LOCATOR=""  # --locator <id>: the backup locator a rebuilt Duet container finds its backup by
INSTALL_TERMINAL_NAME=""  # --terminal <name>: record this install as running on that host terminal
AGENT_TYPE=""  # claude-code, codex, gemini, antigravity — passed via --agent-type, or empty for auto/default

# The registry derives this list from eligible manifests with template= keys.
# It is shared by fresh install, --update selection, and --update re-detection;
# adding a templated type therefore cannot silently fall back to the wrong flavor.

# A relative scripts/ path is safe to use as a trash destination component
# only if it cannot resolve outside the tree it was found in: no embedded
# newline (see the NUL-delimited note below), no ".." component anywhere,
# no leading "/". Shared by both functions below -- the same escape a mv
# target is exposed to is the one an rm target was.
agmsg_scripts_rel_is_safe() {
  case "$1" in
    ""|*$'\n'*|..|../*|*/../*|*/..|/*) return 1 ;;
  esac
  return 0
}

# Before `cp -R` (used at both call sites below) overwrites $dest with
# $src, back up any file it is about to change -- i.e. present in both
# trees with DIFFERENT content -- into $trash_root, keyed by its relative
# path. `cp -R` only ever adds or overwrites; a file a user (or their
# agent) had edited in place under scripts/ was overwritten with no record
# of what was there before, silently, mid-upgrade, with nobody reading the
# output. This runs against the WHOLE src tree, drivers/ included: backing
# a file up never removes it or changes whether it loads, so #1249's
# contract (a user-added driver directory must survive an update) is
# untouched by this step -- that contract is only about the prune below.
# Identical content is skipped so an ordinary upgrade doesn't fill .trash/
# with copies of files nobody touched.
#
# One cksum in each tree, over the same shipped relative names, finds the
# changed files, and one tar pipe copies them: a handful of process starts for
# the whole tree. The loop below (a cmp for every shipped file, then a mkdir and
# a cp for each changed one) is kept as the way when anything here does not
# add up; on Windows its ~500 starts made an update pause agmsg for about ten
# minutes. cksum's output is fixed by POSIX ("<crc> <size> <name>"), and the
# names in it are relative names this release ships, so it reads the same with
# any version, language or install path (diff's sentences do not: GNU diff 3.10
# puts a path with a space or a backslash in quotes). A file counts as unchanged
# only when both its CRC and its size match.
agmsg_stage_overwrite_backups() {
  local src="$1" dest="$2" trash_root="$3"
  local entry rel line n=0 i=0 dirs="" fast=1 src_sums="" dest_sums="" s_line d_line
  local -a names=() rels=() linked=() s_lines=() d_lines=()
  [ -d "$dest" ] || return 0
  while IFS= read -r -d '' entry; do
    rel="${entry#./}"
    agmsg_scripts_rel_is_safe "$rel" || continue
    [ -f "$src/$rel" ] && [ ! -L "$src/$rel" ] && [ -f "$dest/$rel" ] || continue
    # cksum may escape a name with a backslash; none is shipped, so take the
    # slow way if one ever is, rather than read an escaped name.
    case "$rel" in *\\*) fast=0 ;; esac
    names+=("$rel")
  done < <(cd "$src" && find . -type f -print0)
  [ "${#names[@]}" -gt 0 ] || return 0
  if [ "$fast" -eq 1 ]; then
    src_sums="$(cd "$src" && LC_ALL=C cksum -- "${names[@]}" 2>/dev/null)" || fast=0
  fi
  if [ "$fast" -eq 1 ]; then
    dest_sums="$(cd "$dest" && LC_ALL=C cksum -- "${names[@]}" 2>/dev/null)" || fast=0
  fi
  if [ "$fast" -eq 1 ]; then
    while IFS= read -r line; do s_lines+=("$line"); done <<< "$src_sums"
    while IFS= read -r line; do d_lines+=("$line"); done <<< "$dest_sums"
    [ "${#s_lines[@]}" -eq "${#names[@]}" ] && [ "${#d_lines[@]}" -eq "${#names[@]}" ] || fast=0
  fi
  if [ "$fast" -eq 1 ]; then
    while [ "$i" -lt "${#names[@]}" ]; do
      rel="${names[$i]}"; s_line="${s_lines[$i]}"; d_line="${d_lines[$i]}"
      i=$((i + 1))
      # Each line must name the file it stands for, in order, after a CRC and a
      # size; anything else and the whole tree takes the slow way.
      case "$s_line" in [0-9]*" "[0-9]*" $rel") ;; *) fast=0; break ;; esac
      case "$d_line" in [0-9]*" "[0-9]*" $rel") ;; *) fast=0; break ;; esac
      [ "$s_line" = "$d_line" ] && continue
      # An installed file that is a link is copied by cp -p, which saves what it
      # points at (tar would save the link, and the copy that follows writes
      # through it, so the backup would point at the overwritten file).
      if [ -L "$dest/$rel" ]; then linked+=("$rel"); else rels+=("$rel"); fi
      case "$rel" in */*) dirs="$dirs
$trash_root/${rel%/*}" ;; esac
    done
  fi
  if [ "$fast" -eq 1 ]; then
    [ "${#rels[@]}" -gt 0 ] || [ "${#linked[@]}" -gt 0 ] || return 0
    agmsg_install_op_require || return 1
    mkdir -p "$trash_root" || return 1
    if [ -n "$dirs" ]; then
      local -a dir_list=()
      while IFS= read -r line; do [ -n "$line" ] && dir_list+=("$line"); done <<< "$dirs"
      mkdir -p "${dir_list[@]}"
    fi
    agmsg_install_op_require || return 1
    if [ "${#rels[@]}" -gt 0 ]; then
      # o: the backup belongs to whoever runs the update. Restoring the archived owners
      # fails for every file when root may not change owners (some containers).
      if ( cd "$dest" && tar cf - -- "${rels[@]}" ) | ( cd "$trash_root" && tar xpof - ); then
        AGMSG_TRASH_COUNT=$((AGMSG_TRASH_COUNT + ${#rels[@]}))
      else
        # tar failed: copy them one by one, as the loop below does
        linked+=("${rels[@]}")
      fi
    fi
    if [ "${#linked[@]}" -gt 0 ]; then
      for rel in "${linked[@]}"; do
        agmsg_install_op_require || return 1
        cp -p "$dest/$rel" "$trash_root/$rel"
        agmsg_install_op_require || return 1
        n=$((n + 1))
      done
    fi
    agmsg_install_op_require || return 1
    AGMSG_TRASH_COUNT=$((AGMSG_TRASH_COUNT + n))
    return 0
  fi
  for rel in "${names[@]}"; do
    cmp -s "$src/$rel" "$dest/$rel" && continue
    agmsg_install_op_require || return 1
    mkdir -p "$(dirname "$trash_root/$rel")"
    agmsg_install_op_require || return 1
    cp -p "$dest/$rel" "$trash_root/$rel"
    agmsg_install_op_require || return 1
    AGMSG_TRASH_COUNT=$((AGMSG_TRASH_COUNT + 1))
  done
}

# After `cp -R`: move any file under $dest that $src does not ship into
# $trash_root instead of deleting it, so a wrong "not shipped anymore"
# judgment (this function's own past mistake, or a future one) is a mv, not
# data loss. Every prior release that dropped a file needed its own
# one-off `rm -f` here (rearm.sh in 1.3.2/#1321, the Antigravity resume
# helper's move) -- that hand-maintenance is what this generalizes. One of
# those leftovers (rearm.sh) was run by hand after it had already been
# removed from the release and behaved like the retired tool it used to
# be, not like the current procedure.
#
# Scoped to exclude scripts/drivers/ entirely: that tree is the driver
# discovery surface (ADR 0002, scripts/lib/driver-registry.sh), and #1249
# already established -- with a test -- that a user-added driver directory
# there must survive an update even though it ships nothing this release
# knows about (it stays untrusted/unloaded until the user opts in, but it is
# not deleted). Nothing else under scripts/ has a comparable drop-in
# contract, so everywhere else is safe to move against the release's own
# file list. (The backup step above still covers drivers/'s own shipped
# files -- only the "not shipped anymore" judgment excludes that tree.)
#
# NUL-delimited throughout, not newline-delimited: a `find | while read`
# split on newline lets an embedded newline in a filename forge a second,
# fake "line". A file at scripts/<name-containing-LF>../ext-tools/<team>/
# <name>.secret would, read back newline-split, produce a second entry that
# reads as the literal relative path ../ext-tools/<team>/<name>.secret --
# which resolves OUTSIDE scripts/, onto a real secret this function must
# never touch. Same shape as the jev adapter's curl-config parser fixed the
# same night: a line-delimited format fed a value from outside the format
# can smuggle an extra line. `-print0` / `read -d ''` keeps one filesystem
# entry as one value, embedded newline and all, so it can never be split.
# NUL-safety on its own is still only a delimiter fix, not a check on what
# the delimiter protects, so `$rel` is also validated immediately before the
# `mv` that acts on it -- not merely before the membership compare -- and
# anything with `..`, a leading `/`, or an embedded newline is left alone
# and named on stderr instead of being moved.
agmsg_prune_removed_scripts() {
  local src="$1" dest="$2" trash_root="$3"
  local entry rel s found
  local -a shipped=()
  while IFS= read -r -d '' entry; do
    shipped+=("${entry#./}")
  done < <(cd "$src" && find . -type f -print0)
  while IFS= read -r -d '' entry; do
    rel="${entry#./}"
    [ -n "$rel" ] || continue
    case "$rel" in drivers/*) continue ;; esac
    if ! agmsg_scripts_rel_is_safe "$rel"; then
      echo "    ! not moving -- suspicious scripts/ entry: $rel" >&2
      continue
    fi
    found=""
    for s in "${shipped[@]}"; do
      if [ "$s" = "$rel" ]; then
        found=1
        break
      fi
    done
    if [ -z "$found" ]; then
      echo "    - moving to .trash/ (no longer shipped): scripts/$rel"
      agmsg_install_op_require || return 1
      mkdir -p "$(dirname "$trash_root/$rel")"
      agmsg_install_op_require || return 1
      mv "$dest/$rel" "$trash_root/$rel"
      agmsg_install_op_require || return 1
      AGMSG_TRASH_COUNT=$((AGMSG_TRASH_COUNT + 1))
    fi
  done < <(cd "$dest" && find . -type f -print0)
}

# One generation of .trash/ -- cleared at the start of the update/install
# that is about to populate it, so a mistake from two upgrades ago cannot
# still be sitting there when this one is trying to be readable. $trash_root
# must be a sibling of scripts/ (as both call sites pass it), never inside
# it -- a .trash/ nested under scripts/ would have its OWN prior contents
# picked up by the very next prune as "not shipped".
agmsg_reset_trash() {
  local dir="$1"
  agmsg_install_op_require || return 1
  # .trash may be a link to the state kept outside the skills directory: empty
  # what it points at and keep the link.
  if [ -L "$dir" ]; then dir="$(readlink "$dir")"; fi
  rm -rf "$dir"
  agmsg_install_op_require || return 1
  mkdir -p "$dir" || { echo "  ! could not recreate the trash directory $dir (mkdir rc=$?)" >&2; return 1; }
  agmsg_install_op_require
}

# Begin one install transaction before its first file change. The lock stays
# held through all rendering, script changes, VERSION writes, and setup work;
# the completion manifest is published only by the matching finish call.
# A crash before finish leaves .prev as the last known-good state.
#
# Requires (globals the caller must already have set): SCRIPT_DIR, SKILL_DIR,
# INSTALLED_VERSION.
agmsg_install_operation_exit() {
  local rc=$?
  agmsg_install_update_exit_note "$rc" || true
  if [ "${AGMSG_INSTALL_OP_ACTIVE:-false}" = true ]; then
    agmsg_install_op_unlock
    AGMSG_INSTALL_OP_ACTIVE=false
  fi
}

agmsg_install_write_recovery_helper() {
  local helper="$SKILL_DIR/run/install-op-recovery.sh" temp
  agmsg_install_op_require || return 1
  temp="$(mktemp "$SKILL_DIR/run/.install-op-recovery.XXXXXX")" || {
    echo "  ! recovery helper: mktemp failed in $SKILL_DIR/run (rc=$?)" >&2
    return 1
  }
  if ! cat "$SCRIPT_DIR/scripts/lib/codex-config.sh" "$SCRIPT_DIR/scripts/lib/sqlite-crlf.sh" "$SCRIPT_DIR/scripts/lib/sqlpath.sh" \
      "$SCRIPT_DIR/scripts/lib/sqlite-output.sh" "$SCRIPT_DIR/scripts/lib/install-op-lock.sh" "$SCRIPT_DIR/scripts/lib/state-root.sh" > "$temp"; then
    echo "  ! recovery helper: could not assemble $temp from $SCRIPT_DIR/scripts/lib" >&2
    rm -f "$temp"
    return 1
  fi
  if ! chmod 600 "$temp"; then
    echo "  ! recovery helper: chmod 600 failed on $temp" >&2
    rm -f "$temp"
    return 1
  fi
  agmsg_install_op_require || { rm -f "$temp"; return 1; }
  if ! mv -f "$temp" "$helper"; then
    echo "  ! recovery helper: could not move $temp to $helper" >&2
    rm -f "$temp"
    return 1
  fi
  agmsg_install_op_require
}

agmsg_install_operation_begin() {
  local manifest="$SKILL_DIR/run/install-manifest.json"
  local lock_db="$SKILL_DIR/.install-op/lock.db"
  local install_db="$SKILL_DIR/run/install.db"

  mkdir -p "$SKILL_DIR/run"
  if ! agmsg_install_op_lock "$lock_db"; then
    echo "  ! could not take the install operation lock: ${AGMSG_INSTALL_OP_LOCK_FAILURE_REASON:-unknown lock handshake failure}" >&2
    return 1
  fi
  AGMSG_INSTALL_OP_ACTIVE=true
  trap 'agmsg_install_operation_exit' EXIT
  if ! agmsg_install_op_legacy_lock_hold "$SKILL_DIR"; then
    echo "  ! another agmsg install or update is running (it holds the old-layout lock $SKILL_DIR/run/install-op.lock.db); nothing was changed. Run this again after it finishes." >&2
    return 1
  fi
  trap 'agmsg_install_op_handle_signal INT' INT
  trap 'agmsg_install_op_handle_signal TERM' TERM

  agmsg_install_op_require || return 1

  local pending="$SKILL_DIR/run/install-op-incomplete.json"
  local recovery_prefix operation_mode=install
  recovery_prefix="bash $(printf '%q' "$SCRIPT_DIR/install.sh") --cmd $(printf '%q' "$CMD_NAME")"
  if [ "$UPDATE_ONLY" = true ]; then
    operation_mode=update
    recovery_prefix="$recovery_prefix --update"
  fi
  recovery_prefix="$recovery_prefix --recover"
  if [ -n "$RECOVER_ID" ]; then
    agmsg_install_op_pending_recover "$pending" "$RECOVER_ID" install "$operation_mode" || return 1
    RECOVER_ID=""
  elif [ -e "$pending" ] || [ -L "$pending" ]; then
    agmsg_install_op_pending_refuse "$pending" "$recovery_prefix" install "$operation_mode"
    return 1
  fi

  AGMSG_INSTALL_OP_MARKER="$pending"
  agmsg_install_op_pending_begin "$pending" install "$SKILL_DIR" "" "$operation_mode" || {
    echo "  ! could not record the incomplete-operation marker: $pending" >&2
    return 1
  }

  if [ "${UPDATE_ONLY:-false}" = true ] && [ ! -f "$SKILL_DIR/.agmsg" ]; then
    echo "  ! the selected installation was removed before the update could acquire its lock" >&2
    return 1
  fi

  # Validate the prior generation before making any installation change. A
  # first install is generation 1 only when neither completion file exists.
  if ! AGMSG_INSTALL_GEN="$(agmsg_install_manifest_next_gen "$manifest")"; then
    echo "  ! could not read the generation of the install manifest: $manifest" >&2
    return 1
  fi
  agmsg_install_op_require || return 1
  AGMSG_INSTALL_ID="$(agmsg_install_db_ensure_meta "$install_db")" || {
    echo "  ! could not read or create install.db's meta row: $install_db" >&2
    return 1
  }
  agmsg_install_op_require || return 1
  if [ -z "$AGMSG_INSTALL_ID" ]; then
    echo "  ! could not read or create install.db's meta row" >&2
    return 1
  fi
  if ! agmsg_install_db_apply_schema "$install_db" "$SCRIPT_DIR/scripts/daemon/schema.sql"; then
    echo "  ! could not apply the daemon schema to install.db" >&2
    return 1
  fi
  agmsg_install_op_require || return 1
  if ! agmsg_install_manifest_rotate_prev "$manifest"; then
    echo "  ! could not move the previous completion record aside" >&2
    return 1
  fi
  agmsg_install_op_require || return 1
  AGMSG_INSTALL_MANIFEST="$manifest"
  return 0
}

agmsg_install_operation_finish() {
  if [ -z "${AGMSG_INSTALL_BOOTSTRAP_VERSION:-}" ]; then
    echo "  ! the installed bootstrap version was not verified; refusing to write a completion record" >&2
    return 1
  fi
  agmsg_install_op_require || return 1
  if ! agmsg_install_manifest_write \
      "$SKILL_DIR/scripts" "$AGMSG_INSTALL_MANIFEST" "$INSTALLED_VERSION" \
      "$AGMSG_INSTALL_ID" "$AGMSG_INSTALL_GEN" "$AGMSG_INSTALL_BOOTSTRAP_VERSION"; then
    echo "  ! could not write the new completion record; the previous install stays in place (see .prev)" >&2
    return 1
  fi
  agmsg_install_op_require || return 1
  agmsg_install_op_pending_complete "$AGMSG_INSTALL_OP_MARKER" "$AGMSG_INSTALL_OP_ID" || {
    echo "  ! could not clear the completed-operation record; later changes are blocked pending recovery" >&2
    return 1
  }
  trap - EXIT
  trap - INT TERM
  agmsg_install_op_unlock
  AGMSG_INSTALL_OP_ACTIVE=false
  unset AGMSG_INSTALL_ID AGMSG_INSTALL_GEN AGMSG_INSTALL_MANIFEST AGMSG_INSTALL_BOOTSTRAP_VERSION AGMSG_INSTALL_OP_ID AGMSG_INSTALL_OP_MARKER
  return 0
}

# The scripts/ copy runs inside the install transaction opened above. It does
# not acquire or release the lock, and it does not publish the completion
# manifest; the caller does that only after every install-side write is done.
#
# Requires (globals the caller must already have set): SCRIPT_DIR, SKILL_DIR,
# TRASH_DIR (agmsg_reset_trash already run on it), INSTALLED_VERSION, plus an
# active transaction from agmsg_install_operation_begin.
# Updates AGMSG_TRASH_COUNT via the existing backup/prune helpers, same as
# before this existed.
#
# Lock ordering (2026-09-29 design decision): registry lock -> this
# install operation lock -> team store lock, never the reverse. This
# function never acquires a registry or team-store lock itself, so it
# cannot invert that order on its own; it is documented here as the
# constraint any future caller that nests this inside one of those must not
# break.
agmsg_install_copy_scripts() {
  local stage_dir=""
  local daemon_files="agmsgd agmsgd-launch.sh"
  local f

  # Exclude the two rename-placed files from the bulk copy by giving cp -R a
  # PRIVATE STAGING COPY of scripts/ with those two removed, rather than
  # temporarily removing them from $SCRIPT_DIR itself. The first version of
  # this function did the latter -- hid them from $SCRIPT_DIR, restored them via
  # an EXIT trap -- and it was genuinely unsafe: $SCRIPT_DIR is the same,
  # SHARED, live checkout every install.sh invocation reads from, so a
  # second install run against it (even sequentially, one finishing before
  # the next starts) could observe the files gone if anything landed between
  # the hide and the restore. Measured: a two-install-in-a-row test hit
  # exactly this and failed to place scripts/daemon/agmsgd. The staging copy
  # never touches $SCRIPT_DIR at all, so there is nothing to race.
  #
  # agmsg_stage_overwrite_backups / agmsg_prune_removed_scripts still read
  # the REAL $SCRIPT_DIR/scripts (not the staging copy) for "what does this
  # release ship" -- they only ever READ that tree, never write it, and the
  # two daemon files genuinely ARE shipped (just placed a different way), so
  # excluding them from THAT membership list would wrongly trash a prior
  # install's copies of them.
  # Cleaned up explicitly at each exit point below, not via a RETURN trap:
  # a RETURN trap set inside this function does NOT clear itself when the
  # function returns -- it stays armed for the rest of the calling script
  # and fires again on the NEXT function return or `source` anywhere later,
  # by which point stage_dir (a local of THIS call) reads as empty in that
  # unrelated context. Measured directly: a trap set this way fired a
  # second time after an unrelated `source` command completed, well after
  # this function had already returned.
  stage_dir="$(mktemp -d)" || return 1

  if ! cp -R "$SCRIPT_DIR/scripts/." "$stage_dir/"; then
    rm -rf "$stage_dir" 2>/dev/null
    echo "  ! could not stage scripts/ for copying; the previous install stays in place (see .prev)" >&2
    return 1
  fi
  for f in $daemon_files; do
    rm -f "$stage_dir/daemon/$f"
  done

  local copy_rc=0
  # Backups and the staged copy are one scripts-copy phase. The following
  # prune phase rechecks the lock before it can remove anything from the target.
  agmsg_install_op_phase_begin || copy_rc=1
  if [ "$copy_rc" -eq 0 ]; then
    agmsg_stage_overwrite_backups "$SCRIPT_DIR/scripts" "$SKILL_DIR/scripts" "$TRASH_DIR" || copy_rc=1
  fi
  if [ "$copy_rc" -eq 0 ]; then
    agmsg_install_op_run_writer cp -R "$stage_dir/." "$SKILL_DIR/scripts/" || copy_rc=1
  fi
  agmsg_install_op_phase_end
  if [ "$copy_rc" -eq 0 ]; then
    agmsg_install_op_run_phase agmsg_prune_removed_scripts \
      "$SCRIPT_DIR/scripts" "$SKILL_DIR/scripts" "$TRASH_DIR" || copy_rc=1
  fi
  rm -rf "$stage_dir" 2>/dev/null

  if [ "$copy_rc" -ne 0 ]; then
    echo "  ! scripts/ copy failed; the previous install stays in place (see .prev)" >&2
    return 1
  fi

  agmsg_install_op_phase_begin || return 1
  mkdir -p "$SKILL_DIR/scripts/daemon" || return 1
  for f in $daemon_files; do
    if ! agmsg_install_place_daemon_file \
        "$SCRIPT_DIR/scripts/daemon/$f" "$SKILL_DIR/scripts/daemon/$f"; then
      echo "  ! could not place scripts/daemon/$f; the previous install stays in place (see .prev)" >&2
      return 1
    fi
  done
  agmsg_install_op_phase_end

  # agmsgd and agmsgd-launch.sh are a fixed-shape pair that must carry the
  # SAME bootstrap version (agmsgd beta) -- a mismatch
  # here means the two files this install just placed together are already
  # inconsistent with each other, which the manifest must never assert as a
  # single agreed value. Extracted by exact pattern from each file's own
  # embedded constant (see their own headers for why the pattern is pinned).
  local launch_bv entry_bv
  launch_bv="$(grep -m1 '^BOOTSTRAP_VERSION=' "$SKILL_DIR/scripts/daemon/agmsgd-launch.sh" 2>/dev/null | cut -d= -f2)"
  entry_bv="$(grep -m1 '^const BOOTSTRAP_VERSION = ' "$SKILL_DIR/scripts/daemon/agmsgd" 2>/dev/null | sed 's/^const BOOTSTRAP_VERSION = \([0-9]*\);*$/\1/')"
  if [ -z "$launch_bv" ] || [ -z "$entry_bv" ] || [ "$launch_bv" != "$entry_bv" ]; then
    echo "  ! agmsgd and agmsgd-launch.sh disagree on (or are missing) BOOTSTRAP_VERSION" >&2
    return 1
  fi
  AGMSG_INSTALL_BOOTSTRAP_VERSION="$launch_bv"
  return 0
}

agmsg_install_optional_copy() {
  cp "$@" 2>/dev/null || true
}

agmsg_install_optional_uninstaller_copy() {
  cp "$SCRIPT_DIR/uninstall.sh" "$SKILL_DIR/uninstall.sh" 2>/dev/null && \
    chmod +x "$SKILL_DIR/uninstall.sh" 2>/dev/null || true
}

agmsg_install_optional_codex_chmod() {
  chmod +x "$SKILL_DIR/scripts/drivers/types/codex/"*.sh 2>/dev/null || true
}

# Runs `codex-shim-install.sh sync` and shows what it did. A shim that was
# removed or put back is reported; a failure is shown with the command that
# repeats it, and never fails the install.
agmsg_install_sync_codex_shim() {
  local out
  [ -x "$CODEX_SHIM" ] || return 0
  if out="$(AGMSG_CODEX_SHIM_INSTALL_QUIET=1 "$CODEX_SHIM" sync 2>&1)"; then
    case "$out" in removed:*|installed:*) echo "  ~ Codex shim: $out" ;; esac
  else
    echo "  ! could not update the Codex shim: $out" >&2
    echo "    repeat with: $CODEX_SHIM sync" >&2
  fi
  return 0
}

agmsg_install_refresh_codex_shim() {
  env AGMSG_CODEX_SHIM_INSTALL_QUIET=1 AGMSG_CODEX_SHIM_FORCE="${CODEX_SHIM_FORCE:-}" \
      "$CODEX_SHIM" install >/dev/null
  return 0
}

agmsg_install_write_version() {
  printf '%s\n' "$INSTALLED_VERSION" > "$SKILL_DIR/VERSION"
}

agmsg_install_touch_marker_and_write_version() {
  agmsg_state_marker_write "$SKILL_DIR" || return 1
  agmsg_install_write_version
}

agmsg_remove_retired_terminal_skills() {
  local driver
  for driver in herdr plain tmux; do
    rm -f "$SKILL_DIR/scripts/drivers/terminals/$driver/SKILL.md"
  done
}

agmsg_install_place_daemon_file() {
  agmsg_atomic_place_file "$1" "$2" || return 1
  chmod +x "$2" 2>/dev/null || true
}

# Put <src> at <dest>, then remove any leftover <src>. The arm is chosen by
# <dest>, so the fix's scope matches the defect's (#747):
#   - regular <dest>: `mv` — an atomic rename, so an interrupted install leaves
#     either the whole old config or the whole new one, never a torn file. This
#     is the common path and must stay atomic.
#   - symlinked <dest>: write THROUGH the link (a redirect follows it) so a
#     config.toml managed as a symlink (stow/chezmoi/manual dotfiles) keeps its
#     link and its target receives the edit. `mv` would replace the link with a
#     plain file and strand the edit on a detached copy — the actual #747 bug.
#     This arm is non-atomic (there is no atomic write-through-a-link with plain
#     POSIX tools), but the exposure is confined to symlink users, whose target
#     is typically a version-controlled dotfile.
move_into_place() {
  agmsg_install_op_require || return 1
  if [ -L "$2" ]; then
    cat "$1" > "$2" && rm -f "$1"
  else
    mv "$1" "$2"
  fi
  agmsg_install_op_require
}

# Brings ONE Codex config.toml's writable_roots in line with this install, in a
# single pass over the file: it drops the entries an earlier release wrote for
# db/, teams/, run/ and ext-tools/ under the skills directory when those are
# now links into a state root (Codex rejects a writable root that contains a
# symlink), and adds this install's own paths (the arguments) that the array
# does not hold yet.
#
# The file is read by the TOML string rules over its whole length (basic,
# literal and multi-line strings, comments, table headers), so only the real
# writable_roots array is looked at or edited: the same text inside a
# multi-line value elsewhere stays byte for byte. An element is compared by its
# decoded value, in whichever string spelling it is written. Every other
# element, the user's own and other installs', stays. When the array is missing
# the key is added under [sandbox_workspace_write], and that table when it is
# missing too. Entries are added to that table only; an array in a profile
# table is never added to (obsolete entries are dropped from any of them).
#
# The awk exit status says what it did: 10 nothing, 11 removed, 12 added,
# 13 both. Only a changed file is backed up (once) and replaced.
_sync_codex_roots() {
  local code_config="$1" stale=() _s scan=0
  shift
  local writable_paths=("$@")
  if [ ! -f "$code_config" ]; then
    return 0
  fi
  # A config on a read-only file system (a Dot's cloud computer) cannot be changed: say so
  # in one line instead of a shell error from the write below.
  if [ ! -w "$(dirname "$code_config")" ]; then
    echo "  ~ Codex config is read-only here; writable_roots left as they are, so a sandboxed Codex here may not be able to write agmsg's folders ($code_config)"
    return 0
  fi
  while IFS= read -r _s; do
    [ -n "$_s" ] && stale+=("$_s")
  done < <(agmsg_codex_stale_writable_paths "$SKILL_DIR")

  agmsg_install_op_require || return 1
  AGMSG_STALE_ROOTS="$(printf '%s\n' ${stale[@]+"${stale[@]}"})" \
  AGMSG_WANT_ROOTS="$(printf '%s\n' ${writable_paths[@]+"${writable_paths[@]}"})" \
    agmsg_codex_roots_scan "$code_config" > "$code_config.tmp" || scan=$?
  if [ "$scan" -eq 10 ]; then
    command rm -f "$code_config.tmp"
    echo "  ~ Codex writable_roots already configured ($code_config)"
    return 0
  fi
  if [ "$scan" -lt 11 ] || [ "$scan" -gt 13 ]; then
    command rm -f "$code_config.tmp"
    return 1
  fi
  agmsg_install_op_require || return 1
  cp "$code_config" "$code_config.bak"
  agmsg_install_op_require || return 1
  echo "  ~ backed up $code_config → $code_config.bak"
  move_into_place "$code_config.tmp" "$code_config"
  agmsg_install_op_require || return 1
  if [ $(( scan & 1 )) -eq 1 ]; then
    echo "  ~ replaced Codex writable_roots entries that are now links ($code_config)"
  fi
  if [ $(( scan & 2 )) -eq 2 ]; then
    echo "  + added Codex writable_roots for db/, teams/, run/, and ext-tools/ ($code_config)"
  fi
}

configure_codex_sandbox() {
  agmsg_install_op_require || return 1
  # --- Configure Codex sandbox (if Codex is installed) ---
  # The Codex bridge writes pidfiles/sockets/request files under the
  # skill's db/, teams/, run/ dirs; Codex's sandbox blocks those writes unless
  # they are listed as writable_roots. See docs/codex-monitor-beta.md.
  #
  # ext-tools/ is here for the same reason: an ext-tool member's `setup`
  # (secret and save) writes its config/key under the skill's ext-tools/
  # dir, and a sandboxed Codex seat could not write there without this --
  # measured directly against a real seat (`codex exec -s workspace-write`,
  # not the `codex sandbox` debug subcommand, which does not apply
  # config.toml's writable_roots at all and rejects every write regardless),
  # which failed with `mkdir: .../ext-tools/<team>: Operation not permitted`
  # before this entry existed, and succeeded once it was added.
  #
  # Respect CODEX_HOME exclusively when set. The same profile selection is
  # shared with uninstall and the read-only session notice.
  local codex_configs=()
  local _cfg
  while IFS= read -r _cfg; do
    codex_configs+=("$_cfg")
  done < <(agmsg_codex_config_paths)
  unset _cfg

  # agmsg_codex_writable_paths (scripts/lib/codex-config.sh) computes the
  # list, including the Windows cygpath conversion, so this can never
  # disagree with what the session-start notice checks for (#1483 review).
  local writable_paths=()
  local _wp
  while IFS= read -r _wp; do
    writable_paths+=("$_wp")
  done < <(agmsg_codex_writable_paths "$SKILL_DIR")
  unset _wp

  local cfg
  for cfg in "${codex_configs[@]}"; do
    _sync_codex_roots "$cfg" "${writable_paths[@]}"
  done
  agmsg_install_op_require
}

is_windows_host() {
  if [ "${AGMSG_FORCE_WINDOWS:-}" = "1" ]; then
    return 0
  fi

  case "$(uname -s 2>/dev/null || echo unknown)" in
    MINGW*|MSYS*|CYGWIN*) return 0 ;;
    *) return 1 ;;
  esac
}

install_windows_helpers() {
  agmsg_install_op_require || return 1
  if ! is_windows_host; then
    return 0
  fi

  agmsg_install_op_require || return 1
  mkdir -p "$AGENTS_DIR"

  # Clean up legacy helpers created by the earlier native-Windows approaches.
  local ps_shortcut="$AGENTS_DIR/$CMD_NAME.ps1"
  if [ -f "$ps_shortcut" ] && grep -q "PowerShell shortcut for agmsg on native Windows" "$ps_shortcut" 2>/dev/null; then
    agmsg_install_op_require || return 1
    rm -f "$ps_shortcut"
    agmsg_install_op_require || return 1
  fi
  agmsg_install_op_require || return 1
  rm -f "$AGENTS_DIR/$CMD_NAME-run.sh"
  agmsg_install_op_require || return 1
  local sqlite_shim="$AGENTS_DIR/bin/sqlite3"
  local removed_sqlite_shim=false
  if [ -f "$sqlite_shim" ] && grep -q "sqlite3 compatibility shim for agmsg" "$sqlite_shim" 2>/dev/null; then
    agmsg_install_op_require || return 1
    rm -f "$sqlite_shim"
    agmsg_install_op_require || return 1
    removed_sqlite_shim=true
  fi
  if [ "$removed_sqlite_shim" = true ]; then
    agmsg_install_op_require || return 1
    rm -f "$AGENTS_DIR/run/sqlite3-shim.cache"
    agmsg_install_op_require || return 1
  fi
}

# Antigravity counts as present when either of its CLI markers exists; the
# config tree itself may not exist yet on a fresh CLI install.
install_antigravity_present() {
  [ -d "$INSTALL_HOME/.gemini/antigravity-cli" ] || [ -d "$INSTALL_HOME/.gemini/config" ]
}

# agmsg no longer places ~/.agents/bin/agy-tui. An update takes back the shim an
# earlier release placed there. Only this install's own shim goes, judged by its
# content: a symlink, another file, or another install's shim stays.
remove_antigravity_tui_shim() {
  local source target owner
  source="$1"
  target="$AGENTS_DIR/bin/agy-tui"
  owner="# agmsg-shim-owner: $source"
  agmsg_install_op_require || return 1
  [ -f "$target" ] && [ ! -L "$target" ] || return 0
  grep -q '^# agmsg Antigravity TUI launcher shim$' "$target" 2>/dev/null || return 0
  [ "$(grep '^# agmsg-shim-owner: ' "$target" 2>/dev/null || true)" = "$owner" ] || return 0
  rm -f "$target" 2>/dev/null || true
  agmsg_install_op_require || return 1
}

install_antigravity_skill() {
  agmsg_install_op_require || return 1
  # Antigravity looks for global skills under ~/.gemini/config/skills, not the
  # cross-vendor ~/.agents/skills tree. Treat either of the installed agy
  # markers as evidence that this destination is available; the config tree
  # itself may not exist yet on a fresh CLI install.
  install_antigravity_present || return 0
  local skill_dir="$INSTALL_HOME/.gemini/config/skills/$CMD_NAME"
  agmsg_install_op_require || return 1
  mkdir -p "$skill_dir" 2>/dev/null || return 2
  agmsg_install_op_require || return 1
  agmsg_render_skill antigravity "$CMD_NAME" "$skill_dir/SKILL.md" 2>/dev/null || return 2
  agmsg_install_op_require || return 1
  echo "  + installed /$CMD_NAME skill to $INSTALL_HOME_SHOWN/.gemini/config/skills/"
}

# Run one Antigravity setup step. These steps only matter to someone who uses
# Antigravity, so a step that cannot write (return 2) warns once and the
# install or update goes on. Any other failure -- a lost install lock -- still
# stops it, as before.
install_antigravity_step() {   # <what> <function> [args...]
  local what="$1" rc=0
  shift
  "$@" || rc=$?
  case "$rc" in
    0) ;;
    2) echo "  ! could not install the Antigravity $what; skipped (installs that do not use Antigravity are unaffected)" >&2 ;;
    *) exit 1 ;;
  esac
}

# --- Parse args ---
while [[ $# -gt 0 ]]; do
  case "$1" in
    --cmd)    CMD_NAME="$2"; INTERACTIVE=false; shift 2 ;;
    --recover) RECOVER_ID="$2"; INTERACTIVE=false; shift 2 ;;
    --agent-type) AGENT_TYPE="$2"; shift 2 ;;
    --locator) INSTALL_LOCATOR="${2:-}"; shift 2 ;;
    --terminal) INSTALL_TERMINAL_NAME="${2:-}"; shift 2 ;;
    --update) UPDATE_ONLY=true; shift ;;
    -h|--help)
      echo "Usage: ./install.sh [options]"
      echo ""
      echo "Options:"
      echo "  --cmd <name>      Command & skill folder name (default: agmsg)"
      echo "                    Claude Code: /<cmd>, Codex/Gemini/Antigravity: \$<cmd>"
      echo "  --agent-type <t>  Agent type: claude-code, codex, gemini, antigravity, opencode, hermes, muse, cursor, grok-build, devin"
      echo "                    codex, gemini, cursor, devin: selects the template the"
      echo "                    shared SKILL.md is rendered from. Other types leave the"
      echo "                    shared SKILL.md's type unchanged (codex on a fresh install);"
      echo "                    they have their own skill file."
      echo "                    (<t> matches the type arg passed to join.sh / whoami.sh)"
      echo "  --locator <id>    On a Claude Duet container: the backup locator (16 hex) printed by the first backup;"
      echo "                    a rebuilt container passes it to restore that backup"
      echo "  --terminal <name> Record the host terminal this install runs on (a host driver such as dots),"
      echo "                    for an environment that shows no marker of its own (with --update too)"
      echo "  --update          Update skill scripts only (preserve DB and teams)"
      echo "  --recover <id>    Clear a verified incomplete operation, then continue this install"
      echo ""
      echo "After install, join a team per-project:"
      echo "  $INSTALL_HOME_SHOWN/.agents/skills/<cmd>/scripts/join.sh <team> <name> <type> <project>"
      echo "  Or just run /<cmd> in Claude Code — it will prompt if not in a team."
      exit 0
      ;;
    *) echo "Unknown option: $1" >&2; exit 1 ;;
  esac
done

if [ -n "$RECOVER_ID" ] && [ -z "$CMD_NAME" ]; then
  echo "  ! --recover requires --cmd <name> to select one installation" >&2
  exit 1
fi

# Force non-interactive when stdin is not a terminal. Without this, the
# command-name prompt below would call `read -r` on whatever stream is wired
# to fd 0 — which for `curl ... | bash`-style entry paths (e.g. the npm
# bootstrapper before its own fix) is the wrapper script itself, so the
# next line of the wrapper gets consumed as the command name. See #98.
# The `bash <(curl ...)` form in the README is fine because process
# substitution preserves stdin; this guard only kicks in for pipe entries.
if [ ! -t 0 ]; then
  INTERACTIVE=false
fi

# --- Check dependencies ---
# A Claude Code remote container is rebuilt without sqlite3 (measured on its Ubuntu image) and
# runs as root: install it there instead of stopping, and say so.
if ! command -v sqlite3 &>/dev/null && { [ -n "${CLAUDE_CODE_REMOTE:-}" ] || [ "$INSTALL_TERMINAL_NAME" = claude-code-remote ]; } \
  && [ "$(id -u)" = 0 ] && command -v apt-get &>/dev/null; then
  echo "  sqlite3 is missing on this container: installing it with apt-get"
  { apt-get update -qq && apt-get install -y -qq sqlite3; } >/dev/null 2>&1 \
    || echo "  ! apt-get could not install sqlite3" >&2
fi
if ! command -v sqlite3 &>/dev/null; then
  echo "Error: sqlite3 is required but not found." >&2
  echo "  macOS: included by default" >&2
  echo "  Linux: sudo apt install sqlite3  (or equivalent)" >&2
  exit 1
fi

# --- Banner ---
echo ""
echo "  agmsg — Agent Messaging"
echo "  ────────────────────────"
echo ""

# --- Update with nothing installed ---
# An update finds nothing to update when the home was wiped (a rebuilt container)
# or a saved update line runs on a fresh machine: that is a plain install, with
# the same options and no prompt, instead of a refusal.
# Only when no install exists at all: a --cmd that names a missing install while another one
# exists (a typo) still refuses below, naming the installs there are.
if [ "$UPDATE_ONLY" = true ]; then
  _agmsg_update_target=""
  for _agmsg_d in "$AGENTS_DIR"/skills/*/; do
    [ -f "${_agmsg_d%/}/.agmsg" ] && { _agmsg_update_target=found; break; }
  done
  if [ -z "$_agmsg_update_target" ]; then
    echo "  Nothing installed yet: installing instead of updating."
    UPDATE_ONLY=false
    INTERACTIVE=false
  fi
fi

# --- Update mode ---
if [ "$UPDATE_ONLY" = true ]; then
  # Find existing install. If --cmd was passed, update exactly that skill.
  # Otherwise, scan for installs and require exactly one: a glob expands in
  # collation order, not installation order, and nothing records which
  # install came first, so guessing from a list of more than one is a
  # silent coin flip on which install (and the shared ~/.agents/bin/codex
  # shim it refreshes) gets updated (#599). A single install is unaffected
  # -- this is the common case and it still "just works".
  #
  # No name-based exclusion for backup-shaped directories: --cmd has no
  # reserved-name validation, so any pattern that would catch a real backup
  # (e.g. "agmsg.bak-20260731") can equally match a legitimately chosen
  # install name (e.g. "agmsg.bak-tool") -- there is no substring that is
  # guaranteed to mean "not a real install" (review of #659). A leftover
  # backup directory that still carries the .agmsg marker is therefore just
  # another candidate: it makes the set ambiguous, and ambiguous is exactly
  # what this fix already refuses to guess through, below.
  if [ -n "$CMD_NAME" ]; then
    SKILL_DIR="$AGENTS_DIR/skills/$CMD_NAME"
    if [ ! -f "$SKILL_DIR/.agmsg" ]; then
      echo "  ! Not installed: $INSTALL_HOME_SHOWN/.agents/skills/$CMD_NAME. Run ./install.sh --cmd $CMD_NAME first." >&2
      for _agmsg_d in "$AGENTS_DIR"/skills/*/; do
        [ -f "${_agmsg_d%/}/.agmsg" ] && echo "    installed here: $(basename "$_agmsg_d") (update it with --cmd $(basename "$_agmsg_d") --update)" >&2
      done
      exit 1
    fi
  else
    candidates=()
    for d in "$AGENTS_DIR"/skills/*/; do
      d="${d%/}"
      [ -f "$d/.agmsg" ] && candidates+=("$d")
    done
    case "${#candidates[@]}" in
      0) SKILL_DIR="" ;;
      1) SKILL_DIR="${candidates[0]}" ;;
      *)
        echo "  ! Several agmsg installs found:" >&2
        for d in "${candidates[@]}"; do
          echo "      $(basename "$d")" >&2
        done
        echo "  ! --update with no --cmd cannot tell which one you mean. Pass --cmd <name> to pick one." >&2
        exit 1
        ;;
    esac
  fi
  if [ -z "$SKILL_DIR" ]; then
    echo "  ! Not installed. Run ./install.sh first." >&2
    exit 1
  fi
  SKILL_NAME="$(basename "$SKILL_DIR")"
  CMD_NAME="$SKILL_NAME"
  if agmsg_state_name_reserved "$CMD_NAME"; then
    echo "  ! '$CMD_NAME' cannot be an install name: $(agmsg_state_base)/$CMD_NAME is shared by every install. Rename or remove $SKILL_DIR." >&2
    exit 1
  fi
  echo "  Updating $SKILL_NAME..."
  AGMSG_UPDATE_STEP="reading the install before the update ($SKILL_DIR)"
  trap 'agmsg_install_operation_exit' EXIT
  INSTALLED_VERSION="$(agmsg_source_version)"
  # #963: a sync engine that is running when the write below starts either
  # survives on the code it already loaded (silent -- `remote.sh status` still
  # reports it as running, and nothing about the new scripts takes effect) or
  # spawns a driver mid-write, reads a half-written file, and exits (visible,
  # but stops syncing all the same). Snapshot which teams have an engine
  # running NOW, before any file below is touched, using the install still on
  # disk -- this is a plain read against a complete, unwritten tree, not the
  # "must not depend on the tree mid-write" case agmsg_shq below is about.
  # Restarting after the rewrite (further down) covers BOTH outcomes:
  # a survivor is stopped and replaced, and a crasher is simply started fresh
  # since its pidfile already reads as stale by then.
  # A copy made with cp -R still links to the ORIGINAL's state: give it its own
  # (empty) parts before anything is read, locked or written through those links.
  AGMSG_UPDATE_STEP="giving this install its own state ($SKILL_DIR)"
  agmsg_state_detach_foreign "$SKILL_DIR" || exit 1
  AGMSG_RUNNING_TEAMS=""
  if [ -x "$SKILL_DIR/scripts/remote.sh" ]; then
    while IFS= read -r _agmsg_status_line; do
      [ -n "$_agmsg_status_line" ] || continue
      _agmsg_running_team="$(printf '%s' "$_agmsg_status_line" | python3 -c '
import json, sys
try:
    row = json.loads(sys.stdin.read())
except Exception:
    sys.exit(0)
if row.get("engine_state") == "running":
    print(row.get("local_team", ""))
' 2>/dev/null || true)"
      [ -n "$_agmsg_running_team" ] && AGMSG_RUNNING_TEAMS="$AGMSG_RUNNING_TEAMS
$_agmsg_running_team"
    done < <("$SKILL_DIR/scripts/remote.sh" status --json 2>/dev/null || true)
  fi
  unset _agmsg_status_line _agmsg_running_team
  AGMSG_UNIT_TEAMS="$(agmsg_install_active_user_units "$SKILL_DIR")" || AGMSG_UNIT_TEAMS=""
  AGMSG_UNREACHABLE_UNIT_TEAMS="$(printf '%s\n' "$AGMSG_UNIT_TEAMS" | sed -n 's/^?//p')"
  AGMSG_UNIT_TEAMS="$(printf '%s\n' "$AGMSG_UNIT_TEAMS" | sed '/^?/d;/^$/d')"
  # 1.9.3 refused every age-v1 team on an internet http:// address, so its sync
  # engine stopped on the first cycle and stayed down. This version accepts
  # those addresses again (#1019), and nobody who was syncing should have to
  # type anything to get it back: a connected age-v1 team whose engine is not
  # running AND whose last fatal is exactly that refusal is started after the
  # update. Any other stopped engine is left as its owner left it.
  AGMSG_RESUME_TEAMS=""
  if [ -x "$SKILL_DIR/scripts/remote.sh" ]; then
    while IFS= read -r _agmsg_resume_team; do
      [ -n "$_agmsg_resume_team" ] || continue
      [ "$(python3 -c '
import json, sys
try:
    with open(sys.argv[1]) as f:
        print((json.load(f).get("remote_binding") or {}).get("cipher_profile") or "")
except Exception:
    pass
' "$SKILL_DIR/teams/$_agmsg_resume_team/config.json" 2>/dev/null)" = age-v1 ] || continue
      # Read to the end, then match: `status | grep -q` would close the pipe at
      # the first match, the status still writing after it would die of
      # SIGPIPE, and under pipefail the pipeline would fail -- dropping the
      # very team this is looking for (review).
      _agmsg_resume_status="$("$SKILL_DIR/scripts/remote.sh" status "$_agmsg_resume_team" 2>/dev/null || true)"
      case "$_agmsg_resume_status" in
        *'last fatal: connected team endpoint is refused'*) ;;
        *) continue ;;
      esac
      AGMSG_RESUME_TEAMS="$AGMSG_RESUME_TEAMS
$_agmsg_resume_team"
    done < <("$SKILL_DIR/scripts/remote.sh" status --json 2>/dev/null | python3 -c '
import json, sys
for line in sys.stdin:
    try:
        row = json.loads(line)
    except Exception:
        continue
    if row.get("state") == "active" and row.get("engine_state") != "running":
        print(row.get("local_team", ""))
' 2>/dev/null || true)
  fi
  unset _agmsg_resume_team _agmsg_resume_status
  # The lock is taken first and held through the move: the lock database moves
  # with run/ by rename, so it is the same file at both paths and a second
  # install, update or uninstall waits (or refuses on the unfinished record)
  # instead of working on the old tree.
  AGMSG_UPDATE_STEP="starting the install operation (lock, incomplete-operation record, install.db) in $SKILL_DIR"
  agmsg_install_operation_begin || exit 1
  AGMSG_UPDATE_STEP="moving the state of $SKILL_DIR"
  agmsg_install_move_state "$SKILL_DIR" "$AGMSG_RUNNING_TEAMS"
  AGMSG_UPDATE_STEP="stopping agmsgd before the update"
  agmsg_install_stop_daemon "$SKILL_DIR"
  AGMSG_UPDATE_STEP="writing the recovery helper ($SKILL_DIR/run/install-op-recovery.sh)"
  agmsg_install_op_run_phase agmsg_install_write_recovery_helper || exit 1
  AGMSG_UPDATE_STEP="detecting the agent type of $SKILL_DIR/SKILL.md"
  # Captured before the auto-detect below can fill AGENT_TYPE in for other
  # reasons: an EXPLICIT --agent-type is what #1449's rule below cares about,
  # not whatever AGENT_TYPE ends up holding once auto-detected too.
  _agmsg_explicit_agent_type="$AGENT_TYPE"
  # Re-detect the type this install's shared SKILL.md is CURRENTLY rendered
  # for, from the whoami.sh line its own template prints (#846) -- every
  # renderable type's line is unambiguous against every other's; see the
  # cross-grep this list is built from, noted alongside
  # AGMSG_RENDERABLE_SKILL_TYPES above. codex remains the fallback when an
  # older or hand-written SKILL.md has no recognizable whoami line.
  #
  # Always run, even when --agent-type was given explicitly: #1449's rule
  # below needs this as the shared file's fallback type precisely when an
  # explicit --agent-type asks for a type that must not retype it.
  _agmsg_detected_type="codex"
  for _agmsg_t in $AGMSG_RENDERABLE_SKILL_TYPES; do
    if grep -q "whoami.sh.*$_agmsg_t" "$SKILL_DIR/SKILL.md" 2>/dev/null; then
      _agmsg_detected_type="$_agmsg_t"
      break
    fi
  done
  unset _agmsg_t
  [ -z "$AGENT_TYPE" ] && AGENT_TYPE="$_agmsg_detected_type"
  # The shared SKILL.md can hold only ONE type's instructions at a time (see
  # AGMSG_TYPES_WITH_OWN_SKILL_FILE near the top). An EXPLICIT --agent-type
  # for a type that already gets its own dedicated file elsewhere in this
  # script must not retype the shared file too -- it stays at the type just
  # detected above instead. An --agent-type for a type with no file of its
  # own (today: codex, gemini, cursor, devin) still renders the shared file
  # as that type, same as before #1449.
  TPL_TYPE="$_agmsg_detected_type"
  case " $AGMSG_TYPES_WITH_OWN_SKILL_FILE " in
    *" $_agmsg_explicit_agent_type "*)
      echo "  shared SKILL.md stays $_agmsg_detected_type: $_agmsg_explicit_agent_type has its own skill file"
      ;;
    *)
      case " $AGMSG_RENDERABLE_SKILL_TYPES " in
        *" $AGENT_TYPE "*) TPL_TYPE="$AGENT_TYPE" ;;
      esac
      ;;
  esac
  unset _agmsg_explicit_agent_type _agmsg_detected_type
  AGMSG_UPDATE_STEP="rendering $SKILL_DIR/SKILL.md for $TPL_TYPE"
  agmsg_install_op_run_phase agmsg_render_skill "$TPL_TYPE" "$SKILL_NAME" "$SKILL_DIR/SKILL.md" || exit 1
  TRASH_DIR="$SKILL_DIR/.trash"
  AGMSG_TRASH_COUNT=0
  AGMSG_UPDATE_STEP="resetting $TRASH_DIR"
  agmsg_install_op_run_phase agmsg_reset_trash "$TRASH_DIR" || exit 1
  # Recursive copy so nested helper dirs (scripts/lib/, scripts/drivers/types/)
  # ship without enumerating files. The agent-type manifests and per-type runtimes
  # live under scripts/drivers/types/ now, so this single copy carries them too.
  # Runs under the install operation lock. The completion manifest is written
  # only after the remaining install updates below are complete.
  AGMSG_UPDATE_STEP="listing the built-in drivers of $SKILL_DIR"
  AGMSG_BUILTINS_BEFORE="$(agmsg_builtin_driver_names "$SKILL_DIR")"
  AGMSG_UPDATE_STEP="copying scripts into $SKILL_DIR/scripts"
  agmsg_install_copy_scripts || exit 1
  AGMSG_UPDATE_STEP="copying CHANGELOG.md to $SKILL_DIR/CHANGELOG.md"
  agmsg_install_op_run_phase cp "$SCRIPT_DIR/CHANGELOG.md" "$SKILL_DIR/CHANGELOG.md" || exit 1
  AGMSG_UPDATE_STEP=""
  echo "  ~ $AGMSG_TRASH_COUNT file(s) backed up to .trash/ (cleared on next upgrade)"
  agmsg_plugin_shadow_warn "$SKILL_DIR" "$AGMSG_BUILTINS_BEFORE"
  # #1249: drivers/terminals/{herdr,plain,tmux}/SKILL.md used to name each
  # driver's own doc file, and a directory-scanning skill loader (e.g.
  # codex's) treated it as a standalone skill missing YAML frontmatter,
  # warning on every start. Renamed to README.md. A plain `cp -R` never
  # deletes a file absent from the source tree, so an --update over an
  # install from before this rename would otherwise keep the stale
  # SKILL.md side by side with the new README.md forever. Named
  # individually -- NOT a scripts/drivers/terminals/*/SKILL.md glob --
  # because a user can drop a custom driver directory straight under
  # scripts/drivers/terminals/ (nothing about that path is exclusive to
  # agmsg's own three); a glob there would delete a file this install
  # does not own (#1249 review).
  agmsg_install_op_run_phase agmsg_remove_retired_terminal_skills || exit 1
  # Ship the external-plugin drop-in dir (just its README) so the location exists
  # post-install. A plain cp — not cp -R --delete — preserves any plugins the
  # user dropped in and their db/trusted-plugins opt-ins.
  agmsg_install_op_phase_begin || exit 1
  mkdir -p "$SKILL_DIR/plugins" || exit 1
  agmsg_install_optional_copy "$SCRIPT_DIR/plugins/README.md" "$SKILL_DIR/plugins/README.md"
  # Ship uninstall.sh alongside the skill itself — npx/curl installs fetch a
  # temp checkout that gets deleted right after install, so without this copy
  # those users would have no local uninstaller to run later (only a manual
  # `git clone` checkout would). See the README's Uninstall section.
  agmsg_install_optional_uninstaller_copy
  agmsg_install_op_phase_end || exit 1
  # Refresh the Claude Code slash command file (was missed in earlier --update flows).
  agmsg_install_op_phase_begin || exit 1
  CC_COMMANDS_DIR="$INSTALL_HOME/.claude/commands"
  if [ -d "$CC_COMMANDS_DIR" ] && [ -f "$CC_COMMANDS_DIR/$SKILL_NAME.md" ]; then
    agmsg_render_skill claude-code "$SKILL_NAME" "$CC_COMMANDS_DIR/$SKILL_NAME.md" || exit 1
  fi
  # Refresh / install the Copilot CLI skill (Copilot reads SKILL.md from its
  # own skills dir; the shared ~/.agents/skills/<name>/SKILL.md is
  # Codex-typed and would mis-identify the agent as codex when invoked from
  # Copilot). Same condition as the fresh-install path so users upgrading
  # from a pre-Copilot release via --update also gain the skill.
  COPILOT_SKILL_DIR="$INSTALL_HOME/.copilot/skills/$SKILL_NAME"
  if [ -d "$INSTALL_HOME/.copilot" ]; then
    mkdir -p "$COPILOT_SKILL_DIR" || exit 1
    agmsg_render_skill copilot "$SKILL_NAME" "$COPILOT_SKILL_DIR/SKILL.md" || exit 1
  fi
  # Refresh / install the OpenCode skill (same reasoning as Copilot above).
  OPENCODE_SKILL_DIR="$INSTALL_HOME/.config/opencode/skills/$SKILL_NAME"
  if [ -d "$INSTALL_HOME/.config/opencode" ]; then
    mkdir -p "$OPENCODE_SKILL_DIR" || exit 1
    agmsg_render_skill opencode "$SKILL_NAME" "$OPENCODE_SKILL_DIR/SKILL.md" || exit 1
  fi
  # Refresh / install the Hermes Agent skill (same reasoning as Copilot above).
  HERMES_SKILL_DIR="$INSTALL_HOME/.hermes/skills/$SKILL_NAME"
  if [ -d "$INSTALL_HOME/.hermes" ]; then
    mkdir -p "$HERMES_SKILL_DIR" || exit 1
    agmsg_render_skill hermes "$SKILL_NAME" "$HERMES_SKILL_DIR/SKILL.md" || exit 1
  fi
  # Refresh the Muse skill when it was installed (same reasoning as Copilot above).
  agmsg_muse_skills_root
  if [ -n "$MUSE_SKILLS_ROOT" ]; then
    MUSE_SKILL_DIR="$MUSE_SKILLS_ROOT/$SKILL_NAME"
    mkdir -p "$MUSE_SKILL_DIR" || exit 1
    agmsg_render_skill muse "$SKILL_NAME" "$MUSE_SKILL_DIR/SKILL.md" || exit 1
  fi
  # Refresh / install the Grok Build skill (same reasoning as Copilot above).
  GROK_SKILL_DIR="$INSTALL_HOME/.grok/skills/$SKILL_NAME"
  if [ -d "$INSTALL_HOME/.grok" ]; then
    mkdir -p "$GROK_SKILL_DIR" || exit 1
    agmsg_render_skill grok-build "$SKILL_NAME" "$GROK_SKILL_DIR/SKILL.md" || exit 1
  fi
  install_antigravity_step "skill ($INSTALL_HOME_SHOWN/.gemini/config/skills/)" install_antigravity_skill
  agmsg_install_op_phase_end || exit 1
  agmsg_install_op_phase_begin || exit 1
  agmsg_install_optional_copy "$SCRIPT_DIR/openai.yaml" "$SKILL_DIR/agents/openai.yaml"
  # A team config written by an older release can be group- or world-writable,
  # and the sync engine refuses to read one that is (#804). Upgrading does not
  # rewrite files that already exist, so without this the release we are asking
  # people to install is the release that stops them: joined on v1.2.0-rc.5,
  # upgraded as told, and now the binding they already had is rejected.
  #
  # This is a HISTORICAL correction, not a sweep of every authority file. The
  # set an older release's write path could have left wrong is exactly
  # `teams/<team>/config.json`, because it is the only one written by shell
  # under the caller's umask; `<storage>/remote-sync/<team>.json` and the
  # retained age checkpoint are written by Node with an explicit 0600 on a
  # fresh `wx` file, and that code is byte-identical at v1.2.0-rc.5. Those two
  # are still authority files the engine refuses on mode -- a mode changed by
  # hand is outside this walk, and the pasteable remedy in the refusal is what
  # covers that case.
  #
  # Within what it does walk, the selection is meant to be exactly the files
  # the engine refuses ON MODE, so this cannot correct a file into a state the
  # engine still refuses, and cannot touch one it would have accepted:
  #
  #   -type f      a symlink is refused by the engine BEFORE mode is consulted
  #                ("must not be a symbolic link"), so chmod-ing one would
  #                change a file OUTSIDE the store and announce a repair that
  #                repaired nothing. `[ -f ]` follows symlinks; this does not.
  #   -perm -g+w   two tests, not one `-go+w`: `-perm -MODE` means ALL of the
  #   -perm -o+w   named bits, so the combined form skips a file writable by
  #                only one of them.
  #   find, glob   `teams/*/config.json` silently drops a team whose name
  #                begins with a dot, and lib/validate.sh allows those -- it
  #                rejects `.` and `..` but not `.anything`. find descends
  #                regardless of the leading character.
  #   one traversal, not two `find` starts per binding.
  #
  # `go-w` rather than a numeric mode: the owner's bits and any read access the
  # operator deliberately granted are theirs, not ours to normalise.
  #
  # Skipped on Windows, where the engine skips the mode check itself
  # (`process.platform !== "win32"` guards it, and it is the LAST thing it
  # consults). MSYS reports modes the filesystem does not really carry, so
  # without this the walk would announce that the sync engine refuses a file the
  # sync engine is perfectly happy with -- on every update, on the one platform
  # where the sentence cannot be true.
  #
  # Said out loud, per file. A permission change the operator cannot see is
  # indistinguishable from one that did not happen, and this one runs without
  # being asked for.
  if ! is_windows_host; then
    # Same scheme as lib/shquote.sh, inline rather than sourced: the installer
    # must not depend on the tree it is in the middle of writing. A team name
    # may contain a space or a single quote -- lib/validate.sh rejects only
    # empty / `.` / `..` / `/` / `\` / a leading `-` / control characters -- so
    # a path printed for someone to paste has to survive both.
    agmsg_shq() {
      printf "'%s'" "$(printf '%s' "$1" | sed "s/'/'\\\\''/g")"
    }
    # -print0 and `read -d ''` because the path is arbitrary UTF-8. A newline
    # cannot appear in a team name (validate.sh rejects control characters), but
    # nothing here needs to rely on that.
    find -H "$SKILL_DIR/teams" -mindepth 2 -maxdepth 2 -name config.json -type f \
      \( -perm -g+w -o -perm -o+w \) -print0 2>/dev/null |
      while IFS= read -r -d '' agmsg_binding; do
        if chmod go-w "$agmsg_binding" 2>/dev/null; then
          echo "  + tightened $agmsg_binding (an older release left it group- or world-writable; the sync engine refuses those)"
        else
          printf '  ! could not tighten %s -- run: chmod go-w %s\n' \
            "$agmsg_binding" "$(agmsg_shq "$agmsg_binding")" >&2
        fi
      done || true
    unset -f agmsg_shq
  fi
  chmod +x "$SKILL_DIR/scripts/"*.sh || exit 1
  # Extensionless entry points the *.sh glob does not reach.
  chmod +x "$SKILL_DIR/scripts/agmsg" "$SKILL_DIR/scripts/daemon/agmsgd" 2>/dev/null || true
  agmsg_install_optional_codex_chmod
  install_antigravity_step "TUI launcher shim ($INSTALL_HOME_SHOWN/.agents/bin/agy-tui)" remove_antigravity_tui_shim "$SKILL_DIR/scripts/drivers/types/antigravity/agy-tui.sh"
  # Refresh the Codex monitor shim (~/.agents/bin/codex) if it's ours. --update
  # cp's the new codex-shim-install.sh but does not re-run it, so a shim from an
  # older install keeps its stale baked exec path after the
  # types/ -> scripts/drivers/types/ move. Re-running install regenerates it with
  # the new path; install is idempotent and overwrites only an agmsg shim (a
  # user's own codex binary fails is_agmsg_shim and is left untouched).
  #
  # Never forced just because the caller typed --cmd:
  # naming the target explicitly says which install this update is for, not
  # that its operator means to take over some OTHER, still-live install's
  # shim (#1788 -- a second-named install's routine `--update --cmd` was
  # silently stealing the shim from a first, still-working install). The only
  # auto-force this still does is reading the caller's own
  # AGMSG_CODEX_SHIM_FORCE=1, the documented explicit-override env var
  # codex-shim-install.sh already honors directly.
  #
  # The #553 recovery path (reclaiming a shim whose recorded owner install no
  # longer exists, or does not even have the dispatch script to run) stays
  # available WITHOUT setting force at all: codex-shim-install.sh's own
  # `install` logic checks the owner's liveness itself (see
  # owner_install_is_gone there) before refusing. A shim owned by a live,
  # different install is left alone either way; the update itself still
  # succeeds, it just does not touch the shim.
  #
  # Capture status into a variable rather than piping it straight into
  # `grep -q` (measured, not theoretical): status now prints a second "owner:"
  # line (#553), and `grep -q` exits the instant it matches the first line,
  # closing its end of the pipe. status's own `echo` of the second line then
  # hits a reader that is already gone -- SIGPIPE, a nonzero exit for that
  # stage -- and under this script's `pipefail`, that alone flips the whole
  # `if` to false even though grep DID match. A one-line status (as this had
  # before #553) never triggers it: there is no second write for the closed
  # pipe to reject. Capturing first reads status to completion regardless of
  # how many lines it prints, so growing its output again later can't reopen
  # this.
  CODEX_SHIM="$SKILL_DIR/scripts/drivers/types/codex/codex-shim-install.sh"
  # While agmsgd delivers Codex notices the shim is not needed: `sync` removes
  # an agmsg shim owned by this install (and puts it back when agmsgd is off),
  # so the refresh below then finds nothing to refresh.
  agmsg_install_sync_codex_shim
  CODEX_SHIM_STATUS=""
  [ -x "$CODEX_SHIM" ] && CODEX_SHIM_STATUS="$(AGMSG_CODEX_SHIM_INSTALL_QUIET=1 "$CODEX_SHIM" status 2>/dev/null || true)"
  if grep -q '^installed:' <<<"$CODEX_SHIM_STATUS"; then
    CODEX_SHIM_FORCE="${AGMSG_CODEX_SHIM_FORCE:-}"
    agmsg_install_refresh_codex_shim || exit 1
  fi
  install_windows_helpers || exit 1
  agmsg_install_op_phase_end || exit 1
  agmsg_install_op_run_phase agmsg_launcher_install "$SKILL_DIR" "$CMD_NAME" || exit 1
  agmsg_install_op_run_phase agmsg_install_write_version || exit 1
  echo "  + updated scripts, templates, and SKILL.md (version $INSTALLED_VERSION)"
  echo "  ~ DB and team configs preserved"
  # #1572 fixed the leak; this sweeps up whatever an install made before
  # that fix already left behind. Unconditional on every --update rather
  # than gated on a once-only marker: once a cleaned install's temp
  # directory holds none of these, the scan below finds nothing and costs
  # one quick `find`, so there is no ongoing cost to running it again --
  # see stale-outcome-files.sh for the full match criteria.
  AGMSG_STALE_OUTCOME_REMOVED="$(agmsg_stale_outcome_candidates | agmsg_remove_stale_outcome_files)"
  if [ "${AGMSG_STALE_OUTCOME_REMOVED:-0}" -gt 0 ]; then
    echo "  + removed $AGMSG_STALE_OUTCOME_REMOVED leaked sync outcome file(s) from before #1572"
  fi
  agmsg_install_op_run_phase configure_codex_sandbox || exit 1
  echo ""
  agmsg_install_restart_guidance
  echo ""
  echo ""
  echo "    'engine stale' after this is not proof a restart above failed on its"
  echo "    own -- check: remote.sh status <team> (#963, #954)."
  echo ""
  echo "  ! If a project uses 'monitor'/'both'/'turn' delivery, re-run"
  echo "    'delivery.sh set <mode> <type> <project>' there. An upgrade (or a skill"
  echo "    manager that rewrites settings) can drop the SessionStart/Stop hook from"
  echo "    a project's settings, silently stopping delivery until it is re-registered."
  echo "    Check with 'delivery.sh status <type> <project>'. (#133)"
  echo ""
  agmsg_install_operation_finish || exit 1
  # After the completion record is written and the lock is let go: an engine
  # started earlier takes the old record as its baseline, sees the new one appear
  # and stands down again a few seconds later. A stood-down engine's own restart
  # helper waits for the install lock, so exactly one of the two starts it.
  # #963: a sync engine has no equivalent self-detection, so this update
  # restarts one itself for every team the snapshot above found running.
  # An install from before the host record existed never wrote it: write it now (a
  # host terminal only; nothing elsewhere), so what follows reads the same record.
  # --terminal <name> on an update records that name, as on an install: a host that
  # shows nothing of itself (a Dot) gets its record without a reinstall. A name that
  # cannot be recorded is said, never dropped silently.
  if [ -n "$INSTALL_TERMINAL_NAME" ]; then
    if bash "$SKILL_DIR/scripts/terminal-record.sh" set "$INSTALL_TERMINAL_NAME" >/dev/null 2>&1; then
      echo "  ✓ recorded '$INSTALL_TERMINAL_NAME' as this install's terminal"
    else
      echo "  ! could not record '$INSTALL_TERMINAL_NAME' as this install's terminal (no host terminal driver of that name); the record is unchanged" >&2
    fi
  fi
  # The one host answer every host-specific step below branches on, shown in one line.
  echo "  $(bash "$SKILL_DIR/scripts/terminal-record.sh" identify --write 2>/dev/null || echo "host: plain (could not be identified)")"
  # Refresh the Muse runtime hook on an update too (owner-checked; no-op elsewhere).
  if [ "$(bash "$SKILL_DIR/scripts/terminal-record.sh" show 2>/dev/null || true)" = "muse" ]; then
    agmsg_install_muse_hook "$SKILL_DIR"
  fi
  agmsg_install_duet_setup_script "$SKILL_DIR" update
  if [ -n "$AGMSG_RESUME_TEAMS" ]; then
    while IFS= read -r _agmsg_team; do
      [ -n "$_agmsg_team" ] || continue
      echo "  ~ resuming the sync engine for '$_agmsg_team': the previous version stopped it for its http:// address, which an encrypted team may use"
      if ! bash "$SKILL_DIR/scripts/remote.sh" sync start "$_agmsg_team"; then
        echo "  ! could not start the sync engine for '$_agmsg_team'; run:" >&2
        echo "      bash $SKILL_DIR/scripts/remote.sh sync start $_agmsg_team" >&2
      fi
    done <<< "$AGMSG_RESUME_TEAMS"
    unset _agmsg_team
  fi
  agmsg_install_restart_user_units "$AGMSG_UNIT_TEAMS"
  agmsg_install_pin_sync_mode "$SKILL_DIR" update
  agmsg_install_restart_daemon "$SKILL_DIR"
  agmsg_install_hand_over_to_agmsgd "$SKILL_DIR"
  agmsg_install_restart_running_engines "$SKILL_DIR" "$AGMSG_RUNNING_TEAMS"
  agmsg_install_say_unreachable_units "$SKILL_DIR" "$AGMSG_UNREACHABLE_UNIT_TEAMS"
  # After the hand-over, which may have started agmsgd: the pointer is for an agmsgd that is off.
  agmsg_install_daemon_hint "$SKILL_DIR"
  echo "  ✓ Update complete"
  agmsg_install_reapprove_hint "$SKILL_DIR"
  agmsg_install_star_ask "$SKILL_DIR" update
  echo ""
  agmsg_install_update_reading_hint "$SKILL_DIR" "$(cat "$SCRIPT_DIR/VERSION" 2>/dev/null || printf '%s' "$INSTALLED_VERSION")"
  exit 0
fi

# --- Interactive mode ---
# The name only matters next to an install that is already here, so a first
# install asks nothing and takes the default; the closing lines say how to add
# a second install under another name.
AGMSG_INSTALL_NAME_DEFAULTED=false
if [ "$INTERACTIVE" = true ]; then
  _agmsg_any_install=false
  for _agmsg_d in "$AGENTS_DIR"/skills/*/; do
    [ -f "${_agmsg_d%/}/.agmsg" ] && { _agmsg_any_install=true; break; }
  done
  if [ "$_agmsg_any_install" = true ]; then
    printf "  Command name [agmsg]: "
    read -r input
    CMD_NAME="${input:-agmsg}"
    echo ""
  else
    AGMSG_INSTALL_NAME_DEFAULTED=true
  fi
  unset _agmsg_any_install _agmsg_d
fi

# --- Apply defaults ---
CMD_NAME="${CMD_NAME:-agmsg}"
if agmsg_state_name_reserved "$CMD_NAME"; then
  echo "  ! '$CMD_NAME' cannot be an install name: $(agmsg_state_base)/$CMD_NAME is shared by every install. Pick another --cmd." >&2
  exit 1
fi
SKILL_DIR="$AGENTS_DIR/skills/$CMD_NAME"
# Agents can only be running on the old skill when this name already held one.
AGMSG_INSTALL_OVER_EXISTING=false
[ ! -d "$SKILL_DIR/scripts" ] || AGMSG_INSTALL_OVER_EXISTING=true
INSTALLED_VERSION="$(agmsg_source_version)"
agmsg_install_duet_preflight "$SKILL_DIR" || exit 1
mkdir -p "$SKILL_DIR" || exit 1
agmsg_install_move_state "$SKILL_DIR" ""
agmsg_install_operation_begin || exit 1
agmsg_install_op_run_phase agmsg_install_write_recovery_helper || exit 1

# --- Install skill ---
echo "  Installing to $INSTALL_HOME_SHOWN/.agents/skills/$CMD_NAME/ ..."
agmsg_install_op_run_phase mkdir -p "$SKILL_DIR"/{scripts,types,db,agents} || exit 1

# SKILL.md is composed from the shared root and the agent-specific overlay
# resolved from the type manifest (scripts/drivers/types/<type>/template.md).
#
# The shared SKILL.md can hold only ONE type's instructions at a time (see
# AGMSG_TYPES_WITH_OWN_SKILL_FILE near the top). --agent-type for a type
# that already gets its own dedicated file elsewhere in this script must not
# retype the shared file too -- a fresh install has no existing file to fall
# back to, so it stays at the plain codex default. --agent-type for a type
# with no file of its own (today: codex, gemini, cursor, devin) still
# renders the shared file as that type, same as before #1449.
TPL_TYPE="codex"
case " $AGMSG_TYPES_WITH_OWN_SKILL_FILE " in
  *" $AGENT_TYPE "*)
    echo "  shared SKILL.md stays codex: $AGENT_TYPE has its own skill file"
    ;;
  *)
    case " $AGMSG_RENDERABLE_SKILL_TYPES " in
      *" $AGENT_TYPE "*) TPL_TYPE="$AGENT_TYPE" ;;
    esac
    ;;
esac
agmsg_install_op_run_phase agmsg_render_skill "$TPL_TYPE" "$CMD_NAME" "$SKILL_DIR/SKILL.md" || exit 1
TRASH_DIR="$SKILL_DIR/.trash"
AGMSG_TRASH_COUNT=0
agmsg_install_op_run_phase agmsg_reset_trash "$TRASH_DIR" || exit 1
# Recursive copy so nested helper dirs (scripts/lib/, scripts/drivers/types/) ship
# without enumerating files. The agent-type manifests and per-type runtimes live
# under scripts/drivers/types/ now, so this single copy carries them too.
# Runs under the install operation lock. The completion manifest is written
# only after the remaining install updates below are complete.
AGMSG_BUILTINS_BEFORE="$(agmsg_builtin_driver_names "$SKILL_DIR")"
agmsg_install_copy_scripts || exit 1
agmsg_install_op_run_phase cp "$SCRIPT_DIR/CHANGELOG.md" "$SKILL_DIR/CHANGELOG.md" || exit 1
echo "  ~ $AGMSG_TRASH_COUNT file(s) backed up to .trash/ (cleared on next upgrade)"
agmsg_plugin_shadow_warn "$SKILL_DIR" "$AGMSG_BUILTINS_BEFORE"
# Ship the external-plugin drop-in dir (just its README) so the location exists
# post-install. A plain cp — not cp -R --delete — preserves any plugins the user
# dropped in and their db/trusted-plugins opt-ins.
agmsg_install_op_phase_begin || exit 1
mkdir -p "$SKILL_DIR/plugins" || exit 1
agmsg_install_optional_copy "$SCRIPT_DIR/plugins/README.md" "$SKILL_DIR/plugins/README.md"
# Ship uninstall.sh alongside the skill itself — npx/curl installs fetch a
# temp checkout that gets deleted right after install, so without this copy
# those users would have no local uninstaller to run later (only a manual
# `git clone` checkout would). See the README's Uninstall section.
agmsg_install_optional_uninstaller_copy

agmsg_install_optional_copy "$SCRIPT_DIR/openai.yaml" "$SKILL_DIR/agents/openai.yaml"
chmod +x "$SKILL_DIR/scripts/"*.sh || exit 1
# Extensionless entry points the *.sh glob does not reach.
chmod +x "$SKILL_DIR/scripts/agmsg" "$SKILL_DIR/scripts/daemon/agmsgd" 2>/dev/null || true
agmsg_install_optional_codex_chmod
# Re-point an existing Codex monitor shim at the new path on a reinstall over an
# older layout (no-op when no agmsg shim is present). See the --update block
# above. NOT forced (#553): unlike --update, a fresh install here gives no
# signal that the caller means to take over an EXISTING install's shim, so a
# --cmd for a second/different name must not silently repoint it away from
# whichever install already owns it. codex-shim-install.sh itself refuses that
# and says whose it is; surface that here instead of swallowing it.
CODEX_SHIM="$SKILL_DIR/scripts/drivers/types/codex/codex-shim-install.sh"
agmsg_install_sync_codex_shim
CODEX_SHIM_STATUS=""
[ -x "$CODEX_SHIM" ] && CODEX_SHIM_STATUS="$(AGMSG_CODEX_SHIM_INSTALL_QUIET=1 "$CODEX_SHIM" status 2>/dev/null || true)"
if grep -q '^installed:' <<<"$CODEX_SHIM_STATUS"; then
  # Stdout suppressed (mirrors the --update block's success case above);
  # stderr is NOT, since codex-shim-install.sh's own refusal already names the
  # current owner and the exact consequence of forcing -- repeating a
  # shorter, separate version of that here would risk saying something
  # different from what actually happens.
  CODEX_SHIM_FORCE=""
  agmsg_install_refresh_codex_shim || exit 1
fi
install_windows_helpers || exit 1
agmsg_install_op_phase_end || exit 1

# The `agmsg` command launcher (never touches shell rc files or PATH).
agmsg_install_op_run_phase agmsg_launcher_install "$SKILL_DIR" "$CMD_NAME" || exit 1

# Marker file for uninstall detection and source provenance version are one
# protected phase so neither write can occur after a lost-lock boundary.
agmsg_install_op_run_phase agmsg_install_touch_marker_and_write_version || exit 1

# Initialize DB
if [ ! -f "$SKILL_DIR/db/messages.db" ]; then
  agmsg_install_op_run_phase bash "$SKILL_DIR/scripts/internal/init-db.sh" || exit 1
fi

# Nothing moves stores here. Installing must not change where a team's messages
# live: programs outside agmsg read the shared store directly, and an install
# that relocated their data would break them without anything saying so. A team
# moves to its own store only when connecting requires it, and only that team —
# see scripts/drivers/partition/ and internal/migrate-team-store.sh.

# Initialize config
if [ ! -f "$SKILL_DIR/db/config.yaml" ]; then
  agmsg_install_op_run_phase bash "$SKILL_DIR/scripts/config.sh" show >/dev/null || exit 1
  echo "  + created default config at db/config.yaml"
fi

# --- Install Claude Code global command ---
agmsg_install_op_phase_begin || exit 1
CC_COMMANDS_DIR="$INSTALL_HOME/.claude/commands"
if [ -d "$INSTALL_HOME/.claude" ]; then
  mkdir -p "$CC_COMMANDS_DIR" || exit 1
  agmsg_render_skill claude-code "$CMD_NAME" "$CC_COMMANDS_DIR/$CMD_NAME.md" || exit 1
  echo "  + installed /$CMD_NAME command to $INSTALL_HOME_SHOWN/.claude/commands/"
fi

# --- Install Copilot CLI skill ---
# Copilot loads SKILL.md from ~/.copilot/skills/<name>/. The shared
# ~/.agents/skills/<name>/SKILL.md is Codex-typed (whoami ... codex) and
# would mis-identify a Copilot session — keep the Copilot copy separate.
COPILOT_SKILL_DIR="$INSTALL_HOME/.copilot/skills/$CMD_NAME"
if [ -d "$INSTALL_HOME/.copilot" ]; then
  mkdir -p "$COPILOT_SKILL_DIR" || exit 1
  agmsg_render_skill copilot "$CMD_NAME" "$COPILOT_SKILL_DIR/SKILL.md" || exit 1
  echo "  + installed /$CMD_NAME skill to $INSTALL_HOME_SHOWN/.copilot/skills/"
fi

# --- Install OpenCode skill ---
# OpenCode reads skills from ~/.config/opencode/skills/<name>/SKILL.md as its
# global config path. The shared ~/.agents/skills/<name>/SKILL.md is
# Codex-typed and would mis-identify an OpenCode session — keep the OpenCode
# copy separate, same pattern as Copilot.
OPENCODE_SKILL_DIR="$INSTALL_HOME/.config/opencode/skills/$CMD_NAME"
if [ -d "$INSTALL_HOME/.config/opencode" ]; then
  mkdir -p "$OPENCODE_SKILL_DIR" || exit 1
  agmsg_render_skill opencode "$CMD_NAME" "$OPENCODE_SKILL_DIR/SKILL.md" || exit 1
  echo "  + installed \$$CMD_NAME skill to $INSTALL_HOME_SHOWN/.config/opencode/skills/"
fi

# --- Install Hermes Agent skill ---
# Hermes reads skills from ~/.hermes/skills/<name>/SKILL.md. Runtime scripts and
# the shared SQLite store stay in ~/.agents/skills/<name>/ so Hermes shares the
# same message floor as the other agents. Hermes has no automatic delivery hook
# (manual inbox checks only), but the skill itself installs the same way.
HERMES_SKILL_DIR="$INSTALL_HOME/.hermes/skills/$CMD_NAME"
if [ -d "$INSTALL_HOME/.hermes" ]; then
  mkdir -p "$HERMES_SKILL_DIR" || exit 1
  agmsg_render_skill hermes "$CMD_NAME" "$HERMES_SKILL_DIR/SKILL.md" || exit 1
  echo "  + installed /$CMD_NAME skill to $INSTALL_HOME_SHOWN/.hermes/skills/"
fi

# --- Install Muse skill ---
# Muse (Meta's personal agent) loads user skills from ~/workspace/custom-skills/<name>/SKILL.md
# (its /opt/muse/skills/ is system-owned and read-only). It is installed there when this
# is a Muse VM (~/side-chats or ~/dreams exists, markers only Muse's home has), or into
# AGMSG_MUSE_SKILLS_DIR when that names an existing directory. Anywhere else nothing is
# written. Runtime scripts and the shared SQLite store stay in ~/.agents/skills/<name>/.
agmsg_muse_skills_root
if [ -n "$MUSE_SKILLS_ROOT" ]; then
  MUSE_SKILL_DIR="$MUSE_SKILLS_ROOT/$CMD_NAME"
  mkdir -p "$MUSE_SKILL_DIR" || exit 1
  agmsg_render_skill muse "$CMD_NAME" "$MUSE_SKILL_DIR/SKILL.md" || exit 1
  echo "  + installed /$CMD_NAME skill to $MUSE_SKILLS_ROOT/"
fi

# --- Install Grok Build skill ---
# Grok Build reads skills from ~/.grok/skills/<name>/SKILL.md (it also accepts
# the cross-vendor ~/.agents/skills/ fallback, but the shared SKILL.md is
# Codex-typed and would mis-identify a Grok session — keep the Grok copy
# separate, same pattern as Copilot). Delivery (turn/monitor) writes a
# project-relative rule file, <project>/.grok/rules/agmsg.md, via
# `delivery.sh set` per project (scripts/drivers/types/grok-build/type.conf's
# hooks_file; see grok-build/_delivery.sh).
GROK_SKILL_DIR="$INSTALL_HOME/.grok/skills/$CMD_NAME"
if [ -d "$INSTALL_HOME/.grok" ]; then
  mkdir -p "$GROK_SKILL_DIR" || exit 1
  agmsg_render_skill grok-build "$CMD_NAME" "$GROK_SKILL_DIR/SKILL.md" || exit 1
  echo "  + installed /$CMD_NAME skill to $INSTALL_HOME_SHOWN/.grok/skills/"
fi

# --- Install Antigravity skill ---
# Antigravity (agy) reads global skills from ~/.gemini/config/skills/<name>/.
# Its CLI may create ~/.gemini/antigravity-cli before the config directory, so
# either path is a sufficient installation signal.
install_antigravity_step "skill ($INSTALL_HOME_SHOWN/.gemini/config/skills/)" install_antigravity_skill
agmsg_install_op_phase_end || exit 1

# Codex sandbox writable_roots are configured by configure_codex_sandbox() at
# the "Done" step below — the single source of truth for db/, teams/, and run/.
# (A legacy inline copy used to run here too, which double-mutated the array and
# produced invalid TOML on a fresh install; it has been removed.)

# --- Record the terminal this install runs under (best effort) ---
# The one host answer (terminal-record.sh identify --write), kept in run/install-terminal;
# delivery reads the record and never re-detects behind it. Install, update and each approval
# body ask again, and a live signal that differs rewrites the record (and says so). Nothing is
# recorded when no host signal is found.
if [ -n "$INSTALL_TERMINAL_NAME" ]; then
  if ! bash "$SKILL_DIR/scripts/terminal-record.sh" set "$INSTALL_TERMINAL_NAME" >/dev/null 2>&1; then
    echo "  ! could not record '$INSTALL_TERMINAL_NAME' as this install's terminal (no host terminal driver of that name); the terminal stays detected from the environment" >&2
  fi
fi
# The one host answer every host-specific step below branches on, shown in one line.
echo "  $(bash "$SKILL_DIR/scripts/terminal-record.sh" identify --write 2>/dev/null || echo "host: plain (could not be identified)")"

# On a Muse VM the runtime's own hook is what wakes the agent when mail waits.
# A hook someone else wrote is left alone (muse-hook.sh says so). The install
# goes on if the hook cannot be written, and says what to run.
if [ "$(bash "$SKILL_DIR/scripts/terminal-record.sh" show 2>/dev/null || true)" = "muse" ]; then
  agmsg_install_muse_hook "$SKILL_DIR"
fi

AGMSG_INSTALL_RESTORE_STOP=""
agmsg_install_duet_restore "$SKILL_DIR"
agmsg_install_pin_sync_mode "$SKILL_DIR" fresh
[ -n "$AGMSG_INSTALL_RESTORE_STOP" ] || agmsg_install_duet_setup_script "$SKILL_DIR" fresh

# --- Done ---
agmsg_install_op_phase_begin || exit 1
configure_codex_sandbox || exit 1
agmsg_install_op_phase_end || exit 1
agmsg_install_operation_finish || exit 1
if [ -n "$AGMSG_INSTALL_RESTORE_STOP" ]; then
  echo "" >&2
  echo "  ! Installed to $INSTALL_HOME_SHOWN/.agents/skills/$CMD_NAME/ (version $INSTALLED_VERSION), but stopped: $AGMSG_INSTALL_RESTORE_STOP" >&2
  exit 1
fi
echo ""
echo "  ✓ Installed to $INSTALL_HOME_SHOWN/.agents/skills/$CMD_NAME/ (version $INSTALLED_VERSION)"
[ "$AGMSG_INSTALL_NAME_DEFAULTED" != true ] \
  || echo "    Installed as $CMD_NAME. For a second install next to it, run again with --cmd <name>."
echo ""
echo "  Next steps:"
[ "$AGMSG_INSTALL_OVER_EXISTING" != true ] || agmsg_install_restart_guidance
agmsg_install_daemon_hint "$SKILL_DIR"
echo "    Run the command to join a team:"
echo "       Claude Code:  /$CMD_NAME"
echo "       Codex:        \$$CMD_NAME"
echo "       Gemini CLI:   \$$CMD_NAME"
echo "       Antigravity:  \$$CMD_NAME"
echo "       Copilot CLI:  /$CMD_NAME"
echo "       OpenCode:     \$$CMD_NAME"
echo "       It will prompt for team name and agent name on first run."
echo ""
echo "  Docs: https://agmsg.cc/"
agmsg_install_star_ask "$SKILL_DIR" fresh
echo ""
