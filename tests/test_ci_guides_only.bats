#!/usr/bin/env bats

# A pull request that changes only guide articles (and their images) takes no
# shard, contract or app runner. The classifier is .github/scripts/guides-only.sh;
# the workflow's own detect step calls it. These run the script directly and
# the detect step lifted out of tests.yml, and check which jobs the flag skips.

load test_helper

ROOT="$BATS_TEST_DIRNAME/.."
WORKFLOW="$ROOT/.github/workflows/tests.yml"
SCRIPT="$ROOT/.github/scripts/guides-only.sh"

_classify() {
  local f="$BATS_TEST_TMPDIR/list"
  printf '%s\n' "$@" > "$f"
  bash "$SCRIPT" "$f"
}

@test "guides-only: guide articles and images alone are guides-only" {
  [ "$(_classify site/src/content/guides/en/first-team.md)" = true ]
  [ "$(_classify site/src/content/guides/ja/first-team.md site/src/content/guides/en/first-team.md)" = true ]
  [ "$(_classify site/public/guides/first-team/step-1.png)" = true ]
  [ "$(_classify site/src/content/guides/en/a.md site/public/guides/a/one.webp site/public/guides/a/two.svg)" = true ]
}

@test "guides-only: a guide plus a script is not" {
  [ "$(_classify site/src/content/guides/en/a.md scripts/send.sh)" = false ]
  [ "$(_classify scripts/send.sh site/src/content/guides/en/a.md)" = false ]
}

@test "guides-only: other site files, other guide folders and deeper paths are not" {
  [ "$(_classify site/src/pages/index.astro)" = false ]
  [ "$(_classify site/src/content/guides/fr/a.md)" = false ]
  [ "$(_classify site/src/content/guides/en/sub/a.md)" = false ]
  [ "$(_classify site/src/content/guides/en/a.mdx)" = false ]
  [ "$(_classify site/src/content/guides/en/.md)" = false ]
  [ "$(_classify site/public/guides/a/b/c.png)" = false ]
  [ "$(_classify site/public/guides/a/script.js)" = false ]
  [ "$(_classify site/public/guides/loose.png)" = false ]
  [ "$(_classify docs/x.md)" = false ]
  [ "$(_classify .github/workflows/tests.yml)" = false ]
}

@test "guides-only: a rename from outside the places into them is not (both names are listed)" {
  [ "$(_classify scripts/old-name.md site/src/content/guides/en/a.md)" = false ]
  # And out of them.
  [ "$(_classify site/src/content/guides/en/a.md docs/a.md)" = false ]
}

@test "guides-only: a deletion of a guide is guides-only, a deletion elsewhere is not" {
  [ "$(_classify site/src/content/guides/ja/old.md)" = true ]
  [ "$(_classify site/src/content/guides/ja/old.md scripts/old.sh)" = false ]
}

@test "guides-only: an empty list, a blank line, and a list that cannot be read are not" {
  : > "$BATS_TEST_TMPDIR/empty"
  [ "$(bash "$SCRIPT" "$BATS_TEST_TMPDIR/empty")" = false ]
  [ "$(_classify '')" = false ]
  printf 'site/src/content/guides/en/a.md\n\n' > "$BATS_TEST_TMPDIR/blank"
  [ "$(bash "$SCRIPT" "$BATS_TEST_TMPDIR/blank")" = false ]
  [ "$(bash "$SCRIPT" "$BATS_TEST_TMPDIR/no-such-file")" = false ]
  [ "$(bash "$SCRIPT")" = false ]
  [ "$(bash "$SCRIPT" "$BATS_TEST_TMPDIR")" = false ]
  printf 'site/src/content/guides/en/a.md\n' > "$BATS_TEST_TMPDIR/locked"
  chmod 000 "$BATS_TEST_TMPDIR/locked"
  if [ "$(id -u)" != 0 ]; then
    [ "$(bash "$SCRIPT" "$BATS_TEST_TMPDIR/locked")" = false ]
  fi
  chmod 600 "$BATS_TEST_TMPDIR/locked"
}

@test "guides-only: odd names fail toward running everything" {
  [ "$(_classify '"site/src/content/guides/en/caf\303\251.md"')" = false ]
  [ "$(_classify 'site/src/content/guides/en/../../../../scripts/x.md')" = false ]
  [ "$(_classify '/site/src/content/guides/en/a.md')" = false ]
  [ "$(_classify 'site/src/content/guides/en//a.md')" = false ]
  [ "$(_classify 'site/src/content/guides/en/a\b.md')" = false ]
  [ "$(_classify 'site/public/guides/../x/a.png')" = false ]
}

# The detect step from its file-list read to the end of its run block, with the
# read replaced by a list this test supplies (the same lift test_ci_skill_set uses).
_detect() {
  local script="$BATS_TEST_TMPDIR/detect.sh" start end
  start=$(grep -n 'changed=\$(git diff --name-only' "$WORKFLOW" | head -1 | cut -d: -f1)
  end=$(grep -n "^      # This run's base, for the next push" "$WORKFLOW" | head -1 | cut -d: -f1)
  [ -n "$start" ] && [ -n "$end" ] && [ "$end" -gt "$start" ]
  { echo 'set -euo pipefail'
    sed -n "${start},$((end - 1))p" "$WORKFLOW" \
      | sed 's/^          //' \
      | sed 's|changed=\$(git diff --name-only --no-renames "\$BASE_SHA\.\.\.\$HEAD_SHA")|changed="$CHANGED"|'
  } > "$script"
  OUT="$BATS_TEST_TMPDIR/out"
  : > "$OUT"
  (cd "$ROOT" && CHANGED="$(printf '%s\n' "$@")" GITHUB_OUTPUT="$OUT" RUNNER_TEMP="$BATS_TEST_TMPDIR" bash "$script") > "$BATS_TEST_TMPDIR/log" 2>&1
}
_out() { sed -n "s/^$1=//p" "$OUT"; }

@test "guides-only: the detect step sets the flag for a guides-only diff and keeps docs-only" {
  _detect site/src/content/guides/en/a.md site/public/guides/a/p.png
  [ "$(_out guides_only)" = true ]
  [ "$(_out docs_only)" = true ]
  [ "$(_out contracts_needed)" = false ]
}

@test "guides-only: the detect step does not set it for a guide plus code, or for other site files" {
  _detect site/src/content/guides/en/a.md scripts/send.sh
  [ "$(_out guides_only)" = false ]
  [ "$(_out docs_only)" = false ]
  _detect site/src/pages/index.astro
  [ "$(_out guides_only)" = false ]
  [ "$(_out docs_only)" = true ]
  _detect site/src/content/guides/en/a.md docs/x.md
  [ "$(_out guides_only)" = false ]
}

@test "guides-only: an empty diff is not guides-only" {
  _detect ""
  [ "$(_out guides_only)" = false ]
}

@test "guides-only: the early exits (daily, push, release) write false; a closed run leaves it unset, which is not true" {
  local n
  n=$(grep -c 'echo "guides_only=false" >> "\$GITHUB_OUTPUT"' "$WORKFLOW")
  [ "$n" -ge 3 ]
}

# The job-level condition of a job (the first "if:" at job indent).
_job_if() {
  awk -v j="  $1:" '$0 == j {f=1; next} f && /^  [a-z0-9-]+:$/ {exit} f && /^    if:/ {print; exit}' "$WORKFLOW"
}

@test "guides-only: the shard, contract and app jobs skip on the flag at the job level" {
  local j
  for j in bats-shard age-v1-contract storage-jsonl app-check server-check app-test-windows; do
    run _job_if "$j"
    # The skip needs the detect job itself to have succeeded, not only its
    # output: a failed later step of that job leaves the output in place.
    [[ "$output" == *"(needs.changes.result != 'success' || needs.changes.outputs.guides_only != 'true')"* ]] || { echo "$j: $output"; false; }
  done
}

@test "guides-only: the required reporters and the gate jobs are never skipped by the flag" {
  local j
  for j in bats bats-windows changes enforced-assertions errexit-status-reads unguarded-env-reads private-names; do
    run _job_if "$j"
    [[ "$output" != *"guides_only"* ]] || { echo "$j: $output"; false; }
  done
}

# The aggregate's shard-result step, run with the inputs each case names.
_aggregate() {
  local script="$BATS_TEST_TMPDIR/agg.sh" start end
  start=$(grep -n 'name: Check shard results' "$WORKFLOW" | head -1 | cut -d: -f1)
  [ -n "$start" ]
  start=$(awk -v s="$start" 'NR > s && /^        run: \|/ { print NR; exit }' "$WORKFLOW")
  end=$(awk -v s="$start" 'NR > s && !/^          / && !/^$/ { print NR; exit }' "$WORKFLOW")
  [ -n "$start" ] && [ -n "$end" ]
  sed -n "$((start + 1)),$((end - 1))p" "$WORKFLOW" | sed 's/^          //' > "$script"
  RESULT="$1" GUIDES_ONLY="$2" CHANGES_RESULT="$3" bash "$script" >/dev/null 2>&1
}

@test "guides-only: the aggregate passes skipped shards only for the flag with a successful detect job" {
  _aggregate skipped true success
  run _aggregate skipped true failure
  [ "$status" -ne 0 ]
  run _aggregate skipped true cancelled
  [ "$status" -ne 0 ]
  run _aggregate skipped true ''
  [ "$status" -ne 0 ]
  run _aggregate skipped '' failure
  [ "$status" -ne 0 ]
  run _aggregate skipped false success
  [ "$status" -ne 0 ]
  run _aggregate failure true success
  [ "$status" -ne 0 ]
  _aggregate success false success
}
