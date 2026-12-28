#!/usr/bin/env bash
# Print, one per line, the names of jobs GitHub dropped because no hosted
# runner picked them up.
#
# Reads a GitHub "list jobs for a workflow run attempt" response (or several
# concatenated pages of it) on stdin. A candidate is a job that ended failed or
# cancelled with no runner and no steps. That shape alone is not enough: a
# queued job that a newer run cancelled through the workflow's concurrency
# group looks the same. So each candidate is listed only when its check run
# carries GitHub's own annotation for the drop, "The job was not acquired by
# Runner ...". One API call per candidate; there are usually none or one.
#
# Environment: REPO (owner/name). Uses `gh` from PATH.
set -euo pipefail
: "${REPO:?REPO must be set}"
candidates="$(jq -r '.jobs[]
  | select((.conclusion == "failure" or .conclusion == "cancelled")
      and (.runner_name // "") == ""
      and ((.steps // []) | length) == 0)
  | "\(.id)\t\(.name)"')"
[ -n "$candidates" ] || exit 0
while IFS="$(printf '\t')" read -r id name; do
  if ! messages="$(gh api "repos/$REPO/check-runs/$id/annotations" --jq '.[].message')"; then
    echo "unacquired-jobs: could not read the annotations of job $id ($name)" >&2
    exit 1
  fi
  if printf '%s\n' "$messages" | grep -q 'was not acquired by Runner'; then
    printf '%s\n' "$name"
  fi
done <<EOF
$candidates
EOF
