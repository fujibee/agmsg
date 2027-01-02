#!/usr/bin/env bats
load test_helper

# The node recipient test and the SQL one must pick the same messages.

setup() {
  setup_test_env
  export AGMSG_STORAGE_PATH="$BATS_TEST_TMPDIR/store"
  export AGMSG_STORAGE_DRIVER=sqlite
  # shellcheck disable=SC1091
  source "$SCRIPTS/lib/storage.sh"
  agmsg_storage_load
  storage_init demo >/dev/null
}

teardown() { teardown_test_env; }

@test "message address: isForMember picks the same messages as the unread query" {
  local who
  for who in alice Alice bob "alice " alice2 ali; do
    storage_send demo carol "$who" "to $who" >/dev/null
  done
  local agent rows ours expected
  for agent in alice Alice bob "alice " missing; do
    rows="$(storage_list_unread demo "$agent")"
    expected="$(printf '%s\n' "$rows" | grep -c . || true)"
    [ -n "$rows" ] || expected=0
    ours="$(for who in alice Alice bob "alice " alice2 ali; do printf '%s\n' "$who"; done | \
      AGENT="$agent" node --input-type=module -e '
        import { isForMember } from "'"$SCRIPTS"'/internal/message-address.mjs";
        import { readFileSync } from "node:fs";
        let n = 0;
        for (const to of readFileSync(0, "utf8").split("\n").filter((l) => l !== "")) {
          if (isForMember({ to_agent: to }, process.env.AGENT)) n += 1;
        }
        console.log(n);')"
    [ "$ours" = "$expected" ] || { printf 'agent %q: node %s, sql %s\n' "$agent" "$ours" "$expected" >&2; return 1; }
  done
}
