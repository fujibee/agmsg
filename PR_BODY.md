## Summary

A full account (413 `over_capacity`) is now a refusal the sync engine records,
not a round failure: queued messages stay queued, the round still counts as a
success (pull and read-state ran), and `send`/`inbox`/`status` all show the
server's own sentence once, from a single shared record. `once` (the real
round trip a fetch-mode team uses for every send/inbox) and the continuous
engine's `runLoop` write and clear that record through one shared function
(`finishRound`), so the two paths can never disagree about who is full.

## What's in this branch

- The refusal record is shown only while it still names the CURRENT team
  binding: `team_id`/`remote_team_id`/`server_instance_id` match, the team is
  currently connected (`disconnected_at` null), and a sha256 digest of the
  current endpoint matches the record's own digest -- never the endpoint
  text itself, which can carry a `/t/<token>` path. A rebind, a disconnect,
  or a move to a different server at the same ids all correctly hide the
  previous refusal; a stray record on a team that was never connected never
  shows either.
- A record is also only shown within a 5-minute freshness window of its own
  timestamp (comfortably longer than `MAX_BACKOFF_MS`, the worst ordinary
  gap between rounds), with age required to be non-negative -- a
  clock-skewed future timestamp is not read as forever fresh.
- The server's sentence is sanitized and truncated through the engine's own
  `refusalDetail`/`truncateAtWord` (a new `sanitize-message` CLI subcommand),
  not a second, looser bash copy -- so `connect`'s display of a refusal uses
  the exact same rule the record itself is built with.
- **Found and fixed a separate, pre-existing bug while wiring the identity
  check**: `finishRound` and the other refusal/rate-limit/key-wait call
  sites read `config.endpoint`, but the real config object `loadConfig()`
  builds only ever carries `server_url` -- so `endpoint_host` was `null` for
  every refusal a real engine or fetch round ever wrote, in every release
  that has this code (rc.12, rc.13). Effect on `remote.sh status`: an
  `over_capacity` refusal was never shown at all (the host-match gate that
  guards that branch always failed), and every other refusal kind (402,
  429, ...) printed its status/code correctly but always without the
  "that server is `<host>` -- what the answer means is theirs to say" line.
  Fixed to `config.server_url` at all five call sites.
- `storage-full-notice.sh` is sourced lazily, only after a caller's own bare
  `[ -f <record> ]` finds a refusal file present -- the ordinary (account not full) case sources nothing and costs zero processes and zero subshells.
  Measured by an xtrace process count (`sqlite3`/`date`/`uname`/`node`/
  `python3`/`shasum`) over one ordinary `send.sh` and one ordinary
  `inbox.sh` call: **10 external processes either way**, this branch's base
  (`892ae4db`) vs. this head, unchanged. With a record present: one
  `sqlite3` call (detail and the cloud-wording check share one validated
  read, not two), one sha256 digest of the current endpoint, and a
  `uname`/`date` call each for the freshness check -- none of this runs
  when the account is not full.

## Tests

- `tests/test_remote.bats`: 265/265, including a real end-to-end test
  against the mock server (no stubbed round trip, no hand-written record)
  proving `once` records and clears a real 413 the same way `runLoop` does.
- `tests/remote_sync_engine.test.mjs`: 229/229.
- `tests/test_storage_full_notice.bats` + `tests/test_remote_refusal.bats`:
  43/43, including the disconnected-team, different-origin-same-ids, and
  future-timestamp regressions above.
- `.github/scripts/check-enforced-assertions.sh`: 605, at baseline.

## Not in this branch

A `sqlite3 :memory:` CLI quirk noted during review -- a raw control byte
(e.g. ESC 0x1B) read through the existing JSON-field extraction comes back
as literal `^X` caret-notation text, before any sanitizer sees it -- is
pre-existing on both the old and new code and does not need fixing here.
