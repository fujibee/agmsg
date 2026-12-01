#!/usr/bin/env bash
# claude-code-remote terminal driver — a Claude Code session running inside a
# Claude Duet (CCR) container.
#
# Sourced by the terminals registry into the caller's context. terminal_* only,
# no set -e/-u.
#
# Why this driver exists: a CCR container has no pane at all, and each turn may
# run in a fresh session of the same container (the always-on-agent scope).
# Without a driver keyed on CLAUDE_CODE_REMOTE, such a session either resolves
# as "no addressable pane" or inherits a stale pane env var left behind by
# something else. This driver gives it its own identity: present and
# addressable by session id, host=1 (the whole container is the terminal), no
# pane to peek/poke/spawn/arrange/name.
#
# MEASURED 2026-11-30: CLAUDE_CODE_REMOTE is set on a CCR surface;
# CLAUDE_CODE_REMOTE_ENVIRONMENT_TYPE=cloud_default and
# CLAUDE_CODE_CCR_SURFACE=tag were also observed, but are not required for
# detection -- CLAUDE_CODE_REMOTE alone is the marker this driver keys on,
# since the other two are host details, not every surface need carry the same
# values. CLAUDE_CODE_SESSION_ID / CLAUDE_CODE_HOST_SESSION_ID were not
# separately measured on CCR; both are tried below, the same order
# claude-desktop uses, since CCR's own session-id variable is unconfirmed.

terminal_check() { echo ok; return 0; }

terminal_describe() {
  printf 'name=claude-code-remote\n'
  printf 'backend=Claude Code via Claude Duet (CCR remote session)\n'
  printf 'capabilities=where\n'
}

# ABI hook: is <id> usable as a placement id? Same framing-safety check as
# claude-desktop's own _claude_desktop_id_ok -- a tab, newline or carriage
# return would corrupt a tab-separated placement record.
_claude_code_remote_id_ok() {   # <id>
  local id="$1"
  [ -n "$id" ] || return 1
  case "$id" in *$'\t'*|*$'\n'*|*$'\r'*) return 1 ;; esac
  return 0
}

terminal_id_ok() {   # <id>
  _claude_code_remote_id_ok "$1"
}

# record op: PRESENCE is the exit code (0 iff CLAUDE_CODE_REMOTE is set, any
# value), SELF-ID is stdout (the caller's argument if non-empty, else the
# environment). Same two-fact shape as every other terminal driver here
# (2026-08-31).
terminal_detect() {
  local sid="${1:-}"
  [ -n "${CLAUDE_CODE_REMOTE:-}" ] || return 1
  if [ -z "$sid" ]; then sid="${CLAUDE_CODE_SESSION_ID:-}"; fi
  if [ -z "$sid" ]; then sid="${CLAUDE_CODE_HOST_SESSION_ID:-}"; fi
  if [ -n "$sid" ] && _claude_code_remote_id_ok "$sid"; then
    printf '%s\n' "$sid"
  else
    echo "claude-code-remote: no usable session id (neither the caller's argument nor the CLAUDE_CODE_SESSION_ID or CLAUDE_CODE_HOST_SESSION_ID environment variables) — cannot identify this session" >&2
  fi
  return 0
}

# Same fallback order as terminal_detect; same contract as orca/claude-desktop's
# own terminal_self_env.
terminal_self_env() {
  local sid="${1:-}"
  if [ -z "$sid" ]; then sid="${CLAUDE_CODE_SESSION_ID:-}"; fi
  if [ -z "$sid" ]; then sid="${CLAUDE_CODE_HOST_SESSION_ID:-}"; fi
  if [ -z "${CLAUDE_CODE_REMOTE:-}" ]; then
    printf 'n/a:not_in_terminal\n'
    return 0
  fi
  if [ -z "$sid" ] || ! _claude_code_remote_id_ok "$sid"; then
    printf 'unknown:claude_code_remote_session_id_unset_or_malformed\n'
    return 0
  fi
  printf '%s\n' "$sid"
}

# CCR exposes no generation witness of its own.
terminal_epoch() {
  printf 'n/a:no_generation\n'
}

# READ op: a CCR session has no notion of a container-within-the-container
# (no window, no tab, no split) -- a decided fact, not a failed read.
terminal_where() {
  printf 'n/a:no_container_concept\n'
  return 0
}

# No addressable pane exists -- same permanent-absence answer plain's own
# terminal_pane_state gives (13), never 0 (a caller deletes the placement
# record on a `gone` answer alone, and this driver can never honestly give one).
terminal_pane_state() { echo unknown; return 13; }

_claude_code_remote_unsupported() {   # <verb>
  printf 'unsupported: claude-code-remote terminal driver does not implement %s — this is a CCR container, which has no addressable pane\n' "$1" >&2
  return 13
}
terminal_spawn()   { _claude_code_remote_unsupported "spawn"; }
terminal_despawn() { _claude_code_remote_unsupported "despawn"; }
terminal_peek()    { _claude_code_remote_unsupported "peek"; }
terminal_poke()    { _claude_code_remote_unsupported "poke"; }
terminal_arrange() { _claude_code_remote_unsupported "arrange"; }
terminal_name()    { _claude_code_remote_unsupported "name"; }

# No independent agent key to compare — this driver never names a pane.
terminal_expected_label() { printf 'n/a:no_addressable_pane\n'; }
# One container, not an instance of a multiplexer: its ref is already complete.
terminal_instance_for_ref() { printf 'n/a:bare\n'; }

# No activity, label, key or title concept of its own.
terminal_team_observe() {
  printf 'n/a:no_addressable_pane\tn/a:no_addressable_pane\tn/a:no_addressable_pane\tn/a:no_addressable_pane\n'
}
