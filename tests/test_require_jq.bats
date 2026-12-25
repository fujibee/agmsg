#!/usr/bin/env bats

load test_helper

setup() {
  setup_test_env
  # shellcheck disable=SC1091
  source "$SCRIPTS/lib/require-jq.sh"
}

teardown() {
  teardown_test_env
}

# A PATH with every command this machine has except jq: one directory of
# links, the first PATH entry winning as it would in a real lookup.
no_jq_path() {
  local box="$TEST_SKILL_DIR/no-jq-bin" dir entry name i
  mkdir -p "$box"
  local -a dirs=()
  IFS=: read -r -a dirs <<< "$PATH"
  for (( i=${#dirs[@]}-1; i>=0; i-- )); do
    dir="${dirs[$i]}"
    [ -d "$dir" ] || continue
    for entry in "$dir"/*; do
      [ -x "$entry" ] || continue
      name="${entry##*/}"
      ln -sf "$entry" "$box/$name"
    done
  done
  rm -f "$box/jq"
  printf '%s' "$box"
}

@test "require_jq: present jq passes silently" {
  command -v jq >/dev/null || skip "jq not installed on this machine"
  run agmsg_require_jq "remote pull"
  [ "$status" -eq 0 ]
  [ -z "$output" ]
}

@test "require_jq: missing jq is refused with the reason and how to install it" {
  local box; box="$(no_jq_path)"
  PATH="$box" run agmsg_require_jq "remote pull"
  [ "$status" -eq 1 ]
  echo "$output" | grep -q "agmsg: jq is not installed; remote pull needs it to apply messages."
  echo "$output" | grep -q "brew install jq"
  echo "$output" | grep -q "sudo apt install jq"
  echo "$output" | grep -q "winget install jqlang.jq"
}

@test "note_jq: missing jq is said and nothing is refused" {
  local box; box="$(no_jq_path)"
  PATH="$box" run agmsg_note_jq demo
  [ "$status" -eq 0 ]
  echo "$output" | grep -q "agmsg: jq is not installed, so the sync engine cannot send or receive messages for 'demo' until it is."
  echo "$output" | grep -q "sudo apt install jq"
}

@test "remote pull without jq says so before doing anything, not 'pull failed'" {
  command -v python3 >/dev/null || skip "python3 not installed on this machine"
  local box; box="$(no_jq_path)"
  run env PATH="$box" bash "$SCRIPTS/remote.sh" pull --endpoint http://127.0.0.1:9/ demo
  [ "$status" -eq 1 ]
  echo "$output" | grep -q "agmsg: jq is not installed; remote pull needs it to apply messages."
  refute grep -q "pull failed" <<< "$output"
  # Nothing was created for the team: the refusal came before any work.
  [ ! -e "$TEST_SKILL_DIR/teams/demo" ]
}

@test "remote sync start without jq says why the engine cannot sync" {
  local box; box="$(no_jq_path)"
  run env PATH="$box" bash "$SCRIPTS/remote.sh" sync start demo
  echo "$output" | grep -q "agmsg: jq is not installed, so the sync engine cannot send or receive messages for 'demo' until it is."
}
