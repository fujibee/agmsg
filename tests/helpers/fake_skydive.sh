#!/usr/bin/env bash
# A stand-in for `osascript -l JavaScript <script> ...` for tests of the
# skydive ext-tool. It plays the UI step (submit.js, probe, app.js) from files
# next to this script and, on a submit, writes the task record into the
# fixture database with the real sqlite3, the way Skydive would. It never
# touches a real Skydive.
D="$(cd "$(dirname "$0")" && pwd)"
script="${3:-}"; mode="${4:-}"
printf '%s %s\n' "${script##*/}" "$mode" >> "$D/calls.log"
rd() { if [ -f "$D/$1" ]; then cat "$D/$1"; else printf '%s' "$2"; fi; }
db() { ls "$AGMSG_SKYDIVE_STORE_ROOT"/*/primary.sqlite3 | head -1; }
insert_record() {   # request
  local file next json state title tag
  file="$(db)"
  tag="$(printf '%s' "$1" | grep -o 'agmsg-[0-9a-f]\{16\}' | head -1)"
  next="$(sqlite3 "$file" 'SELECT ifnull(max(id),0)+1 FROM tasks;')"
  state="$(rd record_state done)"
  title=""
  case "$state" in
    done) title="$(rd record_title "DONE $(rd answer 383) $tag")" ;;
  esac
  json="$(jq -cn --argjson id "$next" --arg req "$1" --arg st "$state" --arg ti "$title" --arg src "$(rd record_source typed)" \
    '{id: $id, submission_id: ("sub-" + ($id | tostring)), request: $req, source: $src, state: $st, title: $ti, reason: null}')"
  sqlite3 "$file" "INSERT INTO tasks(id, record) VALUES ($next, CAST('${json//\'/\'\'}' AS BLOB));"
}
hang() { printf '%s\n' "$$" > "$D/hang.pid"; exec sleep 60; }
case "${script##*/}" in
  app.js) rd app_out '{"installed":true,"processes":1,"pid":4242}'; echo ;;
  submit.js)
    case "$mode" in
      probe) rd probe_out '{"mode":"probe","processes":1,"ui":{"ok":true},"composer":{"role":"AXTextArea","empty":true}}'; echo ;;
      submit)
        request="$(cat)"
        printf '%s\n' "$request" > "$D/last_request"
        case "$(rd submit_mode submitted)" in
          submitted) insert_record "$request"; echo '{"ok":true,"state":"submitted"}' ;;
          refused) printf '{"ok":false,"reason":"%s","detail":"d","text_left":%s}\n' "$(rd refuse_reason busy)" "$(rd text_left false)" ;;
          crash_after_record) insert_record "$request"; hang ;;
          crash_before_record) hang ;;
          uncertain) insert_record "$request"; echo '{"ok":null,"state":"uncertain","detail":"x"}' ;;
          garbage) echo 'Segmentation fault' ;;
        esac ;;
    esac ;;
esac
