// Read state as covered ranges in the sync engine (feature read-state-ranges): which exchange runs,
// what is sent, how the answer is applied, and what is said about deferred and clipped members.
import { isolateTerminalEnv } from "./fixture-env.mjs";
isolateTerminalEnv();

import assert from "node:assert/strict";
import test from "node:test";
import {
  readRangesBatches, readRangesUpdates, readStateCycle, validateReadRangesPage,
} from "../scripts/internal/remote-sync.mjs";

const config = {
  local_team: "demo",
  server_instance_id: "018f3f7e-0000-7000-8000-000000000000",
  remote_team_id: "018f3f7e-0000-7000-8000-000000000001",
  protocol_version: 1,
  local_security_history: [{
    local_security_revision: "0", effective_from_seq: "1",
    minimum_security_mode: "plaintext-allowed",
  }],
};
const binding = { protocol_version: 1, server_instance_id: config.server_instance_id,
  team_id: config.remote_team_id };
const A = "018f3f7e-0000-7000-8000-000000000010";
const B = "018f3f7e-0000-7000-8000-000000000020";
const members = [{ member_id: A, name: "alice" }, { member_id: B, name: "bob" }];

const capabilitiesWith = (features) => ({
  ...binding, min_available_seq: "0", current_seq: "9",
  next_sequence_boundary: "10", accepted_envelope_versions: [1],
  write_allowed_ciphers: ["none"], policy_revision: "0", effective_from_seq: "1",
  max_blob_bytes: "1048576", policy_history: [{ policy_revision: "0",
    effective_from_seq: "1", accepted_envelope_versions: [1], write_allowed_ciphers: ["none"] }],
  ...(features ? { features } : {}),
});

// A harness that records every driver operation and request. `pages` are the server's answers to
// the ranges route, in order.
function harness({ features = ["read-state-ranges"], driverCaps = ["stage1-sync", "stage2-read-state", "read-ranges"],
  prepared, pages = [], failOnRequest = null, fingerprints = null } = {}) {
  const log = { driver: [], requests: [], events: [], paused: [] };
  let pageIndex = 0;
  // the store fingerprint: a fixed value unless a test moves it
  const store = { fingerprint: fingerprints ?? ["gen", 1] };
  return {
    log, store,
    deps: {
      driverCall: async (operation, _config, input) => {
        log.driver.push([operation, input]);
        if (operation === "capabilities") return [{ type: "sync_driver_capabilities", capabilities: driverCaps }];
        if (operation === "read-ranges-fingerprint") return [{ type: "sync_read_ranges_fingerprint", fingerprint: store.fingerprint }];
        if (operation === "read-ranges-prepare") return prepared;
        if (operation === "read-ranges-apply") return [{ type: "sync_read_ranges_apply_result", member_count: 2,
          fingerprint: store.fingerprint }];
        if (operation === "read-prepare") return members.map((member) => ({
          type: "sync_read_frontier", member_id: member.member_id, server_seq: "0" }));
        if (operation === "read-apply") return [{ type: "sync_read_apply_result" }];
        throw new Error(`unexpected driver operation ${operation}`);
      },
      requestCall: async (_config, path, options) => {
        if (path === "/v1/capabilities") return capabilitiesWith(features);
        if (path === "/v1/members") return { ...binding, min_available_seq: "0", members_revision: "0",
          members: members.map((member) => ({ ...member, registrations: [] })) };
        log.requests.push([path, options ? JSON.parse(options.body) : null]);
        if (failOnRequest !== null && log.requests.length === failOnRequest) throw new Error("connection reset");
        if (path === "/v1/read-state/sync") return { ...binding, min_available_seq: "0", current_seq: "9",
          items: members.map((member) => ({ kind: "frontier", member_id: member.member_id, server_seq: "0" })),
          next_page_after: null, has_more: false };
        assert.equal(path, "/v1/read-state/ranges");
        return pages[pageIndex++];
      },
      eventCall: async (name, value) => { log.events.push([name, value]); },
      localAgentsCall: async () => ["alice", "bob"],
      localMemberIdsCall: async () => null,
      rosterSequencesCall: async () => [],
      rosterNoticeMemo: new Map(),
      readPausedMemo: new Map(),
      readRangesMemo: new Map(),
      recordReadPausedCall: async (_team, paused, memo) => {
        log.paused.push(paused);
        memo.set(config.local_team, { key: JSON.stringify(paused), paused });
      },
    },
  };
}

const page = (items, extra = {}) => ({ ...binding, min_available_seq: "0", current_seq: "9",
  items, deferred: [], next_page_after: null, has_more: false, ...extra });
const ranges = (memberId, list, clipped = null) => ({ type: "sync_read_ranges", member_id: memberId,
  ranges: list, clipped_above: clipped });

test("a server with read-state-ranges and a driver that can work ranges out use the ranges exchange", async () => {
  const h = harness({
    prepared: [ranges(A, [["0", "3"], ["5", "9"]]), ranges(B, [["0", "9"]])],
    pages: [page([{ member_id: A, lo: "0", hi: "3" }, { member_id: A, lo: "5", hi: "9" },
      { member_id: B, lo: "0", hi: "9" }])],
  });
  await readStateCycle(config, 100, h.deps);
  assert.deepEqual(h.log.driver.map(([operation]) => operation),
    ["capabilities", "read-ranges-fingerprint", "read-ranges-prepare", "read-ranges-apply"]);
  assert.equal(h.log.driver[2][1][0].type, "sync_read_context");
  assert.deepEqual(h.log.requests, [["/v1/read-state/ranges", {
    updates: [{ member_id: A, ranges: [["0", "3"], ["5", "9"]] }, { member_id: B, ranges: [["0", "9"]] }],
    page_after: null, page_limit: 100 }]]);
  assert.deepEqual(h.log.driver[3][1], [{ type: "sync_read_ranges_page", min_available_seq: "0",
    current_seq: "9", items: [{ member_id: A, lo: "0", hi: "3" }, { member_id: A, lo: "5", hi: "9" },
      { member_id: B, lo: "0", hi: "9" }] }]);
  assert.deepEqual(h.log.paused, [[]]);
});

test("without the server feature, or without the driver capability, the frontier exchange runs as before", async () => {
  for (const options of [{ features: [] }, { features: null },
    { driverCaps: ["stage1-sync", "stage2-read-state"] }]) {
    const h = harness(options);
    await readStateCycle(config, 100, h.deps);
    assert.deepEqual(h.log.driver.map(([operation]) => operation), ["capabilities", "read-prepare", "read-apply"]);
    assert.deepEqual(h.log.requests.map(([path]) => path), ["/v1/read-state/sync"]);
  }
});

test("the answer is read page by page, each page applied as it comes; a cycle cut off between pages keeps what was applied", async () => {
  const first = page([{ member_id: A, lo: "0", hi: "3" }],
    { has_more: true, next_page_after: { member_id: A, lo: "0" } });
  const second = page([{ member_id: B, lo: "0", hi: "9" }]);
  const h = harness({ prepared: [ranges(A, [["0", "3"]]), ranges(B, [["0", "9"]])], pages: [first, second] });
  await readStateCycle(config, 1, h.deps);
  assert.deepEqual(h.log.requests[1][1], { updates: [], page_after: { member_id: A, lo: "0" }, page_limit: 1 });
  assert.equal(h.log.driver.filter(([operation]) => operation === "read-ranges-apply").length, 2);
  // the second page never arrives: the first stays applied, the cycle fails, nothing else is written
  const cut = harness({ prepared: [ranges(A, [["0", "3"]]), ranges(B, [["0", "9"]])], pages: [first], failOnRequest: 2 });
  await assert.rejects(readStateCycle(config, 1, cut.deps), /connection reset/u);
  assert.deepEqual(cut.log.driver.filter(([operation]) => operation === "read-ranges-apply").map(([, input]) => input[0].items),
    [[{ member_id: A, lo: "0", hi: "3" }]]);
  assert.deepEqual(cut.log.paused, []);
});

test("a deferred member and a clipped member are said in status and logged once per change", async () => {
  const deferredPage = () => page([{ member_id: A, lo: "0", hi: "3" }, { member_id: B, lo: "0", hi: "1" }],
    { deferred: [{ member_id: A, reason: "read-state-limit-exceeded", ranges: 4120, limit: 4096 }] });
  const prepared = [ranges(A, [["0", "3"]]), ranges(B, [["0", "1"], ["3", "3"]], "3")];
  const h = harness({ prepared, pages: [deferredPage(), deferredPage()] });
  await readStateCycle(config, 100, h.deps);
  assert.deepEqual(h.log.paused.at(-1), [
    { member_id: A, agent: "alice", reason: "deferred", limit: 4096 },
    { member_id: B, agent: "bob", reason: "clipped", above: "3" },
  ]);
  assert.deepEqual(h.log.events.filter(([name]) => /deferred|clipped/u.test(name)).map(([name]) => name),
    ["read-state.deferred", "read-state.clipped"]);
  // the same state next cycle: no new log lines
  await readStateCycle(config, 100, h.deps);
  assert.equal(h.log.events.filter(([name]) => /deferred|clipped/u.test(name)).length, 2);
});

test("a member whose name does not match is not sent; every other member is sent whole", async () => {
  const h = harness({
    prepared: [ranges(A, [["0", "9"]]), { type: "sync_read_blocked", member_id: B, reason: "member-name-mismatch" }],
    pages: [page([{ member_id: A, lo: "0", hi: "9" }])],
  });
  await readStateCycle(config, 100, h.deps);
  assert.deepEqual(h.log.requests[0][1].updates, [{ member_id: A, ranges: [["0", "9"]] }]);
});

test("driver records are checked: unknown, repeated or missing members and ranges out of order are refused", () => {
  assert.throws(() => readRangesUpdates(members, [ranges(A, [["0", "1"]])]), /omitted/u);
  assert.throws(() => readRangesUpdates(members, [ranges(A, [["0", "1"]]), ranges(A, [["0", "1"]])]), /twice/u);
  assert.throws(() => readRangesUpdates(members, [ranges("018f3f7e-0000-7000-8000-000000000099", [["0", "1"]])]), /unknown/u);
  for (const bad of [[["1", "2"]], [["0", "2"], ["3", "4"]], [["0", "2"], ["1", "4"]], [["0", "5"], ["7", "6"]], [["0", "01"]]]) {
    assert.throws(() => readRangesUpdates(members, [ranges(A, bad), ranges(B, [["0", "0"]])]), /out of order|sequence|invalid/u);
  }
  assert.deepEqual(readRangesUpdates(members, [ranges(A, [["0", "2"], ["4", "4"]], "4"), ranges(B, [["0", "0"]])]).clipped,
    [{ member_id: A, above: "4" }]);
});

test("members are filled into requests by bytes, never split, at most 1,000 to a request", () => {
  const big = Array.from({ length: 4097 }, (_, index) => [String(index * 10), String(index * 10 + 1)]);
  const updates = Array.from({ length: 5 }, (_, index) => ({
    member_id: `018f3f7e-0000-7000-8000-00000000000${index}`, ranges: big }));
  const size = Buffer.byteLength(JSON.stringify(updates[0])) + 1;
  const batches = readRangesBatches(updates, size * 2);
  assert.deepEqual(batches.map((batch) => batch.length), [2, 2, 1]);
  // one member larger than the budget still goes, alone
  assert.deepEqual(readRangesBatches(updates.slice(0, 2), 10).map((batch) => batch.length), [1, 1]);
  const many = Array.from({ length: 2500 }, (_, index) => ({
    member_id: `018f3f7e-0000-7000-8000-${String(index).padStart(12, "0")}`, ranges: [["0", "0"]] }));
  assert.deepEqual(readRangesBatches(many).map((batch) => batch.length), [1000, 1000, 500]);
  assert.deepEqual(readRangesBatches([]), [[]]);
});

test("answer pages are checked: order, the next key, bounds and shape", () => {
  const ok = page([{ member_id: A, lo: "0", hi: "3" }, { member_id: A, lo: "5", hi: "9" }],
    { has_more: true, next_page_after: { member_id: A, lo: "5" } });
  assert.equal(validateReadRangesPage(config, ok, 2), ok);
  const bad = [
    page([{ member_id: A, lo: "5", hi: "9" }, { member_id: A, lo: "0", hi: "3" }]),
    page([{ member_id: B, lo: "0", hi: "3" }, { member_id: A, lo: "0", hi: "3" }]),
    page([{ member_id: A, lo: "0", hi: "10" }]),
    page([{ member_id: A, lo: "4", hi: "3" }]),
    page([{ member_id: A, lo: "0", hi: "3", extra: 1 }]),
    page([{ member_id: A, lo: "0", hi: "3" }], { has_more: true, next_page_after: { member_id: A, lo: "1" } }),
    page([{ member_id: A, lo: "0", hi: "3" }], { next_page_after: { member_id: A, lo: "0" } }),
    page([], { has_more: true, next_page_after: null }),
    page([{ member_id: A, lo: "0", hi: "3" }], { deferred: null }),
    { ...page([]), team_id: "018f3f7e-0000-7000-8000-0000000000ff" },
  ];
  for (const value of bad) assert.throws(() => validateReadRangesPage(config, value, 5));
  // a page after a key must continue past it
  assert.throws(() => validateReadRangesPage(config, page([{ member_id: A, lo: "5", hi: "9" }]), 5,
    { member_id: A, lo: "5" }), /order/u);
});

test("an idle cycle skips the compute and the apply but still asks the server; any change brings them back", async () => {
  const answer = () => page([{ member_id: A, lo: "0", hi: "9" }, { member_id: B, lo: "0", hi: "9" }]);
  const h = harness({ prepared: [ranges(A, [["0", "9"]]), ranges(B, [["0", "9"]])],
    pages: [answer(), answer(), answer(), page([{ member_id: A, lo: "0", hi: "9" }, { member_id: B, lo: "0", hi: "8" }]), answer(), answer()] });
  const ops = () => h.log.driver.splice(0).map(([operation]) => operation).filter((op) => op !== "capabilities");
  await readStateCycle(config, 100, h.deps);
  assert.deepEqual(ops(), ["read-ranges-fingerprint", "read-ranges-prepare", "read-ranges-apply"]);
  // nothing moved: one fingerprint, the request, no compute, no apply
  await readStateCycle(config, 100, h.deps);
  assert.deepEqual(ops(), ["read-ranges-fingerprint"]);
  assert.equal(h.log.requests.length, 2);
  // the store moved: compute and apply again
  h.store.fingerprint = ["gen", 2];
  await readStateCycle(config, 100, h.deps);
  assert.deepEqual(ops(), ["read-ranges-fingerprint", "read-ranges-prepare", "read-ranges-apply"]);
  // the server's answer changed (another machine's reads): apply, no compute
  await readStateCycle(config, 100, h.deps);
  assert.deepEqual(ops(), ["read-ranges-fingerprint", "read-ranges-apply"]);
  // an apply that failed leaves nothing to skip on: the next cycle applies
  const failing = h.deps.driverCall;
  h.deps.driverCall = async (operation, ...rest) => {
    if (operation === "read-ranges-apply") throw new Error("store busy");
    return failing(operation, ...rest);
  };
  await assert.rejects(readStateCycle(config, 100, h.deps), /store busy/u);
  h.deps.driverCall = failing;
  h.log.driver.length = 0;
  await readStateCycle(config, 100, h.deps);
  assert.deepEqual(ops(), ["read-ranges-fingerprint", "read-ranges-apply"]);
});

// <items> split into pages of <size>, each with its next key
const pagesOf = (items, size) => {
  const out = [];
  for (let start = 0; start < items.length; start += size) {
    const chunk = items.slice(start, start + size);
    const more = start + size < items.length;
    const last = chunk.at(-1);
    out.push(page(chunk, more ? { has_more: true, next_page_after: { member_id: last.member_id, lo: last.lo } } : {}));
  }
  return out;
};
const member = (n) => `018f3f7e-0000-7000-8000-${String(n).padStart(12, "0")}`;
const full = (memberId, count) => Array.from({ length: count }, (_, i) => ({ member_id: memberId, lo: String(i * 2), hi: String(i * 2) }));

test("a stream longer than one cycle's budget carries on from the next key in the next cycle, so a later local member is reached", async () => {
  // four members unknown here, each at the limit, sort ahead of both local members; one item a page:
  // 16,390 pages against a budget of 12,295 a cycle (two local members)
  const items = [...[1, 2, 3, 4].flatMap((n) => full(member(n), 4097)),
    { member_id: A, lo: "0", hi: "3" }, { member_id: B, lo: "0", hi: "9" }];
  const stream = () => pagesOf(items, 1).map((p) => ({ ...p, current_seq: "9000" }));
  const served = stream();
  const h = harness({ prepared: [ranges(A, [["0", "3"]]), ranges(B, [["0", "9"]])], pages: served });
  const appliedItems = () => h.log.driver.filter(([operation]) => operation === "read-ranges-apply")
    .flatMap(([, input]) => input[0].items);
  await readStateCycle(config, 1, h.deps);
  const continued = h.log.events.filter(([name]) => name === "read-state.continued");
  assert.equal(continued.length, 1);
  assert.equal(continued[0][1].pages, 12295);
  assert.deepEqual(appliedItems(), []);
  const requestsBefore = h.log.requests.length;
  await readStateCycle(config, 1, h.deps);
  // the next cycle starts where the last one stopped, not from the beginning
  assert.deepEqual(h.log.requests[requestsBefore][1].page_after, continued[0][1].next_page_after);
  assert.deepEqual(appliedItems(), [{ member_id: A, lo: "0", hi: "3" }, { member_id: B, lo: "0", hi: "9" }]);
  assert.equal(h.log.events.filter(([name]) => name === "read-state.continued").length, 1);
  // the resumed pass reached the end, so the cycle after it starts from the beginning again
  served.push(...stream());
  const requestsThird = h.log.requests.length;
  await readStateCycle(config, 1, h.deps);
  assert.equal(h.log.requests[requestsThird][1].page_after, null);
});

test("members the server keeps but no longer lists, and a member over the limit after a rollback, are read through, not refused", async () => {
  const items = [...Array.from({ length: 1001 }, (_, i) => ({ member_id: member(i + 100), lo: "0", hi: "0" })),
    ...full(member(5000), 4098), { member_id: A, lo: "0", hi: "3" }, { member_id: B, lo: "0", hi: "9" }]
    .sort((left, right) => (left.member_id < right.member_id ? -1 : left.member_id > right.member_id ? 1 : 0));
  const h = harness({ prepared: [ranges(A, [["0", "3"]]), ranges(B, [["0", "9"]])],
    pages: pagesOf(items, 1000).map((p) => ({ ...p, current_seq: "9000" })) });
  await readStateCycle(config, 1000, h.deps);
  assert.deepEqual(h.log.driver.filter(([operation]) => operation === "read-ranges-apply").flatMap(([, input]) => input[0].items),
    [{ member_id: A, lo: "0", hi: "3" }, { member_id: B, lo: "0", hi: "9" }]);
  assert.equal(h.log.events.filter(([name]) => name === "read-state.continued").length, 0);
});
