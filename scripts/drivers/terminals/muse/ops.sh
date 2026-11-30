#!/usr/bin/env bash
# muse terminal driver — Meta's Muse agent, which runs in a hosted Linux VM.
#
# Sourced by the terminals registry into the caller's context. terminal_* only,
# no set -e/-u.
#
# The whole VM is the terminal: there is no pane to peek, poke, spawn, despawn,
# arrange or name, so this driver reports `where` and nothing else (the same
# ceiling as claude-desktop). It is a HOST (terminal.conf host=1): detected once
# at install and recorded in run/install-terminal, never re-detected per call.
#
# MEASURED 2026-11-30 on the Muse VM (muse-vm): the runtime sets JARVIS_* variables,
# among them JARVIS_HATCHLING_ID, which identifies this Muse; the system skills
# directory /opt/muse/skills is read-only and present. The id is the placement id.
# The environment variable is the primary marker; the directory is the second check
# for a process that lost its environment (one stat, never a walk).

terminal_check() { echo ok; return 0; }

terminal_describe() {
  printf 'name=muse\n'
  printf 'backend=Muse (Meta) hosted VM\n'
  printf 'capabilities=where\n'
}

_muse_id_ok() {   # <id>
  local id="$1"
  [ -n "$id" ] || return 1
  case "$id" in *$'\t'*|*$'\n'*|*$'\r'*) return 1 ;; esac
  return 0
}

terminal_id_ok() {   # <id>
  _muse_id_ok "$1"
}

# Presence is the exit code: 0 iff JARVIS_HATCHLING_ID is set, or /opt/muse/skills
# exists. SELF-ID is stdout: the caller's argument, else JARVIS_HATCHLING_ID. Present
# but without a usable id prints nothing and names the reason on stderr.
terminal_detect() {
  local sid="${1:-}"
  if [ -z "${JARVIS_HATCHLING_ID:-}" ] && [ ! -d /opt/muse/skills ]; then return 1; fi
  if [ -z "$sid" ]; then sid="${JARVIS_HATCHLING_ID:-}"; fi
  if [ -n "$sid" ] && _muse_id_ok "$sid"; then
    printf '%s\n' "$sid"
  else
    echo "muse: no usable id (neither the caller's argument nor JARVIS_HATCHLING_ID) — cannot identify this Muse" >&2
  fi
  return 0
}

terminal_self_env() {
  local sid="${1:-}"
  if [ -z "${JARVIS_HATCHLING_ID:-}" ] && [ ! -d /opt/muse/skills ]; then
    printf 'n/a:not_in_terminal\n'
    return 0
  fi
  if [ -z "$sid" ]; then sid="${JARVIS_HATCHLING_ID:-}"; fi
  if [ -z "$sid" ] || ! _muse_id_ok "$sid"; then
    printf 'unknown:muse_id_unset_or_malformed\n'
    return 0
  fi
  printf '%s\n' "$sid"
}

# The Muse VM exposes no generation witness of its own.
terminal_epoch() {
  printf 'n/a:no_generation\n'
}

# READ op: the id's container. A Muse VM has no notion of a container
# at all (no window, no tab, no split) — this is a decided fact about what
# this driver has to observe, not a failed read, so it is reported with the
# codebase's own n/a: prefix (terminal-registry.sh's observation-field
# convention), never unknown:.
terminal_where() {
  printf 'n/a:no_container_concept\n'
  return 0
}

# No addressable pane exists to ask about at all — not "gone", not
# "unknown", but the same permanent absence `plain`'s own terminal_pane_state
# reports (13), never 0: a caller deletes the placement record on a `gone`
# answer alone, and this driver can never honestly give one.
terminal_pane_state() { echo unknown; return 13; }

_muse_unsupported() {   # <verb>
  printf 'unsupported: muse terminal driver does not implement %s — this is a hosted Muse VM, which has no addressable pane\n' "$1" >&2
  return 13
}
terminal_spawn()   { _muse_unsupported "spawn"; }
terminal_despawn() { _muse_unsupported "despawn"; }
terminal_peek()    { _muse_unsupported "peek"; }
terminal_poke()    { _muse_unsupported "poke"; }
terminal_arrange() { _muse_unsupported "arrange"; }
terminal_name()    { _muse_unsupported "name"; }

# No independent agent key to compare — this driver never names a pane.
terminal_expected_label() { printf 'n/a:no_addressable_pane\n'; }
# A Muse is one agent, not an instance of a multiplexer: its ref is
# already complete, so a locator needs nothing added.
terminal_instance_for_ref() { printf 'n/a:bare\n'; }

# No activity, label, key or title concept of its own — same shape as
# plain's own terminal_team_observe, all four fields n/a.
terminal_team_observe() {
  printf 'n/a:no_addressable_pane\tn/a:no_addressable_pane\tn/a:no_addressable_pane\tn/a:no_addressable_pane\n'
}
