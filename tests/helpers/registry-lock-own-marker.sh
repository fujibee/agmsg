#!/usr/bin/env bash
# Force a real judge to move a new owner's marker before its read-back.
set -u
: "${REGISTRY_LOCK_LIB:?}" "${PROBE_ROOT:?}"
source "$REGISTRY_LOCK_LIB"
mkdir -p "$PROBE_ROOT/team"
lock="$PROBE_ROOT/team/.config.lock"
export lock
bash -c '
  source "$REGISTRY_LOCK_LIB"
  mv() {
    command mv "$@"; local rc=$?
    if [ "$rc" -eq 0 ] && [ "$1" = "$lock/.owner" ]; then
      : > "$PROBE_ROOT/moved"
      for _ in $(seq 1 1000); do [ -f "$PROBE_ROOT/readback-done" ] && break; sleep 0.01; done
    fi
    return "$rc"
  }
  for _ in $(seq 1 1000); do [ -f "$PROBE_ROOT/written" ] && break; sleep 0.01; done
  _agmsg_lock_break_stale "$lock" "token judge-J" judge-J
  : > "$PROBE_ROOT/restored"
' > "$PROBE_ROOT/judge.log" 2>&1 &
judge=$!
printf() {
  builtin printf "$@"
  if [ "${1:-}" = '%s' ] && [[ "${2:-}" = 'token '*$'\n''pid '* ]]; then
    : > "$PROBE_ROOT/written"
    for _ in $(seq 1 1000); do [ -f "$PROBE_ROOT/moved" ] && break; sleep 0.01; done
  fi
}
eval "$(declare -f _agmsg_dir_take | sed '1s/_agmsg_dir_take/_original_dir_take/')"
_agmsg_dir_take() {
  _original_dir_take "$@"; local rc=$?
  if [ -f "$PROBE_ROOT/written" ]; then
    builtin printf '%s\n' "$rc" > "$PROBE_ROOT/readback-status"
    : > "$PROBE_ROOT/readback-done"
    for _ in $(seq 1 1000); do [ -f "$PROBE_ROOT/restored" ] && break; sleep 0.01; done
  fi
  return "$rc"
}
if AGMSG_LOCK_SECONDS=2 AGMSG_LOCK_TRIES=20000 agmsg_lock_acquire "$PROBE_ROOT/team"; then result=0; else result=$?; fi
wait "$judge" || true
unset -f printf
echo "acquire=$result readback=$(cat "$PROBE_ROOT/readback-status")"
if [ "$result" -eq 0 ]; then
  [ -n "$AGMSG_HELD_LOCKS" ] || exit 3
  [ -s "$lock.holder" ] || exit 4
  agmsg_lock_release
  [ ! -d "$lock" ] || exit 5
fi
exit "$result"
