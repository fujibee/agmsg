#!/usr/bin/env bash
# dots terminal driver — a Dot on its own cloud computer, woken by scheduled
# checks. Sourced by the terminals registry into the caller's context;
# terminal_* only, no set -e/-u.
#
# The computer is the terminal: no pane to peek, poke, spawn, despawn, arrange
# or name, so this driver reports `where` and nothing else (the ceiling muse and
# claude-desktop have). It shows nothing of itself in the environment, so it is
# present only when run/install-terminal records it (install --terminal dots);
# the placement id is the locator in run/dots-locator, or `dots` before one
# exists.

terminal_check() { echo ok; return 0; }

terminal_describe() {
  printf 'name=dots\n'
  printf 'backend=Dots (scheduled-check agent on its own cloud computer)\n'
  printf 'capabilities=where\n'
}

_dots_recorded() {
  local rec=""
  [ -n "${SKILL_DIR:-}" ] || return 1
  { IFS= read -r rec < "$SKILL_DIR/run/install-terminal"; } 2>/dev/null || true
  [ "$rec" = dots ]
}

_dots_id() {
  local loc=""
  { IFS= read -r loc < "$SKILL_DIR/run/dots-locator"; } 2>/dev/null || true
  case "$loc" in ''|*[!0123456789abcdef]*) loc="" ;; esac
  printf '%s\n' "${loc:-dots}"
}

terminal_id_ok() {   # <id>
  local id="$1"
  [ -n "$id" ] || return 1
  case "$id" in *$'\t'*|*$'\n'*|*$'\r'*) return 1 ;; esac
  return 0
}

# Present iff the install records dots; stdout is the placement id.
terminal_detect() {
  _dots_recorded || return 1
  _dots_id
  return 0
}

terminal_self_env() {
  if ! _dots_recorded; then printf 'n/a:not_in_terminal\n'; return 0; fi
  _dots_id
}

terminal_epoch() { printf 'n/a:no_generation\n'; }
terminal_where() { printf 'n/a:no_container_concept\n'; return 0; }
terminal_pane_state() { echo unknown; return 13; }

_dots_unsupported() {   # <verb>
  printf 'unsupported: dots terminal driver does not implement %s — a Dot has no addressable pane\n' "$1" >&2
  return 13
}
terminal_spawn()   { _dots_unsupported "spawn"; }
terminal_despawn() { _dots_unsupported "despawn"; }
terminal_peek()    { _dots_unsupported "peek"; }
terminal_poke()    { _dots_unsupported "poke"; }
terminal_arrange() { _dots_unsupported "arrange"; }
terminal_name()    { _dots_unsupported "name"; }

terminal_expected_label() { printf 'n/a:no_addressable_pane\n'; }
terminal_instance_for_ref() { printf 'n/a:bare\n'; }
terminal_team_observe() {
  printf 'n/a:no_addressable_pane\tn/a:no_addressable_pane\tn/a:no_addressable_pane\tn/a:no_addressable_pane\n'
}
