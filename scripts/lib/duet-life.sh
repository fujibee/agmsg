# agmsgd life support on a Claude Duet container (terminal claude-code-remote).
#
# A Duet container restarts about once an hour and has no hook and no scheduler
# that could bring agmsgd back, so the agmsg commands an agent runs each turn
# (inbox, send, actas-claim, whoami, team) start it themselves when it is turned
# on and not running. A deliberate stop or disable (intent off) is left alone.
#
# Cost off Duet: one file test and one builtin read, no process. On Duet, within
# 60 s of the last check: builtins only. Once a minute: one stat of agmsgd's
# heartbeat (rewritten at least every 20 s); when it is missing or over 60 s old,
# one sqlite3 read of the intent and, when it is on, one `agmsg daemon start` (idempotent).
# A start that fails is one line on stderr naming the command to run; the
# caller's own output and status are never changed.
#
# Sourced. Needs an explicit <skill_dir>.

agmsg_duet_life_support() {   # <skill_dir>
  local sd="${1:-}" t="" now last=0 stamp hb intent err
  if ! declare -F agmsg_sqlite_capture_ro >/dev/null 2>&1; then
    # shellcheck disable=SC1091
    . "$(cd "$(dirname "${BASH_SOURCE[0]:-$0}")" && pwd)/sqlite-output.sh"
  fi
  [ -n "$sd" ] && [ -f "$sd/run/install-terminal" ] || return 0
  { IFS= read -r t < "$sd/run/install-terminal"; } 2>/dev/null || true
  [ "$t" = claude-code-remote ] || return 0
  # A command run by agmsgd itself, or by the start below, never starts it again.
  [ -z "${AGMSG_DUET_LIFE_INNER:-}" ] || return 0
  stamp="$sd/run/duet-life-support"
  hb="$sd/run/agmsgd-heartbeat.json"
  # At most one check a minute; between checks, builtins only.
  printf -v now '%(%s)T' -1 2>/dev/null || now="$(date +%s)"
  { IFS= read -r last < "$stamp"; } 2>/dev/null || true
  case "$last" in ''|*[!0-9]*) last=0 ;; esac
  [ $((now - last)) -ge 60 ] || return 0
  { printf '%s\n' "$now" > "$stamp"; } 2>/dev/null || true
  # A heartbeat under 60 s old means agmsgd is running (it rewrites it at least every 20 s).
  # Its age, not its order against the stamp: a heartbeat left by an agmsgd that died
  # since must not count.
  if [ -f "$hb" ]; then
    local hb_at
    hb_at="$(stat -c %Y "$hb" 2>/dev/null || stat -f %m "$hb" 2>/dev/null)" || hb_at=0
    case "$hb_at" in ''|*[!0-9]*) hb_at=0 ;; esac
    [ $((now - hb_at)) -ge 60 ] || return 0
  fi
  command -v sqlite3 >/dev/null 2>&1 || return 0
  if ! intent="$(agmsg_sqlite_capture_ro -cmd '.timeout 100' "$sd/run/install.db" 'SELECT desired FROM daemon_intent;')"; then
    printf 'agmsg: could not tell whether agmsgd is turned on: %s\n' "${AGMSG_SQLITE_RO_ERR:-install.db did not answer}" >&2
    return 0
  fi
  [ "$intent" = on ] || return 0
  if ! err="$(AGMSG_DUET_LIFE_INNER=1 bash "$sd/scripts/agmsg" daemon start 2>&1 >/dev/null </dev/null)"; then
    printf 'agmsg: agmsgd is turned on but not running here, and starting it failed: %s; run: bash %s/scripts/agmsg daemon start\n' \
      "$(printf '%s' "$err" | tail -n 1)" "$sd" >&2
  fi
  return 0
}

# A member restored from a backup onto a rebuilt Duet container is registered at the
# project path of the container it was backed up from (/root), while the new session
# runs somewhere else (/home/user). actas-claim calls this when it finds no registration
# for (project, claude-code): in every team here where <name> is a claude-code member,
# it is registered at <project> too (join.sh adds a registration to the same member),
# and those teams are printed, one per line, as actas-claim claims across all of them.
# Anything else (another terminal, another type, no such member) changes nothing and
# returns 1.
agmsg_duet_reregister() {   # <skill_dir> <project> <type> <name>
  local sd="$1" project="$2" type="$3" name="$4" t="" cfg team="" found="" n=0 hit
  [ "$type" = claude-code ] || return 1
  { IFS= read -r t < "$sd/run/install-terminal"; } 2>/dev/null || true
  [ "$t" = claude-code-remote ] || return 1
  case "$name" in ''|*[!A-Za-z0-9._-]*) return 1 ;; esac
  for cfg in "$sd"/teams/*/config.json; do
    [ -f "$cfg" ] || continue
    hit="$(sqlite3 :memory: "SELECT EXISTS(SELECT 1 FROM json_each(json_extract(CAST(readfile('$(printf '%s' "$cfg" | sed "s/'/''/g")') AS TEXT), '\$.agents.\"$name\".registrations')) WHERE json_extract(value, '\$.type') = 'claude-code');" 2>/dev/null)" || hit=0
    [ "$hit" = 1 ] || continue
    team="${cfg%/config.json}"; team="${team##*/}"
    if bash "$sd/scripts/join.sh" "$team" "$name" claude-code "$project" >/dev/null 2>&1; then
      printf 'agmsg: %s was registered at another path (a container restored from a backup); registered it at %s too, in team %s\n' "$name" "$project" "$team" >&2
      found="${found:+$found$'\n'}$team"; n=$((n + 1))
    else
      printf 'agmsg: registering %s at %s in team %s failed; run: bash %s/scripts/join.sh %s %s claude-code "%s"\n' "$name" "$project" "$team" "$sd" "$team" "$name" "$project" >&2
    fi
  done
  [ "$n" -gt 0 ] || return 1
  printf '%s\n' "$found"
}
