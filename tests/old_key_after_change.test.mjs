// Failing tests for the design "old-key message and the start from a snapshot"
// (a read before sealing, a2 hold while a newer key is not in force, and the
// two different reasons for refusing an envelope). They describe the intended
// behaviour and fail on the current code; the product change makes them pass.
import { isolateTerminalEnv } from "./fixture-env.mjs";
isolateTerminalEnv();

import assert from "node:assert/strict";
import { execFileSync } from "node:child_process";
import { mkdtemp, readFile, writeFile } from "node:fs/promises";
import { tmpdir } from "node:os";
import { join } from "node:path";
import test from "node:test";
import { cycle, evaluatePull, selectWriteProfile } from "../scripts/internal/remote-sync.mjs";
import { sealEnvelope } from "../scripts/internal/sync-cipher.mjs";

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
    driverCall: async (operation) => {
      // This computer's cursor is 0; the server says it is at 9.
      if (operation === "prepare") return [
        { type: "sync_state", driver_generation: "018f3f7e-0000-7000-8000-000000000099", transport_cursor: "0" },
        { type: "sync_push_candidate", local_position: "1", id: wire,
          envelope: { v: 1, cipher: "age-v1", key_id: "key-b", blob: "e30=" } }];
      if (operation === "reconcile") return [{ type: "sync_reconcile_result" }];
      if (operation === "apply") return [{ type: "sync_apply_result", transport_cursor: "9", corrupt_count: 0 }];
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
