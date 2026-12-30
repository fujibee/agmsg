// Failing tests for the design "old-key message and the start from a snapshot"
// (a read before sealing, a2 hold while a newer key is not in force, and the
// two different reasons for refusing an envelope). They describe the intended
// behaviour and fail on the current code; the product change makes them pass.
import { isolateTerminalEnv } from "./fixture-env.mjs";
isolateTerminalEnv();

import assert from "node:assert/strict";
import { execFileSync } from "node:child_process";
import { appendFile, mkdir, mkdtemp, readFile, writeFile } from "node:fs/promises";
import { tmpdir } from "node:os";
import { join } from "node:path";
import test from "node:test";
import { createHash } from "node:crypto";
import { activateKeyRotations, ageHistoryFor, catchUpStoredRows, confirmKeyChanges, cycle, evaluatePull, heldEpoch, selectWriteProfile } from "../scripts/internal/remote-sync.mjs";
import { sealEnvelope } from "../scripts/internal/sync-cipher.mjs";

// What the drivers state, and what a store with nothing to read again answers to the catch-up look.
const STATED_CAPABILITIES = [{ type: "sync_driver_capabilities", capabilities: ["stage1-sync", "reprocess-unconfigured"] }];
const EMPTY_REPROCESS = [{ type: "sync_state", driver_generation: "018f3f7e-0000-7000-8000-000000000099", transport_cursor: "0" },
  { type: "sync_reprocess_page", next_after: null, has_more: false }];
const manifest = JSON.parse(await readFile(
  new URL("../docs/spec/vectors/age-v1-vectors.json", import.meta.url), "utf8"));

const SERVER = "018f3f7e-0000-7000-8000-000000000000";
const TEAM = manifest.binding.team_id;

function capabilitiesFor(config, { currentSeq = "9", boundary = "10", ciphers = ["age-v1"] } = {}) {
  return {
    protocol_version: 1, server_instance_id: config.server_instance_id,
    team_id: config.remote_team_id, team_name: "demo", min_available_seq: "0",
    current_seq: currentSeq, next_sequence_boundary: boundary,
    accepted_envelope_versions: [1], write_allowed_ciphers: ciphers,
    policy_revision: "0", effective_from_seq: "1", max_blob_bytes: "1048576",
    policy_history: [{ policy_revision: "0", effective_from_seq: "1",
      accepted_envelope_versions: [1], write_allowed_ciphers: ciphers }],
  };
}

// Two real age identities, key-a (epoch 0, from seq 1) and key-b (epoch 1,
// effective from seq 5), both held on disk. `inForce` says whether the change
// record was read (epoch 1 in the runtime history) or not.
async function twoEpochs({ inForce }) {
  const dir = await mkdtemp(join(tmpdir(), "agmsg-old-key-"));
  const identityA = join(dir, "a.key");
  const identityB = join(dir, "b.key");
  await writeFile(identityA, `${manifest.recipient_sets.team_a.identity}\n`, { mode: 0o600 });
  await writeFile(identityB, execFileSync("age-keygen", { encoding: "utf8" }), { mode: 0o600 });
  const recipientA = manifest.recipient_sets.team_a.recipient;
  const recipientB = execFileSync("age-keygen", ["-y", identityB], { encoding: "utf8" }).trim();
  const epoch0 = { epoch_revision: "0", effective_from_seq: "1", cipher: "age-v1",
    key_id: "key-a", recipients: [recipientA] };
  const epoch1 = { epoch_revision: "1", effective_from_seq: "5", cipher: "age-v1",
    key_id: "key-b", recipients: [recipientB] };
  const config = {
    local_team: "demo", server_instance_id: SERVER, remote_team_id: TEAM, protocol_version: 1,
    cipher_profile: "age-v1",
    local_security_history: [{ local_security_revision: "0", effective_from_seq: "1",
      minimum_security_mode: "e2ee-required" }],
    age_v1: {
      // The held, authority-confirmed chain names BOTH epochs (the bundle gave both).
      epoch_snapshots: [{ history: [epoch0] }, { history: [epoch0, epoch1] }],
      identity_files: { "key-a": identityA, "key-b": identityB },
    },
    age_v1_runtime_history: inForce ? [epoch1] : [],
  };
  const seal = (keyId, recipient, wireId = manifest.binding.wire_id) => sealEnvelope({
    type: "sync_seal", envelope_v: 1, max_blob_bytes: 1048576, wire_id: wireId,
    team_id: TEAM, protocol_version: 1, projection: manifest.canonical_message,
    cipher: "age-v1", key_id: keyId, recipients: [recipient] });
  return { config, recipientA, recipientB, sealA: (w) => seal("key-a", recipientA, w),
    sealB: (w) => seal("key-b", recipientB, w) };
}

test("a: a computer that is behind the server reads before it seals and posts", async () => {
  const { config } = await twoEpochs({ inForce: true });
  let storeCursor = "0";
  const calls = [];
  const savedRoot = process.env.AGMSG_SYNC_CONNECTION_DIR;
  process.env.AGMSG_SYNC_CONNECTION_DIR = await mkdtemp(join(tmpdir(), "agmsg-old-key-root-"));
  const wire = "550e8400-e29b-41d4-a716-446655440001";
  await cycle(config, { pushLimit: 100, pullLimit: 1000 }, {
    healthCall: async () => ({ server_instance_id: config.server_instance_id, team_id: config.remote_team_id }),
    requestCall: async (_config, path, init) => {
      if (path === "/v1/capabilities") return capabilitiesFor(config, { currentSeq: "9", boundary: "10" });
      if (path === "/v1/messages" && init?.method === "POST") {
        calls.push("POST");
        const body = JSON.parse(init.body);
        return { acks: body.messages.map((message) => ({ id: message.id, server_seq: "10", disposition: "stored" })) };
      }
      if (path.startsWith("/v1/messages?after=")) { calls.push("GET"); return { messages: [], next_after: "0", has_more: false }; }
      throw new Error(`unexpected request ${path}`);
    },
    driverCall: async (operation, _config, input) => {
      if (operation === "reprocess") return EMPTY_REPROCESS;
      if (operation === "capabilities") return STATED_CAPABILITIES;
      // This computer's cursor is 0; the server says it is at 9.
      // Like the real drivers: told the server's sequence, a store behind it seals nothing.
      if (operation === "prepare") {
        const behind = input[0].server_current_seq !== undefined && BigInt(storeCursor) < BigInt(input[0].server_current_seq);
        return [{ type: "sync_state", driver_generation: "018f3f7e-0000-7000-8000-000000000099", transport_cursor: storeCursor, behind },
          ...(behind ? [] : [{ type: "sync_push_candidate", local_position: "1", id: wire,
            envelope: { v: 1, cipher: "age-v1", key_id: input[0].key_id, blob: "e30=" } }])];
      }
      if (operation === "reconcile") return [{ type: "sync_reconcile_result" }];
      if (operation === "apply") { storeCursor = "9"; return [{ type: "sync_apply_result", transport_cursor: "9", corrupt_count: 0 }]; }
      throw new Error(`unexpected driver op ${operation}`);
    },
    rosterDriverCall: async () => [],
    evaluateCall: async () => ({ status: "imported" }),
    activateKeyRotationsCall: async () => {},
    logApplyCall: async () => {},
    eventCall: async () => {},
    readStateCycleCall: async () => {},
  });
  if (savedRoot === undefined) delete process.env.AGMSG_SYNC_CONNECTION_DIR;
  else process.env.AGMSG_SYNC_CONNECTION_DIR = savedRoot;
  assert.ok(calls.includes("POST"), "the cycle posted nothing");
  assert.equal(calls[0], "GET", `the first server call after capabilities must be a read, got ${calls.join(",")}`);
});

test("refusal reasons: older than in force is final; not in force here yet is a different, stored reason", async () => {
  const wire = manifest.binding.wire_id;
  const message = (seq, envelope) => ({ server_seq: seq, id: wire,
    server_received_at: "2026-07-20T06:30:01.000000Z", envelope });
  // key-a at seq 7 while epoch 1 is in force here: older than the one in force.
  const inForce = await twoEpochs({ inForce: true });
  const older = await evaluatePull(inForce.config, capabilitiesFor(inForce.config), message("7", inForce.sealA()));
  assert.equal(older.status, "policy_violation");
  assert.equal(older.reason, "key-older-than-in-force");
  // key-b at seq 7 while this computer has not read the change: not in force here yet.
  const notYet = await twoEpochs({ inForce: false });
  const newer = await evaluatePull(notYet.config, capabilitiesFor(notYet.config), message("7", notYet.sealB()));
  assert.equal(newer.status, "policy_violation");
  assert.equal(newer.reason, "epoch-not-in-force");
});

test("the older-key mark is given only when the newer epoch IS in force here; a missing epoch in between never gets it", async () => {
  const message = (seq, envelope) => ({ type: "sync_pull_message", server_seq: seq, id: manifest.binding.wire_id,
    server_received_at: "2026-07-20T13:05:00.000000Z", envelope });
  // Epoch 1 is only HELD (the change record was not read): the old key at seq 7 is
  // still the key in force here, so it opens and is NOT marked as older.
  const held = await twoEpochs({ inForce: false });
  const openedOld = await evaluatePull(held.config, capabilitiesFor(held.config), message("7", held.sealA()));
  assert.notEqual(openedOld.reason, "key-older-than-in-force");
  assert.equal(openedOld.status, "importable");
  // The newer key at a place that needs an epoch this computer does not have in
  // force: refused for the OTHER reason, which stays a candidate for reprocessing.
  const newer = await evaluatePull(held.config, capabilitiesFor(held.config), message("7", held.sealB()));
  assert.equal(newer.reason, "epoch-not-in-force");
  // With epoch 1 in force the old key at seq 7 is marked final, and a key id no
  // epoch holds is not marked as older either.
  const inForce = await twoEpochs({ inForce: true });
  const old = await evaluatePull(inForce.config, capabilitiesFor(inForce.config), message("7", inForce.sealA()));
  assert.equal(old.reason, "key-older-than-in-force");
  const stranger = await evaluatePull(inForce.config, capabilitiesFor(inForce.config),
    message("7", { ...inForce.sealA(), key_id: "key-zz" }));
  assert.notEqual(stranger.reason, "key-older-than-in-force");
});

// The real case seen on three always-on hosts and one locked computer: the machine holds
// both keys, has not read the change record yet, and its first post used to go out first.
for (const kind of ["a new always-on host", "a locked computer that has just been unlocked"]) {
  test(`${kind} that sends at once after a key change seals its first message with the NEW key`, async () => {
    const { config } = await twoEpochs({ inForce: false });
    const savedRoot = process.env.AGMSG_SYNC_CONNECTION_DIR;
    process.env.AGMSG_SYNC_CONNECTION_DIR = await mkdtemp(join(tmpdir(), "agmsg-old-key-root-"));
    const events = [];
    const preparedKeys = [];
    let cursor = "0";
    const changeRecord = { id: "550e8400-e29b-41d4-a716-446655440005", server_seq: "5",
      server_received_at: "2026-07-20T13:05:00.000000Z", envelope: { v: 1, cipher: "age-v1", key_id: "key-a", blob: "e30=" } };
    try {
      await cycle(config, { pushLimit: 100, pullLimit: 1000 }, {
        healthCall: async () => ({ server_instance_id: config.server_instance_id, team_id: config.remote_team_id }),
        requestCall: async (_config, path, init) => {
          if (path === "/v1/capabilities") return capabilitiesFor(config, { currentSeq: "5", boundary: "6" });
          if (path === "/v1/messages" && init?.method === "POST") {
            events.push("POST");
            return { acks: JSON.parse(init.body).messages.map((message) => ({ id: message.id, server_seq: "6", disposition: "stored" })) };
          }
          if (path.startsWith("/v1/messages?after=")) {
            const after = path.match(/after=(\d+)/)[1];
            events.push(`GET ${after}`);
            return after === "0" ? { messages: [1, 2, 3, 4].map((n) => ({ ...changeRecord, id: `550e8400-e29b-41d4-a716-44665544010${n}`, server_seq: String(n) })).concat([changeRecord]), next_after: "5", has_more: false } :
              { messages: [], next_after: after, has_more: false };
          }
          throw new Error(`unexpected request ${path}`);
        },
        driverCall: async (operation, _config, input) => {
      if (operation === "reprocess") return EMPTY_REPROCESS;
      if (operation === "capabilities") return STATED_CAPABILITIES;
          if (operation === "prepare") {
            const behind = input[0].server_current_seq !== undefined && BigInt(cursor) < BigInt(input[0].server_current_seq);
            if (input[0].allow_new && !behind) preparedKeys.push(input[0].key_id);
            return [{ type: "sync_state", driver_generation: "018f3f7e-0000-7000-8000-000000000099", transport_cursor: cursor, behind },
              ...(input[0].allow_new && !behind ? [{ type: "sync_push_candidate", local_position: "1",
                id: "550e8400-e29b-41d4-a716-446655440006",
                envelope: { v: 1, cipher: "age-v1", key_id: input[0].key_id, blob: "e30=" } }] : [])];
          }
          if (operation === "reconcile") return [{ type: "sync_reconcile_result" }];
          if (operation === "apply") { cursor = "5"; return [{ type: "sync_apply_result", transport_cursor: "5", corrupt_count: 0 }]; }
          throw new Error(`unexpected driver op ${operation}`);
        },
        rosterDriverCall: async () => [],
        // The change record opens as the announcement; reading it puts epoch 1 in force.
        evaluateCall: async (_c, _caps, message) => message.server_seq === "5" ?
          { status: "importable", projection: { kind: "key_rotated" } } : { status: "imported" },
        activateKeyRotationsCall: async (target) => {
          target.age_v1_runtime_history = [target.age_v1.epoch_snapshots[1].history[1]];
        },
        logApplyCall: async () => {}, eventCall: async () => {}, readStateCycleCall: async () => {},
      });
    } finally {
      if (savedRoot === undefined) delete process.env.AGMSG_SYNC_CONNECTION_DIR;
      else process.env.AGMSG_SYNC_CONNECTION_DIR = savedRoot;
    }
    assert.deepEqual(preparedKeys, ["key-b"], `the message was sealed with ${preparedKeys.join(",")}`);
    // The change record at its place is looked for first (START), then the read to the server's place.
    assert.ok(/^GET /.test(events[0]), `first server call was ${events[0]}`);
    assert.ok(events.indexOf("GET 0") < events.indexOf("POST"), "the read did not come before the post");
    assert.ok(events.includes("POST"));
  });
}

test("a read before sealing that fails on a later page goes on from the last page taken in, not from where it began", async () => {
  const { config } = await twoEpochs({ inForce: true });
  const savedRoot = process.env.AGMSG_SYNC_CONNECTION_DIR;
  process.env.AGMSG_SYNC_CONNECTION_DIR = await mkdtemp(join(tmpdir(), "agmsg-old-key-root-"));
  const message = (n) => ({ id: `550e8400-e29b-41d4-a716-4466554402${String(n).padStart(2, "0")}`, server_seq: String(n),
    server_received_at: "2026-07-20T13:05:00.000000Z", envelope: { v: 1, cipher: "age-v1", key_id: "key-b", blob: "e30=" } });
  let stored = "0";
  let failPage = true;
  const gets = [];
  const run = () => cycle(config, { pushLimit: 100, pullLimit: 2 }, {
    healthCall: async () => ({ server_instance_id: config.server_instance_id, team_id: config.remote_team_id }),
    requestCall: async (_config, path) => {
      if (path === "/v1/capabilities") return capabilitiesFor(config, { currentSeq: "6", boundary: "7" });
      if (path.startsWith("/v1/messages?after=")) {
        const after = Number(path.match(/after=(\d+)/)[1]);
        gets.push(after);
        if (after === 2 && failPage) { failPage = false; const error = new Error("503"); error.status = 503; throw error; }
        const page = [after + 1, after + 2].filter((n) => n <= 6).map(message);
        return { messages: page, next_after: page.length ? page.at(-1).server_seq : String(after), has_more: after + 2 < 6 };
      }
      throw new Error(`unexpected request ${path}`);
    },
    driverCall: async (operation, _config, input) => {
      if (operation === "reprocess") return EMPTY_REPROCESS;
      if (operation === "capabilities") return STATED_CAPABILITIES;
      if (operation === "prepare") {
        const behind = input[0].server_current_seq !== undefined && BigInt(stored) < BigInt(input[0].server_current_seq);
        return [{ type: "sync_state", driver_generation: "018f3f7e-0000-7000-8000-000000000099", transport_cursor: stored, behind }];
      }
      if (operation === "apply") {
        const cursorRecord = input.find((record) => record.type === "sync_pull_cursor");
        if (cursorRecord) stored = cursorRecord.next_after;
        return [{ type: "sync_apply_result", transport_cursor: stored, corrupt_count: 0 }];
      }
      throw new Error(`unexpected driver op ${operation}`);
    },
    rosterDriverCall: async () => [],
    evaluateCall: async () => ({ status: "imported" }),
    activateKeyRotationsCall: async () => {}, logApplyCall: async () => {}, eventCall: async () => {}, readStateCycleCall: async () => {},
  });
  try {
    await assert.rejects(run(), (error) => error.status === 503);
    assert.equal(stored, "2", "the first page was applied before the second failed");
    gets.length = 0;
    await run();
    assert.equal(gets[0], 2, `the retry began at ${gets[0]}, not at the last page taken in`);
    assert.equal(stored, "6");
  } finally {
    if (savedRoot === undefined) delete process.env.AGMSG_SYNC_CONNECTION_DIR;
    else process.env.AGMSG_SYNC_CONNECTION_DIR = savedRoot;
  }
});

test("a busy team that adds a full page during every page read cannot keep a computer from sending: the read before the post stops at the sequence read at the start", async () => {
  const { config } = await twoEpochs({ inForce: true });
  const savedRoot = process.env.AGMSG_SYNC_CONNECTION_DIR;
  process.env.AGMSG_SYNC_CONNECTION_DIR = await mkdtemp(join(tmpdir(), "agmsg-old-key-root-"));
  let serverSeq = 4;
  let stored = "0";
  let gets = 0;
  let getsAtPost = null;
  let posts = 0;
  const message = (n) => ({ id: `550e8400-e29b-41d4-a716-4466554403${String(n).padStart(3, "0")}`.slice(0, 36), server_seq: String(n),
    server_received_at: "2026-07-20T13:05:00.000000Z", envelope: { v: 1, cipher: "age-v1", key_id: "key-b", blob: "e30=" } });
  try {
    await cycle(config, { pushLimit: 100, pullLimit: 2 }, {
      healthCall: async () => ({ server_instance_id: config.server_instance_id, team_id: config.remote_team_id }),
      requestCall: async (_config, path, init) => {
        if (path === "/v1/capabilities") return capabilitiesFor(config, { currentSeq: String(serverSeq), boundary: String(serverSeq + 1) });
        if (path === "/v1/messages" && init?.method === "POST") {
          posts += 1; getsAtPost = gets;
          return { acks: JSON.parse(init.body).messages.map((m) => ({ id: m.id, server_seq: String(serverSeq + 1), disposition: "stored" })) };
        }
        const after = Number(path.match(/after=(\d+)/)[1]);
        gets += 1;
        const page = [after + 1, after + 2].filter((n) => n <= serverSeq).map(message);
        if (gets <= 6) serverSeq += 2; // a full page more arrives while each page is read (then it calms down)
        return { messages: page, next_after: page.length ? page.at(-1).server_seq : String(after), has_more: after + 2 < serverSeq };
      },
      driverCall: async (operation, _config, input) => {
      if (operation === "reprocess") return EMPTY_REPROCESS;
      if (operation === "capabilities") return STATED_CAPABILITIES;
        if (operation === "prepare") {
          const behind = input[0].server_current_seq !== undefined && BigInt(stored) < BigInt(input[0].server_current_seq);
          return [{ type: "sync_state", driver_generation: "018f3f7e-0000-7000-8000-000000000099", transport_cursor: stored, behind },
            ...(behind ? [] : [{ type: "sync_push_candidate", local_position: "1", id: "550e8400-e29b-41d4-a716-446655440399",
              envelope: { v: 1, cipher: "age-v1", key_id: input[0].key_id, blob: "e30=" } }])];
        }
        if (operation === "reconcile") return [{ type: "sync_reconcile_result" }];
        if (operation === "apply") {
          const cursorRecord = input.find((record) => record.type === "sync_pull_cursor");
          if (cursorRecord) stored = cursorRecord.next_after;
          return [{ type: "sync_apply_result", transport_cursor: stored, corrupt_count: 0 }];
        }
        throw new Error(`unexpected driver op ${operation}`);
      },
      rosterDriverCall: async () => [],
      evaluateCall: async () => ({ status: "imported" }),
      activateKeyRotationsCall: async () => {}, logApplyCall: async () => {}, eventCall: async () => {}, readStateCycleCall: async () => {},
    });
  } finally {
    if (savedRoot === undefined) delete process.env.AGMSG_SYNC_CONNECTION_DIR;
    else process.env.AGMSG_SYNC_CONNECTION_DIR = savedRoot;
  }
  assert.equal(posts, 1, "the waiting message did not go out exactly once");
  // Cursor 0, server at 4, pages of 2: the read before the post is two pages, however much arrived meanwhile.
  assert.ok(getsAtPost <= 2, `${getsAtPost} page reads before the post`);
});

test("a team without encryption keeps today's order: it posts first and reads after, and its driver is never asked to check the place", async () => {
  const base = (await twoEpochs({ inForce: true })).config;
  const config = { ...base, cipher_profile: "none", age_v1: undefined,
    local_security_history: [{ local_security_revision: "0", effective_from_seq: "1", minimum_security_mode: "plaintext-allowed" }] };
  const savedRoot = process.env.AGMSG_SYNC_CONNECTION_DIR;
  process.env.AGMSG_SYNC_CONNECTION_DIR = await mkdtemp(join(tmpdir(), "agmsg-old-key-root-"));
  const calls = [];
  const asked = [];
  try {
    await cycle(config, { pushLimit: 100, pullLimit: 1000 }, {
      healthCall: async () => ({ server_instance_id: config.server_instance_id, team_id: config.remote_team_id }),
      requestCall: async (_c, path, init) => {
        if (path === "/v1/capabilities") return capabilitiesFor(config, { currentSeq: "9", boundary: "10", ciphers: ["none"] });
        if (path === "/v1/messages" && init?.method === "POST") {
          calls.push("POST");
          return { acks: JSON.parse(init.body).messages.map((m) => ({ id: m.id, server_seq: "10", disposition: "stored" })) };
        }
        calls.push("GET");
        return { messages: [], next_after: "0", has_more: false };
      },
      driverCall: async (operation, _c, input) => {
      if (operation === "reprocess") return EMPTY_REPROCESS;
      if (operation === "capabilities") return STATED_CAPABILITIES;
        if (operation === "prepare") {
          asked.push(input[0].server_current_seq);
          return [{ type: "sync_state", driver_generation: "018f3f7e-0000-7000-8000-000000000099", transport_cursor: "0" },
            { type: "sync_push_candidate", local_position: "1", id: "550e8400-e29b-41d4-a716-446655440398",
              envelope: { v: 1, cipher: "none", key_id: null, blob: "e30=" } }];
        }
        if (operation === "reconcile") return [{ type: "sync_reconcile_result" }];
        if (operation === "apply") return [{ type: "sync_apply_result", transport_cursor: "0", corrupt_count: 0 }];
        throw new Error(`unexpected driver op ${operation}`);
      },
      rosterDriverCall: async () => [], evaluateCall: async () => ({ status: "imported" }),
      activateKeyRotationsCall: async () => {}, logApplyCall: async () => {}, eventCall: async () => {}, readStateCycleCall: async () => {},
    });
  } finally {
    if (savedRoot === undefined) delete process.env.AGMSG_SYNC_CONNECTION_DIR;
    else process.env.AGMSG_SYNC_CONNECTION_DIR = savedRoot;
  }
  assert.deepEqual(calls.slice(0, 2), ["POST", "GET"]);
  assert.deepEqual(asked, [undefined]);
});

test("normal state: all read, plain messages only, three cycles cost one storage prepare, one roster prepare and one page request each", async () => {
  const { config } = await twoEpochs({ inForce: true });
  const savedRoot = process.env.AGMSG_SYNC_CONNECTION_DIR;
  process.env.AGMSG_SYNC_CONNECTION_DIR = await mkdtemp(join(tmpdir(), "agmsg-old-key-root-"));
  const calls = { storage: 0, roster: 0, gets: 0 };
  const rosterOwnPlace = "0"; // moves only with roster records: five plain messages never move it
  try {
    for (let n = 0; n < 3; n += 1) {
      await cycle(config, { pushLimit: 100, pullLimit: 1000 }, {
        healthCall: async () => ({ server_instance_id: config.server_instance_id, team_id: config.remote_team_id }),
        requestCall: async (_c, path) => {
          if (path === "/v1/capabilities") return capabilitiesFor(config, { currentSeq: "5", boundary: "6" });
          calls.gets += 1;
          return { messages: [], next_after: "5", has_more: false };
        },
        driverCall: async (operation, _c, input) => {
      if (operation === "reprocess") return EMPTY_REPROCESS;
      if (operation === "capabilities") return STATED_CAPABILITIES;
          if (operation === "prepare") {
            calls.storage += 1;
            const behind = input[0].server_current_seq !== undefined && 5n < BigInt(input[0].server_current_seq);
            return [{ type: "sync_state", driver_generation: "018f3f7e-0000-7000-8000-000000000099", transport_cursor: "5", behind }];
          }
          if (operation === "reconcile") return [{ type: "sync_reconcile_result" }];
          if (operation === "apply") return [{ type: "sync_apply_result", transport_cursor: "5", corrupt_count: 0 }];
          throw new Error(`unexpected driver op ${operation}`);
        },
        rosterDriverCall: async (operation, _c, input) => {
          if (operation !== "prepare") return [];
          calls.roster += 1;
          const request = input[0];
          // The real contract: the place handed in is compared; its own place (rosterOwnPlace) is not.
          const behind = request.server_current_seq !== undefined &&
            BigInt(request.confirmed_cursor ?? rosterOwnPlace) < BigInt(request.server_current_seq);
          return [{ type: "roster_sync_state", transport_cursor: rosterOwnPlace, behind }];
        },
        evaluateCall: async () => ({ status: "imported" }),
        activateKeyRotationsCall: async () => {}, logApplyCall: async () => {}, eventCall: async () => {}, readStateCycleCall: async () => {},
      });
    }
  } finally {
    if (savedRoot === undefined) delete process.env.AGMSG_SYNC_CONNECTION_DIR;
    else process.env.AGMSG_SYNC_CONNECTION_DIR = savedRoot;
  }
  assert.equal(calls.storage, 3, "more than one storage prepare per cycle");
  assert.equal(calls.roster, 3, "more than one roster prepare per cycle");
  assert.equal(calls.gets, 3, "more than one page request per cycle");
});

test("a2: a newer key that is held but not in force holds the write; once in force it seals with it", async () => {
  const held = await twoEpochs({ inForce: false });
  const hold = selectWriteProfile(held.config, capabilitiesFor(held.config));
  assert.equal(hold.eligible, false, "sealed with the old key although the newer one is held");
  assert.equal(hold.reason, "key-change-unread");
  const read = await twoEpochs({ inForce: true });
  const ok = selectWriteProfile(read.config, capabilitiesFor(read.config));
  assert.equal(ok.eligible, true);
  assert.equal(ok.key_id, "key-b");
});

async function useRoot() { process.env.AGMSG_SYNC_CONNECTION_DIR = await mkdtemp(join(tmpdir(), "agmsg-old-key-root-")); }

// START: a computer that holds the newer key but started above the change record takes
// the record in from the server, checked against what it holds, before anything is sent.
function startDeps(config, { records = {}, floor = "0", fail = false } = {}) {
  const journaled = [];
  const events = [];
  return { journaled, events, deps: {
    requestCall: async (_c, path) => {
      if (fail) { const error = new Error("503"); error.status = 503; throw error; }
      const after = Number(path.match(/after=(\d+)/)[1]);
      const message = records[after + 1];
      return { messages: message ? [message] : [], next_after: message ? message.server_seq : String(after), has_more: false };
    },
    evaluateCall: async (_c, _caps, message) => message.__evaluated ?? { status: "importable", projection: { kind: "key_rotated" } },
    rosterDriverCall: async (_op, _c, recordsIn) => { journaled.push(...recordsIn); return []; },
    activateKeyRotationsCall: async (target) => {
      if (journaled.length > 0 || (target.age_v1_chain_only ?? []).length > 0) target.age_v1_runtime_history = [target.age_v1.epoch_snapshots[1].history[1]];
    },
    eventCall: async (name, payload) => { events.push([name, payload]); },
  } };
}

const startCaps = (config, floor = "0") => ({ ...capabilitiesFor(config, { currentSeq: "9", boundary: "10" }), min_available_seq: floor });

test("START S1: the change record at effective_from_seq - 1 is fetched, checked against the held epoch and journaled, and the epoch is then in force", async () => {
  await useRoot();
  const { config, recipientB } = await twoEpochs({ inForce: false });
  const fingerprint = createHash("sha256").update(recipientB, "utf8").digest("hex");
  const message = { id: "550e8400-e29b-41d4-a716-446655440404", server_seq: "4", envelope: {},
    __evaluated: { status: "importable", projection: { kind: "key_rotated", epoch: "1", key_id: "key-b", fingerprint } } };
  const { journaled, deps } = startDeps(config, { records: { 4: message } });
  await confirmKeyChanges(config, startCaps(config), deps);
  assert.equal(journaled.length, 1);
  assert.equal(journaled[0].server_seq, "4");
  assert.equal(config.age_v1_runtime_history.at(-1).key_id, "key-b");
});

test("START S2: a record that does not match the held epoch is no new stop: the held chain is trusted as before and one event names the two key ids", async () => {
  await useRoot();
  const { config } = await twoEpochs({ inForce: false });
  const message = { id: "550e8400-e29b-41d4-a716-446655440405", server_seq: "4", envelope: {},
    __evaluated: { status: "importable", projection: { kind: "key_rotated", epoch: "1", key_id: "key-other", fingerprint: "0".repeat(64) } } };
  const { journaled, events, deps } = startDeps(config, { records: { 4: message } });
  await confirmKeyChanges(config, startCaps(config), deps);
  assert.equal(journaled.length, 0, "a record that does not fit is not journaled");
  const event = events.find(([name]) => name === "key-change.mismatch");
  assert.deepEqual([event[1].held_key_id, event[1].record_key_id], ["key-b", "key-other"]);
  assert.equal(JSON.stringify(event[1]).includes("AGE-SECRET"), false);
  assert.equal(ageHistoryFor(config).at(-1).key_id, "key-b");
});

test("START S3: a record below the retention floor is not asked for; the held chain alone puts the epoch in force, said in the engine log only", async () => {
  await useRoot();
  const { config } = await twoEpochs({ inForce: false });
  const { journaled, events, deps } = startDeps(config, { records: {} });
  await confirmKeyChanges(config, startCaps(config, "6"), deps);
  assert.equal(journaled.length, 0);
  assert.ok(events.some(([name]) => name === "key-change.chain-only"));
  assert.equal(ageHistoryFor(config).at(-1).key_id, "key-b");
});

test("START S4: a record that cannot be opened here puts the epoch in force from the chain alone, in the engine log only", async () => {
  await useRoot();
  const { config } = await twoEpochs({ inForce: false });
  const message = { id: "550e8400-e29b-41d4-a716-446655440406", server_seq: "4", envelope: {}, __evaluated: { status: "pending_key", reason: "no key" } };
  const { journaled, events, deps } = startDeps(config, { records: { 4: message } });
  await confirmKeyChanges(config, startCaps(config), deps);
  assert.equal(journaled.length, 0);
  assert.ok(events.some(([name]) => name === "key-change.chain-only"));
  assert.equal(ageHistoryFor(config).at(-1).key_id, "key-b");
});

test("START S5: a failing request is retried by the next cycle, nothing is put in force", async () => {
  await useRoot();
  const { config } = await twoEpochs({ inForce: false });
  const { journaled, deps } = startDeps(config, { fail: true });
  await assert.rejects(confirmKeyChanges(config, startCaps(config), deps), (error) => error.status === 503);
  assert.equal(journaled.length, 0);
  assert.deepEqual(config.age_v1_runtime_history, []);
});

test("START S6: a key held in the latest confirmed chain is found by key id although its change record is not journaled (a locked machine's catch-up)", async () => {
  const { config } = await twoEpochs({ inForce: false });
  // Not in force (no journal line, nothing put in force), yet held: the catch-up must find it.
  assert.equal(ageHistoryFor(config).some((entry) => entry.key_id === "key-b"), false);
  assert.equal(heldEpoch(config, "key-b")?.key_id, "key-b");
  assert.equal(heldEpoch(config, "key-a")?.key_id, "key-a");
  assert.equal(heldEpoch(config, "key-unknown"), null);
});

// ---- One ordered history for journaled changes and chain-only epochs, with the REAL activation ----

// A team with `count` epochs: the held chain names all of them; every key file is in the key folder.
async function heldChain(count) {
  const root = process.env.AGMSG_SYNC_CONNECTION_DIR;
  const keys = join(root, "run", "remote-credentials", "demo", "keys");
  await mkdir(keys, { recursive: true });
  await mkdir(join(root, "teams", "demo"), { recursive: true });
  const epochs = [];
  for (let n = 0; n < count; n += 1) {
    const identity = join(keys, `key-${n}.key`);
    await writeFile(identity, execFileSync("age-keygen", { encoding: "utf8" }), { mode: 0o600 });
    const recipient = execFileSync("age-keygen", ["-y", identity], { encoding: "utf8" }).trim();
    epochs.push({ epoch_revision: String(n), effective_from_seq: String(1 + n * 4), cipher: "age-v1",
      key_id: `key-${n}`, recipients: [recipient] });
  }
  const fresh = () => ({
    local_team: "demo", server_instance_id: SERVER, remote_team_id: TEAM, protocol_version: 1,
    cipher_profile: "age-v1",
    local_security_history: [{ local_security_revision: "0", effective_from_seq: "1", minimum_security_mode: "e2ee-required" }],
    age_v1: {
      epoch_snapshots: epochs.map((_, n) => ({ history: epochs.slice(0, n + 1) })),
      identity_files: { "key-0": join(keys, "key-0.key") },
    },
    age_v1_runtime_history: [],
  });
  return { epochs, fresh, root };
}

// The change record of epoch n, as the stream and the journal carry it.
const changeRecord = (epochs, n) => {
  const id = `018f3f7e-0000-7000-8000-00000000010${n}`;
  const fingerprint = createHash("sha256").update(epochs[n].recipients[0], "utf8").digest("hex");
  return { id, fingerprint, place: String(Number(epochs[n].effective_from_seq) - 1),
    message: { id, server_seq: String(Number(epochs[n].effective_from_seq) - 1), envelope: {},
      __evaluated: { status: "importable", projection: { kind: "key_rotated", epoch: String(n), key_id: epochs[n].key_id, fingerprint } } } };
};

// Real journal writes (the roster driver is the only thing replaced).
function journalWriter(root, epochs) {
  return async (_op, _c, recordsIn) => {
    for (const record of recordsIn) {
      const n = Number(record.projection.epoch);
      const info = changeRecord(epochs, n);
      await appendFile(join(root, "teams", "demo", "roster.jsonl"), [
        { type: "key_rotated", id: info.id, epoch: String(n), key_id: epochs[n].key_id, fingerprint: info.fingerprint },
        { type: "roster_synced", mutation_id: info.id, server_instance_id: SERVER, remote_team_id: TEAM, server_seq: info.place },
      ].map((value) => JSON.stringify(value)).join("\n") + "\n");
    }
    return [];
  };
}

function realDeps(root, epochs, records, events = []) {
  return {
    requestCall: async (_c, path) => {
      const after = Number(path.match(/after=(\d+)/)[1]);
      const message = records[after + 1];
      return { messages: message ? [message] : [], next_after: message ? message.server_seq : String(after), has_more: false };
    },
    evaluateCall: async (_c, _caps, message) => message.__evaluated,
    rosterDriverCall: journalWriter(root, epochs),
    eventCall: async (name, payload) => { events.push([name, payload]); },
  };
}

const capsAt = (config, floor, current = "20") => ({ ...capabilitiesFor(config, { currentSeq: current, boundary: String(Number(current) + 1) }), min_available_seq: floor });

test("one history: epoch 1 below the floor (chain only), epoch 2 retained and journaled: the real activation takes both", async () => {
  await useRoot();
  const { epochs, fresh, root } = await heldChain(3);
  const config = fresh();
  const records = { [changeRecord(epochs, 2).place]: changeRecord(epochs, 2).message };
  const events = [];
  await confirmKeyChanges(config, capsAt(config, "6"), realDeps(root, epochs, records, events));
  assert.deepEqual(ageHistoryFor(config).map((entry) => entry.epoch_revision), ["0", "1", "2"]);
  assert.ok(events.some(([name, payload]) => name === "key-change.chain-only" && payload.epoch === "1"));
  assert.equal(config.age_v1.identity_files["key-2"] !== undefined, true);
});

test("one history: journaled epoch 1, then epoch 2 chain only: the real activation takes both", async () => {
  await useRoot();
  const { epochs, fresh, root } = await heldChain(3);
  const config = fresh();
  const records = { [changeRecord(epochs, 1).place]: changeRecord(epochs, 1).message };
  // Floor 4: epoch 1's record (place 4) is retained and journaled; epoch 2's (place 8) is not on the server.
  await confirmKeyChanges(config, capsAt(config, "4"), realDeps(root, epochs, records));
  assert.deepEqual(ageHistoryFor(config).map((entry) => entry.epoch_revision), ["0", "1", "2"]);
  const journal = (await readFile(join(root, "teams", "demo", "roster.jsonl"), "utf8")).trim().split("\n")
    .map((line) => JSON.parse(line)).filter((record) => record.type === "key_rotated").map((record) => record.epoch);
  assert.deepEqual(journal, ["1"], "only epoch 1 came from the journal; epoch 2 came from the held chain");
});

test("one history: epochs 1 and 3 journaled, epoch 2 chain only (4 epochs), and the same after a restart", async () => {
  await useRoot();
  const { epochs, fresh, root } = await heldChain(4);
  const config = fresh();
  // epoch 1 and 3 retained; epoch 2's record (place 8) is not on the server.
  const records = { [changeRecord(epochs, 1).place]: changeRecord(epochs, 1).message,
    [changeRecord(epochs, 3).place]: changeRecord(epochs, 3).message };
  const caps = capsAt(config, "4", "20");
  await confirmKeyChanges(config, caps, realDeps(root, epochs, records));
  assert.deepEqual(ageHistoryFor(config).map((entry) => entry.epoch_revision), ["0", "1", "2", "3"]);
  const journaledEpochs = (await readFile(join(root, "teams", "demo", "roster.jsonl"), "utf8")).trim().split("\n")
    .map((line) => JSON.parse(line)).filter((record) => record.type === "key_rotated").map((record) => record.epoch);
  assert.deepEqual(journaledEpochs, ["1", "3"], "epochs 1 and 3 came from the journal; epoch 2 from the held chain");
  // Restart: a new process holds only the chain and the journal; nothing of the checking is in
  // memory or on disk. Loading stops at the gap without an error (the journaled epoch after it waits),
  // and the cycle's check of the held chain works the gap out again.
  const restarted = fresh();
  await activateKeyRotations(restarted);
  assert.deepEqual(ageHistoryFor(restarted).map((entry) => entry.epoch_revision), ["0", "1"]);
  await confirmKeyChanges(restarted, caps, realDeps(root, epochs, records));
  assert.deepEqual(ageHistoryFor(restarted).map((entry) => entry.epoch_revision), ["0", "1", "2", "3"]);
});

test("one history: a further change arriving live after a chain-only epoch is activated", async () => {
  await useRoot();
  const { epochs, fresh, root } = await heldChain(3);
  const config = fresh();
  // Only epochs 0 and 1 are held at first; epoch 1 is below the floor.
  config.age_v1.epoch_snapshots = config.age_v1.epoch_snapshots.slice(0, 2);
  await confirmKeyChanges(config, capsAt(config, "6"), realDeps(root, epochs, {}));
  assert.deepEqual(ageHistoryFor(config).map((entry) => entry.epoch_revision), ["0", "1"]);
  // Epoch 2 is then announced live: its snapshot is held now and its record is journaled by the pull.
  config.age_v1.epoch_snapshots = fresh().age_v1.epoch_snapshots;
  await journalWriter(root, epochs)("apply", config, [{ projection: { epoch: "2" } }]);
  await activateKeyRotations(config);
  assert.deepEqual(ageHistoryFor(config).map((entry) => entry.epoch_revision), ["0", "1", "2"]);
});

test("one history: a PULLED record that does not fit the held chain still stops activation, with today's words", async () => {
  await useRoot();
  const { epochs, fresh, root } = await heldChain(2);
  const config = fresh();
  const info = changeRecord(epochs, 1);
  await appendFile(join(root, "teams", "demo", "roster.jsonl"), [
    { type: "key_rotated", id: info.id, epoch: "1", key_id: "key-1", fingerprint: "0".repeat(64) },
    { type: "roster_synced", mutation_id: info.id, server_instance_id: SERVER, remote_team_id: TEAM, server_seq: info.place },
  ].map((value) => JSON.stringify(value)).join("\n") + "\n");
  await assert.rejects(activateKeyRotations(config), /authority-confirmed epoch snapshot 1 does not match the key rotation at server sequence 4/);
});

// ---- catch-up of stored rows before the first seal ----

test("catch-up: rows stored while the sync was not set up are read again before anything is sealed; a failure seals nothing this cycle and asks again", async () => {
  const { config } = await twoEpochs({ inForce: false });
  const calls = [];
  const candidatePage = [{ type: "sync_state", driver_generation: "018f3f7e-0000-7000-8000-000000000099", transport_cursor: "0" },
    { type: "sync_reprocess_candidate", server_seq: "4", id: "550e8400-e29b-41d4-a716-446655440999", server_received_at: "2026-01-01T00:00:00Z", envelope: {}, prior_status: "unsupported_cipher" },
    { type: "sync_reprocess_page", next_after: null, has_more: false }];
  let failOnce = true;
  const deps = {
    driverCall: async (operation, _c, _i, extra) => { if (operation === "capabilities") return STATED_CAPABILITIES; calls.push(["driver", operation, extra]); return candidatePage; },
    reprocessCall: async () => { calls.push(["reprocess"]); if (failOnce) { failOnce = false; throw new Error("database is locked"); } },
    activateKeyRotationsCall: async () => { calls.push(["activate"]); },
    eventCall: async (name) => { calls.push(["event", name]); },
  };
  const first = await catchUpStoredRows(config, deps);
  assert.equal(first.ok, false);
  assert.equal(config.age_v1_catch_up_done, undefined);
  const second = await catchUpStoredRows(config, deps);
  assert.equal(second.ok, true);
  assert.equal(config.age_v1_catch_up_done, true);
  const third = await catchUpStoredRows(config, deps);
  assert.equal(third.ok, true);
  // The look at the store ran twice (the failed cycle and its retry), never after success.
  assert.equal(calls.filter((call) => call[0] === "driver").length, 2);
  assert.deepEqual(calls.filter((call) => call[0] === "event").map((call) => call[1]), ["catch-up.started", "catch-up.failed", "catch-up.started"]);
});

test("catch-up: nothing owed costs one look and no reprocess", async () => {
  const { config } = await twoEpochs({ inForce: false });
  let reprocessed = 0;
  const result = await catchUpStoredRows(config, {
    driverCall: async (operation) => operation === "capabilities" ? STATED_CAPABILITIES : EMPTY_REPROCESS,
    reprocessCall: async () => { reprocessed += 1; },
    activateKeyRotationsCall: async () => {},
    eventCall: async () => {},
  });
  assert.equal(result.ok, true);
  assert.equal(reprocessed, 0);
});

test("catch-up not finished: the cycle goes on reading and posts nothing, then posts when the catch-up has finished", async () => {
  const { config } = await twoEpochs({ inForce: true });
  let storeCursor = "0";
  let catchUpOk = false;
  const calls = [];
  const savedRoot = process.env.AGMSG_SYNC_CONNECTION_DIR;
  process.env.AGMSG_SYNC_CONNECTION_DIR = await mkdtemp(join(tmpdir(), "agmsg-old-key-root-"));
  const wire = "550e8400-e29b-41d4-a716-446655440001";
  const runCycle = async () => {
    await cycle(config, { pushLimit: 100, pullLimit: 1000 }, {
      healthCall: async () => ({ server_instance_id: config.server_instance_id, team_id: config.remote_team_id }),
      requestCall: async (_config, path, init) => {
        if (path === "/v1/capabilities") return capabilitiesFor(config, { currentSeq: "9", boundary: "10" });
        if (path === "/v1/messages" && init?.method === "POST") {
          calls.push("POST");
          const body = JSON.parse(init.body);
          return { acks: body.messages.map((message) => ({ id: message.id, server_seq: "10", disposition: "stored" })) };
        }
        if (path.startsWith("/v1/messages?after=")) { calls.push("GET"); return { messages: [], next_after: "0", has_more: false }; }
        throw new Error(`unexpected request ${path}`);
      },
      driverCall: async (operation, _config, input) => {
        if (operation === "reprocess") return EMPTY_REPROCESS;
      if (operation === "capabilities") return STATED_CAPABILITIES;
        // This computer's cursor is 0; the server says it is at 9.
        // Like the real drivers: told the server's sequence, a store behind it seals nothing.
        if (operation === "prepare") {
          const behind = input[0].server_current_seq !== undefined && BigInt(storeCursor) < BigInt(input[0].server_current_seq);
          return [{ type: "sync_state", driver_generation: "018f3f7e-0000-7000-8000-000000000099", transport_cursor: storeCursor, behind },
            ...(behind ? [] : [{ type: "sync_push_candidate", local_position: "1", id: wire,
              envelope: { v: 1, cipher: "age-v1", key_id: input[0].key_id, blob: "e30=" } }])];
        }
        if (operation === "reconcile") return [{ type: "sync_reconcile_result" }];
        if (operation === "apply") { storeCursor = "9"; return [{ type: "sync_apply_result", transport_cursor: "9", corrupt_count: 0 }]; }
        throw new Error(`unexpected driver op ${operation}`);
      },
      rosterDriverCall: async () => [],
      evaluateCall: async () => ({ status: "imported" }),
      activateKeyRotationsCall: async () => {},
      catchUpStoredRowsCall: async () => ({ ok: catchUpOk }),
      logApplyCall: async () => {},
      eventCall: async () => {},
      readStateCycleCall: async () => {},
    });
  };
  await runCycle();
  assert.equal(calls.includes("POST"), false, "posted while the catch-up was not finished");
  assert.ok(calls.includes("GET"), "reading stopped too");
  catchUpOk = true;
  storeCursor = "0";
  await runCycle();
  if (savedRoot === undefined) delete process.env.AGMSG_SYNC_CONNECTION_DIR;
  else process.env.AGMSG_SYNC_CONNECTION_DIR = savedRoot;
  assert.ok(calls.includes("POST"), "the cycle posted nothing after the catch-up finished");
});

test("catch-up: a reprocess that reports rows still owed is not done: nothing sealed, asked again; a row no key opens does not keep it open", async () => {
  const { config } = await twoEpochs({ inForce: false });
  const candidatePage = [{ type: "sync_state", driver_generation: "018f3f7e-0000-7000-8000-000000000099", transport_cursor: "0" },
    { type: "sync_reprocess_candidate", server_seq: "4", id: "550e8400-e29b-41d4-a716-446655440998", server_received_at: "2026-01-01T00:00:00Z", envelope: {}, prior_status: "unsupported_cipher" },
    { type: "sync_reprocess_page", next_after: null, has_more: false }];
  let remaining = true;
  const deps = {
    driverCall: async (operation) => operation === "capabilities" ? STATED_CAPABILITIES : candidatePage,
    reprocessCall: async () => ({ blocking_remaining: remaining }),
    activateKeyRotationsCall: async () => {},
    eventCall: async () => {},
  };
  assert.equal((await catchUpStoredRows(config, deps)).ok, false);
  assert.equal(config.age_v1_catch_up_done, undefined);
  // The remaining row is one no held key opens: it left the owed state, so the reprocess says so.
  remaining = false;
  assert.equal((await catchUpStoredRows(config, deps)).ok, true);
  assert.equal(config.age_v1_catch_up_done, true);
});

test("one history: what was worked out for one start is not carried to a configuration for another server and team (nothing is kept on disk; a local rename starts a new configuration the same way)", async () => {
  await useRoot();
  const { epochs, fresh, root } = await heldChain(3);
  const first = fresh();
  await confirmKeyChanges(first, capsAt(first, "20"), realDeps(root, epochs, {}));
  assert.deepEqual(ageHistoryFor(first).map((entry) => entry.epoch_revision), ["0", "1", "2"]);
  // The same local name on another server / team, or after a rename: a new configuration object.
  const rebound = { ...fresh(), server_instance_id: "018f3f7e-0000-7000-8000-0000000000aa", remote_team_id: "018f3f7e-0000-7000-8000-0000000000bb" };
  await activateKeyRotations(rebound);
  assert.deepEqual(ageHistoryFor(rebound).map((entry) => entry.epoch_revision), ["0"]);
  const { readdir } = await import("node:fs/promises");
  assert.equal((await readdir(join(root, "teams", "demo"))).some((name) => name.includes("chain-only")), false);
});

test("an unreadable stored row leaves the owed state when it is evaluated with the sync configured: it cannot keep a computer from sending", async () => {
  const { config, recipientA } = await twoEpochs({ inForce: false });
  const unknown = sealEnvelope({ type: "sync_seal", envelope_v: 1, max_blob_bytes: 1048576, wire_id: manifest.binding.wire_id,
    team_id: TEAM, protocol_version: 1, projection: manifest.canonical_message,
    cipher: "age-v1", key_id: "key-nobody-holds", recipients: [recipientA] });
  const row = await evaluatePull(config, capabilitiesFor(config), { server_seq: "7", id: manifest.binding.wire_id,
    server_received_at: "2026-07-20T13:05:00.000000Z", envelope: unknown });
  // Not the state the catch-up asks about ("unsupported_cipher" / "age-v1 is not configured"): the scope empties.
  assert.notEqual(row.status === "unsupported_cipher" && row.reason === "age-v1 is not configured", true);
});

test("catch-up through the real cycle: a slow reprocess finishes BEFORE the first prepare (seal); a failing one seals nothing and the next cycle does", async () => {
  const { config } = await twoEpochs({ inForce: true });
  const order = [];
  const candidatePage = [{ type: "sync_state", driver_generation: "018f3f7e-0000-7000-8000-000000000099", transport_cursor: "0" },
    { type: "sync_reprocess_candidate", server_seq: "4", id: "550e8400-e29b-41d4-a716-446655440997", server_received_at: "2026-01-01T00:00:00Z", envelope: {}, prior_status: "unsupported_cipher" },
    { type: "sync_reprocess_page", next_after: null, has_more: false }];
  let failFirst = true;
  const run = async () => {
    await useRoot();
    await cycle(config, { pushLimit: 100, pullLimit: 1000 }, {
      healthCall: async () => ({ server_instance_id: config.server_instance_id, team_id: config.remote_team_id }),
      requestCall: async (_c, path, init) => {
        if (path === "/v1/capabilities") return capabilitiesFor(config, { currentSeq: "0", boundary: "1" });
        if (path === "/v1/messages" && init?.method === "POST") { order.push("post"); return { acks: [] }; }
        if (path.startsWith("/v1/messages?after=")) return { messages: [], next_after: "0", has_more: false };
        throw new Error(`unexpected request ${path}`);
      },
      driverCall: async (operation, _c, input) => {
        if (operation === "capabilities") return STATED_CAPABILITIES;
        if (operation === "reprocess") return config.age_v1_catch_up_done ? EMPTY_REPROCESS : candidatePage;
        // A prepare that may seal NEW rows carries allow_new: the one that must wait for the catch-up.
        if (operation === "prepare") { order.push(input[0].allow_new ? "prepare-may-seal" : "prepare-no-seal"); return [{ type: "sync_state", driver_generation: "018f3f7e-0000-7000-8000-000000000099", transport_cursor: "0", behind: false }]; }
        if (operation === "reconcile") return [{ type: "sync_reconcile_result" }];
        if (operation === "apply") return [{ type: "sync_apply_result", transport_cursor: "0", corrupt_count: 0 }];
        throw new Error(`unexpected driver op ${operation}`);
      },
      reprocessCall: async () => {
        order.push("reprocess-start");
        await new Promise((resolve) => setTimeout(resolve, 60));
        if (failFirst) { failFirst = false; order.push("reprocess-fail"); throw new Error("database is locked"); }
        order.push("reprocess-end");
        return { blocking_remaining: false };
      },
      rosterDriverCall: async () => [],
      evaluateCall: async () => ({ status: "imported" }),
      activateKeyRotationsCall: async () => {},
      confirmKeyChangesCall: async () => {},
      logApplyCall: async () => {},
      eventCall: async () => {},
      readStateCycleCall: async () => {},
    });
  };
  await run();
  assert.equal(order.includes("prepare-may-seal"), false, "allowed to seal while the catch-up had failed: " + order.join(","));
  await run();
  assert.ok(order.indexOf("reprocess-end") !== -1 && order.indexOf("prepare-may-seal") > order.indexOf("reprocess-end"),
    "the first prepare came before the slow reprocess ended: " + order.join(","));
});

test("catch-up: a storage driver that does not state the scope cannot tell: sending goes on as before, said once; a driver that states it and fails still holds the sealing", async () => {
  const { config } = await twoEpochs({ inForce: false });
  const events = [];
  const asked = [];
  const outsideDriver = async (operation) => {
    asked.push(operation);
    if (operation === "capabilities") return [{ type: "sync_driver_capabilities", capabilities: ["stage1-sync"] }];
    throw new Error("an old driver refuses the unknown scope");
  };
  const deps = { driverCall: outsideDriver, reprocessCall: async () => { throw new Error("must not run"); },
    activateKeyRotationsCall: async () => {}, eventCall: async (name) => { events.push(name); } };
  assert.deepEqual(await catchUpStoredRows(config, deps), { ok: true });
  assert.deepEqual(await catchUpStoredRows(config, deps), { ok: true });
  assert.deepEqual(events, ["catch-up.unavailable"], "said once");
  assert.deepEqual(asked, ["capabilities"], "the scope was never asked of a driver that does not state it");
  // A driver that states the scope and then fails the look is a real failure.
  const { config: stated } = await twoEpochs({ inForce: false });
  const failing = { ...deps, driverCall: async (operation) => {
    if (operation === "capabilities") return STATED_CAPABILITIES;
    throw new Error("database is locked");
  } };
  assert.equal((await catchUpStoredRows(stated, failing)).ok, false);
});
