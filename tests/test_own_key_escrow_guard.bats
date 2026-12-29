#!/usr/bin/env bats

@test "own team keys never leave through escrow publication" {
  run node --test "$BATS_TEST_DIRNAME/own_key_escrow_guard.test.mjs" "$BATS_TEST_DIRNAME/epoch_wire.test.mjs" "$BATS_TEST_DIRNAME/account_key_body.test.mjs"
  [ "$status" -eq 0 ]
}
