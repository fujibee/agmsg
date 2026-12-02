#!/usr/bin/env bash
set -euo pipefail

# Usage: muse-hook.sh install|remove|status [--interval <secs>]
#
# Manages the agmsg-inbox hook of Muse's runtime (Meta's hosted VM). The runtime
# runs ~/hooks/scripts/agmsg-inbox.sh every poll_interval_secs; when it prints a
# "wake" result the runtime starts an agent turn with the hook's prompt, which
# tells Muse to read its inbox. The script reads only the local unread count
# (unread-count.sh, no network, nothing marked read), so waking never depends on
# agmsgd or a sync engine; those only keep the store current.
#
# Env: AGMSG_MUSE_HOOKS_DIR overrides ~/hooks (tests).

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
SKILL_DIR="$(cd "$SCRIPT_DIR/.." && pwd)"
HOOKS_DIR="${AGMSG_MUSE_HOOKS_DIR:-$HOME/hooks}"
HOOK_ID="agmsg-inbox"
DEF_FILE="$HOOKS_DIR/definitions/$HOOK_ID.json"
SCRIPT_FILE="$HOOKS_DIR/scripts/$HOOK_ID.sh"
MARK="# agmsg:muse-hook"
INTERVAL=30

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
    *) echo "agmsg: unknown option: $1" >&2; exit 2 ;;
  esac
done
case "$INTERVAL" in
  ''|*[!0-9]*) echo "agmsg: --interval must be whole seconds" >&2; exit 2 ;;
esac
[ "$INTERVAL" -ge 10 ] || { echo "agmsg: --interval must be at least 10 seconds" >&2; exit 2; }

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
if [ "\$total" -gt 0 ]; then
  printf 'HATCH_HOOK_RESULT:{"decision":"wake","reason":"%s unread agmsg message(s) for%s"}\n' "\$total" "\$names"
elif [ -n "\$failed" ]; then
  # Not a normal "nothing unread": no result line, a non-zero exit and the reason on stderr.
  exit 1
else
  printf 'HATCH_HOOK_RESULT:{"decision":"silent"}\n'
fi
EOF
}

hook_definition() {
  cat <<EOF
{
  "id": "$HOOK_ID",
  "script_path": "$SCRIPT_FILE",
  "poll_interval_secs": $INTERVAL,
  "delivery": "wake",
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
    echo "Usage: muse-hook.sh install|remove|status [--interval <secs>]" >&2
    exit 2
    ;;
esac
