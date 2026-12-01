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
$MARK — written by scripts/muse-hook.sh; remove with: muse-hook.sh remove
# Prints a wake result when a muse member of this agmsg install has unread
# mail. Reads the local store only (no network, nothing marked read).
SKILL_DIR="$SKILL_DIR"
TEAMS_DIR="\$SKILL_DIR/teams"
total=0
names=""
for cfg in "\$TEAMS_DIR"/*/config.json; do
  [ -f "\$cfg" ] || continue
  team=\$(basename "\$(dirname "\$cfg")")
  for member in \$(bash "\$SKILL_DIR/scripts/muse-hook.sh" members "\$team" 2>/dev/null); do
    n=\$(bash "\$SKILL_DIR/scripts/unread-count.sh" "\$team" "\$member" 2>/dev/null || echo 0)
    case "\$n" in ''|*[!0-9]*) n=0 ;; esac
    if [ "\$n" -gt 0 ]; then
      total=\$((total + n))
      names="\$names \$member@\$team"
    fi
  done
done
if [ "\$total" -gt 0 ]; then
  printf 'HATCH_HOOK_RESULT:{"decision":"wake","reason":"%s unread agmsg message(s) for%s"}\n' "\$total" "\$names"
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
  "prompt": "agmsg has unread messages for you. Run: bash $SKILL_DIR/scripts/inbox.sh <team> <your-name> for each team named in the hook reason, read them and act on them."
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

ours() { [ -f "$SCRIPT_FILE" ] && grep -q "$MARK" "$SCRIPT_FILE" 2>/dev/null; }

case "$ACTION" in
  install)
    if [ -e "$SCRIPT_FILE" ] && ! ours; then
      echo "agmsg: $SCRIPT_FILE exists and is not agmsg's; leaving it alone" >&2
      exit 1
    fi
    mkdir -p "$HOOKS_DIR/definitions" "$HOOKS_DIR/scripts"
    hook_script_body > "$SCRIPT_FILE.tmp.$$"
    chmod 755 "$SCRIPT_FILE.tmp.$$"
    mv "$SCRIPT_FILE.tmp.$$" "$SCRIPT_FILE"
    hook_definition > "$DEF_FILE.tmp.$$"
    mv "$DEF_FILE.tmp.$$" "$DEF_FILE"
    echo "agmsg: muse hook installed ($HOOK_ID, every ${INTERVAL}s)"
    ;;
  remove)
    if [ -e "$SCRIPT_FILE" ] && ! ours; then
      echo "agmsg: $SCRIPT_FILE is not agmsg's; leaving it alone" >&2
      exit 1
    fi
    rm -f "$SCRIPT_FILE" "$DEF_FILE"
    echo "agmsg: muse hook removed"
    ;;
  status)
    if [ -f "$DEF_FILE" ] && ours; then
      secs=$(grep -o '"poll_interval_secs": *[0-9]*' "$DEF_FILE" | grep -o '[0-9]*$' || true)
      echo "muse hook: installed (every ${secs:-?}s)"
    else
      echo "muse hook: not installed"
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
