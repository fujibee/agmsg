#!/usr/bin/env bats

# The fixture boundary for both test runners (#2046): tests/terminal-env-keys.txt
# is read by tests/test_helper.bash (Bats) and tests/fixture-env.mjs (Node), so a
# test never inherits the developer's terminal or agent session.

load test_helper

setup() { setup_test_env; }
teardown() { teardown_test_env; }

@test "fixture-env.mjs removes every terminal marker and turns self-naming off (node)" {
  run node --test "$BATS_TEST_DIRNAME/fixture_env.test.mjs"
  if [ "$status" -ne 0 ]; then printf '%s\n' "$output" >&3; fi
  [ "$status" -eq 0 ]
  grep -qE '(^|[^0-9])pass 4([^0-9]|$)' <<<"$output"
  grep -qE '(^|[^0-9])fail 0([^0-9]|$)' <<<"$output"
}

@test "test_helper.bash clears every key in the shared list, and self-naming is off" {
  local env_args=() key
  while IFS= read -r key; do
    case "$key" in ''|\#*) continue ;; esac
    env_args+=("$key=set-by-the-developer")
  done < "$BATS_TEST_DIRNAME/terminal-env-keys.txt"
  [ "${#env_args[@]}" -gt 10 ]
  run env "${env_args[@]}" AGMSG_SELF_NAME=on bash -c '
    . "$1/test_helper.bash" >/dev/null 2>&1
    left=""
    while IFS= read -r k; do
      case "$k" in ""|\#*) continue ;; esac
      [ -z "${!k+x}" ] || left="$left $k"
    done < "$1/terminal-env-keys.txt"
    printf "left=[%s] self_name=%s\n" "$left" "$AGMSG_SELF_NAME"
  ' _ "$BATS_TEST_DIRNAME"
  [ "$status" -eq 0 ]
  [ "$output" = "left=[] self_name=off" ]
}
