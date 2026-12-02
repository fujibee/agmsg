#!/usr/bin/env bash
set -euo pipefail

# Usage: muse-hook.sh install --surface <surface> --to <destination> [--interval <secs>] [--timeout <secs>] [--locale <locale>]
#        muse-hook.sh remove|status
#
# Manages the agmsg-inbox hook of Muse's runtime (Meta's hosted VM). The runtime
# runs ~/hooks/scripts/agmsg-inbox.sh every poll_interval_secs; when it prints a
# "wake" result the runtime starts an agent turn with the hook's prompt, which
# tells Muse to read its inbox. The script reads only the local unread count
# (unread-count.sh, no network, nothing marked read), so waking never depends on
# agmsgd or a sync engine; those only keep the store current.
#
# Env: AGMSG_MUSE_HOOKS_DIR overrides ~/hooks (tests). AGMSG_MUSE_HOOK_SURFACE /
# AGMSG_MUSE_HOOK_TO / AGMSG_MUSE_HOOK_LOCALE set the --surface/--to/--locale
# below when the flag is not given (install.sh's own best-effort call has no
# flags to pass, so it relies on these being set in the environment it runs in).
#
# install needs --surface and --to (flag or env): the real hook definition's
# delivery is an object naming where a "wake" result is delivered (e.g.
# {"surface":"side_chat","to":"<chat id>"}), not a bare string. Without a real
# destination the host would accept the definition but never actually wake
# anything, so install refuses rather than writing a guessed value.
# presentation_locale is taken from the host's own locale when one can be read;
# --locale/AGMSG_MUSE_HOOK_LOCALE overrides it, and it is left out of the
# definition when neither is available (the real host's own default applies).

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
SKILL_DIR="$(cd "$SCRIPT_DIR/.." && pwd)"
HOOKS_DIR="${AGMSG_MUSE_HOOKS_DIR:-$HOME/hooks}"
HOOK_ID="agmsg-inbox"
DEF_FILE="$HOOKS_DIR/definitions/$HOOK_ID.json"
SCRIPT_FILE="$HOOKS_DIR/scripts/$HOOK_ID.sh"
MARK="# agmsg:muse-hook"
INTERVAL=30
TIMEOUT_SECS=300
SURFACE="${AGMSG_MUSE_HOOK_SURFACE:-}"
DELIVERY_TO="${AGMSG_MUSE_HOOK_TO:-}"
LOCALE="${AGMSG_MUSE_HOOK_LOCALE:-}"

ACTION="${1:-status}"
[ $# -gt 0 ] && shift
MEMBERS_TEAM=""
if [ "$ACTION" = members ]; then MEMBERS_TEAM="${1:?Usage: muse-hook.sh members <team>}"; set --; fi
while [ $# -gt 0 ]; do
  case "$1" in
    --interval)
      INTERVAL="${2:-}"
      shift 2 || { echo "agmsg: --interval needs a value" >&2; exit 2; }
      ;;
    --timeout)
      TIMEOUT_SECS="${2:-}"
      shift 2 || { echo "agmsg: --timeout needs a value" >&2; exit 2; }
      ;;
    --surface)
      SURFACE="${2:-}"
      shift 2 || { echo "agmsg: --surface needs a value" >&2; exit 2; }
      ;;
    --to)
      DELIVERY_TO="${2:-}"
      shift 2 || { echo "agmsg: --to needs a value" >&2; exit 2; }
      ;;
    --locale)
      LOCALE="${2:-}"
      shift 2 || { echo "agmsg: --locale needs a value" >&2; exit 2; }
      ;;
    *) echo "agmsg: unknown option: $1" >&2; exit 2 ;;
  esac
done
case "$INTERVAL" in
  ''|*[!0-9]*) echo "agmsg: --interval must be whole seconds" >&2; exit 2 ;;
esac
[ "$INTERVAL" -ge 10 ] || { echo "agmsg: --interval must be at least 10 seconds" >&2; exit 2; }
case "$TIMEOUT_SECS" in
  ''|*[!0-9]*) echo "agmsg: --timeout must be whole seconds" >&2; exit 2 ;;
esac
[ "$TIMEOUT_SECS" -ge 10 ] || { echo "agmsg: --timeout must be at least 10 seconds" >&2; exit 2; }
if [ "$ACTION" = install ]; then
  [ -n "$SURFACE" ] || { echo "agmsg: install needs --surface <surface> (where a wake result is delivered)" >&2; exit 2; }
  [ -n "$DELIVERY_TO" ] || { echo "agmsg: install needs --to <destination> (the chat/surface id a wake result is delivered to)" >&2; exit 2; }
fi
if [ -z "$LOCALE" ]; then
  LOCALE="$(locale 2>/dev/null | sed -n 's/^LANG=//p' | head -1)"
  [ -n "$LOCALE" ] || LOCALE="${LANG:-}"
  LOCALE="${LOCALE%%.*}"
fi

hook_script_body() {
  cat <<EOF
#!/usr/bin/env bash
$MARK owner=$SKILL_DIR
# written by scripts/muse-hook.sh; remove with: muse-hook.sh remove
# Prints a wake result when a muse member of this agmsg install has unread
# mail. Reads the local store only (no network, nothing marked read).
SKILL_DIR="$SKILL_DIR"
TEAMS_DIR="\$SKILL_DIR/teams"
total=0
names=""
failed=""
for cfg in "\$TEAMS_DIR"/*/config.json; do
  [ -f "\$cfg" ] || continue
  team=\$(basename "\$(dirname "\$cfg")")
  if ! members=\$(bash "\$SKILL_DIR/scripts/muse-hook.sh" members "\$team" 2>&1); then
    failed="\$failed members:\$team(\$members)"
    continue
  fi
  for member in \$members; do
    if ! n=\$(bash "\$SKILL_DIR/scripts/unread-count.sh" "\$team" "\$member" 2>&1); then
      failed="\$failed unread:\$member@\$team(\$n)"
      continue
    fi
    case "\$n" in ''|*[!0-9]*) failed="\$failed unread:\$member@\$team(bad count)"; continue ;; esac
    if [ "\$n" -gt 0 ]; then
      total=\$((total + n))
      names="\$names \$member@\$team"
    fi
  done
done
[ -z "\$failed" ] || echo "agmsg muse hook: could not read unread counts:\$failed" >&2

# Prefer the host's own runtime helpers (silent/wake) when it sources one in for
# us: they format and escape HATCH_HOOK_RESULT the way the host actually reads
# it, so a change on the host's side cannot drift out from under a hand-rolled
# printf here. Fall back to printf (with JSON-escaped reason/names) only when no
# runtime is given, e.g. running this script by hand.
if [ -n "\${HATCH_HOOK_RUNTIME:-}" ] && [ -r "\$HATCH_HOOK_RUNTIME" ]; then
  # shellcheck disable=SC1090
  source "\$HATCH_HOOK_RUNTIME"
  if [ "\$total" -gt 0 ]; then
    wake "\$total unread agmsg message(s) for\$names"
  elif [ -n "\$failed" ]; then
    exit 1
  else
    silent "nothing unread"
  fi
else
  json_escape() { printf '%s' "\$1" | sed 's/\\\\/\\\\\\\\/g; s/"/\\\\"/g'; }
  if [ "\$total" -gt 0 ]; then
    printf 'HATCH_HOOK_RESULT:{"decision":"wake","reason":"%s unread agmsg message(s) for%s"}\n' "\$total" "\$(json_escape "\$names")"
  elif [ -n "\$failed" ]; then
    # Not a normal "nothing unread": no result line, a non-zero exit and the reason on stderr.
    exit 1
  else
    printf 'HATCH_HOOK_RESULT:{"decision":"silent"}\n'
  fi
fi
EOF
}

# created_at_ms: kept across a reinstall of OUR OWN definition (the host may key
# on it); a definition that is foreign or absent gets a fresh one.
existing_created_at_ms() {
  [ "$(def_state)" = ours ] || { echo ""; return; }
  grep -o '"created_at_ms": *[0-9]*' "$DEF_FILE" 2>/dev/null | grep -o '[0-9]*$' | head -1
}
epoch_ms() { echo $(( $(date +%s) * 1000 )); }

hook_definition() {
  local created updated locale_line
  created="$(existing_created_at_ms)"
  [ -n "$created" ] || created="$(epoch_ms)"
  updated="$(epoch_ms)"
  locale_line=""
  [ -z "$LOCALE" ] || locale_line="  \"presentation_locale\": \"$LOCALE\","
  cat <<EOF
{
  "version": 1,
  "id": "$HOOK_ID",
  "enabled": true,
  "script_path": "$SCRIPT_FILE",
  "poll_interval_secs": $INTERVAL,
  "script_timeout_secs": $TIMEOUT_SECS,
  "delivery": {
    "surface": "$SURFACE",
    "to": "$DELIVERY_TO"
  },
$locale_line
  "created_at_ms": $created,
  "updated_at_ms": $updated,
  "prompt": "[agmsg:muse-hook owner=$SKILL_DIR] agmsg has unread messages for you. Run: bash $SKILL_DIR/scripts/inbox.sh <team> <your-name> for each team named in the hook reason, read them and act on them."
}
EOF
}

# members <team>: names registered as type muse in that team (used by the script).
list_members() {
  local team="$1" cfg="$SKILL_DIR/teams/$1/config.json"
  [ -f "$cfg" ] || return 0
  # shellcheck disable=SC1091
  source "$SCRIPT_DIR/lib/storage.sh"
  local cfg_sql
  cfg_sql=$(agmsg_sql_readfile_path "$cfg")
  agmsg_sqlite_mem "
    WITH raw(json) AS (SELECT CAST(readfile('$cfg_sql') AS TEXT)),
    cfg(json) AS (SELECT CASE WHEN json_valid(json) THEN json END FROM raw),
    agents AS (
      SELECT key AS name,
        CASE WHEN json_type(json_extract(value, '\$.registrations')) = 'array'
          THEN json_extract(value, '\$.registrations')
          ELSE json_array(json_object('type', json_extract(value, '\$.type')))
        END AS registrations
      FROM cfg, json_each(json_extract(cfg.json, '\$.agents'))
    )
    SELECT DISTINCT name FROM agents, json_each(agents.registrations) AS r
    WHERE json_extract(r.value, '\$.type') = 'muse' ORDER BY name;
  "
}

# A file is ours when it names THIS install as its owner; absent is fine, anything
# else (foreign, or another install's) is not ours and is never touched.
script_state() {
  [ -e "$SCRIPT_FILE" ] || { echo absent; return; }
  grep -Fxq "$MARK owner=$SKILL_DIR" "$SCRIPT_FILE" 2>/dev/null && echo ours || echo foreign
}
def_state() {
  [ -e "$DEF_FILE" ] || { echo absent; return; }
  grep -Fq "[agmsg:muse-hook owner=$SKILL_DIR]" "$DEF_FILE" 2>/dev/null && echo ours || echo foreign
}
refuse_foreign() {
  local s d; s=$(script_state); d=$(def_state)
  if [ "$s" = foreign ] || [ "$d" = foreign ]; then
    echo "agmsg: $HOOK_ID hook files under $HOOKS_DIR are not this install's (script: $s, definition: $d); nothing changed" >&2
    return 1
  fi
}

case "$ACTION" in
  install)
    refuse_foreign || exit 1
    mkdir -p "$HOOKS_DIR/definitions" "$HOOKS_DIR/scripts"
    hook_script_body > "$SCRIPT_FILE.tmp.$$"
    chmod 755 "$SCRIPT_FILE.tmp.$$"
    mv "$SCRIPT_FILE.tmp.$$" "$SCRIPT_FILE"
    hook_definition > "$DEF_FILE.tmp.$$"
    mv "$DEF_FILE.tmp.$$" "$DEF_FILE"
    echo "agmsg: muse hook installed ($HOOK_ID, every ${INTERVAL}s)"
    ;;
  remove)
    refuse_foreign || exit 1
    rm -f "$SCRIPT_FILE" "$DEF_FILE"
    echo "agmsg: muse hook removed"
    ;;
  status)
    if [ "$(def_state)" = ours ] && [ "$(script_state)" = ours ]; then
      secs=$(grep -o '"poll_interval_secs": *[0-9]*' "$DEF_FILE" | grep -o '[0-9]*$' || true)
      echo "muse hook: installed (every ${secs:-?}s)"
    else
      echo "muse hook: not installed (script: $(script_state), definition: $(def_state))"
    fi
    ;;
  members)
    list_members "$MEMBERS_TEAM"
    ;;
  *)
    echo "Usage: muse-hook.sh install --surface <surface> --to <destination> [--interval <secs>] [--timeout <secs>] [--locale <locale>]" >&2
    echo "       muse-hook.sh remove|status" >&2
    exit 2
    ;;
esac
