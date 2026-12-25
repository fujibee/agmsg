remote="$1"; team="$2"; shift 2
root="${AGMSG_SYNC_CONNECTION_DIR:-$(cd "$(dirname "$remote")/.." && pwd)}"
old="$(cat "$root/run/remote-sync.$team.pid" 2>/dev/null)"
lib="$(dirname "$remote")/lib/down-notice.sh"; key=""
[ ! -f "$lib" ] || { . "$lib" 2>/dev/null && key="$(down_notice_key sync "$team" 2>/dev/null)"; }
note_up() { [ -z "$key" ] || AGMSG_DOWN_NOTICE_ROOT="$root" down_notice_clear "$key" >/dev/null 2>&1 || :; }
note_down() { [ -z "$key" ] || AGMSG_DOWN_NOTICE_ROOT="$root" down_notice_set "$key" down "the sync engine for $team stood down for an update and could not be started again by itself (an install or update was still running, or the start failed)" "bash $(printf %q "$remote") sync start $(printf %q "$team")" >/dev/null 2>&1 || :; }
for delay in "$@"; do
  sleep "$delay"
  lock="$root/.install-op/lock.db"; held=0
  while [ "$held" -lt 60 ] && [ -f "$lock" ] && ! sqlite3 -cmd ".timeout 200" "$lock" "SELECT count(*) FROM sqlite_master;" >/dev/null 2>&1; do sleep 2; held=$((held + 1)); done
  [ "$held" -lt 60 ] || continue
  out="$(bash "$remote" sync start "$team" 2>&1)"; rc=$?
  [ "$rc" = 0 ] || continue
  case "$out" in
    *started*) note_up; exit 0 ;;
    *already*running*) case "$out" in *"pid $old)"*) ;; *) note_up; exit 0 ;; esac ;;
  esac
done
note_down
exit 1
