#!/usr/bin/env bash
# `agmsg delivery`: how incoming messages reach this agent, in one place.
#
#   agmsg delivery [status] [--type <type>] [--project <path>]
#   agmsg delivery agmsgd|monitor|turn|both|off [--type <type>] [--project <path>]
#
# It only calls daemon.sh (the install-wide agmsgd) and delivery.sh (this
# project's hooks). The mode values handed to delivery.sh are unchanged:
# `monitor` is only SHOWN as "monitor (legacy)". Choosing agmsgd runs
# `daemon enable` (when it is not on yet) and installs the project's SessionStart
# hook (the same hook as monitor mode); session-start.sh reads the recorded choice
# and never arms a Monitor for a project on agmsgd, so there is no fallback.
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck disable=SC1091
. "$SCRIPT_DIR/lib/type-registry.sh"
# shellcheck disable=SC1091
. "$SCRIPT_DIR/lib/compat.sh"
# shellcheck disable=SC1091
. "$SCRIPT_DIR/lib/detect-cli-type.sh"
SKILL_DIR="$(cd "$SCRIPT_DIR/.." && pwd)"
export SKILL_DIR
# shellcheck disable=SC1091
. "$SCRIPT_DIR/lib/resolve-project.sh"
# shellcheck disable=SC1091
. "$SCRIPT_DIR/lib/role-session.sh"
# shellcheck disable=SC1091
. "$SCRIPT_DIR/lib/daemon-state.sh"
# shellcheck disable=SC1091
. "$SCRIPT_DIR/lib/terminal-registry.sh"
# shellcheck disable=SC1091
. "$SCRIPT_DIR/lib/delivery-terminal.sh"
# Set by agmsg_delivery_terminal (lib/delivery-terminal.sh).
DELIVERY_TERMINAL=""
DELIVERY_TERMINAL_SOURCE=none
DELIVERY_TERMINAL_WHY=""
INSTALL_TERMINAL_STATE=absent
INSTALL_TERMINAL=""
INSTALL_TERMINAL_WHY=""

_usage() {
  cat >&2 <<'USAGE'
usage: agmsg delivery [status|modes] [--type <type>] [--project <path>]
       agmsg delivery agmsgd|monitor|turn|both|off [--type <type>] [--project <path>]
USAGE
}

ACTION="status" TYPE="" PROJECT=""
case "${1:-}" in
  status|modes|agmsgd|monitor|turn|both|off) ACTION="$1"; shift ;;
  ''|--*) ;;
  *) _usage; exit 2 ;;
esac
while [ "$#" -gt 0 ]; do
  case "$1" in
    --type) TYPE="${2:?--type needs a value}"; shift 2 ;;
    --project) PROJECT="${2:?--project needs a value}"; shift 2 ;;
    *) _usage; exit 2 ;;
  esac
done
[ -n "$PROJECT" ] || PROJECT="$(pwd)"
[ -n "$TYPE" ] || TYPE="$(agmsg_detect_cli_type)"

offer="$(bash "$SCRIPT_DIR/daemon.sh" offer "$TYPE" 2>/dev/null || true)"
CANON_PROJECT="$(agmsg_canonical_path "$PROJECT")"

# Record what this project chose, in run/delivery-choice ("<type> <project>
# <value>"): the daemon, the shim and the session hooks read it, so a project that
# chose something other than agmsgd is not delivered to by agmsgd. Only this
# command writes it; a project that never chose has no line and is unchanged.
_choice_write_unlocked() {   # <value>
  local file="$SKILL_DIR/run/delivery-choice" tmp
  mkdir -p "$SKILL_DIR/run" 2>/dev/null || return 1
  tmp="$(mktemp "$SKILL_DIR/run/.delivery-choice.XXXXXX")" || return 1
  {
    [ ! -f "$file" ] || awk -F'\t' -v t="$TYPE" -v p="$CANON_PROJECT" '!($1 == t && $2 == p)' "$file"
    printf '%s\t%s\t%s\n' "$TYPE" "$CANON_PROJECT" "$1"
  } > "$tmp" || { rm -f "$tmp"; return 1; }
  chmod 600 "$tmp" 2>/dev/null || true
  mv -f "$tmp" "$file"
}
_record_choice() {   # <value>
  case "$CANON_PROJECT" in *$'\t'*|*$'\n'*) echo "agmsg delivery: this project path cannot be recorded; the choice was not saved" >&2; return 1 ;; esac
  _agmsg_role_session_write _choice_write_unlocked "$1" || { echo "agmsg delivery: could not record the choice for this project" >&2; return 1; }
}

# Choosing the monitor for Codex needs the PATH shim back; choosing agmsgd again
# lets it go (codex-shim-install.sh sync decides). Reported, never fatal.
_codex_shim_sync() {
  [ "$TYPE" = codex ] || return 0
  local out
  out="$(bash "$SCRIPT_DIR/drivers/types/codex/codex-shim-install.sh" sync 2>&1)" || { printf 'agmsg delivery: could not update the Codex shim: %s\n' "$out" >&2; return 0; }
  case "$out" in removed:*|installed:*) printf 'agmsg delivery: %s\n' "$out" ;; esac
}

_mode_label() { case "$1" in monitor) printf 'monitor (legacy)' ;; *) printf '%s' "$1" ;; esac; }

# A mode the terminal cannot carry is refused here, before agmsgd is turned on or
# a hook is touched; delivery.sh checks again for the mode it is handed.
case "$ACTION" in
  agmsgd) agmsg_delivery_check_terminal_only agmsgd "$TYPE" "$PROJECT" || exit 1 ;;
  monitor|turn|both) agmsg_delivery_check_terminal_mode "$ACTION" "$TYPE" "$PROJECT" || exit 1 ;;
esac

case "$ACTION" in
  modes)
    # What may be chosen here, one line, for the mode prompt: the type's modes
    # narrowed by the terminal's (agmsgd added where the terminal carries it and
    # agmsgd is available).
    agmsg_delivery_terminal "$TYPE" "$PROJECT"
    eff="$(agmsg_delivery_effective_modes "$TYPE" "$DELIVERY_TERMINAL")"
    # agmsgd is the CLI's own choice, carried out through a type-specific mode, so
    # it is not in a type's list: offered where the terminal carries it and agmsgd
    # is available here.
    case "$offer" in agmsgd=unavailable*|'') ;; *)
      case " $eff " in *" agmsgd "*) ;; *)
        if [ -z "$DELIVERY_TERMINAL" ] || agmsg_delivery_check_terminal_only agmsgd "$TYPE" "$PROJECT" 2>/dev/null; then
          eff="agmsgd $eff"
        fi ;;
      esac ;;
    esac
    if [ "$DELIVERY_TERMINAL_SOURCE" = invalid ]; then
      echo "modes: $eff ($DELIVERY_TERMINAL_WHY; the type's own modes, no terminal narrowing)"
    elif [ -n "$DELIVERY_TERMINAL" ]; then
      echo "modes: $eff (terminal $DELIVERY_TERMINAL, $DELIVERY_TERMINAL_SOURCE)"
    else
      echo "modes: $eff (terminal not identified)"
    fi
    ;;
  status)
    case "$offer" in
      agmsgd=on) echo "delivery: agmsgd (on) — notices go directly to each session that has recorded a destination" ;;
      agmsgd=not-running*) echo "delivery: agmsgd (on, but not running: ${offer#*reason=}) — start it with: agmsg delivery agmsgd" ;;
      agmsgd=available) echo "delivery: agmsgd (off) — available; turn it on with: agmsg delivery agmsgd" ;;
      agmsgd=unavailable*) echo "delivery: agmsgd (unavailable) — ${offer#*reason=}" ;;
      *) echo "delivery: agmsgd (unknown)" ;;
    esac
    out="$(bash "$SCRIPT_DIR/delivery.sh" status "$TYPE" "$PROJECT")"
    mode="$(sed -n 's/^mode: *\([a-z]*\).*/\1/p' <<<"$out" | head -1)"
    chosen="$(agmsg_delivery_choice_get "$TYPE" "$PROJECT")"
    if [ -n "$chosen" ] && [ "$chosen" != agmsgd ]; then
      echo "this project: $(_mode_label "$chosen") chosen — agmsgd does not deliver here"
    elif [ "$mode" = agmsgd ] || { [ "$TYPE" != claude-code ] && { [ "$chosen" = agmsgd ] || { [ -z "$chosen" ] && [ "$offer" = agmsgd=on ]; }; }; }; then
      # For Claude Code delivery.sh decides (agmsgd only while it is on), so this
      # line cannot say agmsgd where SessionStart and actas use the Monitor.
      echo "this project: agmsgd — no Monitor is armed here; the session hooks only start agmsgd's delivery"
    elif [ -n "$mode" ]; then
      echo "this project: $(_mode_label "$mode")"
    fi
    printf '%s\n' "$out"
    ;;
  agmsgd)
    case "$offer" in
      agmsgd=on) ;;
      agmsgd=not-running*)
        bash "$SCRIPT_DIR/daemon.sh" start || { echo "agmsg delivery: agmsgd is turned on but could not be started; this project's delivery is unchanged" >&2; exit 1; }
        ;;
      agmsgd=available)
        bash "$SCRIPT_DIR/daemon.sh" enable || { echo "agmsg delivery: agmsgd was not turned on; this project's delivery is unchanged" >&2; exit 1; }
        ;;
      agmsgd=unavailable*)
        echo "agmsg delivery: agmsgd is not available here: ${offer#*reason=}" >&2
        exit 1
        ;;
      *) echo "agmsg delivery: could not tell whether agmsgd is available" >&2; exit 1 ;;
    esac
    # The session hook that starts agmsgd's delivery is the same hook monitor mode
    # installs; session-start.sh reads the recorded choice and arms no Monitor for
    # a project on agmsgd. Say what happens to this session, without a Monitor
    # directive (monitor mode's own output is for monitor mode).
    #
    # grok-build is the one type whose own agmsgd delivery is not "the
    # session hooks monitor already installs, minus the Monitor directive"
    # -- its channel (grok-queue) talks to the TUI over ACP instead, which
    # needs its OWN real hooks (.grok/hooks/agmsg.json: SessionStart +
    # Stop, not the rule-file monitor mode writes) and its own config edit
    # (use_leader). delivery.sh's own `agmsgd` mode in grok-build's
    # delivery_modes= does exactly that.
    if [ "$TYPE" = grok-build ]; then
      bash "$SCRIPT_DIR/delivery.sh" set agmsgd "$TYPE" "$PROJECT" >/dev/null
      echo "agmsgd delivers to this project via the leader socket; no rule file or watcher is installed for it."
    elif [ "$TYPE" = claude-code ]; then
      bash "$SCRIPT_DIR/delivery.sh" set monitor "$TYPE" "$PROJECT" >/dev/null
      echo "agmsgd delivers to this project. This session moves to it when it restarts or runs actas; no Monitor is armed for it."
    else
      echo "This session keeps its current delivery until it restarts or runs actas; agmsgd can take over once it confirms this session's destination."
      # Same as the two types above: the hooks are installed for the session that
      # moves over later, but monitor mode's setup text is not printed for agmsgd.
      bash "$SCRIPT_DIR/delivery.sh" set monitor "$TYPE" "$PROJECT" >/dev/null
    fi
    _record_choice agmsgd
    _codex_shim_sync
    ;;
  *)
    bash "$SCRIPT_DIR/delivery.sh" set "$ACTION" "$TYPE" "$PROJECT"
    _record_choice "$ACTION"
    _codex_shim_sync
    case "$offer" in
      agmsgd=on|agmsgd=not-running*)
        echo "agmsgd does not deliver to this project now ($(_mode_label "$ACTION") chosen). agmsgd itself stays on for the other projects of this install; to turn it off for all of them: agmsg daemon disable"
        ;;
    esac
    ;;
esac
