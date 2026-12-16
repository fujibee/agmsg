# agmsgd life support on a Claude Duet container (terminal claude-code-remote).
#
# A Duet container restarts about once an hour and has no hook and no scheduler
# that could bring agmsgd back, so the agmsg commands an agent runs each turn
# (inbox, send, actas-claim, whoami, team) start it themselves when it is turned
# on and not running. A deliberate stop or disable (intent off) is left alone.
#
# Cost off Duet: one file test and one builtin read, no process. On Duet, while
# agmsgd's heartbeat (rewritten at least every 20 s) is newer than the last
# check, or within 60 s of the last check: builtins only. Otherwise one sqlite3
# read of the intent and, when it is on, one `agmsg daemon start` (idempotent).
# A start that fails is one line on stderr naming the command to run; the
# caller's own output and status are never changed.
#
# Sourced. Needs an explicit <skill_dir>.

agmsg_duet_life_support() {   # <skill_dir>
  local sd="${1:-}" t="" now last=0 stamp hb intent err
  [ -n "$sd" ] && [ -f "$sd/run/install-terminal" ] || return 0
  { IFS= read -r t < "$sd/run/install-terminal"; } 2>/dev/null || true
  [ "$t" = claude-code-remote ] || return 0
  # A command run by agmsgd itself, or by the start below, never starts it again.
  [ -z "${AGMSG_DUET_LIFE_INNER:-}" ] || return 0
  stamp="$sd/run/duet-life-support"
  hb="$sd/run/agmsgd-heartbeat.json"
  # Heartbeat newer than the last check: agmsgd wrote it since, so it is running.
  if [ -f "$stamp" ] && [ "$hb" -nt "$stamp" ]; then
    return 0
  fi
  printf -v now '%(%s)T' -1 2>/dev/null || now="$(date +%s)"
  { IFS= read -r last < "$stamp"; } 2>/dev/null || true
  case "$last" in ''|*[!0-9]*) last=0 ;; esac
  [ $((now - last)) -ge 60 ] || return 0
  { printf '%s\n' "$now" > "$stamp"; } 2>/dev/null || true
  command -v sqlite3 >/dev/null 2>&1 || return 0
  intent="$(sqlite3 -readonly -cmd '.timeout 100' "$sd/run/install.db" 'SELECT desired FROM daemon_intent;' 2>/dev/null)" || intent=""
  [ "$intent" = on ] || return 0
  if ! err="$(AGMSG_DUET_LIFE_INNER=1 bash "$sd/scripts/agmsg" daemon start 2>&1 >/dev/null </dev/null)"; then
    printf 'agmsg: agmsgd is turned on but not running here, and starting it failed: %s; run: bash %s/scripts/agmsg daemon start\n' \
      "$(printf '%s' "$err" | tail -n 1)" "$sd" >&2
  fi
  return 0
}
