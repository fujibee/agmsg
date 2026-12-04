#!/usr/bin/env bats
#
# The daily full run is re-run once when GitHub never gave a job a runner
# (.github/workflows/daily-rerun.yml, .github/scripts/unacquired-jobs.sh). Only a
# job with no runner and no steps counts: a job that ran and failed, or ran into
# its time limit, is a real result and must not be listed.

setup() {
  load 'test_helper'
  REPO_ROOT="$(cd "$BATS_TEST_DIRNAME/.." && pwd)"
  PICK="$REPO_ROOT/.github/scripts/unacquired-jobs.sh"
  WORKFLOW="$REPO_ROOT/.github/workflows/daily-rerun.yml"
}

@test "unacquired-jobs: lists failed or cancelled jobs with no runner and no steps" {
  run bash "$PICK" <<'JSON'
{"jobs":[
 {"name":"app typecheck","conclusion":"failure","runner_name":"","steps":[]},
 {"name":"bats (macos-latest 5/6)","conclusion":"cancelled","runner_name":null,"steps":[]},
 {"name":"bats (macos-latest 4/6)","conclusion":"cancelled","runner_name":"GitHub Actions 1","steps":[{"name":"Set up job"}]},
 {"name":"bats (macos-latest 2/6)","conclusion":"failure","runner_name":"GitHub Actions 2","steps":[{"name":"Set up job"}]},
 {"name":"storage contract","conclusion":"success","runner_name":"GitHub Actions 3","steps":[{"name":"Set up job"}]},
 {"name":"daily full run result","conclusion":"skipped","runner_name":"","steps":[]}
]}
JSON
  [ "$status" -eq 0 ]
  [ "$output" = $'app typecheck\nbats (macos-latest 5/6)' ]
}

@test "unacquired-jobs: reads every page of a paginated response" {
  run bash "$PICK" <<'JSON'
{"jobs":[{"name":"first page","conclusion":"failure","runner_name":"","steps":[]}]}
{"jobs":[{"name":"second page","conclusion":"cancelled","runner_name":"","steps":[]}]}
JSON
  [ "$status" -eq 0 ]
  [ "$output" = $'first page\nsecond page' ]
}

@test "unacquired-jobs: a run where every job got a runner lists nothing" {
  run bash "$PICK" <<'JSON'
{"jobs":[{"name":"bats (macos-latest 2/6)","conclusion":"failure","runner_name":"GitHub Actions 2","steps":[{"name":"Run"}]}]}
JSON
  [ "$status" -eq 0 ]
  [ -z "$output" ]
}

@test "daily-rerun workflow: only after a non-green scheduled tests run, re-runs on the first attempt only" {
  grep -q 'workflows: \[tests\]' "$WORKFLOW"
  grep -q "github.event.workflow_run.event == 'schedule'" "$WORKFLOW"
  grep -q "github.event.workflow_run.conclusion != 'success'" "$WORKFLOW"
  grep -q 'if \[ "\$ATTEMPT" = "1" \]; then' "$WORKFLOW"
  grep -q 'gh run rerun "\$RUN_ID" -R "\$REPO" --failed' "$WORKFLOW"
  grep -q 'bash .github/scripts/unacquired-jobs.sh' "$WORKFLOW"
}
