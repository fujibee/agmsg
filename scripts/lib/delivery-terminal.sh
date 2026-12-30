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

# A terminal may say, in one sentence (terminal.conf delivery_note=), why it carries the modes it
# does and what wakes a seat there instead. Appended to the refusal so the answer is one line.
agmsg_terminal_delivery_note() {   # <terminal>
  agmsg_terminal_get "$1" delivery_note 2>/dev/null || true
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

# The state of the install-level record, in three globals:
#   INSTALL_TERMINAL_STATE  absent | ok | invalid
#   INSTALL_TERMINAL        the name written in the record (ok or invalid)
#   INSTALL_TERMINAL_WHY    why an invalid record cannot be used
# `invalid` is its own state: a record that exists but is empty, or names a
# terminal driver that is not installed or not trusted. It is reported where the
# terminal is shown and is never replaced by the live environment.
agmsg_install_terminal_state() {
  local f t=""
  INSTALL_TERMINAL_STATE=absent; INSTALL_TERMINAL=""; INSTALL_TERMINAL_WHY=""
  f="$(agmsg_install_terminal_file)"
  [ -f "$f" ] || return 0
  IFS= read -r t < "$f" || true
  INSTALL_TERMINAL="$t"
  if [ -z "$t" ]; then
    INSTALL_TERMINAL_STATE=invalid; INSTALL_TERMINAL_WHY="the record in run/install-terminal is empty"
  elif ! agmsg_terminal_dir "$t" >/dev/null 2>&1; then
    INSTALL_TERMINAL_STATE=invalid; INSTALL_TERMINAL_WHY="no terminal driver named '$t' is installed and trusted"
  else
    INSTALL_TERMINAL_STATE=ok
  fi
  return 0
}

# The recorded terminal when the record is usable (state ok); 1 otherwise.
agmsg_install_terminal_read() {
  agmsg_install_terminal_state
  [ "$INSTALL_TERMINAL_STATE" = ok ] || return 1
  printf '%s\n' "$INSTALL_TERMINAL"
}

# Record a host terminal by name (install --terminal), replacing any record: the
# caller named it. Refused (1) for a name that is not an installed host driver.
# A named record is marked in run/install-terminal-origin, so a later live signal
# from another host does not rewrite it (agmsg_host_identify): --terminal exists for
# hosts whose own signal is missing or misleading.
agmsg_install_terminal_record_set() {   # <name>
  _agmsg_install_terminal_write "$1" named
}

# Writes the record and its origin: "named" keeps run/install-terminal-origin, any other
# origin removes it. 1 when either cannot be written.
_agmsg_install_terminal_write() {   # <name> <origin>
  local f t="$1" origin="$2" tmp o
  case "$t" in ''|*[!abcdefghijklmnopqrstuvwxyz0123456789-]*) return 1 ;; esac
  agmsg_terminal_dir "$t" >/dev/null 2>&1 || return 1
  [ "$(agmsg_terminal_get "$t" host 0 2>/dev/null)" = 1 ] || return 1
  f="$(agmsg_install_terminal_file)"; o="$f-origin"
  mkdir -p "$(dirname "$f")" 2>/dev/null || return 1
  tmp="$(mktemp "$f.XXXXXX" 2>/dev/null)" || return 1
  if ! { chmod 600 "$tmp" && printf '%s\n' "$t" > "$tmp" && mv -f "$tmp" "$f"; } 2>/dev/null; then
    rm -f "$tmp" 2>/dev/null || true
    return 1
  fi
  if [ "$origin" = named ]; then
    { printf 'named\n' > "$o"; } 2>/dev/null || return 1
  else
    rm -f "$o" 2>/dev/null || return 1
  fi
  return 0
}

# 0 when the record was named by the operator (install --terminal).
agmsg_install_terminal_named() {
  local o="" f
  f="$(agmsg_install_terminal_file)-origin"
  [ -f "$f" ] || return 1
  IFS= read -r o < "$f" 2>/dev/null || true
  [ "$o" = named ]
}

# The one host answer for install and first start. Every host-specific step branches on what
# this decides; nothing else looks at host signals on its own. Sets:
#   AGMSG_HOST         the host terminal driver name, or "plain"
#   AGMSG_HOST_REASON  how it was decided, for the one line the caller prints
#   AGMSG_HOST_ALSO    other host drivers whose live signal also matched (space-separated)
# Order: a live host signal (driver priority order; the first wins, the rest are named) beats
# the record, and a record that differs from it is rewritten with <write>, saying so: a record
# is a file, and a restored store can carry one from another kind of host. A record the
# operator named (install --terminal) is the exception: it stays, and the live match is named
# in AGMSG_HOST_ALSO. With no live signal
# the record decides (absence is not evidence: grokbot's variable is missing under cron, a Dot
# shows nothing). No signal and no usable record: plain.
agmsg_host_identify() {   # [write]
  local write="${1:-}" name live="" also="" recordonly="" mid mkind marg
  AGMSG_HOST=plain; AGMSG_HOST_REASON=""; AGMSG_HOST_ALSO=""
  # A host whose marker is the record itself (env-markers.conf kind "record", a Dot) shows no
  # live signal: its detect only reads run/install-terminal, so it is the record's answer below,
  # never a "detected" one here.
  # A host is record-only when its marker id has a record line and no dir or env line, in any order
  # (both sets are collected first, decided after the loop); a host with both, like muse, keeps its live
  # detection and its record line is one more way to name it.
  local livemk=" " recpairs="" pair
  while read -r mid mkind marg _; do
    case "$mid" in ''|'#'*) continue ;; esac
    case "$mkind" in record) recpairs="$recpairs $mid=$marg" ;; dir|env) livemk="$livemk$mid " ;; esac
  done < "$(_agmsg_driver_root)/scripts/drivers/env-markers.conf" 2>/dev/null || true
  for pair in $recpairs; do
    case "$livemk" in *" ${pair%%=*} "*) ;; *) recordonly="$recordonly ${pair#*=} " ;; esac
  done
  for name in $(agmsg_terminal_candidates); do
    [ "$(agmsg_terminal_get "$name" host 0 2>/dev/null)" = 1 ] || continue
    case "$recordonly" in *" $name "*) continue ;; esac
    _agmsg_terminal_detect_one "$name" "" >/dev/null 2>&1 || continue
    if [ -z "$live" ]; then live="$name"; else also="${also:+$also }$name"; fi
  done
  AGMSG_HOST_ALSO="$also"
  agmsg_install_terminal_state
  if [ -n "$live" ]; then
    AGMSG_HOST="$live"
    if [ "$INSTALL_TERMINAL_STATE" = ok ] && [ "$INSTALL_TERMINAL" = "$live" ]; then
      AGMSG_HOST_REASON="detected, recorded"
    elif [ "$INSTALL_TERMINAL_STATE" = ok ] && { agmsg_install_terminal_named || case "$recordonly" in *" $INSTALL_TERMINAL "*) true ;; *) false ;; esac; }; then
      # A record of a host that has no live signal (kind "record", a Dot) can only have come
      # from --terminal, so it counts as named even when written before the origin mark existed.
      AGMSG_HOST="$INSTALL_TERMINAL"
      AGMSG_HOST_REASON="named with --terminal, kept"
      AGMSG_HOST_ALSO="$live${also:+ $also}"
    elif [ "$write" = write ] && _agmsg_install_terminal_write "$live" detected; then
      if [ "$INSTALL_TERMINAL_STATE" = absent ]; then AGMSG_HOST_REASON="detected, recorded now"
      else AGMSG_HOST_REASON="detected; was recorded as ${INSTALL_TERMINAL:-nothing usable}, record updated"; fi
    elif [ "$write" = write ]; then
      # Every step after this reads the record, so the answer is what they will use: the record
      # as it stands, or plain without one. The live signal and the failed write are both said.
      if [ "$INSTALL_TERMINAL_STATE" = ok ]; then
        AGMSG_HOST="$INSTALL_TERMINAL"
        AGMSG_HOST_REASON="recorded; the live signal says $live, but run/install-terminal could not be updated"
      else
        AGMSG_HOST=plain
        AGMSG_HOST_REASON="the live signal says $live, but run/install-terminal could not be written, so later steps run as plain"
      fi
    else
      AGMSG_HOST_REASON="detected"
      [ "$INSTALL_TERMINAL_STATE" = absent ] || AGMSG_HOST_REASON="detected; recorded as ${INSTALL_TERMINAL:-nothing usable}"
    fi
    return 0
  fi
  case "$INSTALL_TERMINAL_STATE" in
    ok) AGMSG_HOST="$INSTALL_TERMINAL"; AGMSG_HOST_REASON="recorded" ;;
    invalid) AGMSG_HOST_REASON="no host signal; $INSTALL_TERMINAL_WHY" ;;
    *) AGMSG_HOST_REASON="no host signal" ;;
  esac
  return 0
}

# The line install and first start print: "host: <name> (<reason>)[, also matched: <names>]".
agmsg_host_line() {
  printf 'host: %s (%s)%s\n' "$AGMSG_HOST" "$AGMSG_HOST_REASON" "${AGMSG_HOST_ALSO:+, also matched: $AGMSG_HOST_ALSO}"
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
  if { chmod 600 "$tmp" && printf '%s\n' "$t" > "$tmp" && mv -n "$tmp" "$f"; } 2>/dev/null; then
    rm -f "$f-origin" 2>/dev/null || true
  fi
  rm -f "$tmp" 2>/dev/null || true
  [ -f "$f" ] && printf '%s\n' "$t"
  return 0
}

# Sets DELIVERY_TERMINAL and DELIVERY_TERMINAL_SOURCE:
#   recorded   the install-level record, usable
#   invalid    a record exists but cannot be used (DELIVERY_TERMINAL_WHY says why);
#              DELIVERY_TERMINAL is empty and the live environment is NOT consulted
#   detected   no record: the live environment, asked now
#   none       no record and nothing identified
agmsg_delivery_terminal() {   # <type> <project>
  local t
  DELIVERY_TERMINAL=""; DELIVERY_TERMINAL_SOURCE=none; DELIVERY_TERMINAL_WHY=""
  agmsg_install_terminal_state
  case "$INSTALL_TERMINAL_STATE" in
    ok) DELIVERY_TERMINAL="$INSTALL_TERMINAL"; DELIVERY_TERMINAL_SOURCE=recorded; return 0 ;;
    invalid)
      DELIVERY_TERMINAL_SOURCE=invalid
      DELIVERY_TERMINAL_WHY="recorded terminal ${INSTALL_TERMINAL:-(none named)} is not available: $INSTALL_TERMINAL_WHY"
      return 0 ;;
  esac
  if t="$(agmsg_terminal_resolve_placement "" 2>/dev/null)" && [ -n "$t" ]; then
    DELIVERY_TERMINAL="$t"; DELIVERY_TERMINAL_SOURCE=detected
  fi
  return 0
}

# 0 when <mode> may be set for <type> here; otherwise 1 with the reason on stderr.
agmsg_delivery_check_terminal_mode() {   # <mode> <type> <project>
  local mode="$1" type="$2" project="$3" eff
  agmsg_delivery_terminal "$type" "$project"
  if [ "$DELIVERY_TERMINAL_SOURCE" = invalid ]; then
    # Not a refusal: the type's own list stands (the caller's type gate), and the
    # record's problem is said every time, never papered over with the live terminal.
    echo "agmsg: $DELIVERY_TERMINAL_WHY; only the modes $type itself supports are checked until it is fixed." >&2
    return 0
  fi
  [ -n "$DELIVERY_TERMINAL" ] || return 0
  eff="$(agmsg_delivery_effective_modes "$type" "$DELIVERY_TERMINAL")"
  case " $eff " in *" $mode "*) return 0 ;; esac
  printf "Error: '%s' mode is not available under the %s terminal for %s (%s here: %s; %s itself supports: %s).%s\n" \
    "$mode" "$DELIVERY_TERMINAL" "$type" "$DELIVERY_TERMINAL" "$eff" "$type" \
    "$(agmsg_type_get "$type" delivery_modes 2>/dev/null || true)" \
    "$(n="$(agmsg_terminal_delivery_note "$DELIVERY_TERMINAL")"; [ -z "$n" ] || printf ' %s' "$n")" >&2
  return 1
}

# The same refusal, for a caller whose mode name is not the type's own (the CLI's
# `agmsgd` choice is carried out by a type-specific mode underneath): only the
# terminal's own list is consulted.
agmsg_delivery_check_terminal_only() {   # <mode> <type> <project>
  local mode="$1" type="$2" project="$3" tmodes
  agmsg_delivery_terminal "$type" "$project"
  if [ "$DELIVERY_TERMINAL_SOURCE" = invalid ]; then
    echo "agmsg: $DELIVERY_TERMINAL_WHY; only the modes $type itself supports are checked until it is fixed." >&2
    return 0
  fi
  [ -n "$DELIVERY_TERMINAL" ] || return 0
  [ "$mode" != off ] || return 0
  tmodes="$(agmsg_terminal_delivery_modes "$DELIVERY_TERMINAL")"
  case " $tmodes " in *" $mode "*) return 0 ;; esac
  printf "Error: '%s' mode is not available under the %s terminal (it carries: %s).%s\n" \
    "$mode" "$DELIVERY_TERMINAL" "$tmodes" \
    "$(n="$(agmsg_terminal_delivery_note "$DELIVERY_TERMINAL")"; [ -z "$n" ] || printf ' %s' "$n")" >&2
  return 1
}

# What the live environment says against what this install recorded.
# Prints nothing when there is no record; otherwise one of
#   record=<terminal>
#   record=<terminal> mismatch=recorded:<terminal>,live:<terminal|unidentified>
#   record=<terminal|none> invalid=<why it cannot be used>
# It only REPORTS: the record stays what it was and nothing switches to the live
# answer.
agmsg_delivery_record_report() {
  local live
  agmsg_install_terminal_state
  case "$INSTALL_TERMINAL_STATE" in
    absent) return 0 ;;
    invalid) printf 'record=%s invalid=%s\n' "${INSTALL_TERMINAL:-none}" "$INSTALL_TERMINAL_WHY"; return 0 ;;
  esac
  live="$(agmsg_terminal_resolve_placement "" 2>/dev/null)" || live=""
  if [ "$live" = "$INSTALL_TERMINAL" ]; then
    printf 'record=%s\n' "$INSTALL_TERMINAL"
  else
    printf 'record=%s mismatch=recorded:%s,live:%s\n' "$INSTALL_TERMINAL" "$INSTALL_TERMINAL" "${live:-unidentified}"
  fi
}
