# Stage-2 read-state synchronization specification

**Status:** dogfood specification
**Last updated:** 2026-07-25

The irreversible read-state semantics behind this contract are recorded in
[ADR 0006: Composite read-state frontier](../../adr/ref/0006-composite-read-state-frontier.md).

## Context

Stage 1 deliberately separates remote transport progress, decrypt/import state,
and user or agent read state. The first two layers synchronize, but read state
is still machine-local. A message read on one device can therefore be delivered
again on another device.

The older Phase-3 storage-cursor branch used one scalar local-log position per
`(team, agent)`. That scalar cannot represent read state in a local-first remote
store. For example, an unread, unacknowledged local message may be at local
position 5 while a remote message at server sequence 10 is imported at local
position 6. Translating a remote read frontier of 10 into local position 6 would
hide the unread local message. Refusing to translate it would redeliver the
remote message.

## Decision

### Store-owned composite frontier

Each storage driver composes two independently scoped layers:

- the local layer, keyed by `(driver_generation, local_team_identity,
  local_agent_identity)`, contains `local_position`, the contiguous covered
  prefix of that store's message order, plus exact local reads keyed by stable
  local message ID; and
- the remote overlay, keyed by `(server_instance_id, remote_team_id,
  protocol_version, member_id)`, contains `remote_server_seq`, the contiguous
  covered prefix of that immutable remote stream, plus exact remote reads keyed
  by wire ID.

A projected message is read for an agent when at least one of these facts covers
that message itself:

1. its local position is at or below `local_position`;
2. it has a durable mapping whose `server_seq` is at or below
   `remote_server_seq`; or
3. its stable local ID or wire ID is in the corresponding exact-read set.

The driver MUST NOT infer remote coverage for a local message without a durable
wire/sequence mapping. Local read progress survives remote binding replacement
because it is not binding-scoped. A previous binding's remote overlay may remain
durable for audit/recovery, but it is neither copied into nor consulted by a new
binding. Coverage composes the one local layer with only the currently active
binding/member overlay selected by authenticated sync configuration.

The local team name and mutable member name are not remote identities. A roster
name is associated durably with its immutable `member_id`; rename preserves the
association, and retired names cannot be rebound as required by HTTP v1.

The v1 bundled local drivers do not yet assign separate UUIDs to local teams or
agents, so `local_team_identity` and `local_agent_identity` are their normalized
names within the persistent driver generation. A successful local rename MUST
atomically migrate the message projection, exact local reads, local frontier,
and active member association to the new name in the same storage transaction.
It MUST NOT create a fresh read layer or reuse a retired name. A future stable
local UUID may replace this rename discipline without changing the remote key.

The transport cursor, quarantine/decrypt state, composite read state, and the
existing display/read receipt layer remain distinct. Receiving remote read
state never imports, decrypts, displays, or marks a blocking quarantine entry as
read. If reprocessing later imports that message and its sequence or wire ID is
already covered, the local projection starts read.

### Contiguous-prefix and exact-read rules

Neither frontier may jump over an uncovered message on its own axis. Reading a
later message creates an exact fact while the frontier remains immediately
before the first hole. Once the hole becomes covered, the driver compacts the
now-contiguous prefix and may discard absorbed synchronization exceptions.

For example, if local position 5 is unread and position 6 is read, position 6 is
an exact read and `local_position` remains 4. Reading position 5 permits a
single transaction to advance the local frontier to 6 and compact the absorbed
exact fact. The same prefix-plus-exceptions rule applies to `server_seq`.

The merge algebra is deliberately monotonic:

- remote frontiers merge with `max`;
- exact wire reads merge with set union; and
- local frontiers advance only inside their originating store through local
  contiguous compaction and are never merged between machines.

Read undo is not part of Stage 2. A future non-monotonic unread feature would
need an explicit generation or epoch rather than weakening these rules.

### Local consume contract

The required storage ABI adds:

```text
storage_read_cursor_get <team> <agent>
storage_read_cursor_consume <team> <agent> <delivery-cursor> [<id> ...]
```

`storage_read_cursor_get` returns the opaque local-position component.
`storage_read_cursor_consume` records the exact displayed IDs and advances the
local component only through a contiguous, successfully scanned delivery
prefix. Drivers MUST max-merge it and MUST NOT move it backwards.

Inbox, turn-hook, and monitor delivery use the same stored cursor. A successful
scan advances it even if the scanned span contains no message for the agent.
The monitor's former per-session watermark is no longer read authority.

An upgrade from the pre-cursor model treats the existing backlog as consumed to
avoid a full-history monitor storm. A fresh local layer begins at zero; its
remote overlay follows the authenticated retention-floor rule below. Messages
that arrive after migration remain unread.

### Retention floor

The authenticated `min_available_seq` is a safe lower bound for remote read
state because the inclusive retained prefix can never again be transported or
projected. For every member, the effective remote frontier is therefore
`max(stored_remote_server_seq, min_available_seq)`. A new read-state row or a
new device starts at the authenticated floor, not at zero when the floor is
nonzero. This is a server fact, never a client guess.

Prepare begins its contiguous proof at that effective frontier and requires
durable outcomes only for later sequences. Apply stores the response floor and
frontier atomically before using them for coverage. A stale response whose floor
or current sequence contradicts the authenticated binding snapshot is terminal.

Retention already locks the team sequencing row while it creates permanent
tombstones, deletes the covered message prefix, and advances
`min_available_seq`. In that same transaction it MUST max-merge every stored
member frontier to the new floor and remove exact rows whose live `team_seq` or
tombstone `original_seq` is now covered. Members without stored rows acquire the
floor logically on response/bootstrap. A migration regression MUST cover a new
device joining after a nonzero floor and continued compaction above that floor.

### Wire-ID promotion and atomicity

An exact read of a local-only message is initially keyed by its stable local
message ID. Publishing a Stage-1 reservation or reconciling a pull mapping MUST,
in the same storage transaction, promote or alias that read fact to the durable
wire ID. The promoted fact becomes eligible for upload only after the mapping
has a canonical acknowledged `server_seq`; a server MUST NOT be asked to store
an exact read for a wire ID it does not yet know.

Message import or mapping, exact-read promotion, frontier compaction, and any
covered projection change that they enable are one local transaction. Durable
covered rows and exact facts are written before either frontier advances. A
crash rolls the whole transition back, and replay is idempotent.

An exact remote fact may arrive before its message. The driver stores it by wire
ID without fabricating a local projection. Import later applies the fact only
after the envelope has passed policy/decrypt validation and has been durably
projected.

### Optional Stage-2 driver operations

A Stage-1 SQLite driver may advertise the additional
`stage2-read-state` capability and implement:

```text
storage_sync_prepare_read_state <local-team> <server-instance-id> <remote-team-id> <protocol-version>
storage_sync_apply_read_state <local-team> <server-instance-id> <remote-team-id> <protocol-version>
```

Both operations use UTF-8 JSONL on stdin/stdout. Prepare receives one validated
`sync_read_context` record containing the current immutable member IDs and
names, `min_available_seq`, and `current_seq` from one authenticated server
snapshot, plus `local_agents` from the local team registry as a separate
authority. Message sender/recipient strings are never roster evidence. It first
max-merges the remote overlay with the authenticated floor,
then emits zero or more `sync_read_frontier` and `sync_read_exact` records:

```jsonl
{"type":"sync_read_frontier","member_id":"018f...","server_seq":"42"}
{"type":"sync_read_exact","member_id":"018f...","wire_id":"550e8400-e29b-41d4-a716-446655440000"}
```

For each member, prepare computes the largest safe contiguous remote prefix. It
stops before any sequence whose envelope lacks a durable outcome, any blocking
quarantine entry whose recipient is unknown, or any imported message addressed
to that member that local read state does not cover. Imported messages for other
members are vacuously covered for this member. It emits exact wire reads above
the safe prefix only when their mappings and server sequences are durable.

Apply consumes one authenticated `sync_read_snapshot` record containing the
response `min_available_seq` and `current_seq`, followed by a page of server
`sync_read_frontier` and `sync_read_exact` records. In one transaction it
max-merges the floor and frontiers, set-unions exact facts, projects coverage
only onto already imported messages, compacts each local prefix, and removes
only exact facts whose own durable mapping proves
`server_seq <= remote_server_seq`. It MUST NOT garbage-collect by wire ID alone.
It never changes transport or decrypt/import progress.

### HTTP operation

`POST /v1/read-state/sync` uses the normal team credential and standard HTTP v1
binding/version rules. The strict request is:

```json
{
  "updates": [
    {
      "member_id": "018f3f7e-0000-7000-8000-000000000010",
      "server_seq": "42",
      "exact_wire_ids": ["550e8400-e29b-41d4-a716-446655440000"]
    }
  ],
  "page_after": null,
  "page_limit": 1000
}
```

`updates` contains at most 1,000 distinct active members, each exact list
contains distinct canonical UUIDv4 wire IDs, and the request contains at most
1,000 exact IDs in total. `server_seq` is a canonical signed-BIGINT decimal
string. `page_limit` is an integer from 1 through 1,000. `page_after` is either
null or the exact canonical item key returned by the previous response. A
frontier key is exactly `{"member_id":"...","kind":"frontier"}`; an exact key
is exactly `{"member_id":"...","kind":"exact","wire_id":"..."}`. The key is
a comparison boundary and need not still exist when the next page is read.
Unknown and duplicate fields are rejected under the common v1 JSON rules.

A member who joins after the team is registered is announced only by
`member_joined` inside the encrypted message stream, so the server's
`/v1/members` never lists it. When the server lists the
`unlisted-member-read-state` feature, the engine also syncs read state for
every local member with a member ID that the server does not list and that has
not left, and adds `"include_unlisted_members": true` to every request so the
server answers for those IDs too. Items for a member this machine has not
materialised yet are left for a later cycle. Against a server without the
feature the request and the member set are exactly as above, so such a
member's reads stay on its own machine until the server is updated.

HTTP v1 bounds a team roster to 1,000 active members and rejects larger
operator provisioning documents atomically. The Stage-2 context therefore fits
in one authenticated roster response; the read-state item stream is still
paginated because each member can contribute bounded exact exceptions.

In one transaction the server:

1. locks the team row used by message and policy sequencing;
2. validates that every member is active in the credential's team, every
   frontier is at most `current_seq`, and every exact wire ID resolves to a live
   message or permanent tombstone in that team;
3. max-merges frontiers and set-unions exact reads;
4. removes an exact row only when the resolved live message `team_seq` or
   tombstone `original_seq` is at or below that member's merged frontier;
5. max-merges every stored frontier to at least `min_available_seq` and removes
   every exact row proven covered by the resulting effective frontier;
6. verifies the remaining exact set is at most 4,096 rows per member and 65,536
   rows per team, failing the entire update atomically with `409
   read-state-limit-exceeded` otherwise; and
7. reads the response page from the same snapshot.

The response contains one bounded page from a single canonical item stream.
Every active member contributes one `frontier` item, and every unabsorbed exact
row contributes one `exact` item:

```json
{
  "protocol_version": 1,
  "server_instance_id": "018f3f7e-0000-7000-8000-000000000000",
  "team_id": "018f3f7e-0000-7000-8000-000000000001",
  "team_name": "example-team",
  "min_available_seq": "0",
  "current_seq": "52",
  "items": [
    {"kind":"frontier","member_id":"018f3f7e-0000-7000-8000-000000000010","server_seq":"42"},
    {"kind":"exact","member_id":"018f3f7e-0000-7000-8000-000000000010","wire_id":"550e8400-e29b-41d4-a716-446655440000"}
  ],
  "next_page_after": {"member_id":"018f3f7e-0000-7000-8000-000000000010","kind":"exact","wire_id":"550e8400-e29b-41d4-a716-446655440000"},
  "has_more": true
}
```

Items are sorted by `(member_id, kind_order, wire_id)`, where `frontier` sorts
before `exact` and its wire component is empty. A member with no stored row has
the effective frontier `min_available_seq`. `items.length` never exceeds
`page_limit`; frontier cardinality is therefore bounded by the same pagination
contract as exact state. `next_page_after` is null exactly when `has_more` is
false, otherwise it is the final emitted item key.

Pagination is keyset-based. Each request is an independent current snapshot:
concurrent monotonic additions that sort before an in-progress page cursor may
be observed on the next poll. An exact row removed by GC is necessarily covered
by a frontier item; if that item was on an earlier page, the client has already
applied it, and otherwise it appears in the current or next polling cycle.
Member deletion is learned from the separately authenticated roster and retires
that member's local remote overlay. Clients apply every page monotonically and
restart at `page_after: null` on the next polling cycle.

Member rename is a two-sided handshake because local storage and the remote
operator roster cannot change atomically. The driver retains both the locally
confirmed agent name and the latest authenticated roster name for each immutable
member ID. While they differ, that member is durably blocked from emitting
frontier or exact mutations; message and other-member synchronization continue.
Either remote-first or local-first rename therefore fails closed until both
names agree. A name mismatch never authorizes advancing a remote frontier.

An empty update list is the read-only synchronization form. Retrying an update
is idempotent. The engine sends local updates with the first page request and
uses empty updates for subsequent pages. It validates response binding,
canonical ordering, limits, and pagination before giving a page to the driver.

The server schema is keyed by immutable `(team_id, member_id)` and
`(team_id, member_id, wire_id)`. Removing a member cascades its read state.
Member rename preserves it. A team credential may synchronize any active member
in its own team; cross-team access is impossible. Consequently, compromise of a
team credential can destroy unread availability for every member by advancing
their read state, in addition to reading and writing the team message stream.
Stage 2 does not claim per-member credential isolation.

### Covered ranges (feature `read-state-ranges`)

A server that lists the `read-state-ranges` feature keeps each member's remote
read state as a set of covered ranges of `server_seq` instead of a frontier and
exact wire IDs. A sequence is covered for a member when the store that reports
it has a durable outcome for that sequence and the message is either not
addressed to the member or read by the member. The rule is the frontier's own
rule applied above a hole: the frontier is the range that starts at the
authenticated floor, and each later range is coverage above an unread message or
a sequence without a known outcome. Coverage is decided by the client from its
local delivery outcomes; the server never sees recipients and never judges it.

A range never covers a sequence whose outcome the reporting store does not
know: a blocking quarantine, an unknown recipient, a sequence the store never
received, or a message purged above the floor. Nothing is inferred from a
purge. Everything at or below `min_available_seq` is covered.

Within one binding, `server_seq` is assigned once by the server when it accepts
a message and never changes, so a sequence names a message as exactly as its
wire ID. A message whose sequence the store does not know yet is a hole until
its mapping lands; its local read stays local meanwhile.

`POST /v1/read-state/ranges` uses the same credential, binding, version and
read-mark guard rules as `/v1/read-state/sync`. The strict request is:

```json
{
  "updates": [
    {
      "member_id": "018f3f7e-0000-7000-8000-000000000010",
      "ranges": [["0", "41"], ["43", "57"]],
      "holder_counter": 7
    }
  ],
  "include_unlisted_members": true,
  "page_after": null,
  "page_limit": 1000
}
```

- `ranges` is a list of `[lo, hi]` pairs of canonical signed-BIGINT decimal
  strings with `0 <= lo <= hi <= current_seq`, sorted by `lo`, neither
  overlapping nor touching (`hi + 1 < next lo`). It is the member's coverage
  as the client knows it, lowest first: the range that contains the floor plus
  at most the lowest 4,096 ranges above it. Sending it again is idempotent. A
  client with more ranges keeps the rest, sends them once the lower holes close,
  and reports the clipped tail in its status even when the response is a 200.
- A member appears at most once per request and is sent whole, never split
  across requests. A request carries at most 1,000
  members and is filled by serialized bytes up to 1 MiB, within the 2 MiB body
  limit, so one member at the limit always fits.
- `holder_counter` and `include_unlisted_members` mean what they mean on
  `/v1/read-state/sync`. The read-mark guard is called once per request with the
  updated members and their counters, and a stale member's update is dropped
  whole, still answered with 200 and not counted toward any limit.
- `page_limit` is an integer from 1 through 1,000. `page_after` is null or
  exactly the `next_page_after` of the previous response, `{"member_id":"...",
  "lo":"..."}`; it is exclusive, and `lo` compares as a number.

In one transaction the server:

1. locks the team row used by message and policy sequencing;
2. validates the members (active, or unlisted when asked for) and that every
   range ends at or below `current_seq`;
3. for each updated member, unions the stored and incoming ranges, folds
   everything at or below `min_available_seq` into the range that starts at 0,
   and coalesces overlapping and touching ranges;
4. stores the result when it has at most 4,096 ranges above the one that
   contains the floor, or when it has no more ranges than the member has
   stored now; otherwise leaves that member's stored ranges exactly as they
   are and reports the member as deferred;
5. leaves every other member as it is; and
6. reads the response page from the same snapshot.

The response has the same binding fields as `/v1/read-state/sync`, then:

```json
{
  "min_available_seq": "0",
  "current_seq": "57",
  "items": [
    {"member_id":"018f3f7e-0000-7000-8000-000000000010","lo":"0","hi":"41"},
    {"member_id":"018f3f7e-0000-7000-8000-000000000010","lo":"43","hi":"57"}
  ],
  "deferred": [
    {"member_id":"018f3f7e-0000-7000-8000-000000000011","reason":"read-state-limit-exceeded","ranges":4120,"limit":4096}
  ],
  "next_page_after": null,
  "has_more": false
}
```

Items are the stored ranges of the team's active members, and of members
without a members row only when the request sets `include_unlisted_members`,
filtered before paging and sorted by `(member_id, numeric lo)`. A member with
no stored range is covered up to `min_available_seq` only. Items never exceed
`page_limit`; `next_page_after` is null exactly when `has_more` is false and
otherwise is the key of the last item returned. `deferred` lists only the
members of this request whose update was refused by the limit; an update the
read-mark guard dropped is not listed there. It is empty on pages requested
with an empty update list. A deferred
update is not an error: the client keeps every fact, reports the member in its
status, and sends its ranges again on the next cycle, where it passes once the
member reads the holes that split them. No block is stored and nothing has to
be cleared by hand.

The client applies every range as a union into its remote overlay. A covered
sequence makes the message read for that member when the message is addressed
to the member; a message imported later under a covered range is read on
import.

#### The same state for `/v1/read-state/sync` (v1 clients)

A server with the feature keeps answering `/v1/read-state/sync` from the same
ranges.

Writes:

- A v1 frontier becomes a range from 0. Each exact wire ID resolves, through a
  live message or a permanent tombstone's `original_seq`, to its sequence and
  becomes a single-sequence range. The union is checked as above.
- An update that does not fit fails atomically with `409
  read-state-limit-exceeded`, as today; a dropped fact is never acknowledged.
  `error.details` carries `member_id`, the member refused, and
  `max_exact_per_member`, which is the range limit, 4096.
- The client's count of its own exact reads only approximates the server's
  count of ranges: neighbouring exact reads join into one range, and other
  devices add ranges the client does not know about. A 1.10 client therefore
  may clear its block, send again and be refused again. It re-blocks the
  member with its new frontier and tries once more only after that frontier
  moves, so the refusal costs at most one request per frontier move, never a
  loop. The refusal can last as long as its cause does: a hole that stays open
  (an unread message, a quarantined or unknown sequence) or a range count still
  over the limit. Meanwhile that member's reads stay local on that client and
  no message is lost; the block clears once the hole is read or resolved, or
  by the client's existing unblock command.

Reads:

- Every active member, and every member without a members row when the
  request sets `include_unlisted_members`, gets exactly one frontier item, also
  with no stored range. Its `server_seq` is the end of the coverage contiguous
  with `min_available_seq`, and only that range: with floor 0, sequence 1
  unread and a range `[2,9]`, the frontier is 0. With no stored range it is
  `min_available_seq`.
- Exact items are wire IDs of live messages and tombstones inside the ranges
  above each member's frontier. Because a range also covers other members'
  messages, uncapped this would be one item per live message above the first
  hole, for every member, and a 1.10 client spends several process starts on
  each item it applies. So the exact items of one logical result, across all
  members and all pages, before `page_after` and `page_limit`, are capped at
  1,000 in total: the 1,000 with the highest sequences, ties broken by member
  ID. The result is then paged with the v1 keyset as before, so every frontier
  is reached however small `page_limit` is.
- Newest first because a 1.10 client keeps every exact ID it has stored until
  its frontier passes it, and never withdraws one that stops being sent. The
  older reads above a hole are the ones it already has from earlier cycles;
  the newest are the ones it lacks and the ones a person would notice. A read
  left out shows as unread on that client, never the reverse, and is not
  promised for a later cycle: an older read may stay unread there until the
  client updates or the reads before it are covered. No message is lost by it.
- Bound and cost are for a stable state, with no new reads arriving during
  the traversal: at most 1,000 exact items plus one frontier per member, which
  may take two pages at the largest `page_limit`. On a measured 30,000-message
  store with long-lived holes that is less than a changed cycle on the same
  client against a server without the feature (nine pages there); a client
  with sparse v1 state can cost less without the feature.
- The selection is made per request from the state at that moment. The client
  sends nothing that pins a snapshot, so reads that arrive between two pages
  can add exact items to the same traversal beyond the bound, or move an item
  out of the newest 1,000. Pages still never repeat or reorder a frontier, and
  each page stays within the keyset order.

#### Moving existing state, and rollback

The ranges live in `read_ranges(team_id, member_id, lo, hi)`. Creating it only
adds; `read_frontiers` and `read_exact` stay. On every start the server unions
`read_frontiers` and `read_exact` into `read_ranges`, idempotently, so an old
server image that ran on the same database in between, and wrote there, loses
nothing on the way back. Each member's ranges also take in the team's current
floor, which an older image's retention may have raised. In a rolling start an
older process can still write the old tables after the new one's union
commits; the new server runs the same union again 2 and 10 minutes after it
starts, and reads written later than that come in at the next start, so a
deploy that keeps an older process serving longer restarts the new one once
the older is gone. The union runs only while the old tables hold rows, so a
server that never had them takes no lock for it. Each run logs one line with
counts only (`read-ranges.union`: members rewritten, ranges written, and its
duration in milliseconds). That union keeps every fact even when a member ends
above the limit; such a member then accepts only updates that do not raise its
count. Read marks the new server stored only in `read_ranges` are not seen by an old
image rolled back onto the database, so they may show unread until the new
image returns, never the reverse.

### Limit failure and recovery

`read-state-limit-exceeded` is definitive and non-retryable without a state
change. The client retains every local frontier/exact fact, marks the identified
member's read synchronization as blocked, excludes that member from subsequent
mutation batches, and continues message push/pull plus read synchronization for
other members. It MAY continue read-only pagination so incoming remote facts are
not lost. It MUST NOT busy-retry the rejected update or discard exact facts.

The error details include the offending `member_id`, per-member and team counts,
and both limits. For a team-wide overflow the member is selected from the
current request's newly added exact facts, not merely from the largest existing
set, so iterative isolation converges. If the oldest hole is a normal imported unread message, operator
remediation is its ordinary authorized consume. If it is blocking quarantine,
the cause must be resolved and the envelope reprocessed so the frontier can
advance. The durable block is cleared only by the explicit operator command
`remote-sync.sh unblock-read --team NAME --member-id UUID`; the following
cycle either succeeds after remediation or durably blocks the member again. A
future explicit terminal/non-display disposition may provide another
monotonic remediation, but silently skipping poison or resetting read state is
forbidden.

### Explicitly out of scope

Stage 3 server-sent events and wake delivery are not launch requirements and are
not part of this specification. Stage 2 continues to use the existing polling loop. Stage
3 should treat SSE and mobile wake as one team-scoped notification layer: a
future iOS client may register an APNs device token, receive a Signal-style
silent push, then pull, decrypt, and produce a local notification. The server
still does not inspect recipients or message bodies.

## Consequences

- A read on one device converges monotonically on every device.
- Local-first messages are never hidden merely because a later remote sequence
  was read elsewhere.
- Out-of-order read state is bounded, paginated, and compacted only from proven
  wire-to-sequence mappings.
- The server stores member IDs, wire IDs, and numeric frontiers, but still
  cannot see sender, recipient, body, or client timestamps.
- Cursor synchronization cannot advance through an undecryptable envelope,
  because its recipient is unknown. Transport may continue independently.

## References

- [ADR 0003: storage-axis ABI](../../adr/0003-storage-axis-driver-abi-and-scope.md)
- [Stage-1 remote synchronization](stage-1-remote-sync.md)
- [ADR 0005: Remote synchronization contract](../../adr/ref/0005-remote-sync-contract.md)
- [HTTP API v1](../../../server/spec/v1.md)
