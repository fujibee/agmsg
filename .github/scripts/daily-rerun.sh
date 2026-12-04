#!/usr/bin/env bash
# Decide what to do after a scheduled tests run that did not succeed
# (.github/workflows/daily-rerun.yml).
#
# Only a run that ended "failure" is considered. A run that ended "cancelled"
# was cancelled on purpose, for example by a newer push in the same
# concurrency group; re-running it would bring back a run that was meant to
# go away.
#
# - Attempt 1 with a job GitHub dropped for want of a runner: re-run the
#   failed and cancelled jobs once.
# - A later attempt that still has one: comment on the daily-failure issue
#   (or open it), naming the jobs.
# - Anything else: nothing; real failures are reported by the tests run's own
#   daily result job.
#
# Environment: REPO, RUN_ID, ATTEMPT, RUN_CONCLUSION, RUN_URL, RUN_SHA.
set -euo pipefail
: "${REPO:?}" "${RUN_ID:?}" "${ATTEMPT:?}" "${RUN_CONCLUSION:?}" "${RUN_URL:?}" "${RUN_SHA:?}"
here="$(cd "$(dirname "$0")" && pwd)"

if [ "$RUN_CONCLUSION" != "failure" ]; then
  echo "Run ended '$RUN_CONCLUSION', not 'failure'; nothing to re-run."
  exit 0
fi

jobs="$(gh api --paginate "repos/$REPO/actions/runs/$RUN_ID/attempts/$ATTEMPT/jobs?per_page=100")"
unacquired="$(printf '%s\n' "$jobs" | bash "$here/unacquired-jobs.sh")"
if [ -z "$unacquired" ]; then
  echo "Attempt $ATTEMPT: no job was dropped for want of a runner; nothing to re-run."
  exit 0
fi
echo "Attempt $ATTEMPT: jobs that never got a runner:"
printf '  %s\n' "$unacquired"

if [ "$ATTEMPT" = "1" ]; then
  gh run rerun "$RUN_ID" -R "$REPO" --failed
  echo "Re-ran the failed and cancelled jobs of $RUN_URL once."
  exit 0
fi

title="Daily full CI run failed"
body="$(printf 'The daily full run on main (commit %s) is still red after a re-run: %s\n\nThese jobs never got a runner (GitHub: "The job was not acquired by Runner"; no steps ran), so they say nothing about the code:\n\n%s\n\nRe-run the failed jobs when macOS runners are available.' \
  "$RUN_SHA" "$RUN_URL" "$(printf '%s\n' "$unacquired" | sed 's/^/- /')")"
num="$(gh issue list -R "$REPO" --state open --search "\"$title\" in:title" --json number,title \
  --jq "[.[] | select(.title == \"$title\")][0].number // empty")"
if [ -n "$num" ]; then
  gh issue comment "$num" -R "$REPO" --body "$body"
else
  gh issue create -R "$REPO" --title "$title" --body "$body"
fi
