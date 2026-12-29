#!/usr/bin/env bats
# Gate check only (not for merge): fails on macOS, passes elsewhere.
@test "gate check: red on macOS only" {
  [ "$(uname)" != Darwin ]
}
