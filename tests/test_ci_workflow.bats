#!/usr/bin/env bats

node_job_script() {
  awk '
    /^      - name: Run all top-level Node tests$/ { step = 1; next }
    step && /^        run: \|$/ { body = 1; next }
    body && /^          / { sub(/^          /, ""); print; next }
    body { exit }
  ' "$BATS_TEST_DIRNAME/../.github/workflows/tests.yml"
}

@test "Node CI rejects an empty glob instead of reporting a passing empty suite" {
  local tree="$BATS_TEST_TMPDIR/empty" script="$BATS_TEST_TMPDIR/node-job.sh"
  mkdir -p "$tree/tests"
  node_job_script > "$script"
  [ -s "$script" ]
  cd "$tree"
  run bash "$script"
  [ "$status" -eq 1 ]
  grep -Fq 'tests/*.test.mjs matched no files' <<<"$output"
}

@test "Node CI runs a new file through the glob and keeps the required summary wired" {
  local tree="$BATS_TEST_TMPDIR/tree" script="$BATS_TEST_TMPDIR/node-job.sh" node_bin="$BATS_TEST_TMPDIR/bin"
  mkdir -p "$tree/tests" "$node_bin"
  printf '#!/usr/bin/env bash\nprintf "%%s\\n" "$@"\n' > "$node_bin/node"
  chmod +x "$node_bin/node"
  touch "$tree/tests/first.test.mjs"
  node_job_script > "$script"
  [ -s "$script" ]
  cd "$tree"
  PATH="$node_bin:$PATH" run bash "$script"
  [ "$status" -eq 0 ]
  grep -Fxq -- '--test-concurrency=2' <<<"$output"
  grep -Fxq tests/first.test.mjs <<<"$output"
  touch "$tree/tests/new.test.mjs"
  PATH="$node_bin:$PATH" run bash "$script"
  [ "$status" -eq 0 ]
  grep -Fxq tests/new.test.mjs <<<"$output"
  local workflow="$BATS_TEST_DIRNAME/../.github/workflows/tests.yml"
  grep -Fq 'needs: [changes, bats-shard, node-unit]' "$workflow"
  grep -Fq 'RESULT: ${{ needs.node-unit.result }}' "$workflow"
  local job
  job="$(sed -n '/^  node-unit:/,/^  # The age-v1 vectors/p' "$workflow")"
  grep -Fq "if: needs.changes.outputs.docs_only != 'true'" <<<"$job"
  if grep -Fq 'sync_changed' <<<"$job"; then return 1; fi
}

@test "remote CI watches the data plane and its sync contracts" {
  local workflow="$BATS_TEST_DIRNAME/../.github/workflows/tests.yml"

  run grep -F 'scripts/internal/*' "$workflow"
  [ "$status" -eq 0 ]
  run grep -F 'scripts/drivers/storage/*' "$workflow"
  [ "$status" -eq 0 ]
  run grep -F 'scripts/lib/*' "$workflow"
  [ "$status" -eq 0 ]
  run grep -F 'tests/*sync*.*' "$workflow"
  [ "$status" -eq 0 ]
  run grep -F 'tests/test_remote*.bats' "$workflow"
  [ "$status" -eq 0 ]
}

@test "age-v1 CI runs every age-gated test in the ubuntu shards with a pinned, digest-checked age" {
  local workflow="$BATS_TEST_DIRNAME/../.github/workflows/tests.yml"

  run grep -F 'filippo.io/age/cmd/age-keygen@v1.3.1' "$workflow"
  [ "$status" -eq 0 ]
  run grep -F 'echo "$(go env GOPATH)/bin" >> "$GITHUB_PATH"' "$workflow"
  [ "$status" -eq 0 ]
  # The age-gated tests run in the ubuntu shards, each with its file. What has
  # to hold is that those shards install the same pinned release, check its
  # digest, and FAIL rather than skip when it is missing: a skip in a shard
  # for want of the binary is how 30 tests once ran nowhere. The contract job
  # no longer runs them a second time.
  run grep -F 'AGMSG_REQUIRE_AGE: ${{ matrix.os == '"'"'ubuntu-latest'"'"' && '"'"'1'"'"' || '"'"''"'"' }}' "$workflow"
  [ "$status" -eq 0 ]
  run grep -F 'Install pinned age (Linux)' "$workflow"
  [ "$status" -eq 0 ]
  run grep -F 'AGE_SHA256: bdc69c09cbdd6cf8b1f333d372a1f58247b3a33146406333e30c0f26e8f51377' "$workflow"
  [ "$status" -eq 0 ]
  run grep -F 'sha256sum -c' "$workflow"
  [ "$status" -eq 0 ]
  run grep -F 'Run every age-gated test' "$workflow"
  [ "$status" -ne 0 ]
}

@test "CI: a docs-only skip and a passing suite are not the same green (#798)" {
  # The docs-only path reports the bats checks green without running the
  # suite, which is right for the required context and wrong for a reader:
  # #776's green was once put forward as evidence that the base was fine, and
  # that shard had run nothing. What this pins is that the run SAYS which green
  # it is, in three places, and that the required context is not renamed.
  local workflow="$BATS_TEST_DIRNAME/../.github/workflows/tests.yml"
  # 1. The shard job's name carries the marker, keyed on the docs_only output.
  #    Shard checks are not required contexts, so the name may vary.
  grep -Fq "name: bats (\${{ matrix.os }} \${{ matrix.shard }}/\${{ matrix.total }})\${{ needs.changes.outputs.docs_only == 'true' && ' — docs-only, suite skipped' || '' }}" "$workflow"
  # 2. The aggregate -- the required context -- keeps its exact name, once,
  #    unconditionally.
  [ "$(grep -c '^    name: bats$' "$workflow")" -eq 1 ]
  # 3. Both greens are named on the aggregate's own output: the skip as an
  #    annotation and a summary heading, the full pass as a summary heading
  #    that carries the file count.
  grep -Fq '::notice title=bats::docs-only diff — the bats suite did not run on any shard' "$workflow"
  grep -Fq '"## bats: docs-only, suite skipped"' "$workflow"
  grep -Fq '"## bats: suite ran"' "$workflow"
  grep -Fq '"$count test files ran on $ran, and every shard that ran passed."' "$workflow"
  # 4. And on the shard itself, so the checks tab shows it per job.
  grep -Fq '::notice title=bats shard skipped::docs-only diff — this shard ran 0 test files' "$workflow"
  # 5. #1057 (measured): `gh run rerun --failed` only re-executes the shards
  #    that failed, so a shard from the ORIGINAL run had no fresh
  #    bats-manifest-* artifact in the rerun -- the aggregate's manifest
  #    download came up empty for it (`cat: manifests/bats-manifest-macos-
  #    latest-*/shard-files.txt: No such file`) and the required check went
  #    red even though every shard had actually passed. The aggregate no
  #    longer depends on any artifact a shard uploaded: it recomputes the
  #    same partition itself, via shard-tests.sh for every shard
  #    1..SHARD_TOTAL, which needs nothing from this run's own shards to
  #    have produced anything.
  if grep -Fq 'Download shard manifests' "$workflow"; then false; fi
  if grep -Fq 'name: bats-manifest-' "$workflow"; then false; fi
  grep -Fq 'for shard in $(seq 1 "$SHARD_TOTAL")' "$workflow"
  grep -Fq '.github/scripts/shard-tests.sh "$shard" "$SHARD_TOTAL"' "$workflow"
}

@test "CI: the #798 pins go red when the marker is taken back out (mutation control)" {
  # A pin that stays green when the thing it pins is removed is not a pin.
  local workflow="$BATS_TEST_DIRNAME/../.github/workflows/tests.yml" mutant="$BATS_TEST_TMPDIR/tests.yml"
  sed "s/ && ' — docs-only, suite skipped' || ''//" "$workflow" > "$mutant"
  # The mutation took: the marker is gone from the copy.
  if grep -Fq "docs-only, suite skipped' || ''" "$mutant"; then false; fi
  # ...and the name pin no longer matches it.
  if grep -Fq "name: bats (\${{ matrix.os }} \${{ matrix.shard }}/\${{ matrix.total }})\${{ needs.changes.outputs.docs_only == 'true' && ' — docs-only, suite skipped' || '' }}" "$mutant"; then false; fi
}

# The suite has to run on the shape that actually gets dogfooded. A PR is only
# ever tested as "this head against the base it was opened on", so when several
# PRs collect on one integration branch, the tip -- all of them together -- is a
# tree no PR run has seen. The push leg on `integration/**` is what covers it.
@test "tests run on integration branches, on both legs; a push to main runs nothing" {
  local workflow="$BATS_TEST_DIRNAME/../.github/workflows/tests.yml"

  # Pull requests to main and to integration branches run the checks.
  run grep -c "branches: \[main, 'integration/\*\*'\]" "$workflow"
  [ "$status" -eq 0 ]
  [ "$output" = "1" ]
  # A push runs only on integration branches. A push to main runs nothing:
  # the pull request passed before the merge, and the daily run covers main.
  run grep -A1 '^  push:' "$workflow"
  [ "$status" -eq 0 ]
  grep -Fq "branches: ['integration/**']" <<<"$output"
  [ "$(grep -c 'main' <<<"$output")" = "0" ]
}

# #1304: main pushes used to be the one case exempt from cancellation (their
# own group was a unique run id, so nothing could ever supersede one), on the
# theory that a release reads a specific main-push run and losing it would
# leave that commit with no verdict. Checking the actual release path found
# nothing depends on that: a release always tags main's CURRENT tip right
# after merging, and neither release.yml nor cut-release.sh look up a
# tests.yml run at all (release.yml is self-contained and tag-triggered, a
# different event). Three main-push runs queuing back to back on
# 2026-09-22, two of them already superseded before their macOS jobs even
# started, is what made this worth fixing rather than leaving as-is. Pins
# that main now shares the SAME cancel-on-newer-push behavior every other
# push branch already had, with no special case left for it.
@test "main pushes are cancelled by a newer push, the same as any other push branch" {
  local workflow="$BATS_TEST_DIRNAME/../.github/workflows/tests.yml"

  run grep -F 'cancel-in-progress: true' "$workflow"
  [ "$status" -eq 0 ]

  # No more special-cased run-id grouping for main.
  run grep -F "github.ref == 'refs/heads/main' && github.run_id" "$workflow"
  [ "$status" -eq 1 ]

  # main and every other push branch (only integration/** in practice) share
  # the same by-ref group, so a later push supersedes an earlier one on both.
  run grep -F "format('push-{0}', github.ref)" "$workflow"
  [ "$status" -eq 0 ]
}

# #1304: a merged/closed PR used to keep its own in-flight run alive with
# nothing left to cancel it (only a further push to the same PR ever
# re-triggered the pr-<number> concurrency group). Pins both halves of the
# fix: the trigger fires on close, and the run it produces does no real work
# -- it exists only to land in the group and let cancel-in-progress cancel
# whatever was still running for this PR.
@test "a closed PR triggers a run that skips the suite instead of running it (#1304)" {
  local workflow="$BATS_TEST_DIRNAME/../.github/workflows/tests.yml"

  run grep -F 'types: [opened, synchronize, reopened, closed]' "$workflow"
  [ "$status" -eq 0 ]

  run grep -F 'if [ "$ACTION" = "closed" ]; then' "$workflow"
  [ "$status" -eq 0 ]
  run bash -c "grep -A25 'if \[ \"\$ACTION\" = \"closed\" \]; then' '$workflow' | grep -c 'GITHUB_OUTPUT'"
  [ "$status" -eq 0 ]
  [ "$output" -eq 5 ]

  # Every heavy job must skip at the JOB level on a closed event, not merely
  # skip its own steps -- a job-level `if:` that still evaluates true lets
  # the matrix expand and each leg claim a runner for a no-op checkout, which
  # defeats the point of freeing macOS slots on close (review finding). Pins
  # both that the guarded form is present the expected number of times AND
  # that the old, unguarded form is gone everywhere -- a partial fix (some
  # jobs updated, one missed) would otherwise still pass a "present somewhere"
  # check.
  # Nine heavy jobs carry the guard: seven also skip on a guides-only diff
  # (.github/scripts/guides-only.sh), two never do (the required reporters).
  run bash -c "grep -c 'if: \${{ !cancelled() && github.event.action != .closed. }}' '$workflow'"
  [ "$status" -eq 0 ]
  [ "$output" -eq 2 ]
  run bash -c "grep -c 'if: \${{ !cancelled() && github.event.action != .closed. && (needs.changes.result != .success. || needs.changes.outputs.guides_only != .true.) }}' '$workflow'"
  [ "$status" -eq 0 ]
  [ "$output" -eq 7 ]
  # grep -c exits 1 on a zero count, which is the expected/wanted outcome
  # here, so only $output (not $status) is asserted on this one.
  run bash -c "grep -c 'if: \${{ !cancelled() }}\$' '$workflow'"
  [ "$output" -eq 0 ]
}





@test "CI: pushes run only the fast checks; nothing looks up or records a passed tree" {
  local workflow="$BATS_TEST_DIRNAME/../.github/workflows/tests.yml"
  # The full suite runs on the release pull request and daily; a push has no
  # tree to reuse, so the old lookup and records are gone, not left idle.
  [ "$(grep -cF '      - id: reuse' "$workflow" || true)" = 0 ]
  [ "$(grep -cF 'green-tree' "$workflow" || true)" = 0 ]
  [ "$(grep -cF 'partial-tree' "$workflow" || true)" = 0 ]
  [ "$(grep -cF 'needs.changes.outputs.reuse_run' "$workflow" || true)" = 0 ]
}

@test "CI: the macOS storage contract runs with the macOS shards when its inputs change" {
  local workflow="$BATS_TEST_DIRNAME/../.github/workflows/tests.yml"
  # Gated on the macOS shards running (daily, release pull request, macos
  # label) and on contracts_needed, not on the shard's own suite gate; bats is
  # installed for it even when the suite is skipped.
  grep -Fq "if: matrix.os == 'macos-latest' && matrix.shard == 5 && needs.changes.outputs.macos != 'false' && needs.changes.outputs.contracts_needed != 'false' && !cancelled()" "$workflow"
  grep -Fq "|| (matrix.os == 'macos-latest' && matrix.shard == 5 && needs.changes.outputs.macos != 'false' && needs.changes.outputs.contracts_needed != 'false')" "$workflow"
}

@test "CI: an ordinary pull request takes no macOS runner for the bats shards" {
  local workflow="$BATS_TEST_DIRNAME/../.github/workflows/tests.yml"
  grep -Fq "runs-on: \${{ (matrix.os == 'macos-latest' && (needs.changes.outputs.docs_only == 'true' || needs.changes.outputs.macos == 'false')) && 'ubuntu-latest' || matrix.os }}" "$workflow"
}

@test "CI: where macOS runs, the bats gate checks all fourteen macOS shards by name, runner and result" {
  local workflow="$BATS_TEST_DIRNAME/../.github/workflows/tests.yml"
  grep -Fq "name: Check that every macOS shard ran on macOS and passed" "$workflow"
  grep -Fq "if: needs.changes.outputs.macos != 'false' && needs.changes.outputs.docs_only != 'true'" "$workflow"
  grep -Fq 'for shard in 1 2 3 4 5 6 7 8 9 10 11 12 13 14; do' "$workflow"
  grep -Fq 'n="bats (macos-latest $shard/14)"' "$workflow"
  grep -Fq "SHARD_TOTALS: '10 14'" "$workflow"
  grep -Fq '{ os: macos-latest, total: 14 }' "$workflow"
  grep -Fq "SHARD_TESTS_OVERHEAD_SHARD: \${{ matrix.os == 'macos-latest' && '5' || '0' }}" "$workflow"
  grep -Fq "SHARD_TESTS_OVERHEAD_SECONDS: \${{ matrix.os == 'macos-latest' && '102' || '0' }}" "$workflow"
  grep -Fq "SHARD_TESTS_SECONDS_TABLE: \${{ matrix.os == 'macos-latest' && '.github/scripts/bats-file-seconds-macos.tsv' || '.github/scripts/bats-file-seconds.tsv' }}" "$workflow"
  if grep -Eq 'os: macos-latest, shard: [0-9]+ \}' "$workflow"; then return 1; fi
}
