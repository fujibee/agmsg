#!/usr/bin/env bash
set -euo pipefail

# Where is THIS session — without the caller ever naming a terminal.
#
# #1171: asked to report its pane, an agent under herdr ran a raw `tmux
# display-message`, got a connection error (there was no tmux server), and
# reported that AS ITS OWN PLACEMENT: "this session is not attached to a
# pane". A failed read of the wrong terminal became a confident negative
# about the caller. That happened because SKILL.md taught tmux's syntax and
# nothing else, and no script exposed a driver-neutral way to ask.
#
# This script is that way. It goes through the same driver auto-detection
# every other self-placement path already uses (actas' self-naming, spawn's
# placement resolution) — the caller never picks a terminal, and never sees
# one to pick. A terminal name in the OUTPUT is diagnostic only, never
# something the caller is meant to branch on.
#
# Usage: where.sh [session_id]
#   session_id — optional. Only herdr's fallback path consults it; herdr's
#   preferred HERDR_PANE_ID path and tmux's $TMUX_PANE need none. Omit it if
#   the caller does not have one.
#
#   Two or more arguments are refused (exit 2) with a line naming team.sh.
#   Every neighbouring verb takes <team> <name>, and `where.sh <team> <member>`
#   used to drop the member and answer with this session's own placement as a
#   success, which the caller read as the teammate's pane (#2051). This
#   script never answers about anyone but the session that runs it.
#
# Output (stdout, one line, key=value):
#   resolved=true placement=<terminal>:<id> terminal=<terminal> container=<container> capabilities=<list>
#     A real, addressable pane was identified. `terminal` names the resolved
#     driver explicitly — not only as the prefix of `placement`, which a
#     caller matching on `terminal=` by itself (as the no-pane branch below
#     already lets it do) would otherwise have to parse out by hand. `container`
#     is best-effort extra context (e.g. the window/tab it lives in); if the
#     driver could not answer THAT sub-question, container names why
#     (unknown:<reason>) — that failure is about the container lookup, not
#     about whether this session has a pane, which is already settled.
#   resolved=true placement=none reason=no_addressable_pane terminal=<name> capabilities=<list>
#     A GENUINE negative: <name> was identified as this session's terminal,
#     and it confirmed it has no addressable pane (a plain OS terminal).
#   resolved=false reason=<text>
#     Placement could NOT be determined. <text> names every terminal that
#     was actually asked and why it did not answer (e.g. "under a terminal
#     but cannot identify this pane to name it — tmux: \$TMUX_PANE is
#     unset — cannot identify this pane"). This is never collapsed into
#     "no pane" — that claim requires resolved=true. There is no terminal to
#     report capabilities for here, so none are printed.
#
# When a seat of this type and project has a placement record, the line ends with
#   record=<terminal>                                          (it agrees with the live one)
#   record=<terminal> mismatch=recorded:<terminal>,live:<terminal>
# It is a report: nothing switches to the live answer.
#
# `capabilities` (#1082) is the resolved driver's own manifest ceiling
# (terminal.conf's `capabilities=`), space-separated, verbatim — not a
# restatement written by hand in some doc that can drift from it. A verb
# not listed here will not work on this terminal; that terminal's own
# instructions, at scripts/drivers/terminals/<terminal>/README.md, say which
# listed verbs need more than the ceiling promises (e.g. plain's peek/poke
# need an emulator-qualified placement, not just the capability being listed).
#
# Exit code mirrors `resolved`: 0 when true, 1 when false. 2 is a usage
# error: nothing was resolved and nothing is printed on stdout.

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
# shellcheck disable=SC1091
. "$SCRIPT_DIR/lib/terminal-registry.sh"
# shellcheck disable=SC1091
. "$SCRIPT_DIR/lib/team-status.sh"
# shellcheck disable=SC1091
. "$SCRIPT_DIR/lib/type-registry.sh"
# shellcheck disable=SC1091
. "$SCRIPT_DIR/lib/detect-cli-type.sh"
# shellcheck disable=SC1091
. "$SCRIPT_DIR/lib/delivery-terminal.sh"
SKILL_DIR="${SKILL_DIR:-$(cd "$SCRIPT_DIR/.." && pwd)}"

if [ "$#" -gt 1 ]; then
  {
    echo "where.sh reports this session only; for a teammate's pane use team.sh $(printf '%q' "$1")"
    echo "Usage: where.sh [session_id]"
  } >&2
  exit 2
fi
SID="${1:-}"

errf="$(mktemp "${TMPDIR:-/tmp}/agmsg-where.XXXXXX")" || errf=/dev/null
rc=0
resolved="$(agmsg_terminal_resolve_name "$SID" 2>"$errf")" || rc=$?

if [ "$rc" -ne 0 ]; then
  reason=""
  if [ "$errf" != /dev/null ] && [ -s "$errf" ]; then
    reason="$(cat "$errf" 2>/dev/null || true)"
  fi
  [ "$errf" = /dev/null ] || rm -f "$errf"
  printf 'resolved=false reason=%s\n' "${reason:-could not determine placement for this session}"
  exit 1
fi
[ "$errf" = /dev/null ] || rm -f "$errf"

# agmsg_terminal_resolve_name prints exactly "<terminal>\t<id>" on success.
terminal="${resolved%%$'\t'*}"
id="${resolved#*$'\t'}"

# The manifest's own ceiling, space-separated, verbatim (#1082). Absent
# manifest data prints as empty rather than failing this call — capabilities
# are extra context on top of an already-settled placement answer, never a
# reason to withhold it.
capabilities="$(agmsg_terminal_get "$terminal" capabilities 2>/dev/null || true)"

# The terminal this project's seat recorded, against the live one. Only said when
# a record exists, so a session that never recorded one prints what it always did.
record_report="$(agmsg_delivery_record_report "$(agmsg_detect_cli_type 2>/dev/null || true)" "$(pwd)" 2>/dev/null || true)"
record_suffix="${record_report:+ $record_report}"

if [ "$id" = '-' ]; then
  printf 'resolved=true placement=none reason=no_addressable_pane terminal=%s capabilities=%s%s\n' "$terminal" "$capabilities" "$record_suffix"
  exit 0
fi

# terminal_where's own failures are named already (agmsg_team_location prints
# unknown:<reason>) — that is about the CONTAINER sub-question, not about
# whether this session has a pane, which the branch above already settled.
location="$(agmsg_team_location "$terminal" "$id")"
container="${location##*$'\t'}"
printf 'resolved=true placement=%s:%s terminal=%s container=%s capabilities=%s%s\n' "$terminal" "$id" "$terminal" "$container" "$capabilities" "$record_suffix"
exit 0
