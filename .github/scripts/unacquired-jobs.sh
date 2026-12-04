#!/usr/bin/env bash
# Print, one per line, the names of jobs that never got a runner.
#
# Reads a GitHub "list jobs for a workflow run attempt" response (or several
# concatenated pages of it) on stdin. A job never ran when it ended failed or
# cancelled with no runner assigned and no steps: GitHub drops such a job with
# "The job was not acquired by Runner of type hosted even after multiple
# attempts" when no hosted runner picks it up. A job that got a runner and then
# failed or hit its time limit has a runner name and steps, so it is not listed.
set -euo pipefail
jq -r '.jobs[]
  | select((.conclusion == "failure" or .conclusion == "cancelled")
      and (.runner_name // "") == ""
      and ((.steps // []) | length) == 0)
  | .name'
