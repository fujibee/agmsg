#!/usr/bin/env bats
#
# The daily full run is re-run once when GitHub dropped a job for want of a
# runner (.github/workflows/daily-rerun.yml, .github/scripts/daily-rerun.sh,
# .github/scripts/unacquired-jobs.sh). A job that ran and failed, or ran into
# its time limit, is a real result. A job cancelled because a newer run in the
# same concurrency group replaced it was cancelled on purpose. Neither may
# bring the run back. `gh` is a stub that serves fixtures and logs writes.

setup() {
  load 'test_helper'
  REPO_ROOT="$(cd "$BATS_TEST_DIRNAME/.." && pwd)"
  DECIDE="$REPO_ROOT/.github/scripts/daily-rerun.sh"
  PICK="$REPO_ROOT/.github/scripts/unacquired-jobs.sh"
  WORKFLOW="$REPO_ROOT/.github/workflows/daily-rerun.yml"
  FIX="$BATS_TEST_TMPDIR/fix"
  mkdir -p "$FIX/ann" "$BATS_TEST_TMPDIR/bin"
  export FIX GH_LOG="$FIX/gh.log"
  : > "$GH_LOG"
  cat > "$BATS_TEST_TMPDIR/bin/gh" <<'STUB'
#!/usr/bin/env bash
case "$1 $2" in
  "api repos/"*"/check-runs/"*)
    id="${2#*/check-runs/}"; id="${id%%/*}"
    [ -e "$FIX/ann/$id.fail" ] && exit 1
    cat "$FIX/ann/$id" 2>/dev/null || true ;;
  "api --paginate") cat "$FIX/jobs.json" ;;
  "issue list") cat "$FIX/issue" 2>/dev/null || true ;;
  *) printf '%s\n' "$*" >> "$GH_LOG" ;;
esac
STUB
  chmod +x "$BATS_TEST_TMPDIR/bin/gh"
  export PATH="$BATS_TEST_TMPDIR/bin:$PATH"
  export REPO=o/r RUN_ID=77 ATTEMPT=1 RUN_CONCLUSION=failure RUN_URL=https://example.invalid/run/77 RUN_SHA=abc123
  NOT_ACQUIRED='The job was not acquired by Runner of type hosted even after multiple attempts'
}

jobs_fixture() {
  cat > "$FIX/jobs.json" <<'JSON'
{"jobs":[
 {"id":1,"name":"app typecheck","conclusion":"cancelled","runner_name":"","steps":[]},
 {"id":2,"name":"bats (macos-latest 4/6)","conclusion":"cancelled","runner_name":"GitHub Actions 1","steps":[{"name":"Set up job"}]},
 {"id":3,"name":"bats (macos-latest 2/6)","conclusion":"failure","runner_name":"GitHub Actions 2","steps":[{"name":"Set up job"}]},
 {"id":4,"name":"storage contract","conclusion":"success","runner_name":"GitHub Actions 3","steps":[{"name":"Set up job"}]},
 {"id":5,"name":"daily full run result","conclusion":"skipped","runner_name":"","steps":[]}
]}
JSON
}

@test "attempt 1 with a job GitHub dropped for want of a runner: re-runs the failed jobs once" {
  jobs_fixture
  printf '%s\n' "$NOT_ACQUIRED" > "$FIX/ann/1"
  run bash "$DECIDE"
  [ "$status" -eq 0 ]
  [ "$(cat "$GH_LOG")" = "run rerun 77 -R o/r --failed" ]
}

@test "a queued job cancelled without the runner annotation (superseded) is not re-run" {
  jobs_fixture
  printf '%s\n' 'The operation was canceled.' > "$FIX/ann/1"
  run bash "$DECIDE"
  [ "$status" -eq 0 ]
  [ ! -s "$GH_LOG" ]
}

@test "a run that ended cancelled is left alone, without reading its jobs" {
  rm -f "$FIX/jobs.json"
  RUN_CONCLUSION=cancelled run bash "$DECIDE"
  [ "$status" -eq 0 ]
  [ ! -s "$GH_LOG" ]
  [[ "$output" == *"not 'failure'"* ]]
}

@test "jobs that ran and failed or timed out are real results: nothing is re-run" {
  jobs_fixture
  # Job 1 got no annotation file: only jobs 2 and 3 failed, and both ran.
  sed -i.bak 's/"id":1,"name":"app typecheck","conclusion":"cancelled"/"id":1,"name":"app typecheck","conclusion":"success"/' "$FIX/jobs.json"
  run bash "$DECIDE"
  [ "$status" -eq 0 ]
  [ ! -s "$GH_LOG" ]
}

@test "a later attempt still dropped: comments on the open daily-failure issue naming the job" {
  jobs_fixture
  printf '%s\n' "$NOT_ACQUIRED" > "$FIX/ann/1"
  echo 2093 > "$FIX/issue"
  ATTEMPT=2 run bash "$DECIDE"
  [ "$status" -eq 0 ]
  grep -q '^issue comment 2093 -R o/r --body ' "$GH_LOG"
  grep -q '^- app typecheck$' "$GH_LOG"
  ! grep -q 'run rerun' "$GH_LOG"
}

@test "annotations that cannot be read fail the job instead of passing silently" {
  jobs_fixture
  touch "$FIX/ann/1.fail"
  run bash "$DECIDE"
  [ "$status" -ne 0 ]
  printf '%s\n' "$output" | grep -q 'could not read the annotations of job 1'
  [ ! -s "$GH_LOG" ]
}

@test "unacquired-jobs: reads every page of a paginated response" {
  printf '%s\n' "$NOT_ACQUIRED" > "$FIX/ann/10"
  printf '%s\n' "$NOT_ACQUIRED" > "$FIX/ann/11"
  run bash "$PICK" <<'JSON'
{"jobs":[{"id":10,"name":"first page","conclusion":"failure","runner_name":"","steps":[]}]}
{"jobs":[{"id":11,"name":"second page","conclusion":"cancelled","runner_name":null,"steps":[]}]}
JSON
  [ "$status" -eq 0 ]
  [ "$output" = $'first page\nsecond page' ]
}

@test "daily-rerun workflow: runs only after a failed scheduled tests run, with read access for checkout" {
  grep -q 'workflows: \[tests\]' "$WORKFLOW"
  grep -q "github.event.workflow_run.event == 'schedule' && github.event.workflow_run.conclusion == 'failure'" "$WORKFLOW"
  grep -q '^      contents: read$' "$WORKFLOW"
  grep -q 'run: bash .github/scripts/daily-rerun.sh' "$WORKFLOW"
}
