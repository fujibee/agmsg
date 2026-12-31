#!/usr/bin/env bash
# Exercise the real escrow-sync branches without an approval or network request.
set -euo pipefail
. "$KEY_REMOTE_SOURCE"
_remote_has_device() { [ "$KEY_GUIDANCE_CASE" != missing-device ]; }
_remote_validate_endpoint() { return 0; }
_remote_escrow_local_state() { _REMOTE_ESCROW_LOCAL_EPOCH=1; }
_remote_escrow_query_epoch() {
  case "$KEY_GUIDANCE_CASE" in
    other-error) return 1 ;;
    approval) _REMOTE_ESCROW_NOT_FOUND=1; return 1 ;;
    bundle) _REMOTE_ESCROW_EPOCH=2 ;;
    *) _REMOTE_ESCROW_EPOCH=0 ;;
  esac
}
_remote_escrow_install_bundle() { _REMOTE_ESCROW_NOT_FOUND=1; return 1; }
rc=0
_remote_cmd_escrow_sync "$1" --fetch || rc=$?
printf '%s\n' "$rc" > "$T/key-step-exit"
exit "$rc"
