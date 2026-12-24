#!/usr/bin/env bats
# update-command.sh: the update command for this install moves it forward on its own line
# and never points a prerelease at @latest.

setup() {
  SKILL="$BATS_TEST_TMPDIR/agmsg"
  mkdir -p "$SKILL/scripts/lib" "$BATS_TEST_TMPDIR/bin"
  cp "$BATS_TEST_DIRNAME/../scripts/update-command.sh" "$SKILL/scripts/"
  cp "$BATS_TEST_DIRNAME/../scripts/lib/update-command.sh" "$BATS_TEST_DIRNAME/../scripts/lib/duet-backup.sh" "$SKILL/scripts/lib/"
  # A fake npm: answers "npm view agmsg dist-tags --json" with NPM_NEXT / NPM_LATEST
  # (latest defaults to 1.10.0, a release on an older line); empty NPM_NEXT = npm fails.
  cat > "$BATS_TEST_TMPDIR/bin/npm" <<'SH'
#!/bin/bash
echo "$*" >> "$BATS_TEST_TMPDIR/npm.calls"
case "$*" in "view agmsg dist-tags --json --fetch-timeout="*" --fetch-retries=0") ;; *) exit 1 ;; esac
[ -n "${NPM_NEXT:-}" ] || exit 1
printf '{\n  "latest": "%s",\n  "next": "%s"\n}\n' "${NPM_LATEST:-1.10.0}" "$NPM_NEXT"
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

@test "after a GA, a prerelease of that line moves to latest" {
  echo 1.11.0-rc.3 > "$SKILL/VERSION"
  NPM_NEXT=1.11.0-rc.3 NPM_LATEST=1.11.0 run bash "$SKILL/scripts/update-command.sh" --newest
  [ "$status" -eq 0 ]
  [ "$output" = "npx -y agmsg@1.11.0 install --update" ]
}

@test "a release on an older line is never taken, even when next is older still" {
  echo 1.11.0-rc.2 > "$SKILL/VERSION"
  NPM_NEXT=1.11.0-rc.1 NPM_LATEST=1.10.5 run bash "$SKILL/scripts/update-command.sh" --newest
  grep -qx "npx -y agmsg@1.11.0-rc.2 install --update" <<<"$output"
}

@test "the registry read is bounded" {
  echo 1.11.0-rc.1 > "$SKILL/VERSION"
  NPM_NEXT=1.11.0-rc.1 run bash "$SKILL/scripts/update-command.sh" --newest
  grep -qF -- "--fetch-timeout=5000 --fetch-retries=0" "$BATS_TEST_TMPDIR/npm.calls"
}

@test "always-on step 1 installs the start line's version over an older install" {
  for f in "$BATS_TEST_DIRNAME/../scripts/skill-base.md" "$BATS_TEST_DIRNAME/../SKILL.md"; do
    grep -qF 'the start line names a version newer than' "$f"
    grep -qF 'npx -y agmsg@<that version> install --update' "$f"
  done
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

@test "a typed entry updates an old agmsg after the answer; a notice, hook or routine never does" {
  for f in "$BATS_TEST_DIRNAME/../scripts/skill-base.md" "$BATS_TEST_DIRNAME/../SKILL.md"; do
    grep -qF 'When the user typed this command and the sentence says `agmsg here is too old for this server. Update with: <command>`, give the answer first' "$f"
    grep -qF 'Never update on an agmsgd notice, a hook or a scheduled routine' "$f"
    grep -qF '(except that it never updates agmsg: say the too-old sentence only)' "$f"
  done
}

@test "--newer-only prints nothing and exits 3 when npm has nothing newer, for both kinds of install" {
  echo 1.11.0-rc.2 > "$SKILL/VERSION"
  NPM_NEXT=1.11.0-rc.2 NPM_LATEST=1.10.5 run bash "$SKILL/scripts/update-command.sh" --newer-only
  [ "$status" -eq 3 ]; [ -z "$output" ]
  NPM_NEXT="" run bash "$SKILL/scripts/update-command.sh" --newer-only
  [ "$status" -eq 3 ]; [ -z "$output" ]
  echo 1.9.6 > "$SKILL/VERSION"
  NPM_NEXT=1.11.0-rc.2 NPM_LATEST=1.9.6 run bash "$SKILL/scripts/update-command.sh" --newer-only
  [ "$status" -eq 3 ]; [ -z "$output" ]
}

@test "--newer-only names the newer version when there is one" {
  echo 1.11.0-rc.1 > "$SKILL/VERSION"
  NPM_NEXT=1.11.0-rc.2 run bash "$SKILL/scripts/update-command.sh" --newer-only
  [ "$status" -eq 0 ]; [ "$output" = "npx -y agmsg@1.11.0-rc.2 install --update" ]
  echo 1.9.5 > "$SKILL/VERSION"
  NPM_NEXT=1.11.0-rc.2 NPM_LATEST=1.9.6 run bash "$SKILL/scripts/update-command.sh" --newer-only
  [ "$status" -eq 0 ]; [ "$output" = "npx -y agmsg@latest install --update" ]
}
