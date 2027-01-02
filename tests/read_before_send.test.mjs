import { isolateTerminalEnv } from "./fixture-env.mjs";
isolateTerminalEnv();
import assert from "node:assert/strict";
import test from "node:test";
import { mkdtemp, mkdir, readFile, writeFile } from "node:fs/promises";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { progressView, progressLine, readProgress } from "../scripts/internal/read-before-send.mjs";
import { cycle, recordReadBeforeSend, recordCycleSuccess } from "../scripts/internal/remote-sync.mjs";

const fixtureRoot = await mkdtemp(join(tmpdir(), "agmsg-reading-cycle-"));
process.env.AGMSG_SYNC_CONNECTION_DIR = fixtureRoot;

const binding = { cipher_profile: "age-v1", server_instance_id: "018f3f7e-0000-7000-8000-000000000000",
  remote_team_id: "018f3f7e-0000-7000-8000-000000000001" };
const now = Date.now();
const fact = { ...binding, pid: process.pid, at: new Date(now).toISOString(),
  entries_read: "12000", entries_total: "30000", messages_waiting: 1 };
const view = (change = {}, b = binding, pid = process.pid, at = now, living = () => true) =>
  progressView({ read_before_send: { ...fact, ...change } }, b, pid, at, living);

test("known total uses grouped entries and singular waiting message; JSON preserves all three counts", () => {
  const p = view();
  assert.deepEqual(p, { entries_read: "12000", entries_total: "30000", messages_waiting: 1 });
  assert.equal(progressLine(p), "reading earlier messages before sending: 12,000 of 30,000 read, 1 message waiting to be sent");
});
test("unknown total and plural waiting have the approved wording", () => {
  assert.equal(progressLine(view({ entries_total: null, messages_waiting: 2 })),
    "reading earlier messages before sending: 12,000 read so far, 2 messages waiting to be sent");
});
test("zero/unknown waiting, completed read and malformed counters show nothing", () => {
  for (const change of [{ messages_waiting: 0 }, { messages_waiting: null },
    { entries_read: "30000" }, { entries_read: "1e4" }, { entries_total: "-1" }]) assert.equal(view(change), null);
});
test("plain, disconnected, stopped, replaced, foreign-binding and stale engines show nothing", () => {
  assert.equal(view({}, { ...binding, cipher_profile: "none" }), null);
  assert.equal(view({}, { ...binding, disconnected_at: "today" }), null);
  assert.equal(view({}, binding, null), null);
  assert.equal(view({}, binding, process.pid + 1), null);
  assert.equal(view({}, binding, process.pid, now, () => false), null);
  assert.equal(view({ remote_team_id: "other" }), null);
  assert.equal(view({}, binding, process.pid, now + 300_001), null);
  assert.equal(view({}, binding, process.pid, now - 1), null);
});
test("a page taking 36 seconds stays visible, but a five-minute-old stamp expires without sleeping", () => {
  assert.equal(view({}, binding, process.pid, now + 36_000)?.messages_waiting, 1);
  assert.equal(view({}, binding, process.pid, now + 300_001), null);
});
test("entry grouping preserves values beyond JavaScript's exact integer range", () => {
  assert.match(progressLine(view({ entries_read: "9007199254740993", entries_total: null })), /9,007,199,254,740,993 read so far/u);
});

const config = { ...binding, local_team: "demo", protocol_version: 1,
  local_security_history: [{ local_security_revision: "0", effective_from_seq: "1", minimum_security_mode: "plaintext-allowed" }],
  age_v1: { epoch_snapshots: [{ history: [{ epoch_revision: "0", effective_from_seq: "1",
    key_id: "k0", recipients: ["age1" + "q".repeat(58)] }] }] } };

async function runProgressCycle({ waiting = 1, distance = 5, cipher = "age-v1", fail = false, waitingAfter = waiting, post = false, gate = undefined, candidateAt = 2, readState = async () => {}, cycleOptions = {} } = {}) {
  const observed = [], requests = [], extras = [];
  let cursor = 10, prepared = 0, posted = false;
  const caps = { protocol_version: 1, server_instance_id: binding.server_instance_id,
    team_id: binding.remote_team_id, team_name: "demo", min_available_seq: "0",
    current_seq: String(10 + distance), next_sequence_boundary: String(11 + distance),
    accepted_envelope_versions: [1], write_allowed_ciphers: [cipher], policy_revision: "0",
    effective_from_seq: "1", max_blob_bytes: "1048576", policy_history: [{ policy_revision: "0",
      effective_from_seq: "1", accepted_envelope_versions: [1], write_allowed_ciphers: [cipher] }] };
  const deps = {
    healthCall: async () => ({ server_instance_id: binding.server_instance_id, team_id: binding.remote_team_id }),
    requestCall: async (_cfg, path, init) => {
      requests.push(path);
      if (path === "/v1/capabilities") return caps;
      if (path === "/v1/messages" && init?.method === "POST") {
        assert.equal(observed.at(-1) ?? null, null, "reading must stop before this message is posted");
        posted = true;
        return { acks: JSON.parse(init.body).messages.map(m => ({
          id: m.id, server_seq: String(11 + distance), disposition: "stored" })) };
      }
      if (path.startsWith("/v1/messages?after=")) {
        if (fail) throw new Error("read failed");
        const after = Number(new URL("https://fixture" + path).searchParams.get("after"));
        const end = Math.min(after + 2, 10 + distance);
        return { messages: Array.from({ length: end - after }, (_, i) => ({ server_seq: String(after + i + 1) })),
          next_after: String(end), has_more: end < 10 + distance };
      }
      throw new Error("unexpected request " + path);
    },
    driverCall: async (op, _cfg, input, extra) => {
      if (op === "capabilities") return [{ type: "sync_driver_capabilities", capabilities: [] }];
      if (op === "prepare") {
        prepared++;
        return [{ type: "sync_state", driver_generation: "g", transport_cursor: String(cursor),
          behind: cipher === "age-v1" && prepared === 1 && distance > 0, queued_messages: waiting },
          ...(post && prepared === candidateAt ? [{ type: "sync_push_candidate", local_position: "1",
            id: "550e8400-e29b-41d4-a716-446655440001", envelope: {
              v: 1, cipher: "age-v1", key_id: "k0", blob: "Zml4dHVyZQ==" } }] : [])];
      }
      if (op === "apply") {
        extras.push(extra);
        cursor = Number(input.at(-1).next_after);
        return [{ type: "sync_apply_result", transport_cursor: String(cursor), queued_messages: waitingAfter }];
      }
      if (op === "reconcile") return [];
      // A driver that states no capabilities (an outside one): the engine goes on as before.
      if (op === "capabilities") return [];
      throw new Error("unexpected driver operation " + op);
    },
    evaluateCall: async () => ({ status: "importable", projection: { from_agent: "alice", to_agent: "bob", body: "hi" } }),
    logApplyCall: async () => {}, eventCall: async () => {}, readStateCycleCall: readState,
    readProgressCall: async (_cfg, p) => { observed.push(p); },
    ...(gate ? { pageGateCall: gate } : {}),
  };
  let result;
  if (fail) await assert.rejects(cycle({ ...config, cipher_profile: cipher },
    { pushLimit: 2, pullLimit: 2 }, deps), /read failed/u);
  else result = await cycle({ ...config, cipher_profile: cipher }, { pushLimit: 2, pullLimit: 2, ...cycleOptions }, deps);
  return { observed, requests, extras, posted, result, cursorNow: cursor };
}
test("a large encrypted backlog records relative page progress with exact refreshed message counts then clears before sealing", async () => {
  const { observed, extras } = await runProgressCycle({ waiting: 2, waitingAfter: 3 });
  assert.deepEqual(observed.map(p => p?.entries_read ?? null), ["0", "2", "4", "5", null]);
  assert.equal(observed[0].entries_total, "5");
  assert.deepEqual(observed.slice(1, -1).map(p => p.messages_waiting), [3, 3, 3]);
  assert.ok(extras.every(extra => extra[0] === "report-queued"));
});
test("the reading line is already gone when the waiting message is posted and remains gone afterwards", async () => {
  const { posted, observed } = await runProgressCycle({ post: true });
  assert.equal(posted, true);
  assert.equal(observed.at(-1), null);
});
test("no waiting, missing count, one-page gap and plain team never write progress", async () => {
  for (const options of [{ waiting: 0 }, { waiting: null }, { distance: 2 }, { cipher: "none" }, { distance: 0 }]) {
    const { observed, extras } = await runProgressCycle(options);
    assert.deepEqual(observed, [], JSON.stringify(options));
    assert.ok(extras.every(extra => extra.length === 0));
  }
});
test("a failed page clears the transient progress rather than leaving old reading numbers", async () => {
  const { observed } = await runProgressCycle({ fail: true });
  assert.deepEqual(observed.map(p => p?.entries_read ?? null), ["0", null]);
});
test("a page that finds no waiting mail clears progress and stops requesting counts", async () => {
  const { observed, extras } = await runProgressCycle({ waitingAfter: 0 });
  assert.deepEqual(observed.map(p => p?.entries_read ?? null), ["0", null, null]);
  assert.deepEqual(extras.map(e => e.length), [1, 0, 0]);
});
test("the existing cycle stamp preserves completed-cycle facts during reading and has no progress after success", async () => {
  const root = await mkdtemp(join(tmpdir(), "agmsg-reading-"));
  const previous = process.env.AGMSG_SYNC_CONNECTION_DIR;
  process.env.AGMSG_SYNC_CONNECTION_DIR = root;
  try {
    await mkdir(join(root, "run"));
    await mkdir(join(root, "teams", "demo"), { recursive: true });
    await writeFile(join(root, "teams", "demo", "config.json"), JSON.stringify({ remote_binding: binding }));
    await writeFile(join(root, "run", "remote-sync.demo.pid"), String(process.pid));
    const path = join(root, "run", "remote-sync.demo.cycles.json");
    await recordCycleSuccess("demo", "2026-12-29T00:00:00.000Z");
    await recordReadBeforeSend(config, fact);
    let stamp = JSON.parse(await readFile(path));
    assert.equal(stamp.last_success_at, "2026-12-29T00:00:00.000Z");
    assert.equal(readProgress(root, "demo", process.pid)?.messages_waiting, 1);
    await recordReadBeforeSend(config, null);
    assert.equal(readProgress(root, "demo", process.pid), null);
    await recordReadBeforeSend(config, fact);
    await recordCycleSuccess("demo", "2026-12-29T01:00:00.000Z");
    stamp = JSON.parse(await readFile(path));
    assert.equal(stamp.read_before_send, undefined);
    assert.equal(stamp.first_success_at, "2026-12-29T00:00:00.000Z");
  } finally {
    if (previous === undefined) delete process.env.AGMSG_SYNC_CONNECTION_DIR;
    else process.env.AGMSG_SYNC_CONNECTION_DIR = previous;
  }
});

test("a bounded round trip stops between pages when the next would not fit: the place is saved, nothing is posted, and it says how far behind it still is", async () => {
  let gates = 0;
  const { result, posted, cursorNow, requests, observed } = await runProgressCycle({ post: true, gate: () => { gates += 1; return gates === 2; } });
  assert.equal(result.catchingUp, "1", "10 + 5 = 15 on the server; the place after two pages of 2 is 14");
  assert.equal(cursorNow, 14);
  assert.equal(posted, false, "a message waiting to go out is not sealed or posted while older messages are still unread");
  assert.equal(requests.filter((path) => path.startsWith("/v1/messages?after=")).length, 2);
  assert.equal(observed.at(-1), null, "the reading line is cleared");
});
test("a read that stops between pages after the push leaves the read-state round for the next round", async () => {
  let readStates = 0, gates = 0;
  const { result, posted } = await runProgressCycle({ cipher: "none", post: true, candidateAt: 1, distance: 6,
    readState: async () => { readStates += 1; }, gate: () => { gates += 1; return gates === 1; } });
  assert.equal(posted, true, "a team without encryption posts first, then reads");
  assert.equal(result.catchingUp, "4", "6 behind, one page of 2 read, 4 to go");
  assert.equal(readStates, 0, "the read-state round (requests of its own) does not run after the stop");
  readStates = 0;
  await runProgressCycle({ cipher: "none", post: true, candidateAt: 1, distance: 6, readState: async () => { readStates += 1; }, gate: () => false });
  assert.equal(readStates, 1, "a round that is not stopped still runs it");
});
test("a gate that never says stop changes nothing: the read finishes and the message goes out", async () => {
  const { result, posted } = await runProgressCycle({ post: true, gate: () => false });
  assert.equal(result.catchingUp, undefined);
  assert.equal(posted, true);
});


// A backlog of 1000 behind, read by bounded rounds of 100 per page that each stop after a few
// pages (the clock gate), over as many rounds as it takes. Every server sequence is applied once
// and in order, no round posts the waiting message while older messages are unread, the message
// goes out exactly once in the round that reaches the end, and the behind-by count falls.
async function runBacklogRounds({ behind = 1000, pageSize = 100, pagesPerRound = 3, keyChangeAt = 0, rosterAt = [], pruneAtPage = 0, maxRounds = 40 } = {}) {
  const start = 10, end = start + behind;
  const applied = [], postedIds = [], roundCounts = [], refusals = [], rosterApplied = [], readStateRounds = [];
  let cursor = start, prepared = 0, keyImported = false, currentRound = 0, pageRequests = 0;
  const caps = { protocol_version: 1, server_instance_id: binding.server_instance_id,
    team_id: binding.remote_team_id, team_name: "demo", min_available_seq: "0",
    current_seq: String(end), next_sequence_boundary: String(end + 1),
    accepted_envelope_versions: [1], write_allowed_ciphers: ["age-v1"], policy_revision: "0",
    effective_from_seq: "1", max_blob_bytes: "1048576", policy_history: [{ policy_revision: "0",
      effective_from_seq: "1", accepted_envelope_versions: [1], write_allowed_ciphers: ["age-v1"] }] };
  const deps = (gate) => ({
    healthCall: async () => ({ server_instance_id: binding.server_instance_id, team_id: binding.remote_team_id }),
    requestCall: async (_cfg, path, init) => {
      if (path === "/v1/capabilities") return caps;
      if (path === "/v1/messages" && init?.method === "POST") {
        return { acks: JSON.parse(init.body).messages.map(m => { postedIds.push(m.id);
          return { id: m.id, server_seq: String(end + 1), disposition: "stored" }; }) };
      }
      if (path.startsWith("/v1/messages?after=")) {
        const params = new URL("https://fixture" + path).searchParams;
        const after = Number(params.get("after")), limit = Number(params.get("limit"));
        pageRequests += 1;
        // The server has pruned its history above this reader's place: from this page request on, every page
        // request is answered "resync-required" (410), as a server does for a place below its floor.
        if (pruneAtPage > 0 && pageRequests >= pruneAtPage) {
          throw Object.assign(new Error("history below the requested place was pruned"), { status: 410, code: "resync-required" });
        }
        assert.equal(limit, pageSize, "a bounded round asks for pages of the small size");
        const stop = Math.min(after + limit, end);
        return { messages: Array.from({ length: stop - after }, (_, i) => ({ server_seq: String(after + i + 1) })),
          next_after: String(stop), has_more: stop < end };
      }
      throw new Error("unexpected request " + path);
    },
    driverCall: async (op, _cfg, input) => {
      if (op === "capabilities") return [{ type: "sync_driver_capabilities", capabilities: [] }];
      if (op === "prepare") {
        prepared += 1;
        return [{ type: "sync_state", driver_generation: "g", transport_cursor: String(cursor),
          behind: cursor < end, queued_messages: 1 },
          ...(cursor >= end && postedIds.length === 0 ? [{ type: "sync_push_candidate", local_position: "1",
            id: "550e8400-e29b-41d4-a716-446655440001", envelope: {
              v: 1, cipher: "age-v1", key_id: "k0", blob: "Zml4dHVyZQ==" } }] : [])];
      }
      if (op === "apply") {
        const seqs = input.filter(record => record.type === "sync_pull_message").map(record => Number(record.server_seq));
        // A key change inside the backlog: the batch holding it is refused whole, once, until the
        // newer key is imported (what the shell side does between two rounds).
        if (keyChangeAt > 0 && !keyImported && seqs.some(seq => seq >= keyChangeAt)) {
          const refusal = new Error(`key rotation at server sequence ${keyChangeAt} selected epoch 1; import its authority-confirmed epoch snapshot before sync can continue`);
          refusals.push(refusal.message);
          throw refusal;
        }
        applied.push(...seqs);
        cursor = Number(input.at(-1).next_after);
        return [{ type: "sync_apply_result", transport_cursor: String(cursor), queued_messages: 1 }];
      }
      if (op === "reconcile") return [];
      throw new Error("unexpected driver operation " + op);
    },
    // A roster record (a member joining) is applied by the roster driver, before the page's own storage apply and
    // with the page's cursor record, as the engine does; the storage driver never sees it.
    evaluateCall: async (_cfg, _caps, message) => rosterAt.includes(Number(message.server_seq))
      ? { status: "importable", projection: { kind: "member_joined", member_id: "m" + message.server_seq } }
      : { status: "importable", projection: { from_agent: "alice", to_agent: "bob", body: "hi" } },
    rosterDriverCall: async (op, _cfg, input) => {
      if (op === "prepare") return [{ type: "roster_sync_state", transport_cursor: String(cursor) }];
      if (op === "apply") for (const record of input) if (record.type === "sync_pull_message") rosterApplied.push(Number(record.server_seq));
      return [];
    },
    logApplyCall: async () => {}, eventCall: async () => {},
    readStateCycleCall: async () => { readStateRounds.push(currentRound); },
    readProgressCall: async () => {},
    pageGateCall: gate,
  });
  for (let round = 1; round <= 40; round += 1) {
    currentRound = round;
    let pages = 0;
    let result;
    try {
      result = await cycle({ ...config, cipher_profile: "age-v1" }, { pushLimit: 2, pullLimit: pageSize },
        deps(() => { pages += 1; return pages % pagesPerRound === 0; }));
    } catch (error) {
      if (error.status === 410) {
        roundCounts.push({ round, pruned: true, code: error.code, cursor, posted: postedIds.length, pageRequests });
        if (round >= maxRounds) break;
        continue;
      }
      assert.match(error.message, /import its authority-confirmed epoch snapshot/u);
      roundCounts.push({ round, refused: true, cursor, posted: postedIds.length });
      keyImported = true;
      continue;
    }
    roundCounts.push({ round, catchingUp: result.catchingUp, cursor, posted: postedIds.length });
    if (result.catchingUp === undefined || round >= maxRounds) break;
  }
  return { applied, postedIds, roundCounts, refusals, rosterApplied, readStateRounds, cursorNow: cursor, end };
}

test("a 1000-message backlog is read over several bounded rounds: each message once and in order, the waiting message posted once at the end", async () => {
  const { applied, postedIds, roundCounts, cursorNow, end } = await runBacklogRounds();
  assert.deepEqual(applied, Array.from({ length: 1000 }, (_, i) => 11 + i), "every sequence applied exactly once, in order");
  assert.equal(cursorNow, end);
  assert.equal(postedIds.length, 1, "the waiting message goes out exactly once");
  const last = roundCounts.at(-1);
  assert.equal(last.catchingUp, undefined, "the last round reached the end");
  assert.equal(last.posted, 1);
  for (const row of roundCounts.slice(0, -1)) {
    assert.equal(row.posted, 0, "no earlier round posts while older messages are unread");
    assert.ok(Number(row.catchingUp) > 0, "an unfinished round says how many are still to go");
  }
  const counts = roundCounts.slice(0, -1).map(row => Number(row.catchingUp));
  assert.deepEqual(counts, [...counts].sort((a, b) => b - a), "the behind-by count only falls");
  assert.ok(roundCounts.length >= 3 && roundCounts.length <= 6, `rounds taken: ${roundCounts.length}`);
});

test("a key change in the middle of the backlog: the batch that meets it is refused whole, the read place stays before it, and after the key is imported nothing is applied twice or skipped", async () => {
  const { applied, postedIds, roundCounts, refusals, cursorNow, end } = await runBacklogRounds({ keyChangeAt: 560 });
  assert.equal(refusals.length, 1, "refused once, before the key was imported");
  const refused = roundCounts.find(row => row.refused);
  assert.ok(refused, "a round ended with the key-needed refusal");
  assert.equal(refused.posted, 0, "nothing is posted by the refused round");
  const before = roundCounts[roundCounts.indexOf(refused) - 1];
  assert.ok(refused.cursor >= before.cursor && refused.cursor < 560, "the read place stops before the batch holding the key change (pages before it were stored, it was not)");
  assert.deepEqual(applied, Array.from({ length: 1000 }, (_, i) => 11 + i), "every sequence applied exactly once, in order, none skipped");
  assert.equal(cursorNow, end);
  assert.equal(postedIds.length, 1, "the waiting message goes out exactly once, after the end");
  assert.equal(roundCounts.at(-1).catchingUp, undefined);
});

test("read marks wait for the first round that reaches the end: no stopped round runs the read-state round, the last one runs it once", async () => {
  const { roundCounts, readStateRounds } = await runBacklogRounds();
  assert.deepEqual(readStateRounds, [roundCounts.at(-1).round], "the read-state round ran once, in the round that reached the end");
});

test("a roster record at a page end or at a page start is applied once, in order, whichever page the stop falls on, with the place right", async () => {
  // pages of 2 over seq 11..18; a stop after every page: seq 12 closes page 1, 13 opens page 2, 16 closes page 3.
  for (const rosterAt of [[12], [13], [12, 13], [16], [11, 18], []]) {
    const { applied, rosterApplied, roundCounts, cursorNow, end } = await runBacklogRounds({ behind: 8, pageSize: 2, pagesPerRound: 1, rosterAt });
    const label = JSON.stringify(rosterAt);
    assert.deepEqual(rosterApplied, rosterAt, `each roster record applied once, in order: ${label}`);
    assert.deepEqual(applied.filter(seq => !rosterAt.includes(seq)), applied, `the storage driver never sees a roster record: ${label}`);
    assert.deepEqual([...applied, ...rosterApplied].sort((a, b) => a - b), Array.from({ length: 8 }, (_, i) => 11 + i), `every sequence applied exactly once: ${label}`);
    assert.equal(cursorNow, end, label);
    const places = roundCounts.map(row => row.cursor);
    assert.deepEqual(places, [...places].sort((a, b) => a - b), `the place only moves forward: ${label}`);
    assert.equal(roundCounts.length, 4, `one page per round: ${label}`);
  }
});

test("the server prunes its history between two pages of a bounded read: page 1 stays stored, the refusal is the one a round start gets today, nothing jumps, nothing loops", async () => {
  // Pages of 2 over seq 11..18, one page per round. The second page request is answered 410 resync-required
  // (a prune between two bounded rounds); every later one too, until someone accepts the gap with resync.
  const { applied, postedIds, roundCounts, cursorNow } = await runBacklogRounds({ behind: 8, pageSize: 2, pagesPerRound: 1, pruneAtPage: 2, maxRounds: 4 });
  assert.deepEqual(applied, [11, 12], "page 1 was read and stored before the prune");
  assert.equal(cursorNow, 12, "the place stays at the end of page 1: no silent jump over the pruned part");
  assert.equal(postedIds.length, 0, "nothing is sealed or sent over a gap");
  assert.deepEqual(roundCounts.map(row => row.pruned === true ? `410 ${row.code}` : row.catchingUp), ["6", "410 resync-required", "410 resync-required", "410 resync-required"],
    "the first round stops cleanly; every later round gets the same refusal at once (one request, no repeat inside the round)");
  assert.deepEqual(roundCounts.slice(1).map(row => row.pageRequests), [2, 3, 4], "exactly one page request per refused round");
});
test("a prune before the first page of a round gets the same refusal, so the between-pages case is the same case", async () => {
  const { applied, roundCounts, cursorNow } = await runBacklogRounds({ behind: 8, pageSize: 2, pagesPerRound: 1, pruneAtPage: 1, maxRounds: 2 });
  assert.deepEqual(applied, []);
  assert.equal(cursorNow, 10);
  assert.deepEqual(roundCounts.map(row => `${row.pruned} ${row.code} ${row.pageRequests}`), ["true resync-required 1", "true resync-required 2"]);
});

test("the read-state round gets its own page size, not the lowered message page", async () => {
  const limits = [];
  await runProgressCycle({ cipher: "none", distance: 0, readState: async (_cfg, limit) => { limits.push(limit); },
    cycleOptions: { readStateLimit: 1000 } });
  assert.deepEqual(limits, [1000], "pages of 2 for messages, 1000 for the read-state answer");
  limits.length = 0;
  await runProgressCycle({ cipher: "none", distance: 0, readState: async (_cfg, limit) => { limits.push(limit); } });
  assert.deepEqual(limits, [2], "a caller that names no read-state size keeps the message page size, as before");
});
