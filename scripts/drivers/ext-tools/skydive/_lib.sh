# shellcheck shell=bash
# Helpers for the skydive ext-tool. Bash 3.2 compatible. No outside CLI: the
# UI step is submit.js (osascript -l JavaScript), the reader is /usr/bin/sqlite3
# opened read-only. Paths and the osascript binary can be pointed elsewhere by
# environment only for tests (like the slack adapter's API base).

SKYDIVE_BUNDLE="com.openai.sky.dive"
# Limits on a task. One place, so a real probe can show whether Skydive's input
# box takes line breaks and longer text, and these can be relaxed then.
SKYDIVE_MAX_TASK_CHARS=800
SKYDIVE_ONE_LINE=1
# The adapter's own limit for a whole message (below tool.conf's timeout).
SKYDIVE_WAIT_LIMIT="${AGMSG_SKYDIVE_WAIT_LIMIT:-100}"   # the env override is for tests only
case "$SKYDIVE_WAIT_LIMIT" in ''|*[!0-9]*) SKYDIVE_WAIT_LIMIT=100 ;; esac
[ "$SKYDIVE_WAIT_LIMIT" -le 120 ] || SKYDIVE_WAIT_LIMIT=120

US=$'\037'

_sd_osascript() { printf '%s' "${AGMSG_SKYDIVE_OSASCRIPT:-/usr/bin/osascript}"; }
_sd_store_root() { printf '%s' "${AGMSG_SKYDIVE_STORE_ROOT:-$HOME/Library/Application Support/$SKYDIVE_BUNDLE/Tasks}"; }

# A line with every control character turned into a space.
_sd_one_line() { printf '%s' "$1" | tr '\000-\037\177' ' '; }

# Write <file> durably: temp file in the same directory, then rename.
_sd_write_atomic() {   # <file> <content>
  local file="$1" tmp
  tmp="${file}.tmp.$$"
  printf '%s\n' "$2" > "$tmp" && mv -f "$tmp" "$file"
}

# ---- the ledger row (one file per message) --------------------------------
# In memory as r_* globals; _sd_row_load reads with builtins (no process start).
_sd_row_clear() {
  r_state=""; r_id=""; r_tag=""; r_before=0; r_request=""; r_task=""; r_from=""
  r_answered=0; r_reason=""; r_task_row=""; r_submission=""; r_db=""
}
_sd_row_load() {   # <file>
  local line
  _sd_row_clear
  [ -f "$1" ] || return 1
  while IFS= read -r line || [ -n "$line" ]; do
    case "$line" in
      state=*) r_state="${line#*=}" ;;
      id=*) r_id="${line#*=}" ;;
      tag=*) r_tag="${line#*=}" ;;
      before=*) r_before="${line#*=}" ;;
      request=*) r_request="${line#*=}" ;;
      task=*) r_task="${line#*=}" ;;
      from=*) r_from="${line#*=}" ;;
      answered=*) r_answered="${line#*=}" ;;
      reason=*) r_reason="${line#*=}" ;;
      task_row=*) r_task_row="${line#*=}" ;;
      submission=*) r_submission="${line#*=}" ;;
      db=*) r_db="${line#*=}" ;;
    esac
  done < "$1"
  return 0
}
_sd_row_save() {   # <file>   (durable: temp + rename)
  _sd_write_atomic "$1" "state=$r_state
id=$r_id
tag=$r_tag
before=$r_before
from=$r_from
answered=$r_answered
reason=$r_reason
task_row=$r_task_row
submission=$r_submission
db=$r_db
request=$r_request
task=$r_task"
}

# ---- ids, tag, request wording (our own) ---------------------------------
_sd_new_tag() {
  printf 'agmsg-%04x%04x%04x%04x' "$RANDOM" "$RANDOM" "$RANDOM" "$RANDOM"
}
_sd_new_id() {
  printf 'SD%06d' $(( (RANDOM * 32768 + RANDOM) % 900000 + 100000 ))
}
# The text typed into Skydive: the task, then how to hand the answer back
# (through the task title, ending in the tag).
_sd_request_text() {   # <task> <tag>
  printf '%s' "$1 When you are done, set the task title to exactly 'DONE <answer> $2', where <answer> is your answer on one line. If you cannot finish, set it to 'FAIL <reason> $2'. Change only the task title. Do not write the answer anywhere else."
}

# ---- timing helper ---------------------------------------------------------
# Run a command with a time limit, output in <out_file>. Returns the command's
# exit code, or 124 when the limit ran out (the command, this function's own
# child, is then stopped by PID). One watchdog sleep per call, not a polling
# loop. Optional stdin from <in_file>.
_sd_run_limited() {   # <seconds> <out_file> <in_file|-> <cmd> [args...]
  local limit="$1" out="$2" in="$3" pid wd rc
  shift 3
  if [ "$in" = "-" ]; then "$@" > "$out" 2>/dev/null </dev/null &
  else "$@" > "$out" 2>/dev/null <"$in" &
  fi
  pid=$!
  (
    trap 'kill "$sp" 2>/dev/null; exit 0' TERM
    sleep "$limit" &
    sp=$!
    wait "$sp"
    kill "$pid" 2>/dev/null
  ) >/dev/null 2>&1 &
  wd=$!
  wait "$pid"
  rc=$?
  kill "$wd" 2>/dev/null
  wait "$wd" 2>/dev/null
  [ "$rc" = 143 ] && rc=124
  return "$rc"
}

# ---- the task store (read-only) -------------------------------------------
# SQL text literal: single quotes doubled.
_sd_lit() {
  local s="$1"
  printf "'%s'" "${s//\'/\'\'}"
}

# Picks the profile database. Sets SD_DB, or SD_DB_ERR on failure.
# One profile directory: that one. Several: the one Skydive has open, found
# with one lsof; none or several open is a refusal.
_sd_pick_db() {
  local root d n names="" count=0 pid lsout opened="" found=0 sel=""
  SD_DB=""; SD_DB_ERR=""
  root="$(_sd_store_root)"
  [ -d "$root" ] || { SD_DB_ERR="Skydive's task store was not found"; return 1; }
  for d in "$root"/*/; do
    n="${d%/}"; n="${n##*/}"
    [ "${#n}" = 64 ] || continue
    case "$n" in *[!0-9a-fA-F]*) continue ;; esac
    [ -f "$root/$n/primary.sqlite3" ] || continue
    names="$names $n"; count=$((count + 1)); sel="$n"
  done
  [ "$count" -ge 1 ] || { SD_DB_ERR="no Skydive profile with a task store was found"; return 1; }
  if [ "$count" -gt 1 ]; then
    pid="$("$(_sd_osascript)" -l JavaScript "${SD_SCRIPT_DIR:-.}/app.js" 2>/dev/null | jq -r '.pid // empty' 2>/dev/null)" || pid=""
    [ -n "$pid" ] || { SD_DB_ERR="several Skydive profiles exist and Skydive is not running once"; return 1; }
    lsout="$(lsof -nP -a -p "$pid" -Fn 2>/dev/null || true)"
    for n in $names; do
      case "$lsout" in *"n$root/$n/primary.sqlite3"*) found=$((found + 1)); sel="$n" ;; esac
    done
    [ "$found" = 1 ] || { SD_DB_ERR="cannot tell which of several Skydive profiles is open"; return 1; }
  fi
  SD_DB="$root/$sel/primary.sqlite3"
  return 0
}

# Schema check on every open, one sqlite3 start: user_version 4 and the
# tasks(id INTEGER PRIMARY KEY, record BLOB) columns. Prints the highest task id.
SD_CHECK_SQL="PRAGMA query_only=ON; SELECT CASE WHEN (SELECT user_version FROM pragma_user_version)=4 AND (SELECT count(*) FROM sqlite_master WHERE name='tasks' AND type='table')=1 AND (SELECT count(*) FROM pragma_table_info('tasks') WHERE (name='id' AND type='INTEGER' AND pk=1) OR (name='record' AND type='BLOB'))=2 THEN 'ok' ELSE 'bad' END || '|' || ifnull((SELECT max(id) FROM tasks),0);"
_sd_db_check() {   # <db> -> SD_MAXID
  local out
  SD_MAXID=""
  out="$(sqlite3 -batch -noheader -readonly "$1" "$SD_CHECK_SQL" 2>/dev/null)" || return 1
  [ "${out%%|*}" = ok ] || return 1
  SD_MAXID="${out#*|}"
  case "$SD_MAXID" in ''|*[!0-9]*) return 1 ;; esac
  return 0
}

# The query for one task: rows after <before> whose record holds <tag>, narrowed
# to those whose request is exactly <request>. One output line, '|'-separated:
#   matches, accepted (source typed, a submission id, json id = row id),
#   row id, submission id, state, title-has-control-characters (0/1), reason,
#   title (last, so a '|' inside it is harmless). A title with a newline is
#   flagged by the control-character field and is never accepted.
_sd_lookup_sql() {   # <before> <tag> <request> -> SD_SQL
  local t cc
  t="CAST(record AS TEXT)"
  # control characters, found in SQL (the sqlite3 shell prints them escaped)
  cc="'*[' || char(1) || '-' || char(31) || char(127) || ']*'"
  SD_SQL="WITH r AS (SELECT id AS rid, json_extract($t,'\$.id') AS jid, json_extract($t,'\$.submission_id') AS sub, json_extract($t,'\$.request') AS req, json_extract($t,'\$.source') AS src, json_extract($t,'\$.state') AS st, json_extract($t,'\$.reason') AS rs, json_extract($t,'\$.title') AS ti FROM tasks WHERE id > $1 AND instr($t, $(_sd_lit "$2")) > 0), m AS (SELECT * FROM r WHERE req = $(_sd_lit "$3")) SELECT (SELECT count(*) FROM m) || '|' || (SELECT count(*) FROM m WHERE src='typed' AND ifnull(sub,'')<>'' AND jid = rid) || '|' || ifnull((SELECT rid FROM m LIMIT 1),'') || '|' || ifnull((SELECT replace(sub,'|','/') FROM m LIMIT 1),'') || '|' || ifnull((SELECT st FROM m LIMIT 1),'') || '|' || ifnull((SELECT ti GLOB $cc FROM m LIMIT 1),0) || '|' || ifnull((SELECT replace(rs,'|','/') FROM m LIMIT 1),'') || '|' || ifnull((SELECT ti FROM m LIMIT 1),'');"
}

# Decode one answer line of the query above against the row (r_* globals:
# r_tag, r_task_row, r_submission). Sets SD_STATUS to one of
#   absent | pending | result | failed | unverified | problem
# and SD_TEXT (the answer, or the reason), and p_id / p_sub when a record
# matched. A record seen once is bound: later reads must be the same row and
# submission.
_sd_decode() {   # <line>
  local rest="$1" n nok st rs ti ctrl end raw prefix
  SD_STATUS=""; SD_TEXT=""
  n="${rest%%|*}"; rest="${rest#*|}"
  nok="${rest%%|*}"; rest="${rest#*|}"
  p_id="${rest%%|*}"; rest="${rest#*|}"
  p_sub="${rest%%|*}"; rest="${rest#*|}"
  st="${rest%%|*}"; rest="${rest#*|}"
  ctrl="${rest%%|*}"; rest="${rest#*|}"
  rs="${rest%%|*}"; ti="${rest#*|}"
  case "$n" in 0) SD_STATUS=absent; return 0 ;; esac
  if [ "$n" != 1 ] || [ "$nok" != 1 ]; then
    SD_STATUS=problem; SD_TEXT="the record for this task is not unique or not from a typed task"; return 0
  fi
  if [ -n "$r_task_row" ] && { [ "$p_id" != "$r_task_row" ] || [ "$p_sub" != "$r_submission" ]; }; then
    SD_STATUS=problem; SD_TEXT="the record for this task changed after it was first seen"; return 0
  fi
  case "$st" in
    failed|cancelled|canceled|stopped|error|interrupted) SD_STATUS=failed; SD_TEXT="state $st"; return 0 ;;
  esac
  case "$rs" in
    failed|cancelled|canceled|stopped|error|interrupted) SD_STATUS=failed; SD_TEXT="reason $rs"; return 0 ;;
  esac
  [ "$st" = done ] || { SD_STATUS=pending; return 0; }
  end=" $r_tag"
  [ "$ctrl" = 0 ] || { SD_STATUS=unverified; return 0; }
  case "$ti" in
    "DONE "*) prefix=DONE ;;
    "FAIL "*) prefix=FAIL ;;
    *) SD_STATUS=unverified; return 0 ;;
  esac
  [ "${ti%"$end"}" != "$ti" ] || { SD_STATUS=unverified; return 0; }
  raw="${ti#?????}"; raw="${raw%"$end"}"
  if [ -z "$raw" ] || [ "${raw# }" != "$raw" ] || [ "${raw% }" != "$raw" ]; then SD_STATUS=unverified; return 0; fi
  case "$raw" in
    *"$r_tag"*|"<answer>"|"<reason>") SD_STATUS=unverified; return 0 ;;
  esac
  SD_TEXT="$raw"
  [ "$prefix" = DONE ] && SD_STATUS=result || SD_STATUS=failed
  return 0
}

# One look at the store for the row in r_* (one sqlite3 start). Sets
# SD_STATUS (see _sd_decode) or "unreadable".
_sd_lookup_once() {   # <db>
  local line
  _sd_db_check "$1" || { SD_STATUS=unreadable; SD_TEXT="Skydive's task store is not the version this adapter knows"; return 0; }
  _sd_lookup_sql "$r_before" "$r_tag" "$r_request"
  line="$(sqlite3 -batch -noheader -readonly "$1" "$SD_SQL" 2>/dev/null)" ||
    { SD_STATUS=unreadable; SD_TEXT="Skydive's task store could not be read"; return 0; }
  _sd_decode "$line"
}

# Wait for the row's record to finish, up to <seconds>. One sqlite3 start for
# the whole wait, fed one query per second through a FIFO (bash 3.2 has no
# coproc), a sentinel line after each answer. The one-second pause is a read
# with a timeout on a fifo that never has data, not a process start.
# Ends with SD_STATUS result|failed|unverified|problem (final) or pending|
# absent|unreadable (limit reached).
_sd_wait() {   # <db> <seconds>
  local db="$1" limit="$2" tmp sp line got start=$SECONDS
  SD_STATUS=unreadable; SD_TEXT=""
  _sd_db_check "$db" || { SD_TEXT="Skydive's task store is not the version this adapter knows"; return 0; }
  _sd_lookup_sql "$r_before" "$r_tag" "$r_request"
  tmp="$(mktemp -d "${TMPDIR:-/tmp}/agmsg-skydive-wait.XXXXXX")" || return 0
  mkfifo "$tmp/in" "$tmp/out" "$tmp/idle" || { rmdir "$tmp" 2>/dev/null; return 0; }
  sqlite3 -batch -noheader -readonly "$db" <"$tmp/in" >"$tmp/out" 2>/dev/null &
  sp=$!
  exec 3>"$tmp/in"
  exec 4<"$tmp/out"
  exec 5<>"$tmp/idle"
  while :; do
    printf '%s\nSELECT %s;\n' "$SD_SQL" "'END'" >&3
    line=""
    while read -r -t 5 -u 4 got; do
      [ "$got" = END ] && break
      line="$got"
    done
    if [ -n "$line" ]; then
      _sd_decode "$line"
      case "$SD_STATUS" in result|failed|unverified|problem) break ;; esac
    else
      SD_STATUS=unreadable; SD_TEXT="Skydive's task store could not be read"
    fi
    [ $((SECONDS - start)) -lt "$limit" ] || break
    read -t 1 -u 5 _ || true
  done
  printf '.quit\n' >&3
  exec 3>&- 4<&- 5>&-
  kill "$sp" 2>/dev/null
  wait "$sp" 2>/dev/null
  rm -f "$tmp/in" "$tmp/out" "$tmp/idle"
  rmdir "$tmp" 2>/dev/null
  return 0
}
