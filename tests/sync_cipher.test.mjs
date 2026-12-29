// A fixture never inherits the developer's terminal or agent session (#2046):
// every child of this file starts outside any pane, with self-naming off.
import { isolateTerminalEnv } from "./fixture-env.mjs";
isolateTerminalEnv();

import assert from "node:assert/strict";
import { chmod, mkdtemp, readFile, rm, writeFile } from "node:fs/promises";
import { tmpdir } from "node:os";
import { join } from "node:path";
import test from "node:test";
import { spawn, spawnSync } from "node:child_process";
import { fileURLToPath } from "node:url";
import { evaluatePull } from "../scripts/internal/remote-sync.mjs";
import { nativeAgeIdentity, openEnvelope, openRosterSnapshot, sealEnvelope,
  sealRosterSnapshot, validateAgeHeader } from "../scripts/internal/sync-cipher.mjs";

const manifest = JSON.parse(await readFile(
  new URL("../docs/spec/vectors/age-v1-vectors.json", import.meta.url), "utf8"));
const rustGrease = JSON.parse(await readFile(
  new URL("../docs/spec/vectors/age-v1-rust-grease.json", import.meta.url), "utf8"));
const byName = new Map(manifest.vectors.map((vector) => [vector.name, vector]));

test("native age deadlines are retryable operation failures for both reading and sealing", { skip: process.platform === "win32" }, async () => {
  const scratch = await mkdtemp(join(tmpdir(), "agmsg-age-deadline-"));
  const fake = join(scratch, "age");
  const identity = join(scratch, "identity");
  await writeFile(fake, `#!/bin/sh\nexec "${process.execPath}" -e 'setInterval(()=>{},1000)'\n`);
  await chmod(fake, 0o700);
  await writeFile(identity, `${manifest.recipient_sets.team_a.identity}\n`, { mode: 0o600 });
  const previousBin = process.env.AGMSG_AGE_BIN, previousImpl = process.env.AGMSG_AGE_IMPL;
  const vector = manifest.vectors.find(v => v.expected_state === "importable" && v.identity === "team_a" && !v.binding_override);
  assert.ok(vector);
  const config = {
    local_team: "demo", protocol_version: 1, remote_team_id: manifest.binding.team_id,
    cipher_profile: "age-v1",
    local_security_history: [{ local_security_revision: "0", effective_from_seq: "1", minimum_security_mode: "e2ee-required" }],
    age_v1: { epoch_snapshot: { history: [{ epoch_revision: "0", effective_from_seq: "1",
      cipher: "age-v1", key_id: manifest.binding.key_id, recipients: [manifest.recipient_sets.team_a.recipient] }] },
      identity_files: { [manifest.binding.key_id]: identity } },
  };
  const message = { server_seq: "1", id: manifest.binding.wire_id,
    server_received_at: "2026-07-20T06:30:01.000000Z", envelope: resolveEnvelope(vector) };
  const seal = { type: "sync_seal", envelope_v: 1, max_blob_bytes: 1_048_576,
    wire_id: manifest.binding.wire_id, team_id: manifest.binding.team_id, protocol_version: 1,
    projection: manifest.canonical_message, cipher: "age-v1", key_id: manifest.binding.key_id,
    recipients: [manifest.recipient_sets.team_a.recipient] };
  const timeout = error => error.code === "age-timeout" && error.retryable === true && error.state === undefined && error.row !== true;
  try {
    process.env.AGMSG_AGE_BIN = fake; process.env.AGMSG_AGE_IMPL = "binary";
    // Both real age children run together. Evaluation must reject the whole
    // operation, never return a quarantine verdict that can advance a cursor.
    const reading = assert.rejects(evaluatePull(config, capabilities(config, "age-v1"), message), timeout);
    // Let the async reader spawn before blocking this thread on sealing.
    await new Promise(resolve => setTimeout(resolve, 100));
    assert.throws(() => sealEnvelope(seal), timeout);
    await reading;
    process.env.AGMSG_AGE_IMPL = "js";
    assert.equal((await evaluatePull(config, capabilities(config, "age-v1"), message)).status, "importable");
    assert.equal(sealEnvelope(seal).cipher, "age-v1", "the same pending message seals on retry");
  } finally {
    if (previousBin === undefined) delete process.env.AGMSG_AGE_BIN; else process.env.AGMSG_AGE_BIN = previousBin;
    if (previousImpl === undefined) delete process.env.AGMSG_AGE_IMPL; else process.env.AGMSG_AGE_IMPL = previousImpl;
  }
});

function resolveEnvelope(vector) {
  const source = vector.envelope_from ? byName.get(vector.envelope_from) : vector;
  return { ...source.envelope, ...(vector.envelope_override || {}) };
}

function capabilities(config, cipher) {
  return {
    protocol_version: 1,
    server_instance_id: config.server_instance_id,
    team_id: config.remote_team_id,
    min_available_seq: "0",
    current_seq: "1",
    next_sequence_boundary: "2",
    accepted_envelope_versions: [1],
    write_allowed_ciphers: [cipher],
    policy_revision: "0",
    effective_from_seq: "1",
    max_blob_bytes: "1048576",
    policy_history: [{ policy_revision: "0", effective_from_seq: "1",
      accepted_envelope_versions: [1], write_allowed_ciphers: [cipher] }],
  };
}

test("age-v1 shared vectors preserve every pinned quarantine state", async () => {
  const scratch = await mkdtemp(join(tmpdir(), "agmsg-age-v1-contract-"));
  try {
    const identityPaths = {};
    for (const [name, recipientSet] of Object.entries(manifest.recipient_sets)) {
      const path = join(scratch, `${name}.identity`);
      await writeFile(path, `${recipientSet.identity}\n`, { mode: 0o600 });
      identityPaths[name] = path;
    }
    for (const vector of manifest.vectors) {
      const envelope = resolveEnvelope(vector);
      const trustedKeyId = vector.trusted_epoch_key_id || manifest.binding.key_id;
      const config = {
        local_team: "demo",
        server_instance_id: "018f3f7e-0000-7000-8000-000000000000",
        remote_team_id: vector.binding_override?.team_id || manifest.binding.team_id,
        protocol_version: vector.binding_override?.protocol_version || manifest.binding.protocol_version,
        cipher_profile: "age-v1",
        local_security_history: [{ local_security_revision: "0", effective_from_seq: "1",
          minimum_security_mode: "e2ee-required" }],
        age_v1: {
          epoch_snapshot: { history: [{ epoch_revision: "0", effective_from_seq: "1",
            cipher: "age-v1", key_id: trustedKeyId,
            recipients: [manifest.recipient_sets.team_a.recipient] }] },
          identity_files: { [trustedKeyId]: identityPaths[vector.identity] },
        },
      };
      const message = {
        server_seq: "1",
        id: vector.binding_override?.wire_id || manifest.binding.wire_id,
        server_received_at: "2026-07-20T06:30:01.000000Z",
        envelope,
      };
      const result = await evaluatePull(config, capabilities(config, envelope.cipher), message);
      assert.equal(result.status, vector.expected_state, vector.name);
      if (result.status === "importable") assert.deepEqual(result.projection, manifest.canonical_message);
      else assert.equal(result.projection, undefined, vector.name);
    }
  } finally {
    await rm(scratch, { recursive: true });
  }
});

test("none and age-v1 profiles share one seal/open registry", async () => {
  const base = {
    type: "sync_seal",
    envelope_v: 1,
    max_blob_bytes: 1_048_576,
    wire_id: manifest.binding.wire_id,
    team_id: manifest.binding.team_id,
    protocol_version: 1,
    projection: manifest.canonical_message,
  };
  const none = sealEnvelope({ ...base, cipher: "none", key_id: null, recipients: [] });
  assert.deepEqual(await openEnvelope({ envelope: none, max_blob_bytes: 1_048_576 }), manifest.canonical_message);

  const scratch = await mkdtemp(join(tmpdir(), "agmsg-age-v1-roundtrip-"));
  try {
    const identity = join(scratch, "identity");
    await writeFile(identity, `${manifest.recipient_sets.team_a.identity}\n`, { mode: 0o600 });
    const age = sealEnvelope({ ...base, cipher: "age-v1", key_id: manifest.binding.key_id,
      recipients: [manifest.recipient_sets.team_a.recipient] });
    assert.deepEqual(await openEnvelope({ envelope: age, protocol_version: 1,
      team_id: base.team_id, wire_id: base.wire_id, identity_file: identity,
      expected_recipients: [manifest.recipient_sets.team_a.recipient],
      max_blob_bytes: 1_048_576 }), manifest.canonical_message);
  } finally {
    await rm(scratch, { recursive: true });
  }
});

test("a missing age binary is reported as missing, not as an unsupported cipher", () => {
  // Before #1487 this threw "age executable is unavailable" -- true, but
  // reading as "this cipher is not supported", and silent about where `age`
  // was even looked for.
  const base = {
    type: "sync_seal", envelope_v: 1, cipher: "age-v1", key_id: manifest.binding.key_id,
    max_blob_bytes: 1_048_576, wire_id: manifest.binding.wire_id,
    team_id: manifest.binding.team_id, protocol_version: 1,
    projection: manifest.canonical_message,
    recipients: [manifest.recipient_sets.team_a.recipient],
  };
  const originalAgeBin = process.env.AGMSG_AGE_BIN;
  const missing = "/nonexistent/agmsg-test-age-binary";
  try {
    process.env.AGMSG_AGE_BIN = missing;
    assert.throws(() => sealEnvelope(base), (error) =>
      error.state === "unsupported_cipher" &&
      error.message.includes(missing) &&
      /PATH|AGMSG_AGE_BIN/u.test(error.message));
  } finally {
    if (originalAgeBin === undefined) delete process.env.AGMSG_AGE_BIN;
    else process.env.AGMSG_AGE_BIN = originalAgeBin;
  }
});

test("legacy messages remain discriminator-free while roster mutations use kind", async () => {
  const base = {
    type: "sync_seal",
    envelope_v: 1,
    cipher: "none",
    key_id: null,
    recipients: [],
    max_blob_bytes: 1_048_576,
    wire_id: manifest.binding.wire_id,
    team_id: manifest.binding.team_id,
    protocol_version: 1,
  };
  const legacy = sealEnvelope({ ...base, projection: manifest.canonical_message });
  const legacyPlaintext = Buffer.from(legacy.blob, "base64").toString("utf8");
  assert.equal(legacyPlaintext, JSON.stringify(manifest.canonical_message));
  assert.equal(JSON.parse(legacyPlaintext).kind, undefined);

  const roster = {
    kind: "member_renamed",
    mutation_id: "018f3f7e-0000-7000-8000-000000000010",
    member_id: "018f3f7e-0000-7000-8000-000000000011",
    from: "alice",
    to: "carol",
    occurred_at: "2026-07-28T23:00:00.000000Z",
  };
  const rosterEnvelope = sealEnvelope({
    ...base,
    wire_id: "550e8400-e29b-41d4-a716-446655440001",
    projection: roster,
  });
  assert.deepEqual(await openEnvelope({
    envelope: rosterEnvelope,
    max_blob_bytes: 1_048_576,
  }), roster);

  const rotation = {
    kind: "key_rotated",
    mutation_id: "018f3f7e-0000-7000-8000-000000000012",
    epoch: "1",
    key_id: "epoch-20260729010000-abcd",
    fingerprint: "a".repeat(64),
    occurred_at: "2026-07-29T01:00:00.000000Z",
  };
  const rotationEnvelope = sealEnvelope({
    ...base,
    wire_id: "550e8400-e29b-41d4-a716-446655440002",
    projection: rotation,
  });
  assert.deepEqual(await openEnvelope({
    envelope: rotationEnvelope,
    max_blob_bytes: 1_048_576,
  }), rotation);
  assert.equal(Buffer.from(rotationEnvelope.blob, "base64").toString("utf8").includes("age1"), false);
});

test("a roster snapshot round-trips sealed and unsealed, and its fields are closed and sorted", async () => {
  const base = {
    type: "sync_seal",
    envelope_v: 1,
    cipher: "none",
    key_id: null,
    recipients: [],
    max_blob_bytes: 1_048_576,
    wire_id: "550e8400-e29b-41d4-a716-446655440004",
    team_id: manifest.binding.team_id,
    protocol_version: 1,
  };
  const snapshot = {
    kind: "roster_snapshot",
    epoch: "1",
    sequence: "42",
    members: [
      { member_id: "018f3f7e-0000-7000-8000-000000000001", name: "alice" },
      { member_id: "018f3f7e-0000-7000-8000-000000000002", name: "bob" },
    ],
  };
  const sealed = sealEnvelope({ ...base, projection: snapshot });
  assert.deepEqual(await openEnvelope({ envelope: sealed, max_blob_bytes: 1_048_576 }), snapshot);

  // Plaintext teams carry the same projection unsealed, exactly as messages do today.
  const plainBlob = Buffer.from(JSON.stringify(snapshot), "utf8").toString("base64");
  assert.deepEqual(
    await openEnvelope({ envelope: { ...sealed, blob: plainBlob, cipher: "none" }, max_blob_bytes: 1_048_576 }),
    snapshot,
  );

  const unknownField = { ...snapshot, extra: "nope" };
  assert.throws(() => sealEnvelope({ ...base, projection: unknownField }));

  const unknownMemberField = {
    ...snapshot,
    members: [{ ...snapshot.members[0], extra: "nope" }],
  };
  assert.throws(() => sealEnvelope({ ...base, projection: unknownMemberField }));

  const unsorted = { ...snapshot, members: [snapshot.members[1], snapshot.members[0]] };
  assert.throws(() => sealEnvelope({ ...base, projection: unsorted }));

  const duplicate = { ...snapshot, members: [snapshot.members[0], snapshot.members[0]] };
  assert.throws(() => sealEnvelope({ ...base, projection: duplicate }));
});

test("a roster snapshot blob binds to its exact team/epoch/sequence slot", async () => {
  const snapshot = {
    kind: "roster_snapshot",
    epoch: "1",
    sequence: "42",
    members: [{ member_id: "018f3f7e-0000-7000-8000-000000000001", name: "alice" }],
  };
  const common = {
    teamId: manifest.binding.team_id, epoch: "1", sequence: "42",
    maxBlobBytes: 1_048_576, protocolVersion: 1, projection: snapshot,
  };

  // Plaintext ("none") has no cryptographic binding at all -- same as an
  // ordinary unsealed message -- so the wire_id/epoch/sequence recomputation
  // only matters, and is only tested, under age-v1 below.
  const plainBlob = sealRosterSnapshot({ ...common, cipher: "none" });
  assert.deepEqual(
    await openRosterSnapshot({ teamId: manifest.binding.team_id, epoch: "1", sequence: "42",
      blob: plainBlob, protocolVersion: 1, maxBlobBytes: 1_048_576 }),
    snapshot,
  );

  const ageBlob = sealRosterSnapshot({ ...common, cipher: "age-v1",
    keyId: manifest.recipient_sets.team_a.key_id ?? "epoch-1",
    recipients: [manifest.recipient_sets.team_a.recipient] });
  const identityFile = join(await mkdtemp(join(tmpdir(), "agmsg-roster-snapshot-")), "identity");
  await writeFile(identityFile, `${manifest.recipient_sets.team_a.identity}\n`, { mode: 0o600 });
  assert.deepEqual(
    await openRosterSnapshot({ teamId: manifest.binding.team_id, epoch: "1", sequence: "42",
      blob: ageBlob, protocolVersion: 1, maxBlobBytes: 1_048_576, identityFile,
      expectedRecipients: [manifest.recipient_sets.team_a.recipient] }),
    snapshot,
  );
  await assert.rejects(openRosterSnapshot({ teamId: manifest.binding.team_id, epoch: "1",
    sequence: "43", blob: ageBlob, protocolVersion: 1, maxBlobBytes: 1_048_576, identityFile,
    expectedRecipients: [manifest.recipient_sets.team_a.recipient] }));
  await assert.rejects(openRosterSnapshot({ teamId: manifest.binding.team_id, epoch: "2",
    sequence: "42", blob: ageBlob, protocolVersion: 1, maxBlobBytes: 1_048_576, identityFile,
    expectedRecipients: [manifest.recipient_sets.team_a.recipient] }));
  await assert.rejects(openRosterSnapshot({ teamId: "018f3f7e-0000-7000-8000-00000000ffff",
    epoch: "1", sequence: "42", blob: ageBlob, protocolVersion: 1, maxBlobBytes: 1_048_576, identityFile,
    expectedRecipients: [manifest.recipient_sets.team_a.recipient] }));
});

test("a late concurrent rotation may use the preceding key but ordinary data may not", async () => {
  const scratch = await mkdtemp(join(tmpdir(), "agmsg-age-rotation-race-"));
  const oldIdentity = join(scratch, "old.identity");
  const newIdentity = join(scratch, "new.identity");
  await writeFile(oldIdentity, `${manifest.recipient_sets.team_a.identity}\n`, { mode: 0o600 });
  await writeFile(newIdentity, `${manifest.recipient_sets.team_b.identity}\n`, { mode: 0o600 });
  const oldKeyId = "epoch-old";
  const newKeyId = "epoch-winner";
  const rotation = {
    kind: "key_rotated",
    mutation_id: "018f3f7e-0000-7000-8000-000000000013",
    epoch: "1",
    key_id: "epoch-loser",
    fingerprint: "b".repeat(64),
    occurred_at: "2026-07-29T01:00:00.000000Z",
  };
  const wireId = "550e8400-e29b-41d4-a716-446655440003";
  const rotationEnvelope = sealEnvelope({
    type: "sync_seal",
    envelope_v: 1,
    max_blob_bytes: 1_048_576,
    wire_id: wireId,
    team_id: manifest.binding.team_id,
    protocol_version: 1,
    cipher: "age-v1",
    key_id: oldKeyId,
    recipients: [manifest.recipient_sets.team_a.recipient],
    projection: rotation,
  });
  const raceConfig = {
    local_team: "demo",
    server_instance_id: "018f3f7e-0000-7000-8000-000000000000",
    remote_team_id: manifest.binding.team_id,
    protocol_version: 1,
    cipher_profile: "age-v1",
    local_security_history: [{ local_security_revision: "0", effective_from_seq: "1",
      minimum_security_mode: "e2ee-required" }],
    age_v1: {
      epoch_snapshot: { history: [{
        epoch_revision: "0", effective_from_seq: "1", cipher: "age-v1",
        key_id: oldKeyId, recipients: [manifest.recipient_sets.team_a.recipient],
      }] },
      identity_files: { [oldKeyId]: oldIdentity, [newKeyId]: newIdentity },
    },
    age_v1_runtime_history: [{
      epoch_revision: "1", effective_from_seq: "2", cipher: "age-v1",
      key_id: newKeyId, recipients: [manifest.recipient_sets.team_b.recipient],
    }],
  };
  try {
    const accepted = await evaluatePull(raceConfig, capabilities(raceConfig, "age-v1"), {
      server_seq: "2",
      id: wireId,
      server_received_at: "2026-07-29T01:00:01.000000Z",
      envelope: rotationEnvelope,
    });
    assert.equal(accepted.status, "importable");
    assert.deepEqual(accepted.projection, rotation);

    raceConfig.age_v1.identity_files["epoch-current"] = newIdentity;
    raceConfig.age_v1_runtime_history.push({
      epoch_revision: "2", effective_from_seq: "3", cipher: "age-v1",
      key_id: "epoch-current", recipients: [manifest.recipient_sets.team_b.recipient],
    });
    const stale = await evaluatePull(raceConfig, capabilities(raceConfig, "age-v1"), {
      server_seq: "3",
      id: wireId,
      server_received_at: "2026-07-29T01:00:02.000000Z",
      envelope: rotationEnvelope,
    });
    assert.equal(stale.status, "policy_violation");

    const messageId = "550e8400-e29b-41d4-a716-446655440004";
    const oldKeyMessage = sealEnvelope({
      type: "sync_seal",
      envelope_v: 1,
      max_blob_bytes: 1_048_576,
      wire_id: messageId,
      team_id: manifest.binding.team_id,
      protocol_version: 1,
      cipher: "age-v1",
      key_id: oldKeyId,
      recipients: [manifest.recipient_sets.team_a.recipient],
      projection: manifest.canonical_message,
    });
    const rejected = await evaluatePull(raceConfig, capabilities(raceConfig, "age-v1"), {
      server_seq: "2",
      id: messageId,
      server_received_at: "2026-07-29T01:00:01.000000Z",
      envelope: oldKeyMessage,
    });
    assert.equal(rejected.status, "policy_violation");
  } finally {
    await rm(scratch, { recursive: true });
  }
});

test("age-v1 accepts only native X25519 identity files", () => {
  const teamA = nativeAgeIdentity(Buffer.from(`${manifest.recipient_sets.team_a.identity}\n`));
  assert.equal(teamA.recipient, manifest.recipient_sets.team_a.recipient);
  assert.throws(() => nativeAgeIdentity(Buffer.from("AGE-PLUGIN-EXAMPLE-1COMMAND\n")),
    /native X25519/u);
  assert.throws(() => nativeAgeIdentity(Buffer.from("-----BEGIN AGE ENCRYPTED FILE-----\nfixture\n")),
    /native (?:X25519|key)/u);
});

test("age-v1 recipient stanza count must match the effective manifest", async () => {
  const scratch = await mkdtemp(join(tmpdir(), "agmsg-age-v1-stanzas-"));
  try {
    const identity = join(scratch, "identity");
    await writeFile(identity, `${manifest.recipient_sets.team_a.identity}\n`, { mode: 0o600 });
    const base = { type: "sync_seal", envelope_v: 1, cipher: "age-v1", key_id: "epoch-1",
      max_blob_bytes: 1_048_576, wire_id: manifest.binding.wire_id,
      team_id: manifest.binding.team_id, protocol_version: 1,
      projection: manifest.canonical_message };
    const one = sealEnvelope({ ...base, recipients: [manifest.recipient_sets.team_a.recipient] });
    const two = sealEnvelope({ ...base, recipients: [manifest.recipient_sets.team_a.recipient,
      manifest.recipient_sets.team_b.recipient] });
    await assert.rejects(openEnvelope({ envelope: one, protocol_version: 1,
      team_id: base.team_id, wire_id: base.wire_id, identity_file: identity,
      expected_recipients: [manifest.recipient_sets.team_a.recipient,
        manifest.recipient_sets.team_b.recipient], max_blob_bytes: 1_048_576 }),
    (error) => error.state === "authentication_failed");
    await assert.rejects(openEnvelope({ envelope: two, protocol_version: 1,
      team_id: base.team_id, wire_id: base.wire_id, identity_file: identity,
      expected_recipients: [manifest.recipient_sets.team_a.recipient], max_blob_bytes: 1_048_576 }),
    (error) => error.state === "authentication_failed");
  } finally {
    await rm(scratch, { recursive: true });
  }
});

test("age-v1 ignores bounded GREASE stanzas without weakening X25519 count", () => {
  const header = (...lines) => Buffer.concat([
    Buffer.from(`${lines.join("\n")}\n`, "ascii"), Buffer.from([0xde, 0xad, 0xbe, 0xef]),
  ]);
  const x25519 = [
    "-> X25519 UHwSYuqz0nETnk0k8pTzWX5dUSwX32+mdzrgiooZ5FM",
    "fHRC1X2S0nMkexfGaMYo7k1WeRjMXouDB6VI1ERX1ho",
  ];
  const grease = ["-> test-grease ext", "ZmFrZS13cmFwcGVkLWZpbGUta2V5"];
  const footer = "--- 1D+zVTAq2TisMsHnBKk0agnk0N0xNzkdHc07l8O8we0";
  assert.deepEqual(validateAgeHeader(header("age-encryption.org/v1", ...grease,
    ...x25519, footer)), { totalStanzaCount: 2, x25519StanzaCount: 1 });
  assert.throws(() => validateAgeHeader(header("age-encryption.org/v1", ...grease, footer)),
    /footer/u);
  const excessive = Array.from({ length: 513 }, () => [
    "-> x-grease", "",
  ]).flat();
  assert.throws(() => validateAgeHeader(header("age-encryption.org/v1", ...x25519,
    ...excessive, footer)), /total stanza limit/u);
  assert.throws(() => validateAgeHeader(header("age-encryption.org/v1", ...x25519,
    `-> x-grease ${"a".repeat(4090)}`, "", footer)), /incomplete/u);
  const largeHeader = Array.from({ length: 400 }, () => [
    "-> abcdefgh-grease abcdefgh abcdefgh abcdefgh abcdefgh",
    "A".repeat(64), "A".repeat(64), "A".repeat(6),
  ]).flat();
  assert.throws(() => validateAgeHeader(header("age-encryption.org/v1", ...x25519,
    ...largeHeader, footer)), /size limit/u);
});

test("age-v1 opens the Rust age 0.12.1 GREASE interoperability fixture", async () => {
  const scratch = await mkdtemp(join(tmpdir(), "agmsg-age-v1-rust-grease-"));
  try {
    const identity = join(scratch, "identity");
    await writeFile(identity, `${manifest.recipient_sets.team_a.identity}\n`, { mode: 0o600 });
    assert.deepEqual(validateAgeHeader(Buffer.from(rustGrease.envelope.blob, "base64")), {
      totalStanzaCount: rustGrease.total_stanza_count,
      x25519StanzaCount: rustGrease.x25519_stanza_count,
    });
    assert.deepEqual(await openEnvelope({ envelope: rustGrease.envelope,
      protocol_version: 1, team_id: manifest.binding.team_id,
      wire_id: manifest.binding.wire_id, identity_file: identity,
      expected_recipients: [manifest.recipient_sets.team_a.recipient],
      max_blob_bytes: 1_048_576 }), manifest.canonical_message);
  } finally {
    await rm(scratch, { recursive: true });
  }
});

test("age-v1 rejects active non-X25519 stanzas before spawning the decryptor", async () => {
  const scratch = await mkdtemp(join(tmpdir(), "agmsg-age-v1-active-stanza-"));
  const originalAgeBin = process.env.AGMSG_AGE_BIN;
  const originalMarker = process.env.AGMSG_AGE_SPAWN_MARKER;
  try {
    const identity = join(scratch, "identity");
    const fakeAge = join(scratch, "fake-age");
    const marker = join(scratch, "spawned");
    await writeFile(identity, `${manifest.recipient_sets.team_a.identity}\n`, { mode: 0o600 });
    await writeFile(fakeAge, "#!/bin/sh\nprintf invoked > \"$AGMSG_AGE_SPAWN_MARKER\"\nexit 99\n",
      { mode: 0o700 });
    process.env.AGMSG_AGE_BIN = fakeAge;
    process.env.AGMSG_AGE_SPAWN_MARKER = marker;
    const active = ["scrypt salt 10", "ssh-rsa key", "ssh-ed25519 key",
      "plugin-example data", "plugin-x-grease data", "future-recipient data"];
    for (const stanza of active) {
      const bytes = Buffer.concat([Buffer.from([
        "age-encryption.org/v1",
        "-> X25519 UHwSYuqz0nETnk0k8pTzWX5dUSwX32+mdzrgiooZ5FM",
        "fHRC1X2S0nMkexfGaMYo7k1WeRjMXouDB6VI1ERX1ho",
        `-> ${stanza}`,
        "YQ",
        "--- 1D+zVTAq2TisMsHnBKk0agnk0N0xNzkdHc07l8O8we0",
        "",
      ].join("\n"), "ascii"), Buffer.from([0xde, 0xad, 0xbe, 0xef])]);
      await assert.rejects(openEnvelope({
        envelope: { ...rustGrease.envelope, blob: bytes.toString("base64") },
        protocol_version: 1, team_id: manifest.binding.team_id,
        wire_id: manifest.binding.wire_id, identity_file: identity,
        expected_recipients: [manifest.recipient_sets.team_a.recipient],
        max_blob_bytes: 1_048_576,
      }), (error) => error.state === "malformed");
      await assert.rejects(readFile(marker), (error) => error.code === "ENOENT");
    }
  } finally {
    if (originalAgeBin === undefined) delete process.env.AGMSG_AGE_BIN;
    else process.env.AGMSG_AGE_BIN = originalAgeBin;
    if (originalMarker === undefined) delete process.env.AGMSG_AGE_SPAWN_MARKER;
    else process.env.AGMSG_AGE_SPAWN_MARKER = originalMarker;
    await rm(scratch, { recursive: true });
  }
});

test("age-v1 rejects noncanonical GREASE base64 before spawning the decryptor", async () => {
  const scratch = await mkdtemp(join(tmpdir(), "agmsg-age-v1-grease-base64-"));
  const originalAgeBin = process.env.AGMSG_AGE_BIN;
  const originalMarker = process.env.AGMSG_AGE_SPAWN_MARKER;
  try {
    const identity = join(scratch, "identity");
    const fakeAge = join(scratch, "fake-age");
    const marker = join(scratch, "spawned");
    await writeFile(identity, `${manifest.recipient_sets.team_a.identity}\n`, { mode: 0o600 });
    await writeFile(fakeAge, "#!/bin/sh\nprintf invoked > \"$AGMSG_AGE_SPAWN_MARKER\"\nexit 99\n",
      { mode: 0o700 });
    process.env.AGMSG_AGE_BIN = fakeAge;
    process.env.AGMSG_AGE_SPAWN_MARKER = marker;
    for (const body of ["AB", "AAB"]) {
      const bytes = Buffer.concat([Buffer.from([
        "age-encryption.org/v1",
        "-> x-grease",
        body,
        "-> X25519 UHwSYuqz0nETnk0k8pTzWX5dUSwX32+mdzrgiooZ5FM",
        "fHRC1X2S0nMkexfGaMYo7k1WeRjMXouDB6VI1ERX1ho",
        "--- 1D+zVTAq2TisMsHnBKk0agnk0N0xNzkdHc07l8O8we0",
        "",
      ].join("\n"), "ascii"), Buffer.from([0xde, 0xad, 0xbe, 0xef])]);
      await assert.rejects(openEnvelope({
        envelope: { ...rustGrease.envelope, blob: bytes.toString("base64") },
        protocol_version: 1, team_id: manifest.binding.team_id,
        wire_id: manifest.binding.wire_id, identity_file: identity,
        expected_recipients: [manifest.recipient_sets.team_a.recipient],
        max_blob_bytes: 1_048_576,
      }), (error) => error.state === "malformed" && /canonical base64/u.test(error.message));
      await assert.rejects(readFile(marker), (error) => error.code === "ENOENT");
    }
  } finally {
    if (originalAgeBin === undefined) delete process.env.AGMSG_AGE_BIN;
    else process.env.AGMSG_AGE_BIN = originalAgeBin;
    if (originalMarker === undefined) delete process.env.AGMSG_AGE_SPAWN_MARKER;
    else process.env.AGMSG_AGE_SPAWN_MARKER = originalMarker;
    await rm(scratch, { recursive: true });
  }
});

test("age-v1 rejects trailing bytes and concatenated age files", async () => {
  const scratch = await mkdtemp(join(tmpdir(), "agmsg-age-v1-trailing-"));
  try {
    const identity = join(scratch, "identity");
    await writeFile(identity, `${manifest.recipient_sets.team_a.identity}\n`, { mode: 0o600 });
    const source = byName.get("valid").envelope;
    const ageFile = Buffer.from(source.blob, "base64");
    for (const bytes of [Buffer.concat([ageFile, Buffer.from([0])]), Buffer.concat([ageFile, ageFile])]) {
      await assert.rejects(openEnvelope({ envelope: { ...source, blob: bytes.toString("base64") },
        protocol_version: 1, team_id: manifest.binding.team_id, wire_id: manifest.binding.wire_id,
        identity_file: identity, expected_recipients: [manifest.recipient_sets.team_a.recipient],
        max_blob_bytes: 1_048_576 }), (error) => error.state === "authentication_failed");
    }
  } finally {
    await rm(scratch, { recursive: true });
  }
});

test("canonical plaintext rejects lone surrogates and impossible timestamps", async () => {
  const base = { type: "sync_seal", envelope_v: 1, cipher: "none", key_id: null,
    recipients: [], max_blob_bytes: 1_048_576, wire_id: manifest.binding.wire_id,
    team_id: manifest.binding.team_id, protocol_version: 1,
    projection: manifest.canonical_message };
  assert.throws(() => sealEnvelope({ ...base,
    projection: { ...base.projection, body: "\ud800" } }), /lone surrogate/u);
  assert.throws(() => sealEnvelope({ ...base,
    projection: { ...base.projection, created_at: "2026-99-99T99:99:99.999999Z" } }), /projection/u);
  const invalid = Buffer.from(JSON.stringify({ ...base.projection, body: "\udc00" })).toString("base64");
  await assert.rejects(openEnvelope({ envelope: { v: 1, cipher: "none", key_id: null, blob: invalid },
    max_blob_bytes: 1_048_576 }), (error) => error.state === "malformed");
  assert.doesNotThrow(() => sealEnvelope({ ...base,
    projection: { ...base.projection, created_at: "2028-02-29T23:59:59.999999Z",
      from_agent: "😀".repeat(65) } }));
  assert.throws(() => sealEnvelope({ ...base,
    projection: { ...base.projection, from_agent: "😀".repeat(129) } }), /from_agent/u);
});

test("receive tolerates an unknown message field but still rejects a duplicate key", async () => {
  // A future sender may add a field this version does not know about yet.
  // Enters at the real open path (openEnvelope -> openNone -> parseCanonicalProjection),
  // not at the validation helper directly, so this exercises what a peer on
  // the wire actually sees.
  const withUnknownField = Buffer.from(JSON.stringify({
    ...manifest.canonical_message, subject: "future field",
  })).toString("base64");
  const projection = await openEnvelope({
    envelope: { v: 1, cipher: "none", key_id: null, blob: withUnknownField },
    max_blob_bytes: 1_048_576,
  });
  assert.deepEqual(projection, manifest.canonical_message);
  assert.deepEqual(Object.keys(projection).sort(),
    ["body", "created_at", "from_agent", "to_agent"]);

  const withDuplicateKey = Buffer.from(
    '{"body":"one","body":"two","created_at":"2026-07-20T06:30:00.000000Z",' +
    '"from_agent":"leader","to_agent":"worker-1"}',
  ).toString("base64");
  await assert.rejects(openEnvelope({
    envelope: { v: 1, cipher: "none", key_id: null, blob: withDuplicateKey },
    max_blob_bytes: 1_048_576,
  }), (error) => error.state === "malformed");
});

test("seal reads a multi-byte character that straddles a stdin chunk boundary intact", async () => {
  const body = "日本語のメッセージ";
  const request = Buffer.from(JSON.stringify({ type: "sync_seal", envelope_v: 1, cipher: "none", key_id: null,
    recipients: [], max_blob_bytes: 1_048_576, wire_id: "5d8a6f3e-8a3b-4e2a-9d1c-0a1b2c3d4e5f",
    team_id: "018f3f7e-0000-7000-8000-000000000001", protocol_version: 1,
    projection: { body, created_at: "2026-07-27T00:00:00.000000Z", from_agent: "alice", to_agent: "bob" } }));
  const cut = request.indexOf(Buffer.from(body)) + 1;
  const child = spawn(process.execPath, [fileURLToPath(new URL("../scripts/internal/sync-cipher-cli.mjs", import.meta.url)), "seal"],
    { stdio: ["pipe", "pipe", "pipe"] });
  let stdout = "";
  child.stdout.on("data", (chunk) => { stdout += chunk; });
  child.stdin.write(request.subarray(0, cut));
  await new Promise((resolve) => setTimeout(resolve, 50));
  child.stdin.end(request.subarray(cut));
  await new Promise((resolve) => child.on("close", resolve));
  const sealed = JSON.parse(stdout);
  assert.ok(Buffer.from(sealed.blob, "base64").toString("utf8").includes(body));
});

// A message body is data (#1938 follow-up): the receiver's store must end up
// holding the bytes the sender's store held, including a body that is not
// valid UTF-8 (cut mid-character, a stray 0xff). Valid text keeps its
// pre-existing wire form byte for byte; only a body that is not text uses
// `body_b64`, and exactly one of the two ever appears.
const bodyBase = {
  type: "sync_seal", envelope_v: 1, cipher: "none", key_id: null, recipients: [],
  max_blob_bytes: 1_048_576, wire_id: manifest.binding.wire_id,
  team_id: manifest.binding.team_id, protocol_version: 1,
};
const bodyProjection = (body) => ({ created_at: "2026-07-20T13:00:01.000000Z",
  from_agent: "carol", to_agent: "bob", ...body });
const innerOf = (envelope) => Buffer.from(envelope.blob, "base64");

test("a valid-UTF-8 body sealed from hex is byte-identical to one sealed as a string", async () => {
  const text = "héllo — 日本語 \"quoted\" \\ back\nline";
  const asString = sealEnvelope({ ...bodyBase, projection: bodyProjection({ body: text }) });
  const asHex = sealEnvelope({ ...bodyBase,
    projection: bodyProjection({ body_hex: Buffer.from(text, "utf8").toString("hex") }) });
  assert.deepEqual(innerOf(asHex), innerOf(asString));
  assert.ok(!innerOf(asHex).toString("utf8").includes("body_b64"));
  assert.equal((await openEnvelope({ envelope: asHex, max_blob_bytes: 1_048_576 })).body, text);
});

for (const [name, bytes] of [
  ["cut mid-character", Buffer.from([0xe3, 0x81])],
  ["a lone 0xff", Buffer.from([0x61, 0xff, 0x62])],
  ["an overlong NUL", Buffer.from([0xc0, 0x80])],
  ["a lone continuation byte", Buffer.from([0x80])],
  ["a lone high surrogate encoded as UTF-8", Buffer.from([0xed, 0xa0, 0x80])],
]) {
  test(`a body that is ${name} crosses the envelope as the same bytes`, async () => {
    for (const cipher of ["none"]) {
      const envelope = sealEnvelope({ ...bodyBase, cipher,
        projection: bodyProjection({ body_hex: bytes.toString("hex") }) });
      const inner = JSON.parse(innerOf(envelope).toString("utf8"));
      assert.equal(inner.body, undefined);
      assert.equal(inner.body_b64, bytes.toString("base64"));
      const opened = await openEnvelope({ envelope, max_blob_bytes: 1_048_576 });
      assert.equal(opened.body, "");
      assert.equal(opened.body_hex, bytes.toString("hex"));
      assert.equal(opened.body_b64, undefined);
    }
  });
}

test("the same body has one wire form: body_b64 over valid text, both fields, or bad base64 are refused", async () => {
  const forge = (inner) => ({ v: 1, cipher: "none", key_id: null,
    blob: Buffer.from(JSON.stringify({ created_at: "2026-07-20T13:00:01.000000Z",
      from_agent: "carol", to_agent: "bob", ...inner }), "utf8").toString("base64") });
  const refused = (inner) => assert.rejects(
    openEnvelope({ envelope: forge(inner), max_blob_bytes: 1_048_576 }),
    (error) => error.state === "malformed" || /malformed|invalid|canonical|UTF-8/u.test(error.message));
  await refused({ body_b64: Buffer.from("plain text").toString("base64") });
  await refused({ body: "text", body_b64: Buffer.from([0xff]).toString("base64") });
  await refused({ body_b64: "/w" });
  await refused({ body_b64: "" });
  // A sender that sends neither is as malformed as it always was.
  await refused({});
});

test("a body that is not text is held to the same blob and body limits", () => {
  // base64 carries 3 bytes in 4, so a body that is not text has less room than
  // one that is: it must still fit max_blob_bytes, and it is refused (not cut)
  // when it does not.
  sealEnvelope({ ...bodyBase, projection: bodyProjection({
    body_hex: Buffer.alloc(700_000, 0xff).toString("hex") }) });
  assert.throws(() => sealEnvelope({ ...bodyBase, projection: bodyProjection({
    body_hex: Buffer.alloc(800_000, 0xff).toString("hex") }) }), /max_blob_bytes/u);
  assert.throws(() => sealEnvelope({ ...bodyBase, max_blob_bytes: 8_388_608,
    projection: bodyProjection({ body_hex: Buffer.alloc(1_000_001, 0xff).toString("hex") }) }));
});

test("a byte order mark, alone or leading, is a character of the body and survives", async () => {
  for (const text of ["\ufeffhello", "\ufeff", "a\ufeffb"]) {
    const asString = sealEnvelope({ ...bodyBase, projection: bodyProjection({ body: text }) });
    const asHex = sealEnvelope({ ...bodyBase,
      projection: bodyProjection({ body_hex: Buffer.from(text, "utf8").toString("hex") }) });
    assert.deepEqual(innerOf(asHex), innerOf(asString));
    assert.equal(JSON.parse(innerOf(asHex).toString("utf8")).body, text);
    assert.equal((await openEnvelope({ envelope: asHex, max_blob_bytes: 1_048_576 })).body, text);
  }
});

test("a body holding U+0000 stays `body` on the wire and reaches the driver as bytes", async () => {
  const envelope = sealEnvelope({ ...bodyBase,
    projection: bodyProjection({ body_hex: Buffer.from("a\u0000b", "utf8").toString("hex") }) });
  assert.equal(JSON.parse(innerOf(envelope).toString("utf8")).body, "a\u0000b");
  const opened = await openEnvelope({ envelope, max_blob_bytes: 1_048_576 });
  assert.equal(opened.body, "");
  assert.equal(opened.body_hex, "610062");
});

test("body_hex is a local form, not a wire form", async () => {
  const forge = (inner) => ({ v: 1, cipher: "none", key_id: null,
    blob: Buffer.from(JSON.stringify({ created_at: "2026-07-20T13:00:01.000000Z",
      from_agent: "carol", to_agent: "bob", ...inner }), "utf8").toString("base64") });
  // In place of a body it is no body at all.
  await assert.rejects(openEnvelope({ envelope: forge({ body_hex: "ff" }),
    max_blob_bytes: 1_048_576 }), (error) => error.state === "malformed");
  // Beside a valid one it is an unknown field, ignored as every earlier reader did.
  const opened = await openEnvelope({ envelope: forge({ body: "hello", body_hex: "ff" }),
    max_blob_bytes: 1_048_576 });
  assert.equal(opened.body, "hello");
  assert.equal(opened.body_hex, undefined);
  // And a sender cannot seal a body_b64 of its own: the helper writes that field.
  assert.throws(() => sealEnvelope({ ...bodyBase,
    projection: bodyProjection({ body_b64: Buffer.from([0xff]).toString("base64") }) }));
});

test("decryptConcurrency: half the cores, at most four, at least one; an override wins", async () => {
  const { decryptConcurrency } = await import("../scripts/internal/sync-cipher.mjs");
  assert.equal(decryptConcurrency(1, {}), 1);
  assert.equal(decryptConcurrency(2, {}), 1);
  assert.equal(decryptConcurrency(4, {}), 2);
  assert.equal(decryptConcurrency(8, {}), 4);
  assert.equal(decryptConcurrency(64, {}), 4);
  assert.equal(decryptConcurrency(8, { AGMSG_AGE_DECRYPT_JOBS: "1" }), 1);
  assert.equal(decryptConcurrency(8, { AGMSG_AGE_DECRYPT_JOBS: "x" }), 4);
});

// A decryption leaves no scratch directory behind once it is done, and a process
// that is stopped by a signal while idle afterwards leaves none either -- there
// is no exit or signal handler for that: the directory is removed by the last
// decryption in flight.
const OPEN_ONE_SCRIPT = `
import { readFileSync, writeFileSync } from "node:fs";
import { join } from "node:path";
import { openEnvelope } from ${JSON.stringify(new URL("../scripts/internal/sync-cipher.mjs", import.meta.url).href)};
const spec = JSON.parse(readFileSync(process.argv[1], "utf8"));
const identityFile = join(process.argv[2], "id");
writeFileSync(identityFile, spec.identity + "\\n", { mode: 0o600 });
const projection = await openEnvelope({ envelope: spec.envelope, protocol_version: spec.protocol_version,
  team_id: spec.team_id, wire_id: spec.wire_id, identity_file: identityFile,
  expected_recipients: [spec.recipient], max_blob_bytes: 1048576 });
if (!projection) process.exit(3);
console.log("READY");
setInterval(() => {}, 1000);
`;

async function openOneSpec(dir) {
  const vector = manifest.vectors.find((v) => v.expected_state === "importable");
  const spec = { envelope: resolveEnvelope(vector), identity: manifest.recipient_sets[vector.identity].identity,
    recipient: manifest.recipient_sets.team_a.recipient, protocol_version: manifest.binding.protocol_version,
    team_id: manifest.binding.team_id, wire_id: manifest.binding.wire_id };
  const path = join(dir, "spec.json");
  await writeFile(path, JSON.stringify(spec));
  return path;
}

for (const signal of [null, "SIGTERM", "SIGINT"]) {
  test(`age decryption leaves no scratch directory, idle or stopped by ${signal ?? "nothing"}`, async () => {
    const root = await mkdtemp(join(tmpdir(), "agmsg-age-scratch-test-"));
    // Held outside the try so the finally can always end the child this test
    // owns, whether an assertion failed, READY never came, or the wait timed out.
    let child = null;
    let exited = null;
    try {
      const tmp = join(root, "tmp"); const work = join(root, "work");
      const { mkdirSync, readdirSync } = await import("node:fs");
      mkdirSync(tmp); mkdirSync(work);
      const specPath = await openOneSpec(work);
      child = spawn(process.execPath, ["--input-type=module", "-e", OPEN_ONE_SCRIPT, specPath, work],
        { env: { ...process.env, TMPDIR: tmp }, stdio: ["ignore", "pipe", "inherit"] });
      exited = new Promise((resolve) => child.on("exit", (code, sig) => resolve({ code, sig })));
      await new Promise((resolve, reject) => {
        const timer = setTimeout(() => reject(new Error("child did not report READY in 20 s")), 20_000);
        child.stdout.on("data", (chunk) => { if (String(chunk).includes("READY")) { clearTimeout(timer); resolve(); } });
        child.on("error", (error) => { clearTimeout(timer); reject(error); });
        exited.then(({ code }) => { clearTimeout(timer); reject(new Error(`child exited early (${code})`)); });
      });
      const left = () => readdirSync(tmp).filter((name) => name.startsWith("agmsg-age-open."));
      assert.deepEqual(left(), []);
      if (signal) {
        child.kill(signal);
        assert.equal((await exited).sig, signal);   // the signal still ends the process
        assert.deepEqual(left(), []);
      }
    } finally {
      if (child && child.exitCode === null && child.signalCode === null) child.kill("SIGKILL");
      if (exited) await exited;
      await rm(root, { recursive: true, force: true });
    }
  });
}

// A sync engine that was running before an update keeps the helper path it was
// started with, which is sync-cipher.mjs itself. Run as a program with seal or
// seal-batch it must still answer like the command line in sync-cipher-cli.mjs:
// a request that cannot be parsed fails loudly instead of ending silently with
// exit 0 and no result.
test("the library file still answers seal and seal-batch for an engine started before the update", () => {
  for (const file of ["sync-cipher.mjs", "sync-cipher-cli.mjs"]) {
    const run = spawnSync(process.execPath,
      [fileURLToPath(new URL(`../scripts/internal/${file}`, import.meta.url)), "seal"],
      { input: "not json", encoding: "utf8", timeout: 20000 });
    assert.equal(run.error, undefined, file);
    assert.equal(run.status, 1, `${file}: ${run.stderr}`);
    assert.notEqual(run.stderr, "", file);
    assert.equal(run.stdout, "", file);
  }
  const usage = spawnSync(process.execPath,
    [fileURLToPath(new URL("../scripts/internal/sync-cipher.mjs", import.meta.url)), "--check"],
    { input: "", encoding: "utf8", timeout: 20000 });
  assert.equal(usage.status, 0, usage.stderr);
  assert.equal(usage.stdout, "");
});
