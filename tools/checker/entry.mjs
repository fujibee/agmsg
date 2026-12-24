// What the keys-only checker carries, and nothing else. It re-exports the
// installed code's own functions so the bundle and the installed copy cannot
// drift apart; tests/checker_bundle.test.mjs holds them to the same fixtures.
//
// The key-file reader and the request are added once the key file exists
// (scripts/internal/key-file.mjs); until then this opens candidates only.
export { openEnvelope, CipherStateError } from "../../scripts/internal/sync-cipher.mjs";
export { isForMember } from "../../scripts/internal/message-address.mjs";
export { parseStrictJson } from "../../scripts/internal/strict-jsonl.mjs";
export const CHECKER_VERSION = 1;
