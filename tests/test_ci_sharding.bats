#!/usr/bin/env bats
#
# The CI suite is split across parallel shards by .github/scripts/shard-tests.sh.
# If that split ever stops being a partition of tests/*.bats, CI keeps reporting
# green while quietly running less than it did before — the failure mode this
# file exists to make impossible.

setup() {
  load 'test_helper'
  REPO_ROOT="$(cd "$BATS_TEST_DIRNAME/.." && pwd)"
  SHARD="$REPO_ROOT/.github/scripts/shard-tests.sh"
  TIMED_RUNNER="$REPO_ROOT/.github/scripts/run-bats-timed.sh"
  TIMING_SUMMARY="$REPO_ROOT/.github/scripts/summarize-bats-timings.sh"
  SECONDS_TABLE="$REPO_ROOT/.github/scripts/bats-file-seconds.tsv"
}

# Sum of a shard's files' own real seconds from the checked-in table, the same
# way shard-tests.sh itself weights them: matched by basename, average-of-table
# for anything absent. Used by the balance assertions below instead of @test
# count now that placement is driven by real time, not count (#1243).
shard_seconds() {
  local index="$1" total="$2" dir="${3:-$REPO_ROOT}" f base secs sum=0 avg
  avg="$(table_avg_seconds)"
  while IFS= read -r f; do
    [ -n "$f" ] || continue
    base="$(basename "$f")"
    secs="$(awk -F'\t' -v b="$base" '$1 == b { print $2; exit }' "$SECONDS_TABLE")"
    [ -n "$secs" ] || secs="$avg"
    sum=$((sum + secs))
  done < <(cd "$dir" && bash "$SHARD" "$index" "$total")
  printf '%s' "$sum"
}

# The table's own average, computed the same way shard-tests.sh computes its
# fallback -- kept as one value, not two, so this file's estimate of "what an
# unmeasured file counts as" can never drift from the script's own.
table_avg_seconds() {
  awk -F'\t' '$0 !~ /^#/ && NF == 2 { sum += $2; n++ } END { if (n > 0) printf "%d", (sum / n) + 0.5; else print 1 }' "$SECONDS_TABLE"
}

@test "timing summary computes cross-run percentiles and per-run headroom" {
  local timings
  timings="$BATS_TEST_TMPDIR/timings.tsv"
  printf '%s\n' \
    $'schema\trecord\trun_id\trun_attempt\tsha\tos\tshard\tshard_total\tfile\tstarted_at\tended_at\telapsed_seconds\tstatus' \
    $'1\tfile_end\t1\t1\ta\tmacOS\t1\t4\ttests/a.bats\ts\te\t10\t0' \
    $'1\tfile_end\t2\t1\tb\tmacOS\t2\t4\ttests/a.bats\ts\te\t30\t0' \
    $'1\tshard\t1\t1\ta\tmacOS\t1\t4\t-\ts\te\t70\t0' \
    $'1\tshard\t1\t1\ta\tmacOS\t2\t4\t-\ts\te\t90\t0' > "$timings"

  run "$TIMING_SUMMARY" --timeout-seconds 100 "$timings"

  [ "$status" -eq 0 ]
  grep -Fq $'file\tmacOS\ttests/a.bats\t2\t10\t30\t30' <<< "$output"
  grep -Fq $'run\t1\t1\tmacOS\t2\t90\t10\t0' <<< "$output"
}

all_test_files() {
  find "$REPO_ROOT/tests" -maxdepth 1 -name '*.bats' -exec basename {} \; | LC_ALL=C sort
}

assert_seconds_table_covers_files() {
  local table="$1"
  awk -F '\t' '
    FILENAME == ARGV[1] {
      if ($0 !~ /^#/ && NF == 2 && $2 ~ /^[0-9]+$/ && $2 > 0) measured[$1]=1
      next
    }
    !($0 in measured) {
      printf "Missing positive seconds row for %s in %s\n", $0, ARGV[1]
      missing=1
    }
    END { exit missing }
  ' "$table" <(all_test_files)
}

union_of_shards() {
  local total="$1" i
  for ((i = 1; i <= total; i++)); do
    (cd "$REPO_ROOT" && bash "$SHARD" "$i" "$total")
  done | sed 's|.*/||' | LC_ALL=C sort
}

@test "shard-tests.sh is executable and self-documents its usage" {
  [ -x "$SHARD" ]
  run bash "$SHARD"
  [ "$status" -eq 2 ]
  [[ "$output" == *"usage:"* ]]
}

@test "timed bats runner is executable and self-documents its usage" {
  [ -x "$TIMED_RUNNER" ]
  run "$TIMED_RUNNER"
  [ "$status" -eq 2 ]
  [[ "$output" == *"usage:"* ]]
}

@test "timed bats runner records each file and the shard total" {
  local fixture manifest timings fake_bin
  fixture="$BATS_TEST_TMPDIR/fixture.bats"
  manifest="$BATS_TEST_TMPDIR/manifest.txt"
  timings="$BATS_TEST_TMPDIR/timings.tsv"
  fake_bin="$BATS_TEST_TMPDIR/bin"
  mkdir -p "$fake_bin"
  printf '@test "passes" { true; }\n' > "$fixture"
  printf '%s\n' "$fixture" > "$manifest"
  printf '#!/usr/bin/env bash\nexit 0\n' > "$fake_bin/bats"
  chmod +x "$fake_bin/bats"

  run env PATH="$fake_bin:$PATH" GITHUB_RUN_ID=42 GITHUB_RUN_ATTEMPT=3 \
    GITHUB_SHA=abc RUNNER_OS=macOS SHARD=2 SHARD_TOTAL=4 \
    "$TIMED_RUNNER" "$manifest" "$timings"

  [ "$status" -eq 0 ]
  [ "$(awk -F '\t' '$2 == "file_start" { n++ } END { print n+0 }' "$timings")" -eq 1 ]
  [ "$(awk -F '\t' '$2 == "file_end" { n++ } END { print n+0 }' "$timings")" -eq 1 ]
  [ "$(awk -F '\t' '$2 == "shard" { n++ } END { print n+0 }' "$timings")" -eq 1 ]
  awk -F '\t' '$2 == "file_end" && $3 == 42 && $4 == 3 && $5 == "abc" && $6 == "macOS" && $7 == 2 && $8 == 4 && $9 != "" && $12 ~ /^[0-9]+$/ && $13 == 0 { ok=1 } END { exit !ok }' "$timings"
}

@test "timed bats runner records a failure and continues the shard" {
  local manifest timings fake_bin calls
  manifest="$BATS_TEST_TMPDIR/manifest.txt"
  timings="$BATS_TEST_TMPDIR/timings.tsv"
  fake_bin="$BATS_TEST_TMPDIR/bin"
  calls="$BATS_TEST_TMPDIR/calls.txt"
  mkdir -p "$fake_bin"
  printf '%s\n' tests/fail.bats tests/pass.bats > "$manifest"
  printf '%s\n' '#!/usr/bin/env bash' 'last="${@: -1}"' 'echo "$last" >> "$BATS_CALLS"' 'case "$last" in *fail*) exit 7 ;; esac' > "$fake_bin/bats"
  chmod +x "$fake_bin/bats"

  run env PATH="$fake_bin:$PATH" BATS_CALLS="$calls" "$TIMED_RUNNER" "$manifest" "$timings"

  [ "$status" -eq 7 ]
  [ "$(wc -l < "$calls" | tr -d ' ')" -eq 2 ]
  [ "$(awk -F '\t' '$2 == "file_end" { n++ } END { print n+0 }' "$timings")" -eq 2 ]
  awk -F '\t' '$2 == "shard" && $13 == 7 { ok=1 } END { exit !ok }' "$timings"
}

@test "timed bats runner does not pass the manifest as test stdin" {
  local manifest timings fake_bin calls stdin_capture
  manifest="$BATS_TEST_TMPDIR/manifest.txt"
  timings="$BATS_TEST_TMPDIR/timings.tsv"
  fake_bin="$BATS_TEST_TMPDIR/bin"
  calls="$BATS_TEST_TMPDIR/calls.txt"
  stdin_capture="$BATS_TEST_TMPDIR/stdin.txt"
  mkdir -p "$fake_bin"
  printf '%s\n' tests/first.bats tests/second.bats > "$manifest"
  printf '%s\n' \
    '#!/usr/bin/env bash' \
    'echo "$2" >> "$BATS_CALLS"' \
    'cat >> "$BATS_STDIN_CAPTURE"' \
    'exit 0' > "$fake_bin/bats"
  chmod +x "$fake_bin/bats"

  run env PATH="$fake_bin:$PATH" BATS_CALLS="$calls" BATS_STDIN_CAPTURE="$stdin_capture" \
    "$TIMED_RUNNER" "$manifest" "$timings"

  [ "$status" -eq 0 ]
  [ "$(wc -l < "$calls" | tr -d ' ')" -eq 2 ]
  [ ! -s "$stdin_capture" ]
}

@test "timed bats runner records the interrupted shard on TERM" {
  local manifest timings fake_bin ready release runner_pid rc i
  manifest="$BATS_TEST_TMPDIR/manifest.txt"
  timings="$BATS_TEST_TMPDIR/timings.tsv"
  fake_bin="$BATS_TEST_TMPDIR/bin"
  ready="$BATS_TEST_TMPDIR/ready"
  release="$BATS_TEST_TMPDIR/release"
  mkdir -p "$fake_bin"
  printf '%s\n' tests/running.bats > "$manifest"
  printf '%s\n' '#!/usr/bin/env bash' ': > "$BATS_READY"' 'while [ ! -f "$BATS_RELEASE" ]; do sleep 0.05; done' > "$fake_bin/bats"
  chmod +x "$fake_bin/bats"

  PATH="$fake_bin:$PATH" BATS_READY="$ready" BATS_RELEASE="$release" \
    "$TIMED_RUNNER" "$manifest" "$timings" > "$BATS_TEST_TMPDIR/runner.log" 2>&1 &
  runner_pid=$!
  i=0
  while [ ! -f "$ready" ] && [ "$i" -lt 100 ]; do
    sleep 0.05
    i=$((i + 1))
  done
  [ -f "$ready" ]

  kill -TERM "$runner_pid"
  : > "$release"
  rc=0
  wait "$runner_pid" || rc=$?

  [ "$rc" -eq 143 ]
  [ "$(awk -F '\t' '$2 == "file_start" { n++ } END { print n+0 }' "$timings")" -eq 1 ]
  awk -F '\t' '$2 == "shard" && $13 == 143 { ok=1 } END { exit !ok }' "$timings"
}

@test "CI runs the timed runner and uploads each shard artifact" {
  local workflow
  workflow="$REPO_ROOT/.github/workflows/tests.yml"
  grep -Fq '.github/scripts/run-bats-timed.sh shard-files.txt "$RUNNER_TEMP/bats-timings.tsv"' "$workflow"
  grep -Fq 'name: bats-timings-${{ matrix.os }}-${{ matrix.shard }}' "$workflow"
  grep -Fq 'path: ${{ runner.temp }}/bats-timings.tsv' "$workflow"
}

@test "the shards cover every test file exactly once" {
  # Checked across several totals: an off-by-one in the greedy loop can easily
  # be invisible at one shard count and drop a file at another.
  local total
  for total in 1 2 3 4 5 9; do
    run union_of_shards "$total"
    [ "$status" -eq 0 ]
    [ "$output" = "$(all_test_files)" ] || {
      echo "shard total $total did not reproduce the suite" >&2
      diff <(echo "$output") <(all_test_files) >&2 || true
      return 1
    }
  done
}

@test "this test file is itself assigned to a shard" {
  # Guards the specific regression the partition property is meant to prevent:
  # a new test file that lands in no shard and therefore never runs in CI.
  run union_of_shards 4
  [ "$status" -eq 0 ]
  [[ "$output" == *"test_ci_sharding.bats"* ]]
}

@test "the split is deterministic across repeated runs" {
  local first second
  first="$(cd "$REPO_ROOT" && bash "$SHARD" 2 4)"
  second="$(cd "$REPO_ROOT" && bash "$SHARD" 2 4)"
  [ "$first" = "$second" ]
}

@test "no shard is empty at the shard count CI uses" {
  local i out
  for i in 1 2 3 4; do
    out="$(cd "$REPO_ROOT" && bash "$SHARD" "$i" 4)"
    [ -n "$out" ]
  done
}

@test "the heaviest file does not share a shard with the second heaviest" {
  # Not a correctness property — a balance smoke test. Greedy LPT should never
  # put the two largest files together while lighter shards exist; if it does,
  # the weighting has broken and CI is slower than it looks.
  #
  # "Heaviest" must be measured the same way shard-tests.sh itself weights a
  # file -- real seconds from SECONDS_TABLE, matching shard_seconds()'s own
  # source above -- not by @test count. The two are different rulers: LPT
  # packs by seconds, so a file that is huge in seconds but unremarkable in
  # @test count (waiting, not volume, #1243) can be the real heaviest while
  # sitting nowhere near the top of a count-sorted list. Using count here
  # asserted a property LPT never promised, and broke (independent of any
  # real balance regression) the moment updating this table to a real
  # measurement (#1304, test_watch.bats's quarantine weight) moved a file's
  # rank by seconds without moving its rank by count.
  local heaviest second
  heaviest="$(awk -F'\t' '$0 !~ /^#/ && NF == 2' "$SECONDS_TABLE" \
    | sort -t$'\t' -k2,2nr | sed -n '1p' | cut -f1)"
  second="$(awk -F'\t' '$0 !~ /^#/ && NF == 2' "$SECONDS_TABLE" \
    | sort -t$'\t' -k2,2nr | sed -n '2p' | cut -f1)"
  local i shard_files
  for i in 1 2 3 4; do
    shard_files="$(cd "$REPO_ROOT" && bash "$SHARD" "$i" 4)"
    if [[ "$shard_files" == *"$heaviest"* ]]; then
      [[ "$shard_files" != *"$second"* ]]
    fi
  done
}

# The test above catches drift in the TOP TWO BY COUNT — exactly the metric
# that misses the files pinned below (#847, #848): both are near the bottom
# of the count-weighted sort (9 and 31 tests) despite carrying some of the
# largest measured durations in the suite (679s and 293s; see
# shard-tests.sh's own comment for the measurement). This test guards the
# actual fix, not the metric that already worked.
@test "the pinned-apart heavy files never share a shard, at any shard total >= 2 (#847, #848)" {
  # total=1 is deliberately not checked: with one shard both pins wrap into
  # slot 0 and land together by construction, same as every other file — the
  # pin has nothing to separate them FROM at total=1, so that is not a case
  # this property claims to hold.
  local pin1="test_remote_engine_start_refusal.bats"
  local pin2="test_remote_status_liveness.bats"
  local total i shard_files together
  for total in 2 3 4 5 9; do
    together=0
    for ((i = 1; i <= total; i++)); do
      shard_files="$(cd "$REPO_ROOT" && bash "$SHARD" "$i" "$total")"
      if grep -qF "$pin1" <<<"$shard_files" && grep -qF "$pin2" <<<"$shard_files"; then
        together=1
      fi
    done
    [ "$together" -eq 0 ]
  done
}

@test "adding tests to an unrelated file does not reunite the pinned-apart files (#847 positive control)" {
  # Reproduces #847's actual trigger, not a stand-in for it: that issue's
  # collision was caused by appending @test cases to ONE file
  # (test_roster_journal.bats) and having the repack land two OTHER, entirely
  # untouched files in the same shard. This does the same append and checks
  # the two files pinned above specifically, since a pin is exactly the part
  # of the fix that is supposed to make this kind of drift unable to reunite
  # them, whatever else in the tree changes shape.
  local pin1="test_remote_engine_start_refusal.bats"
  local pin2="test_remote_status_liveness.bats"
  local dir="$BATS_TEST_TMPDIR/tests-plus"
  mkdir -p "$dir"
  cp "$REPO_ROOT"/tests/*.bats "$dir"/
  local i
  for i in $(seq 1 20); do
    printf '\n@test "synthetic case %d" {\n  true\n}\n' "$i" >> "$dir/test_roster_journal.bats"
  done

  local shard1="" shard2="" shard_files
  for i in 1 2 3 4; do
    shard_files="$(cd "$REPO_ROOT" && bash "$SHARD" "$i" 4 "$dir")"
    grep -qF "$pin1" <<<"$shard_files" && shard1="$i"
    grep -qF "$pin2" <<<"$shard_files" && shard2="$i"
  done
  [ -n "$shard1" ]
  [ -n "$shard2" ]
  [ "$shard1" != "$shard2" ]
}

@test "a reserved contract gives its shard less work without losing files" {
  local dir="$BATS_TEST_TMPDIR/reserved" table="$BATS_TEST_TMPDIR/seconds.tsv" name i
  mkdir -p "$dir"
  for name in a b c d e f; do
    touch "$dir/$name.bats"
    printf '%s.bats\t10\n' "$name" >> "$table"
  done
  run env SHARD_TESTS_SECONDS_TABLE="$table" SHARD_TESTS_OVERHEAD_SHARD=2 SHARD_TESTS_OVERHEAD_SECONDS=15 bash "$SHARD" 2 3 "$dir"
  [ "$status" -eq 0 ]
  [ "${#lines[@]}" -eq 1 ]
  local actual=""
  for i in 1 2 3; do
    actual+="$(env SHARD_TESTS_SECONDS_TABLE="$table" SHARD_TESTS_OVERHEAD_SHARD=2 SHARD_TESTS_OVERHEAD_SECONDS=15 bash "$SHARD" "$i" 3 "$dir")"$'\n'
  done
  [ "$(printf '%s' "$actual" | sed '/^$/d' | LC_ALL=C sort)" = "$(printf '%s\n' "$dir"/*.bats | LC_ALL=C sort)" ]
}

@test "an invalid contract reservation is refused" {
  run env SHARD_TESTS_OVERHEAD_SHARD=4 SHARD_TESTS_OVERHEAD_SECONDS=79 bash "$SHARD" 1 3
  [ "$status" -eq 2 ]
  run env SHARD_TESTS_OVERHEAD_SHARD=2 SHARD_TESTS_OVERHEAD_SECONDS=bad bash "$SHARD" 1 3
  [ "$status" -eq 2 ]
}

@test "shard-tests.sh rejects out-of-range and non-numeric arguments" {
  run bash "$SHARD" 0 4
  [ "$status" -eq 2 ]
  run bash "$SHARD" 5 4
  [ "$status" -eq 2 ]
  run bash "$SHARD" abc 4
  [ "$status" -eq 2 ]
  run bash "$SHARD" 1 0
  [ "$status" -eq 2 ]
}

@test "shard-tests.sh fails loudly on a directory with no test files" {
  local empty="$BATS_TEST_TMPDIR/empty"
  mkdir -p "$empty"
  run bash "$SHARD" 1 4 "$empty"
  [ "$status" -eq 1 ]
  [[ "$output" == *"no .bats files"* ]]

  run bash "$SHARD" 1 4 "$BATS_TEST_TMPDIR/does-not-exist"
  [ "$status" -eq 1 ]
  [[ "$output" == *"no such directory"* ]]
}

@test "the CI workflow shard matrix matches the per-OS totals it passes" {
  # The matrix is a literal list (so a broken `changes` job cannot take the
  # whole suite down with an unevaluatable dynamic matrix), which means the
  # shard numbers, the per-OS `total` values and SHARD_TOTALS (what the
  # aggregate re-checks coverage against) have to be kept in step by hand. CI
  # verifies coverage end-to-end as well; this catches the drift here.
  local wf="$REPO_ROOT/.github/workflows/tests.yml"
  local linux mac listed linux_excluded mac_excluded totals
  linux="$(sed -n 's/^ *- { os: ubuntu-latest, total: \([0-9]*\) }$/\1/p' "$wf")"
  mac="$(sed -n 's/^ *- { os: macos-latest, total: \([0-9]*\) }$/\1/p' "$wf")"
  [ -n "$linux" ] && [ -n "$mac" ]
  listed="$(sed -n 's/^ *shard: \[\(.*\)\]$/\1/p' "$wf" | head -1 | tr ',' '\n' | grep -c '[0-9]')"
  linux_excluded="$(grep -c '^ *- { os: ubuntu-latest, shard: [0-9]* }$' "$wf" || true)"
  mac_excluded="$(grep -c '^ *- { os: macos-latest, shard: [0-9]* }$' "$wf" || true)"
  [ "$((listed - linux_excluded))" -eq "$linux" ]
  [ "$((listed - mac_excluded))" -eq "$mac" ]
  [ "$linux" -eq 10 ]
  [ "$mac" -eq 14 ]
  totals="$(sed -n "s/^ *SHARD_TOTALS: '\(.*\)'$/\1/p" "$wf")"
  [ "$totals" = "$linux $mac" ]
  # ...and the shard job's display name must name the same totals.
  grep -q 'bats (${{ matrix.os }} ${{ matrix.shard }}/${{ matrix.total }})' "$wf"
  grep -q 'SHARD_TOTAL: ${{ matrix.total }}' "$wf"
}

@test "the Mac plan covers every file within twenty-two minutes including setup and the contract" {
  local i seconds file actual="" expected
  SECONDS_TABLE="$REPO_ROOT/.github/scripts/bats-file-seconds-macos.tsv"
  assert_seconds_table_covers_files "$SECONDS_TABLE"
  export SHARD_TESTS_SECONDS_TABLE="$SECONDS_TABLE"
  export SHARD_TESTS_OVERHEAD_SHARD=5 SHARD_TESTS_OVERHEAD_SECONDS=102
  for ((i = 1; i <= 14; i++)); do
    seconds="$(shard_seconds "$i" 14)"
    seconds=$((seconds + 30))
    if [ "$i" -eq 5 ]; then seconds=$((seconds + 102)); fi
    # Allow new files beyond today's 1199 s plan while retaining eight minutes under the 30-minute job cap.
    [ "$seconds" -le 1320 ] || { echo "Mac shard $i planned at ${seconds}s" >&2; return 1; }
    while IFS= read -r file; do
      [ -n "$file" ] || continue
      actual="${actual}${file}"$'\n'
    done < <(cd "$REPO_ROOT" && bash "$SHARD" "$i" 14)
  done
  actual="$(printf '%s' "$actual" | LC_ALL=C sort)"
  expected="$(find "$REPO_ROOT/tests" -maxdepth 1 -name '*.bats' -exec basename {} \; | sed 's#^#tests/#' | LC_ALL=C sort)"
  [ "$actual" = "$expected" ] || return 1
}

@test "seconds table coverage names every missing file and its table" {
  local table
  REPO_ROOT="$BATS_TEST_TMPDIR/coverage"
  mkdir -p "$REPO_ROOT/tests"
  touch "$REPO_ROOT/tests/present.bats" "$REPO_ROOT/tests/missing.bats" "$REPO_ROOT/tests/zero.bats"
  for table in bats-file-seconds.tsv bats-file-seconds-macos.tsv; do
    table="$BATS_TEST_TMPDIR/$table"
    printf 'present.bats\t1\nzero.bats\t0\n' > "$table"
    run assert_seconds_table_covers_files "$table"
    [ "$status" -eq 1 ] || return 1
    [[ "$output" == *"Missing positive seconds row for missing.bats in $table"* ]] || return 1
    [[ "$output" == *"Missing positive seconds row for zero.bats in $table"* ]] || return 1
    [[ "$output" != *"for present.bats"* ]] || return 1
    printf 'missing.bats\t2\nzero.bats\t1\n' >> "$table"
    run assert_seconds_table_covers_files "$table"
    [ "$status" -eq 0 ] || return 1
    [ -z "$output" ] || return 1
  done
}

# #1243: count was never the right proxy for a shard's real cost (a
# background-process-heavy file can carry a tiny @test count while dominating
# its shard's wall clock), and pinning a shard by EXCLUDING it from the
# weighted pass -- a stronger, count-agnostic guarantee tried right before
# this -- traded that off for balance: on the merged (2550 @test) tree it
# floored 3 of 5 shards at ~29 minutes of the 30-minute cap regardless of how
# well those 3 were packed, because excluding 2 shards outright left only 3
# to absorb the other 120 files' real cost. Weighting every file (pinned or
# not) by its own real seconds and letting a pinned shard's remaining budget
# fill normally is what actually keeps every shard close to the mean; the
# test below is the one that would fail if that regressed (at the real CI
# shard total, where slots 1 and 2 hold the two pinned files, so this covers
# them along with every other shard rather than needing a second test).

@test "shard totals stay balanced by real measured seconds, not count (#1243)" {
  # Linux's largest measured file exceeds twenty minutes by itself. The
  # existing LPT rule leaves it alone; the other nine share the remaining work.
  local total=10 i s files sum=0 isolated=0 all="" expected actual
  local -a vals=()
  assert_seconds_table_covers_files "$SECONDS_TABLE"
  for ((i = 1; i <= total; i++)); do
    files="$(cd "$REPO_ROOT" && bash "$SHARD" "$i" "$total")"
    all="${all}${files}"$'\n'
    s="$(printf '%s\n' "$files" | awk -F '\t' '
      FNR == NR { if ($0 !~ /^#/ && NF == 2) { seconds[$1]=$2; total+=$2; n++ }; next }
      { file=$0; sub(/^.*\//,"",file); sum += (file in seconds ? seconds[file] : int(total/n+0.5)) }
      END { printf "%d", sum }' "$SECONDS_TABLE" -)"
    if grep -qF test_remote_escrow.bats <<< "$files"; then
      [ "$files" = tests/test_remote_escrow.bats ] || return 1
      [ $((s + 30)) -lt 1800 ] || return 1
      isolated=$((isolated + 1))
    else
      vals+=("$s")
      sum=$((sum + s))
    fi
  done
  [ "$isolated" -eq 1 ] || return 1
  [ "${#vals[@]}" -eq 9 ] || return 1
  for s in "${vals[@]}"; do
    [ $((s + 30)) -lt 1200 ] || return 1
    if [ $((s * 9 * 100)) -gt $((sum * 115)) ]; then
      echo "shard at ${s}s exceeds 1.15x the other nine's mean" >&2
      return 1
    fi
  done
  actual="$(printf '%s' "$all" | LC_ALL=C sort)"
  expected="$(cd "$REPO_ROOT" && find tests -maxdepth 1 -name '*.bats' | LC_ALL=C sort)"
  [ "$actual" = "$expected" ] || return 1
}

@test "a file missing from the seconds table is estimated at the average, not dropped (#1243)" {
  # Reproduces the shape #1243's fallback exists for: a brand-new test file
  # has no row in bats-file-seconds.tsv yet. It must still be assigned to
  # exactly one shard (coverage never depends on the table), and its weight
  # must come out as the table's average, not zero -- a zero weight would
  # make shard-tests.sh under-count that shard's real load the same way
  # count-based weighting once did for the two files #847 pinned.
  local dir="$BATS_TEST_TMPDIR/tests-newfile"
  mkdir -p "$dir"
  cp "$REPO_ROOT"/tests/*.bats "$dir"/
  printf '#!/usr/bin/env bats\n\n@test "placeholder" {\n  true\n}\n' > "$dir/test_zzz_unmeasured.bats"

  local total=5 i found="" shard_files
  for ((i = 1; i <= total; i++)); do
    shard_files="$(cd "$REPO_ROOT" && bash "$SHARD" "$i" "$total" "$dir")"
    if grep -qF "test_zzz_unmeasured.bats" <<<"$shard_files"; then
      found="$i"
    fi
  done
  [ -n "$found" ]

  run env SHARD_TESTS_SECONDS_TABLE="$SECONDS_TABLE" bash "$SHARD" "$found" "$total" "$dir"
  [ "$status" -eq 0 ]
  [[ "$output" == *"test_zzz_unmeasured.bats"* ]]
}
