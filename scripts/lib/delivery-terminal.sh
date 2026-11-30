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
# A terminal that is a HOST (terminal.conf host=1: the whole machine or container
# is that terminal, as for an always-on host) is a fact about the install, so it is
# recorded once in run/install-terminal (0600): at install, and at the first join
# only if install found nothing. Pane terminals (tmux, herdr, orca, plain) and the
# desktop-app terminals are not recorded: one install serves sessions under
# several of them, so each session keeps asking the live environment. When no
# record exists the live environment is asked and the answer is reported as
# detected, never as recorded. Nothing re-detects behind a record that exists; a
# disagreement is reported by where.sh and delivery status, never switched.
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

# The install-level record: one line, "<terminal>".
agmsg_install_terminal_file() { printf '%s/run/install-terminal\n' "${SKILL_DIR:?}"; }

# The recorded terminal, when there is one that still names a terminal driver.
agmsg_install_terminal_read() {
  local f t
  f="$(agmsg_install_terminal_file)"
  [ -f "$f" ] || return 1
  IFS= read -r t < "$f" || true
  [ -n "$t" ] || return 1
  agmsg_terminal_dir "$t" >/dev/null 2>&1 || return 1
  printf '%s\n' "$t"
}

# Detect once and record, unless a record exists. Only a terminal that declares
# itself a host (host=1) is recorded (see the header). Prints the recorded name,
# or nothing; always 0, because a record that could not be written costs only the
# next call a detection.
agmsg_install_terminal_record_once() {
  local f t tmp
  f="$(agmsg_install_terminal_file)"
  [ ! -f "$f" ] || return 0
  t="$(agmsg_terminal_resolve_placement "" 2>/dev/null)" || return 0
  [ -n "$t" ] || return 0
  [ "$(agmsg_terminal_get "$t" host 0 2>/dev/null)" = 1 ] || return 0
  mkdir -p "$(dirname "$f")" 2>/dev/null || return 0
  tmp="$(mktemp "$f.XXXXXX" 2>/dev/null)" || return 0
  { chmod 600 "$tmp" && printf '%s\n' "$t" > "$tmp" && mv -n "$tmp" "$f"; } 2>/dev/null || true
  rm -f "$tmp" 2>/dev/null || true
  [ -f "$f" ] && printf '%s\n' "$t"
  return 0
}

# Sets DELIVERY_TERMINAL and DELIVERY_TERMINAL_SOURCE (recorded | detected | none).
agmsg_delivery_terminal() {   # <type> <project>
  local t
  DELIVERY_TERMINAL=""; DELIVERY_TERMINAL_SOURCE=none
  if t="$(agmsg_install_terminal_read)"; then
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

# What the live environment says against what this install recorded.
# Prints nothing when no seat of it has a record; otherwise one of
#   record=<terminal>
#   record=<terminal> mismatch=recorded:<terminal>,live:<terminal|unidentified>
# It only REPORTS: the record stays what it was and nothing switches to the live
# answer.
agmsg_delivery_record_report() {
  local rec live
  rec="$(agmsg_install_terminal_read)" || return 0
  live="$(agmsg_terminal_resolve_placement "" 2>/dev/null)" || live=""
  if [ "$live" = "$rec" ]; then
    printf 'record=%s\n' "$rec"
  else
    printf 'record=%s mismatch=recorded:%s,live:%s\n' "$rec" "$rec" "${live:-unidentified}"
  fi
}
