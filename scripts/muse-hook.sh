#!/usr/bin/env bash
set -euo pipefail

# Usage: muse-hook.sh install [--surface <surface> [--to <destination>]] [--interval <secs>] [--timeout <secs>] [--locale <locale>]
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
# The real hook definition's delivery is an object naming where a "wake" result
# goes, never a bare string (the runtime rejects a string). With no --surface and
# no --to, install writes {"surface":"main"}: measured on the runtime, that form
# is valid with no "to" and wakes the agent, so a fresh install needs nothing
# from the user. --surface side_chat (or any surface but main) still needs --to,
# and an explicit pair or our own carried-forward definition wins over the
# default. An old string-form definition of ours never ran; install rewrites it.
# presentation_locale is taken from the host's own locale when one can be
# read; --locale/AGMSG_MUSE_HOOK_LOCALE overrides it, and it is left out of the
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

# host_locale: normalizes whatever the host's own `locale`/$LANG gives (e.g.
# `LANG="en_US.UTF-8"` with the value itself quoted, as macOS/glibc locale(1)
# prints it) into a bare BCP-47-ish tag: strip surrounding quotes, drop the
# encoding suffix, then "_" -> "-". An unquoted/malformed value degrades to
# empty rather than passing a stray quote or underscore through.
host_locale() {
  local raw
  raw="$(locale 2>/dev/null | sed -n 's/^LANG=//p' | head -1)"
  [ -n "$raw" ] || raw="${LANG:-}"
  raw="${raw%\"}"
  raw="${raw#\"}"
  raw="${raw%%.*}"
  case "$raw" in
    *[!A-Za-z0-9_-]*|'') printf ''; return 0 ;;
  esac
  printf '%s' "${raw//_/-}"
}
# Only install needs a locale value at all; resolving it unconditionally would
# spawn locale|sed|head on every "members" call too -- and members runs once
# per team, per tick, from the generated script's own loop (review-criteria §4:
# a process launch that scales with team count on a periodic tick).
if [ "$ACTION" = install ] && [ -z "$LOCALE" ]; then
  LOCALE="$(host_locale)"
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
# Keeps run/muse-hook-fetch.log to its last 100 lines. Called after every
# append to it, from whichever of the two appenders below ran -- line-count
# gated, not byte-size gated: a byte-size gate only re-triggers once the file
# has grown past the threshold AGAIN, so a second appender's line in the same
# tick as the first (fetch-fallback and life-support can both fire on one
# tick) landed as line 101 after the first call had already trimmed the file
# back under the size threshold.
_fb_trim_log() {
  local fb_log="\$SKILL_DIR/run/muse-hook-fetch.log" fb_lines=0
  [ -f "\$fb_log" ] && fb_lines=\$(wc -l < "\$fb_log" 2>/dev/null || echo 0)
  if [ "\${fb_lines// /}" -gt 100 ] 2>/dev/null; then
    { tail -n 100 "\$fb_log" > "\$fb_log.tmp" && mv -f "\$fb_log.tmp" "\$fb_log"; } 2>/dev/null || rm -f "\$fb_log.tmp" 2>/dev/null
  fi
}
# Fetch fallback. On Muse agmsgd can stop while the VM is idle (measured: it came back only
# when a person started a turn), and this hook keeps running. When agmsgd's heartbeat is more
# than 90 s old, the hook fetches each connected team itself, at most once a minute, bounded,
# so new messages still arrive and the count below sees them. A failure is one line in
# run/muse-hook-fetch.log, never a wake.
hb="\$SKILL_DIR/run/agmsgd-heartbeat.json"
printf -v fb_now '%(%s)T' -1 2>/dev/null || fb_now=\$(date +%s)
hb_at=\$(stat -c %Y "\$hb" 2>/dev/null || stat -f %m "\$hb" 2>/dev/null || echo 0)
fb_stamp="\$SKILL_DIR/run/muse-hook-fetch"
fb_last=0
[ -r "\$fb_stamp" ] && IFS= read -r fb_last < "\$fb_stamp"
case "\$fb_last" in ''|*[!0-9]*) fb_last=0 ;; esac
if [ \$((fb_now - hb_at)) -gt 90 ] && [ \$((fb_now - fb_last)) -ge 60 ]; then
  { printf '%s\\n' "\$fb_now" > "\$fb_stamp"; } 2>/dev/null
  for mode in "\$SKILL_DIR"/run/remote-sync.*.mode; do
    [ -f "\$mode" ] || continue
    fb_team=\${mode##*/remote-sync.}; fb_team=\${fb_team%.mode}
    # The proxy and CA environment agmsgd records (run/agmsgd-env) applies to this fetch too.
    if ! fb_out=\$( . "\$SKILL_DIR/scripts/lib/daemon-env.sh" && agmsg_daemon_env_load "\$SKILL_DIR" && bash "\$SKILL_DIR/scripts/remote.sh" fetch --bound 30 "\$fb_team" 2>&1); then
      { printf '%s %s: %s\\n' "\$fb_now" "\$fb_team" "\$(printf '%s' "\$fb_out" | tail -n 1)" >> "\$SKILL_DIR/run/muse-hook-fetch.log"; } 2>/dev/null
      _fb_trim_log
    fi
  done
fi

# shellcheck disable=SC1091
source "\$SKILL_DIR/scripts/lib/team-alias.sh"

total=0
names=""
names_sentence=""
wake_teams=""
failed=""
for cfg in "\$TEAMS_DIR"/*/config.json; do
  [ -f "\$cfg" ] || continue
  team=\$(basename "\$(dirname "\$cfg")")
  # \$names (and every diagnostic below) stays the real folder name -- it is
  # a machine-parsed wake-names list, ambiguous with a shown name that can
  # itself contain another "@"; every underlying call keeps using \$team
  # too, so a connected team's server-side rename moves nothing here.
  # \$names_sentence is the ONLY place the shown name appears: the one
  # free-text sentence an agent reads via wake(), never parsed by anything
  # (no process either way: agmsg_team_display_name is pure bash builtins).
  agmsg_team_display_name "\$team"; shown_team="\$_AGMSG_TEAM_ALIAS_RESULT"
  # Keep helper diagnostics on stderr: warnings are neither member names nor counts.
  if ! members=\$(bash "\$SKILL_DIR/scripts/muse-hook.sh" members "\$team"); then
    failed="\$failed members:\$team(\$members)"
    continue
  fi
  for member in \$members; do
    if ! n=\$(bash "\$SKILL_DIR/scripts/unread-count.sh" "\$team" "\$member"); then
      failed="\$failed unread:\$member@\$team(\$n)"
      continue
    fi
    case "\$n" in ''|*[!0-9]*) failed="\$failed unread:\$member@\$team(bad count)"; continue ;; esac
    if [ "\$n" -gt 0 ]; then
      total=\$((total + n))
      names="\$names \$member@\$team"
      names_sentence="\$names_sentence \$member@\$shown_team"
      case " \$wake_teams " in *" \$team "*) ;; *) wake_teams="\$wake_teams \$team" ;; esac
    fi
  done
done
[ -z "\$failed" ] || echo "agmsg muse hook: could not read unread counts:\$failed" >&2

# "Not reached since" lines ride along with a wake that happens anyway; they never
# cause one, and a silent tick starts no process for them.
reach=""
if [ "\$total" -gt 0 ]; then
  for reach_team in \$wake_teams; do
    reach_line=\$(bash "\$SKILL_DIR/scripts/sync-reach.sh" "\$reach_team" 2>/dev/null) || reach_line=""
    reach_line=\${reach_line//[[:cntrl:]]/ }
    [ -z "\$reach_line" ] || reach="\$reach \$reach_line"
  done
fi

# Life support: at most once every 5 minutes, and only while agmsgd is turned on, start it
# if it is not running (idempotent; a running one answers "already running"). agmsgd runs as this user from
# \$HOME, never as a system unit: /etc does not survive a VM recycle. The proxy and CA
# environment it needs comes from the file the agent's own \`agmsg daemon start\` recorded.
life_stamp="\$SKILL_DIR/run/muse-life-support"
printf -v life_now '%(%s)T' -1 2>/dev/null || life_now=\$(date +%s)
life_last=0
[ -r "\$life_stamp" ] && IFS= read -r life_last < "\$life_stamp"
case "\$life_last" in ''|*[!0-9]*) life_last=0 ;; esac
if [ \$((life_now - life_last)) -ge 300 ]; then
  { printf '%s\\n' "\$life_now" > "\$life_stamp"; } 2>/dev/null
  # Only while agmsgd is turned on: a deliberate stop or disable is left alone.
  # A failed read is never taken as "off" -- it goes to the fetch-fallback log,
  # the one this hook already keeps, since life support has nowhere to speak.
  life_intent="" life_err=""
  if life_intent=\$( . "\$SKILL_DIR/scripts/lib/sqlite-output.sh" && agmsg_sqlite_capture_ro "\$SKILL_DIR/run/install.db" -cmd '.timeout 100' "SELECT desired FROM daemon_intent;" ); then
    :
  else
    life_err="\$life_intent"
    life_intent=""
  fi
  if [ "\$life_intent" = on ]; then
    bash "\$SKILL_DIR/scripts/agmsg" daemon start >/dev/null 2>&1 \\
      || echo "agmsg muse hook: agmsgd could not be started; run: bash \$SKILL_DIR/scripts/agmsg daemon start" >&2
  elif [ -n "\$life_err" ]; then
    { printf '%s life-support: could not read whether agmsgd is turned on: %s\\n' "\$life_now" "\$life_err" >> "\$SKILL_DIR/run/muse-hook-fetch.log"; } 2>/dev/null
    _fb_trim_log
  fi
fi

# Prefer the host's own runtime helpers (silent/wake) when it sources one in for
# us: they format and escape HATCH_HOOK_RESULT the way the host actually reads
# it, so a change on the host's side cannot drift out from under a hand-rolled
# printf here. Fall back to printf (with JSON-escaped reason/names) only when no
# runtime is given, e.g. running this script by hand.
if [ -n "\${HATCH_HOOK_RUNTIME:-}" ]; then
  # A runtime was named but is not there to source, fails partway through
  # sourcing, or does not actually define both helpers: each is a fault in
  # the host's own setup, never silently treated as "no runtime" or papered
  # over by continuing into a tick that looks normal.
  [ -r "\${HATCH_HOOK_RUNTIME:-}" ] || { echo "agmsg muse hook: HATCH_HOOK_RUNTIME=\${HATCH_HOOK_RUNTIME:-} is set but not readable" >&2; exit 1; }
  # shellcheck disable=SC1090
  if ! source "\${HATCH_HOOK_RUNTIME:-}"; then
    echo "agmsg muse hook: HATCH_HOOK_RUNTIME=\${HATCH_HOOK_RUNTIME:-} failed while sourcing" >&2
    exit 1
  fi
  if ! declare -F silent >/dev/null 2>&1 || ! declare -F wake >/dev/null 2>&1; then
    echo "agmsg muse hook: HATCH_HOOK_RUNTIME=\${HATCH_HOOK_RUNTIME:-} did not define both silent and wake" >&2
    exit 1
  fi
  if [ "\$total" -gt 0 ]; then
    wake "\$total unread agmsg message(s) for\$names_sentence\$reach"
  elif [ -n "\$failed" ]; then
    exit 1
  else
    silent "nothing unread"
  fi
else
  json_escape() { printf '%s' "\$1" | sed 's/\\\\/\\\\\\\\/g; s/"/\\\\"/g'; }
  if [ "\$total" -gt 0 ]; then
    printf 'HATCH_HOOK_RESULT:{"decision":"wake","reason":"%s unread agmsg message(s) for%s%s"}\n' "\$total" "\$(json_escape "\$names_sentence")" "\$(json_escape "\$reach")"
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
# on it); a definition that is foreign or absent gets a fresh one. The trailing
# "|| true" matters under set -o pipefail: no match from either grep is a normal
# "nothing to carry forward", never a failure that should abort hook_definition
# mid-write (it previously could, leaving the script already replaced but the
# definition still the stale pre-upgrade one).
existing_created_at_ms() {
  [ "$(def_state)" = ours ] || return 0
  grep -o '"created_at_ms": *[0-9]*' "$DEF_FILE" 2>/dev/null | grep -o '[0-9]*$' | head -1 || true
}
epoch_ms() { echo $(( $(date +%s) * 1000 )); }

# Builds the definition through node's JSON.stringify (via an environment
# handoff, not string interpolation into a -e source) so any value --surface,
# --to, --locale, or a path containing a quote/backslash/newline -- is encoded
# correctly rather than corrupting the JSON or being silently mis-escaped by a
# hand-written sed/printf. Fails loudly, with nothing written, if node cannot
# be found; a hook definition is never written unvalidated.
hook_definition() {
  local node_bin created updated
  # shellcheck disable=SC1091
  source "$SCRIPT_DIR/lib/node.sh"
  node_bin="$(agmsg_resolve_node)"
  if ! "$node_bin" -e 'process.exit(0)' >/dev/null 2>&1; then
    echo "agmsg: node is required to encode the $HOOK_ID definition safely and was not found (tried: $node_bin)" >&2
    return 1
  fi
  created="$(existing_created_at_ms)"
  [ -n "$created" ] || created="$(epoch_ms)"
  updated="$(epoch_ms)"
  AGMSG_HOOK_ID="$HOOK_ID" \
  AGMSG_HOOK_SCRIPT_PATH="$SCRIPT_FILE" \
  AGMSG_HOOK_INTERVAL="$INTERVAL" \
  AGMSG_HOOK_TIMEOUT="$TIMEOUT_SECS" \
  AGMSG_HOOK_SURFACE="$SURFACE" \
  AGMSG_HOOK_TO="$DELIVERY_TO" \
  AGMSG_HOOK_LOCALE="$LOCALE" \
  AGMSG_HOOK_CREATED="$created" \
  AGMSG_HOOK_UPDATED="$updated" \
  AGMSG_HOOK_PROMPT="[agmsg:muse-hook owner=$SKILL_DIR] agmsg has unread messages for you. Run: bash $SKILL_DIR/scripts/inbox.sh <team> <your-name> for each team named in the hook reason, read them and act on them." \
  "$node_bin" -e '
    const env = process.env;
    const num = (v) => {
      const n = Number(v);
      if (!Number.isFinite(n)) throw new Error("not a finite number: " + v);
      return n;
    };
    const def = {
      version: 1,
      id: env.AGMSG_HOOK_ID,
      enabled: true,
      script_path: env.AGMSG_HOOK_SCRIPT_PATH,
      poll_interval_secs: num(env.AGMSG_HOOK_INTERVAL),
      script_timeout_secs: num(env.AGMSG_HOOK_TIMEOUT),
      delivery: { surface: env.AGMSG_HOOK_SURFACE },
      created_at_ms: num(env.AGMSG_HOOK_CREATED),
      updated_at_ms: num(env.AGMSG_HOOK_UPDATED),
      prompt: env.AGMSG_HOOK_PROMPT,
    };
    if (env.AGMSG_HOOK_TO) def.delivery.to = env.AGMSG_HOOK_TO;
    if (env.AGMSG_HOOK_LOCALE) def.presentation_locale = env.AGMSG_HOOK_LOCALE;
    if (!def.id || !def.script_path || !def.delivery.surface
        || (def.delivery.surface !== "main" && !def.delivery.to)) {
      throw new Error("missing a required field");
    }
    const text = JSON.stringify(def, null, 2);
    JSON.parse(text); // re-parse as a hard check on what was just produced
    process.stdout.write(text + "\n");
  '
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

# existing_delivery_field surface|to: read our OWN current definition's
# delivery.<field> back, so re-running install (e.g. the update path, which
# has no flags to pass) carries the destination forward instead of needing it
# re-given every time. Anything that is not clean JSON of ours answers empty.
existing_delivery_field() {
  local field="$1" node_bin
  [ "$(def_state)" = ours ] || return 0
  # shellcheck disable=SC1091
  source "$SCRIPT_DIR/lib/node.sh"
  node_bin="$(agmsg_resolve_node)"
  AGMSG_HOOK_DEF_FILE="$DEF_FILE" AGMSG_HOOK_FIELD="$field" "$node_bin" -e '
    const fs = require("fs");
    try {
      const d = JSON.parse(fs.readFileSync(process.env.AGMSG_HOOK_DEF_FILE, "utf8"));
      const v = d && d.delivery && d.delivery[process.env.AGMSG_HOOK_FIELD];
      if (typeof v === "string") process.stdout.write(v);
    } catch (e) { /* not clean JSON of ours: answer empty */ }
  ' 2>/dev/null || true
}

# def_delivery_is_object: our definition parses and its delivery is an object with
# a surface string, the only form the runtime accepts.
def_delivery_is_object() {
  local node_bin
  # shellcheck disable=SC1091
  source "$SCRIPT_DIR/lib/node.sh"
  node_bin="$(agmsg_resolve_node)"
  AGMSG_HOOK_DEF_FILE="$DEF_FILE" "$node_bin" -e '
    try {
      const d = JSON.parse(require("fs").readFileSync(process.env.AGMSG_HOOK_DEF_FILE, "utf8"));
      const v = d && d.delivery;
      process.exit(v && typeof v === "object" && !Array.isArray(v) && typeof v.surface === "string" && v.surface ? 0 : 1);
    } catch (e) { process.exit(1); }
  ' >/dev/null 2>&1
}

if [ "$ACTION" = install ]; then
  _existing_surface="$(existing_delivery_field surface)"
  [ -n "$SURFACE" ] || SURFACE="$_existing_surface"
  # Our own destination is carried forward only for the surface it was written for.
  if [ -z "$DELIVERY_TO" ] && [ "$SURFACE" = "$_existing_surface" ]; then
    DELIVERY_TO="$(existing_delivery_field to)"
  fi
  if [ -z "$SURFACE" ]; then
    [ -z "$DELIVERY_TO" ] || { echo "agmsg: --to needs --surface <surface>; with neither, install delivers to the main surface" >&2; exit 2; }
    SURFACE=main
  fi
  [ "$SURFACE" = main ] || [ -n "$DELIVERY_TO" ] || { echo "agmsg: --surface $SURFACE needs --to <destination> (the chat/surface id a wake result is delivered to); only the main surface needs none. Recover with: muse-hook.sh install --surface $SURFACE --to <destination>" >&2; exit 2; }
fi

case "$ACTION" in
  install)
    refuse_foreign || exit 1
    mkdir -p "$HOOKS_DIR/definitions" "$HOOKS_DIR/scripts"
    def_tmp="$DEF_FILE.tmp.$$"
    script_tmp="$SCRIPT_FILE.tmp.$$"
    # Build and fully validate the definition BEFORE writing either real file:
    # a build failure here must leave both the script and the definition as
    # they were, not a replaced script sitting next to a stale definition.
    if ! hook_definition > "$def_tmp"; then
      rm -f "$def_tmp"
      echo "agmsg: could not build the $HOOK_ID definition; nothing changed" >&2
      exit 1
    fi
    hook_script_body > "$script_tmp"
    chmod 755 "$script_tmp"
    mv "$script_tmp" "$SCRIPT_FILE"
    mv "$def_tmp" "$DEF_FILE"
    echo "agmsg: muse hook installed ($HOOK_ID, every ${INTERVAL}s)"
    ;;
  remove)
    refuse_foreign || exit 1
    rm -f "$SCRIPT_FILE" "$DEF_FILE"
    echo "agmsg: muse hook removed"
    ;;
  status)
    if [ "$(def_state)" = ours ] && [ "$(script_state)" = ours ] && ! def_delivery_is_object; then
      echo "muse hook: not installed (the definition has the string-form delivery the runtime rejects; run: bash $SKILL_DIR/scripts/muse-hook.sh install)"
    elif [ "$(def_state)" = ours ] && [ "$(script_state)" = ours ]; then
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
    echo "Usage: muse-hook.sh install [--surface <surface> [--to <destination>]] [--interval <secs>] [--timeout <secs>] [--locale <locale>]" >&2
    echo "       muse-hook.sh remove|status" >&2
    exit 2
    ;;
esac
