#!/usr/bin/env bash
# grokbot terminal driver — the Grok Bot agent, which runs in a hosted Debian VM.
#
# Sourced by the terminals registry into the caller's context. terminal_* only,
# no set -e/-u.
#
# The whole VM is the terminal: there is no pane to peek, poke, spawn, despawn,
# arrange or name, so this driver reports `where` and nothing else (the same
# ceiling as muse and claude-desktop). It is a HOST (terminal.conf host=1): detected
# once at install or first join and recorded in run/install-terminal, never
# re-detected per call.
#
# MEASURED 2026-12-04 on the Grok Bot VM: GROK_BOT_CLAIM_PRINCIPAL is set. Only its
# PRESENCE is read here; the value is never read, printed, recorded or sent. The
# placement id is the machine's host name (a container id, not a secret), since the
# marker's value must not be used for it.

terminal_check() { echo ok; return 0; }

terminal_describe() {
  printf 'name=grokbot\n'
  printf 'backend=Grok Bot hosted VM\n'
  printf 'capabilities=where\n'
}

_grokbot_id_ok() {   # <id>
  local id="$1"
  [ -n "$id" ] || return 1
  case "$id" in *$'\t'*|*$'\n'*|*$'\r'*) return 1 ;; esac
  return 0
}

terminal_id_ok() {   # <id>
  _grokbot_id_ok "$1"
}

# The placement id: the host name, kept to characters that are safe in a tab-separated
# placement record. No process is started: bash's own HOSTNAME, else the first line of
# /etc/hostname. Empty when neither gives a name.
_grokbot_host_id() {
  local h="${HOSTNAME:-}"
  if [ -z "$h" ] && [ -r /etc/hostname ]; then IFS= read -r h < /etc/hostname || true; fi
  printf '%s' "${h//[^A-Za-z0-9._-]/_}"
}

# Presence is the exit code: 0 iff GROK_BOT_CLAIM_PRINCIPAL is set and not empty (its
# value is not looked at). SELF-ID is stdout: the caller's argument, else the host name.
# Present but without a usable id prints nothing and names the reason on stderr.
terminal_detect() {
  local sid="${1:-}"
  [ -n "${GROK_BOT_CLAIM_PRINCIPAL:-}" ] || return 1
  if [ -z "$sid" ]; then sid="$(_grokbot_host_id)"; fi
  if [ -n "$sid" ] && _grokbot_id_ok "$sid"; then
    printf '%s\n' "$sid"
  else
    echo "grokbot: no usable id (neither the caller's argument nor a host name) — cannot identify this Grok Bot" >&2
  fi
  return 0
}

terminal_self_env() {
  local sid="${1:-}"
  if [ -z "${GROK_BOT_CLAIM_PRINCIPAL:-}" ]; then
    printf 'n/a:not_in_terminal\n'
    return 0
  fi
  if [ -z "$sid" ]; then sid="$(_grokbot_host_id)"; fi
  if [ -z "$sid" ] || ! _grokbot_id_ok "$sid"; then
    printf 'unknown:grokbot_id_unset_or_malformed\n'
    return 0
  fi
  printf '%s\n' "$sid"
}

# The Grok Bot VM exposes no generation witness of its own.
terminal_epoch() {
  printf 'n/a:no_generation\n'
}

# READ op: the id's container. A Grok Bot VM has no notion of a container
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

_grokbot_unsupported() {   # <verb>
  printf 'unsupported: grokbot terminal driver does not implement %s — this is a hosted Grok Bot VM, which has no addressable pane\n' "$1" >&2
  return 13
}
terminal_spawn()   { _grokbot_unsupported "spawn"; }
terminal_despawn() { _grokbot_unsupported "despawn"; }
terminal_peek()    { _grokbot_unsupported "peek"; }
terminal_poke()    { _grokbot_unsupported "poke"; }
terminal_arrange() { _grokbot_unsupported "arrange"; }
terminal_name()    { _grokbot_unsupported "name"; }

# No independent agent key to compare — this driver never names a pane.
terminal_expected_label() { printf 'n/a:no_addressable_pane\n'; }
# A Grok Bot is one agent, not an instance of a multiplexer: its ref is
# already complete, so a locator needs nothing added.
terminal_instance_for_ref() { printf 'n/a:bare\n'; }

# No activity, label, key or title concept of its own — same shape as
# plain's own terminal_team_observe, all four fields n/a.
terminal_team_observe() {
  printf 'n/a:no_addressable_pane\tn/a:no_addressable_pane\tn/a:no_addressable_pane\tn/a:no_addressable_pane\n'
}
