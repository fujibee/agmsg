#!/usr/bin/env bats
# update-command.sh: the update command for this install moves it forward on its own line
# and never points a prerelease at @latest.

setup() {
  SKILL="$BATS_TEST_TMPDIR/agmsg"
  mkdir -p "$SKILL/scripts/lib" "$BATS_TEST_TMPDIR/bin"
  cp "$BATS_TEST_DIRNAME/../scripts/update-command.sh" "$SKILL/scripts/"
  cp "$BATS_TEST_DIRNAME/../scripts/lib/update-command.sh" "$BATS_TEST_DIRNAME/../scripts/lib/duet-backup.sh" "$SKILL/scripts/lib/"
  # A fake npm: NPM_NEXT is what "npm view agmsg@next version" answers; empty = npm fails.
  cat > "$BATS_TEST_TMPDIR/bin/npm" <<'SH'
#!/bin/bash
echo "$*" >> "$BATS_TEST_TMPDIR/npm.calls"
[ "$*" = "view agmsg@next version" ] || exit 1
[ -n "${NPM_NEXT:-}" ] || exit 1
echo "$NPM_NEXT"
SH
  chmod +x "$BATS_TEST_TMPDIR/bin/npm"
  export PATH="$BATS_TEST_TMPDIR/bin:$PATH" BATS_TEST_TMPDIR
}

@test "a stable install updates from @latest and asks npm nothing" {
  echo 1.9.5 > "$SKILL/VERSION"
  run bash "$SKILL/scripts/update-command.sh" --newest
  [ "$status" -eq 0 ]
  [ "$output" = "npx -y agmsg@latest install --update" ]
  [ ! -e "$BATS_TEST_TMPDIR/npm.calls" ]
}

@test "a prerelease moves to the newer version on next, never to @latest" {
  echo 1.10.0-rc.28 > "$SKILL/VERSION"
  NPM_NEXT=1.11.0-rc.1 run bash "$SKILL/scripts/update-command.sh" --newest
  [ "$status" -eq 0 ]
  [ "$output" = "npx -y agmsg@1.11.0-rc.1 install --update" ]
}

@test "a prerelease that is already the newest on its line keeps its own version and says so" {
  echo 1.11.0-rc.2 > "$SKILL/VERSION"
  NPM_NEXT=1.11.0-rc.1 run bash "$SKILL/scripts/update-command.sh" --newest
  [ "$status" -eq 0 ]
  grep -qx "npx -y agmsg@1.11.0-rc.2 install --update" <<<"$output"
  grep -qF "is the newest on its line" <<<"$output"
  if grep -qF "agmsg@latest" <<<"$output"; then return 1; fi
}

@test "when npm cannot be read, a prerelease gets its own version, not @latest" {
  echo 1.11.0-rc.1 > "$SKILL/VERSION"
  NPM_NEXT="" run bash "$SKILL/scripts/update-command.sh" --newest
  [ "$status" -eq 0 ]
  grep -qx "npx -y agmsg@1.11.0-rc.1 install --update" <<<"$output"
  grep -qF "could not read the newest prerelease" <<<"$output"
}

@test "a named install keeps its --cmd, and the plain form is the repair command" {
  mv "$SKILL" "$BATS_TEST_TMPDIR/agmsg-side"; SKILL="$BATS_TEST_TMPDIR/agmsg-side"
  echo 1.10.0-rc.28 > "$SKILL/VERSION"
  NPM_NEXT=1.11.0-rc.1 run bash "$SKILL/scripts/update-command.sh" --newest
  [ "$output" = "npx -y agmsg@1.11.0-rc.1 install --update --cmd agmsg-side" ]
  run bash "$SKILL/scripts/update-command.sh"
  [ "$output" = "npx -y agmsg@1.10.0-rc.28 install --update --cmd agmsg-side" ]
}

@test "the skill never tells an agent to type a bare @latest update" {
  for f in "$BATS_TEST_DIRNAME/../scripts/skill-base.md" "$BATS_TEST_DIRNAME/../SKILL.md"; do
    if grep -F 'install --update' "$f" | grep -vF 'Never type' | grep -vF 'never type' | grep -qF 'agmsg@latest install --update'; then
      echo "bare @latest update in $f"; return 1
    fi
    grep -qF 'update-command.sh --newest' "$f"
  done
}
