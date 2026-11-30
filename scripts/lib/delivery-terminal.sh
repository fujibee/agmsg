#!/usr/bin/env bash
# delivery-terminal.sh -- which delivery modes a TERMINAL lets a type use.
#
# A type lists the modes its runtime supports (type.conf delivery_modes=). A
# terminal lists the modes it can carry (terminal.conf delivery_modes=): a host
# with no pane and no resident watcher cannot run a Monitor, whatever the type
# supports. What may be chosen is the intersection. A terminal that does not
# declare the key supports every mode, so every terminal that exists today keeps
# behaving as it did.
#
# Which terminal applies is read from the placement record of a seat of this
# (type, project), which is written once, by the seat itself, when it names or
# locates itself. Only when no record exists (a first join, before the seat has
# run) is the live environment asked, once, and the answer is reported as
# detected, never as recorded. Nothing here records or re-detects behind a
# record that exists; a disagreement is reported by where.sh and team.sh.
#
# Requires: SKILL_DIR, lib/type-registry.sh, lib/terminal-registry.sh.

_AGMSG_ALL_DELIVERY_MODES="monitor turn both agmsgd off"

# The terminal's own list, or every mode when it declares none.
agmsg_terminal_delivery_modes() {   # <terminal>
  local v
  v="$(agmsg_terminal_get "$1" delivery_modes 2>/dev/null || true)"
  [ -n "$v" ] || v="$_AGMSG_ALL_DELIVERY_MODES"
  printf '%s\n' "$v"
}

# The modes <type> supports that <terminal> also carries, in the type's order.
# `off` is always kept: turning delivery off is never something a terminal can
# fail to do.
agmsg_delivery_effective_modes() {   # <type> <terminal>
  local type="$1" terminal="$2" tmodes ymodes m out=""
  ymodes="$(agmsg_type_get "$type" delivery_modes 2>/dev/null || true)"
  [ -n "$ymodes" ] || ymodes="monitor turn both off"
  if [ -z "$terminal" ]; then printf '%s\n' "$ymodes"; return 0; fi
  tmodes="$(agmsg_terminal_delivery_modes "$terminal")"
  for m in $ymodes; do
    if [ "$m" = off ]; then out="${out:+$out }$m"; continue; fi
    case " $tmodes " in *" $m "*) out="${out:+$out }$m" ;; esac
  done
  printf '%s\n' "$out"
}

# The terminal recorded for a seat of (type, project): the record's terminal when
# every matching record names the same one. Prints it and returns 0; returns 1
# when there is no record or the records disagree.
agmsg_delivery_recorded_terminal() {   # <type> <project>
  local type="$1" project="$2" dir f ref rproj rtype found="" t
  dir="${SKILL_DIR:?}/run"
  for f in "$dir"/spawn.*; do
    [ -f "$f" ] || continue
    IFS=$'\t' read -r ref rproj rtype < "$f" || true
    [ -n "$ref" ] || continue
    [ "$rtype" = "$type" ] && [ "$rproj" = "$project" ] || continue
    t="$(agmsg_terminal_ref_terminal "$ref" 2>/dev/null)" || continue
    [ -n "$t" ] || continue
    if [ -z "$found" ]; then found="$t"; elif [ "$found" != "$t" ]; then return 1; fi
  done
  [ -n "$found" ] || return 1
  printf '%s\n' "$found"
}

# Sets DELIVERY_TERMINAL and DELIVERY_TERMINAL_SOURCE (recorded | detected | none).
agmsg_delivery_terminal() {   # <type> <project>
  local t
  DELIVERY_TERMINAL=""; DELIVERY_TERMINAL_SOURCE=none
  if t="$(agmsg_delivery_recorded_terminal "$1" "$2")"; then
    DELIVERY_TERMINAL="$t"; DELIVERY_TERMINAL_SOURCE=recorded; return 0
  fi
  if t="$(agmsg_terminal_resolve_placement "" 2>/dev/null)" && [ -n "$t" ]; then
    DELIVERY_TERMINAL="$t"; DELIVERY_TERMINAL_SOURCE=detected
  fi
  return 0
}

# 0 when <mode> may be set for <type> here; otherwise 1 with the reason on stderr.
agmsg_delivery_check_terminal_mode() {   # <mode> <type> <project>
  local mode="$1" type="$2" project="$3" eff
  agmsg_delivery_terminal "$type" "$project"
  [ -n "$DELIVERY_TERMINAL" ] || return 0
  eff="$(agmsg_delivery_effective_modes "$type" "$DELIVERY_TERMINAL")"
  case " $eff " in *" $mode "*) return 0 ;; esac
  printf "Error: '%s' mode is not available under the %s terminal for %s (%s here: %s; %s itself supports: %s).\n" \
    "$mode" "$DELIVERY_TERMINAL" "$type" "$DELIVERY_TERMINAL" "$eff" "$type" \
    "$(agmsg_type_get "$type" delivery_modes 2>/dev/null || true)" >&2
  return 1
}

# The same refusal, for a caller whose mode name is not the type's own (the CLI's
# `agmsgd` choice is carried out by a type-specific mode underneath): only the
# terminal's own list is consulted.
agmsg_delivery_check_terminal_only() {   # <mode> <type> <project>
  local mode="$1" type="$2" project="$3" tmodes
  agmsg_delivery_terminal "$type" "$project"
  [ -n "$DELIVERY_TERMINAL" ] || return 0
  [ "$mode" != off ] || return 0
  tmodes="$(agmsg_terminal_delivery_modes "$DELIVERY_TERMINAL")"
  case " $tmodes " in *" $mode "*) return 0 ;; esac
  printf "Error: '%s' mode is not available under the %s terminal (it carries: %s).\n" \
    "$mode" "$DELIVERY_TERMINAL" "$tmodes" >&2
  return 1
}

# What the live environment says against what this (type, project) recorded.
# Prints nothing when no seat of it has a record; otherwise one of
#   record=<terminal>
#   record=<terminal> mismatch=recorded:<terminal>,live:<terminal|unidentified>
# It only REPORTS: the record stays what it was and nothing switches to the live
# answer.
agmsg_delivery_record_report() {   # <type> <project>
  local rec live
  rec="$(agmsg_delivery_recorded_terminal "$1" "$2")" || return 0
  live="$(agmsg_terminal_resolve_placement "" 2>/dev/null)" || live=""
  if [ "$live" = "$rec" ]; then
    printf 'record=%s\n' "$rec"
  else
    printf 'record=%s mismatch=recorded:%s,live:%s\n' "$rec" "$rec" "${live:-unidentified}"
  fi
}
