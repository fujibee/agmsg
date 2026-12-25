#!/usr/bin/env bash
# Terminal registry — the "terminals" driver axis facade.
#
# A terminal driver abstracts the ONE terminal multiplexer a member's CLI runs
# under: tmux, herdr, orca, or plain (no addressable pane). It absorbs the terminal
# operations that were scattered as inline `$TMUX`/`HERDR_*` branches across
# spawn.sh / despawn.sh / watch.sh, behind one contract, and adds peek/poke.
#
# Layout mirrors the types axis (ADR 0002, docs/spec/driver-interface.md):
#   scripts/drivers/terminals/<name>/terminal.conf   read-only key=value DATA
#   scripts/drivers/terminals/<name>/ops.sh          sourced bash, terminal_* fns
# Discovery + trust come from driver-registry.sh (built-ins always trusted,
# externals opt-in). This facade only knows the terminals-axis layout.
#
# Contract (per docs/spec/driver-interface.md §1). Every driver's ops.sh exposes:
#   terminal_check                      control op: deps -> ok|missing_deps(+DIRECTIVE)
#   terminal_describe [project]         exit 0, key=value only (name/backend/capabilities)
#   terminal_detect <session_id>        RECORD op: print this session's own terminal id and
#                                       exit 0 IFF we are running under this terminal now;
#                                       non-zero (no stdout) otherwise. herdr resolves the
#                                       pane from the session id (NOT inherited env);
#                                       tmux uses $TMUX_PANE; plain is the exit-0 fallback
#                                       printing '-' (no addressable pane).
#   terminal_spawn <name> <project> <target> <boot...>   RECORD op: create a pane/window,
#                                       launch boot, print its addressable terminal id.
#   terminal_despawn <id>               control op: kill the pane/window named by <id>.
#   terminal_peek <id> [--lines N]      RECORD op: print pane text verbatim (NOT parsed).
#                                       With --lines, request scrollback depth N; shipped
#                                       pane drivers pass N unchanged to their backend.
#                                       unsupported -> exit 13, reason on stderr.
#   terminal_poke <id> <text>           control op: send text and submit. unsupported -> 13.
#   terminal_pane_state <id>            READ ONLY: is that pane still there?
#                                       Prints gone / present / unknown and
#                                       returns 0 for a settled answer, 13 when
#                                       this terminal has no addressable pane to
#                                       ask about, 10 when it could not be
#                                       reached. "Could not ask" never returns 0:
#                                       a caller deletes the placement record on
#                                       `gone` alone, and `terminal_despawn`
#                                       cannot answer this (it collapses "already
#                                       closed" and "could not close" into 13).
#   terminal_where <id>                 READ op: print the id's container (tmux window /
#                                       herdr tab). Existence is not answered here;
#                                       a missing id is unknown/10, never `gone`.
#   terminal_arrange <source-id> <intent> <target-id>
#                                       control op: declaratively place source below/right
#                                       of target. Prints moved / unchanged. It reads layout
#                                       before mutating because the native moves are not
#                                       idempotent. Ambiguous layout -> token + non-zero.
#   terminal_name <id> <team> <name> [mode]
#                                       control op: set the pane's names; idempotent.
#                                       Two names, not one: the label a person
#                                       reads and the key the TERMINAL addresses
#                                       the agent by in its own namespace. This
#                                       repo's peek/poke resolve through the
#                                       placement record, not the key.
#                                       `mode=key` sets only the key
#                                       (AGMSG_TERMINAL_NAMING=off); absent sets
#                                       both. A driver that has only one name
#                                       treats it as the key.
#                                       (safe to re-apply on SessionStart).
# Optional:
#   terminal_capability <capability> [id]
#                                       Narrow the manifest's implementation
#                                       ceiling for one runtime instance: 0
#                                       supported, 1 unsupported, 2 unknown.
#                                       It cannot grant an unadvertised verb.
#   terminal_self_env                    optional, no args: <id>, n/a:<reason>,
#                                       or unknown:<reason>; environment only
#   terminal_epoch                       optional, no args: generation value,
#                                       n/a:<reason>, or unknown:<reason>
#   terminal_expected_label <team> <agent> [id]
#                                       Expected terminal agent name. The id
#                                       lets a driver validate a retained name
#                                       against this pane's placement metadata.
#
# Terminal identity is a driver FUNCTION (not a manifest datum like the types
# axis's detect=) because a driver's environment contract is logic, not just a
# list of env vars. Resolver queries source each candidate's ops.sh in a
# SUBSHELL so terminal_* definitions never leak or clobber across candidates;
# only the selected driver is sourced into the caller.

# Source-time lib dir (robust to later subshell/relative cwd).
# The CR strip for sqlite3 output runs only where sqlite3 emits CRLF.
_agmsg_crlf_d="${BASH_SOURCE[0]:-$0}"
case "$_agmsg_crlf_d" in */*) _agmsg_crlf_d="${_agmsg_crlf_d%/*}" ;; *) _agmsg_crlf_d=. ;; esac
# shellcheck disable=SC1091
. "$_agmsg_crlf_d/sqlite-crlf.sh"
unset _agmsg_crlf_d

_AGMSG_TERMINAL_LIB_DIR="$(cd "$(dirname "${BASH_SOURCE[0]:-$0}")" 2>/dev/null && pwd)"

# Pull in the axis-generic registry (bases + trust) if not already sourced.
if ! declare -F agmsg_driver_bases >/dev/null 2>&1; then
  # shellcheck disable=SC1091
  [ -n "$_AGMSG_TERMINAL_LIB_DIR" ] && . "$_AGMSG_TERMINAL_LIB_DIR/driver-registry.sh"
fi

# Placement records are the ONLY authority peek/poke/despawn have over a member,
# so writing one must never truncate a correct existing record on a failed write.
# agmsg_write_atomic (registry-lock.sh) writes to a temp and renames — a failure
# leaves the old record whole. Pull it in if a caller has not (guarded, like the
# registry above); the same helper six other scripts already use, not a 7th copy.
if ! declare -F agmsg_write_atomic >/dev/null 2>&1; then
  # shellcheck disable=SC1091
  [ -n "$_AGMSG_TERMINAL_LIB_DIR" ] && . "$_AGMSG_TERMINAL_LIB_DIR/registry-lock.sh"
fi

# Absolute dir of terminal driver <name>, honoring built-in vs opted-in external
# (later eligible base wins). Requires a terminal.conf. Returns 1 if none.
agmsg_terminal_dir() {
  local want="$1" kind base dir chosen=""
  while IFS=$'\t' read -r kind base; do
    dir="$base/terminals/$want"
    [ -f "$dir/terminal.conf" ] || continue
    if [ "$kind" = builtin ] || agmsg_driver_is_trusted terminals "$want" "$dir"; then
      chosen="$dir"
    fi
  done <<EOF
$(agmsg_driver_bases)
EOF
  [ -n "$chosen" ] && { printf '%s\n' "$chosen"; return 0; }
  return 1
}

# Read one key from <name>/terminal.conf. Usage: agmsg_terminal_get <name> <key> [default].
# Reads (never sources) the manifest; strips surrounding whitespace and one pair
# of double quotes. Absent dir/key -> the default. (Clone of agmsg_type_get so
# the two manifest axes parse identically.)
agmsg_terminal_get() {
  local name="$1" key="$2" def="${3:-}" dir line val
  dir="$(agmsg_terminal_dir "$name")" || { printf '%s\n' "$def"; return 0; }
  line="$( { grep -E "^[[:space:]]*${key}[[:space:]]*=" "$dir/terminal.conf" 2>/dev/null || true; } | head -1)"
  if [ -z "$line" ]; then
    printf '%s\n' "$def"
    return 0
  fi
  val="${line#*=}"
  val="${val#"${val%%[![:space:]]*}"}"
  val="${val%"${val##*[![:space:]]}"}"
  case "$val" in
    \"*\") val="${val#\"}"; val="${val%\"}" ;;
  esac
  printf '%s\n' "$val"
}

# 0 if <want> is in the space-separated value of <name>'s <key> (e.g. capabilities).
agmsg_terminal_has() {
  local name="$1" key="$2" want="$3" tok
  for tok in $(agmsg_terminal_get "$name" "$key"); do
    [ "$tok" = "$want" ] && return 0
  done
  return 1
}

# Print every eligible terminal driver name in detection order. Discovery uses
# the same bases and external-driver trust gate as agmsg_terminal_dir; a driver
# that can be loaded by name is therefore also eligible for automatic
# resolution. Lower numeric `priority` wins, with the name as a deterministic
# tiebreak. Missing or malformed priorities default to 50, between the bundled
# pane drivers and plain's final fallback.
agmsg_terminal_candidates() {
  local kind base dir name names="" priority
  while IFS=$'\t' read -r kind base; do
    for dir in "$base"/terminals/*; do
      [ -d "$dir" ] && [ -f "$dir/terminal.conf" ] || continue
      name="${dir##*/}"
      # An explicit character list, not a [!a-zA-Z0-9_-] range: ranges are
      # locale-dependent (#2117).
      case "$name" in ''|*[!abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789_-]*) continue ;; esac
      if [ "$kind" != builtin ] && ! agmsg_driver_is_trusted terminals "$name" "$dir"; then
        continue
      fi
      case " $names " in *" $name "*) ;; *) names="${names:+$names }$name" ;; esac
    done
  done <<EOF
$(agmsg_driver_bases)
EOF
  for name in $names; do
    priority="$(agmsg_terminal_get "$name" priority 50)"
    case "$priority" in ''|*[!0-9]*) priority=50 ;; esac
    printf '%s\t%s\n' "$priority" "$name"
  done | sort -n -k1,1 -k2,2 | cut -f2
}

# WHAT A DRIVER MAY ASSUME ABOUT THE SHELL IT IS CALLED IN (#1129)
#
# Every entry point that reaches a driver runs `set -euo pipefail` -- join.sh,
# actas-claim.sh, watch.sh, session-start.sh, inbox.sh, send.sh, history.sh,
# check-inbox.sh. Drivers are sourced INTO those processes, so a driver function
# runs under those options whether or not it wants to. Three consequences, and
# they are requirements, not advice:
#
#   1. NEVER read a variable you did not set without a default. `${TMUX}` and
#      `${TMUX%%,*}` are fatal under `-u` when the variable is unset. Write
#      `${TMUX:-}`, or open the function with `[ -n "${TMUX:-}" ] || return 10`
#      and refuse -- which is what `terminal_detect` has always done.
#
#   2. A fatal read inside `$( )` kills only that subshell, and callers here
#      routinely write `x="$(op ... 2>/dev/null)" || continue`. So the failure
#      arrives as "this driver had nothing to say", with the reason discarded.
#      That is how #1126 shipped: the tmux label search died on an unset $TMUX
#      and self-identification silently fell back to the environment -- the
#      answer the label path exists to replace.
#
#   3. THE TEST SUITE CANNOT CATCH THIS, so do not read a green suite as a
#      promise. `tests/test_helper.bash` sets no shell options, and the tests
#      call driver functions in the bats shell rather than through the entry
#      points. Measured (#1129): forcing `set -u` into the shared helper and
#      running all 102 suites produced 8 reds, none of them a defect in
#      `scripts/`; and on the tree that still contained #1126 the relevant suite
#      was 129/129 GREEN. The guard for this class is static and lives in
#      `.github/scripts/check-unguarded-env-reads.sh`.
#
# The full terminal ABI. EVERY driver must define EVERY one of these; the loader
# verifies it. Naming the set here (not relying on each driver being complete) is
# what makes a missing op FAIL rather than silently borrow the previously loaded
# driver's same-named function.
_AGMSG_TERMINAL_REQUIRED="terminal_check terminal_describe terminal_detect terminal_spawn terminal_despawn terminal_pane_state terminal_peek terminal_poke terminal_where terminal_arrange terminal_name"
_AGMSG_TERMINAL_OPTIONAL="terminal_capability terminal_team_observe terminal_team_input_ready terminal_find_by_label terminal_label_of terminal_id_ok terminal_pane_process_observe terminal_enumerate_panes terminal_enumerate_agent_panes terminal_fence terminal_peek_styled terminal_input_draft terminal_expected_label terminal_instance_for_ref terminal_id_split terminal_self_env terminal_epoch"
# A driver's observation fields carry EITHER an observed value or one of these
# prefixes, which say why there is no value. They are listed here, once, because
# two sides need the same list and neither owns it: the drivers emit them, and
# anything judging an observation ("is this a key I can trust?") has to recognise
# every one. A judge that enumerates them by hand goes stale the moment a driver
# gains a case — which is exactly what happened between the spawn-side read-back
# and this file's `absent:` (the judge tested a BARE `absent`, so a prefixed value
# read as a usable key and a nameless pane was reported as named).
#
# The prefix form is load-bearing: a value is disqualified by its PREFIX, never by
# equality with a whole token, so a driver may make a reason more specific without
# any judge changing. Do not mix bare sentinels into this set.
#
#   unknown:  the observation could not be made           (nothing was learned)
#   n/a:      this terminal has no such thing to observe  (nothing to learn)
#   absent:   it was observed, and there is nothing there (a decided fact)
#
# The three are NOT interchangeable further up: `agmsg_identity_cell` passes
# `unknown:`/`n/a:` through as skip markers and turns `absent:` into a mismatch a
# repair can act on. They are alike only in the one respect this set is for —
# none of them is an observed value.
_AGMSG_OBSERVATION_NON_VALUE_PREFIXES="unknown: n/a: absent:"

# 0 when the field carries a real observed value, 1 when it carries a reason (or
# nothing). The single question a read-back judge should be asking.
agmsg_observation_has_value() {   # <field>
  local v="$1" p
  [ -n "$v" ] || return 1
  for p in $_AGMSG_OBSERVATION_NON_VALUE_PREFIXES; do
    case "$v" in "$p"*) return 1 ;; esac
  done
  return 0
}

# Wipe every terminal_* ABI function from the current shell. Called before each
# source so a driver that is switched to cannot inherit the previous driver's ops
# — the clobber flagged in review: "no function" fails loudly (command not found), but a
# LEFTOVER function of a different driver succeeds and runs the wrong backend.
_agmsg_terminal_unset_ops() {
  local fn
  for fn in $_AGMSG_TERMINAL_REQUIRED $_AGMSG_TERMINAL_OPTIONAL; do
    unset -f "$fn" 2>/dev/null || true
  done
}

# Source driver <name>'s ops.sh into the CALLER's context, trust-gated, idempotent.
# Structurally clobber-proof: wipe all terminal_* first, then source, then VERIFY
# every required ABI function is now defined (an incomplete driver fails here
# rather than running a leftover from a prior load). Loud on any failure.
_AGMSG_TERMINAL_LOADED="${_AGMSG_TERMINAL_LOADED:-}"
agmsg_terminal_load() {
  local name="$1"
  [ -n "$name" ] || { echo "agmsg: terminal_load needs a driver name" >&2; return 1; }
  [ "$name" = "$_AGMSG_TERMINAL_LOADED" ] && return 0
  local dir
  dir="$(agmsg_terminal_dir "$name")" || {
    echo "agmsg: no terminal driver '$name'" >&2; return 1;
  }
  [ -f "$dir/ops.sh" ] || { echo "agmsg: terminal driver '$name' has no ops.sh" >&2; return 1; }
  _agmsg_terminal_unset_ops
  _AGMSG_TERMINAL_LOADED=""   # a half-loaded driver must not read as loaded
  # EVERY failure past this point routes through the same cleanup so no partial
  # terminal_* (from a failed source OR an incomplete driver) is left to be
  # borrowed, and the loaded marker stays empty for a clean retry.
  #
  # Lift errexit around the source and read its status separately (the codebase's
  # two-line `set +e … set -e` pattern; cf. check-inbox.sh). On bash 3.2 (macOS
  # /bin/bash) a failing command at the top of a sourced file fires the CALLER's
  # `set -e` even though this source sits on the left of a guard — measured, the
  # source-failure trace escaped the caller's `|| rc=$?`. The lift makes 3.2 and 5
  # agree; it is restored immediately.
  local _src_rc=0 _restore_e=0
  case $- in *e*) _restore_e=1 ;; esac   # only re-enable errexit if it was on
  set +e
  # shellcheck disable=SC1090
  . "$dir/ops.sh"
  _src_rc=$?
  [ "$_restore_e" = 1 ] && set -e
  if [ "$_src_rc" -ne 0 ]; then
    echo "agmsg: failed to source terminal driver '$name'" >&2
    _agmsg_terminal_unset_ops
    return 1
  fi
  local fn missing=""
  for fn in $_AGMSG_TERMINAL_REQUIRED; do
    declare -F "$fn" >/dev/null 2>&1 || missing="$missing $fn"
  done
  if [ -n "$missing" ]; then
    echo "agmsg: terminal driver '$name' is missing ABI functions:$missing" >&2
    _agmsg_terminal_unset_ops   # leave no partial driver behind to be borrowed
    return 1
  fi
  _AGMSG_TERMINAL_LOADED="$name"
}

# Run <name>'s terminal_detect for <session_id> in a SUBSHELL so its terminal_*
# functions cannot leak into or clobber the resolver. On success prints the
# driver's self pane id and exits 0; else non-zero (no stdout).
_agmsg_terminal_detect_one() {
  local name="$1" sid="${2:-}" errf="${3:-/dev/null}" dir
  dir="$(agmsg_terminal_dir "$name")" || return 1
  [ -f "$dir/ops.sh" ] || return 1
  (
    # Wipe any inherited terminal_* (SAME required set as the loader, derived from
    # one place) so a candidate whose ops.sh omits terminal_detect cannot be
    # judged by a terminal_detect left in the caller's env.
    _agmsg_terminal_unset_ops
    # shellcheck disable=SC1090
    . "$dir/ops.sh" || exit 13
    declare -F terminal_detect >/dev/null 2>&1 || exit 13
    # detect reports two facts: exit code = PRESENCE (are we this terminal), stdout
    # = self-id (may be empty = "could not resolve"), stderr = the reason for an
    # empty id. We forward the id on stdout and capture the reason to <errf>.
    terminal_detect "$sid" 2>"$errf"
  )
}

# Detection has TWO callers with different needs (2026-08-31); detect itself
# decides nothing — these do.
#
# Precedence for both: an explicit override (AGMSG_TERMINAL_DRIVER, or arg 2) wins
# over detection; else every eligible driver runs in manifest-priority order.
# Bundled priorities preserve herdr > tmux > plain. This ends the historic
# $TMUX-vs-HERDR_* dual system; callers RECORD the resolved terminal rather than
# re-deciding later from an inherited env (a nested herdr-in-tmux lies — measured
# 2026-08-21). The override is a SPAWN/NAME preference only: ops on an EXISTING
# member (despawn/peek/poke) read the terminal from the placement record, never
# the env. The override env is AGMSG_TERMINAL_DRIVER (flag --terminal-driver,
# wired in spawn's arg parsing) — a NEW name, because --terminal / AGMSG_TERMINAL
# are the OS-terminal command template and stay unchanged (2026-08-31).

# resolve-for-PLACEMENT (spawn): which terminal are we under? Prints the terminal
# NAME, exit 0. Uses PRESENCE only — it does NOT need the caller's own pane id
# (spawn records the id of the pane it CREATES, from terminal_spawn's result), so
# an empty self-id never blocks placement. herdr with a live HERDR_PANE_ID but an
# unresolvable session still places in herdr.
#   $1 = session_id (may be empty)   $2 = optional override terminal name
agmsg_terminal_resolve_placement() {
  local sid="${1:-}" override="${2:-${AGMSG_TERMINAL_DRIVER:-}}" name
  if [ -n "$override" ]; then
    agmsg_terminal_dir "$override" >/dev/null 2>&1 || {
      echo "agmsg: unknown terminal driver '$override' (AGMSG_TERMINAL_DRIVER)" >&2
      return 1
    }
    printf '%s\n' "$override"
    return 0
  fi
  for name in $(agmsg_terminal_candidates); do
    if _agmsg_terminal_detect_one "$name" "$sid" >/dev/null 2>&1; then
      printf '%s\n' "$name"
      return 0
    fi
  done
  return 1
}

# resolve-for-CAPABILITY (spawn's launcher→driver reroute, #1447): the first
# candidate (priority order) that is BOTH present in this environment (its own
# terminal_detect succeeds) AND declares <capability> in its manifest's
# capabilities= — skipping every name in <exclude> (space-separated) entirely,
# without even loading it. Distinct from agmsg_terminal_resolve_placement
# above: that one answers "whichever driver is here at all" (unfiltered,
# every candidate a real answer); this one answers "is there some OTHER
# driver here that can do X", for a caller (like spawn.sh) that already has
# its own hand-written path for one or more specific drivers and only wants
# this for whatever driver isn't one of those. A driver a caller special-cases
# belongs in <exclude>, not left for this to find and hand back redundantly.
agmsg_terminal_resolve_by_capability() {   # <capability> [exclude, space-separated]
  local capability="$1" exclude="${2:-}" name
  for name in $(agmsg_terminal_candidates); do
    case " $exclude " in *" $name "*) continue ;; esac
    agmsg_terminal_has "$name" capabilities "$capability" || continue
    _agmsg_terminal_detect_one "$name" "" >/dev/null 2>&1 || continue
    printf '%s\n' "$name"
    return 0
  done
  return 1
}

# Which of two terminals this process is really inside, when it carries the
# environment of both (#1981): a tmux session started in a herdr pane inherits
# the pane's HERDR_* variables, and a herdr pane opened from a tmux pane may
# inherit TMUX. The environment alone cannot say which is innermost, so ask the
# process tree: this process is inside the tmux pane iff the pane's shell pid is
# one of its ancestors. (herdr starts its panes from its own server, so a herdr
# pane's processes do not descend from the tmux pane that merely launched herdr.)
# Prints nothing when only one environment is present (the ordinary case: no
# extra process is started), otherwise tmux | herdr | unknown.
_agmsg_terminal_nested_innermost() {
  [ -n "${TMUX:-}" ] && [ -n "${TMUX_PANE:-}" ] || return 0
  [ -n "${HERDR_PANE_ID:-}" ] || return 0
  command -v tmux >/dev/null 2>&1 || { echo unknown; return 0; }
  local sock="${TMUX%%,*}" want hwant pid hop=0 out
  want="$(tmux -S "$sock" display-message -p -t "$TMUX_PANE" '#{pane_pid}' 2>/dev/null)" || want=""
  case "$want" in ''|*[!0-9]*) echo unknown; return 0 ;; esac
  # The herdr pane's own shell: whichever of the two panes' shells is met FIRST
  # going up is the innermost one. (A herdr server started in the foreground of a
  # tmux pane has its panes below that tmux pane's shell too, so the tmux pane
  # alone would claim them.) Without herdr's answer only one of the two shells is
  # known, and choosing on that is how the outer terminal gets picked: unknown.
  command -v herdr >/dev/null 2>&1 || { echo unknown; return 0; }
  # herdr's own exit status first: a pipeline would report only the last stage's,
  # and a command that failed after printing a pid is not an answer.
  local pi="" pirc=0
  pi="$(herdr pane process-info --pane "$HERDR_PANE_ID" 2>/dev/null)" || pirc=$?
  [ "$pirc" -eq 0 ] || { echo unknown; return 0; }
  hwant="$(printf '%s\n' "$pi" | sed -n 's/.*"shell_pid"[[:space:]]*:[[:space:]]*\([0-9][0-9]*\).*/\1/p' | head -n 1)" || hwant=""
  case "$hwant" in ''|*[!0-9]*|0|1) echo unknown; return 0 ;; esac
  # A Codex seat under the shared app-server runs its commands as children of the
  # daemon, not of its TUI; the TUI is what sits in the pane, so the walk starts
  # from the TUI process codex-own-pane.sh proved (AGMSG_COP_TUI_PID), not from $$.
  pid="${AGMSG_COP_TUI_PID:-$$}"
  case "$pid" in ''|*[!0-9]*) echo unknown; return 0 ;; esac
  while [ "$hop" -lt 32 ]; do
    [ "$pid" = "$want" ] && { echo tmux; return 0; }
    [ "$pid" = "$hwant" ] && { echo herdr; return 0; }
    out="$(ps -o ppid= -p "$pid" 2>/dev/null)" || out=""
    out="${out//[[:space:]]/}"
    case "$out" in ''|*[!0-9]*) echo unknown; return 0 ;; esac
    [ "$out" -gt 1 ] || { echo herdr; return 0; }
    pid="$out"; hop=$((hop + 1))
  done
  echo unknown
}

# resolve-for-NAME (terminal_name / SessionStart): prints "<terminal>\t<self-id>"
# and exit 0. ORDER (2026-09-01, from the nested-herdr measurement): prefer a
# candidate that PRODUCED A PANE ID over one that only claimed PRESENCE; the
# manifest-priority order is the tiebreak AMONG id-producers.
#
# Why not "first present wins": a nested herdr-in-tmux inherits HERDR_* into a tmux
# server it spawned, so herdr answers "present" though tmux is the real terminal. If
# present-but-no-id were fatal at the FIRST candidate, herdr's dead-end would mask
# tmux's live '%0'. Preferring the id-producer records `tmux:<pane>`, which is
# CORRECT — that pane really is a tmux pane, and peek/poke read the record.
#
# FATAL only when NO candidate produced a nameable id AND some non-plain candidate
# was present-but-unresolved — then EVERY such candidate's reason is printed (not
# one). This is the load-bearing case: when herdr is genuinely broken (the
# agent_session-object lookup bug) and tmux cannot answer either, we must fail
# LOUDLY rather than let plain's '-' fallback succeed silently ("noisy wrong" beats
# "silent wrong"). plain's '-' is the "no addressable pane" sentinel: it never wins
# naming and is not a reason; it is only the fallback when NOTHING nameable was
# present-but-unresolved (a genuinely plain OS-terminal member — herdr/tmux absent),
# for which the caller (name_self) decides "skipped" by plain's missing `name`
# capability.
#   $1 = session_id (may be empty)   $2 = optional override terminal name
_agmsg_terminal_resolve_name_raw() {
  local sid="${1:-}" override="${2:-${AGMSG_TERMINAL_DRIVER:-}}" name id rc errf reason
  local reasons="" saw_present_unnamed=0 plain_present=0 plain_name=""
  errf="$(mktemp "${TMPDIR:-/tmp}/agmsg-detect.XXXXXX")" || errf=/dev/null
  local names nest=""
  names="$(agmsg_terminal_candidates)"
  if [ -n "$override" ]; then
    agmsg_terminal_dir "$override" >/dev/null 2>&1 || {
      echo "agmsg: unknown terminal driver '$override' (AGMSG_TERMINAL_DRIVER)" >&2
      [ "$errf" = /dev/null ] || rm -f "$errf"; return 1
    }
    names="$override"
  else
    # tmux inside herdr (or the reverse): the innermost terminal names the pane.
    nest="$(_agmsg_terminal_nested_innermost)" || nest=""
    case "$nest" in
      tmux)  names="tmux" ;;
      herdr) names=" $names "; names="${names// tmux / }"; names="${names# }"; names="${names% }" ;;
      unknown)
        echo "agmsg: did not name or record this pane: this process carries both a tmux and a herdr environment and which one it is inside could not be determined (nested terminals)." >&2
        [ "$errf" = /dev/null ] || rm -f "$errf"; return 1 ;;
    esac
  fi
  for name in $names; do
    # `|| rc=$?` (not `; rc=$?`): a bare command-substitution assignment fires the
    # caller's set -e the instant _detect_one returns non-zero (the common
    # not-this-terminal case), so `; rc=$?` never runs and resolve_name dies before
    # trying the next candidate. The conditional context suppresses errexit; rc=0
    # init covers the success path where `||` does not run. Same fix as herdr.
    rc=0; id="$(_agmsg_terminal_detect_one "$name" "$sid" "$errf")" || rc=$?
    [ "$rc" -eq 0 ] || continue          # not this terminal at all — try the next
    if [ "$id" = '-' ]; then             # present, but no addressable pane (plain sentinel)
      plain_present=1; plain_name="$name"; continue
    fi
    if [ -n "$id" ]; then                # produced a nameable id — this candidate wins
      printf '%s\t%s\n' "$name" "$id"
      [ "$errf" = /dev/null ] || rm -f "$errf"; return 0
    fi
    # Present but produced no id: remember the reason and KEEP LOOKING for a
    # candidate that can. Read the reason without leaving a bare failing status on
    # the line — under errexit a `reason=$([ -f x ] && ...)` that short-circuits
    # (e.g. errf is /dev/null after an mktemp failure) exits the caller before we
    # report. Guard with an `if` (a guard's non-zero does not propagate).
    reason=""
    if [ "$errf" != /dev/null ] && [ -f "$errf" ]; then
      reason="$(cat "$errf" 2>/dev/null || true)"
    fi
    reason="${reason:-present but could not identify this pane}"
    # exclusive=1 (#1563 review): this candidate can never be NESTED under a
    # later one the way herdr-in-tmux legitimately is, so "keep looking" is
    # the wrong move here -- it is what let an inherited TMUX/TMUX_PANE from
    # an unrelated earlier terminal session win the whole resolution instead
    # of reporting the desktop session's own unresolved id (reproduced: a
    # desktop session with no usable session id, and TMUX/TMUX_PANE leaked
    # into its environment, resolved as a plain tmux pane). Fail loudly with
    # ONLY this candidate's reason, immediately, rather than trying the rest.
    if [ "$(agmsg_terminal_get "$name" exclusive 0)" = 1 ]; then
      echo "agmsg: under $name but cannot identify this session to name it — $reason" >&2
      [ "$errf" = /dev/null ] || rm -f "$errf"
      return 1
    fi
    reasons="${reasons:+$reasons; }$name: $reason"
    saw_present_unnamed=1
  done
  [ "$errf" = /dev/null ] || rm -f "$errf"
  # A non-plain candidate was present but could not be named: fail LOUDLY with every
  # such reason, rather than let plain mask it.
  if [ "$saw_present_unnamed" = 1 ]; then
    echo "agmsg: under a terminal but cannot identify this pane to name it — $reasons" >&2
    return 1
  fi
  # Nothing nameable was present-but-unresolved: fall back to plain if it matched
  # (genuinely-plain member) so name_self can report "skipped" by capability.
  if [ "$plain_present" = 1 ]; then
    printf '%s\t%s\n' "$plain_name" '-'
    return 0
  fi
  return 1
}

# Is any exclusive=1 driver (terminal.conf — #1563) present in this
# environment at all, regardless of whether it can resolve an id? Used by
# agmsg_terminal_name_self to skip label-based pane lookup entirely once an
# exclusive driver is present: that driver can never be a nested terminal
# the way herdr-in-tmux legitimately is, so a stale team:agent label sitting
# on some unrelated pane must never outrank it. Prints the driver's name, or
# nothing (exit 1) when none is present.
_agmsg_terminal_exclusive_present() {   # <session_id, may be empty>
  local sid="${1:-}" name
  for name in $(agmsg_terminal_candidates); do
    [ "$(agmsg_terminal_get "$name" exclusive 0)" = 1 ] || continue
    _agmsg_terminal_detect_one "$name" "$sid" >/dev/null 2>&1 || continue
    printf '%s\n' "$name"
    return 0
  done
  return 1
}

# --- placement record: <terminal>:<id> scheme -------------------------------
#
# A member's placement is recorded (by spawn) as a TAB line "<ref>\t<project>\t
# <type>" at run/spawn.<team>__<agent>. The <ref> is "<terminal>:<id>". Reading
# tolerates the pre-axis records: a bare tmux pane/window id (%N / @N) with no
# scheme reads as tmux, and the old "herdr:<id>" form still reads as herdr.

# Compose a record ref from a terminal name and its bare id.
agmsg_terminal_ref() {
  if [ "$1" = herdr ]; then
    case "$2" in
      *:*:*)
        local sock="${2%:*:*}" bare="${2#"${2%:*:*}":}"
        agmsg_locator_compose herdr "$sock" "$bare"
        return $?
        ;;
    esac
  fi
  printf '%s:%s\n' "$1" "$2"
}

# The terminal server's generation is another driver observation, queried
# without addressing the terminal. Values and non-value reasons stay distinct
# until consumers decide whether a generation can be cached.
_agmsg_terminal_self_env_one() {   # <terminal>
  local name="$1" dir
  dir="$(agmsg_terminal_dir "$name")" || return 126
  [ -f "$dir/ops.sh" ] || return 126
  (
    local id epoch rc=0 epoch_rc=0
    _agmsg_terminal_unset_ops
    # shellcheck disable=SC1090,SC1091
    . "$dir/ops.sh" || exit 126
    declare -F terminal_self_env >/dev/null 2>&1 || exit 125
    id="$(terminal_self_env)" || rc=$?
    if [ "$rc" -ne 0 ] || [[ "$id" == *[$'\t\r\n']* ]]; then
      printf 'unknown:environment_observation_failed\n'
      exit 0
    fi
    case "$id" in
      n/a:*|unknown:*) printf '%s\n' "$id"; exit 0 ;;
      '') printf 'unknown:empty_observation\n'; exit 0 ;;
    esac
    if ! declare -F terminal_id_ok >/dev/null 2>&1 || ! terminal_id_ok "$id"; then
      printf 'unknown:id_malformed\n'
      exit 0
    fi
    epoch=""
    if declare -F terminal_epoch >/dev/null 2>&1; then
      epoch="$(terminal_epoch)" || epoch_rc=$?
      if [ "$epoch_rc" -ne 0 ] || [[ "$epoch" == *[$'\t\r\n']* ]]; then
        epoch='unknown:epoch_observation_failed'
      fi
    fi
    case "$epoch" in unknown:*) epoch="" ;; esac
    printf 'value\t%s\t%s\n' "$id" "$epoch"
  )
}

_agmsg_terminal_epoch_one() {   # <terminal>
  local name="$1" dir
  dir="$(agmsg_terminal_dir "$name")" || return 126
  [ -f "$dir/ops.sh" ] || return 126
  (
    _agmsg_terminal_unset_ops
    # shellcheck disable=SC1090,SC1091
    . "$dir/ops.sh" || exit 126
    declare -F terminal_epoch >/dev/null 2>&1 || exit 125
    terminal_epoch
  )
}

# Order environment self-identification by nesting, independently of the
# global detection priority used by spawn/where. A missing or invalid order is
# last; driver names break ties deterministically.
agmsg_terminal_self_env_candidates() {
  local kind base dir name line order names=() orders=() i found count=0
  while IFS=$'\t' read -r kind base; do
    for dir in "$base"/terminals/*; do
      [ -d "$dir" ] && [ -f "$dir/terminal.conf" ] || continue
      name="${dir##*/}"
      # An explicit character list, not a [!a-zA-Z0-9_-] range: ranges are
      # locale-dependent (#2117).
      case "$name" in ''|*[!abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789_-]*) continue ;; esac
      if [ "$kind" != builtin ] && ! agmsg_driver_is_trusted terminals "$name" "$dir"; then
        continue
      fi
      order=""
      while IFS= read -r line; do
        case "$line" in self_env_order=*|self_env_order[[:space:]]*=*)
          order="${line#*=}"
          order="${order#\"}"; order="${order%\"}"
          order="${order#\'}"; order="${order%\'}"
          order="${order#"${order%%[![:space:]]*}"}"
          order="${order%"${order##*[![:space:]]}"}"
          break
          ;;
        esac
      done < "$dir/terminal.conf"
      case "$order" in ''|*[!0-9]*) order=999999 ;; esac
      found=-1
      for ((i = 0; i < count; i++)); do
        if [ "${names[$i]}" = "$name" ]; then found=$i; break; fi
      done
      if [ "$found" -ge 0 ]; then
        orders[found]="$order"   # later eligible base wins, as in agmsg_terminal_dir
      else
        names[count]="$name"
        orders[count]="$order"
        count=$((count + 1))
      fi
    done
  done <<EOF
$(agmsg_driver_bases)
EOF
  for ((i = 0; i < count; i++)); do
    printf '%s\t%s\n' "${orders[$i]}" "${names[$i]}"
  done | sort -n -k1,1 -k2,2 | cut -f2
}

# A driver's epoch hook reports a value, n/a:<reason>, or unknown:<reason>.
# Drivers without the optional hook retain the old empty-epoch behavior.
agmsg_terminal_epoch() {   # <terminal>
  local name="$1" out="" rc=0
  out="$(_agmsg_terminal_epoch_one "$name")" || rc=$?
  [ "$rc" -eq 125 ] && return 0
  if [ "$rc" -ne 0 ] || [[ "$out" == *[$'\t\r\n']* ]]; then
    printf 'unknown:epoch_observation_failed\n'
    return 0
  fi
  printf '%s\n' "$out"
}

# The pane this process is in, from registered drivers' environment-only hooks:
# no terminal command is called. Prints "<terminal>\t<id>\t<epoch>", an
# unknown:<terminal>:<reason> field, or nothing. The self_env_order manifest
# key controls nesting precedence without changing the resolver's global order.
# This is the fast half of self-naming on action: a matching mark avoids a
# terminal round trip. Drivers without this optional hook are skipped.
_agmsg_terminal_self_env_raw() {
  local name out rc id epoch nest
  nest="$(_agmsg_terminal_nested_innermost)" || nest=""
  for name in $(agmsg_terminal_self_env_candidates); do
    # Nested tmux/herdr (#1981): only the innermost terminal answers.
    case "$nest:$name" in
      tmux:herdr|herdr:tmux) continue ;;
      unknown:tmux|unknown:herdr) printf 'unknown:%s:nested_terminals_innermost_unknown\n' "$name"; return 0 ;;
    esac
    rc=0; out="$(_agmsg_terminal_self_env_one "$name")" || rc=$?
    [ "$rc" -eq 125 ] && continue
    if [ "$rc" -ne 0 ] || [[ "$out" == *[$'\r\n']* ]]; then
      printf 'unknown:%s:environment_observation_failed\n' "$name"
      return 0
    fi
    case "$out" in
      n/a:*) continue ;;
      unknown:*) printf 'unknown:%s:%s\n' "$name" "${out#unknown:}"; return 0 ;;
      '') printf 'unknown:%s:empty_observation\n' "$name"; return 0 ;;
    esac
    case "$out" in value$'\t'*) ;; *) printf 'unknown:%s:malformed_observation\n' "$name"; return 0 ;; esac
    out="${out#*$'\t'}"
    id="${out%%$'\t'*}"
    epoch="${out#*$'\t'}"
    printf '%s\t%s\t%s\n' "$name" "$id" "$epoch"
    return 0
  done
  return 0
}

# Print the terminal name of a record ref (stdout). Handles legacy bare ids.
# Is <id> a well-formed id for <terminal>? Answered by the DRIVER's terminal_id_ok
# (the grammar lives in each ops.sh, and the herdr driver's _herdr_pane_id_ok is
# that same function under its local name), so the emitter and every reader --
# agmsg_terminal_ref_terminal below, the label resolver -- cannot drift. The id
# is handed to a terminal as a TARGET, so this is the line between a value we may
# pass and one we must refuse:
#   tmux   %<n> / @<n>, n decimal   (rejects tmux:alice -> a real session; %9;kill)
#   herdr  w<n>:p<x>, one ':', alnum+':' only   (rejects a newline / '|' / junk)
#   plain  exactly '-'              (no addressable pane; any other value is corrupt)
_agmsg_terminal_id_ok() {   # <terminal> <id>
  local name="$1" id="$2" encoded_sock
  [ -n "$name" ] && [ -n "$id" ] || return 1
  # The driver NAME is validated before anything is loaded by it. This function
  # now reaches the filesystem (a driver directory, resolved through the driver
  # bases), and a name that is not a plain word -- "../../../plugins/terminals/x"
  # -- would traverse from the builtin base into a plugin directory and read as
  # builtin, past the trust gate (review warning, measured on a prototype). No
  # caller hands this a name from an untrusted reference today; a generic scheme
  # parser composed later could, so the line is drawn here as well as wherever
  # discovery draws it.
  case "$name" in *[!A-Za-z0-9_-]*) return 1 ;; esac
  # The id grammar is a property of the DRIVER, so the driver is asked
  # (`terminal_id_ok <id>` in its ops.sh); this registry no longer holds a case
  # over three names. It did until the #1141 review composed it with #1143
  # (trusted external drivers joining every chooser): a case that knew only
  # herdr/tmux/plain answered "malformed" for every row an external driver
  # emitted, and the label resolver -- which now validates each row before
  # counting -- silently dropped that driver's correct pane. The same shape
  # #1133 removes from the choosers, added back one layer down.
  #
  # Three answers, and the fallback is stated so nobody has to guess it:
  #   the driver defines terminal_id_ok  -> its verdict (the built-in three do)
  #   the driver exists but has no hook   -> ACCEPTED. A trusted external driver
  #                                          is the only authority on its own ids;
  #                                          refusing here would unmake #1143.
  #                                          The cost is that malformed-row
  #                                          filtering for such a driver is only
  #                                          as good as its own emitter.
  #   no such driver                      -> refused, as before
  #
  # Asked without disturbing the caller: when the driver is the one already
  # loaded, call it directly (no fork -- this runs per scanned row); otherwise
  # load it in a SUBSHELL, so the caller's driver functions are not replaced
  # under it (a ref of terminal X is validated while driver Y is in use, e.g.
  # the placement scan reading another seat's record).
  if [ "$name" = "${_AGMSG_TERMINAL_LOADED:-}" ]; then
    if declare -F terminal_id_ok >/dev/null 2>&1; then
      terminal_id_ok "$id" || return $?
      if [ "$name" = herdr ]; then
        case "$id" in
          *:*:*)
            encoded_sock="${id%:*:*}"
            case "$encoded_sock" in
              *:*) case "$encoded_sock" in v2:*) _agmsg_locator_instance_decode herdr "$encoded_sock" >/dev/null || return 1 ;; *) return 1 ;; esac ;;
            esac
            ;;
        esac
      fi
      return 0
    fi
    return 0
  fi
  (
    agmsg_terminal_load "$name" >/dev/null 2>&1 || exit 1
    declare -F terminal_id_ok >/dev/null 2>&1 || exit 0
    terminal_id_ok "$id" || exit $?
    if [ "$name" = herdr ]; then
      case "$id" in
        *:*:*)
          encoded_sock="${id%:*:*}"
          case "$encoded_sock" in
            *:*) case "$encoded_sock" in v2:*) _agmsg_locator_instance_decode herdr "$encoded_sock" >/dev/null || exit 1 ;; *) exit 1 ;; esac ;;
          esac
          ;;
      esac
    fi
  )
}

_agmsg_terminal_ref_parse() {   # <ref>, sets _AGMSG_REF_TERM / _ID / _PANE_ID / _SOCK
  local ref="$1" term id halves instance pane
  _AGMSG_REF_TERM=""; _AGMSG_REF_ID=""; _AGMSG_REF_PANE_ID=""; _AGMSG_REF_SOCK=""
  case "$ref" in
    %*|@*) term=tmux; id="$ref" ;;             # legacy pre-axis bare tmux id
    *:*)   term="${ref%%:*}"; id="${ref#*:}" ;;
    *)     return 1 ;;
  esac
  # A ref is readable only when its registered, trusted driver accepts the raw
  # id. Keep this generic: adding a driver must not require another hard-coded
  # case here. Validate before v2 ids are decoded so every reader, including the
  # placement-claim scan, rejects malformed handles the same way.
  _agmsg_terminal_id_ok "$term" "$id" || return 1

  local driver_id="$id" pane_id="$id" sock=""
  case "$term" in
    tmux)
      # The final colon separates the pane sigil from the socket. Socket paths
      # may themselves contain colons; legacy %N/@N has no socket component.
      case "$id" in
        *:*) sock="${id%:*}"; pane_id="${id##*:}" ;;
      esac
      ;;
    herdr)
      # Herdr v2 encodes a colon-bearing socket before its wN:pX pane id.
      # Decode to the same public id used by v1 readers and the collision scan.
      case "$id" in
        v2:*:*:*)
          halves="$(_agmsg_terminal_id_split herdr "$id")" || return 1
          instance="${halves%%$'\t'*}"; pane="${halves#*$'\t'}"
          driver_id="$instance:$pane"; pane_id="$driver_id"
          ;;
        *:*:*)
          halves="$(_agmsg_terminal_id_split herdr "$id")" || return 1
          instance="${halves%%$'\t'*}"; pane="${halves#*$'\t'}"
          driver_id="$instance:$pane"; pane_id="$driver_id"
          ;;
      esac
      ;;
  esac
  _AGMSG_REF_TERM="$term"; _AGMSG_REF_ID="$driver_id"
  _AGMSG_REF_PANE_ID="$pane_id"; _AGMSG_REF_SOCK="$sock"
}

agmsg_terminal_ref_terminal() {
  _agmsg_terminal_ref_parse "$1" || return 1
  printf '%s\n' "$_AGMSG_REF_TERM"
}

# Print the driver id of a record ref (stdout). Legacy bare %N/@N remains tmux;
# herdr v2 is decoded to the same instance:pane form used by v1 readers.
agmsg_terminal_ref_id() {
  _agmsg_terminal_ref_parse "$1" || return 1
  printf '%s\n' "$_AGMSG_REF_ID"
}

# --- name THIS pane, and record where it is ---------------------------------
#
# The step that makes peek/poke reach a member nobody spawned: join, actas and
# SessionStart all call it, so a pane a human opened by hand is as addressable as
# a spawned one. Limiting peek/poke to spawned members was refused (fujibee,
# 2026-08-28); this is what lifts the limit. SessionStart is not optional — herdr
# drops an agent's name when the agent exits, so a resume must re-apply it.
#
# Three outcomes, deliberately kept apart:
#
#   named    the terminal can name a pane AND this pane was identified, so the
#            driver names it. A "<terminal>:<id>" placement record -- the same one
#            spawn writes -- follows ONLY when the caller asked for one; see the
#            6th argument.
#   skipped  the terminal has no `name` capability (plain has no addressable
#            pane). QUIET, 0, and NO record: a permanent property of the terminal
#            is not news on every join, and a record whose id cannot be acted on
#            is not a placement -- writing one is a bug in the writer (ruling,
#            2026-08-31).
#   unnamed  the terminal CAN name, A SESSION ID WAS GIVEN, and this pane still
#            could not be identified. non-zero, reason already on stderr from the
#            resolver: saying "cannot name this pane" beats naming nothing.
#
# The session id qualifies `unnamed` on purpose. Called WITHOUT one -- join has
# none to give, there being no per-type datum saying which env var carries it --
# a terminal that needs it is `skipped`, not `unnamed`. No input is a different
# fact from a failed lookup, and reporting the first as the second would warn on
# every join under herdr about a condition nobody can act on.
#
# Callers treat non-zero as a WARNING, never as a failure of the join/claim/
# session-start they are performing. Naming is additive; it must not change what
# those commands do or return.
#
# The 6th argument decides whether a PLACEMENT RECORD is written, and it defaults
# to NOT writing one. Naming a pane and being the authoritative placement for a
# seat are different claims: `join` names a pane but proves nothing about who
# holds the seat -- the same identity can be joined from a second session while a
# first one holds it through actas -- so a record written there would redirect
# peek/poke/despawn at a pane that does not have the seat. Only a caller with
# positive evidence of ownership passes `record`: actas (it went through the
# claim) and SessionStart (the seat is resolved). The default is the safe half, so
# a caller added later that has not thought about it cannot silently take a
# placement over.
#
#   agmsg_terminal_name_self <session_id> <team> <agent> <project> <type> [record]
# Which OTHER seat's placement record already claims this pane reference, if any.
# Prints "<team>__<agent>" as the record file spells it (percent-encoded, the form
# on disk) and nothing when the pane is unclaimed.
#
# PLACEMENT GUARD (#1114, guarding the regression #1111 exposed). Written as a
# stop-gap for #1112; #1112 has landed and this stays as the SECOND line: label-
# first resolution makes a wrong answer less likely, not impossible (a label can
# be duplicated, cleared, or stale, and the environment fallback is still the
# shared daemon's for codex), so a pane another seat's record already claims is
# still refused here. Removing it is a separate decision, taken only when label
# resolution is made authoritative; the seam tests pin the two mechanisms
# together until then.
#
# "Other seat" means a record that is not THIS agent's in any existing team.
# run/ is flat and one seat registered in two teams has two records
# (spawn.<team1>__<x>, spawn.<team2>__<x>) for the same pane; the second must not
# be blocked by the first, or a seat that acts in its second team can never be
# recorded there (measured on this host, where every seat is in two teams).
# "This agent's" is decided by building the record path for each team on disk
# with the same encoder and comparing whole file names -- "__" is legal inside
# a name, so the file name cannot be cut at a separator. The one state this
# cannot resolve: this agent's own record under a team that has since vanished
# from teams/ -- no path can be built for it, so it reads as a rival and blocks
# this seat (fail-closed). The refusal message says so and names the file to
# remove; a team that is dropped with its run/ records left behind is that state.
#
# A host terminal (terminal.conf host=1) is exempt in agmsg_terminal_name_self:
# its placement names the host, not a pane, so two seats of one session that
# resolve it are not rivals (one always-on session seated in two teams).
#
# Since #1111 a seat records its own placement when it acts, resolving the pane
# from its OWN environment. For codex that environment is not its own: those
# seats arrive through one shared app-server daemon, so every seat under it
# inherits the daemon's pane (measured: three codex seats all resolve
# herdr:w1:p2, while they actually sit at w1:p2, w1:pN and w1:pP). Their records
# are correct today only because spawn wrote them from outside; the next action
# each one takes overwrites its own record with the daemon's pane, one seat at a
# time.
#
# So until the environment is fixed, a seat does not take a pane another seat's
# record already claims. This is first-writer-wins, which is NOT always right --
# a stale record from a dead seat will squat a pane that a live seat has taken
# over. #1112 (label-first resolution) is the fix for the shared environment,
# and this guard is not replaced by it: a label makes a wrong answer less likely,
# not impossible, so the arbitration stays. The cost of the squat is one action
# and a message naming the file; the cost of no guard is another seat's pane.
# Split a placement ref into terminal / pane id / socket, so two refs can be
# compared as PANES rather than as strings. Sets _AGMSG_PS_TERM, _AGMSG_PS_ID and
# _AGMSG_PS_SOCK (empty when the ref carries no socket); non-zero for a ref it
# cannot parse.
#
# String equality is not enough: the record format still accepts the legacy
# socket-less tmux forms (`%N`, `@N`) alongside `tmux:<socket>:%N` (see the
# scheme comment above and agmsg_terminal_ref_terminal), so a peer record holding
# `%1` never matches a freshly composed `tmux:/tmp/x:%1` -- and the guard waves
# the write through for exactly the records most likely to be OLD, which are the
# ones most likely to belong to somebody else.
#
# The shared parser below feeds all three public answers, so a new registered
# driver scheme cannot be accepted by one reader and rejected by another.
_agmsg_placement_split() {   # <ref>
  local ref="$1" halves instance pane id
  _AGMSG_PS_TERM=""; _AGMSG_PS_ID=""; _AGMSG_PS_SOCK=""
  _agmsg_terminal_ref_parse "$ref" || return 1
  id="$_AGMSG_REF_PANE_ID"
  _AGMSG_PS_SOCK="$_AGMSG_REF_SOCK"
  # Some drivers have one local instance even when the legacy placement ref
  # spells only a bare pane id. Normalize that spelling through the driver's
  # own splitter so a bare ref and its qualified locator compare as one pane.
  # Keep the existing socket wildcard rule for tmux: an unqualified legacy
  # pane still cannot be shown to belong to a different server.
  if halves="$(_agmsg_terminal_id_split "$_AGMSG_REF_TERM" "$_AGMSG_REF_ID")"; then
    instance="${halves%%$'\t'*}"; pane="${halves#*$'\t'}"
    if [ -z "$_AGMSG_REF_SOCK" ] && [ "$id" = "$pane" ]; then
      id="$instance:$pane"
    fi
  fi
  _AGMSG_PS_TERM="$_AGMSG_REF_TERM"; _AGMSG_PS_ID="$id"
  return 0
}

# <record path> <run dir> <agent>: is this record THIS agent's own, under
# any team that exists on disk? Decided EXACTLY: the file equals the agent's
# record path for that team, built by the same agmsg_spawn_path every writer
# uses -- never by cutting the file name at a separator, because "__" is legal
# inside a name and cutting there made a peer called "foo__bar" look like "bar".
# No suffix pre-filter either: a team whose members are keyed by id names the
# record "<team id>__<member id>", which carries no agent name at all, and a
# name-suffix test passed this seat's own record under such a team off as a
# rival's (measured: a seat in two teams, one id-keyed, refused its own pane).
_agmsg_placement_is_this_seat() {
  local f="$1" dir="$2" agent="$3" t
  for t in "$(dirname "$dir")"/teams/*/; do
    [ -d "$t" ] || continue
    t="${t%/}"; t="${t##*/}"
    [ "$f" = "$(agmsg_spawn_path "$t" "$agent" 2>/dev/null)" ] && return 0
  done
  return 1
}

# <ref> <team> <agent> [all]
#   Prints the claimant as its record file spells it ("<team>__<agent>", encoded)
#   when ANOTHER seat's record claims this pane; prints nothing when the pane is
#   unclaimed. Returns 1 when this seat's OWN ref cannot be parsed: ownership is
#   then undecidable and the caller must not name or record (fail-closed).
#
#   With "all" it prints EVERY record that points at this pane, one per line, and
#   skips a record whose ref cannot be read: "it cannot be ruled out as this
#   pane" is a reason to refuse, and not a reason to take anything away.
_agmsg_placement_claimed_by() {
  local ref="$1" team="$2" agent="$3" mode="${4:-first}" dir f first mine
  local want_term want_id want_sock out=""
  _agmsg_placement_split "$ref" || return 1          # undecidable, not "unclaimed"
  want_term="$_AGMSG_PS_TERM"; want_id="$_AGMSG_PS_ID"; want_sock="$_AGMSG_PS_SOCK"
  mine="$(agmsg_spawn_path "$team" "$agent")" || return 1
  dir="$(dirname "$mine")"
  [ -d "$dir" ] || return 0
  for f in "$dir"/spawn.*; do
    [ -f "$f" ] || continue
    [ "$f" = "$mine" ] && continue
    IFS="$(printf '\t')" read -r first _ < "$f" 2>/dev/null || first=""
    # A record whose ref cannot be read as a pane -- empty, unreadable, or an
    # unknown spelling -- cannot be ruled out as THIS pane, so it claims. Naming
    # it lets a person drop it; waving it through is the fail-open this guard
    # exists to close.
    if [ -z "$first" ] || ! _agmsg_placement_split "$first"; then
      if [ "$mode" = all ]; then continue; fi
      _agmsg_placement_is_this_seat "$f" "$dir" "$agent" && continue
      printf '%s' "${f##*/spawn.}"
      return 0
    fi
    [ "$_AGMSG_PS_TERM" = "$want_term" ] || continue
    [ "$_AGMSG_PS_ID" = "$want_id" ] || continue
    # Same terminal, same pane id. The sockets decide whether that is the same
    # PANE: a pane id is not unique across tmux servers (#1051). A record may be
    # the legacy socket-less form, and an unknown server cannot be shown to be a
    # DIFFERENT one -- so an unknown socket on either side counts as a claim.
    # Refusing there costs one action; taking a pane that turns out to be
    # someone's is the damage this guard exists to prevent.
    if [ -n "$_AGMSG_PS_SOCK" ] && [ -n "$want_sock" ] \
       && [ "$_AGMSG_PS_SOCK" != "$want_sock" ]; then
      continue                                # different servers, different panes
    fi
    # This seat under another team is not a rival. Asked only of a record that
    # points at this pane, so a pane nobody else holds costs nothing extra.
    _agmsg_placement_is_this_seat "$f" "$dir" "$agent" && continue
    if [ "$mode" = all ]; then
      out="${out}${f##*/spawn.}"$'\n'
      continue
    fi
    printf '%s' "${f##*/spawn.}"
    return 0
  done
  if [ "$mode" = all ]; then printf '%s' "$out"; fi
  return 0
}

# The seat this session just stopped being. A session that acts as <agent> after
# acting as another name in the SAME pane leaves the first name's record
# pointing at the pane, and the placement guard then reads it as a rival: the new
# name is neither named nor recorded, and warns on every action.
#
# Drops, of the records that point at THIS pane (the scan above, "all"), only
# those that belong to a seat of THIS team and whose seat has no actas lock or
# whose lock this very process holds, together with that seat's naming mark.
#
# THIS PROCESS, not this session id. A lock's owner is "<sid>.<pid>", and a
# second process can carry the same sid (a resumed or forked session), so the
# owner is compared whole against <instance>, the composite the claim itself
# used; peeling the pid off made another live process's seat read as ours.
# An owner, or an instance, that is only a bare sid cannot be shown not to be
# another process's, so the record is kept.
#
# THIS TEAM, decided exactly: the candidates are the record paths of the team's
# registered members, computed through agmsg_spawn_path -- never by cutting a
# file name, because "__" is legal inside a name. A record of another team that
# points at this pane is kept (and still refuses the new name, which is the
# fail-closed side).
#
# Not touched either: a record for another pane, a seat another session holds, a
# lock that cannot be read, and a record whose pane cannot be read. The new
# name is only claimed once this has run, so every one of those keeps refusing
# it exactly as before.
#
#   _agmsg_placement_retire_previous <ref> <team> <agent> <instance id>
_agmsg_placement_retire_previous() {
  local ref="$1" team="$2" agent="$3" instance="$4" suffixes s dir mine lock lockread owner role rt ra
  local cfg esc m cand="" inteam owner_rc
  [ -n "$ref" ] && [ -n "$instance" ] || return 0
  suffixes="$(_agmsg_placement_claimed_by "$ref" "$team" "$agent" all)" || return 0
  [ -n "$suffixes" ] || return 0
  mine="$(agmsg_spawn_path "$team" "$agent")" || return 0
  dir="$(dirname "$mine")"
  cfg="$(dirname "$dir")/teams/$team/config.json"
  [ -f "$cfg" ] || return 0
  esc="$(LC_ALL=C sed "s/'/''/g" "$cfg" 2>/dev/null)" || return 0
  while IFS= read -r m; do
    [ -n "$m" ] && [ "$m" != "$agent" ] || continue
    cand="${cand}$(agmsg_spawn_path "$team" "$m" 2>/dev/null)"$'\n'
  done <<EOF
$(agmsg_sqlite_mem "SELECT key FROM json_each(json_extract('$esc', '\$.agents'));" 2>/dev/null)
EOF
  [ -n "$cand" ] || return 0
  while IFS= read -r s; do
    [ -n "$s" ] || continue
    inteam=0
    while IFS= read -r m; do
      if [ -n "$m" ] && [ "$m" = "$dir/spawn.$s" ]; then inteam=1; break; fi
    done <<EOF
$cand
EOF
    [ "$inteam" -eq 1 ] || continue
    lock="$dir/actas.$s.session"
    lockread="$(_actas_lock_read_path "$lock")" || continue
    case "${lockread%%$'\t'*}" in
      absent) ;;
      ok)
        owner="${lockread#*$'\t'}"
        if [ "$owner" != "$instance" ]; then
          # Another owner holds the record only while its process is alive. A
          # composite owner whose process is proven gone (rc 1; "cannot tell" is
          # 2 and keeps the record) is a session that ended and left its pane
          # record behind: it must not block the live seat that took the pane
          # (#1910).
          agmsg_instance_is_composite "$owner" 2>/dev/null || continue
          owner_rc=0
          agmsg_instance_alive "$owner" 2>/dev/null || owner_rc=$?
          [ "$owner_rc" -eq 1 ] || continue
        else
          # A bare owner and a bare instance are equal and prove nothing: two
          # processes with the same sid look identical. Only a composite pair
          # says whose the lock is. (A missing check reads as "not composite".)
          agmsg_instance_is_composite "$instance" 2>/dev/null || continue
        fi ;;
      *) continue ;;
    esac
    # The naming mark lives in the seat's role-session record, which is keyed by
    # NAME even where the spawn record is keyed by id, so it cannot be found from
    # the spawn file's name. Found by what the record says it belongs to instead:
    # the one whose team and agent resolve to this very spawn record.
    if ! declare -F agmsg_role_session_clear_named_at >/dev/null 2>&1 \
       && [ -n "${SKILL_DIR:-}" ] && [ -r "$SKILL_DIR/scripts/lib/role-session.sh" ]; then
      # shellcheck disable=SC1090,SC1091
      . "$SKILL_DIR/scripts/lib/role-session.sh" 2>/dev/null || true
    fi
    if declare -F agmsg_role_session_clear_named_at >/dev/null 2>&1; then
      for role in "$dir"/role-session.*; do
        [ -f "$role" ] || continue
        rt="$(_agmsg_role_session_field "$role" team)"
        ra="$(_agmsg_role_session_field "$role" agent)"
        [ -n "$rt" ] && [ -n "$ra" ] || continue
        [ "$(agmsg_spawn_path "$rt" "$ra" 2>/dev/null)" = "$dir/spawn.$s" ] || continue
        agmsg_role_session_clear_named_at "$role" 2>/dev/null
      done
    fi
    rm -f "$dir/spawn.$s"
  done <<EOF
$suffixes
EOF
  return 0
}

# <ref> -> the BARE pane id (no socket/instance prefix), via
# _agmsg_placement_split followed by the driver's own id splitter. Not just
# _AGMSG_PS_ID: for a driver that folds the socket INTO the id rather than
# carrying it separately in _AGMSG_PS_SOCK (herdr does, so two panes on
# different servers are not confused by a bare pane id alone -- #1051), that
# field IS the qualified form, and terminal_session_live answers with the
# driver's bare pane_id -- comparing the two directly always mismatches.
# Empty (rc 1) when the ref cannot be parsed at either layer.
_agmsg_placement_bare_pane_id() {   # <ref>
  local ref="$1" halves
  _agmsg_placement_split "$ref" || return 1
  halves="$(_agmsg_terminal_id_split "$_AGMSG_PS_TERM" "$_AGMSG_PS_ID" 2>/dev/null)" || return 1
  printf '%s' "${halves#*$'\t'}"
}

# <rival-spawn-record-path> <this-seat's-own-claim-ref>
#   Is the session that record's role-session file names as its `session=`
#   the one actually sitting in the CLAIMED pane right now (#1485)? The pane
#   is the caller's own resolved ref (agmsg_terminal_ref's output, e.g.
#   "herdr:<socket>:<pane>") -- both sides of the comparison are normalized to
#   the same BARE pane id via _agmsg_placement_bare_pane_id, rather than
#   comparing a socket-qualified ref against terminal_session_live's bare
#   answer directly (which never matches for herdr -- see that function).
#
#   Prints "here" (still genuinely claimed -- refuse as before), "not_here"
#   (confirmed dead, or confirmed alive somewhere else -- the claim is stale),
#   or "unknown" (cannot tell). "unknown" is the answer every caller already
#   treated as a claim before this function existed, so nothing here may ever
#   turn "unknown" into anything but "still refuse".
#
# The record's session id comes from role-session.sh's file for the SAME
# (team, agent) -- found by substituting "spawn." for "role-session." in the
# spawn path, never by decoding team/agent out of it. _agmsg_placement_claimed_by's
# own comment above already covers why: "__" is legal inside a name, so a name
# cannot be split out of the encoded file name. Both families are written by
# the same encoder into the same directory (role-session.sh's own header
# comment), so the substitution lands on the record for every claim this can
# still help with: a legacy/name-keyed one whose suffix is also PROVABLY one
# pair's alone (see the "__" collision check below, #1023/#1482) -- a
# colliding suffix reads as "unknown" too, exactly as an id-keyed one does. An
# id-keyed spawn record (#1240) has no same-named role-session file --
# role-session.sh only ever encodes names, never ids -- so this reads empty
# there and answers "unknown", exactly today's behavior for that case;
# teaching role-session.sh to read id-keyed pairs is #1457 item 1, a separate,
# larger change.
#
# Liveness itself is asked of the terminal driver already loaded for THIS
# seat's own pane (terminal_session_live, herdr only for now -- #1485's own
# reproduction is herdr-specific, and so is every existing mechanism this
# reuses rather than inventing a new one; a driver without the op answers
# "unknown" via the declare -F check below, so a non-herdr pane refuses
# exactly as it always has). Single-server only:
# like the rest of this file's herdr ops, it asks whichever socket this
# process's own herdr CLI resolves to, and does not attempt to prove the
# claim's socket is the same server (#1051's cross-server pane-id collision
# risk, not newly introduced here, just not newly closed either).
_agmsg_placement_claimant_here_now() {   # <rival-spawn-record-path> <claim-ref>
  local spawn_path="$1" claim_ref="$2" want_id dir suffix role_path claimant_sid
  local live_out live_pane
  want_id="$(_agmsg_placement_bare_pane_id "$claim_ref")" || { echo unknown; return 0; }
  dir="${spawn_path%/*}"; suffix="${spawn_path##*/spawn.}"
  [ "$suffix" != "$spawn_path" ] && [ -n "$suffix" ] || { echo unknown; return 0; }
  # #1023/#1482 review: this suffix is "<enc_team>__<enc_agent>" with no
  # separator escaping, so it is only PROVABLY one pair's when neither name
  # itself contains "__" -- team "a__b" agent "c" and team "a" agent "b__c"
  # both spell "a__b__c" (actas-lock.sh's own #1023 comment). Guessing which
  # split is real would risk reading (or clearing the named_ref of) a THIRD
  # pair's role-session file. _agmsg_team_delete_legacy_unambiguous solves the
  # identical question from separate team/agent strings; this suffix arrives
  # already joined (a rival record's bare file name, never decoded -- the
  # comment on _agmsg_placement_claimed_by above covers why that cannot be
  # done safely either), so the check works the other direction: strip up to
  # the FIRST "__" and look for a SECOND one in what is left. A name
  # containing "__" leaves one there regardless of which half it was in, so
  # any second occurrence means the split is not unique and this suffix must
  # not be trusted to name any one (team, agent) pair.
  case "$suffix" in *__*) : ;; *) echo unknown; return 0 ;; esac
  case "${suffix#*__}" in *__*) echo unknown; return 0 ;; esac
  role_path="$dir/role-session.$suffix"
  if ! declare -F _agmsg_role_session_field >/dev/null 2>&1; then
    if [ -n "${SKILL_DIR:-}" ] && [ -r "$SKILL_DIR/scripts/lib/role-session.sh" ]; then
      # shellcheck disable=SC1090,SC1091
      . "$SKILL_DIR/scripts/lib/role-session.sh" 2>/dev/null || true
    fi
  fi
  declare -F _agmsg_role_session_field >/dev/null 2>&1 || { echo unknown; return 0; }
  claimant_sid="$(_agmsg_role_session_field "$role_path" session)"
  [ -n "$claimant_sid" ] || { echo unknown; return 0; }
  # A Codex claimant's thread is not something herdr's agent list can answer
  # for: its commands run under one shared app-server, and the list's
  # agent_session for those panes is missing on most of them and, where present,
  # names another seat's thread (measured: 1 of 5 Codex panes carried a session,
  # and not the one running there). "Not among the live agents" would read a
  # running Codex seat as gone and let another seat take its pane (#1112, #1468).
  [ "$(_agmsg_role_session_field "$role_path" type)" != codex ] || { echo codex_unreadable; return 0; }
  declare -F terminal_session_live >/dev/null 2>&1 || { echo unknown; return 0; }
  live_out="$(terminal_session_live "$claimant_sid" 2>/dev/null)" || { echo unknown; return 0; }
  case "$live_out" in
    dead) echo not_here; return 0 ;;
    live"$(printf '\t')"*)
      live_pane="${live_out#live"$(printf '\t')"}"
      if [ "$live_pane" = "$want_id" ]; then echo here; else echo not_here; fi
      return 0 ;;
    *) echo unknown; return 0 ;;
  esac
}

# Resolve this seat's pane by its LABEL, when the label answers unambiguously.
# Prints "<terminal>\t<id>" and returns 0; returns 1 for "the label did not
# settle it", which is not a failure -- the caller falls through to the paths
# that were here before.
#
# WHY this goes first (#1112). The two existing ways to answer "which pane am I"
# both read something that is not the seat:
#
#   the environment    HERDR_PANE_ID / TMUX_PANE, inherited. A codex seat's
#                      commands run under one shared app-server, not in its pane,
#                      so all of them inherit the pane that started the daemon --
#                      measured: three seats resolving one pane while sitting in
#                      three.
#   the session id     herdr's agent_session for those panes does not match the
#                      thread actually running there -- measured on the same
#                      three seats, and it returns the SAME wrong pane.
#
# Two independent roads to one wrong answer is not a coincidence; both read the
# process tree, and for these seats the process tree is not where they live. The
# label is not read from the process tree: it was written on one pane at a time.
#
# That is the whole of the claim, and it is deliberately smaller than "the label
# is correct". The label is written by `spawn`, repaired by `team --fix` and
# written by seats naming themselves -- the same machinery whose wrong answers
# this exists to route around. So a wrong label is possible, and preferring it
# is a bet that a per-pane write is wrong less often than a value inherited by
# every process under one daemon. Not authority: a more recent observation, from
# a source that at least distinguishes one pane from another.
#
# EXACTLY ONE, or nothing. The label is not unique by construction -- it is
# usable only WHEN it is unique, which is a different claim and the one the code
# makes.
#
# Zero matches is the ordinary bootstrap state (nothing has named this seat yet).
# Two or more is not hypothetical: measured on a real tmux server, two panes
# carried the same `@agmsg_agent`, both alive, one running a CLI and one a bare
# shell -- and splitting a labelled pane does NOT copy the option (measured on a
# dedicated server), so a duplicate is something agmsg itself wrote. Picking the
# first would choose silently between panes, one of which is someone else's --
# the failure this whole change exists to stop, re-introduced one layer up. Both
# fall through.
_agmsg_terminal_resolve_by_label() {   # <team> <agent>
  local team="$1" agent="$2" label name ids id line found="" count=0 tab
  [ -n "$team" ] && [ -n "$agent" ] || return 1
  label="$team:$agent"
  tab="$(printf '\t')"
  local names
  names="$(agmsg_terminal_candidates)"
  [ -n "${AGMSG_TERMINAL_DRIVER:-}" ] && names="$AGMSG_TERMINAL_DRIVER"
  for name in $names; do
    agmsg_terminal_load "$name" >/dev/null 2>&1 || continue
    declare -F terminal_find_by_label >/dev/null 2>&1 || continue
    ids="$(terminal_find_by_label "$label" 2>/dev/null)" || continue
    while IFS= read -r line; do
      [ -n "$line" ] || continue
      # READER HALF (#1134): count only rows that are a pane in this driver's own
      # grammar. A malformed row is not a candidate, so it must not count as one:
      # counting it made one driver's garbage plus another driver's correct
      # pane look like two candidates, and the correct pane was refused with the
      # garbage. What this half guarantees is exactly that -- a driver that speaks
      # badly cannot suppress a driver that speaks well. It does NOT rely on the
      # drivers filtering their own output (the herdr emitter does, separately,
      # and that is a courtesy, not a contract this loop leans on), and it does
      # NOT decide whether a well-formed candidate is the right pane -- the
      # confirmation below does that. Two well-formed candidates still refuse.
      _agmsg_terminal_id_ok "$name" "$line" || continue
      count=$((count + 1))
      found="$name$tab$line"
    done <<EOF
$ids
EOF
  done
  [ "$count" -eq 1 ] || return 1
  # The count says one; this says it is the RIGHT one. The driver did the
  # filtering, and a driver whose filter is loose would hand back somebody else's
  # pane with no way for the count to notice. Ask the pane what label it carries,
  # through the op that reads a single pane, and require the answer.
  #
  # Through `terminal_label_of`, NOT a field of `terminal_team_observe`: the pair
  # does not sit in the same observation field for every driver. tmux has no
  # pane-label field of its own, so it publishes the pair as the KEY and its
  # label field is the constant `n/a:no_independent_field`; herdr's label field
  # is a real label and its key is a hash. Reading a fixed position asks the two
  # drivers different questions -- and asked of tmux, one whose answer can never
  # be the label, so on tmux the confirmation failed every single time and the
  # label path never once resolved. It shipped that way and every test stayed
  # green, because every test that reached a SUCCESS was a herdr test (#1122
  # review). The driver knows where its own label lives; ask it by name.
  #
  # REQUIRED, not "if it is there". A driver that found a pane by label but
  # cannot read that label back has not confirmed anything, and an unconfirmed
  # pane is exactly the thing this whole change refuses to take.
  #
  # AND WHAT IT DOES NOT CATCH, so that nobody reads more into it later: a label
  # that is simply WRONG. Asking the pane again returns the same wrong label,
  # because the pane is where the wrong value was written. This catches a driver
  # whose FILTER is loose -- a listing that answers with a pane it should not
  # have matched -- and nothing about whether the label on that pane belongs to
  # this seat. Deciding that needs evidence from outside the naming machinery
  # entirely (asking the seat to emit something and seeing which pane it lands
  # in); that is not this function and not this change.
  id="${found#*$tab}"
  name="${found%%$tab*}"
  agmsg_terminal_load "$name" >/dev/null 2>&1 || return 1
  declare -F terminal_label_of >/dev/null 2>&1 || return 1
  local seen
  seen="$(terminal_label_of "$id" 2>/dev/null)" || return 1
  [ "$seen" = "$label" ] || return 1
  printf '%s\n' "$found"
  return 0
}

# --- Codex seats under the shared app-server daemon (#1736) -----------------
# The two entry points below answer "which pane am I in" from the environment.
# For a Codex seat under the shared daemon that environment is the pane that
# STARTED the daemon, so it is replaced by the seat's own TUI environment
# (codex-own-pane.sh) or, when that cannot be proven, not used at all. Every
# other process (Claude Code, a Codex outside the daemon, no terminal) takes the
# original path unchanged.
_agmsg_codex_own_pane() {
  local d="${SKILL_DIR:-}" own
  if ! declare -F agmsg_codex_own_pane >/dev/null 2>&1; then
    [ -r "$d/scripts/lib/codex-own-pane.sh" ] || d="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
    # shellcheck disable=SC1091
    . "$d/scripts/lib/codex-own-pane.sh" 2>/dev/null || return 0
  fi
  own="$(agmsg_codex_own_pane)"
  if [ -n "$own" ]; then printf '%s\n' "$own"; return 0; fi
  # The same question for a grok session under its shared leader: the environment
  # is the leader starter's (grok-own-pane.sh). Answered only when a grok session
  # id is present, so every other process pays nothing.
  [ -n "${GROK_SESSION_ID:-}" ] || return 0
  if ! declare -F agmsg_grok_own_pane >/dev/null 2>&1; then
    d="${SKILL_DIR:-}"
    [ -r "$d/scripts/lib/grok-own-pane.sh" ] || d="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
    # shellcheck disable=SC1091
    . "$d/scripts/lib/grok-own-pane.sh" 2>/dev/null || return 0
  fi
  agmsg_grok_own_pane
}

# Run "$@" with the terminal variables replaced by the KEY=VALUE lines in $1.
_agmsg_with_terminal_env() {   # <own-pane output> <command...>
  local own="$1" line; shift
  (
    unset HERDR_ENV HERDR_SOCKET_PATH HERDR_PANE_ID TMUX TMUX_PANE AGMSG_COP_TUI_PID
    while IFS= read -r line; do
      case "$line" in
        HERDR_ENV=*|HERDR_SOCKET_PATH=*|HERDR_PANE_ID=*|TMUX=*|TMUX_PANE=*|AGMSG_COP_TUI_PID=*) export "${line%%=*}=${line#*=}" ;;
      esac
    done <<ENVLINES
${own#env}
ENVLINES
    "$@"
  )
}

# The nested decision as the resolver will see it: a Codex seat under the shared
# app-server carries the daemon's environment, which is replaced by its proved
# TUI's (codex-own-pane.sh) before anything is resolved, so the decision is made
# on that same environment and TUI pid. An own pane that could not be proven is
# reported by the resolver itself; no decision is made here for it.
_agmsg_terminal_nested_innermost_effective() {
  local own
  own="$(_agmsg_codex_own_pane)" || own=""
  case "$own" in
    '')       _agmsg_terminal_nested_innermost ;;
    unknown*) return 0 ;;
    *)        _agmsg_with_terminal_env "$own" _agmsg_terminal_nested_innermost ;;
  esac
}

agmsg_terminal_resolve_name() {
  local own
  own="$(_agmsg_codex_own_pane)" || own=""
  case "$own" in
    '') _agmsg_terminal_resolve_name_raw "$@" ;;
    unknown*)
      case "${own#unknown$'\t'}" in
        grok_*|cannot_tell_whether_under_grok_leader)
          echo "agmsg: this grok session runs under a leader shared with another grok, whose environment names that grok's pane, and its own pane could not be proven (${own#unknown$'\t'}) — nothing was written for it. To recover: reopen grok and run actas again, or open it with spawn.sh (spawn records the pane directly)" >&2 ;;
        *)
          echo "agmsg: this Codex seat runs under the shared app-server daemon, whose environment names another seat's pane, and its own pane could not be proven (${own#unknown$'\t'}) — nothing was written for it" >&2 ;;
      esac
      return 1 ;;
    *) _agmsg_with_terminal_env "$own" _agmsg_terminal_resolve_name_raw "$@" ;;
  esac
}

agmsg_terminal_self_env() {
  local own
  own="$(_agmsg_codex_own_pane)" || own=""
  case "$own" in
    '') _agmsg_terminal_self_env_raw "$@" ;;
    unknown*)
      case "${own#unknown$'\t'}" in
        grok_*|cannot_tell_whether_under_grok_leader) printf 'unknown:grok:shared_leader_pane_unproven:%s\n' "${own#unknown$'\t'}" ;;
        *) printf 'unknown:codex:shared_daemon_pane_unproven:%s\n' "${own#unknown$'\t'}" ;;
      esac ;;
    *) _agmsg_with_terminal_env "$own" _agmsg_terminal_self_env_raw "$@" ;;
  esac
}

# The one write of a placement record by the naming path below. A caller that
# writes on a seat's behalf from outside (scripts/internal/codex-pane-fill.sh,
# #2050) redefines it after sourcing this file, so that the write is a
# compare-and-set against the seat's role-session under that record's lock.
_agmsg_placement_write_record() {   # <record path> <row>
  agmsg_write_atomic "$1" "$2"
}

agmsg_terminal_name_self() {
  local sid="${1:-}" team="${2:-}" agent="${3:-}" project="${4:-}" type="${5:-}"
  local write_record="${6:-}" retire="${7:-}" instance="${8:-}" replace="${9:-}"
  AGMSG_PLACEMENT_REPLACED=""
  local _rp_spawn="" _rp_mtime="" _rp_prev=""
  [ -n "$team" ] && [ -n "$agent" ] || {
    echo "agmsg: terminal_name_self needs <team> and <agent>" >&2; return 1
  }

  # AGMSG_SELF_NAME=off: this process must NOT name its pane, whatever pair it
  # is handed. Checked HERE, in the one function every self-naming path ends in
  # (join at boot, actas, the action hook), not only in the action hook -- a
  # switch honoured by one path out of several is not a switch. The case that
  # needs it (#1096): spawn runs join.sh in the CALLER's process on behalf of
  # the new member; "self" below resolves through the caller's environment
  # (HERDR_PANE_ID, $TMUX/$TMUX_PANE), so without this the caller's pane is
  # renamed to the new member's label and key. spawn sets it on that one
  # subprocess; a seat joining by hand keeps naming itself.
  [ "${AGMSG_SELF_NAME:-on}" != off ] || return 0

  # The BARE sid, whatever the caller had. A terminal knows the id the CLI
  # published; the composite "<sid>.<pid>" exists only inside agmsg, and handing
  # it over asks a question no terminal can answer -- the answer comes back as
  # "this session cannot identify its own pane", which reads as a resolution
  # problem and is an identifier mismatch. That was a real defect at the actas
  # call site, and watch.sh had it before that. Normalising HERE instead of at
  # each caller is what stops the next entry point from repeating it: the
  # conversion is idempotent (bare -> bare, composite -> bare, empty -> empty),
  # so a caller cannot get it wrong by passing either form.
  if [ -n "$sid" ] && declare -F agmsg_instance_bare_sid >/dev/null 2>&1; then
    sid="$(agmsg_instance_bare_sid "$sid")"
  fi

  # No bare `x=$(cmd)` past this point. Under `set -e` a non-zero inside a command
  # substitution ends the CALLER before the status can be read -- the shape review
  # caught four times in this branch -- so every capture carries `|| rc=$?`.
  local resolved="" rc=0
  # #1563 review: an exclusive=1 driver present in this environment (e.g.
  # claude-desktop) skips the label lookup entirely -- it can never be a
  # nested terminal the way herdr-in-tmux legitimately is, so a stale
  # team:agent label written on some unrelated pane must not be allowed to
  # outrank it (reproduced: a single old labelled pane elsewhere was picked
  # over a live desktop session's own id).
  local _excl=""
  _excl="$(_agmsg_terminal_exclusive_present "$sid" 2>/dev/null)" || _excl=""
  # #1112: the label first, when it settles the question. Falls through silently
  # when it does not -- zero matches is the ordinary state before anything has
  # named this seat, and more than one means the label is not identifying here.
  # A Codex seat under the shared daemon skips it too: the labels written there
  # were derived from the daemon starter's pane and are not evidence (#1736).
  # Nested tmux/herdr (#1981): the label of a pane is one more thing an inherited
  # environment can point at, so it does not get to answer ahead of the
  # innermost-terminal decision; the resolver below applies that decision.
  # A caller replacing another seat's record (replace_claim) proved ITS OWN pane
  # from its terminal environment; a pane found by label is a different claim
  # and could name another pane than the one that was proved, so the label is
  # not consulted for it either.
  local _nest=""
  _nest="$(_agmsg_terminal_nested_innermost_effective 2>/dev/null)" || _nest=""
  if [ -z "$_excl" ] && [ -z "$_nest" ] && [ "$replace" != replace_claim ] && [ -z "$(_agmsg_codex_own_pane 2>/dev/null)" ]; then
    resolved="$(_agmsg_terminal_resolve_by_label "$team" "$agent" 2>/dev/null)" || resolved=""
  fi
  if [ -n "$resolved" ]; then
    :                                        # the label answered; skip the rest
  elif [ -n "$sid" ]; then
    resolved="$(agmsg_terminal_resolve_name "$sid")" || rc=$?
    [ "$rc" -eq 0 ] || return "$rc"        # unnamed: resolver printed the reason
  else
    # NO SID GIVEN is not "resolution failed" -- it is "there was no input to
    # resolve with", and folding the two into one value is the mistake this
    # branch keeps finding elsewhere. A terminal that needs no session id (tmux
    # reads $TMUX_PANE) still names the pane; one that needs it (herdr looks the
    # pane up BY agent session id) is SKIPPED, quietly, because nothing was asked
    # of it. The resolver's reason is dropped on purpose: it would report a
    # missing input as a failure, on every join, forever.
    #
    # The one reason that is NOT "nothing was asked of it": the process carries
    # both a tmux and a herdr environment and which one it is inside could not
    # be decided (#1981). That is said, so the caller's output can carry it.
    if [ "$_nest" = unknown ]; then
      echo "agmsg: did not name or record this pane: this process carries both a tmux and a herdr environment and which one it is inside could not be determined (nested terminals)." >&2
      return 0
    fi
    resolved="$(agmsg_terminal_resolve_name "" 2>/dev/null)" || rc=$?
    [ "$rc" -eq 0 ] || return 0            # skipped
  fi

  local tab terminal="" id=""
  tab="$(printf '\t')"
  terminal="${resolved%%$tab*}"
  id="${resolved#*$tab}"
  [ -n "$terminal" ] && [ -n "$id" ] && [ "$id" != "$resolved" ] || {
    echo "agmsg: terminal resolution returned no pane to name" >&2; return 1
  }

  # Capability is DATA (terminal.conf), not a test on the driver's name: a
  # terminal that cannot name a pane is skipped without a word, and a terminal
  # that grows the ability later needs no change here.
  #
  # record_without_name=1 (#1563 review) is the one exception: a driver with
  # no addressable pane to rename (claude-desktop) can still have its
  # placement RECORDED, so team.sh reports it by name instead of
  # unknown:no_placement_record. _no_rename skips only the terminal_name call
  # below -- the placement guard and the record write that follow apply
  # exactly as they do for any other driver.
  local caps="" _no_rename=0
  caps="$(agmsg_terminal_get "$terminal" capabilities 2>/dev/null)" || caps=""
  case " $caps " in
    *" name "*) ;;
    *)
      if [ "$(agmsg_terminal_get "$terminal" record_without_name 0)" = 1 ]; then
        _no_rename=1
      else
        return 0
      fi
      ;;
  esac

  agmsg_terminal_load "$terminal" || return 1

  # PLACEMENT GUARD (#1114, kept alongside #1112's label-first resolution): a
  # pane another seat's record already claims is not this seat's to NAME, MARK,
  # or RECORD, whichever path resolved it. The check sits here,
  # BEFORE the rename, because the rename is the act it exists to prevent: with
  # the shared-daemon environment #1112 describes, three codex seats resolve one
  # pane, and a check placed after the rename let each of them relabel and rekey
  # that pane (another seat's) and mark itself as named there, sparing only the
  # record. The resolved reference is known now, so the decision is made now.
  #
  # The claim scan needs agmsg_spawn_path (actas-lock.sh). When it cannot be
  # loaded the scan is skipped -- a caller that asked for `record` fails on that
  # below, with its own message; a caller that did not is not blocked by a
  # library it never needed.
  if ! declare -F agmsg_spawn_path >/dev/null 2>&1 \
     && [ -n "${SKILL_DIR:-}" ] && [ -r "$SKILL_DIR/scripts/lib/actas-lock.sh" ]; then
    # shellcheck disable=SC1090,SC1091
    . "$SKILL_DIR/scripts/lib/actas-lock.sh" 2>/dev/null || true
  fi
  if declare -F agmsg_spawn_path >/dev/null 2>&1; then
    local _claim_ref="" _claimed_by="" _claim_rc=0
    _claim_ref="$(agmsg_terminal_ref "$terminal" "$id" 2>/dev/null)" || _claim_ref=""
    # An actas names a seat that may have been another name in this very pane a
    # moment ago; only that caller passes the flag, and only after its claim won.
    if [ "$retire" = retire_previous ]; then
      _agmsg_placement_retire_previous "$_claim_ref" "$team" "$agent" "$instance" || true
    fi
    # Undecidable (this seat's own ref cannot be parsed, or its record path
    # cannot be built) is not "unclaimed": neither name nor record then.
    _claimed_by="$(_agmsg_placement_claimed_by "$_claim_ref" "$team" "$agent")" || _claim_rc=$?
    if [ "$_claim_rc" -ne 0 ]; then
      echo "agmsg: did not name or record this pane: this seat's own reference ('$_claim_ref') cannot be read as a pane, so whether another seat holds it cannot be decided. (#1114 placement guard, kept alongside #1112's label-first resolution.)" >&2
      return 0
    fi
    # A HOST terminal (terminal.conf host=1: the whole container or machine is
    # the terminal) has no pane for two seats to contend over. Its placement
    # names the host itself -- for claude-code-remote the session id, so a
    # record claiming the same reference is this same session -- and one
    # session seated in two teams under two names resolves that one placement
    # for both. Each seat keeps its own record; neither is a rival, and the
    # #1114 line would otherwise print on every command the second seat runs.
    if [ -n "$_claimed_by" ] && [ "$(agmsg_terminal_get "$terminal" host 0 2>/dev/null)" = 1 ]; then
      _claimed_by=""
    fi
    # replace_claim_session: the caller has no proof of its own but its session id;
    # the pane is replaceable only when the terminal says that session is live in
    # exactly this pane (herdr: agent_session == this sid). Anything else keeps
    # the refusal below.
    if [ -n "$_claimed_by" ] && [ "$replace" = replace_claim_session ]; then
      local _rs_want="" _rs_live="" _rs_tab
      _rs_tab="$(printf '\t')"
      _rs_want="$(_agmsg_placement_bare_pane_id "$_claim_ref" 2>/dev/null)" || _rs_want=""
      if [ -n "$sid" ] && [ -n "$_rs_want" ] && declare -F terminal_session_live >/dev/null 2>&1; then
        _rs_live="$(terminal_session_live "$sid" 2>/dev/null)" || _rs_live=""
        case "$_rs_live" in "live${_rs_tab}"*) [ "${_rs_live#"live${_rs_tab}"}" = "$_rs_want" ] && replace=replace_claim ;; esac
      fi
    fi
    # Nested terminals (tmux started inside a herdr pane): the seat inherits the
    # OUTER herdr environment, so "this pane" can resolve to the outer pane, which
    # belongs to whoever sits in it. A tmux environment next to a non-tmux pane is
    # not a proof of anything, so nothing is replaced there (the refusal below
    # says why).
    # The decision of the resolver (#1981) is what separates the two nestings: a
    # process the ancestry shows to be in a herdr pane that merely inherited TMUX
    # (herdr inside tmux) really is in the herdr pane it resolved to, so it is not
    # refused here; everything else that carries a tmux environment next to a
    # non-tmux pane still is.
    if [ -n "$_claimed_by" ] && [ "$replace" = replace_claim ] && [ "$terminal" != tmux ] \
       && [ "$_nest" != herdr ] \
       && { [ -n "${TMUX:-}" ] || [ -n "${TMUX_PANE:-}" ]; }; then
      # Return here rather than falling through: the takeovers below (dead
      # claimant, vanished team) would otherwise still drop the outer pane's
      # record and write this seat's under it.
      echo "agmsg: did not name or record this pane: this seat runs inside tmux but resolved the enclosing $terminal pane ($_claim_ref), and that pane may belong to another seat (nested terminals)." >&2
      return 0
    fi
    if [ -n "$_claimed_by" ] && [ "$replace" = replace_claim ] && [ "$write_record" = record ]; then
      # REPLACE (caller proved this pane is its own): a seat that typed `actas`
      # from INSIDE this pane, and whose caller established the pane from its
      # own terminal environment, may take over the record of another seat that
      # still claims it. The caller, not this function, holds the proof -- only
      # a caller that has one passes the flag; #1114's refusal stays for every
      # path that takes a pane from outside (spawn and friends). Nothing is
      # deleted here: the old record goes only AFTER this seat's own record has
      # been written (below), so a naming or write failure leaves it as it was.
      if ! declare -F compat_file_mtime >/dev/null 2>&1 \
         && [ -n "${SKILL_DIR:-}" ] && [ -r "$SKILL_DIR/scripts/lib/compat.sh" ]; then
        # shellcheck disable=SC1091
        . "$SKILL_DIR/scripts/lib/compat.sh" 2>/dev/null || true
      fi
      # EVERY record that points at this pane goes, not only the first one the
      # scan met: one left behind would refuse this seat again on its next
      # naming. Each is listed with its mtime now, before anything changes.
      _rp_spawn="$(agmsg_spawn_path "$team" "$agent" 2>/dev/null)" || _rp_spawn=""
      if [ -n "$_rp_spawn" ]; then
        local _rp_dir _rp_s _rp_all=""
        _rp_dir="$(dirname "$_rp_spawn")"
        _rp_all="$(_agmsg_placement_claimed_by "$_claim_ref" "$team" "$agent" all 2>/dev/null)" || _rp_all=""
        while IFS= read -r _rp_s; do
          [ -n "$_rp_s" ] || continue
          case $'\n'"$_rp_prev" in *$'\n'"$_rp_s"$'\t'*) continue ;; esac
          _rp_mtime="$(compat_file_mtime "$_rp_dir/spawn.$_rp_s" 2>/dev/null)" || _rp_mtime=""
          _rp_prev="${_rp_prev}${_rp_s}"$'\t'"${_rp_mtime}"$'\n'
        done <<RPEOF
$_claimed_by
$_rp_all
RPEOF
        _rp_spawn="$_rp_dir"
        _claimed_by=""
      fi
    fi
    if [ -n "$_claimed_by" ]; then
      # DEAD-CLAIMANT TAKEOVER (#1485): the claim above is otherwise
      # unconditional -- first-writer-wins, forever -- even once the claimant's
      # own session is long gone. Take the pane over ONLY when BOTH halves of
      # the stale-record condition are confirmed: the claimant's own last
      # recorded session is confirmably NOT the one sitting in this pane now,
      # AND this seat's OWN session IS. Both halves need a session id to ask
      # with; a caller with none (every action-hook caller routed through
      # self-name.sh) cannot ask either question and keeps refusing exactly as
      # every caller did before this existed.
      #
      # VANISHED-TEAM RECORD: a claimant whose team is no longer on disk is an
      # older placement. It is dropped, and the seat acting now takes the pane,
      # unless its owner is confirmed to be alive in this very pane. This needs
      # no session id; undecidable counts as not confirmed.
      local _took_over=0 _rival_spawn="" _role_path=""
      local _want_id=""
      _want_id="$(_agmsg_placement_bare_pane_id "$_claim_ref" 2>/dev/null)" || _want_id=""
      if true; then
        local _mine_spawn="" _claimant_here="unknown"
        _mine_spawn="$(agmsg_spawn_path "$team" "$agent" 2>/dev/null)" || _mine_spawn=""
        if [ -n "$_mine_spawn" ]; then
          _rival_spawn="$(dirname "$_mine_spawn")/spawn.$_claimed_by"
          _claimant_here="$(_agmsg_placement_claimant_here_now "$_rival_spawn" "$_claim_ref" 2>/dev/null)" || _claimant_here="unknown"
          # A record whose team no longer exists on disk is an older placement,
          # not a peer: unless its owner is confirmed to be in this very pane,
          # the seat acting now takes the pane and the old record is dropped.
          # Undecidable counts as not confirmed. Only a suffix that splits into
          # exactly one team and one agent, by name, can be judged this way; an
          # id-keyed record or an ambiguous suffix keeps the stricter rule below.
          if [ "$_claimant_here" != here ]; then
            local _cb_team="${_claimed_by%%__*}" _cb_rest="${_claimed_by#*__}" _cb_t _cb_exists=0
            # No separator at all leaves both halves equal to the whole name.
            case "$_claimed_by" in *__*) ;; *) _cb_rest="" ;; esac
            # Only positive evidence counts: a teams directory that cannot be
            # listed proves nothing about which teams exist.
            ls -1 "$(dirname "$(dirname "$_mine_spawn")")/teams" >/dev/null 2>&1 || _cb_rest=""
            case "$_cb_rest" in
              *__*|"") ;;
              *)
                case "$_cb_team" in
                  "") ;;
                  ????????-????-????-????-????????????) ;;
                  "$(_actas_lock_encode "$team")") ;;
                  *)
                    for _cb_t in "$(dirname "$(dirname "$_mine_spawn")")"/teams/*/; do
                      [ -d "$_cb_t" ] || continue
                      _cb_t="${_cb_t%/}"; _cb_t="${_cb_t##*/}"
                      [ "$(_actas_lock_encode "$_cb_t")" = "$_cb_team" ] && { _cb_exists=1; break; }
                    done
                    [ "$_cb_exists" -eq 0 ] && _took_over=1 ;;
                esac ;;
            esac
          fi
          if [ "$_took_over" -eq 0 ] && [ -n "$sid" ] && [ -n "$_want_id" ] && [ "$_claimant_here" = not_here ] && declare -F terminal_session_live >/dev/null 2>&1; then
            local _mine_live="" _tab
            _tab="$(printf '\t')"
            _mine_live="$(terminal_session_live "$sid" 2>/dev/null)" || _mine_live=""
            case "$_mine_live" in
              "live${_tab}"*)
                [ "${_mine_live#"live${_tab}"}" = "$_want_id" ] && _took_over=1 ;;
            esac
          fi
        fi
      fi
      # The decision above took a while (a liveness query). The same path is
      # not the same record: re-read it now, and only drop what still claims
      # this pane and whose owner is still not shown to be here. A record that
      # changed meanwhile is refused like any other claim.
      if [ "$_took_over" -eq 1 ]; then
        local _recheck="" _recheck_rc=0
        # The slow question first, the record re-read last: nothing slow sits
        # between the re-read and the removal.
        if [ "$(_agmsg_placement_claimant_here_now "$_rival_spawn" "$_claim_ref" 2>/dev/null)" = here ]; then
          _took_over=0
        else
          _recheck="$(_agmsg_placement_claimed_by "$_claim_ref" "$team" "$agent")" || _recheck_rc=$?
          if [ "$_recheck_rc" -ne 0 ] || [ "$_recheck" != "$_claimed_by" ]; then
            _took_over=0
          fi
        fi
      fi
      if [ "$_took_over" -eq 1 ]; then
        # The claimant's role stays registered -- every other field of its
        # record is untouched -- only the naming mark it can no longer back up
        # is dropped, so a later reader does not find it still asserting this
        # pane (role-session.sh's own agmsg_role_session_record already
        # preserves named_ref across an unrelated re-record, so leaving a stale
        # one here would otherwise survive indefinitely). Best-effort, like
        # every other write in this family: nothing here may fail the naming
        # this seat is about to do.
        _role_path="$(dirname "$_rival_spawn")/role-session.${_rival_spawn##*/spawn.}"
        if ! declare -F agmsg_role_session_clear_named_at >/dev/null 2>&1 \
           && [ -n "${SKILL_DIR:-}" ] && [ -r "$SKILL_DIR/scripts/lib/role-session.sh" ]; then
          # shellcheck disable=SC1090,SC1091
          . "$SKILL_DIR/scripts/lib/role-session.sh" 2>/dev/null || true
        fi
        declare -F agmsg_role_session_clear_named_at >/dev/null 2>&1 \
          && agmsg_role_session_clear_named_at "$_role_path" 2>/dev/null
        # The old record goes, so it does not warn again on the next action.
        rm -f "$_rival_spawn"
        echo "agmsg: dropped the older placement record $_claimed_by, which pointed at this seat's pane." >&2
        # Fall through: this pane is this seat's to name/mark/record now.
      else
        # A claimant whose name ends in THIS seat's name may be this seat under a
        # team no longer on disk (the exact rule cannot tell, and stays closed);
        # the way out is then the file, not a seat.
        local _self_hint=""
        case "$_claimed_by" in
          *"__$(_actas_lock_encode "$agent")")
            _self_hint=" If '$_claimed_by' is this seat under a team that no longer exists, remove run/spawn.$_claimed_by." ;;
        esac
        if [ "${_claimant_here:-}" = codex_unreadable ]; then
          _self_hint="$_self_hint That seat is a Codex seat, and whether it is still running cannot be read from the terminal (its commands run under a shared app-server), so the record was not treated as stale."
        fi
        echo "agmsg: did not name or record this pane: this seat resolved $_claim_ref, and that pane is already recorded as $_claimed_by's. Keeping that seat's name and record. To keep this seat instead, drop or despawn that seat (or remove run/spawn.$_claimed_by) and act again.$_self_hint (#1114 placement guard, kept alongside #1112's label-first resolution.)" >&2
        return 0
      fi
    fi
  fi

  # AGMSG_TERMINAL_NAMING=off suppresses the VISIBLE label and nothing else. The
  # key stays, always, because it is addressing rather than decoration — the name
  # the TERMINAL knows the agent by, in its own namespace.
  #
  # Narrower than an earlier revision of this comment claimed, and the difference
  # matters: `peek`, `poke` and `despawn` in THIS repo resolve through the
  # placement record's pane id. team status and fix also verify the terminal's
  # expected name; herdr may retain a name chosen outside agmsg. Dropping its
  # key does not make a member unreachable to agmsg. Saying it did pointed at
  # the wrong thing to protect.
  # A caller that genuinely wants no terminal writes at all is describing the
  # `plain` terminal.
  #
  # The env var is read HERE and handed to the driver as a mode, so the policy
  # has one home and each driver only carries it out. Read at call time, not
  # cached: a value cached at source time is a value nobody can change.
  local name_mode=""
  case "${AGMSG_TERMINAL_NAMING:-}" in
    off) name_mode=key ;;
  esac

  local out=""
  rc=0
  if [ "$_no_rename" -ne 1 ]; then
    out="$(terminal_name "$id" "$team" "$agent" "$name_mode")" || rc=$?
    if [ "$rc" -ne 0 ]; then
      echo "agmsg: could not name this $terminal pane for $team:$agent${out:+ ($out)}" >&2
      return "$rc"
    fi
  fi

  # Named (or, for a record_without_name=1 driver, resolved with nothing to
  # rename). Leave the mark that says so -- "agmsg named pane <ref> of server
  # generation <epoch> for this seat" -- in the seat's role-session record, so
  # the next action reads one file instead of calling the terminal (see
  # agmsg_self_name_on_action). Every path that names writes the same mark
  # here, which is what makes "whichever path runs first" produce the same
  # state. Best-effort: a mark that cannot be written costs one round trip on
  # the next action, nothing else, and must never turn a successful naming
  # into a failure.
  if ! declare -F agmsg_role_session_mark_named >/dev/null 2>&1 \
     && [ -n "${SKILL_DIR:-}" ] && [ -r "$SKILL_DIR/scripts/lib/role-session.sh" ]; then
    # shellcheck disable=SC1091
    . "$SKILL_DIR/scripts/lib/role-session.sh" 2>/dev/null || true
  fi
  if declare -F agmsg_role_session_mark_named >/dev/null 2>&1; then
    agmsg_role_session_mark_named "$team" "$agent" \
      "$(agmsg_terminal_ref "$terminal" "$id")" "$(agmsg_terminal_epoch "$terminal")" \
      "$project" "$type" || true
  fi

  # Whether that ALSO makes this pane the seat's recorded placement is the
  # caller's claim to make, not this function's. The claim is legitimate because
  # this function only ever names the CALLER'S OWN pane -- resolved from the
  # caller's session id or, with an empty sid, its environment (above) -- so
  # `record` asserts "the pane I just resolved as mine is where I live". The
  # callers that pass it are exactly the self-locating ones: SessionStart and
  # actas name the seat as it starts, and the action hook (self-name.sh) does the
  # same on every action for a hand-started seat that was never recorded (#1109).
  # A future path that names a pane it was HANDED -- batch relabeling of someone
  # else's pane -- must NOT pass record: it is not that seat and cannot speak for
  # its placement. (spawn records too, but writes the record itself for the CHILD
  # pane it created; it does not reach this line.)
  [ "$write_record" = record ] || return 0

  # The record is what despawn/peek/poke resolve through, so it is written only
  # after the driver has actually named the pane.
  if ! declare -F agmsg_spawn_path >/dev/null 2>&1; then
    [ -n "${SKILL_DIR:-}" ] && [ -r "$SKILL_DIR/scripts/lib/actas-lock.sh" ] || {
      echo "agmsg: named the pane but cannot record it (no actas-lock.sh)" >&2; return 1
    }
    # shellcheck disable=SC1091
    . "$SKILL_DIR/scripts/lib/actas-lock.sh" || {
      echo "agmsg: named the pane but cannot record it" >&2; return 1
    }
  fi

  local rec="" ref=""
  rec="$(agmsg_spawn_path "$team" "$agent")" || rc=$?
  ref="$(agmsg_terminal_ref "$terminal" "$id")" || rc=$?
  [ "$rc" -eq 0 ] && [ -n "$rec" ] && [ -n "$ref" ] || {
    echo "agmsg: named the pane but could not build its record path" >&2; return 1
  }
  # The claim check that used to sit here now sits BEFORE the rename (above):
  # a claimed pane is neither named nor marked nor recorded.

  mkdir -p "$(dirname "$rec")" 2>/dev/null || true
  # Atomic (temp + rename): a failed write must not truncate a correct existing
  # record. agmsg_write_atomic adds the trailing newline, so pass the row without.
  _agmsg_placement_write_record "$rec" "$(printf '%s\t%s\t%s' "$ref" "$project" "$type")" 2>/dev/null || {
    echo "agmsg: named the pane but could not write its record ($rec)" >&2; return 1
  }
  # This seat's record is in place: now the record it replaced can go. The
  # claimant's role stays registered; only the naming mark it can no longer back
  # up is dropped (see the dead-claimant takeover above).
  # _rp_prev holds one "<suffix>\t<mtime>" line per replaced record and
  # _rp_spawn their run directory; AGMSG_PLACEMENT_REPLACED carries the lines.
  if [ -n "$_rp_prev" ] && [ -n "$_rp_spawn" ]; then
    if ! declare -F agmsg_role_session_clear_named_at >/dev/null 2>&1 \
       && [ -n "${SKILL_DIR:-}" ] && [ -r "$SKILL_DIR/scripts/lib/role-session.sh" ]; then
      # shellcheck disable=SC1090,SC1091
      . "$SKILL_DIR/scripts/lib/role-session.sh" 2>/dev/null || true
    fi
    local _rp_line _rp_s
    while IFS= read -r _rp_line; do
      [ -n "$_rp_line" ] || continue
      _rp_s="${_rp_line%%$'\t'*}"
      declare -F agmsg_role_session_clear_named_at >/dev/null 2>&1 \
        && agmsg_role_session_clear_named_at "$_rp_spawn/role-session.$_rp_s" 2>/dev/null
      rm -f "$_rp_spawn/spawn.$_rp_s"
    done <<RPEOF
$_rp_prev
RPEOF
    AGMSG_PLACEMENT_REPLACED="${_rp_prev%$'\n'}"
  fi
  return 0
}

# Load the terminal registry from a caller running under `set -e`, and name this
# pane -- the whole of what join / actas / SessionStart need, in one line each.
#
# The source is wrapped in the errexit lift for the reason measured on 2026-08-31:
# on bash 3.2 (macOS /bin/bash) a failure inside a sourced file fires the CALLER's
# `set -e` even when the source sits on the left of `||`, so the guard arm is not
# merely skipped, it is UNREACHABLE. join and actas must never die because a
# terminal could not be named, so the lift is the difference between a warning and
# a broken command on macOS.
#
# Sourced BY the registry, so this function exists only once the registry is
# loaded; callers that cannot source it at all simply never name a pane, which is
# the same outcome as a terminal without the capability.
#
#   agmsg_terminal_name_self_safe <session_id> <team> <agent> <project> <type>
agmsg_terminal_name_self_safe() {
  local _rc=0 _restore_e=0
  case $- in *e*) _restore_e=1 ;; esac
  set +e
  agmsg_terminal_name_self "$@"
  _rc=$?
  [ "$_restore_e" = 1 ] && set -e
  return "$_rc"
}

# ---------------------------------------------------------------------------
# Locators: the one grammar for "a pane, in an instance, of a kind" (#1055, #1152).
#
#   <kind>:<driver id>, where a qualified driver's id is <instance>:<pane>:
#     herdr:/run/jugemu.sock:w1:p7      instance = the server's socket path
#     tmux:/tmp/tmux-501/default:%4     instance = the socket path
#     plain:iterm:/dev/ttys040          instance = the emulator adapter name
#     orca:local:term_<uuid>             instance = Orca's one local runtime
#
# Pane ids repeat across instances (two herdr sessions both own a w1:p2; tmux
# has one id space per socket), so a pane id alone can name a live pane in
# another instance -- measured 2026-09-11 when a repair resolved in one session
# landed in another's pane. A locator carries the instance, and every reader
# of one goes through the SAME driver-level split (_agmsg_terminal_id_split,
# below _agmsg_placement_split and agmsg_locator_compose's own round-trip
# check): one grammar per kind, held once, in the driver that owns it.
#
# The registry owns the outer shape (kind + id) and asks the KIND's driver for
# the boundary inside its id (`terminal_id_split`): how an id separates its
# instance from its pane is the driver's grammar, held once, in the driver.
# An instance may contain spaces. Herdr instances
# containing a colon use the registry's versioned encoding (`v2:` plus percent
# escapes), so an older reader sees an invalid qualified id and refuses it
# rather than routing to a different socket. Control characters remain rejected.
#
# agmsg_locator_compose <kind> <instance> <pane>   -> "<kind>:<instance>:<pane>"  rc 0
#   rc 2, nothing on stdout, one named reason on stderr:
#     unknown_kind | instance_malformed | pane_malformed
#   (pane_malformed also covers the driver refusing "<instance>:<pane>" as
#   one id -- a bare pane with no instance or a pane outside the grammar; the
#   registry does not guess which half)
# Does not replace the caller's loaded driver: the kind's driver is consulted
# through _agmsg_terminal_id_ok / _agmsg_terminal_id_split, which load it in
# a subshell when it is not the loaded one.

_agmsg_locator_kind_ok() {   # <kind>
  case "$1" in ''|*[!A-Za-z0-9_-]*) return 1 ;; esac
  [ -d "$(agmsg_terminal_dir "$1" 2>/dev/null)" ]
}

_agmsg_locator_instance_ok() {   # <instance>
  case "$1" in ''|*[[:cntrl:]]*) return 1 ;; esac
  return 0
}

# Encode/decode the instance component in one place. Herdr pane ids already use
# a colon between workspace and pane, so a raw socket colon cannot be separated
# reliably by an older reader. Only herdr needs the versioned form today; tmux's
# driver splits its socket from the final pane sigil and already round-trips it.
_agmsg_locator_instance_encode() {   # <kind> <instance>
  local kind="$1" instance="$2" encoded
  _agmsg_locator_instance_ok "$instance" || return 1
  if [ "$kind" = herdr ]; then
    case "$instance" in
      *:*)
        encoded="${instance//%/%25}"
        encoded="${encoded//:/%3A}"
        printf 'v2:%s\n' "$encoded"
        return 0
        ;;
    esac
  fi
  printf '%s\n' "$instance"
}

_agmsg_locator_instance_decode() {   # <kind> <encoded-instance>
  local kind="$1" encoded="$2" payload out chunk rest code
  _agmsg_locator_instance_ok "$encoded" || return 1
  if [ "$kind" != herdr ]; then
    printf '%s\n' "$encoded"
    return 0
  fi
  case "$encoded" in
    v2:*)
      payload="${encoded#v2:}"
      [ -n "$payload" ] || return 1
      out=""
      while :; do
        case "$payload" in
          *%*)
            chunk="${payload%%\%*}"
            rest="${payload#*%}"
            [ "${#rest}" -ge 2 ] || return 1
            # NOT `${rest%${rest#??}}`: that idiom re-uses ${rest#??}'s VALUE as a
            # glob PATTERN, and a value containing a backslash (e.g. a Windows path
            # inside HERDR_SOCKET_PATH, "C:\Users\...") gets re-interpreted -- each
            # backslash escapes the following character, so the pattern silently
            # stops matching any suffix of $rest and `%` leaves it unchanged. `code`
            # then holds the ENTIRE remainder instead of two hex digits, which never
            # matches 25/3A below and this decode refuses with pane_malformed on any
            # herdr instance whose socket path contains a backslash. Measured and
            # reproduced on Windows; substring expansion below does not re-parse its
            # result as a pattern, so it is immune. `${var:offset:length}` is plain
            # bash substring expansion (bash 2.0+), not the 4.2+ negative-offset
            # form, so no bash 3.2 compatibility concern.
            code="${rest:0:2}"
            case "$code" in
              25) out="${out}${chunk}%" ;;
              3A) out="${out}${chunk}:" ;;
              *) return 1 ;;
            esac
            payload="${rest#??}"
            ;;
          *) out="${out}${payload}"; break ;;
        esac
      done
      _agmsg_locator_instance_ok "$out" || return 1
      printf '%s\n' "$out"
      ;;
    *)
      case "$encoded" in *:*) return 1 ;; esac
      printf '%s\n' "$encoded"
      ;;
  esac
}

# Fence fields use the same instance codec. Version 2 is carried in the field
# name rather than in the value: every printable instance is legal, so no value
# prefix can be reserved without colliding with an old record. A reader that
# predates this format sees an unknown field and refuses it; it cannot route a
# write to the wrong socket.
agmsg_fence_compose() {   # <kind> <instance> <anchor>
  local kind="$1" instance="$2" anchor="$3" encoded
  _agmsg_locator_instance_ok "$instance" || return 1
  encoded="$(_agmsg_locator_instance_encode "$kind" "$instance")" || return 1
  if [ "$kind" = herdr ]; then
    case "$encoded" in
      v2:*) printf 'fence-v2=%s:%s\n' "${encoded#v2:}" "$anchor"; return 0 ;;
    esac
  fi
  printf 'fence=%s:%s\n' "$encoded" "$anchor"
}

agmsg_fence_split() {   # <kind> <fence-field> -> <instance>\t<anchor>
  local kind="$1" fence="$2" value encoded instance anchor version=legacy
  case "$fence" in
    fence=*:*) value="${fence#fence=}" ;;
    fence-v2=*:*) value="${fence#fence-v2=}"; version=v2 ;;
    *) return 1 ;;
  esac
  [ "$version" = legacy ] || [ "$kind" = herdr ] || return 1
  encoded="${value%%:*}"; anchor="${value#*:}"
  [ "$version" = v2 ] && encoded="v2:$encoded"
  instance="$(_agmsg_locator_instance_decode "$kind" "$encoded")" || return 1
  printf '%s\t%s\n' "$instance" "$anchor"
}

# The kind's own split of its id: "<instance>\t<pane>", or rc 1 when the id is
# not a qualified one. Direct when that driver is loaded; a subshell load
# otherwise (the same posture as _agmsg_terminal_id_ok).
_agmsg_terminal_id_split() {   # <kind> <id>
  local kind="$1" id="$2" halves instance pane decoded
  _agmsg_locator_kind_ok "$kind" || return 1
  if [ "$kind" = "$_AGMSG_TERMINAL_LOADED" ]; then
    declare -F terminal_id_split >/dev/null 2>&1 || return 1
    halves="$(terminal_id_split "$id")" || return 1
  else
    halves="$( agmsg_terminal_load "$kind" >/dev/null 2>&1 || exit 1
      declare -F terminal_id_split >/dev/null 2>&1 || exit 1
      terminal_id_split "$id" )" || return 1
  fi
  instance="${halves%%$'\t'*}"; pane="${halves#*$'\t'}"
  decoded="$(_agmsg_locator_instance_decode "$kind" "$instance")" || return 1
  printf '%s\t%s\n' "$decoded" "$pane"
}

agmsg_locator_compose() {   # <kind> <instance> <pane>
  local kind="$1" instance="$2" pane="$3" id encoded
  _agmsg_locator_kind_ok "$kind"         || { echo "agmsg: locator: unknown_kind" >&2; return 2; }
  _agmsg_locator_instance_ok "$instance" || { echo "agmsg: locator: instance_malformed" >&2; return 2; }
  case "$pane" in ''|*[[:cntrl:]]*) echo "agmsg: locator: pane_malformed" >&2; return 2 ;; esac
  encoded="$(_agmsg_locator_instance_encode "$kind" "$instance")" \
    || { echo "agmsg: locator: instance_malformed" >&2; return 2; }
  id="$encoded:$pane"
  _agmsg_terminal_id_ok "$kind" "$id"    || { echo "agmsg: locator: pane_malformed" >&2; return 2; }
  # The driver must split it back into the same halves, or the grammar and the
  # composition disagree about where the instance ends.
  [ "$(_agmsg_terminal_id_split "$kind" "$id")" = "$(printf '%s\t%s' "$instance" "$pane")" ] \
    || { echo "agmsg: locator: pane_malformed" >&2; return 2; }
  printf '%s:%s:%s\n' "$kind" "$encoded" "$pane"
}

# Qualify a canonical ref using the owning driver's own instance rules. A bare
# result is retained only when the driver explicitly says it has no instance;
# an unknown or malformed answer is a refusal, not permission to guess.
agmsg_terminal_ref_qualify() {   # <canonical-ref>
  local ref="$1" kind parts instance pane
  _agmsg_terminal_ref_parse "$ref" || return 1
  kind="$_AGMSG_REF_TERM"
  agmsg_terminal_load "$kind" >/dev/null 2>&1 || return 1
  declare -F terminal_instance_for_ref >/dev/null 2>&1 || {
    echo "agmsg: $kind driver cannot resolve a locator instance" >&2
    return 2
  }
  parts="$(terminal_instance_for_ref "$ref")" || return 1
  case "$parts" in
    n/a:bare) printf '%s\n' "$ref"; return 0 ;;
    n/a:*) echo "agmsg: $kind driver returned an unsupported locator instance result" >&2; return 2 ;;
    unknown:*) echo "agmsg: $kind driver could not resolve locator instance (${parts#unknown:})" >&2; return 2 ;;
  esac
  case "$parts" in
    *$'\t'*) ;;
    *) echo "agmsg: $kind driver returned a malformed locator instance" >&2; return 2 ;;
  esac
  instance="${parts%%$'\t'*}"; pane="${parts#*$'\t'}"
  [ -n "$instance" ] && [ -n "$pane" ] || {
    echo "agmsg: $kind driver returned a malformed locator instance" >&2
    return 2
  }
  case "$instance$pane" in *$'\t'*)
    echo "agmsg: $kind driver returned a malformed locator instance" >&2
    return 2 ;;
  esac
  agmsg_locator_compose "$kind" "$instance" "$pane"
}


# Every pane every terminal can see, as (kind, instance, pane) TRIPLES.
#
# A BARE PANE ID IS NOT AN ADDRESS. Measured on this machine, 2026-09-11: two
# herdr instances were running, and enumerating both produced 52 rows in which
# `w1:p1`, `w1:p2`, `w1:p4`, `w1:p5` and `w1:p7` each appeared TWICE -- the same
# id naming a different pane, and a different team's seat, in each instance. The
# tmux side has had the same property since #1051 (`%0` exists on every server).
# So nothing here ever emits a pane id on its own; the instance travels with it,
# and the instance is the value that makes the row answerable again -- a socket
# path, not a display name.
#
# THREE ROW KINDS, because three things happen and collapsing any two of them
# loses the one that matters:
#
#   <kind><TAB><instance><TAB><pane>   a pane was observed there
#   !<TAB><kind><TAB><instance>        that instance could not be read
#   !!<TAB><kind>                      that terminal's INSTANCE LIST could not be
#                                      read, so no instance can even be named
#   ?<TAB><kind>                       that terminal cannot enumerate at all
#
# FOUR CAUSES, FOUR ROWS, and none of them folded. `?` is a CONFIGURATION in
# which the question has no answer and a caller can stop asking. `!` is one hole
# in an otherwise good answer. `!!` is a terminal we could not open at all --
# which looks identical to `?` from the outside and is the opposite instruction
# to a caller (retry, not give up). Collapsing any pair of these is how "we could
# not look" becomes "there is nobody there", which is the failure this whole
# sweep exists to avoid.
#
# rc is 0 whenever the walk itself ran. A caller decides what to do about `!` and
# `?` rows; this function does not decide for it.
agmsg_terminal_enumerate() {
  local was name out orc rc=0
  was="${_AGMSG_TERMINAL_LOADED:-}"
  for name in $(agmsg_terminal_candidates); do
    if ! agmsg_terminal_load "$name" >/dev/null 2>&1; then
      printf '?\t%s\n' "$name"
      continue
    fi
    if ! declare -F terminal_enumerate_panes >/dev/null 2>&1; then
      printf '?\t%s\n' "$name"
      continue
    fi
    # CAPTURED, not piped. `op | while read` reports the WHILE's status, so the
    # op could fail outright and the loop would report success over an empty
    # stream -- "that terminal has no panes", which is the exact confusion this
    # function exists to prevent. The capture is also written errexit-safe: a
    # bare `out=$(...)` followed by `$?` kills a caller that has `set -e` before
    # the row is ever printed.
    if out="$(terminal_enumerate_panes 2>/dev/null)"; then orc=0; else orc=$?; fi
    if [ "$orc" -ne 0 ]; then
      printf '!!\t%s\n' "$name"
      continue
    fi
    printf '%s\n' "$out" | while IFS= read -r row; do
      [ -n "$row" ] || continue
      case "$row" in
        '!'*) printf '!\t%s\t%s\n' "$name" "${row#*	}" ;;
        *)    printf '%s\t%s\n' "$name" "$row" ;;
      esac
    done
  done
  # Leave the caller with the driver it had. Loading one is a global side effect
  # and this function is a reader.
  #
  # NO DRIVER is a state too, and the version that only restored a NAMED driver
  # left the LAST candidate loaded when the caller had none -- so a caller that
  # deliberately held no driver got one, silently, from a function it called to
  # read (found in review). Unsetting the ops is what "none" means here, and it
  # is the same teardown `agmsg_terminal_load` does before it loads.
  if [ -n "$was" ]; then
    agmsg_terminal_load "$was" >/dev/null 2>&1 || rc=1
  else
    _agmsg_terminal_unset_ops
    _AGMSG_TERMINAL_LOADED=""
  fi
  return "$rc"
}
