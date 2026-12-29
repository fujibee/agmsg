#!/usr/bin/env bash
# A stand-in for the skydive CLI 0.3.1, for tests of the skydive ext-tool.
# Never touches a real Skydive. Behaviour comes from files next to this script
# (copied per test): calls.log records every call; see the *_mode / *_out /
# *_rc files below. Its own request text and hash mirror what the real CLI
# writes into a ticket (so the adapter's crash lookup is tested against an
# independent implementation, not its own helper).
D="$(cd "$(dirname "$0")" && pwd)"
printf '%s\n' "$*" >> "$D/calls.log"
mode() { [ -f "$D/$1" ] && cat "$D/$1" || printf '%s' "$2"; }
tid="$(mode ticket_id ZK100001)"
emit() {   # <name> <default_json> <default_rc>
  local f="$D/$1_out" rc
  if [ -f "$f" ]; then cat "$f"; else printf '%s\n' "$2" | sed "s/ZK100001/$tid/g"; fi
  rc="$(mode "$1_rc" "$3")"
  exit "$rc"
}
hang() { printf '%s\n' "$$" > "$D/hang.pid"; exec sleep 60; }
write_ticket() {   # <task> <url:0|1>
  local tag="0123456789abcdef" value="<answer>" req hash
  [ "$2" = 1 ] && value="<original URL>"
  req="$1 Finish by setting the task title to exactly 'OK $value $tag'. Replace the angle-bracket placeholder with the exact single-line answer. On failure set title 'NO <reason> $tag'. Use the task title only. Do not draw, speak, type or paste the reply into any app."
  hash="$(printf '%s' "$req" | openssl dgst -sha256 -binary | openssl base64)"
  mkdir -p "$D/tickets"
  printf '{"id":"%s","profile":"p","before":0,"requestHash":"%s","tag":"%s","url":%s}\n' \
    "$tid" "$hash" "$tag" "$([ "$2" = 1 ] && echo true || echo false)" > "$D/tickets/$tid.json"
}
case "${1:-}" in
  --version) printf '{"version":"%s"}\n' "$(mode version 0.3.1)" ;;
  status) emit status '{"state":"idle","composer":true,"accessibility":true,"ready":true,"draft":false,"result_store":true,"source":"skydive_task_title"}' 0 ;;
  send)
    url=0; [ "${2:-}" = "--url" ] && url=1
    task="${@: -1}"
    case "$(mode send_mode ok)" in
      ok) [ -f "$D/no_ticket_file" ] || write_ticket "$task" "$url"; emit send '{"id":"ZK100001","state":"submitted","task_id":1}' 0 ;;
      crash_after_ticket) write_ticket "$task" "$url"; hang ;;
      crash_no_ticket) hang ;;
    esac ;;
  wait)
    case "$(mode wait_mode ok)" in
      ok) emit wait '{"id":"ZK100001","state":"result","text":"383","request_matched":true,"source":"skydive_task_title"}' 0 ;;
      hang) hang ;;
    esac ;;
  result) emit result '{"id":"ZK100001","state":"result","text":"383","request_matched":true,"source":"skydive_task_title"}' 0 ;;
  *) echo '{"error":"unknown command"}'; exit 1 ;;
esac
