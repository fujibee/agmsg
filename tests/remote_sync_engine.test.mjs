// A fixture never inherits the developer's terminal or agent session (#2046):
// every child of this file starts outside any pane, with self-naming off.
import { isolateTerminalEnv } from "./fixture-env.mjs";
isolateTerminalEnv();

import assert from "node:assert/strict";
import { spawn, spawnSync } from "node:child_process";
import { createHash } from "node:crypto";
import { EventEmitter, once } from "node:events";
import http from "node:http";
import https from "node:https";
import { Readable } from "node:stream";
import { existsSync, readFileSync, readdirSync, rmSync, writeFileSync } from "node:fs";
import { chmod, mkdir, mkdtemp, readFile, readdir, rename, rm, stat, symlink, unlink,
  writeFile } from "node:fs/promises";
import { tmpdir } from "node:os";
import { dirname, join } from "node:path";
import test, { before, after, beforeEach } from "node:test";
import { fileURLToPath } from "node:url";
import { readNativeAgeIdentity, sealRosterSnapshot } from "../scripts/internal/sync-cipher.mjs";
import {
  ageSnapshotDigest,
  activateKeyRotations,
  authorityFileFault,
  authorityFileRemedy,
  shellQuote,
  describeChildExit,
  canonicalJson,
  consistentReadStateContext,
  configure,
  cycle,
  driverCapabilitiesOnce,
  recordCycleSuccess,
  newSkipState,
  noteSkips,
  skipPlan,
  recordSkips,
  recordReadPaused,
  discardInputDirectory,
  driver,
  STORAGE_BUSY_EXIT,
  restartAfterStandDown,
  standDownRestartArgs,
  stdinRedirect,
  storageDriverExitGraceMs,
  exportAgeHandoff,
  exportAgeSnapshot,
  heldAgeState,
  isRetryable,
  initialAgeSnapshot,
  isRefusal,
  collectInstallBaseline,
  installChangedAgainst,
  localStoreFingerprint,
  runLoop,
  loadConfig,
  nextLocalAgeSnapshot,
  plaintextWriteEligible,
  pullBootstrap,
  unlockCatchUp,
  parseStrictJsonl,
  readStateCycle,
  unlistedReadMembers,
  localMemberIds,
  rosterSequencesFor,
  readStateUpdateBatches,
  reprocessCycle,
  request,
  resyncCycle,
  retainAgeCheckpoint,
  rosterDriver,
  selectWriteProfile,
  setEndpoint,
  startRoundTripDeadline,
  stopRoundTripDeadline,
  expireRoundTrip,
  stage2ReadStateSupported,
  stage1ResyncSupported,
  validateAckMapping,
  validateAgeConfiguration,
  validateConfiguredAgeIdentities,
  validateCapabilities,
  validateErrorBinding,
  writeRosterSnapshot,
  errorCode,
  validateMembers,
  validateReadStatePage,
  validateResyncResult,
  withTeamConfigLock,
  validateResyncStatus,
  verifyAgeSnapshot,
  verifyAgeHandoff,
  refusalDetail,
  truncateAtWord,
  EXIT_SYNC_CONFIG_MISSING,
} from "../scripts/internal/remote-sync.mjs";

// #2093: on the Windows driver-input leg this file has twice ended in the middle
// of "a staged input leaves nothing behind" with exit code 1 and no failure text,
// so the leg said it broke and not what broke. These two hooks only report; they
// change nothing about how the process fails. An uncaught exception or unhandled
// rejection prints its stack here (the monitor does not handle it), and a
// non-zero exit prints its code and the test that was running. A process ended
// from outside (killed, not exiting) prints neither, which is itself the answer.
let runningTest = "";
process.on("uncaughtExceptionMonitor", (error, origin) => {
  process.stderr.write(`remote_sync_engine.test.mjs: ${origin} during "${runningTest}": ${error?.stack ?? String(error)}\n`);
});
process.on("exit", (code) => {
  if (code !== 0) process.stderr.write(`remote_sync_engine.test.mjs: exiting with code ${code} during "${runningTest}"\n`);
});
beforeEach((t) => { runningTest = t.name; });

// Preserve the existing response fixtures while exercising the raw request
// adapter. No request in this file may connect to an unstubbed remote host.
let responseStub;
const originalHttpRequest = http.request;
const originalHttpsRequest = https.request;
function fixtureRequest(url, options, onResponse) {
  const request = new EventEmitter();
  request.destroy = () => { request.destroyed = true; };
  request.end = (body) => {
    Promise.resolve().then(async () => {
      if (!responseStub) throw new Error("unexpected HTTP request without a response fixture");
      const response = await responseStub(url, { ...options, body });
      if (request.destroyed) return;
      const incoming = new Readable({ read() {} });
      incoming.statusCode = response.status;
      incoming.headers = {};
      for (const name of ["content-encoding", "agmsg-protocol-version", "content-type"]) {
        const value = response.headers.get(name);
        if (value !== null && value !== undefined) incoming.headers[name] = value;
      }
      onResponse(incoming);
      if (incoming.destroyed) return;
      try {
        incoming.push(Buffer.from(await response.text()));
        incoming.push(null);
      } catch (error) { incoming.destroy(error); }
    }).catch((error) => request.emit("error", error));
  };
  return request;
}
before(() => { http.request = fixtureRequest; https.request = fixtureRequest; });
after(() => { http.request = originalHttpRequest; https.request = originalHttpsRequest; });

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

const candidates = [
  { local_position: "1", id: "550e8400-e29b-41d4-a716-446655440001" },
  { local_position: "2", id: "550e8400-e29b-41d4-a716-446655440002" },
];

const credentialId = "018f3f7e-0000-7000-8000-000000000020";
const authorityFileOptions = { mode: 0o644 };

test("a rotator provisions its confirmed snapshot at the server boundary", async () => {
  const root = await mkdtemp(join(tmpdir(), "agmsg-local-key-rotation-"));
  const saved = {
    connection: process.env.AGMSG_SYNC_CONNECTION_DIR,
    storage: process.env.AGMSG_SYNC_STORAGE_DIR,
    trust: process.env.AGMSG_SYNC_TRUST_DIR,
  };
  const oldKeyId = "epoch-old";
  const newKeyId = "epoch-new";
  const recipient = "age1ykvctct4aklx4f4mnjd8rmzqs7p2le9ufg4faydljsk5mvcy0pls27mu64";
  const identity = "AGE-SECRET-KEY-14Z7XMNPZTPEMMM6DG2FSKEH042L7UMU79T645GAQJKU2LLJGPM2S7GWNLQ";
  const initial = {
    profile: "age-v1",
    server_instance_id: config.server_instance_id,
    team_id: config.remote_team_id,
    epoch_revision: "0",
    writer_generation: "0",
    authorized_writers: [oldKeyId],
    previous_snapshot_sha256: null,
    history: [{ epoch_revision: "0", effective_from_seq: "1", cipher: "age-v1",
      key_id: oldKeyId, recipients: [recipient] }],
  };
  const rotation = {
    id: "018f3f7e-0000-7000-8000-000000000025",
    epoch: "1",
    key_id: newKeyId,
    fingerprint: createHash("sha256").update(recipient).digest("hex"),
    server_seq: "8",
  };
  const localEpoch = { key_id: newKeyId, epoch_revision: 1, writer_generation: 1,
    recipient, previous_snapshot_sha256: ageSnapshotDigest(initial),
    created_at: "2026-07-30T00:00:00Z" };
  const teamConfig = { name: "demo", remote_key: { current: localEpoch,
    epochs: [{ key_id: oldKeyId, epoch_revision: 0, writer_generation: 0,
      recipient, previous_snapshot_sha256: null, created_at: "2026-07-29T00:00:00Z" },
    localEpoch] } };
  const rotationConfig = {
    ...config,
    server_url: "https://sync.example.test",
    cipher_profile: "age-v1",
    local_security_history: [{ local_security_revision: "0", effective_from_seq: "1",
      minimum_security_mode: "e2ee-required" }],
    age_v1: {
      epoch_snapshots: [initial],
      checkpoint: { epoch_revision: "0", writer_generation: "0",
        snapshot_sha256: ageSnapshotDigest(initial), confirmed_at: "2026-07-29T00:00:00Z" },
      identity_files: { [oldKeyId]: join(root, "run", "remote-credentials", "demo",
        "keys", `${oldKeyId}.key`) },
      age_version: "v1.3.1",
    },
  };
  try {
    process.env.AGMSG_SYNC_CONNECTION_DIR = root;
    process.env.AGMSG_SYNC_STORAGE_DIR = join(root, "store");
    process.env.AGMSG_SYNC_TRUST_DIR = join(root, "trust");
    const teamDir = join(root, "teams", "demo");
    const keyDir = join(root, "run", "remote-credentials", "demo", "keys");
    await mkdir(teamDir, { recursive: true });
    await mkdir(keyDir, { recursive: true });
    await writeFile(join(teamDir, "config.json"), `${JSON.stringify({ ...teamConfig,
      remote_binding: { endpoint: "https://sync.example.test",
        server_instance_id: config.server_instance_id,
        remote_team_id: config.remote_team_id, protocol_version: 1,
        capabilities: { write_allowed_ciphers: ["none", "age-v1"] },
        cipher_profile: "age-v1", connected_at: "2026-07-29T00:00:00Z",
        disconnected_at: null },
    })}\n`, authorityFileOptions);
    await writeFile(join(teamDir, "roster.jsonl"), [
      JSON.stringify({ type: "key_rotated", ...rotation,
        at: "2026-07-30T00:00:00.000000Z", server_seq: undefined }),
      JSON.stringify({ type: "roster_synced", mutation_id: rotation.id,
        server_seq: rotation.server_seq,
        wire_id: "550e8400-e29b-41d4-a716-446655440006",
        server_instance_id: config.server_instance_id,
        remote_team_id: config.remote_team_id }), "",
    ].join("\n"));
    await writeFile(join(keyDir, `${oldKeyId}.key`), `${identity}\n`, { mode: 0o600 });
    await writeFile(join(keyDir, `${newKeyId}.key`), `${identity}\n`, { mode: 0o600 });
    // A pull has the imported key files before configure persists the chain.
    const importing = JSON.parse(await readFile(join(teamDir, "config.json"), "utf8"));
    importing.remote_key.current = importing.remote_key.epochs[0];
    await writeFile(join(teamDir, "config.json"), JSON.stringify(importing), authorityFileOptions);
    assert.deepEqual(await heldAgeState("demo"), {
      epoch: 2, snapshot_sha256: null, source: "keys",
    });
    await unlink(join(keyDir, `${newKeyId}.key`));
    assert.equal((await heldAgeState("demo")).epoch, 1);
    await writeFile(join(keyDir, `${newKeyId}.key`), `${identity}\n`, { mode: 0o600 });
    importing.remote_key.current = localEpoch;
    await writeFile(join(teamDir, "config.json"), JSON.stringify(importing), authorityFileOptions);
    const snapshot = nextLocalAgeSnapshot(rotationConfig, teamConfig, rotation);
    assert.equal(snapshot.epoch_revision, "1");
    assert.equal(snapshot.writer_generation, "1");
    assert.equal(snapshot.previous_snapshot_sha256, ageSnapshotDigest(initial));
    assert.equal(snapshot.history.at(-1).effective_from_seq, "9");
    const laterEpoch = { ...localEpoch, key_id: "epoch-later", epoch_revision: 2,
      writer_generation: 2 };
    const replayed = nextLocalAgeSnapshot(rotationConfig, { ...teamConfig, remote_key: {
      current: laterEpoch, epochs: [...teamConfig.remote_key.epochs, laterEpoch],
    } }, rotation);
    assert.equal(replayed.history.at(-1).key_id, newKeyId);
    await activateKeyRotations(rotationConfig);
    assert.equal(rotationConfig.age_v1_runtime_history.at(-1).key_id, newKeyId);
    const stored = JSON.parse(await readFile(join(root, "store", "remote-sync", "demo.json"), "utf8"));
    assert.equal(stored.age_v1.epoch_snapshots.length, 2);
    assert.equal(stored.age_v1.epoch_snapshots.at(-1).epoch_revision, "1");
    assert.equal(stored.age_v1.checkpoint.snapshot_sha256, ageSnapshotDigest(snapshot));
    assert.deepEqual(await heldAgeState("demo"), {
      epoch: 2, snapshot_sha256: ageSnapshotDigest(snapshot), source: "chain",
    });
    const exportedPath = join(root, "exported-age-snapshot.json");
    await exportAgeSnapshot({ team: "demo", out: exportedPath });
    const exported = JSON.parse(await readFile(exportedPath, "utf8"));
    assert.equal(exported.epoch_revision, "1");
    assert.equal(exported.history.length, 2);
    const stagedTeamConfig = JSON.parse(await readFile(join(teamDir, "config.json"), "utf8"));
    stagedTeamConfig.remote_key.epochs.push(laterEpoch);
    await writeFile(join(teamDir, "config.json"), JSON.stringify(stagedTeamConfig), authorityFileOptions);
    // A staged or announced rotation must be stated without exporting its unconfirmed identity.
    await writeFile(join(teamDir, "roster.jsonl"), JSON.stringify({ type: "key_rotated", epoch: "2" }) + "\n", { flag: "a" });
    const warnings = [];
    const stderrWrite = process.stderr.write;
    const pendingHandoffPath = join(root, "pending-age-handoff.json");
    try {
      process.stderr.write = chunk => { warnings.push(String(chunk)); return true; };
      await exportAgeHandoff({ team: "demo", out: pendingHandoffPath });
    } finally { process.stderr.write = stderrWrite; }
    assert.match(warnings.join(""), /key change.*not finished.*older keys only/su);
    const pendingHandoff = JSON.parse(await readFile(pendingHandoffPath, "utf8"));
    assert.deepEqual(pendingHandoff.snapshots, stored.age_v1.epoch_snapshots);
    assert.deepEqual(pendingHandoff.identities.map(entry => entry.key_id), [oldKeyId, newKeyId]);
    const handoffPath = join(root, "age-handoff.json");
    await exportAgeHandoff({ team: "demo", out: handoffPath });
    const handoff = JSON.parse(await readFile(handoffPath, "utf8"));
    assert.equal(handoff.snapshots.length, 2);
    assert.deepEqual(handoff.identities.map((entry) => entry.key_id), [oldKeyId, newKeyId]);
    assert.equal((await stat(handoffPath)).mode & 0o077, 0);
    const extracted = await verifyAgeHandoff({ team: "demo", bundle: handoffPath,
      "out-dir": join(root, "handoff-extracted") });
    assert.equal(extracted.snapshot_sha256, ageSnapshotDigest(snapshot));
    assert.equal(extracted.snapshot_paths.length, 2);
    assert.equal(extracted.identities.length, 2);
    const unchanged = await verifyAgeSnapshot({ team: "demo", "age-snapshot": extracted.snapshot_paths });
    assert.equal(unchanged.key_material_changed, false);
    const heldIdentity = stored.age_v1.identity_files[oldKeyId];
    await rename(heldIdentity, `${heldIdentity}.held`);
    try {
      const restored = await verifyAgeSnapshot({ team: "demo", "age-snapshot": extracted.snapshot_paths });
      assert.equal(restored.key_material_changed, true);
      await writeFile(heldIdentity, "damaged identity\n", { mode: 0o600 });
      assert.equal((await verifyAgeSnapshot({ team: "demo", "age-snapshot": extracted.snapshot_paths })).key_material_changed, true);
      const { jsGenerateIdentity } = await import("../scripts/internal/age-lib.mjs");
      await writeFile(heldIdentity, `${(await jsGenerateIdentity()).identity}\n`, { mode: 0o600 });
      assert.equal((await verifyAgeSnapshot({ team: "demo", "age-snapshot": extracted.snapshot_paths })).key_material_changed, true);
    } finally {
      await rm(heldIdentity, { force: true });
      await rename(`${heldIdentity}.held`, heldIdentity);
    }
    const storedPath = join(root, "store", "remote-sync", "demo.json");
    await writeFile(storedPath, "damaged configuration");
    assert.equal((await verifyAgeSnapshot({ team: "demo", "age-snapshot": extracted.snapshot_paths })).key_material_changed, true);
    await writeFile(storedPath, JSON.stringify(stored));
    const confirmedStored = structuredClone(stored);
    const rolledBack = structuredClone(confirmedStored);
    rolledBack.age_v1.epoch_snapshots = [initial];
    rolledBack.age_v1.checkpoint = { ...rolledBack.age_v1.checkpoint,
      epoch_revision: "0", writer_generation: "0", snapshot_sha256: ageSnapshotDigest(initial) };
    await writeFile(join(root, "store", "remote-sync", "demo.json"), JSON.stringify(rolledBack));
    await assert.rejects(exportAgeSnapshot({ team: "demo", out: join(root, "rollback.json") }),
      /rollback/u);
    const conflictingStored = structuredClone(confirmedStored);
    const conflicting = { ...snapshot, authorized_writers: ["conflicting-writer"] };
    conflictingStored.age_v1.epoch_snapshots[1] = conflicting;
    conflictingStored.age_v1.checkpoint.snapshot_sha256 = ageSnapshotDigest(conflicting);
    await writeFile(join(root, "store", "remote-sync", "demo.json"),
      JSON.stringify(conflictingStored));
    await assert.rejects(exportAgeSnapshot({ team: "demo", out: join(root, "conflict.json") }),
      /same-revision conflict/u);
    const advancedStored = structuredClone(confirmedStored);
    const unconfirmed = { ...snapshot, epoch_revision: "2", writer_generation: "2",
      previous_snapshot_sha256: ageSnapshotDigest(snapshot),
      history: [...snapshot.history, { ...snapshot.history.at(-1), epoch_revision: "2",
        effective_from_seq: "10", key_id: "epoch-unconfirmed" }] };
    advancedStored.age_v1.epoch_snapshots.push(unconfirmed);
    advancedStored.age_v1.checkpoint = { ...advancedStored.age_v1.checkpoint, epoch_revision: "2",
      writer_generation: "2", snapshot_sha256: ageSnapshotDigest(unconfirmed) };
    await writeFile(join(root, "store", "remote-sync", "demo.json"), JSON.stringify(advancedStored));
    await assert.rejects(exportAgeSnapshot({ team: "demo", out: join(root, "unsafe.json") }),
      /retained age checkpoint/u);
    assert.match(await readFile(join(root, "trust",
      `age-v1-${config.server_instance_id}-${config.remote_team_id}-v1.json`), "utf8"),
    new RegExp(ageSnapshotDigest(snapshot), "u"));
  } finally {
    if (saved.connection === undefined) delete process.env.AGMSG_SYNC_CONNECTION_DIR;
    else process.env.AGMSG_SYNC_CONNECTION_DIR = saved.connection;
    if (saved.storage === undefined) delete process.env.AGMSG_SYNC_STORAGE_DIR;
    else process.env.AGMSG_SYNC_STORAGE_DIR = saved.storage;
    if (saved.trust === undefined) delete process.env.AGMSG_SYNC_TRUST_DIR;
    else process.env.AGMSG_SYNC_TRUST_DIR = saved.trust;
    await rm(root, { recursive: true });
  }
});

test("connect writes the first roster snapshot only when the server lists the feature", async () => {
  const root = await mkdtemp(join(tmpdir(), "agmsg-roster-snapshot-write-"));
  const previous = process.env.AGMSG_SYNC_CONNECTION_DIR;
  const previousStorage = process.env.AGMSG_SYNC_STORAGE_DIR;
  process.env.AGMSG_SYNC_CONNECTION_DIR = root;
  process.env.AGMSG_SYNC_STORAGE_DIR = join(root, "store");
  const teamDir = join(root, "teams", "demo");
  // capabilities.current_seq in the binding is the STALE, connect-time value
  // (deliberately different from what a fresh GET answers below) -- the fix
  // must read current_seq fresh, immediately before the roster, not trust
  // this stored copy.
  const bindingFor = (features) => ({
    name: "demo",
    agents: {
      bob: { member_id: "018f3f7e-0000-7000-8000-000000000002" },
      alice: { member_id: "018f3f7e-0000-7000-8000-000000000001" },
    },
    remote_binding: {
      endpoint: "https://sync.example.test",
      server_instance_id: config.server_instance_id,
      remote_team_id: config.remote_team_id, protocol_version: 1,
      capabilities: { write_allowed_ciphers: ["none"], features, current_seq: "1" },
      cipher_profile: "none", connected_at: "2026-07-29T00:00:00Z", disconnected_at: null,
    },
  });
  try {
    await mkdir(teamDir, { recursive: true });

    await writeFile(join(teamDir, "config.json"),
      `${JSON.stringify(bindingFor([]))}\n`, authorityFileOptions);
    const skipped = await writeRosterSnapshot({ team: "demo" }, {
      requestCall: async () => ({ features: [], current_seq: "5" }),
    });
    assert.equal(skipped.type, "roster_snapshot_skipped");

    await writeFile(join(teamDir, "config.json"),
      `${JSON.stringify(bindingFor(["roster-snapshot"]))}\n`, authorityFileOptions);
    // The fresh GET answers current_seq "5" -- different from the stale "1"
    // in the binding above -- so a written sequence of "5" proves the fix
    // reads live, not stored, capabilities.
    let sentBody;
    const requestCall = async (_cfg, path, init) => {
      if (path === "/v1/capabilities") return { features: ["roster-snapshot"], current_seq: "5" };
      sentBody = JSON.parse(init.body);
      return { sequence: sentBody.sequence, epoch: sentBody.epoch };
    };
    const result = await writeRosterSnapshot({ team: "demo" }, { requestCall });
    assert.equal(sentBody.sequence, "5");
    assert.equal(sentBody.epoch, 0);
    const opened = JSON.parse(Buffer.from(sentBody.blob, "base64").toString("utf8"));
    assert.equal(opened.v, 1);
    assert.equal(opened.cipher, "none");
    const projection = JSON.parse(Buffer.from(opened.blob, "base64").toString("utf8"));
    assert.deepEqual(projection, {
      kind: "roster_snapshot", epoch: "0", sequence: "5",
      members: [
        { member_id: "018f3f7e-0000-7000-8000-000000000001", name: "alice" },
        { member_id: "018f3f7e-0000-7000-8000-000000000002", name: "bob" },
      ],
    });
    assert.deepEqual(result, { type: "roster_snapshot_written", sequence: "5", epoch: 0 });

    // A genuinely fresh team (current_seq "0") and a missing/malformed
    // current_seq are different things. The former must still write; the
    // latter must refuse rather than silently become "0" and write a
    // snapshot whose "as of" claim does not match what the server actually
    // holds.
    let freshSentBody;
    const freshRequestCall = async (_cfg, path, init) => {
      if (path === "/v1/capabilities") return { features: ["roster-snapshot"], current_seq: "0" };
      freshSentBody = JSON.parse(init.body);
      return { sequence: freshSentBody.sequence, epoch: freshSentBody.epoch };
    };
    const freshResult = await writeRosterSnapshot({ team: "demo" }, { requestCall: freshRequestCall });
    assert.equal(freshSentBody.sequence, "0");
    assert.deepEqual(freshResult, { type: "roster_snapshot_written", sequence: "0", epoch: 0 });

    for (const badSeq of [undefined, null, "", "not-a-number", "-1"]) {
      await assert.rejects(writeRosterSnapshot({ team: "demo" }, {
        requestCall: async (_cfg, path) => path === "/v1/capabilities" ?
          { features: ["roster-snapshot"], current_seq: badSeq } :
          (() => { throw new Error("must not POST on an invalid current_seq"); })(),
      }), /current_seq is not a canonical sequence/u);
    }
  } finally {
    if (previous === undefined) delete process.env.AGMSG_SYNC_CONNECTION_DIR;
    else process.env.AGMSG_SYNC_CONNECTION_DIR = previous;
    if (previousStorage === undefined) delete process.env.AGMSG_SYNC_STORAGE_DIR;
    else process.env.AGMSG_SYNC_STORAGE_DIR = previousStorage;
    // Deliberately not rm(root, {recursive: true}) here: this scratch
    // directory is left in place rather than deleted by a variable path.
  }
});

// This is the one test in this file that seals through the REAL age binary
// (sealRosterSnapshot -> sealEnvelope -> age-v1 -> an actual recipient
// encryption, not a stubbed --version probe like the AGMSG_AGE_BIN fixtures
// elsewhere here), so unlike the rest of the age-v1 coverage it is not
// runnable on a shard that has no age on PATH and sets no AGMSG_AGE_BIN.
function realAgeAvailable() {
  const age = process.env.AGMSG_AGE_BIN || "age";
  return spawnSync(age, ["--version"], { stdio: "ignore" }).error?.code !== "ENOENT";
}

test("a fresh age-v1 connect (current_seq 0) still writes a roster snapshot", async (t) => {
  if (!realAgeAvailable()) {
    t.skip("age is not on PATH and AGMSG_AGE_BIN is not set");
    return;
  }
  // current_seq "0" (no message has ever been sent) is exactly the case that
  // broke: the initial epoch's effective_from_seq is "1", so looking up the
  // epoch effective AT sequence "0" (currentAgeEpoch's own target) finds no
  // candidate. A roster snapshot has to seal under the epoch that is current
  // for whatever comes NEXT, which is well-defined even here.
  const root = await mkdtemp(join(tmpdir(), "agmsg-roster-snapshot-fresh-age-"));
  const saved = {
    connection: process.env.AGMSG_SYNC_CONNECTION_DIR,
    storage: process.env.AGMSG_SYNC_STORAGE_DIR,
    trust: process.env.AGMSG_SYNC_TRUST_DIR,
  };
  const keyId = "epoch-initial";
  const recipient = "age1mmqjrejftea4f6xh47lhpc0jn4vw0yuhz349sw2e3sfl22k5gcjsv6xcvp";
  const initial = {
    profile: "age-v1",
    server_instance_id: config.server_instance_id,
    team_id: config.remote_team_id,
    epoch_revision: "0",
    writer_generation: "0",
    authorized_writers: [keyId],
    previous_snapshot_sha256: null,
    history: [{ epoch_revision: "0", effective_from_seq: "1", cipher: "age-v1",
      key_id: keyId, recipients: [recipient] }],
  };
  const freshConfig = {
    ...config,
    server_url: "https://sync.example.test",
    cipher_profile: "age-v1",
    local_security_history: [{ local_security_revision: "0", effective_from_seq: "1",
      minimum_security_mode: "e2ee-required" }],
    age_v1: {
      epoch_snapshots: [initial],
      checkpoint: { epoch_revision: "0", writer_generation: "0",
        snapshot_sha256: ageSnapshotDigest(initial), confirmed_at: "2026-07-29T00:00:00Z" },
      identity_files: {},
      age_version: "v1.3.1",
    },
  };
  try {
    process.env.AGMSG_SYNC_CONNECTION_DIR = root;
    process.env.AGMSG_SYNC_STORAGE_DIR = join(root, "store");
    process.env.AGMSG_SYNC_TRUST_DIR = join(root, "trust");
    const teamDir = join(root, "teams", "demo");
    await mkdir(teamDir, { recursive: true });
    await mkdir(join(root, "store", "remote-sync"), { recursive: true });
    await mkdir(join(root, "trust"), { recursive: true });
    await writeFile(join(teamDir, "config.json"), `${JSON.stringify({
      name: "demo",
      agents: { alice: { member_id: "018f3f7e-0000-7000-8000-000000000001" } },
      remote_binding: { endpoint: "https://sync.example.test",
        server_instance_id: config.server_instance_id,
        remote_team_id: config.remote_team_id, protocol_version: 1,
        capabilities: { write_allowed_ciphers: ["age-v1"] },
        cipher_profile: "age-v1", connected_at: "2026-07-29T00:00:00Z", disconnected_at: null },
    })}\n`, authorityFileOptions);
    await writeFile(join(teamDir, "roster.jsonl"), "");
    await writeFile(join(root, "store", "remote-sync", "demo.json"), JSON.stringify(freshConfig),
      authorityFileOptions);
    await writeFile(join(root, "trust",
      `age-v1-${config.server_instance_id}-${config.remote_team_id}-v1.json`),
      `${JSON.stringify({ format_version: 1, profile: "age-v1",
        server_instance_id: config.server_instance_id, team_id: config.remote_team_id,
        protocol_version: 1, epoch_revision: "0",
        snapshot_sha256: ageSnapshotDigest(initial), writer_generation: "0",
        confirmation: { method: "operator-live", confirmed_at: "2026-07-29T00:00:00Z" } })}\n`,
      { mode: 0o600 });
    let sentBody;
    const result = await writeRosterSnapshot({ team: "demo" }, {
      requestCall: async (_cfg, path, init) => {
        if (path === "/v1/capabilities") return { features: ["roster-snapshot"], current_seq: "0" };
        sentBody = JSON.parse(init.body);
        return { sequence: sentBody.sequence, epoch: sentBody.epoch };
      },
    });
    assert.deepEqual(result, { type: "roster_snapshot_written", sequence: "0", epoch: 0 });
    const opened = JSON.parse(Buffer.from(sentBody.blob, "base64").toString("utf8"));
    assert.equal(opened.cipher, "age-v1");
    assert.equal(opened.key_id, keyId);
  } finally {
    if (saved.connection === undefined) delete process.env.AGMSG_SYNC_CONNECTION_DIR;
    else process.env.AGMSG_SYNC_CONNECTION_DIR = saved.connection;
    if (saved.storage === undefined) delete process.env.AGMSG_SYNC_STORAGE_DIR;
    else process.env.AGMSG_SYNC_STORAGE_DIR = saved.storage;
    if (saved.trust === undefined) delete process.env.AGMSG_SYNC_TRUST_DIR;
    else process.env.AGMSG_SYNC_TRUST_DIR = saved.trust;
    // Deliberately not rm(root, {recursive: true}) here: this scratch
    // directory is left in place rather than deleted by a variable path.
  }
});

test("a synced rotation halts until an out-of-band identity matches its fingerprint", async () => {
  const root = await mkdtemp(join(tmpdir(), "agmsg-key-rotation-"));
  const previous = process.env.AGMSG_SYNC_CONNECTION_DIR;
  process.env.AGMSG_SYNC_CONNECTION_DIR = root;
  const epoch = "1";
  const keyId = "epoch-20260729010000-abcd";
  const mutationId = "018f3f7e-0000-7000-8000-000000000025";
  const recipient = "age1ykvctct4aklx4f4mnjd8rmzqs7p2le9ufg4faydljsk5mvcy0pls27mu64";
  const identity = "AGE-SECRET-KEY-14Z7XMNPZTPEMMM6DG2FSKEH042L7UMU79T645GAQJKU2LLJGPM2S7GWNLQ";
  const fingerprint = createHash("sha256").update(recipient).digest("hex");
  const rotationConfig = {
    ...config,
    cipher_profile: "age-v1",
    age_v1: {
      epoch_snapshot: { history: [{
        epoch_revision: "0", effective_from_seq: "1", cipher: "age-v1",
        key_id: "epoch-0", recipients: [recipient],
      }] },
      identity_files: {},
    },
  };
  try {
    await mkdir(join(root, "teams", "demo"), { recursive: true });
    await writeFile(join(root, "teams", "demo", "roster.jsonl"), [
      JSON.stringify({ type: "key_rotated", id: mutationId, epoch, key_id: keyId, fingerprint,
        at: "2026-07-29T01:00:00.000000Z" }),
      JSON.stringify({ type: "roster_synced", mutation_id: mutationId, server_seq: "8",
        wire_id: "550e8400-e29b-41d4-a716-446655440006",
        server_instance_id: config.server_instance_id,
        remote_team_id: config.remote_team_id }),
      "",
    ].join("\n"));
    await assert.rejects(activateKeyRotations(rotationConfig),
      /import its authority-confirmed epoch snapshot/u);
    rotationConfig.age_v1.epoch_snapshots = [
      rotationConfig.age_v1.epoch_snapshot,
      { history: [
        ...rotationConfig.age_v1.epoch_snapshot.history,
        { epoch_revision: epoch, effective_from_seq: "9", cipher: "age-v1",
          key_id: keyId, recipients: [recipient] },
      ] },
    ];
    await assert.rejects(activateKeyRotations(rotationConfig), /import that key out of band/u);
    const keyDir = join(root, "run", "remote-credentials", "demo", "keys");
    await mkdir(keyDir, { recursive: true });
    await writeFile(join(keyDir, `${keyId}.key`), `${identity}\n`, { mode: 0o600 });
    await activateKeyRotations(rotationConfig);
    assert.equal(rotationConfig.age_v1_runtime_history[0].epoch_revision, epoch);
    assert.equal(rotationConfig.age_v1_runtime_history[0].key_id, keyId);
    assert.equal(rotationConfig.age_v1_runtime_history[0].effective_from_seq, "9");
    assert.deepEqual(rotationConfig.age_v1_runtime_history[0].recipients, [recipient]);
  } finally {
    if (previous === undefined) delete process.env.AGMSG_SYNC_CONNECTION_DIR;
    else process.env.AGMSG_SYNC_CONNECTION_DIR = previous;
    await rm(root, { recursive: true });
  }
});

test("rotation cutover accepts MAX_SEQUENCE minus one and rejects the final sequence", async () => {
  const root = await mkdtemp(join(tmpdir(), "agmsg-key-rotation-boundary-"));
  const previous = process.env.AGMSG_SYNC_CONNECTION_DIR;
  process.env.AGMSG_SYNC_CONNECTION_DIR = root;
  const mutationId = "018f3f7e-0000-7000-8000-000000000028";
  const keyId = "epoch-boundary";
  const recipient = "age1ykvctct4aklx4f4mnjd8rmzqs7p2le9ufg4faydljsk5mvcy0pls27mu64";
  const identity = "AGE-SECRET-KEY-14Z7XMNPZTPEMMM6DG2FSKEH042L7UMU79T645GAQJKU2LLJGPM2S7GWNLQ";
  const fingerprint = createHash("sha256").update(recipient).digest("hex");
  const rotationConfig = (serverSeq) => ({
    ...config,
    cipher_profile: "age-v1",
    age_v1: {
      epoch_snapshots: [{ history: [{
        epoch_revision: "0", effective_from_seq: "1", cipher: "age-v1",
        key_id: "epoch-0", recipients: [recipient],
      }] }, { history: [
        { epoch_revision: "0", effective_from_seq: "1", cipher: "age-v1",
          key_id: "epoch-0", recipients: [recipient] },
        { epoch_revision: "1", effective_from_seq: (BigInt(serverSeq) + 1n).toString(),
          cipher: "age-v1", key_id: keyId, recipients: [recipient] },
      ] }],
      identity_files: {},
    },
  });
  try {
    const teamDir = join(root, "teams", "demo");
    const keyDir = join(root, "run", "remote-credentials", "demo", "keys");
    await mkdir(teamDir, { recursive: true });
    await mkdir(keyDir, { recursive: true });
    await writeFile(join(keyDir, `${keyId}.key`), `${identity}\n`, { mode: 0o600 });
    const writeRotation = async (serverSeq) => writeFile(join(teamDir, "roster.jsonl"), [
      JSON.stringify({ type: "key_rotated", id: mutationId, epoch: "1",
        key_id: keyId, fingerprint, at: "2026-07-29T01:00:00.000000Z" }),
      JSON.stringify({ type: "roster_synced", mutation_id: mutationId, server_seq: serverSeq,
        wire_id: "550e8400-e29b-41d4-a716-446655440009",
        server_instance_id: config.server_instance_id,
        remote_team_id: config.remote_team_id }),
      "",
    ].join("\n"));

    await writeRotation("9223372036854775806");
    const accepted = rotationConfig("9223372036854775806");
    await activateKeyRotations(accepted);
    assert.equal(accepted.age_v1_runtime_history[0].effective_from_seq,
      "9223372036854775807");

    await writeRotation("9223372036854775807");
    await assert.rejects(activateKeyRotations(rotationConfig("9223372036854775807")),
      /final server sequence/u);
  } finally {
    if (previous === undefined) delete process.env.AGMSG_SYNC_CONNECTION_DIR;
    else process.env.AGMSG_SYNC_CONNECTION_DIR = previous;
    await rm(root, { recursive: true });
  }
});

test("concurrent rotations adopt the first server sequence and the loser must import it", async () => {
  const root = await mkdtemp(join(tmpdir(), "agmsg-key-rotation-race-"));
  const previous = process.env.AGMSG_SYNC_CONNECTION_DIR;
  process.env.AGMSG_SYNC_CONNECTION_DIR = root;
  const winner = {
    id: "018f3f7e-0000-7000-8000-000000000026",
    keyId: "epoch-winner",
    recipient: "age1mmqjrejftea4f6xh47lhpc0jn4vw0yuhz349sw2e3sfl22k5gcjsv6xcvp",
    identity: "AGE-SECRET-KEY-1WWJJYKYVUUQNL8ZX7Y6NYRTEW79LHTF0H28EYC0CFYN5A7WECDHQMT4S0V",
    serverSeq: "8",
  };
  const loser = {
    id: "018f3f7e-0000-7000-8000-000000000027",
    keyId: "epoch-loser",
    recipient: "age1ykvctct4aklx4f4mnjd8rmzqs7p2le9ufg4faydljsk5mvcy0pls27mu64",
    identity: "AGE-SECRET-KEY-14Z7XMNPZTPEMMM6DG2FSKEH042L7UMU79T645GAQJKU2LLJGPM2S7GWNLQ",
    serverSeq: "9",
  };
  const rotationConfig = () => ({
    ...config,
    cipher_profile: "age-v1",
    age_v1: {
      epoch_snapshots: [{ history: [{
        epoch_revision: "0", effective_from_seq: "1", cipher: "age-v1",
        key_id: "epoch-0", recipients: [winner.recipient],
      }] }, { history: [
        { epoch_revision: "0", effective_from_seq: "1", cipher: "age-v1",
          key_id: "epoch-0", recipients: [winner.recipient] },
        { epoch_revision: "1", effective_from_seq: "9", cipher: "age-v1",
          key_id: winner.keyId, recipients: [winner.recipient] },
      ] }],
      identity_files: {},
    },
  });
  try {
    const teamDir = join(root, "teams", "demo");
    const keyDir = join(root, "run", "remote-credentials", "demo", "keys");
    await mkdir(teamDir, { recursive: true });
    await mkdir(keyDir, { recursive: true });
    const rotationRecord = (value) => JSON.stringify({
      type: "key_rotated", id: value.id, epoch: "1", key_id: value.keyId,
      fingerprint: createHash("sha256").update(value.recipient).digest("hex"),
      at: "2026-07-29T01:00:00.000000Z",
    });
    const syncedRecord = (value) => JSON.stringify({
      type: "roster_synced", mutation_id: value.id, server_seq: value.serverSeq,
      wire_id: value.serverSeq === "8" ?
        "550e8400-e29b-41d4-a716-446655440007" :
        "550e8400-e29b-41d4-a716-446655440008",
      server_instance_id: config.server_instance_id,
      remote_team_id: config.remote_team_id,
    });
    await writeFile(join(teamDir, "roster.jsonl"), [
      rotationRecord(loser),
      rotationRecord(winner),
      syncedRecord(loser),
      syncedRecord(winner),
      "",
    ].join("\n"));

    await writeFile(join(keyDir, `${winner.keyId}.key`), `${winner.identity}\n`, { mode: 0o600 });
    const winnerConfig = rotationConfig();
    await activateKeyRotations(winnerConfig);
    assert.equal(winnerConfig.age_v1_runtime_history.length, 1);
    assert.equal(winnerConfig.age_v1_runtime_history[0].key_id, winner.keyId);
    assert.equal(winnerConfig.age_v1_runtime_history[0].effective_from_seq, "9");

    await unlink(join(keyDir, `${winner.keyId}.key`));
    await writeFile(join(keyDir, `${loser.keyId}.key`), `${loser.identity}\n`, { mode: 0o600 });
    await assert.rejects(activateKeyRotations(rotationConfig()),
      /selected epoch 1 with key_id=epoch-winner/u);
  } finally {
    if (previous === undefined) delete process.env.AGMSG_SYNC_CONNECTION_DIR;
    else process.env.AGMSG_SYNC_CONNECTION_DIR = previous;
    await rm(root, { recursive: true });
  }
});

async function withConnectedCredential(callback) {
  const root = await mkdtemp(join(tmpdir(), "agmsg-connected-credential-"));
  const previous = process.env.AGMSG_SYNC_CONNECTION_DIR;
  process.env.AGMSG_SYNC_CONNECTION_DIR = root;
  try {
    return await callback(root);
  } finally {
    if (previous === undefined) delete process.env.AGMSG_SYNC_CONNECTION_DIR;
    else process.env.AGMSG_SYNC_CONNECTION_DIR = previous;
    await rm(root, { recursive: true });
  }
}

async function writeConnectedTeam(root, overrides = {}) {
  await mkdir(join(root, "teams", "demo"), { recursive: true });
  const remoteBinding = {
    endpoint: "https://sync.example",
    server_instance_id: config.server_instance_id,
    remote_team_id: config.remote_team_id,
    remote_team_name: "demo",
    protocol_version: 1,
    capabilities: { write_allowed_ciphers: ["none", "age-v1"] },
    connected_at: "2026-07-23T00:00:00Z",
    disconnected_at: null,
    ...overrides,
  };
  await writeFile(join(root, "teams", "demo", "config.json"),
    `${JSON.stringify({ name: "demo", agents: {}, remote_binding: remoteBinding }, null, 2)}\n`,
    authorityFileOptions);
}

test("connected binding is a bounded non-writable nofollow authority", async () => {
  // Each refusal names the condition that actually failed. This test used to
  // accept one sentence about permissions for all three, which is how a
  // Windows operator -- where the permission test does not run at all -- was
  // sent to look at modes for a symlink and for an oversized file (#781).
  await withConnectedCredential(async (root) => {
    await writeConnectedTeam(root);
    const path = join(root, "teams", "demo", "config.json");
    if (process.platform !== "win32") {
      await chmod(path, 0o666);
      await assert.rejects(loadConfig("demo"), /must not be writable by group or others/u);
      await unlink(path);
      const target = join(root, "binding-target.json");
      await writeConnectedTeam(root);
      await rename(path, target);
      await symlink(target, path);
      await assert.rejects(loadConfig("demo"), (error) =>
        // NEGATIVE CONTROL, and the whole point: a symlink must not be
        // reported as a permission problem. The old message did exactly that.
        /must not be a symbolic link/u.test(error.message) &&
        !/writable|group or others/u.test(error.message));
      await unlink(path);
      await rename(target, path);
    }
    await writeFile(path, "x".repeat(2 * 1024 * 1024 + 1), { mode: 0o644 });
    await assert.rejects(loadConfig("demo"), (error) =>
      /must not be larger than \d+ bytes/u.test(error.message) &&
      !/writable|symbolic link/u.test(error.message));
  });
});

test("a file fault names the condition that failed, and permissions last", () => {
  // Directly, because the ordering is the fix: the mode test is consulted only
  // after the others, so no message above it can be about permissions -- which
  // is what makes the win32 case (where it is never consulted) safe.
  const stats = (over = {}) => ({
    isSymbolicLink: () => false, isFile: () => true, size: 10, mode: 0o600, ...over,
  });
  assert.equal(authorityFileFault(stats(), { maxBytes: 100, privateFile: true }), null);
  assert.match(
    authorityFileFault(stats({ isSymbolicLink: () => true }), { maxBytes: 100 }),
    /symbolic link/u);
  assert.match(
    authorityFileFault(stats({ isFile: () => false }), { maxBytes: 100 }), /regular file/u);
  assert.match(
    authorityFileFault(stats({ size: 101 }), { maxBytes: 100 }), /larger than 100 bytes/u);
  // A symlink that is ALSO group-writable reports the symlink: the caller can
  // only act on one, and the one it can act on is the one that is true on
  // every platform.
  assert.match(
    authorityFileFault(stats({ isSymbolicLink: () => true, mode: 0o666 }), { maxBytes: 100 }),
    /symbolic link/u);
  if (process.platform !== "win32") {
    assert.match(
      authorityFileFault(stats({ mode: 0o666 }), { maxBytes: 100, privateFile: true }),
      /readable or writable by group or others/u);
    assert.match(
      authorityFileFault(stats({ mode: 0o666 }), { maxBytes: 100 }),
      /must not be writable by group or others/u);

    // The mode it HAS. #804: a machine that joined on an older version carries
    // a 0664 config, upgrading does not rewrite it, and the operator was told
    // which bits are forbidden without being told which ones are set.
    assert.match(
      authorityFileFault(stats({ mode: 0o664 }), { maxBytes: 100 }), /\(it is 0664\)/u);
    assert.match(
      authorityFileFault(stats({ mode: 0o666 }), { maxBytes: 100, privateFile: true }),
      /\(it is 0666\)/u);
    // Four digits, so it can be compared with `stat` output without arithmetic
    // -- and so a setuid bit shows up rather than being masked away.
    assert.match(
      authorityFileFault(stats({ mode: 0o4664 }), { maxBytes: 100 }), /\(it is 4664\)/u);
  }
});

test("the permission fault carries the command that clears it, and nothing else does", () => {
  const stats = (over = {}) => ({
    isSymbolicLink: () => false, isFile: () => true, size: 10, mode: 0o600, ...over,
  });
  if (process.platform === "win32") return;

  // The two faults a mode change fixes, and the two different remedies. `go-w`
  // for the binding and `go-rwx` for the credential: the checks differ, so the
  // commands do.
  assert.equal(authorityFileRemedy(stats({ mode: 0o664 }), {}), "chmod go-w");
  assert.equal(
    authorityFileRemedy(stats({ mode: 0o640 }), { privateFile: true }), "chmod go-rwx");

  // Nothing to type. Offering `chmod` for these would send someone to do the
  // wrong thing confidently, which is worse than saying less.
  assert.equal(authorityFileRemedy(stats({ isSymbolicLink: () => true, mode: 0o666 }), {}), null);
  assert.equal(authorityFileRemedy(stats({ isFile: () => false, mode: 0o666 }), {}), null);
  // Already correct: no fault, so no remedy.
  assert.equal(authorityFileRemedy(stats({ mode: 0o644 }), {}), null);
  assert.equal(authorityFileRemedy(stats({ mode: 0o600 }), { privateFile: true }), null);

  // The pair must agree. A remedy offered where there is no fault, or withheld
  // where there is one, is the drift this function pair exists to prevent --
  // the same drift #781 fixed between the sentence and the condition.
  for (const mode of [0o600, 0o640, 0o644, 0o660, 0o664, 0o666, 0o700, 0o777]) {
    for (const privateFile of [false, true]) {
      const fault = authorityFileFault(stats({ mode }), { maxBytes: 100, privateFile });
      const remedy = authorityFileRemedy(stats({ mode }), { privateFile });
      assert.equal(
        remedy !== null, fault !== null,
        `mode 0${mode.toString(8)} privateFile=${privateFile}: fault=${fault} remedy=${remedy}`);
    }
  }
});

test("the remedy we print is a command that runs, on a path that fights back", async () => {
  if (process.platform === "win32") return;

  // THE PRODUCTION ENTRY, not the pieces beside it. An earlier version of this
  // test built the command itself out of `authorityFileRemedy` and
  // `shellQuote` -- which proves those two work and says nothing about whether
  // the sentence production emits uses either. Deleting the `shellQuote` call
  // from both throw sites left it green. This drives `loadConfig`, takes the
  // message it actually throws, and cuts the command out of that.
  //
  // A team name may contain a space and a single quote -- lib/validate.sh
  // rejects only empty, `.`, `..`, `/`, `\\`, a leading `-`, and control
  // characters -- and the store sits under $HOME, which is outside our control
  // entirely.
  const root = await mkdtemp(join(tmpdir(), "agmsg-remedy-"));
  const previousConnection = process.env.AGMSG_SYNC_CONNECTION_DIR;
  const previousSkill = process.env.SKILL_DIR;
  try {
    const team = "a b's team";
    const dir = join(root, "teams", team);
    await mkdir(dir, { recursive: true });
    const target = join(dir, "config.json");
    const bystander = join(root, "bystander");
    await writeFile(target, JSON.stringify({ local_team: team }));
    await writeFile(bystander, "{}\n");
    await chmod(target, 0o664);
    await chmod(bystander, 0o664);

    process.env.AGMSG_SYNC_CONNECTION_DIR = root;
    delete process.env.SKILL_DIR;

    // The premise: production refuses this file, and says so with a command.
    // Without asserting it, a message that stopped offering one would leave the
    // rest of this test skipping quietly.
    let message = null;
    await assert.rejects(() => loadConfig(team), (error) => {
      message = error.message;
      return true;
    });
    assert.match(message, /must not be writable by group or others \(it is 0664\)/u);
    assert.ok(message.includes(" — fix it with: "), `no remedy offered: ${message}`);

    const command = message.split(" — fix it with: ")[1];
    const ran = spawnSync("sh", ["-c", command], { encoding: "utf8" });
    assert.equal(ran.status, 0, `printed command failed: ${command}\n${ran.stderr}`);

    const after = await stat(target);
    // It changed, into a mode the engine accepts, stated the way it states it.
    assert.notEqual(after.mode & 0o7777, 0o664);
    assert.equal(after.mode & 0o022, 0);
    assert.equal(authorityFileFault(after, { maxBytes: 100, privateFile: false }), null);
    // And only it. Unquoted, the command would have split at the space and been
    // about a different file, or about several.
    assert.equal((await stat(bystander)).mode & 0o7777, 0o664);
  } finally {
    if (previousConnection === undefined) delete process.env.AGMSG_SYNC_CONNECTION_DIR;
    else process.env.AGMSG_SYNC_CONNECTION_DIR = previousConnection;
    if (previousSkill === undefined) delete process.env.SKILL_DIR;
    else process.env.SKILL_DIR = previousSkill;
    await rm(root, { recursive: true, force: true });
  }
});

test("shellQuote survives what the validator lets through", () => {
  if (process.platform === "win32") return;

  // Round-trip through a real shell rather than comparing to an expected
  // string: the question is what the pasting shell does with it, and an
  // expected-string assertion would only re-state the implementation.
  for (const value of [
    "/plain/path",
    "/with a space/config.json",
    "/with'a'quote/config.json",
    "/both it's here/config.json",
    "/$(touch pwned)/config.json",
    "/back\\slash/config.json",
  ]) {
    const out = spawnSync("sh", ["-c", `printf %s ${shellQuote(value)}`], { encoding: "utf8" });
    assert.equal(out.status, 0, `shell rejected ${shellQuote(value)}`);
    assert.equal(out.stdout, value, `did not round-trip: ${value}`);
  }
});

test("a driver failure names the binding, or says why it cannot be named", async () => {
  // THE PRODUCTION ENTRY, not the helper beside it: `driver()` resolves the
  // binding path itself, so this drives the same call a sync makes.
  //
  // Two cases, and the second is the one that was silent. `teamConfigPath`
  // throws without a connection root, and a caller that has none still has to
  // run -- so the run continues either way, and the difference is what the
  // failure message can say. Returning `undefined` and dropping the reason is
  // what #802 collects; reverting to it turns the second half of this red.
  const root = await mkdtemp(join(tmpdir(), "agmsg-binding-"));
  const previousDriver = process.env.AGMSG_SYNC_DRIVER;
  const previousConnection = process.env.AGMSG_SYNC_CONNECTION_DIR;
  const previousSkill = process.env.SKILL_DIR;
  try {
    const script = join(root, "driver.sh");
    // Exits non-zero with NOTHING on stderr, so the fallback diagnostic -- the
    // one that names the binding -- is the sentence under test.
    await writeFile(script, "#!/usr/bin/env bash\ncat > /dev/null\nexit 9\n", { mode: 0o755 });
    process.env.AGMSG_SYNC_DRIVER = script;
    const config = {
      local_team: "t", server_instance_id: "018f3f7e-0000-7000-8000-000000000001",
      remote_team_id: "018f3f7e-0000-7000-8000-000000000002", protocol_version: 1,
    };

    process.env.AGMSG_SYNC_CONNECTION_DIR = root;
    delete process.env.SKILL_DIR;
    await assert.rejects(() => driver("prepare", config, []), (error) =>
      error.message.includes(join(root, "teams", "t", "config.json")) &&
      /failed for team 't'/u.test(error.message));

    // No connection root: the path cannot be resolved. The run still reaches
    // the driver and still reports its exit -- and now says WHY there is no
    // path instead of quietly leaving the sentence short.
    delete process.env.AGMSG_SYNC_CONNECTION_DIR;
    delete process.env.SKILL_DIR;
    await assert.rejects(() => driver("prepare", config, []), (error) =>
      /failed for team 't' \(exit 9\)/u.test(error.message) &&
      /its path could not be resolved: sync connection root is unavailable/u.test(error.message));
  } finally {
    if (previousDriver === undefined) delete process.env.AGMSG_SYNC_DRIVER;
    else process.env.AGMSG_SYNC_DRIVER = previousDriver;
    if (previousConnection === undefined) delete process.env.AGMSG_SYNC_CONNECTION_DIR;
    else process.env.AGMSG_SYNC_CONNECTION_DIR = previousConnection;
    if (previousSkill === undefined) delete process.env.SKILL_DIR;
    else process.env.SKILL_DIR = previousSkill;
    if (!root.startsWith(tmpdir())) throw new Error("unsafe test root");
    await rm(root, { recursive: true, force: true });
  }
});

test("an unreadable age identity says which condition failed, and keeps the parser's own reason", async () => {
  // The real entry point, not a helper beside it. Reverting the change in
  // sync-cipher.mjs turns each of the first three red; the fourth is here to
  // pin what must NOT change -- the parser's own reason already survived the
  // catch on the base, and a fix that started routing it through the generic
  // sentence would be a regression this file would otherwise not notice.
  const root = await mkdtemp(join(tmpdir(), "agmsg-identity-"));
  try {
    const missing = join(root, "absent.key");
    assert.throws(() => readNativeAgeIdentity(missing), (error) =>
      /was not found/u.test(error.message) &&
      error.message.includes(missing) &&
      !/securely readable/u.test(error.message));

    const directory = join(root, "a-directory");
    await mkdir(directory);
    assert.throws(() => readNativeAgeIdentity(directory), (error) =>
      /must be a regular file/u.test(error.message) &&
      error.message.includes(directory) &&
      !/securely readable|group or others/u.test(error.message));

    const malformedPath = join(root, "malformed.key");
    await writeFile(malformedPath, "not an age key\nnor is this\n", { mode: 0o600 });
    assert.throws(() => readNativeAgeIdentity(malformedPath), (error) =>
      // The parser's own CipherStateError, unchanged: state "malformed", and
      // NOT the privacy sentence. This already held before this change.
      error.state === "malformed" && !/securely readable/u.test(error.message));

    if (process.platform !== "win32") {
      const loose = join(root, "loose.key");
      await writeFile(loose, "x\n", { mode: 0o666 });
      assert.throws(() => readNativeAgeIdentity(loose), (error) =>
        /readable or writable by group or others/u.test(error.message) &&
        error.message.includes(loose) &&
        !/regular file|was not found/u.test(error.message));
    }
  } finally {
    if (!root.startsWith(tmpdir())) throw new Error("unsafe test root");
    await rm(root, { recursive: true, force: true });
  }
});

test("the rename script says which condition failed, and names the file", async () => {
  // Driven as the script, because that is how it runs. A helper extracted for
  // the test would leave the file's own entry point unbound -- which is what
  // this test exists to stop.
  const root = await mkdtemp(join(tmpdir(), "agmsg-rename-"));
  try {
    const directory = join(root, "remote-sync");
    await mkdir(directory, { recursive: true });
    const source = join(directory, "old.json");
    const script = fileURLToPath(
      new URL("../scripts/internal/rename-sync-config.mjs", import.meta.url));
    const run = () => spawnSync(process.execPath, [script, root, "old", "new"], {
      encoding: "utf8",
    });

    await writeFile(join(root, "elsewhere.json"), "{}\n", { mode: 0o600 });
    await symlink(join(root, "elsewhere.json"), source);
    let result = run();
    assert.notEqual(result.status, 0);
    assert.match(result.stderr, /must not be a symbolic link/u);
    assert.ok(result.stderr.includes(source), "the message names the file");
    assert.doesNotMatch(result.stderr, /group or others/u);
    await unlink(source);

    await mkdir(source);
    result = run();
    assert.notEqual(result.status, 0);
    assert.match(result.stderr, /must be a regular file/u);
    assert.ok(result.stderr.includes(source), "the message names the file");
    assert.doesNotMatch(result.stderr, /symbolic link|group or others/u);
    await rm(source, { recursive: true });

    if (process.platform !== "win32") {
      await writeFile(source, "{}\n", { mode: 0o666 });
      result = run();
      assert.notEqual(result.status, 0);
      assert.match(result.stderr, /must not be readable or writable by group or others/u);
      assert.ok(result.stderr.includes(source), "the message names the file");
      assert.doesNotMatch(result.stderr, /symbolic link|must be a regular file/u);
    }
  } finally {
    if (!root.startsWith(tmpdir())) throw new Error("unsafe test root");
    await rm(root, { recursive: true, force: true });
  }
});

test("a child's ending is named by field, and an out-of-range code is decomposed", () => {
  assert.equal(describeChildExit(7, null), "exit 7");
  assert.equal(describeChildExit(0, "SIGTERM"), "signal SIGTERM");
  assert.equal(describeChildExit(null, null), "no exit status");
  // The reported case: 3840 arrived through `code` with no signal. Both
  // components are shown and NEITHER is asserted as the reading -- under the
  // POSIX encoding this is an exit status of 15, while the report that raised
  // it described a signal, and no one reproducing it has that platform.
  const decomposed = describeChildExit(3840, null);
  assert.match(decomposed, /exit 3840/u);
  assert.match(decomposed, /exit 15/u);
  assert.match(decomposed, /signal 0/u);
});

test("an age-selected binding never synthesizes a plaintext config", async () => {
  await withConnectedCredential(async (root) => {
    const previousStorage = process.env.AGMSG_SYNC_STORAGE_DIR;
    process.env.AGMSG_SYNC_STORAGE_DIR = join(root, "db");
    await writeConnectedTeam(root, { cipher_profile: "age-v1" });
    try {
      await assert.rejects(loadConfig("demo"),
        /selected age-v1.*authenticated sync configuration is missing/u);
      // The engine says "waiting for unlock" to a supervisor by its exit status, which
      // is chosen from this error's code.
      await assert.rejects(loadConfig("demo"), (error) => error.code === "sync-config-missing");
      assert.equal(EXIT_SYNC_CONFIG_MISSING, 12);
      await mkdir(join(root, "db", "remote-sync"), { recursive: true });
      await writeFile(join(root, "db", "remote-sync", "demo.json"),
        `${JSON.stringify({
          format_version: 1,
          local_team: "demo",
          server_url: "https://sync.example",
          server_instance_id: config.server_instance_id,
          remote_team_id: config.remote_team_id,
          protocol_version: 1,
          cipher_profile: "none",
          local_security_history: [{
            local_security_revision: "0",
            effective_from_seq: "1",
            minimum_security_mode: "plaintext-allowed",
          }],
        })}\n`,
        { mode: 0o600 });
      await assert.rejects(loadConfig("demo"),
        /sync configuration cipher does not match.*binding/u);
    } finally {
      if (previousStorage === undefined) delete process.env.AGMSG_SYNC_STORAGE_DIR;
      else process.env.AGMSG_SYNC_STORAGE_DIR = previousStorage;
    }
  });
});

test("unlock snapshot verification is canonical and bound to the pulled team", async () => {
  await withConnectedCredential(async (root) => {
    await writeConnectedTeam(root, { cipher_profile: "age-v1" });
    const snapshot = {
      profile: "age-v1",
      server_instance_id: config.server_instance_id,
      team_id: config.remote_team_id,
      epoch_revision: "0",
      writer_generation: "0",
      authorized_writers: ["epoch-initial"],
      previous_snapshot_sha256: null,
      history: [{
        epoch_revision: "0",
        effective_from_seq: "1",
        cipher: "age-v1",
        key_id: "epoch-initial",
        recipients: ["age1mmqjrejftea4f6xh47lhpc0jn4vw0yuhz349sw2e3sfl22k5gcjsv6xcvp"],
      }],
    };
    const path = join(root, "snapshot.json");
    await writeFile(path, canonicalJson(snapshot), { mode: 0o600 });
    const result = await verifyAgeSnapshot({
      team: "demo",
      // CLI option parsing represents repeatable options as arrays even when
      // exactly one value was supplied.
      "age-snapshot": [path],
    });
    assert.equal(result.snapshot_sha256, ageSnapshotDigest(snapshot));
    assert.equal(result.key_id, "epoch-initial");
    assert.equal(result.recipient, snapshot.history[0].recipients[0]);
    assert.equal(result.key_material_changed, true);
    await writeFile(path, `${JSON.stringify(snapshot, null, 2)}\n`, { mode: 0o600 });
    await assert.rejects(verifyAgeSnapshot({
      team: "demo",
      "age-snapshot": [path],
    }), /RFC 8785 JCS/u);
    await writeFile(path, canonicalJson(snapshot), { mode: 0o600 });
    const next = { ...snapshot, epoch_revision: "1", writer_generation: "1",
      previous_snapshot_sha256: ageSnapshotDigest(snapshot),
      history: [...snapshot.history, { ...snapshot.history[0], epoch_revision: "1",
        effective_from_seq: "3", key_id: "epoch-next" }] };
    const nextPath = join(root, "snapshot-next.json");
    await writeFile(nextPath, canonicalJson(next), { mode: 0o600 });
    const rotated = await verifyAgeSnapshot({ team: "demo",
      "age-snapshot": [path, nextPath] });
    assert.equal(rotated.epoch_revision, "1");
    assert.equal(rotated.snapshot_sha256, ageSnapshotDigest(next));
    assert.equal(rotated.key_material_changed, true);
    await assert.rejects(verifyAgeSnapshot({ team: "demo",
      "age-snapshot": [nextPath, path] }), /missing revision/u);
  });
});

test("ack mapping rejects reversed and duplicate server sequences", () => {
  assert.throws(() => validateAckMapping(candidates, [
    { id: candidates[0].id, server_seq: "2", disposition: "stored" },
    { id: candidates[1].id, server_seq: "1", disposition: "stored" },
  ]), /strictly increasing/u);
  assert.throws(() => validateAckMapping(candidates, [
    { id: candidates[0].id, server_seq: "1", disposition: "stored" },
    { id: candidates[1].id, server_seq: "1", disposition: "stored" },
  ]), /strictly increasing/u);
  assert.throws(() => validateAckMapping(candidates, [
    { id: candidates[0].id, server_seq: "1", disposition: "stored", extra: true },
    { id: candidates[1].id, server_seq: "2", disposition: "stored" },
  ]), /shape/u);
});

test("explicit reprocess walks past a permanent first keyset page", async () => {
  const capabilities = {
    protocol_version: 1, server_instance_id: config.server_instance_id,
    team_id: config.remote_team_id, team_name: "demo", min_available_seq: "0",
    current_seq: "2", next_sequence_boundary: "3", accepted_envelope_versions: [1],
    write_allowed_ciphers: ["none"], policy_revision: "0", effective_from_seq: "1",
    max_blob_bytes: "1048576", policy_history: [{ policy_revision: "0",
      effective_from_seq: "1", accepted_envelope_versions: [1],
      write_allowed_ciphers: ["none"] }],
  };
  const ids = ["550e8400-e29b-41d4-a716-446655440001",
    "550e8400-e29b-41d4-a716-446655440002"];
  const applied = [];
  const driverCall = async (operation, _config, input, extra) => {
    if (operation === "apply") {
      const messages = input.filter((record) => record.type === "sync_pull_message");
      applied.push(...messages.map((record) => record.id));
      return [
        { type: "sync_apply_result", transport_cursor: "2", corrupt_count: 0 },
        ...messages.map((record) => ({
          type: "sync_apply_outcome",
          id: record.id,
          server_seq: record.server_seq,
          status: "authentication_failed",
        })),
      ];
    }
    assert.equal(operation, "reprocess");
    const pageIndex = extra.length === 1 ? 0 : 1;
    if (pageIndex === 1) assert.equal(extra[1], `1:${ids[0]}`);
    const seq = String(pageIndex + 1);
    return [
      { type: "sync_state", driver_generation: "018f3f7e-0000-7000-8000-000000000099",
        transport_cursor: "2" },
      { type: "sync_reprocess_candidate", server_seq: seq, id: ids[pageIndex],
        server_received_at: "2026-07-22T11:00:00.000000Z",
        envelope: { v: 1, cipher: "none", key_id: null, blob: "e30=" },
        prior_status: "authentication_failed" },
      { type: "sync_reprocess_page", next_after: pageIndex === 0 ? `1:${ids[0]}` : null,
        has_more: pageIndex === 0 },
    ];
  };
  const result = await reprocessCycle(config, 1, {
    healthCall: async () => ({ server_instance_id: config.server_instance_id, team_id: config.remote_team_id }),
    requestCall: async () => capabilities,
    driverCall,
    evaluateCall: async () => ({ status: "authentication_failed", reason: "still blocked",
      policy_revision: "0", local_security_revision: "0" }),
    eventCall: async () => {},
    logApplyCall: async () => {},
  });
  assert.deepEqual(applied, ids);
  assert.equal(result.imported_count, 0);
  assert.equal(result.blocking_remaining, true);
});

test("reprocess completion counts imported outcomes and requires empty blocking quarantine", async () => {
  const capabilities = {
    protocol_version: 1, server_instance_id: config.server_instance_id,
    team_id: config.remote_team_id, team_name: "demo", min_available_seq: "0",
    current_seq: "1", next_sequence_boundary: "2", accepted_envelope_versions: [1],
    write_allowed_ciphers: ["none"], policy_revision: "0", effective_from_seq: "1",
    max_blob_bytes: "1048576", policy_history: [{ policy_revision: "0",
      effective_from_seq: "1", accepted_envelope_versions: [1],
      write_allowed_ciphers: ["none"] }],
  };
  const id = "550e8400-e29b-41d4-a716-446655440001";
  let imported = false;
  const result = await reprocessCycle(config, 100, {
    healthCall: async () => ({ server_instance_id: config.server_instance_id, team_id: config.remote_team_id }),
    requestCall: async () => capabilities,
    driverCall: async (operation, _config, input) => {
      if (operation === "apply") {
        imported = true;
        return [
          { type: "sync_apply_result", transport_cursor: "1", corrupt_count: 0 },
          { type: "sync_apply_outcome", id, server_seq: "1", status: "imported" },
        ];
      }
      assert.equal(operation, "reprocess");
      return [
        { type: "sync_state", driver_generation: "generation-1", transport_cursor: "1" },
        ...(!imported ? [{
          type: "sync_reprocess_candidate", server_seq: "1", id,
          server_received_at: "2026-07-22T11:00:00.000000Z",
          envelope: { v: 1, cipher: "none", key_id: null, blob: "e30=" },
          prior_status: "authentication_failed",
        }] : []),
        { type: "sync_reprocess_page", next_after: null, has_more: false },
      ];
    },
    evaluateCall: async () => ({ status: "importable", projection: {
      body: "recovered", created_at: "2026-07-22T11:00:00.000000Z",
      from_agent: "alice", to_agent: "bob",
    }, policy_revision: "0", local_security_revision: "0" }),
    eventCall: async () => {},
    logApplyCall: async () => {},
  });
  assert.equal(result.count, 1);
  assert.equal(result.imported_count, 1);
  assert.equal(result.blocking_remaining, false);
});

test("reprocess routes recovered roster mutations away from message storage", async () => {
  const capabilities = {
    protocol_version: 1, server_instance_id: config.server_instance_id,
    team_id: config.remote_team_id, team_name: "demo", min_available_seq: "0",
    current_seq: "2", next_sequence_boundary: "3", accepted_envelope_versions: [1],
    write_allowed_ciphers: ["age-v1"], policy_revision: "0", effective_from_seq: "1",
    max_blob_bytes: "1048576", policy_history: [{ policy_revision: "0",
      effective_from_seq: "1", accepted_envelope_versions: [1],
      write_allowed_ciphers: ["age-v1"] }],
  };
  const rosterId = "80dc98aa-a3a1-4a75-becb-9397347875b0";
  const messageId = "900f3ee4-eca6-44a1-a288-4e9c72b941ac";
  let rosterApplied = false;
  let messageApplied = false;
  const result = await reprocessCycle(config, 100, {
    healthCall: async () => ({ server_instance_id: config.server_instance_id, team_id: config.remote_team_id }),
    requestCall: async () => capabilities,
    driverCall: async (operation, _config, input) => {
      if (operation === "apply") {
        assert.deepEqual(input.map((record) => record.id).filter(Boolean), [rosterId, messageId]);
        assert.deepEqual(input.at(-1), { type: "sync_pull_cursor", next_after: "2" });
        messageApplied = true;
        return [
          { type: "sync_apply_result", transport_cursor: "2", corrupt_count: 0 },
          { type: "sync_apply_outcome", id: rosterId, server_seq: "1", status: "imported" },
          { type: "sync_apply_outcome", id: messageId, server_seq: "2", status: "imported" },
        ];
      }
      assert.equal(operation, "reprocess");
      return [
        { type: "sync_state", driver_generation: "generation-1", transport_cursor: "2" },
        ...(!rosterApplied || !messageApplied ? [{
          type: "sync_reprocess_candidate", server_seq: "1", id: rosterId,
          server_received_at: "2026-07-30T20:33:33.000000Z",
          envelope: { v: 1, cipher: "age-v1", key_id: "epoch-initial", blob: "roster" },
          prior_status: "unsupported_cipher",
        }, {
          type: "sync_reprocess_candidate", server_seq: "2", id: messageId,
          server_received_at: "2026-07-30T20:33:43.000000Z",
          envelope: { v: 1, cipher: "age-v1", key_id: "epoch-initial", blob: "message" },
          prior_status: "unsupported_cipher",
        }] : []),
        { type: "sync_reprocess_page", next_after: null, has_more: false },
      ];
    },
    rosterDriverCall: async (operation, _config, input) => {
      assert.equal(operation, "apply");
      assert.deepEqual(input.map((record) => record.id).filter(Boolean), [rosterId]);
      assert.deepEqual(input.at(-1), { type: "sync_pull_cursor", next_after: "2" });
      rosterApplied = true;
      return [{ type: "roster_sync_apply_outcome", id: rosterId,
        server_seq: "1", status: "imported" }];
    },
    evaluateCall: async (_config, _capabilities, message) => message.id === rosterId ? ({
      status: "importable", projection: {
        kind: "member_joined",
        mutation_id: "019fb4bb-7948-7520-8c16-ab64753e2012",
        member_id: "019fb4bb-7948-7ce9-8e4f-61229dc726cf",
        name: "dana", occurred_at: "2026-07-30T20:33:33.000000Z",
      }, policy_revision: "0", local_security_revision: "0",
    }) : ({
      status: "importable", projection: {
        body: "first sealed message", created_at: "2026-07-30T20:33:43.000000Z",
        from_agent: "dana", to_agent: "dana",
      }, policy_revision: "0", local_security_revision: "0",
    }),
    eventCall: async () => {},
    logApplyCall: async () => {},
  });
  assert.equal(result.count, 2);
  assert.equal(result.imported_count, 2);
  assert.equal(result.blocking_remaining, false);
});

test("reprocess preserves server order across roster mutations and rotations", async () => {
  const capabilities = {
    ...capsFor(["age-v1"]), current_seq: "6", next_sequence_boundary: "7",
  };
  const ids = Array.from({ length: 6 }, (_, index) =>
    `550e8400-e29b-41d4-a716-44665544000${index + 1}`);
  let completed = false;
  let activeEpoch = 0;
  const rosterOrder = [];
  const result = await reprocessCycle(config, 100, {
    healthCall: async () => ({ server_instance_id: config.server_instance_id, team_id: config.remote_team_id }),
    requestCall: async () => capabilities,
    driverCall: async (operation, _config, input) => {
      if (operation === "apply") {
        assert.deepEqual(input.filter((record) => record.id).map((record) => record.server_seq),
          ["1", "2", "3", "4", "5", "6"]);
        completed = true;
        return [{ type: "sync_apply_result", transport_cursor: "6", corrupt_count: 0 },
          ...ids.map((id, index) => ({ type: "sync_apply_outcome", id,
            server_seq: String(index + 1), status: "imported" }))];
      }
      assert.equal(operation, "reprocess");
      return [
        { type: "sync_state", driver_generation: "generation-ordered", transport_cursor: "6" },
        ...(!completed ? ids.map((id, index) => ({ type: "sync_reprocess_candidate",
          server_seq: String(index + 1), id,
          server_received_at: "2026-07-30T20:33:33.000000Z",
          envelope: { v: 1, cipher: "age-v1", key_id: "epoch-initial", blob: id },
          prior_status: "pending_key" })) : []),
        { type: "sync_reprocess_page", next_after: null, has_more: false },
      ];
    },
    rosterDriverCall: async (operation, _config, input) => {
      assert.equal(operation, "apply");
      rosterOrder.push(...input.filter((record) => record.id).map((record) => record.server_seq));
      return [];
    },
    activateKeyRotationsCall: async () => { activeEpoch += 1; },
    evaluateCall: async (_config, _capabilities, message) => {
      const seq = Number(message.server_seq);
      if (seq === 2 || seq === 5) return { status: "importable", projection: {
        kind: "key_rotated", mutation_id: `018f3f7e-0000-7000-8000-00000000002${seq}`,
        epoch: String(seq === 2 ? 1 : 2), key_id: `epoch-${seq}`,
        fingerprint: "a".repeat(64), occurred_at: "2026-07-30T20:33:33.000000Z",
      }, policy_revision: "0", local_security_revision: "0" };
      if (seq === 4) {
        assert.equal(activeEpoch, 1);
        return { status: "importable", projection: { body: "after rotation",
          created_at: "2026-07-30T20:33:33.000000Z", from_agent: "a", to_agent: "b" },
        policy_revision: "0", local_security_revision: "0" };
      }
      return { status: "importable", projection: { kind: "member_joined",
        mutation_id: `018f3f7e-0000-7000-8000-00000000001${seq}`,
        member_id: `018f3f7e-0000-7000-8000-00000000003${seq}`,
        name: `member-${seq}`, occurred_at: "2026-07-30T20:33:33.000000Z" },
      policy_revision: "0", local_security_revision: "0" };
    },
    eventCall: async () => {}, logApplyCall: async () => {},
  });
  assert.deepEqual(rosterOrder, ["1", "2", "3", "5", "6"]);
  assert.equal(activeEpoch, 2);
  assert.equal(result.imported_count, 6);
});

test("reprocess does not advance storage when an ordered roster flush fails", async () => {
  const ids = ["550e8400-e29b-41d4-a716-446655440001",
    "550e8400-e29b-41d4-a716-446655440002"];
  let storageApplied = false;
  let activated = false;
  await assert.rejects(reprocessCycle(config, 100, {
    healthCall: async () => ({ server_instance_id: config.server_instance_id, team_id: config.remote_team_id }),
    requestCall: async () => ({ ...capsFor(["age-v1"]), current_seq: "2",
      next_sequence_boundary: "3" }),
    driverCall: async (operation) => {
      if (operation === "apply") { storageApplied = true; return []; }
      return [{ type: "sync_state", driver_generation: "generation-fail", transport_cursor: "2" },
        ...ids.map((id, index) => ({ type: "sync_reprocess_candidate",
          server_seq: String(index + 1), id,
          server_received_at: "2026-07-30T20:33:33.000000Z",
          envelope: { v: 1, cipher: "age-v1", key_id: "epoch-initial", blob: id },
          prior_status: "pending_key" })),
        { type: "sync_reprocess_page", next_after: null, has_more: false }];
    },
    rosterDriverCall: async () => { throw new Error("roster append failed"); },
    activateKeyRotationsCall: async () => { activated = true; },
    evaluateCall: async (_config, _capabilities, message) => ({ status: "importable",
      projection: message.server_seq === "1" ? { kind: "member_joined",
        mutation_id: "018f3f7e-0000-7000-8000-000000000011",
        member_id: "018f3f7e-0000-7000-8000-000000000031", name: "member-1",
        occurred_at: "2026-07-30T20:33:33.000000Z" } : { kind: "key_rotated",
        mutation_id: "018f3f7e-0000-7000-8000-000000000022", epoch: "1",
        key_id: "epoch-1", fingerprint: "a".repeat(64),
        occurred_at: "2026-07-30T20:33:33.000000Z" },
      policy_revision: "0", local_security_revision: "0" }),
    eventCall: async () => {}, logApplyCall: async () => {},
  }), /roster append failed/u);
  assert.equal(storageApplied, false);
  assert.equal(activated, false);
});

test("explicit reprocess rejects an unbounded walk through duplicate server sequences", async () => {
  const capabilities = {
    protocol_version: 1, server_instance_id: config.server_instance_id,
    team_id: config.remote_team_id, team_name: "demo", min_available_seq: "0",
    current_seq: "2", next_sequence_boundary: "3", accepted_envelope_versions: [1],
    write_allowed_ciphers: ["none"], policy_revision: "0", effective_from_seq: "1",
    max_blob_bytes: "1048576", policy_history: [{ policy_revision: "0",
      effective_from_seq: "1", accepted_envelope_versions: [1],
      write_allowed_ciphers: ["none"] }],
  };
  const ids = ["550e8400-e29b-41d4-a716-446655440001",
    "550e8400-e29b-41d4-a716-446655440002"];
  let pageIndex = 0;
  await assert.rejects(() => reprocessCycle(config, 1, {
    healthCall: async () => ({ server_instance_id: config.server_instance_id, team_id: config.remote_team_id }),
    requestCall: async () => capabilities,
    driverCall: async (operation) => {
      if (operation === "apply") {
        return [{ type: "sync_apply_result", transport_cursor: "2", corrupt_count: 0 }];
      }
      const id = ids[pageIndex];
      pageIndex += 1;
      return [
        { type: "sync_state", driver_generation: "018f3f7e-0000-7000-8000-000000000099",
          transport_cursor: "2" },
        { type: "sync_reprocess_candidate", server_seq: "1", id,
          server_received_at: "2026-07-22T11:00:00.000000Z",
          envelope: { v: 1, cipher: "none", key_id: null, blob: "e30=" },
          prior_status: "authentication_failed" },
        { type: "sync_reprocess_page", next_after: pageIndex === 1 ? `1:${id}` : null,
          has_more: pageIndex === 1 },
      ];
    },
    evaluateCall: async () => ({ status: "authentication_failed", reason: "still blocked",
      policy_revision: "0", local_security_revision: "0" }),
    eventCall: async () => {}, logApplyCall: async () => {},
  }), /one server sequence to multiple wire ids/u);
});

test("scoped reprocess rejects an unbounded pending-count walk before applying anything (#1323 review)", async () => {
  // The pending-count walk (scope set) runs BEFORE the bounded processing walk
  // below it and shares its authenticatedSequenceSpace bound, but had no page
  // limit of its own -- a driver that keeps answering has_more:true with a
  // fabricated, ever-advancing server_seq/next_after would spin here forever,
  // before the processing walk's own guard is ever reached. Each page here
  // returns a new, validly-shaped, strictly-advancing candidate and never sets
  // has_more:false, so the only thing that can stop this walk is its own
  // bound.
  const capabilities = {
    protocol_version: 1, server_instance_id: config.server_instance_id,
    team_id: config.remote_team_id, team_name: "demo", min_available_seq: "0",
    current_seq: "2", next_sequence_boundary: "3", accepted_envelope_versions: [1],
    write_allowed_ciphers: ["none"], policy_revision: "0", effective_from_seq: "1",
    max_blob_bytes: "1048576", policy_history: [{ policy_revision: "0",
      effective_from_seq: "1", accepted_envelope_versions: [1],
      write_allowed_ciphers: ["none"] }],
  };
  let pageIndex = 0;
  await assert.rejects(() => reprocessCycle(config, 1, {
    healthCall: async () => ({ server_instance_id: config.server_instance_id, team_id: config.remote_team_id }),
    requestCall: async () => capabilities,
    driverCall: async () => {
      pageIndex += 1;
      // Hex, not decimal, padded to fill the full 12-char segment: a decimal
      // counter would grow past 4 digits eventually and break UUID_V4's fixed
      // width, which would stop this fixture's loop for an unrelated reason
      // (an invalid id) rather than by the bound this test exists to prove.
      const id = `550e8400-e29b-41d4-a716-${pageIndex.toString(16).padStart(12, "0")}`;
      return [
        { type: "sync_state", driver_generation: "018f3f7e-0000-7000-8000-000000000099",
          transport_cursor: "2" },
        { type: "sync_reprocess_candidate", server_seq: String(pageIndex), id,
          server_received_at: "2026-07-22T11:00:00.000000Z",
          envelope: { v: 1, cipher: "none", key_id: null, blob: "e30=" },
          prior_status: "authentication_failed" },
        { type: "sync_reprocess_page", next_after: `${pageIndex}:${id}`, has_more: true },
      ];
    },
    evaluateCall: async () => ({ status: "authentication_failed", reason: "still blocked",
      policy_revision: "0", local_security_revision: "0" }),
    eventCall: async () => {}, logApplyCall: async () => {},
  }, "malformed"), /pending count walk exceeds authenticated sequence space/u);
});

test("Stage-2 roster, update batches, and response pages are canonical", () => {
  const members = [{ member_id: "018f3f7e-0000-7000-8000-000000000010", name: "worker-1" }];
  assert.deepEqual(validateMembers(config, {
    protocol_version: 1, server_instance_id: config.server_instance_id,
    team_id: config.remote_team_id, min_available_seq: "0", members_revision: "1",
    members: [{ ...members[0], registrations: [] }],
  }), members);
  const exact = Array.from({ length: 1001 }, (_, index) =>
    `550e8400-e29b-41d4-a716-${String(index).padStart(12, "0")}`);
  const batches = readStateUpdateBatches(members, [
    { type: "sync_read_frontier", member_id: members[0].member_id, server_seq: "7" },
    ...exact.map((wire_id) => ({ type: "sync_read_exact", member_id: members[0].member_id, wire_id })),
  ]);
  assert.equal(batches.length, 2);
  assert.equal(batches[0][0].exact_wire_ids.length, 1000);
  assert.equal(batches[1][0].exact_wire_ids.length, 1);

  assert.doesNotThrow(() => validateReadStatePage(config, {
    protocol_version: 1, server_instance_id: config.server_instance_id,
    team_id: config.remote_team_id, min_available_seq: "4", current_seq: "9",
    items: [{ kind: "frontier", member_id: members[0].member_id, server_seq: "7" }],
    next_page_after: { member_id: members[0].member_id, kind: "frontier" }, has_more: true,
  }, 1));
  assert.throws(() => validateReadStatePage(config, {
    protocol_version: 1, server_instance_id: config.server_instance_id,
    team_id: config.remote_team_id, min_available_seq: "4", current_seq: "9",
    items: [{ kind: "frontier", member_id: members[0].member_id, server_seq: "3" }],
    next_page_after: null, has_more: false,
  }, 1), /item is invalid/u);
  const after = { member_id: members[0].member_id, kind: "frontier" };
  assert.throws(() => validateReadStatePage(config, {
    protocol_version: 1, server_instance_id: config.server_instance_id,
    team_id: config.remote_team_id, min_available_seq: "4", current_seq: "9",
    items: [{ kind: "frontier", member_id: members[0].member_id, server_seq: "7" }],
    next_page_after: { member_id: members[0].member_id, kind: "frontier" }, has_more: true,
  }, 1, after), /page order/u);
  assert.throws(() => validateReadStatePage(config, {
    protocol_version: 1, server_instance_id: config.server_instance_id,
    team_id: config.remote_team_id, min_available_seq: "4", current_seq: "9",
    items: [], next_page_after: null, has_more: true,
  }, 1), /response is invalid/u);
});

test("Stage-2 capability is optional and blocked members emit no mutation", () => {
  assert.equal(stage2ReadStateSupported([{
    type: "sync_driver_capabilities", capabilities: ["stage1-sync"],
  }]), false);
  assert.equal(stage2ReadStateSupported([{
    type: "sync_driver_capabilities", capabilities: ["stage1-sync", "stage2-read-state"],
  }]), true);
  const member = { member_id: "018f3f7e-0000-7000-8000-000000000010", name: "worker-1" };
  assert.deepEqual(readStateUpdateBatches([member], [{
    type: "sync_read_blocked", member_id: member.member_id,
    reason: "read-state-limit-exceeded",
  }]), [[]]);
});

test("resync framing rejects duplicate keys and inconsistent audits", () => {
  assert.throws(() => parseStrictJsonl(
    '{"type":"sync_resync_status","type":"sync_resync_status"}\n'), /duplicate key/u);
  assert.throws(() => parseStrictJsonl(
    '{"type":"sync_resync_status","audit":{"gap_end":"5","gap_end":"6"}}\n'),
  /duplicate key/u);
  const generation = "018f3f7e-0000-7000-8000-000000000099";
  const status = { type: "sync_resync_status", driver_generation: generation,
    transport_cursor: "5", audit: { expected_transport_cursor: "0", accepted_floor: "5",
      gap_start: "1", gap_end: "5", reason: "retention-gap-accepted" } };
  assert.deepEqual(validateResyncStatus([status], "5"), status);
  assert.throws(() => validateResyncStatus([{ ...status,
    audit: { ...status.audit, gap_start: "2" } }], "5"), /inconsistent/u);
  assert.throws(() => validateResyncStatus([{ ...status, extra: true }], "5"), /shape/u);
  const result = { type: "sync_resync_result", driver_generation: generation,
    expected_transport_cursor: "0", transport_cursor: "5", accepted_floor: "5",
    gap_start: "1", gap_end: "5", reason: "retention-gap-accepted" };
  assert.deepEqual(validateResyncResult([result], status, "5"), result);
});

test("resync requires an authenticated 410 before atomically accepting a gap", async () => {
  const generation = "018f3f7e-0000-7000-8000-000000000099";
  const operations = [];
  const capabilities = {
    protocol_version: 1, server_instance_id: config.server_instance_id,
    team_id: config.remote_team_id, team_name: "demo", min_available_seq: "5",
    current_seq: "7", next_sequence_boundary: "8", accepted_envelope_versions: [1],
    write_allowed_ciphers: ["none"], policy_revision: "0", effective_from_seq: "1",
    max_blob_bytes: "1048576", policy_history: [{ policy_revision: "0",
      effective_from_seq: "1", accepted_envelope_versions: [1], write_allowed_ciphers: ["none"] }],
  };
  const result = await resyncCycle(config, "5", {
    driverCall: async (operation, _config, input, extra) => {
      operations.push(operation);
      if (operation === "capabilities") return [{ type: "sync_driver_capabilities",
        capabilities: ["stage1-sync", "stage1-resync"] }];
      if (operation === "resync-status") {
        assert.deepEqual(extra, ["5"]);
        return [{ type: "sync_resync_status", driver_generation: generation,
          transport_cursor: "0", audit: null }];
      }
      assert.equal(operation, "resync");
      assert.deepEqual(input, [{ type: "sync_resync", expected_transport_cursor: "0",
        min_available_seq: "5", current_seq: "7", reason: "retention-gap-accepted" }]);
      return [{ type: "sync_resync_result", driver_generation: generation,
        expected_transport_cursor: "0", transport_cursor: "5", accepted_floor: "5",
        gap_start: "1", gap_end: "5", reason: "retention-gap-accepted" }];
    },
    requestCall: async (_config, path) => {
      if (path === "/v1/capabilities") return capabilities;
      const error = new Error("retained");
      error.status = 410; error.code = "resync-required";
      error.body = { protocol_version: 1, server_instance_id: config.server_instance_id,
        team_id: config.remote_team_id, min_available_seq: "5",
        error: { code: "resync-required", details: { after: "0", min_available_seq: "5" } } };
      throw error;
    },
    eventCall: async () => {},
  });
  assert.equal(result.transport_cursor, "5");
  assert.deepEqual(operations, ["capabilities", "resync-status", "resync"]);
});

test("resync output-loss retry returns the immutable audit without replaying 410", async () => {
  const generation = "018f3f7e-0000-7000-8000-000000000099";
  let messageRequest = false;
  const result = await resyncCycle(config, "5", {
    driverCall: async (operation) => {
      if (operation === "capabilities") return [{ type: "sync_driver_capabilities",
        capabilities: ["stage1-sync", "stage1-resync"] }];
      assert.equal(operation, "resync-status");
      return [{ type: "sync_resync_status", driver_generation: generation,
        transport_cursor: "5", audit: { expected_transport_cursor: "0", accepted_floor: "5",
          gap_start: "1", gap_end: "5", reason: "retention-gap-accepted" } }];
    },
    requestCall: async (_config, path) => {
      if (path !== "/v1/capabilities") messageRequest = true;
      return { protocol_version: 1, server_instance_id: config.server_instance_id,
        team_id: config.remote_team_id, team_name: "demo", min_available_seq: "5",
        current_seq: "7", next_sequence_boundary: "8", accepted_envelope_versions: [1],
        write_allowed_ciphers: ["none"], policy_revision: "0", effective_from_seq: "1",
        max_blob_bytes: "1048576", policy_history: [{ policy_revision: "0",
          effective_from_seq: "1", accepted_envelope_versions: [1], write_allowed_ciphers: ["none"] }] };
    },
    eventCall: async () => {},
  });
  assert.equal(messageRequest, false);
  assert.deepEqual(result, { type: "sync_resync_result", driver_generation: generation,
    expected_transport_cursor: "0", transport_cursor: "5", accepted_floor: "5",
    gap_start: "1", gap_end: "5", reason: "retention-gap-accepted" });
});

test("resync remains optional for Stage-1 drivers", () => {
  assert.equal(stage1ResyncSupported([{ type: "sync_driver_capabilities",
    capabilities: ["stage1-sync"] }]), false);
});

test("Stage-1-only driver skips the optional Stage-2 network path", async () => {
  const events = [];
  await readStateCycle(config, 100, {
    driverCall: async (operation) => {
      assert.equal(operation, "capabilities");
      return [{ type: "sync_driver_capabilities", capabilities: ["stage1-sync"] }];
    },
    requestCall: async () => { throw new Error("Stage-2 request must be skipped"); },
    eventCall: async (name, value) => { events.push([name, value]); },
  });
  assert.deepEqual(events, [["read-state.skipped", {
    reason: "driver-capability-not-advertised",
  }]]);
});

test("roster sequences: the journal's roster_synced records for this binding, and nothing on a missing or torn journal (#968)", async () => {
  const root = await mkdtemp(join(tmpdir(), "agmsg-968-journal-"));
  try {
    const rosterFile = join(root, "teams", "demo", "config.json");
    await mkdir(dirname(rosterFile), { recursive: true });
    // No journal yet: no evidence, no sequences.
    assert.deepEqual(await rosterSequencesFor(config, { rosterFile }), []);
    const other = "018f3f7e-0000-7000-8000-00000000ffff";
    await writeFile(join(root, "teams", "demo", "roster.jsonl"), [
      JSON.stringify({ type: "member_joined", id: "m1", name: "alice" }),
      JSON.stringify({ type: "roster_synced", mutation_id: "m1", server_seq: "2", wire_id: "w1",
        server_instance_id: config.server_instance_id, remote_team_id: config.remote_team_id }),
      JSON.stringify({ type: "roster_synced", mutation_id: "m0", server_seq: "1", wire_id: "w0",
        server_instance_id: config.server_instance_id, remote_team_id: config.remote_team_id }),
      // another binding's record is not this binding's evidence
      JSON.stringify({ type: "roster_synced", mutation_id: "mx", server_seq: "7", wire_id: "wx",
        server_instance_id: other, remote_team_id: config.remote_team_id }),
      // duplicate of seq 2 collapses
      JSON.stringify({ type: "roster_synced", mutation_id: "m1b", server_seq: "2", wire_id: "w1b",
        server_instance_id: config.server_instance_id, remote_team_id: config.remote_team_id }),
    ].join("\n"));
    assert.deepEqual(await rosterSequencesFor(config, { rosterFile }), ["1", "2"]);
    // A torn journal (a line that is not JSON) yields nothing: a frontier is
    // never advanced on evidence that could not be read whole. And it is
    // NAMED, with the line, because a pinned frontier is also what #968
    // looked like -- a silent fallback would be indistinguishable from the bug.
    const events = [];
    const eventCall = async (name, fields) => { events.push({ name, ...fields }); };
    await writeFile(join(root, "teams", "demo", "roster.jsonl"),
      '{"type":"roster_synced","mutation_id":"m1","server_seq":"2","wire_id":"w1",' +
      `"server_instance_id":"${config.server_instance_id}","remote_team_id":"${config.remote_team_id}"}\n{"type":"roster_syn`);
    assert.deepEqual(await rosterSequencesFor(config, { rosterFile, eventCall }), []);
    assert.equal(events.length, 1);
    assert.equal(events[0].name, "read-state.roster-journal-unreadable");
    assert.equal(events[0].line, 2);
    assert.match(events[0].path, /roster\.jsonl$/u);
    // A non-canonical sequence ("007") is corrupt evidence: the whole list is
    // withheld and the line named, not the one record skipped -- a journal
    // with one bad record is not a journal to take sequences from.
    events.length = 0;
    await writeFile(join(root, "teams", "demo", "roster.jsonl"), [
      JSON.stringify({ type: "roster_synced", mutation_id: "m0", server_seq: "1", wire_id: "w0",
        server_instance_id: config.server_instance_id, remote_team_id: config.remote_team_id }),
      JSON.stringify({ type: "roster_synced", mutation_id: "my", server_seq: "007", wire_id: "wy",
        server_instance_id: config.server_instance_id, remote_team_id: config.remote_team_id }),
    ].join("\n"));
    assert.deepEqual(await rosterSequencesFor(config, { rosterFile, eventCall }), []);
    assert.equal(events.length, 1);
    assert.equal(events[0].line, 2);
    // A sequence outside the domain is corrupt evidence, treated the same way
    // (review finding: shape alone let 2^63..10^19-1 through).
    events.length = 0;
    await writeFile(join(root, "teams", "demo", "roster.jsonl"),
      JSON.stringify({ type: "roster_synced", mutation_id: "m1", server_seq: "9223372036854775808", wire_id: "w1",
        server_instance_id: config.server_instance_id, remote_team_id: config.remote_team_id }));
    assert.deepEqual(await rosterSequencesFor(config, { rosterFile, eventCall }), []);
    assert.equal(events.length, 1);
    assert.equal(events[0].line, 1);
    assert.match(events[0].reason, /not a canonical sequence/u);
    // MAX itself is a legal sequence.
    events.length = 0;
    await writeFile(join(root, "teams", "demo", "roster.jsonl"),
      JSON.stringify({ type: "roster_synced", mutation_id: "m1", server_seq: "9223372036854775807", wire_id: "w1",
        server_instance_id: config.server_instance_id, remote_team_id: config.remote_team_id }));
    assert.deepEqual(await rosterSequencesFor(config, { rosterFile, eventCall }), ["9223372036854775807"]);
    assert.equal(events.length, 0);
    // No journal at all is not an anomaly (no roster before the first pull): quiet.
    await rm(join(root, "teams", "demo", "roster.jsonl"));
    assert.deepEqual(await rosterSequencesFor(config, { rosterFile, eventCall }), []);
    assert.equal(events.length, 0);
    // An unreadable journal (a directory in its place) IS named.
    await mkdir(join(root, "teams", "demo", "roster.jsonl"));
    assert.deepEqual(await rosterSequencesFor(config, { rosterFile, eventCall }), []);
    assert.equal(events.length, 1);
    assert.equal(events[0].reason, "EISDIR");
  } finally {
    await rm(root, { recursive: true });
  }
});

test("Stage-2 read-prepare carries the roster sequences into the context (#968)", async () => {
  const events = [];
  const harness = readStateHarness(threeMembers, ["masa-claude"], events);
  let contextSeen = null;
  const innerDriver = harness.driverCall;
  await readStateCycle(config, 100, {
    ...harness,
    driverCall: async (operation, cfg, input) => {
      if (operation === "read-prepare") contextSeen = input[0];
      return innerDriver(operation, cfg, input);
    },
    rosterSequencesCall: async () => ["1", "2"],
  });
  assert.ok(contextSeen, "read-prepare was called");
  assert.equal(contextSeen.type, "sync_read_context");
  assert.deepEqual(contextSeen.roster_seqs, ["1", "2"]);
});

test("Stage-2 isolates a limit offender and continues read-only synchronization", async () => {
  const members = [
    { member_id: "018f3f7e-0000-7000-8000-000000000010", name: "causal-a" },
    { member_id: "018f3f7e-0000-7000-8000-000000000020", name: "worker-b" },
    { member_id: "018f3f7e-0000-7000-8000-000000000030", name: "reported-c" },
  ];
  const capabilities = {
    protocol_version: 1, server_instance_id: config.server_instance_id,
    team_id: config.remote_team_id, min_available_seq: "0", current_seq: "0",
    next_sequence_boundary: "1", accepted_envelope_versions: [1],
    write_allowed_ciphers: ["none"], policy_revision: "0", effective_from_seq: "1",
    max_blob_bytes: "1048576", policy_history: [{ policy_revision: "0",
      effective_from_seq: "1", accepted_envelope_versions: [1], write_allowed_ciphers: ["none"] }],
  };
  const roster = { protocol_version: 1, server_instance_id: config.server_instance_id,
    team_id: config.remote_team_id, min_available_seq: "0", members_revision: "0",
    members: members.map((member) => ({ ...member, registrations: [] })) };
  const operations = [];
  let postCount = 0;
  await readStateCycle(config, 100, {
    driverCall: async (operation, _config, input) => {
      operations.push(operation);
      if (operation === "capabilities") return [{
        type: "sync_driver_capabilities", capabilities: ["stage1-sync", "stage2-read-state"],
      }];
      if (operation === "read-prepare") return [
        { type: "sync_read_frontier", member_id: members[0].member_id, server_seq: "0" },
        ...Array.from({ length: 5001 }, (_, index) => ({ type: "sync_read_exact",
          member_id: members[0].member_id,
          wire_id: `550e8400-e29b-4000-8000-${String(index).padStart(12, "0")}` })),
        ...members.slice(1).map((member) => ({ type: "sync_read_frontier",
          member_id: member.member_id, server_seq: "0" })),
      ];
      if (operation === "read-block") {
        assert.equal(input[0].member_id, members[0].member_id);
        return [{ type: "sync_read_blocked", member_id: members[0].member_id,
          reason: "read-state-limit-exceeded" }];
      }
      if (operation === "read-apply") return [{ type: "sync_read_applied", member_count: 2 }];
      throw new Error(`unexpected driver operation ${operation}`);
    },
    requestCall: async (_config, path, init) => {
      if (path === "/v1/capabilities") return capabilities;
      if (path === "/v1/members") return roster;
      assert.equal(path, "/v1/read-state/sync");
      postCount += 1;
      const updates = JSON.parse(init.body).updates;
      if (postCount <= 4) {
        assert.deepEqual(updates.map((update) => update.member_id), [members[0].member_id]);
      }
      if (postCount === 5) {
        assert.deepEqual(updates.map((update) => update.member_id), [members[0].member_id]);
        const error = new Error("limit");
        error.code = "read-state-limit-exceeded";
        error.body = { error: { details: { member_id: members[2].member_id } } };
        throw error;
      }
      if (postCount > 5) {
        assert.equal(updates.some((update) => update.member_id === members[0].member_id), false);
      }
      return { protocol_version: 1, server_instance_id: config.server_instance_id,
        team_id: config.remote_team_id, min_available_seq: "0", current_seq: "0",
        items: members.map((member) => ({ kind: "frontier",
          member_id: member.member_id, server_seq: "0" })),
        next_page_after: null, has_more: false };
    },
    eventCall: async () => {},
    localAgentsCall: async () => members.map((member) => member.name),
  });
  assert.equal(postCount, 7);
  assert.ok(operations.includes("read-block"));
  assert.ok(operations.includes("read-apply"));
});

// #2467: the limit the server named goes with the block, and the members left
// out of read updates are handed to the paused record every cycle.
test("read-state: a limit refusal passes the server's limit to the block and names the paused member", async () => {
  const members = [
    { member_id: "018f3f7e-0000-7000-8000-000000000010", name: "bob" },
    { member_id: "018f3f7e-0000-7000-8000-000000000020", name: "carol" },
  ];
  const capabilities = {
    protocol_version: 1, server_instance_id: config.server_instance_id,
    team_id: config.remote_team_id, min_available_seq: "0", current_seq: "0",
    next_sequence_boundary: "1", accepted_envelope_versions: [1],
    write_allowed_ciphers: ["none"], policy_revision: "0", effective_from_seq: "1",
    max_blob_bytes: "1048576", policy_history: [{ policy_revision: "0",
      effective_from_seq: "1", accepted_envelope_versions: [1], write_allowed_ciphers: ["none"] }],
  };
  const roster = { protocol_version: 1, server_instance_id: config.server_instance_id,
    team_id: config.remote_team_id, min_available_seq: "0", members_revision: "0",
    members: members.map((member) => ({ ...member, registrations: [] })) };
  const run = async (prepared, refuse, limitNamed) => {
    const blocks = [];
    const paused = [];
    await readStateCycle(config, 100, {
      driverCall: async (operation, _config, input) => {
        if (operation === "capabilities") return [{
          type: "sync_driver_capabilities", capabilities: ["stage1-sync", "stage2-read-state"] }];
        if (operation === "read-prepare") return prepared;
        if (operation === "read-block") {
          blocks.push(input[0]);
          return [{ type: "sync_read_blocked", member_id: input[0].member_id,
            reason: "read-state-limit-exceeded" }];
        }
        if (operation === "read-apply") return [{ type: "sync_read_applied", member_count: 2 }];
        throw new Error(`unexpected driver operation ${operation}`);
      },
      requestCall: async (_config, path, init) => {
        if (path === "/v1/capabilities") return capabilities;
        if (path === "/v1/members") return roster;
        const updates = JSON.parse(init.body).updates;
        if (refuse && updates.some((update) => update.member_id === members[0].member_id)) {
          const error = new Error("limit");
          error.code = "read-state-limit-exceeded";
          error.body = { error: { details: { member_id: members[0].member_id,
            ...(limitNamed === undefined ? {} : { max_exact_per_member: limitNamed }) } } };
          throw error;
        }
        return { protocol_version: 1, server_instance_id: config.server_instance_id,
          team_id: config.remote_team_id, min_available_seq: "0", current_seq: "0",
          items: members.map((member) => ({ kind: "frontier",
            member_id: member.member_id, server_seq: "0" })),
          next_page_after: null, has_more: false };
      },
      eventCall: async () => {},
      localAgentsCall: async () => members.map((member) => member.name),
      recordReadPausedCall: async (_team, list) => { paused.push(list); },
    });
    return { blocks, paused };
  };
  const frontiers = members.map((member) => ({ type: "sync_read_frontier",
    member_id: member.member_id, server_seq: "0" }));
  const exact = { type: "sync_read_exact", member_id: members[0].member_id,
    wire_id: "550e8400-e29b-4000-8000-000000000001" };
  let result = await run([...frontiers, exact], true, 4096);
  assert.deepEqual(result.blocks, [{ type: "sync_read_block", member_id: members[0].member_id,
    reason: "read-state-limit-exceeded", limit: 4096 }]);
  assert.deepEqual(result.paused, [[{ member_id: members[0].member_id, agent: "bob" }]]);
  // A limit the server did not name, or one that is not a plain positive integer, is left out.
  for (const odd of [undefined, "4096", 0, 4096.5, 2 ** 60]) {
    result = await run([...frontiers, exact], true, odd);
    assert.equal("limit" in result.blocks[0], false, `limit ${odd}`);
  }
  // A later cycle where the driver still reports the member blocked names it again.
  result = await run([frontiers[1], { type: "sync_read_blocked", member_id: members[0].member_id,
    reason: "read-state-limit-exceeded" }], false);
  assert.deepEqual(result.paused, [[{ member_id: members[0].member_id, agent: "bob" }]]);
  // A name mismatch is a different block, not a paused read: it is not listed.
  result = await run([frontiers[1], { type: "sync_read_blocked", member_id: members[0].member_id,
    reason: "member-name-mismatch" }], false);
  assert.deepEqual(result.paused, [[]]);
  // Once the driver lets the member through again, the list is empty.
  result = await run(frontiers, false);
  assert.deepEqual(result.paused, [[]]);
});

test("recordReadPaused writes on change only, says read-state.resumed for a member that left, and removes the file when empty", async () => {
  const memo = new Map();
  const writes = [];
  const removes = [];
  const events = [];
  const record = (list) => recordReadPaused("demo", list, memo,
    async (name, fields) => { events.push([name, fields]); },
    async (path, text) => { writes.push([path, JSON.parse(text)]); },
    async (path) => { removes.push(path); });
  const bob = { member_id: "018f3f7e-0000-7000-8000-000000000010", agent: "bob" };
  const carol = { member_id: "018f3f7e-0000-7000-8000-000000000020", agent: "carol" };
  const previous = process.env.AGMSG_SYNC_CONNECTION_DIR;
  process.env.AGMSG_SYNC_CONNECTION_DIR = "/nonexistent-connection-root";
  try {
    await record([bob, carol]);
    await record([bob, carol]);
    assert.equal(writes.length, 1);
    assert.match(writes[0][0], /run\/remote-sync\.demo\.read-paused\.json$/);
    assert.deepEqual(writes[0][1].members, [bob, carol]);
    assert.equal(writes[0][1].reason, "read-state-limit-exceeded");
    await record([carol]);
    assert.deepEqual(events, [["read-state.resumed", bob]]);
    assert.equal(writes.length, 2);
    await record([]);
    assert.deepEqual(events.at(-1), ["read-state.resumed", carol]);
    assert.equal(removes.length, 1);
    await record([]);
    assert.equal(removes.length, 1);
    assert.equal(events.length, 2);
  } finally {
    if (previous === undefined) delete process.env.AGMSG_SYNC_CONNECTION_DIR;
    else process.env.AGMSG_SYNC_CONNECTION_DIR = previous;
  }
});

// A freshly pulled machine says `0 member(s)` and cannot say it is waiting.
//
// The roster arrives as `member_joined` events in the message stream, so a
// machine that pulled before any connected engine pushed them has an empty
// roster and no way to know one is outstanding. Meanwhile this same loop logs
// `read-state.applied ... "member_count":3` every few seconds -- read cursors
// for three members, not a roster of three -- which is what sent both the
// reporter and the first person to trace it the wrong way (#743).
const readStateHarness = (members, localAgents, events) => {
  const capabilities = {
    protocol_version: 1, server_instance_id: config.server_instance_id,
    team_id: config.remote_team_id, min_available_seq: "0", current_seq: "0",
    next_sequence_boundary: "1", accepted_envelope_versions: [1],
    write_allowed_ciphers: ["none"], policy_revision: "0", effective_from_seq: "1",
    max_blob_bytes: "1048576", policy_history: [{ policy_revision: "0",
      effective_from_seq: "1", accepted_envelope_versions: [1], write_allowed_ciphers: ["none"] }],
  };
  return {
    driverCall: async (operation) => {
      if (operation === "capabilities") return [{ type: "sync_driver_capabilities",
        capabilities: ["stage1-sync", "stage2-read-state"] }];
      if (operation === "read-prepare") return members.map((member) => ({
        type: "sync_read_frontier", member_id: member.member_id, server_seq: "0" }));
      if (operation === "read-apply") {
        // The line that misleads, reproduced verbatim: the storage driver is
        // reporting read state FOR three members, and says so with a field
        // named exactly like a roster count.
        return [{ type: "sync_read_apply_result", min_available_seq: "0",
          member_count: members.length }];
      }
      throw new Error(`unexpected driver operation ${operation}`);
    },
    requestCall: async (_config, path) => {
      if (path === "/v1/capabilities") return capabilities;
      if (path === "/v1/members") return { protocol_version: 1,
        server_instance_id: config.server_instance_id, team_id: config.remote_team_id,
        min_available_seq: "0", members_revision: "0",
        members: members.map((member) => ({ ...member, registrations: [] })) };
      return { protocol_version: 1, server_instance_id: config.server_instance_id,
        team_id: config.remote_team_id, min_available_seq: "0", current_seq: "0",
        items: members.map((member) => ({ kind: "frontier",
          member_id: member.member_id, server_seq: "0" })),
        next_page_after: null, has_more: false };
    },
    eventCall: async (name, value) => { events.push([name, value]); },
    localAgentsCall: async () => localAgents,
    rosterNoticeMemo: new Map(),
  };
};

const threeMembers = [
  { member_id: "018f3f7e-0000-7000-8000-000000000010", name: "masa-claude" },
  { member_id: "018f3f7e-0000-7000-8000-000000000020", name: "masa-codex" },
  { member_id: "018f3f7e-0000-7000-8000-000000000030", name: "masa-grok" },
];

// A member who joined after the team was registered has no row in the
// server's members table, so /v1/members never lists it. Before this, its read
// marks never left its machine and never arrived on another one.
const lateJoinerHarness = ({ features, serverMembers, localNames, left = [], pageItems }) => {
  const seen = { contexts: [], bodies: [], applied: [] };
  const capabilities = {
    protocol_version: 1, server_instance_id: config.server_instance_id,
    team_id: config.remote_team_id, min_available_seq: "0", current_seq: "3",
    next_sequence_boundary: "4", accepted_envelope_versions: [1],
    write_allowed_ciphers: ["none"], policy_revision: "0", effective_from_seq: "1",
    max_blob_bytes: "1048576", policy_history: [{ policy_revision: "0",
      effective_from_seq: "1", accepted_envelope_versions: [1], write_allowed_ciphers: ["none"] }],
    ...(features ? { features } : {}),
  };
  const harness = {
    driverCall: async (operation, _config, input) => {
      if (operation === "capabilities") return [{ type: "sync_driver_capabilities",
        capabilities: ["stage1-sync", "stage2-read-state"] }];
      if (operation === "read-prepare") {
        seen.contexts.push(input[0]);
        return input[0].members.map((member) => ({
          type: "sync_read_frontier", member_id: member.member_id, server_seq: "2" }));
      }
      if (operation === "read-apply") {
        seen.applied.push(input);
        return [{ type: "sync_read_apply_result", min_available_seq: "0", member_count: 0 }];
      }
      throw new Error(`unexpected driver operation ${operation}`);
    },
    requestCall: async (_config, path, options) => {
      if (path === "/v1/capabilities") return capabilities;
      if (path === "/v1/members") return { protocol_version: 1,
        server_instance_id: config.server_instance_id, team_id: config.remote_team_id,
        min_available_seq: "0", members_revision: "0",
        members: serverMembers.map((member) => ({ ...member, registrations: [] })) };
      seen.bodies.push(JSON.parse(options.body));
      return { protocol_version: 1, server_instance_id: config.server_instance_id,
        team_id: config.remote_team_id, min_available_seq: "0", current_seq: "3",
        items: pageItems, next_page_after: null, has_more: false };
    },
    eventCall: async () => {},
    localAgentsCall: async () => Object.values(localNames),
    localMemberIdsCall: async () => ({
      ids: new Set(Object.keys(localNames)),
      left: new Set(left),
      names: new Map(Object.entries(localNames)),
    }),
  };
  return { harness, seen };
};

const xena = { member_id: "018f3f7e-0000-7000-8000-0000000000a1", name: "xena" };
const yuri = { member_id: "018f3f7e-0000-7000-8000-0000000000b2", name: "yuri" };
const zack = { member_id: "018f3f7e-0000-7000-8000-0000000000c3", name: "zack" };

test("read-state carries a member who joined after registration when the server offers it", async () => {
  const { harness, seen } = lateJoinerHarness({
    features: ["roster-snapshot", "unlisted-member-read-state"],
    serverMembers: [xena],
    localNames: { [xena.member_id]: "xena", [yuri.member_id]: "yuri" },
    // zack joined on another machine and is not on this one yet.
    pageItems: [
      { kind: "frontier", member_id: xena.member_id, server_seq: "2" },
      { kind: "frontier", member_id: yuri.member_id, server_seq: "2" },
      { kind: "frontier", member_id: zack.member_id, server_seq: "3" },
      { kind: "exact", member_id: zack.member_id, wire_id: "750e8400-e29b-41d4-a716-446655440002" },
    ],
  });
  await readStateCycle(config, 100, harness);
  // yuri is prepared and pushed beside the listed member...
  assert.deepEqual(seen.contexts[0].members, [xena, yuri]);
  assert.equal(seen.bodies[0].include_unlisted_members, true);
  assert.deepEqual(seen.bodies[0].updates.map((update) => update.member_id),
    [xena.member_id, yuri.member_id]);
  // ...and yuri's frontier coming back is applied here.
  const applied = seen.applied.flat();
  assert.ok(applied.some((record) => record.type === "sync_read_frontier" &&
    record.member_id === yuri.member_id));
  // A late joiner this machine has not materialised is left for a later cycle,
  // not handed to the driver (which would refuse the whole page).
  assert.equal(applied.some((record) => record.member_id === zack.member_id), false);
});

test("read-state against a server without unlisted-member-read-state is unchanged", async () => {
  for (const features of [undefined, ["roster-snapshot"]]) {
    const { harness, seen } = lateJoinerHarness({
      features,
      serverMembers: [xena],
      localNames: { [xena.member_id]: "xena", [yuri.member_id]: "yuri" },
      pageItems: [{ kind: "frontier", member_id: xena.member_id, server_seq: "2" }],
    });
    await readStateCycle(config, 100, harness);
    assert.deepEqual(seen.contexts[0].members, [xena]);
    // The field is never sent: an older server refuses unknown fields.
    assert.equal("include_unlisted_members" in seen.bodies[0], false);
    assert.deepEqual(seen.bodies[0].updates.map((update) => update.member_id), [xena.member_id]);
  }
});

test("read-state does not carry a member who left", async () => {
  const { harness, seen } = lateJoinerHarness({
    features: ["unlisted-member-read-state"],
    serverMembers: [xena],
    localNames: { [xena.member_id]: "xena", [yuri.member_id]: "yuri" },
    left: [yuri.member_id],
    pageItems: [{ kind: "frontier", member_id: xena.member_id, server_seq: "2" }],
  });
  await readStateCycle(config, 100, harness);
  assert.deepEqual(seen.contexts[0].members, [xena]);
});

test("read-state still refuses a stream that omits a listed member", async () => {
  const { harness } = lateJoinerHarness({
    features: ["unlisted-member-read-state"],
    serverMembers: [xena],
    localNames: { [xena.member_id]: "xena", [yuri.member_id]: "yuri" },
    pageItems: [{ kind: "frontier", member_id: yuri.member_id, server_seq: "2" }],
  });
  await assert.rejects(readStateCycle(config, 100, harness), /omitted a member frontier/u);
});

test("unlistedReadMembers: sorted, listed and left excluded, invalid ids dropped", () => {
  const known = { left: new Set([zack.member_id]), names: new Map([
    [yuri.member_id, "yuri"], [xena.member_id, "xena"], [zack.member_id, "zack"], ["not-a-uuid", "bad"],
    ["018f3f7e-0000-7000-8000-0000000000a0", "abe"]]) };
  assert.deepEqual(unlistedReadMembers({ features: ["unlisted-member-read-state"] }, [xena], known),
    [{ member_id: "018f3f7e-0000-7000-8000-0000000000a0", name: "abe" }, yuri]);
  assert.deepEqual(unlistedReadMembers({ features: [] }, [xena], known), []);
  assert.deepEqual(unlistedReadMembers({ features: ["unlisted-member-read-state"] }, [xena], null), []);
});

test("read-state names the members the local roster has not materialised", async () => {
  const events = [];
  await readStateCycle(config, 100, readStateHarness(threeMembers, [], events));
  const incomplete = events.filter(([name]) => name === "roster.incomplete");
  assert.equal(incomplete.length, 1);
  // The names, not just a count: an agent about to choose its own name needs to
  // know which are taken, which is the whole reason this step exists.
  assert.deepEqual(incomplete[0][1], {
    server_members: 3, local_members: 0,
    missing: ["masa-claude", "masa-codex", "masa-grok"],
  });
  // And it sits beside the line that reads like the roster already arrived.
  assert.ok(events.some(([name, value]) =>
    name === "read-state.applied" && value.result.member_count === 3));
});

test("read-state reports a partial roster, not only an empty one", async () => {
  const events = [];
  await readStateCycle(config, 100,
    readStateHarness(threeMembers, ["masa-claude", "masa-grok"], events));
  const incomplete = events.filter(([name]) => name === "roster.incomplete");
  assert.equal(incomplete.length, 1);
  assert.deepEqual(incomplete[0][1],
    { server_members: 3, local_members: 2, missing: ["masa-codex"] });
});

test("read-state stays quiet once the roster has caught up", async () => {
  const events = [];
  await readStateCycle(config, 100, readStateHarness(threeMembers,
    threeMembers.map((member) => member.name), events));
  // A converged machine must not log a standing complaint every few seconds --
  // a warning that never clears is one people learn to scroll past.
  assert.deepEqual(events.filter(([name]) => name === "roster.incomplete"), []);
  // A local-only name is this machine's own, not a gap in the other direction.
  const extra = [];
  await readStateCycle(config, 100, readStateHarness(threeMembers,
    [...threeMembers.map((member) => member.name), "masa-mini"], extra));
  assert.deepEqual(extra.filter(([name]) => name === "roster.incomplete"), []);
});

test("read-state compares members by id: a renamed or departed seat is not missing (#2035)", async () => {
  const events = [];
  const harness = readStateHarness(threeMembers, ["masa-renamed"], events);
  // masa-claude is "masa-renamed" here now (same id); masa-codex left; masa-grok is unknown.
  harness.localMemberIdsCall = async () => ({
    ids: new Set([threeMembers[0].member_id]),
    left: new Set([threeMembers[1].member_id]),
  });
  await readStateCycle(config, 100, harness);
  const incomplete = events.filter(([name]) => name === "roster.incomplete");
  assert.equal(incomplete.length, 1);
  assert.deepEqual(incomplete[0][1], { server_members: 3, local_members: 1, missing: ["masa-grok"] });

  const quiet = [];
  const caughtUp = readStateHarness(threeMembers, ["masa-renamed"], quiet);
  caughtUp.localMemberIdsCall = async () => ({
    ids: new Set([threeMembers[0].member_id, threeMembers[2].member_id]),
    left: new Set([threeMembers[1].member_id]),
  });
  await readStateCycle(config, 100, caughtUp);
  assert.deepEqual(quiet.filter(([name]) => name === "roster.incomplete"), []);
});

test("roster.incomplete is logged once per change of the missing set, not every cycle", async () => {
  const events = [];
  const memo = new Map();
  const run = async (localAgents) => {
    const harness = readStateHarness(threeMembers, localAgents, events);
    harness.rosterNoticeMemo = memo;
    await readStateCycle(config, 100, harness);
  };
  const notices = () => events.filter(([name]) =>
    name === "roster.incomplete" || name === "roster.caught-up");
  // The same gap for three cycles: one line.
  await run(["masa-claude"]);
  await run(["masa-claude"]);
  await run(["masa-claude"]);
  assert.equal(notices().length, 1);
  assert.deepEqual(notices()[0], ["roster.incomplete",
    { server_members: 3, local_members: 1, missing: ["masa-codex", "masa-grok"] }]);
  // The set changes: one more line, with the new set.
  await run(["masa-claude", "masa-codex"]);
  await run(["masa-claude", "masa-codex"]);
  assert.equal(notices().length, 2);
  assert.deepEqual(notices()[1][1].missing, ["masa-grok"]);
  // Caught up: one line saying so, then quiet.
  await run(threeMembers.map((member) => member.name));
  await run(threeMembers.map((member) => member.name));
  assert.equal(notices().length, 3);
  assert.deepEqual(notices()[2], ["roster.caught-up", { server_members: 3, local_members: 3 }]);
  // A gap that comes back is reported again.
  await run(["masa-claude"]);
  assert.equal(notices().length, 4);
  assert.equal(notices()[3][0], "roster.incomplete");
});

test("a machine that never had a gap never logs roster.caught-up", async () => {
  const events = [];
  const harness = readStateHarness(threeMembers, threeMembers.map((member) => member.name), events);
  await readStateCycle(config, 100, harness);
  await readStateCycle(config, 100, harness);
  assert.deepEqual(events.filter(([name]) => name.startsWith("roster.")), []);
});

test("localMemberIds reads the roster's ids and the journal's departures, and gives up on anything unreadable", async () => {
  const files = {
    "/t/config.json": JSON.stringify({ agents: { alpha: { member_id: "id-1" }, beta: { member_id: "id-2" } } }),
    "/t/roster.jsonl": '{"type":"member_joined","member_id":"id-3"}\n{"type":"member_left","member_id":"id-3"}\n',
  };
  const readFileCall = async (path) => {
    if (path in files) return files[path];
    throw Object.assign(new Error("missing"), { code: "ENOENT" });
  };
  const result = await localMemberIds(config, { rosterFile: "/t/config.json", readFileCall });
  assert.deepEqual([...result.ids].sort(), ["id-1", "id-2"]);
  assert.deepEqual([...result.left], ["id-3"]);

  delete files["/t/roster.jsonl"];
  assert.deepEqual([...(await localMemberIds(config, { rosterFile: "/t/config.json", readFileCall })).left], []);

  files["/t/roster.jsonl"] = "{not json\n";
  assert.equal(await localMemberIds(config, { rosterFile: "/t/config.json", readFileCall }), null);
  files["/t/config.json"] = JSON.stringify({ agents: { alpha: {} } });
  assert.equal(await localMemberIds(config, { rosterFile: "/t/config.json", readFileCall }), null);
});

test("read-state context refetches a concurrent retention floor", async () => {
  const capabilities10 = {
    protocol_version: 1, server_instance_id: config.server_instance_id,
    team_id: config.remote_team_id, min_available_seq: "10", current_seq: "20",
    next_sequence_boundary: "21", accepted_envelope_versions: [1],
    write_allowed_ciphers: ["none"], policy_revision: "0", effective_from_seq: "1",
    max_blob_bytes: "1048576", policy_history: [{ policy_revision: "0",
      effective_from_seq: "1", accepted_envelope_versions: [1], write_allowed_ciphers: ["none"] }],
  };
  const capabilities20 = { ...capabilities10, min_available_seq: "20" };
  const roster = (floor) => ({ protocol_version: 1,
    server_instance_id: config.server_instance_id, team_id: config.remote_team_id,
    min_available_seq: floor, members_revision: "0", members: [] });
  const replies = [roster("20"), capabilities20, roster("20")];
  const result = await consistentReadStateContext(config, capabilities10, async () => replies.shift());
  assert.equal(result.capabilities.min_available_seq, "20");
});

test("resolved protocol errors enforce the immutable binding", () => {
  for (const status of [403, 410]) {
    assert.throws(() => validateErrorBinding(config, status, {
      protocol_version: 1,
      server_instance_id: "018f3f7e-0000-7000-8000-000000000099",
      team_id: config.remote_team_id,
      error: { code: status === 410 ? "resync-required" : "cipher-policy-violation" },
    }), /binding mismatch/u);
  }
  assert.doesNotThrow(() => validateErrorBinding(config, 401, {
    protocol_version: 1, error: { code: "unauthenticated" },
  }));
});

test("an error that carries no binding is reported as itself, not as a mismatch", () => {
  // The allowlist was {400,401,426}, so everything else went through
  // validateBinding — which compares body.team_id, `undefined` in an ordinary
  // error body. Every 403, 404, 409 and 500 therefore arrived as "server/team
  // binding mismatch": the one message meaning "you are talking to the wrong
  // team" stood in for forbidden, missing, conflicting, and crashed alike.
  //
  // Whether a body carries a binding is the real question, so that is what is
  // asked. Statuses listed explicitly rather than looped from a range: each one
  // is a diagnosis a caller acts on differently.
  for (const status of [403, 404, 409, 500]) {
    assert.doesNotThrow(
      () => validateErrorBinding(config, status, { error: { code: "some-server-error" } }),
      `status ${status} must not be reported as a binding mismatch`,
    );
  }
  // A PARTIAL binding is still a binding claim, and the partial one is what
  // matters: a body with only protocol_version reached validateBinding under the
  // allowlist and was refused for the missing pair. Triggering on two of the
  // three fields would have let it through — the inversion loosening a path
  // instead of tightening it. The value being the correct 1 is the sharp case:
  // it is right, and the rest is still missing.
  for (const status of [403, 500]) {
    assert.throws(() => validateErrorBinding(config, status, {
      protocol_version: 1, error: { code: "partial-binding" },
    }), /binding mismatch/u, `status ${status} with only protocol_version must be refused`);
  }
  // But protocol_version is not itself an identity claim — every well-formed
  // reply carries one, including an ordinary 401. Treating it as one everywhere
  // would turn "your credential was rejected" back into "binding mismatch",
  // which is the bug this whole change exists to remove.
  assert.doesNotThrow(() => validateErrorBinding(config, 401, {
    protocol_version: 1, error: { code: "unauthenticated" },
  }));
  // Presence is the trigger, so a mismatched binding on a status the old
  // allowlist skipped is now caught rather than waved through.
  assert.throws(() => validateErrorBinding(config, 400, {
    protocol_version: 1,
    server_instance_id: "018f3f7e-0000-7000-8000-000000000099",
    team_id: config.remote_team_id,
    error: { code: "bad-request" },
  }), /binding mismatch/u);
});

test("a masked 500 becomes retryable again", () => {
  // Not a side effect — the point. While validateBinding swallowed it, the
  // caller never built the Error that carries `status`, and isRetryable saw
  // `undefined`: a 500 was treated as permanent even though it is in the
  // retryable set. Passing the body through restores that.
  assert.doesNotThrow(() =>
    validateErrorBinding(config, 500, { error: { code: "internal" } }));
  const escalated = Object.assign(new Error("HTTP 500 internal"), { status: 500 });
  assert.equal(isRetryable(escalated), true);
  // And the mismatch itself stays permanent: retrying a wrong-team binding
  // would just repeat it.
  assert.equal(isRetryable(new Error("server/team binding mismatch")), false);
});

test("run retry classification excludes permanent HTTP and validation failures", () => {
  assert.equal(isRetryable({ retryable: true }), true);
  for (const status of [408, 429, 500, 502, 503, 504]) assert.equal(isRetryable({ status }), true);
  for (const status of [400, 401, 403, 404, 409, 410, 422, 426]) assert.equal(isRetryable({ status }), false);
  assert.equal(isRetryable(new Error("binding mismatch")), false);
});

test("headerless non-JSON intermediary failures remain retryable", async () => {
  const previousResponseStub = responseStub;
  try {
    await withConnectedCredential(async () => {
      for (const status of [502, 503, 504]) {
        responseStub = async () => new Response("temporary proxy failure", { status });
        await assert.rejects(request({ ...config, credential_id: credentialId,
          server_url: "https://sync.example" }, "/v1/messages"),
        (error) => error.status === status && error.retryable === true);
      }
    });
  } finally {
    responseStub = previousResponseStub;
  }
});

test("a 404 with no protocol header names the address instead of a protocol mismatch (ALB fixed response)", async () => {
  // agmsg cloud's api/sync host split: an ALB fixed response for an unknown path
  // answers JSON 404 but, being fixed at the load balancer, cannot set a
  // per-route header. That must read as "this address does not serve this
  // route", not as a server speaking a different protocol back.
  const previousResponseStub = responseStub;
  try {
    await withConnectedCredential(async () => {
      responseStub = async () =>
        new Response(JSON.stringify({ protocol_version: 1, error: { code: "not_found" } }), { status: 404 });
      await assert.rejects(request({ ...config, credential_id: credentialId,
        server_url: "https://sync.example" }, "/v1/messages"),
      (error) => {
        assert.equal(error.notFoundNoProtocol, true);
        assert.equal(error.status, 404);
        assert.match(error.message, /does not serve this route/);
        assert.match(error.message, /\/v1\/messages/);
        return true;
      });
    });
  } finally {
    responseStub = previousResponseStub;
  }
});

test("a 404 that does carry a protocol header, with the wrong value, stays a real mismatch", async () => {
  const previousResponseStub = responseStub;
  try {
    await withConnectedCredential(async () => {
      responseStub = async () =>
        new Response(JSON.stringify({ error: { code: "not_found" } }),
          { status: 404, headers: { "Agmsg-Protocol-Version": "999" } });
      await assert.rejects(request({ ...config, credential_id: credentialId,
        server_url: "https://sync.example" }, "/v1/messages"),
      (error) => /protocol version mismatch/u.test(error.message));
    });
  } finally {
    responseStub = previousResponseStub;
  }
});

test("request callers cannot override the binding headers, and it sends no Authorization", async () => {
  const previousResponseStub = responseStub;
  let captured;
  try {
    await withConnectedCredential(async () => {
      responseStub = async (_url, init) => {
        captured = init.headers;
        return new Response(JSON.stringify({ protocol_version: 1,
          server_instance_id: config.server_instance_id, team_id: config.remote_team_id }), {
          status: 200, headers: { "Agmsg-Protocol-Version": "1" },
        });
      };
      await request({ ...config, server_url: "https://sync.example" },
        "/v1/messages", { headers: {
          "Agmsg-Team-ID": "018f3f7e-9999-7000-8000-000000000009",
          "Agmsg-Protocol-Version": "99",
        } });
      assert.equal(captured["Agmsg-Team-ID"], config.remote_team_id);
      assert.equal(captured["Agmsg-Protocol-Version"], "1");
      // No per-request credential on the remote-sync data plane anymore.
      assert.equal(captured.Authorization, undefined);
    });
  } finally {
    responseStub = previousResponseStub;
  }
});

test("request sends Agmsg-Team-Mode when the config's own team_mode is set, read live from the binding, not from a per-request header", async () => {
  const previousResponseStub = responseStub;
  let captured;
  try {
    await withConnectedCredential(async () => {
      responseStub = async (_url, init) => {
        captured = init.headers;
        return new Response(JSON.stringify({ protocol_version: 1,
          server_instance_id: config.server_instance_id, team_id: config.remote_team_id }), {
          status: 200, headers: { "Agmsg-Protocol-Version": "1" },
        });
      };
      await request({ ...config, server_url: "https://sync.example", team_mode: "own" },
        "/v1/messages", { headers: { "Agmsg-Team-Mode": "default" } });
      assert.equal(captured["Agmsg-Team-Mode"], "own");
    });
  } finally {
    responseStub = previousResponseStub;
  }
});

test("request sends no Agmsg-Team-Mode at all when the config has none -- an unbound team, one connected before this build, or a server with no opinion on it", async () => {
  const previousResponseStub = responseStub;
  let captured;
  try {
    await withConnectedCredential(async () => {
      responseStub = async (_url, init) => {
        captured = init.headers;
        return new Response(JSON.stringify({ protocol_version: 1,
          server_instance_id: config.server_instance_id, team_id: config.remote_team_id }), {
          status: 200, headers: { "Agmsg-Protocol-Version": "1" },
        });
      };
      await request({ ...config, server_url: "https://sync.example" }, "/v1/messages", {});
      assert.equal("Agmsg-Team-Mode" in captured, false);
    });
  } finally {
    responseStub = previousResponseStub;
  }
});

test("send collapses an out-of-shape server error code in the message, keeping code and body raw", async () => {
  // The message reaches raw sinks (the daemon logfile via main()'s stderr
  // write, the operator's terminal on foreground subcommands), so it may only
  // carry a code in the protocol's own shape (#729, same boundary as
  // publicGet's #726/#728). error.code / error.body feed the JSON-escaped
  // event lines and keep the server's actual value -- collapsing those too
  // would blind the push.oversized/cycle.error diagnostics.
  const previousResponseStub = responseStub;
  try {
    await withConnectedCredential(async () => {
      // Control bytes plus the exact substring remote.sh's unlock readiness
      // probe greps for -- the raw-stderr injection this boundary exists to stop.
      const evil = 'boom\u001b[2J\n"event":"capabilities"';
      responseStub = async () => new Response(JSON.stringify({ error: { code: evil } }), {
        status: 400, headers: { "Agmsg-Protocol-Version": "1" },
      });
      await assert.rejects(request({ ...config, server_url: "https://sync.example" }, "/v1/messages"),
        (error) => error.message === "HTTP 400 unknown-error" &&
          error.code === evil && error.body?.error?.code === evil);
      // A code in the protocol's own shape passes through untouched.
      responseStub = async () => new Response(JSON.stringify({ error: { code: "not-found" } }), {
        status: 404, headers: { "Agmsg-Protocol-Version": "1" },
      });
      await assert.rejects(request({ ...config, server_url: "https://sync.example" }, "/v1/messages"),
        (error) => error.message === "HTTP 404 not-found" && error.code === "not-found");
      // The protocol has snake_case codes too (over_capacity, not_found). The
      // line shows any code of lowercase letters, digits, '-' and '_' as given;
      // error.code keeps the server's value either way (the split the
      // push.oversized detail test pins from the other side).
      responseStub = async () => new Response(JSON.stringify({ error: "payload_too_large" }), {
        status: 413, headers: { "Agmsg-Protocol-Version": "1" },
      });
      await assert.rejects(request({ ...config, server_url: "https://sync.example" }, "/v1/messages"),
        (error) => error.message === "HTTP 413 payload_too_large" && error.code === "payload_too_large");
      assert.equal(await (async () => {
        responseStub = async () => new Response(JSON.stringify({ error: { code: "over_capacity", message: "Limit reached." } }), {
          status: 413, headers: { "Agmsg-Protocol-Version": "1" },
        });
        try { await request({ ...config, server_url: "https://sync.example" }, "/v1/messages"); }
        catch (error) { return error.message; }
        return "no error";
      })(), "HTTP 413 over_capacity Limit reached.");
      // Outside that charset (uppercase, leading digit or underscore, a space,
      // more than 64 characters) a code still collapses.
      for (const odd of ["Over_Capacity", "_x", "1x", "a b", "a".repeat(65)]) {
        responseStub = async () => new Response(JSON.stringify({ error: { code: odd } }), {
          status: 400, headers: { "Agmsg-Protocol-Version": "1" },
        });
        await assert.rejects(request({ ...config, server_url: "https://sync.example" }, "/v1/messages"),
          (error) => error.message === "HTTP 400 unknown-error" && error.code === odd);
      }
      // The server's own explanation follows the code. It is server text: one
      // line, no control or escape bytes, at most 500 characters, nothing added.
      const messageOf = async (status, body) => {
        responseStub = async () => new Response(JSON.stringify(body), {
          status, headers: { "Agmsg-Protocol-Version": "1" },
        });
        try { await request({ ...config, server_url: "https://sync.example" }, "/v1/messages"); }
        catch (error) { return error.message; }
        return "no error";
      };
      assert.equal(
        await messageOf(413, { error: { code: "over-capacity", message: "The team holds 100 of 100 messages. Nothing was stored. Remove old messages or raise the limit." } }),
        "HTTP 413 over-capacity The team holds 100 of 100 messages. Nothing was stored. Remove old messages or raise the limit.");
      // No message, or not a string: today's line, unchanged.
      assert.equal(await messageOf(404, { error: { code: "not-found" } }), "HTTP 404 not-found");
      assert.equal(await messageOf(404, { error: { code: "not-found", message: 7 } }), "HTTP 404 not-found");
      assert.equal(await messageOf(400, { error: "payload_too_large" }), "HTTP 400 payload_too_large");
      // Control and escape bytes, line breaks and long text are cleaned.
      const dirty = await messageOf(400, { error: { code: "bad-request",
        message: "first\u001b[2Jline\nsecond\u0007\u001b]0;title\u0007 third\r\n\t\u0000end" } });
      assert.equal(dirty, "HTTP 400 bad-request firstline second third end");
      assert.doesNotMatch(dirty, /[\u0000-\u001f\u007f]/);
      const long = await messageOf(400, { error: { code: "bad-request", message: "x".repeat(900) } });
      assert.equal(long, `HTTP 400 bad-request ${"x".repeat(500)}`);
      // A message with nothing printable left adds nothing.
      assert.equal(await messageOf(400, { error: { code: "bad-request", message: "\u001b[2J\n\t" } }), "HTTP 400 bad-request");
    });
  } finally {
    responseStub = previousResponseStub;
  }
});

test("set-endpoint aligns the stored sync config's server_url with the moved binding (#718)", async () => {
  // remote.sh moves the binding's endpoint only after the new address proved
  // it is the same server instance. This subcommand then aligns the OTHER
  // place that pins the address -- the stored sync config, whose server_url
  // loadConfig requires to match the binding -- re-verifying the identity
  // end to end against the new address before anything is written.
  const root = await mkdtemp(join(tmpdir(), "agmsg-set-endpoint-"));
  const saved = { connection: process.env.AGMSG_SYNC_CONNECTION_DIR,
    storage: process.env.AGMSG_SYNC_STORAGE_DIR };
  const previousResponseStub = responseStub;
  const storedPath = join(root, "store", "remote-sync", "demo.json");
  try {
    process.env.AGMSG_SYNC_CONNECTION_DIR = root;
    process.env.AGMSG_SYNC_STORAGE_DIR = join(root, "store");
    const teamDir = join(root, "teams", "demo");
    await mkdir(teamDir, { recursive: true });
    await writeFile(join(teamDir, "config.json"), `${JSON.stringify({ name: "demo",
      remote_binding: { endpoint: "https://moved.example",
        server_instance_id: config.server_instance_id,
        remote_team_id: config.remote_team_id, protocol_version: 1,
        capabilities: { write_allowed_ciphers: ["none"] },
        cipher_profile: "none", connected_at: "2026-07-29T00:00:00Z",
        disconnected_at: null } })}\n`, authorityFileOptions);
    const stored = { format_version: 1, local_team: "demo",
      server_url: "http://127.0.0.1:8787",
      server_instance_id: config.server_instance_id,
      remote_team_id: config.remote_team_id, protocol_version: 1,
      cipher_profile: "none",
      local_security_history: [{ local_security_revision: "0",
        effective_from_seq: "1", minimum_security_mode: "plaintext-allowed" }] };
    await mkdir(join(root, "store", "remote-sync"), { recursive: true });
    await writeFile(storedPath, JSON.stringify(stored), authorityFileOptions);
    const capabilities = { protocol_version: 1,
      server_instance_id: config.server_instance_id,
      team_id: config.remote_team_id, team_name: "demo", min_available_seq: "0",
      current_seq: "0", next_sequence_boundary: "1", accepted_envelope_versions: [1],
      write_allowed_ciphers: ["none"], policy_revision: "0", effective_from_seq: "1",
      max_blob_bytes: "1048576", policy_history: [{ policy_revision: "0",
        effective_from_seq: "1", accepted_envelope_versions: [1],
        write_allowed_ciphers: ["none"] }] };
    let fetchedUrl = null;
    responseStub = async (url) => {
      fetchedUrl = String(url);
      return new Response(JSON.stringify(capabilities), { status: 200,
        headers: { "Agmsg-Protocol-Version": "1" } });
    };
    await setEndpoint({ team: "demo" });
    // The identity was re-proved against the NEW address, then written.
    assert.match(fetchedUrl, /^https:\/\/moved\.example\//u);
    const rewritten = JSON.parse(await readFile(storedPath, "utf8"));
    assert.equal(rewritten.server_url, "https://moved.example");
    assert.equal(rewritten.server_instance_id, config.server_instance_id);

    // A stored config that is not this binding's connection: refused, and the
    // file keeps its old address -- no unverified path to the write.
    await writeFile(storedPath, JSON.stringify({ ...stored,
      server_instance_id: "018f3f7e-9999-7000-8000-00000000000f" }));
    await assert.rejects(setEndpoint({ team: "demo" }), /does not belong/u);
    assert.equal(JSON.parse(await readFile(storedPath, "utf8")).server_url,
      "http://127.0.0.1:8787");

    // No stored config at all (plain teams): a recorded no-op that must not
    // materialise one.
    await rm(storedPath);
    await setEndpoint({ team: "demo" });
    await assert.rejects(readFile(storedPath, "utf8"), /ENOENT/u);
  } finally {
    responseStub = previousResponseStub;
    if (saved.connection === undefined) delete process.env.AGMSG_SYNC_CONNECTION_DIR;
    else process.env.AGMSG_SYNC_CONNECTION_DIR = saved.connection;
    if (saved.storage === undefined) delete process.env.AGMSG_SYNC_STORAGE_DIR;
    else process.env.AGMSG_SYNC_STORAGE_DIR = saved.storage;
    await rm(root, { recursive: true });
  }
});

test("set-endpoint cannot land a stale alignment over a newer move (#739 interleave)", async () => {
  // The review's interleave: A verifies a move to X and stalls in the
  // capabilities request; B moves the binding on to Y (revision advanced) and
  // completes its own alignment; A resumes. A's write must refuse -- the
  // binding it verified is no longer the binding -- and B's completed pair
  // must survive. The guard is the lock-held re-read of endpoint+revision.
  const root = await mkdtemp(join(tmpdir(), "agmsg-set-endpoint-race-"));
  const saved = { connection: process.env.AGMSG_SYNC_CONNECTION_DIR,
    storage: process.env.AGMSG_SYNC_STORAGE_DIR };
  const previousResponseStub = responseStub;
  const storedPath = join(root, "store", "remote-sync", "demo.json");
  const teamCfgPath = join(root, "teams", "demo", "config.json");
  const bindingFor = (endpoint, revision) => ({ name: "demo", remote_binding: {
    endpoint, server_instance_id: config.server_instance_id,
    remote_team_id: config.remote_team_id, protocol_version: 1,
    capabilities: { write_allowed_ciphers: ["none"] }, cipher_profile: "none",
    connected_at: "2026-07-29T00:00:00Z", disconnected_at: null,
    binding_revision: revision } });
  try {
    process.env.AGMSG_SYNC_CONNECTION_DIR = root;
    process.env.AGMSG_SYNC_STORAGE_DIR = join(root, "store");
    await mkdir(join(root, "teams", "demo"), { recursive: true });
    await mkdir(join(root, "store", "remote-sync"), { recursive: true });
    await writeFile(teamCfgPath, `${JSON.stringify(bindingFor("https://x.example", 2))}\n`,
      authorityFileOptions);
    const stored = { format_version: 1, local_team: "demo",
      server_url: "https://o.example",
      server_instance_id: config.server_instance_id,
      remote_team_id: config.remote_team_id, protocol_version: 1,
      cipher_profile: "none",
      local_security_history: [{ local_security_revision: "0",
        effective_from_seq: "1", minimum_security_mode: "plaintext-allowed" }] };
    await writeFile(storedPath, JSON.stringify(stored), authorityFileOptions);
    const capabilities = { protocol_version: 1,
      server_instance_id: config.server_instance_id,
      team_id: config.remote_team_id, team_name: "demo", min_available_seq: "0",
      current_seq: "0", next_sequence_boundary: "1", accepted_envelope_versions: [1],
      write_allowed_ciphers: ["none"], policy_revision: "0", effective_from_seq: "1",
      max_blob_bytes: "1048576", policy_history: [{ policy_revision: "0",
        effective_from_seq: "1", accepted_envelope_versions: [1],
        write_allowed_ciphers: ["none"] }] };
    const respond = () => new Response(JSON.stringify(capabilities), { status: 200,
      headers: { "Agmsg-Protocol-Version": "1" } });
    let releaseFetch = null;
    responseStub = () => new Promise((resolveFetch) => {
      releaseFetch = () => resolveFetch(respond());
    });
    const stale = setEndpoint({ team: "demo" }); // A: verifying the move to X
    const staleOutcome = stale.catch((error) => error);
    while (releaseFetch === null) await new Promise((r) => setTimeout(r, 5));
    // B: moves the binding on to Y and completes its own alignment.
    await writeFile(teamCfgPath, `${JSON.stringify(bindingFor("https://y.example", 3))}\n`,
      authorityFileOptions);
    await writeFile(storedPath, JSON.stringify({ ...stored, server_url: "https://y.example" }));
    releaseFetch();
    const outcome = await staleOutcome;
    assert.match(String(outcome?.message), /moved while this alignment was verifying/u);
    // B's completed pair survived A's stale write attempt.
    assert.equal(JSON.parse(await readFile(storedPath, "utf8")).server_url, "https://y.example");
    // And the lock was released on the refusal path: a fresh run against the
    // current binding completes (stored already matches -> recorded no-op).
    responseStub = async () => respond();
    await setEndpoint({ team: "demo" });
  } finally {
    responseStub = previousResponseStub;
    if (saved.connection === undefined) delete process.env.AGMSG_SYNC_CONNECTION_DIR;
    else process.env.AGMSG_SYNC_CONNECTION_DIR = saved.connection;
    if (saved.storage === undefined) delete process.env.AGMSG_SYNC_STORAGE_DIR;
    else process.env.AGMSG_SYNC_STORAGE_DIR = saved.storage;
    await rm(root, { recursive: true });
  }
});

test("request distinguishes config errors from response transport loss", async () => {
  const previousResponseStub = responseStub;
  let fetchCalled = false;
  try {
    await withConnectedCredential(async () => {
      responseStub = async () => { fetchCalled = true; throw new Error("unexpected fetch"); };
      await assert.rejects(request({ ...config, credential_id: credentialId,
        server_url: "not a URL" }, "/v1/messages"),
      (error) => error.retryable !== true);
      assert.equal(fetchCalled, false);

      responseStub = async () => ({
        ok: true, status: 200,
        headers: { get: (name) => name === "agmsg-protocol-version" ? "1" : null },
        text: async () => { throw new Error("body stream reset"); },
      });
      await assert.rejects(request({ ...config, credential_id: credentialId,
        server_url: "https://sync.example" }, "/v1/messages"),
      (error) => error.retryable === true);
    });
  } finally {
    responseStub = previousResponseStub;
  }
});

test("write-ineligible capabilities still validate for pull", () => {
  const base = {
    protocol_version: 1,
    server_instance_id: config.server_instance_id,
    team_id: config.remote_team_id,
    min_available_seq: "0",
    current_seq: "4",
    next_sequence_boundary: "5",
    accepted_envelope_versions: [1],
    write_allowed_ciphers: ["future-aead"],
    policy_revision: "1",
    effective_from_seq: "1",
    max_blob_bytes: "1048576",
    policy_history: [{
      policy_revision: "1", effective_from_seq: "1",
      accepted_envelope_versions: [1], write_allowed_ciphers: ["future-aead"],
    }],
  };
  assert.equal(plaintextWriteEligible(config, base), false);
  assert.equal(plaintextWriteEligible(config, {
    ...base,
    current_seq: "9223372036854775807",
    next_sequence_boundary: null,
  }), false);
});

test("capability policy history must be canonical and match current policy", () => {
  const base = {
    protocol_version: 1,
    server_instance_id: config.server_instance_id,
    team_id: config.remote_team_id,
    min_available_seq: "0", current_seq: "4", next_sequence_boundary: "5",
    accepted_envelope_versions: [1], write_allowed_ciphers: ["future-aead"],
    policy_revision: "2", effective_from_seq: "3", max_blob_bytes: "1048576",
    policy_history: [
      { policy_revision: "0", effective_from_seq: "1",
        accepted_envelope_versions: [1], write_allowed_ciphers: ["none"] },
      { policy_revision: "2", effective_from_seq: "3",
        accepted_envelope_versions: [1], write_allowed_ciphers: ["future-aead"] },
    ],
  };
  assert.doesNotThrow(() => validateCapabilities(config, base));
  assert.throws(() => validateCapabilities(config, {
    ...base, write_allowed_ciphers: ["none"],
  }), /does not match/u);
  assert.throws(() => validateCapabilities(config, {
    ...base,
    policy_history: [...base.policy_history,
      { policy_revision: "3", effective_from_seq: "3",
        accepted_envelope_versions: [1], write_allowed_ciphers: ["future-aead"] }],
    policy_revision: "3",
  }), /canonical ascending/u);
  assert.throws(() => validateCapabilities(config, {
    ...base,
    policy_history: [base.policy_history[1], base.policy_history[0]],
  }), /canonical ascending|begin at sequence 1/u);
});

// Shared by the two driver-lifecycle tests below. Both need the same awkward
// shape: start the call, get hold of the fixture's pids *before* asserting
// anything, and make sure those pids are reaped no matter where the test stops.
//
// Registering cleanup first is not tidiness. The mutation that proves these
// tests -- making the engine wait for 'close' -- makes the call hang, so the
// test ends on its timeout with the assertions never reached. Anything recorded
// after an assertion is therefore recorded exactly never, in the one run that
// needs it most, and 300-second sleeps outlive the runner. (Observed, not
// predicted: an earlier version of this file left six of them behind.)
async function driverLifecycleFixture(t, { script, calls, root }) {
  const reap = [];
  // t.after rather than try/finally: it still runs when the test is aborted on
  // its timeout, which is precisely the failing case that leaves processes.
  t.after(() => {
    for (const pid of reap) {
      try { process.kill(pid, "SIGKILL"); } catch { /* already gone */ }
    }
  });

  const gone = (pid) => {
    try {
      process.kill(pid, 0);
      return false;
    } catch (error) {
      return error.code === "ESRCH";
    }
  };
  const awaitPid = async (file) => {
    // Bounded: the fixture writes both pids before it can block or exit, so a
    // file that never appears is a broken fixture, not slowness to wait out.
    for (let attempt = 0; attempt < 200; attempt += 1) {
      try {
        const pid = Number((await readFile(file, "utf8")).trim());
        if (Number.isInteger(pid) && pid > 0) return pid;
      } catch { /* not written yet */ }
      await new Promise((resolve) => setTimeout(resolve, 50));
    }
    throw new Error(`fixture never recorded a pid in ${file}`);
  };

  const started = [];
  for (const [index, call] of calls.entries()) {
    // Each call gets its own pid files, so the second driver's pids cannot be
    // read as the first's -- both fixtures write as soon as they start.
    const pidFile = join(root, `child-${index}.pid`);
    const helperFile = join(root, `helper-${index}.pid`);
    await writeFile(join(root, `driver-${index}.sh`),
      script(pidFile, helperFile), { mode: 0o700 });
    const promise = call(join(root, `driver-${index}.sh`));
    // Held so the rejection is not unhandled while the pids are collected.
    promise.catch(() => {});
    // Each pid joins the reap list the moment it is known, rather than both
    // after both are read: a fixture that manages to start a process but not to
    // record the second file would otherwise leave the first one unreaped, and
    // the reap list is the one thing here that must not depend on the fixture
    // being correct.
    const childPid = await awaitPid(pidFile);
    reap.push(childPid);
    reap.push(await awaitPid(helperFile));
    started.push({ promise, childPid });
  }
  return { started, gone };
}

test("the roster driver that stops reading its input is left to release its own lock",
  { timeout: 30_000 }, async (t) => {
  // This was a test about EPIPE. The parent wrote the input down a pipe, a
  // driver that had stopped reading took the write's error, and the call
  // answered by SIGKILLing that driver -- which is the one thing it must not do.
  // roster-sync-driver.sh takes the team's registry lock as its first act and
  // holds it for the whole call, and its only release routes are traps. SIGKILL
  // runs none of them, so the fast failure was bought by leaving `.config.lock`
  // behind with no owner, and every later run for that team then waits on a
  // directory nobody is going to remove.
  //
  // So the fixture now takes a lock the way the driver does -- a directory,
  // released from an EXIT trap -- and stops reading its input while still
  // holding it. It keeps the background descendant that holds the inherited
  // pipes, which is what a real driver starting a helper leaves and the reason
  // 'close' never arrives, but it ends itself rather than sleeping past the
  // test: nothing here may pass by waiting, and nothing may hang.
  //
  // The payload is past any platform's pipe buffer (64 KiB on Linux, less on
  // macOS): under the old code the write could not complete unread, which is
  // what made it fail there.
  //
  // Measured against the previous implementation this test fails -- the driver
  // is killed about 20ms in and the trap never runs. What it costs is the fast
  // failure: the call now waits for the driver to end instead of ending it.
  // That trade is deliberate, and bounding a driver that HANGS is separate work
  // that is not done here.
  const root = await mkdtemp(join(tmpdir(), "agmsg-sync-driver-lock-"));
  const lockFor = (pidFile) => `${pidFile}.lock`;
  const script = (pidFile, helperFile) => `#!/usr/bin/env bash
echo $$ > ${JSON.stringify(pidFile)}
sleep 300 &
echo $! > ${JSON.stringify(helperFile)}
mkdir ${JSON.stringify(lockFor(pidFile))} || exit 1
trap 'rmdir ${JSON.stringify(lockFor(pidFile))} 2>/dev/null' EXIT
exec 0<&-
sleep 2
exit 7
`;
  const wide = "x".repeat(4096);
  const input = Array.from({ length: 512 }, (_, index) => ({ type: "probe", index, wide }));
  // The ROSTER driver only. It is the one that holds the lock, and it is the
  // only one handed a staged file; the storage driver keeps its pipe and is
  // covered by the test below, with the expectations it always had.
  const { started, gone } = await withDriverEnvironment(t, root, script,
    (mock, config) => [
      () => rosterDriver("apply", config, input),
    ]);

  for (const [index, { promise, childPid }] of started.entries()) {
    // The call still fails, but through the ordinary route -- the driver's own
    // exit status -- rather than through a write whose reader went away. Both
    // halves are asserted: a rejection carrying the stdin-write marker would
    // mean the pipe write came back, and that marker is set in exactly one
    // place, so it cannot be satisfied by accident.
    await assert.rejects(() => promise,
      (error) => error.driverFailurePhase === undefined &&
        /exit/iu.test(String(error.message)));
    // No poll and no grace period. The call settles only after the driver has
    // exited, so by this line it is already gone.
    assert.ok(gone(childPid), "the failed driver was left running");
    // The property this test exists for.
    assert.ok(!existsSync(lockFor(join(root, `child-${index}.pid`))),
      "the driver was killed before its trap could release the lock");
  }
});

test("SIGTERM while this process holds the team config lock releases it before exit",
  { timeout: 30_000 }, async () => {
  // The leaked locks this guards against were never a crash: remote.sh's own
  // "stop the old engine" path sends SIGTERM first (scripts/remote.sh), and a
  // handler-less Node process drops a pending `finally` on SIGTERM exactly as
  // it does on SIGKILL (measured separately, not assumed) -- so an ordinary
  // stop mid-critical-section is exactly as lock-leak-prone as a hard kill.
  // Real process, real signal: a handler installed on THIS test's process
  // would answer a different question.
  const root = await mkdtemp(join(tmpdir(), "agmsg-lock-sigterm-"));
  const lockDir = join(root, "teams", "demo", ".config.lock");
  const holderPath = `${lockDir}.holder`;
  const scriptPath = join(root, "hold-lock.mjs");
  const modulePath = fileURLToPath(new URL("../scripts/internal/remote-sync.mjs", import.meta.url));
  await mkdir(dirname(lockDir), { recursive: true });
  await writeFile(scriptPath,
    `import { withTeamConfigLock } from ${JSON.stringify(modulePath)};\n` +
    // A bare never-resolving promise has no libuv handle behind it, so it
    // would not keep this process alive at all -- it would just run to
    // completion and exit 0 with the lock still held, never reaching SIGTERM.
    // The real held-lock window (an in-flight capabilities request, or the
    // engine's own loop) always has one; this stands in for it.
    "setInterval(() => {}, 1_000_000);\n" +
    "withTeamConfigLock(\"demo\", () => new Promise(() => {})).catch(() => {});\n");
  const child = spawn(process.execPath, [scriptPath],
    { env: { ...process.env, AGMSG_SYNC_CONNECTION_DIR: root }, stdio: "ignore" });
  try {
    // Wait for all three paths, not just the directory. The child creates them
    // in one synchronous run (mkdir, then .owner, then the holder), but this
    // process watches from outside: it can see the directory while the child
    // is still between the mkdir and the holder write, and asserting the
    // holder at that moment failed intermittently on loaded runners. The
    // budget (20 s) also covers a cold import of remote-sync.mjs on a slow
    // macOS runner; the test's own timeout is 30 s.
    const lockFullyTaken = () => existsSync(lockDir) &&
      existsSync(join(lockDir, ".owner")) && existsSync(holderPath);
    for (let attempt = 0; attempt < 800 && !lockFullyTaken(); attempt += 1) {
      await new Promise((resolve) => setTimeout(resolve, 25));
    }
    assert.ok(existsSync(lockDir), "child never took the team config lock");
    assert.ok(existsSync(holderPath), "child never wrote its holder");
    assert.ok(existsSync(join(lockDir, ".owner")), "child never took the shared owner marker");
    child.kill("SIGTERM");
    await once(child, "exit");
    assert.ok(!existsSync(lockDir), "SIGTERM left the lock directory behind");
    assert.ok(!existsSync(holderPath), "SIGTERM left the holder file behind");
  } finally {
    if (child.exitCode === null && child.signalCode === null) child.kill("SIGKILL");
    await rm(root, { recursive: true });
  }
});

test("the storage driver that stops reading its input fails through its exit code, not the broken write",
  { timeout: 30_000 }, async (t) => {
  // The storage driver keeps its pipe: after evaluatePull() its input is
  // decrypted message content, on E2EE teams as much as plain ones, and a pipe
  // is what keeps that off disk. So a large page can lose its reader when the
  // driver exits before the whole page is written -- a busy `apply` waits out
  // its timeout and exits 11 while the parent is still writing -- and the write
  // comes back EPIPE (macOS: ENOTCONN or EPIPE, the errno set is not closed).
  //
  // That EPIPE is a symptom of the exit, not a verdict on the call. Concluding
  // "stdin-write failed" on it, ahead of the exit, is what masked a retryable
  // busy 11 as an unrecoverable error and ended #910's reprocess. So the call
  // must report the CHILD'S EXIT CODE: here a plain non-zero (7), asserted to
  // arrive as `driverExitCode` with no `driverFailurePhase` verdict in front of
  // it -- which is exactly what lets `driver` see an 11 and retry it. The busy
  // 11 -> retry path itself is covered by "driver() waits out a busy store".
  //
  // The trade this makes explicit: a driver that stops reading AND never exits
  // is no longer failed at once -- the call waits for its exit, the same trade
  // the roster (staged) path already makes above. Bounding a driver that hangs
  // without exiting is separate work, not done here; this driver exits.
  const root = await mkdtemp(join(tmpdir(), "agmsg-sync-driver-epipe-"));
  const script = (pidFile, helperFile) => `#!/usr/bin/env bash
echo $$ > ${JSON.stringify(pidFile)}
sleep 300 &
echo $! > ${JSON.stringify(helperFile)}
exec 0<&-
exit 7
`;
  const wide = "x".repeat(4096);
  const input = Array.from({ length: 512 }, (_, index) => ({ type: "probe", index, wide }));
  const { started, gone } = await withDriverEnvironment(t, root, script,
    (mock, config) => [
      () => driver("prepare", config, input, ["1"]),
    ]);

  for (const { promise, childPid } of started) {
    // The exit code won, and the EPIPE marker did not get in front of it. Both
    // are asserted: a rejection still carrying `stdin-write` would mean the old
    // premature verdict came back, and that marker is set in exactly one place,
    // so it cannot be satisfied by accident.
    await assert.rejects(() => promise,
      (error) => error.driverFailurePhase === undefined &&
        error.driverExitCode === 7 && /exit 7/u.test(String(error.message)));
    // The call settles only after the driver has exited, so by this line it is
    // already gone -- and it was NOT killed to get there.
    assert.ok(gone(childPid), "the failed driver was left running");
  }
});

test("a clean exit after a broken write is not a truncated success", { timeout: 30_000 }, async (t) => {
  // The order-independent half of the fix. A driver that reads a little of a
  // large page and then exits 0 leaves the parent's write without a reader --
  // EPIPE -- while the child's status is a success. The call must NOT report
  // that as a synced page: the child never received the rest. Whichever of
  // 'exit' (code 0) and the stdin error is seen first, the write error is what
  // settles it. Without the close-handler's fail-closed check this rejects only
  // when the exit is seen after the error, and passes as an empty success when
  // the clean exit is seen first -- so this pins the case that used to slip.
  const root = await mkdtemp(join(tmpdir(), "agmsg-sync-driver-trunc-"));
  const script = (pidFile, helperFile) => `#!/usr/bin/env bash
echo $$ > ${JSON.stringify(pidFile)}
sleep 300 &
echo $! > ${JSON.stringify(helperFile)}
head -c 50 >/dev/null
exit 0
`;
  const wide = "x".repeat(4096);
  const input = Array.from({ length: 512 }, (_, index) => ({ type: "probe", index, wide }));
  const { started } = await withDriverEnvironment(t, root, script,
    (mock, config) => [
      () => driver("prepare", config, input, ["1"]),
    ]);
  for (const { promise } of started) {
    await assert.rejects(() => promise,
      (error) => error.driverFailurePhase === "stdin-write");
  }
});

test("the storage driver exit grace is bounded above so a huge busy timeout cannot overflow the timer", () => {
  // setTimeout clamps a delay past its 32-bit millisecond limit to 1 ms, which
  // would kill a busy child almost at once -- so a safe integer past that limit
  // must not pass through. The env carries the storage busy timeout; the grace
  // is it plus slack, or the default when it is unusable.
  const TIMER_MAX = 2 ** 31 - 1;
  assert.equal(storageDriverExitGraceMs(undefined), 10000);           // default 5 s + slack
  // Empty means the same 5 s default the child reads from ${...:-5000}, NOT
  // Number("") === 0 -- otherwise the grace would equal the child's busy timeout
  // and the kill would race a busy exit 11.
  assert.equal(storageDriverExitGraceMs(""), 10000);
  assert.equal(storageDriverExitGraceMs("500"), 5500);                // the test value used below
  assert.equal(storageDriverExitGraceMs("5000"), 10000);              // default busy timeout
  for (const unusable of ["oops", "-1", "1.5", "9007199254740991", String(TIMER_MAX)]) {
    const grace = storageDriverExitGraceMs(unusable);
    assert.equal(grace, 10000, `${unusable} did not fall back to the default`);
    assert.ok(grace < TIMER_MAX, "grace must stay under the timer limit");
  }
  // The largest accepted busy timeout (one hour) is still well under the limit.
  assert.equal(storageDriverExitGraceMs("3600000"), 3605000);
  assert.ok(storageDriverExitGraceMs("3600000") < TIMER_MAX);
  assert.equal(storageDriverExitGraceMs("3600001"), 10000);           // over the cap -> default
});

test("the storage driver that stops reading AND never exits is still bounded and killed",
  { timeout: 30_000 }, async (t) => {
  // The other side of deferring to the exit code: a driver that loses the write
  // AND does not exit must not hang the call forever. The pipe path keeps its
  // SIGKILL bound for exactly this -- a timer past the busy timeout gives a real
  // (busy) child every chance to exit on its own, and only a child that takes
  // neither route is killed. Its failure carries the stdin-write marker, since
  // that is the only thing this child ever told us.
  //
  // AGMSG_BUSY_TIMEOUT is set low so the grace (timeout + slack) is a few
  // seconds, not the default ten: this is the one child the timer is allowed to
  // wait for, and there is no reason to make the suite wait the whole default.
  const root = await mkdtemp(join(tmpdir(), "agmsg-sync-driver-hang-"));
  const script = (pidFile, helperFile) => `#!/usr/bin/env bash
echo $$ > ${JSON.stringify(pidFile)}
sleep 300 &
echo $! > ${JSON.stringify(helperFile)}
exec 0<&-
exec sleep 300
`;
  const wide = "x".repeat(4096);
  const input = Array.from({ length: 512 }, (_, index) => ({ type: "probe", index, wide }));
  const previousBusy = process.env.AGMSG_BUSY_TIMEOUT;
  process.env.AGMSG_BUSY_TIMEOUT = "500";
  t.after(() => {
    if (previousBusy === undefined) delete process.env.AGMSG_BUSY_TIMEOUT;
    else process.env.AGMSG_BUSY_TIMEOUT = previousBusy;
  });
  const { started, gone } = await withDriverEnvironment(t, root, script,
    (mock, config) => [
      () => driver("prepare", config, input, ["1"]),
    ]);

  for (const { promise, childPid } of started) {
    // The bound fired: the marker is the child's only signal, and the driver was
    // killed rather than waited for without end.
    await assert.rejects(() => promise,
      (error) => error.driverFailurePhase === "stdin-write");
    assert.ok(gone(childPid), "the hung driver was left running past the bound");
  }
});

test("a driver is handed its whole input, from the start of it",
  { timeout: 30_000 }, async (t) => {
  // The input is staged in a file and that file's descriptor is handed over as
  // the child's stdin. Two ways that goes silently wrong, and neither one
  // announces itself -- the driver reads a short input or an empty one and
  // reports a perfectly successful sync of nothing:
  //
  //   - the descriptor the write used is passed on, and it sits at EOF
  //   - the file is still being written when the child starts reading
  //
  // So the driver counts what it actually received and the count is asserted
  // against what was sent. A payload well past any pipe buffer, because a small
  // one is delivered correctly by almost any mistake.
  const root = await mkdtemp(join(tmpdir(), "agmsg-sync-driver-input-"));
  const script = (pidFile, helperFile) => `#!/usr/bin/env bash
echo $$ > ${JSON.stringify(pidFile)}
echo $$ > ${JSON.stringify(helperFile)}
lines=$(wc -l)
printf '{"lines":%d}\\n' "$lines"
`;
  const wide = "x".repeat(4096);
  const RECORDS = 512;
  const input = Array.from({ length: RECORDS },
    (_, index) => ({ type: "probe", index, wide }));
  const { started } = await withDriverEnvironment(t, root, script,
    (mock, config) => [
      () => driver("prepare", config, input, ["1"]),
      () => rosterDriver("apply", config, input),
    ]);

  for (const { promise } of started) {
    const result = await promise;
    assert.equal(result[0]?.lines, RECORDS,
      "the driver did not receive every record that was sent");
  }
});

// The staged-input tests count `agmsg-driver-input-*` entries in the temp
// directory. Counted in the shared one, a slow removal by something else (an
// earlier test, antivirus or a file lock on Windows) shows up as a leak of
// THIS call. So the test gets a temp directory of its own, and only what the
// code under test creates can appear in it. os.tmpdir() reads these variables
// on every call, so the engine picks the new one up.
async function privateTmpdir(t) {
  const names = ["TMPDIR", "TEMP", "TMP"];
  const saved = names.map((name) => [name, process.env[name]]);
  const shared = tmpdir();
  const own = await mkdtemp(join(shared, "agmsg-own-tmp-"));
  for (const name of names) process.env[name] = own;
  t.after(async () => {
    for (const [name, value] of saved) {
      if (value === undefined) delete process.env[name];
      else process.env[name] = value;
    }
    if (!own.startsWith(shared)) throw new Error("unsafe test root");
    await rm(own, { recursive: true, force: true });
  });
  return { shared, own };
}

// Entries are removed shortly after settle on Windows, so a count is awaited
// up to a bound instead of read once.
async function stagedInputCount(dir, expected, { wait = true } = {}) {
  let count = -1;
  for (let attempt = 0; attempt < (wait ? 50 : 1); attempt += 1) {
    count = (await readdir(dir)).filter((entry) => entry.startsWith("agmsg-driver-input-")).length;
    if (count === expected) break;
    await new Promise((resolve) => setTimeout(resolve, 100));
  }
  return count;
}

test("a staged input leaves nothing behind, whether the call succeeds or fails",
  { timeout: 30_000 }, async (t) => {
  // What is staged is message content, so the temp directory is not a tidiness
  // matter. Two routes have to be checked and neither is the interesting one:
  // it is the DULL paths that leak, because the failure path is the one people
  // write cleanup for.
  //
  // Counted by name in the system temp directory rather than by watching the
  // implementation, so a future change of mechanism is still measured. The
  // baseline is taken first: this is a shared directory and something else may
  // already have left one, and asserting zero would be asserting about the
  // machine rather than about this call.
  const { shared, own } = await privateTmpdir(t);
  const residue = () => stagedInputCount(own, 0);
  const before = 0;

  const root = await mkdtemp(join(shared, "agmsg-sync-driver-residue-"));
  t.after(async () => {
    if (!root.startsWith(shared)) throw new Error("unsafe test root");
    await rm(root, { recursive: true, force: true });
  });
  const input = Array.from({ length: 8 }, (_, index) => ({ type: "probe", index }));

  const ok = (pidFile, helperFile) => `#!/usr/bin/env bash
echo $$ > ${JSON.stringify(pidFile)}
echo $$ > ${JSON.stringify(helperFile)}
cat > /dev/null
printf '{"ok":true}\\n'
`;
  // Repeated, and counted on descriptors as well as directories, because the
  // ORDINARY path is the one that matters most here: this runs every sync
  // cycle for the life of the engine. On this platform the file is already
  // unlinked by settle time, so a settle that forgot to release would leave no
  // directory at all and leak one descriptor per cycle -- invisible to a
  // directory count, and fatal over a long run.
  const descriptors = () => {
    try { return readdirSync("/dev/fd").length; } catch { return null; }
  };
  // Sequential, and driven directly rather than through the pid fixture. That
  // fixture waits for every driver to record a pid before it returns, and 24
  // bash processes at once is a lot to ask of a Windows runner -- a timeout
  // there would fail this test for the runner's speed rather than for a leak,
  // which is the wrong thing for it to be sensitive to.
  const okDriver = join(root, "ok-driver.sh");
  await writeFile(okDriver,
    "#!/usr/bin/env bash\ncat > /dev/null\nprintf '{\"ok\":true}\\n'\n",
    { mode: 0o700 });
  const previousRosterDriver = process.env.AGMSG_SYNC_ROSTER_DRIVER;
  process.env.AGMSG_SYNC_ROSTER_DRIVER = okDriver;
  t.after(() => {
    if (previousRosterDriver === undefined) delete process.env.AGMSG_SYNC_ROSTER_DRIVER;
    else process.env.AGMSG_SYNC_ROSTER_DRIVER = previousRosterDriver;
  });
  const config = {
    local_team: "residue", server_instance_id: "018f0000-0000-7000-8000-000000000001",
    remote_team_id: "018f0000-0000-7000-8000-000000000002", protocol_version: 1,
  };
  const openBefore = descriptors();
  for (let attempt = 0; attempt < 24; attempt += 1) {
    await rosterDriver("apply", config, input);
  }
  assert.equal(await residue(), before, "a successful call left its input behind");
  if (openBefore !== null) {
    // A bound, not equality: this process has descriptors of its own. Twenty-
    // four is not a margin.
    assert.ok(descriptors() < openBefore + 12,
      `successful calls leaked descriptors: ${openBefore} -> ${descriptors()}`);
  }

  const bad = await mkdtemp(join(shared, "agmsg-sync-driver-residue-"));
  const fails = (pidFile, helperFile) => `#!/usr/bin/env bash
echo $$ > ${JSON.stringify(pidFile)}
echo $$ > ${JSON.stringify(helperFile)}
echo "refused" >&2
exit 9
`;
  const { started: broken } = await withDriverEnvironment(t, bad, fails,
    (mock, config) => [() => rosterDriver("apply", config, input)]);
  for (const { promise } of broken) await assert.rejects(() => promise);
  assert.equal(await residue(), before, "a failed call left its input behind");

  // The third route, and the one nothing else here reaches: the spawn itself
  // fails. It is staged by then -- the input is written before the spawn, on
  // purpose -- so this is the window where the descriptor and, on Windows, a
  // named file of message content have no owner at all. A synchronous spawn
  // failure never reaches 'error', so the settle path that cleans up after
  // every other route is not on this one.
  //
  // Forced through the arguments rather than through the environment: a NUL in
  // an argument is rejected by spawn() before it does anything, which is a
  // synchronous throw and not an ENOENT the runner would answer later.
  // Called directly, without the driver fixture: nothing is started, so there
  // is no pid for that helper to wait on, and the driver script is never read
  // because the spawn does not get that far.
  // On this platform the directory count cannot see this route at all, and
  // saying so is the point: the name is taken away at handover, so what a
  // spawn failure strands here is the DESCRIPTOR, not a directory. Windows,
  // where the file cannot be unlinked while open, is the other way round --
  // there the directory assertion above is the one that catches it, which is
  // why this test runs in the focused Windows leg too.
  //
  // So the descriptor is counted, and the route is run enough times that one
  // leaked per call is unmistakable rather than lost in noise.
  const spawnOpenBefore = descriptors();
  for (let attempt = 0; attempt < 24; attempt += 1) {
    await assert.rejects(() => rosterDriver("apply", {
      local_team: "team\u0000name",
      server_instance_id: "018f0000-0000-7000-8000-000000000001",
      remote_team_id: "018f0000-0000-7000-8000-000000000002",
      protocol_version: 1,
    }, input));
  }
  assert.equal(await residue(), before, "a failed spawn left its input behind");
  if (spawnOpenBefore !== null) {
    // Not exact equality: this process is doing other things, and a count that
    // has to be identical would fail on something unrelated. Twenty-four leaked
    // descriptors is not a margin, it is the defect.
    assert.ok(descriptors() < spawnOpenBefore + 12,
      `a failed spawn leaked its descriptor: ${spawnOpenBefore} -> ${descriptors()}`);
  }
});

test("the staged input has no name for as long as the driver is reading it",
  { timeout: 30_000 }, async (t) => {
  // The claim this binds is the security one, and until now nothing tested it:
  // the file is unlinked as soon as its read-only descriptor is open, so for
  // the whole life of the call there is a file being read that nothing can
  // open by name -- which is what makes "a parent that dies leaves no message
  // content behind" true rather than hopeful.
  //
  // Every other test here looks AFTER the call, and by then the settle path has
  // cleaned up whether the handover unlinked or not. So this one looks WHILE
  // the driver is alive and still reading, which is the only window where the
  // two differ.
  //
  // POSIX only, and not skipped quietly on Windows for a bad reason: there a
  // file cannot be unlinked while open, so the directory is SUPPOSED to survive
  // until settle, and the residue test is what covers it.
  if (process.platform === "win32") {
    t.skip("Windows cannot unlink an open file; settle-time removal covers it there");
    return;
  }
  const { shared, own } = await privateTmpdir(t);
  const residue = () => stagedInputCount(own, 0);
  const before = 0;

  const root = await mkdtemp(join(shared, "agmsg-sync-driver-unnamed-"));
  // Writes its pid, then stays alive without having read its input yet -- the
  // fixture helper returns once that pid is on disk, so the check below lands
  // inside the call rather than after it.
  const script = (pidFile, helperFile) => `#!/usr/bin/env bash
echo $$ > ${JSON.stringify(pidFile)}
echo $$ > ${JSON.stringify(helperFile)}
sleep 2
cat > /dev/null
printf '{"ok":true}\\n'
`;
  const input = Array.from({ length: 2000 }, (_, index) => ({ type: "probe", index }));
  const { started } = await withDriverEnvironment(t, root, script,
    (mock, config) => [() => rosterDriver("apply", config, input)]);

  // One read, no waiting: waiting would let a name that goes away later pass.
  assert.equal(await stagedInputCount(own, 0, { wait: false }), before,
    "the staged input still had a name while the driver was reading it");
  for (const { promise } of started) await promise;
  assert.equal(await residue(), before, "and none after it settled");
});

test("a cleanup that cannot remove the staged input says so, and does not fail the call",
  { timeout: 30_000 }, async (t) => {
  // The staged file is message content. When its removal fails there are two
  // wrong answers and this takes neither: failing the call would trade a sync
  // that completed for a cleanup detail the caller cannot act on, and staying
  // silent would leave that content on disk with nobody told.
  //
  // Driven directly rather than through a driver call, because the state it
  // needs -- a directory that refuses removal -- cannot be arranged from
  // outside `runDriver` without reaching into the timing of its own staging,
  // and a test that depends on that timing breaks on the next refactor for
  // reasons unrelated to what it checks.
  if (process.platform === "win32") {
    t.skip("chmod is the mechanism here and Windows does not honour it that way");
    return;
  }
  if (process.getuid?.() === 0) {
    t.skip("root ignores the permissions this arranges, so the failure never happens");
    return;
  }
  const parent = await mkdtemp(join(tmpdir(), "agmsg-sync-stuck-"));
  // Registered against the parent the moment it exists, before anything below
  // can throw. Hooking cleanup up only once the fixture is fully built means
  // the half-built cases -- the ones a failure actually produces -- are the
  // ones that leak.
  t.after(async () => {
    // The chmod is best effort on purpose: it runs before the directory below
    // necessarily exists, and its only job is to make the removal possible.
    await chmod(join(parent, "refuses-removal"), 0o700).catch(() => {});
    // The removal is NOT. `force: true` already treats a path that is not there
    // as success, so a catch here could only ever hide a real failure -- and
    // what it would hide is this fixture's content staying on disk while the
    // test reports green, which is the exact shape this test is about.
    await rm(parent, { recursive: true, force: true });
  });
  // NOT named `agmsg-driver-input-*`. That prefix is what the residue test
  // counts, and a fixture standing in the middle of another test's instrument
  // is a fixture that can fail it -- or, worse, hide a real leak inside its own
  // noise. What is under test here is the helper, which takes any path.
  const directory = join(parent, "refuses-removal");
  await mkdir(directory);
  const staged = join(directory, "input.jsonl");
  await writeFile(staged, "{\"a\":1}\n");
  // Not writable, so the file inside it cannot be unlinked and the recursive
  // removal has to fail.
  await chmod(directory, 0o500);
  // Everything comes back afterwards -- see the hook above, registered before
  // this could throw. This test's whole subject is content left on disk when a
  // removal fails; leaving that content on disk would be an odd way to make
  // the point, and the run after this one inherits it.

  const warnings = [];
  const collect = (warning) => warnings.push(warning);
  process.on("warning", collect);
  try {
    // Must not throw. That is half the contract, and it is asserted by this
    // call standing here: a throw propagates out of the finally and fails the
    // test before it can reach the assertion below.
    discardInputDirectory(directory, "the driver call ended");
    // emitWarning is delivered on the next tick.
    await new Promise((resolve) => setImmediate(resolve));
  } finally {
    // In a finally, not on the straight line. A regression that makes the
    // helper throw would otherwise leave this listener attached for the rest
    // of the file -- so the first failure would be followed by a second,
    // unrelated one, in whichever test happens to warn next.
    process.off("warning", collect);
  }

  // The directory itself, because that is the one thing an operator needs in
  // order to go and remove it. A warning that says "cleanup failed" and not
  // where is a warning that cannot be acted on.
  assert.ok(warnings.some((warning) => warning.message.includes(directory)),
    `no warning named the directory left behind: ${warnings.map((w) => w.message)}`);
});

test("a driver that fails after starting a helper fails the call, and says how",
  { timeout: 30_000 }, async (t) => {
  // The ordinary failure: the driver reads its input, so there is no stream
  // error anywhere, and then exits non-zero. It has a background helper holding
  // the inherited pipes, so 'close' never arrives -- an engine that settled
  // non-zero exits there would hang on the most common failure it has, and the
  // stream-error fix alone would not have touched this path.
  const root = await mkdtemp(join(tmpdir(), "agmsg-sync-exit-"));
  const script = (pidFile, helperFile) => `#!/usr/bin/env bash
echo $$ > ${JSON.stringify(pidFile)}
sleep 300 &
echo $! > ${JSON.stringify(helperFile)}
echo "driver is giving up" >&2
cat > /dev/null
exit 7
`;
  const input = [{ type: "probe" }];
  const { started, gone } = await withDriverEnvironment(t, root, script,
    (mock, config) => [
      () => driver("prepare", config, input, ["1"]),
      () => rosterDriver("apply", config, input),
    ]);

  for (const { promise, childPid } of started) {
    // The exit code has to survive: it is the whole diagnostic. So does the
    // stderr collected before the child went away.
    await assert.rejects(() => promise, (error) =>
      // The number is labelled and the team is named: `failed (7)` did not say
      // which field 7 came from, nor which team it was about (#782).
      /failed for team 't' \(exit 7\)/u.test(error.message) &&
      /giving up/u.test(error.message));
    assert.ok(gone(childPid), "the failed driver was left running");
  }
});

// Sets AGMSG_SYNC_DRIVER / AGMSG_SYNC_ROSTER_DRIVER per call, restores them
// whatever happens, and hands back the started calls with their pids collected.
async function withDriverEnvironment(t, root, script, buildCalls) {
  const config = {
    local_team: "t", server_instance_id: "018f3f7e-0000-7000-8000-000000000001",
    remote_team_id: "018f3f7e-0000-7000-8000-000000000002", protocol_version: 1,
  };
  const previousDriver = process.env.AGMSG_SYNC_DRIVER;
  const previousRoster = process.env.AGMSG_SYNC_ROSTER_DRIVER;
  t.after(async () => {
    if (previousDriver === undefined) delete process.env.AGMSG_SYNC_DRIVER;
    else process.env.AGMSG_SYNC_DRIVER = previousDriver;
    if (previousRoster === undefined) delete process.env.AGMSG_SYNC_ROSTER_DRIVER;
    else process.env.AGMSG_SYNC_ROSTER_DRIVER = previousRoster;
    if (!root.startsWith(tmpdir())) throw new Error("unsafe test root");
    await rm(root, { recursive: true, force: true });
  });

  const built = buildCalls(null, config);
  // Each call reads the driver path from the environment when it runs, so the
  // path is set immediately before that call and never shared between them.
  const calls = built.map((call) => (mockPath) => {
    process.env.AGMSG_SYNC_DRIVER = mockPath;
    process.env.AGMSG_SYNC_ROSTER_DRIVER = mockPath;
    return call();
  });
  return driverLifecycleFixture(t, { script, calls, root });
}

test("storage driver subprocess cannot observe HTTP or age identity secrets", async () => {
  const root = await mkdtemp(join(tmpdir(), "agmsg-sync-driver-env-"));
  const mock = join(root, "driver.sh");
  // Same EPIPE race as the two stubs #759 fixed for #755: this one prints and
  // exits without reading stdin, so a parent write/end that lands after exit
  // hits a closed pipe and is reported as a driver failure. `cat` drains stdin
  // first so the child stays alive until the parent has finished writing.
  await writeFile(mock, `#!/usr/bin/env bash
cat >/dev/null
[ -z "\${AGMSG_SYNC_TOKEN:-}" ] || exit 99
[ -z "\${AGMSG_SYNC_TRUST_DIR:-}" ] || exit 95
[ -z "\${AGMSG_AGE_IDENTITY:-}" ] || exit 98
[ -z "\${AGMSG_AGE_IDENTITY_FILE:-}" ] || exit 97
[ -z "\${AGMSG_SYNC_AGE_IDENTITY_EPOCH_1:-}" ] || exit 96
printf '{"type":"mock-ok"}\\n'
`, { mode: 0o700 });
  const previousDriver = process.env.AGMSG_SYNC_DRIVER;
  const previousToken = process.env.AGMSG_SYNC_TOKEN;
  const previousIdentity = process.env.AGMSG_AGE_IDENTITY;
  const previousIdentityFile = process.env.AGMSG_AGE_IDENTITY_FILE;
  const previousSyncIdentity = process.env.AGMSG_SYNC_AGE_IDENTITY_EPOCH_1;
  const previousTrust = process.env.AGMSG_SYNC_TRUST_DIR;
  process.env.AGMSG_SYNC_DRIVER = mock;
  process.env.AGMSG_SYNC_TOKEN = "must-not-cross-driver-boundary";
  process.env.AGMSG_AGE_IDENTITY = "AGE-SECRET-KEY-1FIXTURE";
  process.env.AGMSG_AGE_IDENTITY_FILE = "/secret/identity";
  process.env.AGMSG_SYNC_AGE_IDENTITY_EPOCH_1 = "/secret/identity";
  process.env.AGMSG_SYNC_TRUST_DIR = "/durable/trust";
  try {
    assert.deepEqual(await driver("prepare", config, [], ["1"]), [{ type: "mock-ok" }]);
  } finally {
    if (previousDriver === undefined) delete process.env.AGMSG_SYNC_DRIVER;
    else process.env.AGMSG_SYNC_DRIVER = previousDriver;
    if (previousToken === undefined) delete process.env.AGMSG_SYNC_TOKEN;
    else process.env.AGMSG_SYNC_TOKEN = previousToken;
    if (previousIdentity === undefined) delete process.env.AGMSG_AGE_IDENTITY;
    else process.env.AGMSG_AGE_IDENTITY = previousIdentity;
    if (previousIdentityFile === undefined) delete process.env.AGMSG_AGE_IDENTITY_FILE;
    else process.env.AGMSG_AGE_IDENTITY_FILE = previousIdentityFile;
    if (previousSyncIdentity === undefined) delete process.env.AGMSG_SYNC_AGE_IDENTITY_EPOCH_1;
    else process.env.AGMSG_SYNC_AGE_IDENTITY_EPOCH_1 = previousSyncIdentity;
    if (previousTrust === undefined) delete process.env.AGMSG_SYNC_TRUST_DIR;
    else process.env.AGMSG_SYNC_TRUST_DIR = previousTrust;
    if (!root.startsWith(join(tmpdir(), "agmsg-sync-driver-env-"))) throw new Error("unsafe test root");
    await rm(root, { recursive: true });
  }
});

test("age-v1 write selection exposes only public epoch material", () => {
  const recipients = ["age1mmqjrejftea4f6xh47lhpc0jn4vw0yuhz349sw2e3sfl22k5gcjsv6xcvp"];
  const ageConfig = {
    ...config,
    cipher_profile: "age-v1",
    local_security_history: [{ local_security_revision: "0", effective_from_seq: "1",
      minimum_security_mode: "e2ee-required" }],
    age_v1: { epoch_snapshot: { history: [{ epoch_revision: "0", effective_from_seq: "1",
      cipher: "age-v1", key_id: "epoch-1", recipients }] },
    identity_files: { "epoch-1": "/secret/identity" } },
  };
  const policy = {
    protocol_version: 1, server_instance_id: config.server_instance_id,
    team_id: config.remote_team_id, min_available_seq: "0", current_seq: "4",
    next_sequence_boundary: "5", accepted_envelope_versions: [1],
    write_allowed_ciphers: ["age-v1"], policy_revision: "0", effective_from_seq: "1",
    max_blob_bytes: "1048576", policy_history: [{ policy_revision: "0",
      effective_from_seq: "1", accepted_envelope_versions: [1],
      write_allowed_ciphers: ["age-v1"] }],
  };
  const selected = selectWriteProfile(ageConfig, policy);
  assert.deepEqual(selected, { eligible: true, profile: "age-v1", key_id: "epoch-1", recipients });
  assert.equal(JSON.stringify(selected).includes("identity"), false);
});

test("age-v1 configuration verifies the complete epoch snapshot hash chain", () => {
  assert.throws(() => ageSnapshotDigest({ bad: "\ud800" }), /lone surrogate/u);
  assert.throws(() => ageSnapshotDigest({ ["\udc00"]: "bad-key" }), /lone surrogate/u);
  const initialAgeSnapshot = {
    profile: "age-v1",
    server_instance_id: config.server_instance_id,
    team_id: config.remote_team_id,
    epoch_revision: "0",
    writer_generation: "0",
    authorized_writers: ["writer-a"],
    previous_snapshot_sha256: null,
    history: [{ epoch_revision: "0", effective_from_seq: "1", cipher: "age-v1",
      key_id: "epoch-1", recipients: [
        "age1mmqjrejftea4f6xh47lhpc0jn4vw0yuhz349sw2e3sfl22k5gcjsv6xcvp",
      ] }],
  };
  const ageConfig = { ...config, cipher_profile: "age-v1", age_v1: {
    epoch_snapshot: initialAgeSnapshot,
    checkpoint: { epoch_revision: "0", writer_generation: "0",
      snapshot_sha256: ageSnapshotDigest(initialAgeSnapshot),
      confirmed_at: "2026-07-21T00:00:00.000Z" },
    identity_files: {}, age_version: "v1.3.1",
  } };
  assert.doesNotThrow(() => validateAgeConfiguration(ageConfig));
  assert.throws(() => validateAgeConfiguration({ ...ageConfig, age_v1: {
    ...ageConfig.age_v1, checkpoint: { ...ageConfig.age_v1.checkpoint,
      snapshot_sha256: "0".repeat(64) },
  } }), /checkpoint/u);
  assert.throws(() => validateAgeConfiguration({ ...ageConfig, age_v1: {
    ...ageConfig.age_v1,
    epoch_snapshot: { ...initialAgeSnapshot, previous_snapshot_sha256: "1".repeat(64) },
  } }), /hash chain/u);
  const rotatedAgeSnapshot = { ...initialAgeSnapshot, epoch_revision: "1",
    writer_generation: "1", previous_snapshot_sha256: ageSnapshotDigest(initialAgeSnapshot),
    history: [...initialAgeSnapshot.history, { ...initialAgeSnapshot.history[0], epoch_revision: "1",
      effective_from_seq: "2", key_id: "epoch-2" }] };
  const chainedAgeConfig = { ...ageConfig, age_v1: {
    ...ageConfig.age_v1,
    epoch_snapshots: [initialAgeSnapshot, rotatedAgeSnapshot],
    epoch_snapshot: undefined,
    checkpoint: { ...ageConfig.age_v1.checkpoint, epoch_revision: "1",
      writer_generation: "1",
      snapshot_sha256: ageSnapshotDigest(rotatedAgeSnapshot) },
  } };
  assert.doesNotThrow(() => validateAgeConfiguration(chainedAgeConfig));

  const tamperedInitial = { ...initialAgeSnapshot, authorized_writers: ["writer-b"] };
  assert.throws(() => validateAgeConfiguration({ ...chainedAgeConfig, age_v1: {
    ...chainedAgeConfig.age_v1,
    epoch_snapshots: [tamperedInitial, rotatedAgeSnapshot],
  } }), /hash chain/u);

  const reusedKeyId = {
    ...rotatedAgeSnapshot,
    history: [...initialAgeSnapshot.history, {
      ...rotatedAgeSnapshot.history.at(-1),
      key_id: initialAgeSnapshot.history[0].key_id,
      recipients: ["age1ykvctct4aklx4f4mnjd8rmzqs7p2le9ufg4faydljsk5mvcy0pls27mu64"],
    }],
  };
  assert.throws(() => validateAgeConfiguration({ ...chainedAgeConfig, age_v1: {
    ...chainedAgeConfig.age_v1,
    epoch_snapshots: [initialAgeSnapshot, reusedKeyId],
    checkpoint: { ...chainedAgeConfig.age_v1.checkpoint,
      snapshot_sha256: ageSnapshotDigest(reusedKeyId) },
  } }), /conflicting recipient manifests/u);

  const revisionTwo = { ...rotatedAgeSnapshot, epoch_revision: "2", writer_generation: "2",
    previous_snapshot_sha256: ageSnapshotDigest(rotatedAgeSnapshot),
    history: [...rotatedAgeSnapshot.history, {
      ...rotatedAgeSnapshot.history.at(-1), epoch_revision: "2",
      effective_from_seq: "3", key_id: "epoch-3" }] };
  assert.throws(() => validateAgeConfiguration({ ...chainedAgeConfig, age_v1: {
    ...chainedAgeConfig.age_v1, epoch_snapshots: [initialAgeSnapshot, revisionTwo],
    checkpoint: { ...chainedAgeConfig.age_v1.checkpoint, epoch_revision: "2",
      writer_generation: "2", snapshot_sha256: ageSnapshotDigest(revisionTwo) },
  } }), /missing revision/u);
});

test("initial age snapshot uses the key id as its sole writer and stable JCS", () => {
  const keyId = "epoch-initial";
  const recipient = "age1mmqjrejftea4f6xh47lhpc0jn4vw0yuhz349sw2e3sfl22k5gcjsv6xcvp";
  const epoch = {
    key_id: keyId,
    epoch_revision: 0,
    writer_generation: 0,
    recipient,
    previous_snapshot_sha256: null,
    created_at: "2026-07-30T00:00:00Z",
  };
  const teamConfig = {
    name: "demo",
    agents: {},
    remote_key: { current: epoch, epochs: [epoch] },
    remote_binding: {
      endpoint: "https://sync.example.test",
      server_instance_id: config.server_instance_id,
      remote_team_id: config.remote_team_id,
      remote_team_name: "demo",
      protocol_version: 1,
      capabilities: { write_allowed_ciphers: ["none", "age-v1"] },
      connected_at: "2026-07-30T00:00:00Z",
      disconnected_at: null,
    },
  };
  const first = initialAgeSnapshot(teamConfig);
  const second = initialAgeSnapshot(JSON.parse(JSON.stringify(teamConfig)));
  assert.deepEqual(first.authorized_writers, [keyId]);
  assert.equal(canonicalJson(first), canonicalJson(second));
  assert.equal(ageSnapshotDigest(first), ageSnapshotDigest(second));
  assert.match(ageSnapshotDigest(first), /^[0-9a-f]{64}$/u);
  assert.doesNotThrow(() => validateAgeConfiguration({
    ...config,
    cipher_profile: "age-v1",
    local_security_history: [{
      local_security_revision: "0",
      effective_from_seq: "1",
      minimum_security_mode: "e2ee-required",
    }],
    age_v1: {
      epoch_snapshot: first,
      checkpoint: {
        epoch_revision: "0",
        writer_generation: "0",
        snapshot_sha256: ageSnapshotDigest(first),
        confirmed_at: "2026-07-30T00:00:00Z",
      },
      identity_files: {},
      age_version: "v1.3.1",
    },
  }));
});

test("retained age checkpoint survives sync config reset and rejects same-revision conflict", async () => {
  const root = await mkdtemp(join(tmpdir(), "agmsg-age-trust-"));
  const previousTrust = process.env.AGMSG_SYNC_TRUST_DIR;
  const previousStorage = process.env.AGMSG_SYNC_STORAGE_DIR;
  process.env.AGMSG_SYNC_TRUST_DIR = join(root, "trust");
  process.env.AGMSG_SYNC_STORAGE_DIR = join(root, "resettable-store");
  const initialAgeSnapshot = {
    profile: "age-v1", server_instance_id: config.server_instance_id,
    team_id: config.remote_team_id, epoch_revision: "0", writer_generation: "0",
    authorized_writers: ["writer-a"], previous_snapshot_sha256: null,
    history: [{ epoch_revision: "0", effective_from_seq: "1", cipher: "age-v1",
      key_id: "epoch-1", recipients: [
        "age1mmqjrejftea4f6xh47lhpc0jn4vw0yuhz349sw2e3sfl22k5gcjsv6xcvp",
      ] }],
  };
  const makeConfig = (value) => ({ ...config, cipher_profile: "age-v1", age_v1: {
    epoch_snapshot: value,
    checkpoint: { epoch_revision: "0", writer_generation: "0",
      snapshot_sha256: ageSnapshotDigest(value), confirmed_at: "2026-07-21T00:00:00.000Z" },
    identity_files: {}, age_version: "v1.3.1",
  } });
  try {
    await assert.rejects(
      retainAgeCheckpoint(makeConfig(initialAgeSnapshot), undefined), /operator-live/u);
    const retained = await retainAgeCheckpoint(
      makeConfig(initialAgeSnapshot), "operator-live");
    assert.equal(retained.snapshot_sha256, ageSnapshotDigest(initialAgeSnapshot));
    const resettableConfig = join(process.env.AGMSG_SYNC_STORAGE_DIR, "remote-sync", "demo.json");
    await mkdir(join(process.env.AGMSG_SYNC_STORAGE_DIR, "remote-sync"), { recursive: true });
    await writeFile(resettableConfig, "{}\n");
    await unlink(resettableConfig);
    const conflicting = { ...initialAgeSnapshot, authorized_writers: ["writer-b"] };
    await assert.rejects(retainAgeCheckpoint(makeConfig(conflicting), "operator-live"),
      /same-revision conflict/u);
    const rotatedAgeSnapshot = {
      ...initialAgeSnapshot,
      epoch_revision: "1",
      writer_generation: "1",
      previous_snapshot_sha256: ageSnapshotDigest(initialAgeSnapshot),
      history: [...initialAgeSnapshot.history, {
        ...initialAgeSnapshot.history[0], epoch_revision: "1",
        effective_from_seq: "2", key_id: "epoch-2",
      }],
    };
    const advanced = { ...config, cipher_profile: "age-v1", age_v1: {
      epoch_snapshots: [initialAgeSnapshot, rotatedAgeSnapshot],
      checkpoint: { epoch_revision: "1", writer_generation: "1",
        snapshot_sha256: ageSnapshotDigest(rotatedAgeSnapshot),
        confirmed_at: "2026-07-22T00:00:00.000Z" },
      identity_files: {}, age_version: "v1.3.1",
    } };
    const retainedAdvanced = await retainAgeCheckpoint(advanced, "operator-live");
    assert.equal(retainedAdvanced.epoch_revision, "1");
    await assert.rejects(retainAgeCheckpoint(makeConfig(initialAgeSnapshot), "operator-live"),
      /rollback/u);
  } finally {
    if (previousTrust === undefined) delete process.env.AGMSG_SYNC_TRUST_DIR;
    else process.env.AGMSG_SYNC_TRUST_DIR = previousTrust;
    if (previousStorage === undefined) delete process.env.AGMSG_SYNC_STORAGE_DIR;
    else process.env.AGMSG_SYNC_STORAGE_DIR = previousStorage;
    await rm(root, { recursive: true });
  }
});

test("age configure authenticates the connected credential before retaining trust", async () => {
  const previousResponseStub = responseStub;
  await withConnectedCredential(async (root) => {
    await writeConnectedTeam(root, { capabilities: { write_allowed_ciphers: ["age-v1"] } });
    const ageSnapshot = {
      authorized_writers: ["writer-a"],
      epoch_revision: "0",
      history: [{ cipher: "age-v1", effective_from_seq: "1", epoch_revision: "0",
        key_id: "epoch-1", recipients: [
          "age1mmqjrejftea4f6xh47lhpc0jn4vw0yuhz349sw2e3sfl22k5gcjsv6xcvp",
        ] }],
      previous_snapshot_sha256: null,
      profile: "age-v1",
      server_instance_id: config.server_instance_id,
      team_id: config.remote_team_id,
      writer_generation: "0",
    };
    const ageSnapshotPath = join(root, "epoch-snapshot.json");
    await writeFile(ageSnapshotPath, JSON.stringify(ageSnapshot));
    const fakeAge = join(root, "age");
    await writeFile(fakeAge, "#!/bin/sh\necho v1.3.1\n", { mode: 0o700 });
    const saved = {
      storage: process.env.AGMSG_SYNC_STORAGE_DIR,
      trust: process.env.AGMSG_SYNC_TRUST_DIR,
      age: process.env.AGMSG_AGE_BIN,
    };
    process.env.AGMSG_SYNC_STORAGE_DIR = join(root, "store");
    process.env.AGMSG_SYNC_TRUST_DIR = join(root, "trust");
    process.env.AGMSG_AGE_BIN = fakeAge;
    let calls = 0;
    responseStub = async () => {
      calls += 1;
      if (calls === 1) {
        // The health reply has to name the team, or configure refuses here and
        // the credential check below is never reached — this test would then
        // pass on the wrong rejection.
        return new Response(JSON.stringify({ status: "ok", database: "ok",
          server_instance_id: config.server_instance_id,
          team_id: config.remote_team_id }), {
          status: 200, headers: { "Agmsg-Protocol-Version": "1" },
        });
      }
      return new Response(JSON.stringify({ protocol_version: 1,
        error: { code: "unauthenticated" } }), {
        status: 401, headers: { "Agmsg-Protocol-Version": "1" },
      });
    };
    try {
      await assert.rejects(configure({ team: "demo", server: "https://sync.example",
        "team-id": config.remote_team_id, "minimum-security": "e2ee-required",
        cipher: "age-v1", "age-snapshot": ageSnapshotPath,
        "age-checkpoint": `0:${ageSnapshotDigest(ageSnapshot)}`,
        "age-confirmation": "operator-live" }), /unauthenticated/u);
      assert.equal(calls, 2);
      await assert.rejects(readdir(process.env.AGMSG_SYNC_TRUST_DIR),
        (error) => error.code === "ENOENT");
    } finally {
      responseStub = previousResponseStub;
      if (saved.storage === undefined) delete process.env.AGMSG_SYNC_STORAGE_DIR;
      else process.env.AGMSG_SYNC_STORAGE_DIR = saved.storage;
      if (saved.trust === undefined) delete process.env.AGMSG_SYNC_TRUST_DIR;
      else process.env.AGMSG_SYNC_TRUST_DIR = saved.trust;
      if (saved.age === undefined) delete process.env.AGMSG_AGE_BIN;
      else process.env.AGMSG_AGE_BIN = saved.age;
    }
  });
});

test("age configure extends a stored chain and activates its announced epoch", async () => {
  const previousResponseStub = responseStub;
  await withConnectedCredential(async (root) => {
    await writeConnectedTeam(root, { capabilities: { write_allowed_ciphers: ["age-v1"] } });
    const identityDir = join(root, "run", "remote-credentials", "demo", "keys");
    const identity1 = join(identityDir, "epoch-1.key");
    await mkdir(identityDir, { recursive: true });
    await writeFile(identity1,
      "AGE-SECRET-KEY-14Z7XMNPZTPEMMM6DG2FSKEH042L7UMU79T645GAQJKU2LLJGPM2S7GWNLQ\n",
      { mode: 0o600 });
    const recipient1 = readNativeAgeIdentity(identity1).recipient;
    const recipient0 = recipient1;
    const ageSnapshot0 = {
      authorized_writers: ["writer-a"],
      epoch_revision: "0",
      history: [{ cipher: "age-v1", effective_from_seq: "1", epoch_revision: "0",
        key_id: "epoch-0", recipients: [recipient0] }],
      previous_snapshot_sha256: null,
      profile: "age-v1",
      server_instance_id: config.server_instance_id,
      team_id: config.remote_team_id,
      writer_generation: "0",
    };
    const ageSnapshot1 = {
      ...ageSnapshot0,
      epoch_revision: "1",
      history: [...ageSnapshot0.history, {
        cipher: "age-v1", effective_from_seq: "2", epoch_revision: "1",
        key_id: "epoch-1", recipients: [recipient1],
      }],
      previous_snapshot_sha256: ageSnapshotDigest(ageSnapshot0),
      writer_generation: "1",
    };
    const ageSnapshot0Path = join(root, "epoch-snapshot-0.json");
    const ageSnapshot1Path = join(root, "epoch-snapshot-1.json");
    await writeFile(ageSnapshot0Path, JSON.stringify(ageSnapshot0));
    await writeFile(ageSnapshot1Path, JSON.stringify(ageSnapshot1));
    const fakeAge = join(root, "age");
    await writeFile(fakeAge, "#!/bin/sh\necho v1.3.1\n", { mode: 0o700 });
    const saved = {
      storage: process.env.AGMSG_SYNC_STORAGE_DIR,
      trust: process.env.AGMSG_SYNC_TRUST_DIR,
      age: process.env.AGMSG_AGE_BIN,
    };
    process.env.AGMSG_SYNC_STORAGE_DIR = join(root, "store");
    process.env.AGMSG_SYNC_TRUST_DIR = join(root, "trust");
    process.env.AGMSG_AGE_BIN = fakeAge;
    responseStub = async (url) => {
      const body = String(url).endsWith("/v1/health") ?
        // team_id too: configure now reads it back and refuses a server that
        // names a different team, so a stub that omits it is a server which
        // does not answer per-team.
        { status: "ok", database: "ok", server_instance_id: config.server_instance_id,
          team_id: config.remote_team_id } :
        capsFor(["age-v1"]);
      return new Response(JSON.stringify(body), {
        status: 200, headers: { "Agmsg-Protocol-Version": "1" },
      });
    };
    try {
      await configure({ team: "demo", server: "https://sync.example",
        "team-id": config.remote_team_id, "minimum-security": "e2ee-required",
        cipher: "age-v1", "age-snapshot": [ageSnapshot0Path],
        "age-checkpoint": `0:${ageSnapshotDigest(ageSnapshot0)}`,
        "age-confirmation": "operator-live", "age-identity": [`epoch-0=${identity1}`] });
      const mutationId = "018f3f7e-0000-7000-8000-000000000025";
      await writeFile(join(root, "teams", "demo", "roster.jsonl"), [
        JSON.stringify({ type: "key_rotated", id: mutationId, epoch: "1",
          key_id: "epoch-1", fingerprint: createHash("sha256").update(recipient1).digest("hex"),
          at: "2026-07-30T00:00:00.000000Z" }),
        JSON.stringify({ type: "roster_synced", mutation_id: mutationId, server_seq: "1",
          wire_id: "550e8400-e29b-41d4-a716-446655440006",
          server_instance_id: config.server_instance_id,
          remote_team_id: config.remote_team_id }), "",
      ].join("\n"));
      // The REAL one-shot engine, on a host whose journal names epoch 1 and whose stored chain stops at epoch 0:
      // it ends with the stated status 18 (so a fetch round can run the key step), and so does nothing else that
      // ends this way (`reprocess` on the same store ends with 1).
      const engine = join(dirname(fileURLToPath(import.meta.url)), "..", "scripts", "internal", "remote-sync.mjs");
      const ran = spawnSync(process.execPath, [engine, "once", "--team", "demo", "--max-seconds", "5"],
        { encoding: "utf8", env: { ...process.env } });
      assert.equal(ran.status, 18, ran.stderr);
      assert.match(ran.stderr, /import its authority-confirmed epoch snapshot/u);
      const other = spawnSync(process.execPath, [engine, "reprocess", "--team", "demo"],
        { encoding: "utf8", env: { ...process.env } });
      assert.equal(other.status, 1, other.stderr);
      await configure({ team: "demo", server: "https://sync.example",
        "team-id": config.remote_team_id, "minimum-security": "e2ee-required",
        cipher: "age-v1", "age-snapshot": [ageSnapshot0Path, ageSnapshot1Path],
        "age-checkpoint": `1:${ageSnapshotDigest(ageSnapshot1)}`,
        "age-confirmation": "operator-live", "age-identity": [`epoch-1=${identity1}`] });
      const stored = JSON.parse(await readFile(
        join(process.env.AGMSG_SYNC_STORAGE_DIR, "remote-sync", "demo.json"), "utf8"));
      assert.equal(stored.age_v1.epoch_snapshots.length, 2);
      assert.equal(stored.age_v1.identity_files["epoch-0"], identity1);
      assert.equal(stored.age_v1.identity_files["epoch-1"], identity1);
      const loaded = await loadConfig("demo");
      assert.equal(loaded.age_v1_runtime_history.length, 1);
      assert.equal(loaded.age_v1_runtime_history[0].key_id, "epoch-1");
      const afterFirstSequence = {
        ...capsFor(["age-v1"]), current_seq: "1", next_sequence_boundary: "2",
      };
      assert.equal(selectWriteProfile(loaded, afterFirstSequence).key_id, "epoch-1");
    } finally {
      responseStub = previousResponseStub;
      if (saved.storage === undefined) delete process.env.AGMSG_SYNC_STORAGE_DIR;
      else process.env.AGMSG_SYNC_STORAGE_DIR = saved.storage;
      if (saved.trust === undefined) delete process.env.AGMSG_SYNC_TRUST_DIR;
      else process.env.AGMSG_SYNC_TRUST_DIR = saved.trust;
      if (saved.age === undefined) delete process.env.AGMSG_AGE_BIN;
      else process.env.AGMSG_AGE_BIN = saved.age;
    }
  });
});

test("health treats a 503 error page as weather, not a protocol mismatch (#814)", async () => {
  // A gateway that is down answers 502/503/504 with its own body and none of
  // our headers, so the version check fails for a reason that has nothing to do
  // with versions. `request()` already drew this line; `health()` did not — and
  // `health()` is what the engine's loop calls every cycle, so a 90-second
  // outage ended both engines on a live two-machine setup, permanently and
  // silently. The remote recovered; they did not.
  const previousResponseStub = responseStub;
  await withConnectedCredential(async (root) => {
    await writeConnectedTeam(root, { capabilities: { write_allowed_ciphers: ["none"] } });
    responseStub = async () =>
      new Response("<html>503 Service Unavailable</html>",
        { status: 503, headers: { "Content-Type": "text/html" } });
    try {
      await assert.rejects(
        configure({ team: "demo", server: "https://sync.example",
          "team-id": config.remote_team_id, "minimum-security": "plaintext-allowed" }),
        (error) => {
          // Retryable is the whole point: the loop keeps the engine alive and
          // the machine comes back on its own when the remote does.
          assert.equal(error.retryable, true, "a 503 error page must be retryable");
          assert.equal(error.status, 503);
          return true;
        });
    } finally {
      responseStub = previousResponseStub;
    }
  });
});

test("health still refuses a 200 that names a different protocol version (#814)", async () => {
  // The other half, and the reason the fix is a narrowed guard rather than
  // "retry everything": a successful response whose header says another version
  // IS a real mismatch. Making the first case retryable must not make this one
  // retryable too — one condition covering both cases is what the defect was.
  const previousResponseStub = responseStub;
  await withConnectedCredential(async (root) => {
    await writeConnectedTeam(root, { capabilities: { write_allowed_ciphers: ["none"] } });
    responseStub = async () =>
      new Response(JSON.stringify({ status: "ok", database: "ok",
        server_instance_id: config.server_instance_id,
        team_id: config.remote_team_id }),
        { status: 200, headers: { "Agmsg-Protocol-Version": "999" } });
    try {
      await assert.rejects(
        configure({ team: "demo", server: "https://sync.example",
          "team-id": config.remote_team_id, "minimum-security": "plaintext-allowed" }),
        (error) => {
          assert.notEqual(error.retryable, true,
            "a 200 with a different protocol version must NOT be retryable");
          return /protocol version mismatch/u.test(error.message);
        });
    } finally {
      responseStub = previousResponseStub;
    }
  });
});

test("health reads a 404 with no protocol header as a refused address", async () => {
  // A team bound by an agmsg 1.9 cloud address (sync host + /t/<secret>) gets exactly this from the
  // 1.10 sync host: the balancer's JSON 404, no protocol header. It is a refusal (status 404, not
  // retried), so the engine records it and status names reapprove; "protocol version mismatch"
  // named nothing the user could do.
  const previousResponseStub = responseStub;
  await withConnectedCredential(async (root) => {
    await writeConnectedTeam(root, { capabilities: { write_allowed_ciphers: ["none"] } });
    responseStub = async () =>
      new Response(JSON.stringify({ error: { code: "not_found" } }),
        { status: 404, headers: { "Content-Type": "application/json" } });
    try {
      await assert.rejects(
        configure({ team: "demo", server: "https://sync.example",
          "team-id": config.remote_team_id, "minimum-security": "plaintext-allowed" }),
        (error) => {
          assert.equal(error.status, 404, `got: ${error.message}`);
          assert.notEqual(error.retryable, true);
          assert.equal(isRefusal(error), true);
          assert.match(error.message, /does not serve this route/);
          return true;
        });
    } finally {
      responseStub = previousResponseStub;
    }
  });
});

test("a 404 with no protocol header never prints the secret of a 1.9 cloud address", async () => {
  const previousResponseStub = responseStub;
  try {
    await withConnectedCredential(async () => {
      responseStub = async () =>
        new Response(JSON.stringify({ error: { code: "not_found" } }), { status: 404 });
      await assert.rejects(request({ ...config, credential_id: credentialId,
        server_url: "https://sync.example/t/agsy_0000_secretsecret" }, "/v1/messages"),
      (error) => {
        assert.equal(error.notFoundNoProtocol, true);
        assert.doesNotMatch(error.message, /secretsecret|agsy_/);
        assert.match(error.message, /\/t\/<hidden>\/v1\/messages/);
        return true;
      });
    });
  } finally {
    responseStub = previousResponseStub;
  }
});

test("configure follows the same team on the same server to a new address, and still refuses another team", async () => {
  // A 1.9 agmsg cloud binding (sync host + /t/<secret>) approved again under 1.10 moves to the
  // sync host's own address. Same server instance, same team: the stored config follows the
  // address, as set-endpoint does. Before, disconnect + connect stopped here for good.
  const previousResponseStub = responseStub;
  await withConnectedCredential(async (root) => {
    await writeConnectedTeam(root, { capabilities: { write_allowed_ciphers: ["none"] } });
    const saved = process.env.AGMSG_SYNC_STORAGE_DIR;
    process.env.AGMSG_SYNC_STORAGE_DIR = join(root, "store-move");
    await mkdir(join(root, "store-move", "remote-sync"), { recursive: true, mode: 0o700 });
    const writePrevious = (teamId) => writeFile(join(root, "store-move", "remote-sync", "demo.json"),
      JSON.stringify({ format_version: 1, local_team: "demo", server_url: "https://sync.example/t/agsy_0000_old",
        server_instance_id: config.server_instance_id, remote_team_id: teamId, protocol_version: 1,
        cipher_profile: "none", local_security_history: [{ local_security_revision: "0",
          effective_from_seq: "1", minimum_security_mode: "plaintext-allowed" }] }), { mode: 0o600 });
    let calls = 0;
    responseStub = async () => {
      calls += 1;
      if (calls % 2 === 1) {
        return new Response(JSON.stringify({ status: "ok", database: "ok",
          server_instance_id: config.server_instance_id, team_id: config.remote_team_id }),
        { status: 200, headers: { "Agmsg-Protocol-Version": "1" } });
      }
      // Past the guard: the capabilities read is the next step. Refused here so the test
      // stops without a full server, and the refusal proves the guard let it through.
      return new Response(JSON.stringify({ protocol_version: 1, error: { code: "unauthenticated" } }),
        { status: 401, headers: { "Agmsg-Protocol-Version": "1" } });
    };
    const args = { team: "demo", server: "https://sync.example", "team-id": config.remote_team_id,
      "minimum-security": "plaintext-allowed" };
    try {
      await writePrevious(config.remote_team_id);
      await assert.rejects(configure(args), /unauthenticated/u, "the same team at a new address passes the guard");
      await writePrevious("01890000-0000-7000-8000-000000000001");
      await assert.rejects(configure(args), /configure cannot replace an existing binding/u,
        "another team is still refused");
    } finally {
      responseStub = previousResponseStub;
      if (saved === undefined) delete process.env.AGMSG_SYNC_STORAGE_DIR;
      else process.env.AGMSG_SYNC_STORAGE_DIR = saved;
    }
  });
});

test("configured native identity must belong to its epoch recipient manifest", async () => {
  const root = await mkdtemp(join(tmpdir(), "agmsg-age-identity-"));
  const identity = join(root, "identity");
  await writeFile(identity,
    "AGE-SECRET-KEY-14Z7XMNPZTPEMMM6DG2FSKEH042L7UMU79T645GAQJKU2LLJGPM2S7GWNLQ\n",
    { mode: 0o600 });
  const ageConfig = { ...config, age_v1: {
    identity_files: { "epoch-1": identity },
    epoch_snapshot: { history: [{ key_id: "epoch-1", recipients: [
      "age1mmqjrejftea4f6xh47lhpc0jn4vw0yuhz349sw2e3sfl22k5gcjsv6xcvp",
    ] }] },
  } };
  try {
    assert.throws(() => validateConfiguredAgeIdentities(ageConfig), /does not match/u);
  } finally {
    await rm(root, { recursive: true });
  }
});

// ---- adaptive sync catch-up (adaptive-sync-catchup design) ----

test("runLoop: an install update stands the engine down before any cycle, naming the update and the restart (#963)", async () => {
  const events = [];
  const restarts = [];
  let cycles = 0;
  // Resolves -- a stand-down is a deliberate return, not a thrown failure.
  await runLoop(config, {}, {
    collectInstallBaselineCall: async () => new Map([["/skill/scripts/a.sh", 111]]),
    installChangedCall: async () => "/skill/scripts/drivers/storage/sqlite-sync.sh",
    cycleCall: async () => { cycles += 1; return {}; },
    sleepCall: async () => {},
    eventCall: async (name, fields) => { events.push({ name, ...fields }); },
    restartCall: (team, root) => { restarts.push([team, root]); },
    scriptsRoot: "/skill/scripts",
  });
  // The stood-down engine asks for its own restart, from the updated scripts.
  assert.deepEqual(restarts, [["demo", "/skill/scripts"]]);
  // Detected at the loop boundary: no driver was ever spawned.
  assert.equal(cycles, 0);
  assert.equal(events.length, 1);
  assert.equal(events[0].name, "stand-down");
  assert.equal(events[0].reason, "install-updated");
  assert.equal(events[0].changed_path, "/skill/scripts/drivers/storage/sqlite-sync.sh");
  // The message names the update, not a parse error, and the restart names the team.
  assert.match(events[0].message, /installation was updated/u);
  assert.equal(events[0].restart, "remote.sh sync start demo");
});

test("runLoop: a failure to OBSERVE the install is not evidence -- the engine keeps running (#963)", async () => {
  let cycles = 0;
  await assert.rejects(() => runLoop(config, {}, {
    collectInstallBaselineCall: async () => new Map(),
    installChangedCall: async () => { throw new Error("EACCES: scripts unreadable"); },
    cycleCall: async () => {
      cycles += 1;
      if (cycles >= 2) { const stop = new Error("stop"); stop.retryable = false; throw stop; }
      return {};
    },
    sleepCall: async () => {},
    isRetryableCall: () => false,
    eventCall: async () => {},
  }), /stop/);
  // The check threw on every iteration and the loop cycled anyway.
  assert.equal(cycles, 2);
});

test("runLoop: an incomplete baseline disarms the detector entirely -- the check never runs (#963)", async () => {
  let cycles = 0;
  let checks = 0;
  await assert.rejects(() => runLoop(config, {}, {
    collectInstallBaselineCall: async () => null, // one unreadable entry at start
    installChangedCall: async () => { checks += 1; return "/would-be-proof"; },
    cycleCall: async () => {
      cycles += 1;
      const stop = new Error("stop"); stop.retryable = false; throw stop;
    },
    sleepCall: async () => {},
    isRetryableCall: () => false,
    eventCall: async () => {},
  }), /stop/);
  // Partially armed detectors recreate the false positive; disarmed means today's behavior.
  assert.equal(checks, 0);
  assert.equal(cycles, 1);
});

async function installTree() {
  const root = await mkdtemp(join(tmpdir(), "agmsg-1863-"));
  await mkdir(join(root, "scripts", "internal"), { recursive: true });
  await mkdir(join(root, "run"), { recursive: true });
  await writeFile(join(root, "VERSION"), "1.0.0\n");
  await writeFile(join(root, "run", "install-manifest.json"), '{"gen":1}\n');
  await writeFile(join(root, "scripts", "internal", "driver.sh"), "echo stable\n");
  return { root, scripts: join(root, "scripts") };
}

test("install baseline: a file added, edited or removed under scripts/ is not an update (#1863)", async () => {
  const { root, scripts } = await installTree();
  try {
    const baseline = await collectInstallBaseline(scripts);
    assert.equal(await installChangedAgainst(scripts, baseline), null);
    await writeFile(join(scripts, "internal", "stray-data-file"), "x\n");
    await writeFile(join(scripts, "internal", "driver.sh"), "echo edited\n");
    assert.equal(await installChangedAgainst(scripts, baseline), null);
    await unlink(join(scripts, "internal", "driver.sh"));
    assert.equal(await installChangedAgainst(scripts, baseline), null);
  } finally {
    await rm(root, { recursive: true });
  }
});

test("install baseline: the completion record moving, or VERSION changing, is an update (#1863)", async () => {
  const { root, scripts } = await installTree();
  try {
    const baseline = await collectInstallBaseline(scripts);
    const record = join(root, "run", "install-manifest.json");
    // install.sh moves the record aside first.
    await rename(record, `${record}.prev`);
    assert.equal(await installChangedAgainst(scripts, baseline), record);
    // ...and writes a new one when done.
    await writeFile(record, '{"gen":2}\n');
    assert.equal(await installChangedAgainst(scripts, baseline), record);
    const second = await collectInstallBaseline(scripts);
    assert.equal(await installChangedAgainst(scripts, second), null);
    await writeFile(join(root, "VERSION"), "1.0.1\n");
    assert.equal(await installChangedAgainst(scripts, second), join(root, "VERSION"));
  } finally {
    await rm(root, { recursive: true });
  }
});

test("install baseline: unobservable inputs disarm the detector or prove nothing (#1863)", async () => {
  const { root, scripts } = await installTree();
  try {
    const failingRead = async () => { throw Object.assign(new Error("EACCES"), { code: "EACCES" }); };
    assert.equal(await collectInstallBaseline(scripts, { readFileCall: failingRead }), null);
    assert.equal(await collectInstallBaseline(join(root, "no-such-dir", "scripts")), null);
    const baseline = await collectInstallBaseline(scripts);
    assert.equal(await installChangedAgainst(scripts, baseline, { readFileCall: failingRead }), null);
    // An install older than the record: absent at start is a valid baseline,
    // and the record appearing later is the install finishing.
    await rm(join(root, "run", "install-manifest.json"));
    const old = await collectInstallBaseline(scripts);
    assert.deepEqual(old, { version: "1.0.0\n", record: null });
    assert.equal(await installChangedAgainst(scripts, old), null);
    await writeFile(join(root, "run", "install-manifest.json"), '{"gen":1}\n');
    assert.equal(await installChangedAgainst(scripts, old), join(root, "run", "install-manifest.json"));
  } finally {
    await rm(root, { recursive: true });
  }
});

test("runLoop: push saturation drives catch-up (no wait), a drained cycle returns to the steady interval", async () => {
  const sleeps = [];
  const limitsSeen = [];
  const saturationScript = [true, true, false]; // two catch-up cycles, then drained
  let i = 0;
  await assert.rejects(() => runLoop(config, {}, {
    collectInstallBaselineCall: async () => null, // not under test; skip the real scripts walk
    cycleCall: async (_config, limits) => {
      limitsSeen.push(limits);
      if (i >= saturationScript.length) { const stop = new Error("stop"); stop.retryable = false; throw stop; }
      return { pushSaturated: saturationScript[i++] };
    },
    sleepCall: async (ms) => { sleeps.push(ms); },
    isRetryableCall: (error) => error.retryable === true,
    eventCall: async () => {},
  }), /stop/);
  // Only the drained (non-saturated) cycle waits, and it waits the 5s steady interval.
  assert.deepEqual(sleeps, [5000]);
  // First cycle starts steady (100); saturation lifts push to 1000; a drained cycle drops back to 100.
  assert.equal(limitsSeen[0].pushLimit, 100);
  assert.equal(limitsSeen[1].pushLimit, 1000);
  assert.equal(limitsSeen[2].pushLimit, 1000);
  assert.equal(limitsSeen[3].pushLimit, 100);
  // Pull is always large regardless of cadence.
  assert.ok(limitsSeen.every((limits) => limits.pullLimit === 1000));
});

test("runLoop: a retryable failure always backs off exponentially, even after entering catch-up (no hot loop)", async () => {
  const sleeps = [];
  let i = 0;
  await assert.rejects(() => runLoop(config, {}, {
    collectInstallBaselineCall: async () => null, // not under test; skip the real scripts walk
    cycleCall: async () => {
      i += 1;
      if (i === 1) return { pushSaturated: true }; // enter catch-up (would otherwise skip the wait)
      if (i <= 3) { const net = new Error("net"); net.retryable = true; throw net; } // two retryable failures
      const stop = new Error("stop"); stop.retryable = false; throw stop;
    },
    sleepCall: async (ms) => { sleeps.push(ms); },
    isRetryableCall: (error) => error.retryable === true,
    eventCall: async () => {},
  }), /stop/);
  // Cycle 1 saturated -> no wait; then two failures back off 1s, 2s despite catch-up being engaged.
  assert.deepEqual(sleeps, [1000, 2000]);
});

test("runLoop: an explicit --limit caps both push and pull page sizes, even in catch-up", async () => {
  const limitsSeen = [];
  await assert.rejects(() => runLoop(config, { limit: 50 }, {
    collectInstallBaselineCall: async () => null, // not under test; skip the real scripts walk
    cycleCall: async (_config, limits) => {
      limitsSeen.push(limits);
      if (limitsSeen.length === 1) return { pushSaturated: true }; // would jump to 1000 without a ceiling
      const stop = new Error("stop"); stop.retryable = false; throw stop;
    },
    sleepCall: async () => {},
    isRetryableCall: (error) => error.retryable === true,
    eventCall: async () => {},
  }), /stop/);
  for (const limits of limitsSeen) {
    assert.equal(limits.pushLimit, 50);
    assert.equal(limits.pullLimit, 50);
  }
});


// #1836: an idle engine's cycle used to call the storage/roster drivers'
// `prepare` on every tick regardless of whether anything local had changed,
// spawning on the order of 90 processes for nothing. The skip compares one
// fingerprint taken before each `prepare`: the storage driver's own
// fingerprint of what `prepare` reads, plus a stat of the roster paths the
// roster driver reported (`config_path`/`journal_path`), never re-derived
// here. `cycle()` owns the skip decision; these runLoop-level
// tests confirm the plumbing (whatever `checkpoint` a cycle returns is
// exactly what the next cycle receives as `idleCheckpoint`), and the direct
// `cycle()` tests below cover the decision itself.
const idleCapabilities = {
  protocol_version: 1, server_instance_id: config.server_instance_id,
  team_id: config.remote_team_id, team_name: "demo", min_available_seq: "0",
  current_seq: "1000", next_sequence_boundary: "1001", accepted_envelope_versions: [1],
  write_allowed_ciphers: ["none"], policy_revision: "0", effective_from_seq: "1",
  max_blob_bytes: "1048576", policy_history: [{ policy_revision: "0",
    effective_from_seq: "1", accepted_envelope_versions: [1],
    write_allowed_ciphers: ["none"] }],
};
const idleCycleBaseDeps = (overrides = {}) => ({
  healthCall: async () => ({ server_instance_id: config.server_instance_id, team_id: config.remote_team_id }),
  requestCall: async (_config, path, init) => {
    if (path === "/v1/capabilities") return overrides.capabilities ?? idleCapabilities;
    if (path.startsWith("/v1/messages?after=")) {
      const after = decodeURIComponent(path.slice(path.indexOf("after=") + "after=".length, path.indexOf("&")));
      return { messages: [], next_after: after, has_more: false };
    }
    if (path === "/v1/messages" && init?.method === "POST") {
      const sent = JSON.parse(init.body).messages;
      return { acks: sent.map((message, index) => ({ id: message.id, server_seq: String(index + 1), disposition: "stored" })) };
    }
    throw new Error(`unexpected request ${path}`);
  },
  evaluateCall: async () => ({ status: "imported", policy_revision: "0", local_security_revision: "0" }),
  logApplyCall: async () => {},
  eventCall: async () => {},
  readStateCycleCall: async () => {},
  localStoreFingerprintCall: overrides.localStoreFingerprintCall ?? (async (paths) => paths.join("|")),
  clockCall: overrides.clockCall ?? (() => 1000),
  ...overrides.extra,
});
// A driver double that reports db_path/config_path/journal_path, like the
// real storage/roster drivers now do.
const idleDrivers = (overrides = {}) => ({
  driverCall: async (operation) => {
    if (operation === "prepare") {
      return [{ type: "sync_state", driver_generation: "g", transport_cursor: overrides.cursor ?? "9",
        db_path: overrides.dbPath === undefined ? "/db/messages.db" : overrides.dbPath },
      ...(overrides.candidates ?? [])];
    }
    return [{ type: "sync_apply_result", transport_cursor: overrides.cursor ?? "9", corrupt_count: 0 }];
  },
  rosterDriverCall: async (operation) => {
    if (operation === "prepare") {
      return [{ type: "roster_sync_state", transport_cursor: "0",
        config_path: overrides.configPath === undefined ? "/conn/teams/t/config.json" : overrides.configPath,
        journal_path: overrides.journalPath === undefined ? "/conn/teams/t/roster.jsonl" : overrides.journalPath }];
    }
    return [];
  },
});

const rosterPaths = ["/conn/teams/t/config.json", "/conn/teams/t/roster.jsonl"];

test("cycle: a read mark exhausted on every retry does not fail the round; the push already sealed is still reported", async () => {
  const events = [];
  const readStateError = Object.assign(new TypeError("fetch failed", { cause: Object.assign(new Error("read ECONNRESET"), { code: "ECONNRESET" }) }),
    { stage: "request sent", tries: 3 });
  const result = await cycle(config, { pushLimit: 100, pullLimit: 1000, idleCheckpoint: null, watchPaths: rosterPaths },
    idleCycleBaseDeps({
      extra: { ...idleDrivers(), eventCall: async (name, fields) => { events.push({ name, fields }); },
        readStateCycleCall: async () => { throw readStateError; } },
    }));
  assert.equal(result.hadActivity, false, "no push, no pull -- the exhausted read mark is the only thing that failed");
  const incomplete = events.find((e) => e.name === "read-state.incomplete");
  assert.ok(incomplete, "the failure is reported, not silently dropped");
  assert.match(incomplete.fields.reason, /request sent, 3 tries/u);
});

test("cycle: a read mark exhausted on every connection cut IS resent by the next round, with a real (not stubbed) read-state step, and the server has it once that goes through", async () => {
  // readStateCycleCall is NOT overridden here -- the real readStateCycle runs, re-deriving what
  // to send from local state each time, so this proves the property that actually matters: the
  // SAME member/frontier is sent again by the next cycle, not something cycle() itself has to
  // remember.
  const member = { member_id: "018f3f7e-0000-7000-8000-000000000010", name: "masa-claude" };
  const caps = { protocol_version: 1, server_instance_id: config.server_instance_id,
    team_id: config.remote_team_id, team_name: "demo", min_available_seq: "0", current_seq: "0",
    next_sequence_boundary: "1", accepted_envelope_versions: [1], write_allowed_ciphers: ["none"],
    policy_revision: "0", effective_from_seq: "1", max_blob_bytes: "1048576",
    policy_history: [{ policy_revision: "0", effective_from_seq: "1",
      accepted_envelope_versions: [1], write_allowed_ciphers: ["none"] }] };
  const readSyncBodies = [];
  let readSyncAttempt = 0;
  const makeDeps = () => ({
    healthCall: async () => ({ server_instance_id: config.server_instance_id, team_id: config.remote_team_id }),
    driverCall: async (operation) => {
      if (operation === "capabilities") return [{ type: "sync_driver_capabilities",
        capabilities: ["stage1-sync", "stage2-read-state"] }];
      if (operation === "prepare") return [{ type: "sync_state", driver_generation: "g",
        transport_cursor: "0", db_path: "/db/messages.db" }];
      if (operation === "apply") return [{ type: "sync_apply_result", transport_cursor: "0", corrupt_count: 0 }];
      if (operation === "reconcile") return [];
      if (operation === "read-prepare") return [{ type: "sync_read_frontier",
        member_id: member.member_id, server_seq: "0" }];
      if (operation === "read-apply") return [{ type: "sync_read_apply_result",
        min_available_seq: "0", member_count: 1 }];
      throw new Error(`unexpected driver operation ${operation}`);
    },
    rosterDriverCall: async (operation) => operation === "prepare"
      ? [{ type: "roster_sync_state", transport_cursor: "0" }] : [],
    requestCall: async (_cfg, path, init) => {
      if (path === "/v1/capabilities") return caps;
      if (path === "/v1/members") return { protocol_version: 1,
        server_instance_id: config.server_instance_id, team_id: config.remote_team_id,
        min_available_seq: "0", members_revision: "0",
        members: [{ ...member, registrations: [] }] };
      if (path.startsWith("/v1/messages?after=")) return { messages: [], next_after: "0", has_more: false };
      if (path === "/v1/read-state/sync" && init?.method === "POST") {
        readSyncAttempt += 1;
        readSyncBodies.push(JSON.parse(init.body));
        if (readSyncAttempt === 1) {
          throw Object.assign(new TypeError("fetch failed",
            { cause: Object.assign(new Error("read ECONNRESET"), { code: "ECONNRESET" }) }),
            { stage: "request sent", tries: 3 });
        }
        return { protocol_version: 1, server_instance_id: config.server_instance_id,
          team_id: config.remote_team_id, min_available_seq: "0", current_seq: "0",
          items: [{ kind: "frontier", member_id: member.member_id, server_seq: "0" }],
          next_page_after: null, has_more: false };
      }
      throw new Error(`unexpected request ${path}`);
    },
    evaluateCall: async () => ({ status: "imported", policy_revision: "0", local_security_revision: "0" }),
    logApplyCall: async () => {}, eventCall: async () => {},
    localStoreFingerprintCall: async (paths) => paths.join("|"),
    clockCall: () => 1000,
    localAgentsCall: async () => [],
    rosterNoticeMemo: new Map(),
  });
  const first = await cycle(config, { pushLimit: 100, pullLimit: 1000, idleCheckpoint: null, watchPaths: rosterPaths }, makeDeps());
  assert.equal(readSyncAttempt, 1, "the first round's read mark was attempted once, and cut");
  await cycle(config, { pushLimit: 100, pullLimit: 1000, idleCheckpoint: first.checkpoint, watchPaths: first.watchPaths }, makeDeps());
  assert.equal(readSyncAttempt, 2, "the next round tries the read-state step again on its own, and this time it lands");
  assert.deepEqual(readSyncBodies[0].updates, readSyncBodies[1].updates,
    "the second round sends the exact same member/frontier update the first round never got an answer for");
});

test("cycle: a server refusal (403) at the read-state step still fails the round, exactly as before", async () => {
  await assert.rejects(cycle(config, { pushLimit: 100, pullLimit: 1000, idleCheckpoint: null, watchPaths: rosterPaths },
    idleCycleBaseDeps({
      extra: { ...idleDrivers(), readStateCycleCall: async () => {
        throw Object.assign(new Error("HTTP 403 forbidden"), { status: 403 });
      } },
    })), /HTTP 403 forbidden/u);
});

test("cycle: a binding-mismatch/validation failure at the read-state step still fails the round, exactly as before", async () => {
  await assert.rejects(cycle(config, { pushLimit: 100, pullLimit: 1000, idleCheckpoint: null, watchPaths: rosterPaths },
    idleCycleBaseDeps({
      extra: { ...idleDrivers(), readStateCycleCall: async () => {
        throw new Error("read-state page's server_instance_id does not match this binding");
      } },
    })), /does not match this binding/u);
});

// The bound is read in two places that must not be mixed up. Before the end of the mail was read, an
// expired bound is still the round's timeout. After it (everything pulled is stored), only this machine's
// read mark is owed: it goes with the next round and the round is a success. (The earlier rule, "an
// expired bound always rethrows from the read-state round", was narrowed on purpose.)
const resetExpiredBound = () => { startRoundTripDeadline(null); stopRoundTripDeadline(); };

test("cycle: a bound that runs out before the end of the mail was read still rethrows (the round's timeout)", async () => {
  startRoundTripDeadline(1);
  try {
    expireRoundTrip("test bound");
    const base = idleCycleBaseDeps();
    await assert.rejects(cycle(config, { pushLimit: 100, pullLimit: 1000, idleCheckpoint: null, watchPaths: rosterPaths },
      idleCycleBaseDeps({
        extra: { ...idleDrivers(), requestCall: async (cfg, path, init) => {
          if (path.startsWith("/v1/messages?after=")) throw Object.assign(new Error("fetch failed"), { stage: "request sent", tries: 1 });
          return base.requestCall(cfg, path, init);
        } },
      })), /fetch failed/u);
  } finally {
    // stopRoundTripDeadline clears the controller but not `expired` (by design, for a round that
    // is still open to be read after it ends); starting and immediately stopping a fresh one
    // resets it, so this test does not leave a stuck-expired round for the tests that run after it.
    resetExpiredBound();
  }
});

test("cycle: an expired bound does not hide a decision: an HTTP answer, a binding or a validation error still fail the round", async () => {
  const failures = [
    Object.assign(new Error("HTTP 503 unavailable"), { status: 503, tries: 1 }),
    Object.assign(new Error("HTTP 403 forbidden"), { status: 403, tries: 1 }),
    new Error("read-state page's server_instance_id does not match this binding"),
    new Error("the storage driver said no"),
    // the real binding-mismatch shape of a request (no status, a reply status and the try count), and a
    // success answer whose binding check failed
    Object.assign(new Error("server binding mismatch"), { code: "binding-mismatch", replyStatus: 403, replyCode: "forbidden", tries: 1 }),
    Object.assign(new Error("response binding does not match this team"), { code: "binding-mismatch", tries: 1 }),
    // a proxy that answered, and a certificate the machine refused: no HTTP status, but a decision
    Object.assign(new TypeError("fetch failed: the proxy refused to open a tunnel (proxy answered 407)"),
      { code: "ERR_PROXY_TUNNEL", proxyStatus: 407, tries: 1, stage: "request sent" }),
    Object.assign(new TypeError("fetch failed"), { cause: Object.assign(new Error("unable to verify the first certificate"), { code: "UNABLE_TO_VERIFY_LEAF_SIGNATURE" }), tries: 1 }),
  ];
  for (const failure of failures) {
    startRoundTripDeadline(1);
    try {
      expireRoundTrip("test bound");
      await assert.rejects(cycle(config, { pushLimit: 100, pullLimit: 1000, idleCheckpoint: null, watchPaths: rosterPaths },
        idleCycleBaseDeps({ extra: { ...idleDrivers(), readStateCycleCall: async () => { throw failure; } } })),
      (error) => error === failure, failure.message);
    } finally {
      resetExpiredBound();
    }
  }
});

test("cycle: a connection cut in the read-state round that is not the bound's own is not reported as owed to the bound", async () => {
  const events = [];
  const result = await cycle(config, { pushLimit: 100, pullLimit: 1000, idleCheckpoint: null, watchPaths: rosterPaths },
    idleCycleBaseDeps({
      extra: { ...idleDrivers(), eventCall: async (name, data) => { events.push([name, data]); },
        readStateCycleCall: async () => { throw Object.assign(new TypeError("fetch failed"), { cause: { code: "ECONNRESET" } }); } },
    }));
  assert.ok(result);
  assert.equal(result.readStateOwed, undefined, "no bound ran out, so the caller must not say it did");
  assert.equal(events.filter(([name]) => name === "read-state.incomplete").length, 1);
});

test("cycle: a bound that runs out in the read-state round after the end of the mail is a success; the read mark is owed to the next round", async () => {
  const events = [];
  let readStateRounds = 0;
  startRoundTripDeadline(1);
  try {
    expireRoundTrip("test bound");
    const result = await cycle(config, { pushLimit: 100, pullLimit: 1000, idleCheckpoint: null, watchPaths: rosterPaths },
      idleCycleBaseDeps({
        extra: { ...idleDrivers(), eventCall: async (name, data) => { events.push([name, data]); },
          readStateCycleCall: async () => {
            readStateRounds += 1;
            throw Object.assign(new Error("test bound"), { stage: "request sent", tries: 1 });
          } },
      }));
    assert.ok(result, "the round ended with its result, not an error");
    assert.equal(result.readStateOwed, true, "the result says the read mark is owed to the next round");
    assert.equal(readStateRounds, 1);
    assert.deepEqual(events.filter(([name]) => name === "read-state.incomplete").map(([, data]) => data.reason), ["round-trip-bound"]);
  } finally {
    resetExpiredBound();
  }
  // The next round (a bound that does not run out) asks for the read mark again.
  await cycle(config, { pushLimit: 100, pullLimit: 1000, idleCheckpoint: null, watchPaths: rosterPaths },
    idleCycleBaseDeps({ extra: { ...idleDrivers(), readStateCycleCall: async () => { readStateRounds += 1; } } }));
  assert.equal(readStateRounds, 2, "the read-state round runs again on the next round");
});

// A driver call refused at the round trip's own deadline starts nothing and holds nothing. The
// timer has not fired yet when the clock check runs (the event loop was busy), so the round trip
// is not marked expired: the refusal itself carries the mark.
const refusalAtOwnDeadline = async (callerDeadline) => {
  startRoundTripDeadline(0.03);
  const until = Date.now() + 60;
  while (Date.now() < until) { /* hold the event loop so the round trip's timer cannot run */ }
  const previous = process.env.AGMSG_SYNC_DRIVER;
  process.env.AGMSG_SYNC_DRIVER = "/nonexistent/never-started";
  try {
    return await driver("read-apply", { ...config }, [], [], {
      eventCall: async () => {}, ...(callerDeadline === undefined ? {} : { deadlineAt: callerDeadline }),
    }).then(() => null, (error) => error);
  } finally {
    if (previous === undefined) delete process.env.AGMSG_SYNC_DRIVER; else process.env.AGMSG_SYNC_DRIVER = previous;
    resetExpiredBound();
  }
};

test("driver: a call refused at the round trip's own deadline is storage-busy and carries the bound's mark", async () => {
  const error = await refusalAtOwnDeadline();
  assert.equal(error?.code, "storage-busy");
  assert.match(error.message, /did not come free before this command's deadline; nothing was started/u);
  assert.equal(error.roundTripBoundRefusal, true);
});

test("driver: the same refusal at a deadline a caller passed in carries no mark", async () => {
  const error = await refusalAtOwnDeadline(Date.now() - 1);
  assert.equal(error?.code, "storage-busy");
  assert.equal(error.roundTripBoundRefusal, undefined);
});

test("driver: a store that answered busy once and then ran past the round trip's deadline in the retry sleep is not marked", async (t) => {
  const root = await mkdtemp(join(tmpdir(), "agmsg-bound-busy-"));
  const previous = process.env.AGMSG_SYNC_DRIVER;
  t.after(async () => {
    if (previous === undefined) delete process.env.AGMSG_SYNC_DRIVER; else process.env.AGMSG_SYNC_DRIVER = previous;
    resetExpiredBound();
    if (!root.startsWith(tmpdir())) throw new Error("unsafe test root");
    await rm(root, { recursive: true, force: true });
  });
  // exits busy (11) on the first call only
  const script = join(root, "busy-once.sh");
  await writeFile(script, [
    "#!/usr/bin/env bash", "cat > /dev/null", `flag="${root}/ran"`,
    'if [ ! -e "$flag" ]; then : > "$flag"; echo "store is busy" >&2; exit ' + STORAGE_BUSY_EXIT + "; fi",
    "exit 0", ""].join("\n"));
  await chmod(script, 0o755);
  process.env.AGMSG_SYNC_DRIVER = script;
  startRoundTripDeadline(1.5);
  const error = await driver("read-apply", { ...config }, [], [], {
    eventCall: async () => {},
    // the sleep before the retry takes the clock past the round trip's own deadline, with its timer still unfired
    sleepCall: async () => { const until = Date.now() + 1600; while (Date.now() < until) { /* hold the loop */ } },
  }).then(() => null, (e) => e);
  assert.equal(error?.code, "storage-busy");
  assert.match(error.message, /did not come free before this command's deadline; nothing was started/u);
  assert.equal(error.roundTripBoundRefusal, undefined, "the driver did start and answered busy: that is a held store, not the bound");
});

test("cycle: a marked refusal in the pull step (applying a pulled message) still fails the round", async () => {
  const refusal = Object.assign(new Error("storage sync apply for team 't': the store did not come free before this command's deadline; nothing was started"),
    { code: "storage-busy", retryable: true, roundTripBoundRefusal: true });
  const deps = idleCycleBaseDeps({
    extra: { ...idleDrivers(), driverCall: async (operation, ...rest) => {
      if (operation === "apply") throw refusal;
      return idleDrivers().driverCall(operation, ...rest);
    } },
  });
  const baseRequest = deps.requestCall;
  deps.requestCall = async (cfg, path, init) => {
    if (path.startsWith("/v1/messages?after=")) {
      return { messages: [{ id: "550e8400-e29b-41d4-a716-446655440001", server_seq: "10", envelope: { v: 1, cipher: "none", key_id: null, blob: "" } }], next_after: "10", has_more: false };
    }
    return baseRequest(cfg, path, init);
  };
  deps.evaluateCall = async () => ({ status: "importable", policy_revision: "0", local_security_revision: "0", projection: { body: "x", created_at: "2026-12-24T00:00:00Z", from_agent: "a", to_agent: "b" } });
  startRoundTripDeadline(5);
  try {
    await assert.rejects(cycle(config, { pushLimit: 100, pullLimit: 1000, idleCheckpoint: null, watchPaths: rosterPaths }, deps),
      (error) => error === refusal);
  } finally {
    resetExpiredBound();
  }
});

test("cycle: the read answer's pages are cut by the bound after page 1 -- the round ends well, the rest is owed to the next round", async () => {
  const events = [];
  let pagesApplied = 0;
  const pages = 3;
  const refusal = Object.assign(new Error("storage sync read-apply for team 't': the store did not come free before this command's deadline; nothing was started"),
    { code: "storage-busy", retryable: true, roundTripBoundRefusal: true });
  startRoundTripDeadline(5);
  try {
    const result = await cycle(config, { pushLimit: 100, pullLimit: 1000, idleCheckpoint: null, watchPaths: rosterPaths },
      idleCycleBaseDeps({
        extra: { ...idleDrivers(), eventCall: async (name, data) => { events.push([name, data]); },
          readStateCycleCall: async () => { pagesApplied += 1; throw refusal; } },
      }));
    assert.ok(result, "the round ended with its result, not an error");
    assert.equal(result.readStateOwed, true);
    assert.deepEqual(events.filter(([name]) => name === "read-state.incomplete").map(([, data]) => data.reason), ["round-trip-bound"]);
    assert.equal(events.filter(([name]) => name === "fatal").length, 0);
  } finally {
    resetExpiredBound();
  }
  // The next round, with time left, applies what is left.
  await cycle(config, { pushLimit: 100, pullLimit: 1000, idleCheckpoint: null, watchPaths: rosterPaths },
    idleCycleBaseDeps({ extra: { ...idleDrivers(), readStateCycleCall: async () => { pagesApplied += pages; } } }));
  assert.equal(pagesApplied, 1 + pages);
});

test("cycle: a storage-busy refusal without the bound's mark (a store really held, or a caller's own deadline) still fails the round", async () => {
  const held = Object.assign(new Error("storage sync read-apply for team 't': store is busy -- the store did not come free before this command's deadline"),
    { code: "storage-busy", retryable: true });
  startRoundTripDeadline(5);
  try {
    await assert.rejects(cycle(config, { pushLimit: 100, pullLimit: 1000, idleCheckpoint: null, watchPaths: rosterPaths },
      idleCycleBaseDeps({ extra: { ...idleDrivers(), readStateCycleCall: async () => { throw held; } } })),
    (error) => error === held);
  } finally {
    resetExpiredBound();
  }
});

test("cycle: a marked refusal outside the read-state step (prepare) still fails the round", async () => {
  const refusal = Object.assign(new Error("storage sync prepare for team 't': the store did not come free before this command's deadline; nothing was started"),
    { code: "storage-busy", retryable: true, roundTripBoundRefusal: true });
  startRoundTripDeadline(5);
  try {
    await assert.rejects(cycle(config, { pushLimit: 100, pullLimit: 1000, idleCheckpoint: null, watchPaths: rosterPaths },
      idleCycleBaseDeps({ extra: { ...idleDrivers(), driverCall: async () => { throw refusal; } } })),
    (error) => error === refusal);
  } finally {
    resetExpiredBound();
  }
});

test("cycle: the first prepare cannot arm (no paths to fingerprint before it yet) and hands its reported paths on", async () => {
  const result = await cycle(config, { pushLimit: 100, pullLimit: 1000, idleCheckpoint: null, watchPaths: null },
    idleCycleBaseDeps({ extra: idleDrivers() }));
  assert.equal(result.checkpoint, null);
  assert.deepEqual(result.watchPaths, rosterPaths);
});

test("cycle: an empty, eligible prepare arms with the fingerprint taken BEFORE it ran", async () => {
  const calls = [];
  const result = await cycle(config, { pushLimit: 100, pullLimit: 1000, idleCheckpoint: null, watchPaths: rosterPaths },
    idleCycleBaseDeps({
      localStoreFingerprintCall: async (paths) => { calls.push("fingerprint"); return `fp:${paths.join("|")}`; },
      extra: { ...idleDrivers(), driverCall: async (operation, ...rest) => {
        if (operation === "prepare") calls.push("prepare");
        return idleDrivers().driverCall(operation, ...rest);
      } },
    }));
  assert.deepEqual(calls, ["fingerprint", "prepare"]);
  assert.deepEqual(result.checkpoint, { paths: rosterPaths, fingerprint: `fp:${rosterPaths.join("|")}`,
    eligible: true, cursor: "9", armedAt: 1000 });
});

test("cycle: a write landing during or after an arming prepare moves the next fingerprint, so the next cycle prepares (#1836)", async () => {
  // The fingerprint that armed was taken before `prepare` ran; any write after
  // that point -- inside `prepare` or later -- is a different fingerprint now.
  let fingerprint = "before";
  const armed = await cycle(config, { pushLimit: 100, pullLimit: 1000, idleCheckpoint: null, watchPaths: rosterPaths },
    idleCycleBaseDeps({ localStoreFingerprintCall: async () => fingerprint,
      extra: { ...idleDrivers(), driverCall: async (operation, ...rest) => {
        if (operation === "prepare") fingerprint = "written-during-prepare";
        return idleDrivers().driverCall(operation, ...rest);
      } } }));
  assert.equal(armed.checkpoint.fingerprint, "before");
  let prepared = 0;
  const next = await cycle(config, { pushLimit: 100, pullLimit: 1000, idleCheckpoint: armed.checkpoint, watchPaths: armed.watchPaths },
    idleCycleBaseDeps({ localStoreFingerprintCall: async () => fingerprint,
      extra: { ...idleDrivers(), driverCall: async (operation, ...rest) => {
        if (operation === "prepare") prepared += 1;
        return idleDrivers().driverCall(operation, ...rest);
      } } }));
  assert.equal(prepared, 1);
  assert.equal(next.checkpoint.fingerprint, "written-during-prepare");
});

test("cycle: an idle pull (an empty page that does not move the cursor) starts no storage driver apply, and still says pull.applied", async () => {
  const calls = [];
  const events = [];
  const deps = idleCycleBaseDeps({
    extra: {
      ...idleDrivers(),
      driverCall: async (operation, ...rest) => { calls.push(operation); return idleDrivers().driverCall(operation, ...rest); },
      eventCall: async (name, fields) => { events.push([name, fields]); },
    },
  });
  await cycle(config, { pushLimit: 100, pullLimit: 1000, idleCheckpoint: null, watchPaths: rosterPaths }, deps);
  assert.ok(!calls.includes("apply"), `an idle pull started a driver apply: ${calls.join(",")}`);
  const applied = events.find(([name]) => name === "pull.applied");
  assert.ok(applied, "pull.applied is still written");
  assert.equal(applied[1].skipped, "nothing pulled");
});

test("cycle: a pull that brings a message still applies it through the driver", async () => {
  const calls = [];
  const deps = idleCycleBaseDeps({
    extra: {
      ...idleDrivers(),
      driverCall: async (operation, ...rest) => { calls.push(operation); return idleDrivers().driverCall(operation, ...rest); },
    },
  });
  const baseRequest = deps.requestCall;
  deps.requestCall = async (cfg, path, init) => {
    if (path.startsWith("/v1/messages?after=")) {
      return { messages: [{ id: "550e8400-e29b-41d4-a716-446655440001", server_seq: "10", envelope: { v: 1, cipher: "none", key_id: null, blob: "" } }], next_after: "10", has_more: false };
    }
    return baseRequest(cfg, path, init);
  };
  deps.evaluateCall = async () => ({ status: "importable", policy_revision: "0", local_security_revision: "0", projection: { body: "x", created_at: "2026-12-24T00:00:00Z", from_agent: "a", to_agent: "b" } });
  await cycle(config, { pushLimit: 100, pullLimit: 1000, idleCheckpoint: { paths: rosterPaths, fingerprint: rosterPaths.join("|"), eligible: true, cursor: "9", armedAt: 1000 }, watchPaths: rosterPaths }, deps);
  assert.ok(calls.includes("apply"));
});

test("driverCapabilitiesOnce: the driver is asked once per team, not on every cycle", async () => {
  let asked = 0;
  const call = async () => { asked += 1; return [{ type: "sync_capabilities", stage2: true }]; };
  const a = await driverCapabilitiesOnce({ local_team: "memo-team-a" }, call);
  const b = await driverCapabilitiesOnce({ local_team: "memo-team-a" }, call);
  assert.deepEqual(a, b);
  assert.equal(asked, 1);
  await driverCapabilitiesOnce({ local_team: "memo-team-b" }, call);
  assert.equal(asked, 2);
});

test("cycle: a wait engine (readStateIdle) skips the read-state round on an idle cycle, and runs it on the first, on a pulled message and on the safety net", async () => {
  const fp = "fp";
  const runs = [];
  const mk = (extra = {}) => idleCycleBaseDeps({
    localStoreFingerprintCall: async () => fp,
    extra: { ...idleDrivers(), readStateCycleCall: async () => { runs.push("read-state"); }, ...extra },
  });
  // First cycle: nothing is armed yet, so it prepares and runs the round.
  const armed = await cycle(config, { pushLimit: 100, pullLimit: 1000, idleCheckpoint: null, watchPaths: rosterPaths }, { ...mk(), readStateIdle: true });
  assert.deepEqual(runs, ["read-state"]);
  // Idle cycle: push prepare skipped, nothing pulled: no round.
  runs.length = 0;
  await cycle(config, { pushLimit: 100, pullLimit: 1000, idleCheckpoint: armed.checkpoint, watchPaths: armed.watchPaths }, { ...mk(), readStateIdle: true });
  assert.deepEqual(runs, []);
  // The same cycle on an ordinary engine still runs it.
  await cycle(config, { pushLimit: 100, pullLimit: 1000, idleCheckpoint: armed.checkpoint, watchPaths: armed.watchPaths }, mk());
  assert.deepEqual(runs, ["read-state"]);
  // The safety net (checkpoint older than IDLE_SAFETY_NET_MS) runs a real prepare, and the round with it.
  runs.length = 0;
  await cycle(config, { pushLimit: 100, pullLimit: 1000, idleCheckpoint: { ...armed.checkpoint, armedAt: 0 }, watchPaths: armed.watchPaths }, { ...mk({}), clockCall: () => 1000 + 61_000, readStateIdle: true });
  assert.deepEqual(runs, ["read-state"]);
  // A cycle that pulls a message runs it.
  runs.length = 0;
  const withMessage = mk();
  const base = withMessage.requestCall;
  withMessage.requestCall = async (cfg, path, init) => path.startsWith("/v1/messages?after=")
    ? { messages: [{ id: "550e8400-e29b-41d4-a716-446655440001", server_seq: "10", envelope: { v: 1, cipher: "none", key_id: null, blob: "" } }], next_after: "10", has_more: false }
    : base(cfg, path, init);
  withMessage.evaluateCall = async () => ({ status: "importable", policy_revision: "0", local_security_revision: "0", projection: { body: "x", created_at: "2026-12-24T00:00:00Z", from_agent: "a", to_agent: "b" } });
  await cycle(config, { pushLimit: 100, pullLimit: 1000, idleCheckpoint: armed.checkpoint, watchPaths: armed.watchPaths }, { ...withMessage, readStateIdle: true });
  assert.deepEqual(runs, ["read-state"]);
});

test("the cycle stamp carries the engine name only when one is given", async () => {
  const written = [];
  const writeFileCall = async (path, text) => { written.push(JSON.parse(text)); };
  process.env.AGMSG_SYNC_CONNECTION_DIR = "/nonexistent-agmsg-stamp-test";
  await recordCycleSuccess("t1", "2026-12-24T10:00:00.000Z", writeFileCall, 120, "abc123");
  await recordCycleSuccess("t1", "2026-12-24T10:00:01.000Z", writeFileCall, 120);
  assert.equal(written[0].engine_id, "abc123");
  assert.equal("engine_id" in written[1], false);
  delete process.env.AGMSG_SYNC_CONNECTION_DIR;
});

test("cycle: an unknown fingerprint (null) runs prepare and does not arm", async () => {
  const result = await cycle(config, { pushLimit: 100, pullLimit: 1000, idleCheckpoint: null, watchPaths: rosterPaths },
    idleCycleBaseDeps({ localStoreFingerprintCall: async () => null, extra: idleDrivers() }));
  assert.equal(result.checkpoint, null);
  assert.deepEqual(result.watchPaths, rosterPaths);
});

test("cycle: a driver that does not report db_path (an older build, or a custom driver) never arms a checkpoint", async () => {
  // The driver's own output simply omits the field entirely (as a real
  // older-build JSON record would), not a key present with value undefined.
  const noFieldDeps = idleCycleBaseDeps({ extra: {
    driverCall: async (operation) => operation === "prepare" ?
      [{ type: "sync_state", driver_generation: "g", transport_cursor: "9" }] :
      [{ type: "sync_apply_result", transport_cursor: "9", corrupt_count: 0 }],
    rosterDriverCall: async (operation) => operation === "prepare" ?
      [{ type: "roster_sync_state", transport_cursor: "0" }] : [],
  } });
  const result = await cycle(config, { pushLimit: 100, pullLimit: 1000, idleCheckpoint: null, watchPaths: rosterPaths }, noFieldDeps);
  assert.equal(result.checkpoint, null);
});

test("cycle: an unchanged checkpoint (matching fingerprint and eligibility, within the safety-net window) skips both drivers' prepare", async () => {
  let prepareCalls = 0;
  const idleCheckpoint = { paths: rosterPaths, fingerprint: rosterPaths.join("|"), eligible: true, cursor: "7", armedAt: 1000 };
  const result = await cycle(config, { pushLimit: 100, pullLimit: 1000, idleCheckpoint }, idleCycleBaseDeps({
    clockCall: () => 1000 + 10000, // well under the 60s safety net
    extra: {
      driverCall: async (operation) => { if (operation === "prepare") prepareCalls += 1; return []; },
      rosterDriverCall: async (operation) => { if (operation === "prepare") prepareCalls += 1; return []; },
    },
  }));
  assert.equal(prepareCalls, 0);
  assert.equal(result.cursor, "7");
  assert.deepEqual(result.checkpoint, { ...idleCheckpoint, cursor: "7" });
  assert.deepEqual(result.watchPaths, rosterPaths);
});

test("cycle: a changed fingerprint runs prepare for real and re-arms at the new fingerprint", async () => {
  const idleCheckpoint = { paths: rosterPaths, fingerprint: "OLD", eligible: true, cursor: "7", armedAt: 1000 };
  const result = await cycle(config, { pushLimit: 100, pullLimit: 1000, idleCheckpoint }, idleCycleBaseDeps({
    clockCall: () => 1000 + 10000,
    localStoreFingerprintCall: async (paths) => `NEW:${paths.join("|")}`,
    extra: idleDrivers(),
  }));
  assert.equal(result.cursor, "9"); // from a real prepare, not the checkpoint's stale cursor
  assert.equal(result.checkpoint.fingerprint, `NEW:${rosterPaths.join("|")}`);
  assert.equal(result.checkpoint.armedAt, 1000 + 10000);
});

test("cycle: write eligibility flipping disarms a checkpoint that still matches on fingerprint (#1836 review point 3)", async () => {
  const idleCheckpoint = { paths: rosterPaths, fingerprint: rosterPaths.join("|"), eligible: true, cursor: "7", armedAt: 1000 };
  const ineligibleCapabilities = { ...idleCapabilities, write_allowed_ciphers: [],
    policy_history: [{ ...idleCapabilities.policy_history[0], write_allowed_ciphers: [] }] };
  const result = await cycle(config, { pushLimit: 100, pullLimit: 1000, idleCheckpoint }, idleCycleBaseDeps({
    clockCall: () => 1000 + 10000, capabilities: ineligibleCapabilities, extra: idleDrivers(),
  }));
  // Ran for real despite a matching fingerprint; ineligible + drained never arms.
  assert.equal(result.checkpoint, null);
});

test("cycle: the 60s safety net forces a real prepare even on a matching fingerprint, and re-arms with a fresh armedAt", async () => {
  let prepareCalls = 0;
  const idleCheckpoint = { paths: rosterPaths, fingerprint: rosterPaths.join("|"), eligible: true, cursor: "7", armedAt: 1000 };
  const result = await cycle(config, { pushLimit: 100, pullLimit: 1000, idleCheckpoint }, idleCycleBaseDeps({
    clockCall: () => 1000 + 60000, // exactly at the 60s boundary -- no longer fresh
    extra: { ...idleDrivers(), driverCall: async (operation, ...rest) => {
      if (operation === "prepare") prepareCalls += 1;
      return idleDrivers().driverCall(operation, ...rest);
    } },
  }));
  assert.equal(prepareCalls, 1);
  assert.equal(result.checkpoint.armedAt, 1000 + 60000);
});

test("cycle: a prepare that finds something to push never arms a checkpoint", async () => {
  const result = await cycle(config, { pushLimit: 100, pullLimit: 1000, idleCheckpoint: null, watchPaths: rosterPaths }, idleCycleBaseDeps({
    extra: idleDrivers({ candidates: [{ type: "sync_push_candidate", local_position: "1", id: "550e8400-e29b-41d4-a716-446655440001" }] }),
  }));
  assert.equal(result.checkpoint, null);
});

test("cycle: a drained, eligible prepare never arms a checkpoint when the ROSTER driver omits config_path/journal_path, even though storage reported db_path", async () => {
  const result = await cycle(config, { pushLimit: 100, pullLimit: 1000, idleCheckpoint: null, watchPaths: rosterPaths }, idleCycleBaseDeps({
    extra: idleDrivers({ configPath: null, journalPath: null }),
  }));
  // Skipping `prepare` next time would skip BOTH drivers' prepare, so
  // arming only on the storage side would stop re-checking the roster
  // axis the moment its driver does not report a path.
  assert.equal(result.checkpoint, null);
  assert.equal(result.watchPaths, null);
});

test("runLoop: a cycle's returned checkpoint and watch paths are handed to the very next cycle, unchanged, and a null checkpoint clears it", async () => {
  const seen = [];
  const checkpointA = { paths: ["/p"], fingerprint: "fp-a", eligible: true, cursor: "c1", armedAt: 1000 };
  let i = 0;
  await assert.rejects(() => runLoop(config, {}, {
    collectInstallBaselineCall: async () => null,
    cycleCall: async (_config, { idleCheckpoint, watchPaths }) => {
      seen.push({ idleCheckpoint, watchPaths });
      i += 1;
      if (i === 1) return { pushSaturated: false, cursor: "c1", hadActivity: false, checkpoint: checkpointA, watchPaths: ["/p"] };
      if (i === 2) return { pushSaturated: false, cursor: "c2", hadActivity: false, checkpoint: null, watchPaths: ["/q"] };
      const stop = new Error("stop"); stop.retryable = false; throw stop;
    },
    sleepCall: async () => {},
    isRetryableCall: (error) => error.retryable === true,
    eventCall: async () => {},
  }), /stop/);
  assert.deepEqual(seen[0], { idleCheckpoint: null, watchPaths: null });
  assert.deepEqual(seen[1], { idleCheckpoint: checkpointA, watchPaths: ["/p"] });
  assert.deepEqual(seen[2], { idleCheckpoint: null, watchPaths: ["/q"] });
});

test("runLoop: a failed cycle disarms the idle-prepare checkpoint for the next one", async () => {
  const seen = [];
  const checkpointA = { paths: ["/p"], fingerprint: "fp-a", eligible: true, cursor: "c1", armedAt: 1000 };
  let i = 0;
  await assert.rejects(() => runLoop(config, {}, {
    collectInstallBaselineCall: async () => null,
    cycleCall: async (_config, { idleCheckpoint, watchPaths }) => {
      seen.push({ idleCheckpoint, watchPaths });
      i += 1;
      if (i === 1) return { pushSaturated: false, cursor: "c1", hadActivity: false, checkpoint: checkpointA, watchPaths: ["/p"] };
      if (i === 2) { const net = new Error("net"); net.retryable = true; throw net; }
      const stop = new Error("stop"); stop.retryable = false; throw stop;
    },
    sleepCall: async () => {},
    isRetryableCall: (error) => error.retryable === true,
    eventCall: async () => {},
  }), /stop/);
  assert.deepEqual(seen[1].idleCheckpoint, checkpointA);
  assert.deepEqual(seen[2], { idleCheckpoint: null, watchPaths: null });
});

test("runLoop: an idle machine waits the steady interval between cycles, armed or not, so a message from another machine is pulled as soon as on a busy one", async () => {
  const sleeps = [];
  const armed = { paths: ["/p"], fingerprint: "fp", eligible: true, cursor: "c", armedAt: 1000 };
  let i = 0;
  await assert.rejects(() => runLoop(config, {}, {
    collectInstallBaselineCall: async () => null,
    cycleCall: async () => {
      i += 1;
      if (i > 6) { const stop = new Error("stop"); stop.retryable = false; throw stop; }
      return { pushSaturated: false, hadActivity: false, checkpoint: i % 2 === 0 ? armed : null, watchPaths: ["/p"] };
    },
    sleepCall: async (ms) => { sleeps.push(ms); },
    isRetryableCall: (error) => error.retryable === true,
    eventCall: async () => {},
  }), /stop/);
  assert.deepEqual(sleeps, [5000, 5000, 5000, 5000, 5000, 5000]);
});


test("localStoreFingerprint: stable across repeated reads, moves on a write, and returns null on a non-ENOENT stat failure", async () => {
  const dir = await mkdtemp(join(tmpdir(), "agmsg-fp-"));
  const filePath = join(dir, "messages.db");
  try {
    const before = await localStoreFingerprint([filePath]);
    const again = await localStoreFingerprint([filePath]);
    assert.equal(before, again); // both "absent" -- the file does not exist yet
    await writeFile(filePath, "x");
    const afterWrite = await localStoreFingerprint([filePath]);
    assert.notEqual(before, afterWrite);
    const failingStat = async () => { const error = new Error("denied"); error.code = "EACCES"; throw error; };
    assert.equal(await localStoreFingerprint([filePath], failingStat), null);
  } finally {
    await rm(dir, { recursive: true, force: true });
  }
});

test("localStoreFingerprint: the store's own fingerprint leads, and anything but exactly one record is unknown", async () => {
  const dir = await mkdtemp(join(tmpdir(), "agmsg-fp-store-"));
  const filePath = join(dir, "config.json");
  try {
    const record = (value) => async () => [{ type: "sync_push_fingerprint", fingerprint: value }];
    const first = await localStoreFingerprint([filePath], stat, record(["db", "g", 0, "1", 5, 0]));
    assert.equal(first, `store:${JSON.stringify(["db", "g", 0, "1", 5, 0])}|${filePath}:absent`);
    assert.equal(await localStoreFingerprint([filePath], stat, record(["db", "g", 0, "1", 5, 0])), first);
    assert.notEqual(await localStoreFingerprint([filePath], stat, record(["db", "g", 0, "1", 6, 1])), first);
    // An older driver (no such operation), no binding yet, a failed read, two answers.
    assert.equal(await localStoreFingerprint([filePath], stat, async () => { throw new Error("exit 14"); }), null);
    assert.equal(await localStoreFingerprint([filePath], stat, async () => []), null);
    assert.equal(await localStoreFingerprint([filePath], stat, async () => [{ type: "sync_push_fingerprint" }]), null);
    assert.equal(await localStoreFingerprint([filePath], stat, async () => [
      { type: "sync_push_fingerprint", fingerprint: ["a"] }, { type: "sync_push_fingerprint", fingerprint: ["b"] }]), null);
  } finally {
    await rm(dir, { recursive: true, force: true });
  }
});

test("storage-sync-driver.sh prepare: the real driver reports the db_path it actually opened (#1836)", async () => {
  const storageDir = await mkdtemp(join(tmpdir(), "agmsg-dbpath-real-"));
  const script = join(dirname(fileURLToPath(new URL("../scripts/internal/remote-sync.mjs", import.meta.url))), "storage-sync-driver.sh");
  const input = JSON.stringify({ type: "sync_prepare", envelope_v: 1, cipher: "none", key_id: null,
    recipients: [], max_blob_bytes: 1000000, allow_new: true });
  try {
    const result = spawnSync("bash", [script, "prepare", "realteam",
      "018f3f7e-0000-7000-8000-000000000002", "018f3f7e-0000-7000-8000-000000000001", "1", "100"],
      { input: `${input}\n`, env: { ...process.env, AGMSG_STORAGE_PATH: storageDir } });
    assert.equal(result.status, 0, result.stderr?.toString());
    const line = result.stdout.toString().trim().split("\n")[0];
    const record = JSON.parse(line);
    assert.equal(record.type, "sync_state");
    assert.equal(record.db_path, join(storageDir, "messages.db"));
  } finally {
    await rm(storageDir, { recursive: true, force: true });
  }
});

test("roster-sync-driver.sh prepare: the real driver reports the config_path/journal_path it actually used (#1836)", async () => {
  // AGMSG_SYNC_LOCAL_ROSTER_FILE, not AGMSG_SYNC_CONNECTION_DIR: the driver
  // itself only ever reads the former (see its own comment on `config=`);
  // resolving a connection root into that one file is remote-sync.mjs's
  // own job (`rosterFileFor`), done before the driver is ever invoked.
  const connectionDir = await mkdtemp(join(tmpdir(), "agmsg-rosterpath-real-"));
  const teamDir = join(connectionDir, "teams", "realteam");
  await mkdir(teamDir, { recursive: true });
  const configPath = join(teamDir, "config.json");
  await writeFile(configPath, JSON.stringify({ name: "realteam", agents: {} }));
  const script = join(dirname(fileURLToPath(new URL("../scripts/internal/remote-sync.mjs", import.meta.url))), "roster-sync-driver.sh");
  const input = JSON.stringify({ type: "sync_prepare", envelope_v: 1, cipher: "none", key_id: null,
    recipients: [], max_blob_bytes: 1000000, allow_new: true });
  try {
    const result = spawnSync("bash", [script, "prepare", "realteam",
      "018f3f7e-0000-7000-8000-000000000002", "018f3f7e-0000-7000-8000-000000000001", "1", "100"],
      { input: `${input}\n`, env: { ...process.env, AGMSG_SYNC_LOCAL_ROSTER_FILE: configPath } });
    assert.equal(result.status, 0, result.stderr?.toString());
    const line = result.stdout.toString().trim().split("\n")[0];
    const record = JSON.parse(line);
    assert.equal(record.type, "roster_sync_state");
    assert.equal(record.config_path, configPath);
    assert.equal(record.journal_path, join(teamDir, "roster.jsonl"));
  } finally {
    await rm(connectionDir, { recursive: true, force: true });
  }
});

// The real drivers on a real sqlite store, the HTTP side stubbed: what #1836's
// unit tests could not show, because they replace the fingerprint. `prepare`
// and the read-state step write bookkeeping rows on every cycle, which moved
// the store's -wal file every cycle, so a stat of it never matched twice and
// the skip never armed on a real store.
test("cycle: on a real sqlite store the third idle cycle skips prepare, and a new local message is sent on the next cycle (#1836)", async () => {
  const root = await mkdtemp(join(tmpdir(), "agmsg-idle-real-"));
  const internal = dirname(fileURLToPath(new URL("../scripts/internal/remote-sync.mjs", import.meta.url)));
  const skillDir = dirname(dirname(internal));
  const storageDir = join(root, "store");
  const rosterFile = join(root, "teams", "demo", "config.json");
  await mkdir(dirname(rosterFile), { recursive: true });
  await writeFile(rosterFile, JSON.stringify({ name: "demo", agents: {} }));
  const env = { ...process.env, SKILL_DIR: skillDir, AGMSG_STORAGE_PATH: storageDir,
    AGMSG_STORAGE_DRIVER: "sqlite", AGMSG_SYNC_LOCAL_ROSTER_FILE: rosterFile };
  const realDriver = (script) => async (operation, cfg, input = [], extra = []) => {
    const result = spawnSync("bash", [join(internal, script), operation, cfg.local_team,
      cfg.server_instance_id, cfg.remote_team_id, String(cfg.protocol_version), ...extra],
    { input: input.map((record) => `${JSON.stringify(record)}\n`).join(""), env, encoding: "utf8" });
    if (result.status !== 0) {
      const error = new Error(`${script} ${operation} exited ${result.status}: ${result.stderr}`);
      error.driverExitCode = result.status;
      throw error;
    }
    return result.stdout.split("\n").filter(Boolean).map((line) => JSON.parse(line));
  };
  const events = [];
  const posted = [];
  const deps = idleCycleBaseDeps({ extra: {
    driverCall: realDriver("storage-sync-driver.sh"),
    rosterDriverCall: realDriver("roster-sync-driver.sh"),
    eventCall: async (name, payload) => { events.push({ name, payload }); },
    localAgentsCall: async () => ["alice"],
    localMemberIdsCall: async () => null,
    rosterSequencesCall: async () => [],
  } });
  // The real fingerprint and the real read-state step are what is under test.
  delete deps.localStoreFingerprintCall;
  delete deps.readStateCycleCall;
  const member = { member_id: "018f3f7e-0000-7000-8000-000000000010", name: "alice", registrations: [] };
  const binding = { protocol_version: 1, server_instance_id: config.server_instance_id, team_id: config.remote_team_id };
  const baseRequest = deps.requestCall;
  deps.requestCall = async (cfg, path, init) => {
    if (path === "/v1/messages" && init?.method === "POST") posted.push(...JSON.parse(init.body).messages);
    if (path === "/v1/members") return { ...binding, min_available_seq: "0", members_revision: "0", members: [member] };
    if (path === "/v1/read-state/sync") {
      return { ...binding, min_available_seq: "0", current_seq: "1000",
        items: [{ kind: "frontier", member_id: member.member_id, server_seq: "0" }],
        next_page_after: null, has_more: false };
    }
    return baseRequest(cfg, path, init);
  };
  const run = async (state) => {
    events.length = 0;
    const result = await cycle(config, { pushLimit: 100, pullLimit: 1000,
      idleCheckpoint: state.idleCheckpoint, watchPaths: state.watchPaths }, deps);
    return { idleCheckpoint: result.checkpoint ?? null, watchPaths: result.watchPaths ?? null,
      names: events.map((item) => item.name) };
  };
  try {
    let state = { idleCheckpoint: null, watchPaths: null };
    state = await run(state);
    assert.ok(state.names.includes("push.prepared"));
    assert.equal(state.idleCheckpoint, null);
    state = await run(state);
    assert.ok(state.names.includes("push.prepared"));
    assert.notEqual(state.idleCheckpoint, null, "the second idle prepare (the first with paths to fingerprint) arms the skip");
    state = await run(state);
    assert.ok(state.names.includes("push.skipped"), `third cycle events: ${state.names.join(",")}`);
    assert.ok(!state.names.includes("push.prepared"));

    const sent = spawnSync("bash", ["-c", '. "$SKILL_DIR/scripts/lib/storage.sh" && agmsg_storage_load && storage_send demo alice bob "after idle"'],
      { env, encoding: "utf8" });
    assert.equal(sent.status, 0, sent.stderr);
    state = await run(state);
    assert.ok(!state.names.includes("push.skipped"), "a new local message disarms the skip");
    assert.equal(posted.length, 1);
    assert.equal(state.idleCheckpoint, null);
  } finally {
    await rm(root, { recursive: true, force: true });
  }
});

// The failing cycle has to be diagnosable from the log alone.
//
// `fetch` rejects with a bare `TypeError: fetch failed` whose own `code` is
// undefined, so reading one property off the thrown error logged
// `{"message":"fetch failed","code":null}` once a second, forever, for a TLS
// trust failure Node had already named. The operator who hit that had to
// reproduce the request by hand, with curl and with a raw Node client, to find
// out which one was refusing the certificate (#744).
const cycleErrorFor = async (error) => {
  const logged = [];
  await assert.rejects(() => runLoop(config, {}, {
    collectInstallBaselineCall: async () => null, // not under test; skip the real scripts walk
    cycleCall: async () => { throw error; },
    sleepCall: async () => {},
    isRetryableCall: () => false, // one iteration, then out
    eventCall: async (name, payload) => { if (name === "cycle.error") logged.push(payload); },
  }));
  assert.equal(logged.length, 1);
  return logged[0];
};

// `status` could say `engine running` forever while every cycle failed. The
// engine knows the difference; it had nowhere to put it (#756).
const cycleRecordRun = async (script) => {
  const recorded = [];
  let i = 0;
  await assert.rejects(() => runLoop(config, {}, {
    collectInstallBaselineCall: async () => null, // not under test; skip the real scripts walk
    cycleCall: async () => {
      const step = script[i++];
      if (step === undefined) { const stop = new Error("stop"); stop.retryable = false; throw stop; }
      if (step === "fail") { const net = new Error("net"); net.retryable = true; throw net; }
      return {};
    },
    sleepCall: async () => {},
    isRetryableCall: (error) => error.retryable === true,
    eventCall: async () => {},
    nowCall: () => `T${recorded.length + 1}`,
    recordCycleCall: async (team, at) => { recorded.push([team, at]); },
  }), /stop/);
  return recorded;
};

test("runLoop: a completed cycle is recorded, a failed one is not", async () => {
  // The whole value of the record is that it cannot be written by an attempt.
  assert.deepEqual(await cycleRecordRun(["fail", "fail"]), []);
  assert.deepEqual(await cycleRecordRun(["ok"]), [[config.local_team, "T1"]]);
  // And a failure after a success does not retract the success -- "it worked
  // once and then stopped" is a different state from "it never worked", and
  // `status` needs to be able to tell them apart.
  assert.deepEqual(await cycleRecordRun(["ok", "fail"]), [[config.local_team, "T1"]]);
});

test("runLoop: the cycle record carries how long the cycle took, from a clock read before it began", async () => {
  let ticks = 0;
  let duration = null;
  let cycles = 0;
  await assert.rejects(() => runLoop(config, {}, {
    collectInstallBaselineCall: async () => null,
    cycleCall: async () => {
      if (cycles++ > 0) { const stop = new Error("stop"); stop.retryable = false; throw stop; }
      return {};
    },
    sleepCall: async () => {},
    isRetryableCall: () => false,
    eventCall: async () => {},
    clockMsCall: () => (ticks++ === 0 ? 1000 : 1750),
    recordCycleCall: async (team, at, writer, durationMs) => { duration = durationMs; },
  }), /stop/);
  assert.equal(duration, 750);
});

// A down record the restart helper of an update left behind (the helper of an earlier
// build wrote it before this engine could run) is stale once this engine finishes a cycle.
const standDownRecordRun = async (script) => {
  const root = await mkdtemp(join(tmpdir(), "agmsg-down-clear-"));
  const saved = process.env.AGMSG_SYNC_CONNECTION_DIR;
  process.env.AGMSG_SYNC_CONNECTION_DIR = root;
  try {
    const { downNoticeKey, downNoticeSet, downNoticePath } = await import("../scripts/daemon/down-notice.mjs");
    const stale = downNoticeKey("sync", config.local_team);
    const skipped = downNoticeKey("sync", `${config.local_team} skipped`);
    assert.ok(downNoticeSet(root, stale, "down", "the sync engine stood down for an update and could not be started again by itself", "bash remote.sh sync start"));
    assert.ok(downNoticeSet(root, skipped, "degraded", "1 message could not be sent", "bash remote.sh status"));
    let i = 0;
    await assert.rejects(() => runLoop(config, {}, {
      collectInstallBaselineCall: async () => null,
      cycleCall: async () => {
        const step = script[i++];
        if (step === undefined) { const stop = new Error("stop"); stop.retryable = false; throw stop; }
        if (step === "fail") { const net = new Error("net"); net.retryable = true; throw net; }
        return {};
      },
      sleepCall: async () => {},
      isRetryableCall: (error) => error.retryable === true,
      eventCall: async () => {},
      recordCycleCall: async () => {},
    }), /stop/);
    return { stale: existsSync(downNoticePath(root, stale)), skipped: existsSync(downNoticePath(root, skipped)) };
  } finally {
    if (saved === undefined) delete process.env.AGMSG_SYNC_CONNECTION_DIR; else process.env.AGMSG_SYNC_CONNECTION_DIR = saved;
    await rm(root, { recursive: true, force: true });
  }
};

test("runLoop: a stale stood-down record goes away after one good cycle, and only that record", async () => {
  assert.deepEqual(await standDownRecordRun(["ok"]), { stale: false, skipped: true });
});

test("runLoop: a stood-down record stays while the engine's cycles keep failing", async () => {
  assert.deepEqual(await standDownRecordRun(["fail", "fail", "fail"]), { stale: true, skipped: true });
});

test("runLoop: a failing record clear does not take down a working cycle", async () => {
  let cycles = 0;
  await assert.rejects(() => runLoop(config, {}, {
    collectInstallBaselineCall: async () => null,
    cycleCall: async () => { cycles += 1; if (cycles > 2) { const stop = new Error("stop"); stop.retryable = false; throw stop; } return {}; },
    sleepCall: async () => {},
    isRetryableCall: (error) => error.retryable === true,
    eventCall: async () => {},
    recordCycleCall: async () => {},
    clearDownCall: () => { throw new Error("run directory is unwritable"); },
  }), /stop/);
  assert.equal(cycles, 3);
});

test("runLoop: bookkeeping that throws does not take down a working cycle", async () => {
  // Best-effort by design: an unwritable run directory must not stop syncing,
  // which is the part that is working. Under-reporting is the safe direction --
  // `status` says "nothing recorded" when something happened, rather than
  // claiming a success that did not.
  let cycles = 0;
  await assert.rejects(() => runLoop(config, {}, {
    collectInstallBaselineCall: async () => null, // not under test; skip the real scripts walk
    cycleCall: async () => {
      cycles += 1;
      if (cycles > 2) { const stop = new Error("stop"); stop.retryable = false; throw stop; }
      return {};
    },
    sleepCall: async () => {},
    isRetryableCall: (error) => error.retryable === true,
    eventCall: async () => {},
    recordCycleCall: async () => { throw new Error("run directory is unwritable"); },
  }), /stop/);
  assert.equal(cycles, 3, "a failing record must not stop the loop from cycling");
});

test("runLoop: cycle.error reports the code from the cause, not the wrapper's own empty one", async () => {
  const wrapper = new TypeError("fetch failed");
  wrapper.cause = Object.assign(new Error("self-signed certificate"),
    { code: "DEPTH_ZERO_SELF_SIGNED_CERT" });
  assert.deepEqual(await cycleErrorFor(wrapper), {
    message: "fetch failed",
    code: "DEPTH_ZERO_SELF_SIGNED_CERT",
    cause: "self-signed certificate",
  });
});

test("runLoop: cycle.error walks past an intermediate wrapper that carries no code", async () => {
  // A proxied or agent-wrapped request nests further than one level, which is
  // why the chain is walked rather than read at a fixed depth.
  const inner = Object.assign(new Error("unable to verify the first certificate"),
    { code: "UNABLE_TO_VERIFY_LEAF_SIGNATURE" });
  const middle = new Error("socket error");
  middle.cause = inner;
  const wrapper = new TypeError("fetch failed");
  wrapper.cause = middle;
  const payload = await cycleErrorFor(wrapper);
  assert.equal(payload.code, "UNABLE_TO_VERIFY_LEAF_SIGNATURE");
  assert.equal(payload.cause, "unable to verify the first certificate");
});

test("runLoop: cycle.error keeps an error's own code rather than a deeper one", async () => {
  // The outermost code is the one the engine's own error taxonomy sets, so a
  // cause underneath must not silently replace what the caller declared.
  const error = Object.assign(new Error("read-state limit exceeded"),
    { code: "read-state-limit-exceeded" });
  error.cause = Object.assign(new Error("inner"), { code: "ECONNRESET" });
  const payload = await cycleErrorFor(error);
  assert.equal(payload.code, "read-state-limit-exceeded");
});

test("runLoop: cycle.error survives a cyclic cause chain and invents nothing without one", async () => {
  const a = new Error("a");
  const b = new Error("b");
  a.cause = b; b.cause = a; // a cause chain is not guaranteed to be a tree
  const cyclic = await cycleErrorFor(a);
  assert.equal(cyclic.message, "a");
  // No cause at all must stay reportable, and must not grow a `cause` key that
  // would read as a diagnosis nobody made.
  assert.deepEqual(await cycleErrorFor(new Error("plain")), { message: "plain", code: null });
});

test("cycle: a large pull page (backlog present) is requested and accepted at pullLimit — trap 1 regression", async () => {
  const capabilities = {
    protocol_version: 1, server_instance_id: config.server_instance_id,
    team_id: config.remote_team_id, team_name: "demo", min_available_seq: "0",
    current_seq: "500", next_sequence_boundary: "501", accepted_envelope_versions: [1],
    write_allowed_ciphers: ["none"], policy_revision: "0", effective_from_seq: "1",
    max_blob_bytes: "1048576", policy_history: [{ policy_revision: "0",
      effective_from_seq: "1", accepted_envelope_versions: [1],
      write_allowed_ciphers: ["none"] }],
  };
  // 500 contiguous messages — larger than the steady 100 page. If the pull
  // validation still read a 100-sized limit, this would throw "pull page is
  // invalid"; a normal (no-backlog) test never receives a page this big.
  const messages = Array.from({ length: 500 }, (_unused, index) => ({
    id: `550e8400-e29b-41d4-a716-${String(index + 1).padStart(12, "0")}`,
    server_seq: String(index + 1),
    envelope: { v: 1, cipher: "none", key_id: null, blob: "e30=" },
  }));
  let pullPath = null;
  const result = await cycle(config, { pushLimit: 100, pullLimit: 1000 }, {
    healthCall: async () => ({ server_instance_id: config.server_instance_id, team_id: config.remote_team_id }),
    requestCall: async (_config, path) => {
      if (path === "/v1/capabilities") return capabilities;
      if (path.startsWith("/v1/messages?after=")) { pullPath = path; return { messages, next_after: "500", has_more: false }; }
      throw new Error(`unexpected request ${path}`);
    },
    driverCall: async (operation) => {
      if (operation === "prepare") {
        return [{ type: "sync_state", driver_generation: "018f3f7e-0000-7000-8000-000000000099", transport_cursor: "0" }];
      }
      if (operation === "apply") return [{ type: "sync_apply_result", transport_cursor: "500", corrupt_count: 0 }];
      throw new Error(`unexpected driver op ${operation}`);
    },
    evaluateCall: async () => ({ status: "imported", policy_revision: "0", local_security_revision: "0" }),
    logApplyCall: async () => {},
    eventCall: async () => {},
    readStateCycleCall: async () => {},
  });
  // The request used the large pull limit, and the 500-message page was accepted (no throw).
  assert.match(pullPath, /limit=1000/);
  // No push candidates were prepared, so push is not saturated.
  assert.equal(result.pushSaturated, false);
});

test("cycle routes roster payloads through the existing message transport", async () => {
  let posted = false;
  let advanced = false;
  const wireId = "550e8400-e29b-41d4-a716-446655440001";
  const mutationId = "018f3f7e-0000-7000-8000-000000000020";
  const projection = {
    kind: "member_joined",
    mutation_id: mutationId,
    member_id: "018f3f7e-0000-7000-8000-000000000010",
    name: "alice",
    occurred_at: "2026-07-28T23:00:00.000000Z",
  };
  const capability = () => ({
    ...capsFor(["none"]),
    current_seq: advanced ? "1" : "0",
    next_sequence_boundary: advanced ? "2" : "1",
  });
  const rosterOperations = [];
  await cycle(config, { pushLimit: 100, pullLimit: 1000 }, {
    healthCall: async () => ({ server_instance_id: config.server_instance_id, team_id: config.remote_team_id }),
    requestCall: async (_config, path, init) => {
      if (path === "/v1/capabilities") return capability();
      if (path === "/v1/messages" && init?.method === "POST") {
        const body = JSON.parse(init.body);
        assert.deepEqual(body.messages, [{
          id: wireId,
          envelope: { v: 1, cipher: "none", key_id: null, blob: "e30=" },
        }]);
        posted = true;
        advanced = true;
        return { acks: [{ id: wireId, server_seq: "1", disposition: "stored" }] };
      }
      if (path.startsWith("/v1/messages?after=")) {
        return {
          messages: [{
            server_seq: "1",
            id: wireId,
            server_received_at: "2026-07-28T23:00:01.000000Z",
            envelope: { v: 1, cipher: "none", key_id: null, blob: "e30=" },
          }],
          next_after: "1",
          has_more: false,
        };
      }
      throw new Error(`unexpected request ${path}`);
    },
    driverCall: async (operation, _config, input) => {
      if (operation === "prepare") return [{
        type: "sync_state",
        driver_generation: "018f3f7e-0000-7000-8000-000000000099",
        transport_cursor: "0",
      }];
      if (operation === "apply") {
        assert.deepEqual(input, [{ type: "sync_pull_cursor", next_after: "1" }]);
        return [{ type: "sync_apply_result", transport_cursor: "1", corrupt_count: 0 }];
      }
      throw new Error(`unexpected storage operation ${operation}`);
    },
    rosterDriverCall: async (operation, _config, input) => {
      rosterOperations.push(operation);
      if (operation === "prepare") return [{
        type: "roster_sync_push_candidate",
        local_position: mutationId,
        local_id: mutationId,
        id: wireId,
        envelope: { v: 1, cipher: "none", key_id: null, blob: "e30=" },
      }];
      if (operation === "reconcile") {
        assert.equal(input[0].local_position, mutationId);
        return [{ type: "roster_sync_reconcile_result", count: 1 }];
      }
      if (operation === "apply") {
        assert.equal(input[0].projection.kind, "member_joined");
        assert.deepEqual(input.at(-1), { type: "sync_pull_cursor", next_after: "1" });
        return [{ type: "roster_sync_apply_outcome", status: "reconciled" }];
      }
      throw new Error(`unexpected roster operation ${operation}`);
    },
    evaluateCall: async () => ({ status: "importable", projection }),
    logApplyCall: async () => {},
    eventCall: async () => {},
    readStateCycleCall: async () => {},
  });
  assert.equal(posted, true);
  assert.deepEqual(rosterOperations, ["prepare", "reconcile", "apply"]);
});

test("pull bootstrap dispatches a real mixed roster and message page", async () => {
  const teamId = "018f3f7e-0000-7000-8000-000000000001";
  const serverId = "018f3f7e-0000-7000-8000-000000000002";
  const roster = Array.from({ length: 7 }, (_, index) => ({
    server_seq: String(index + 1),
    id: `10000000-0000-4000-8000-${String(index + 1).padStart(12, "0")}`,
    server_received_at: "2026-07-29T05:00:00.000000Z",
    envelope: { v: 1, cipher: "none", key_id: null, blob: "e30=" },
    projection: {
      kind: "member_joined",
      mutation_id: `018f3f7e-0000-7000-8000-${String(index + 10).padStart(12, "0")}`,
      member_id: `018f3f7e-0000-7000-8000-${String(index + 20).padStart(12, "0")}`,
      name: `member-${index + 1}`,
      occurred_at: "2026-07-29T05:00:00.000000Z",
    },
  }));
  const messages = Array.from({ length: 73 }, (_, index) => ({
    server_seq: String(index + 8),
    id: `20000000-0000-4000-8000-${String(index + 1).padStart(12, "0")}`,
    server_received_at: "2026-07-29T05:00:00.000000Z",
    envelope: { v: 1, cipher: "none", key_id: null, blob: "e30=" },
    projection: {
      body: `message-${index + 1}`,
      created_at: "2026-07-29T05:00:00.000000Z",
      from_agent: "member-1",
      to_agent: "member-2",
    },
  }));
  messages[0].envelope = {
    v: 1, cipher: "age-v1", key_id: "epoch-0", blob: "encrypted",
  };
  const storageInputs = [];
  const rosterInputs = [];
  const result = await pullBootstrap({
    team: "clone", "team-id": teamId, endpoint: "http://127.0.0.1:8787",
  }, {
    publicSnapshotCall: async () => ({
      server_instance_id: serverId, team_id: teamId, team_name: "source",
      min_available_seq: "0",
    }),
    requestPublicCall: async () => ({
      messages: [...roster, ...messages].map(({ projection: _projection, ...message }) => message),
      next_after: "80", has_more: false,
    }),
    evaluateCall: async (_config, _teamSnapshot, message) => ({
      status: "importable",
      projection: [...roster, ...messages].find((entry) => entry.id === message.id).projection,
      policy_revision: "0", local_security_revision: "0",
    }),
    driverCall: async (operation, _config, input) => {
      assert.equal(operation, "apply");
      storageInputs.push(input);
      return [{ type: "sync_apply_result", transport_cursor: "80", corrupt_count: 0 }];
    },
    rosterDriverCall: async (operation, _config, input) => {
      assert.equal(operation, "apply");
      rosterInputs.push(input);
      return [{ type: "roster_sync_apply_outcome", status: "imported" }];
    },
    eventCall: async () => {},
  });
  assert.equal(rosterInputs.length, 1);
  assert.equal(rosterInputs[0].filter((record) => record.type === "sync_pull_message").length, 7);
  assert.deepEqual(rosterInputs[0].at(-1), { type: "sync_pull_cursor", next_after: "80" });
  assert.equal(storageInputs.length, 1);
  assert.equal(storageInputs[0].filter((record) => record.type === "sync_pull_message").length, 73);
  assert.deepEqual(storageInputs[0].at(-1), { type: "sync_pull_cursor", next_after: "80" });
  assert.equal(result.age_v1_envelopes, 1);
});

test("pull bootstrap refuses an endpoint outside the allowlist before any request (#2111)", async () => {
  const teamId = "018f3f7e-0000-7000-8000-000000000001";
  let snapshotCalled = false;
  await assert.rejects(
    pullBootstrap({ team: "clone", "team-id": teamId, endpoint: "http://198.51.100.1/t/mocksecret" }, {
      publicSnapshotCall: async () => { snapshotCalled = true; throw new Error("should not be called"); },
    }),
    /--endpoint must be https:\/\//,
  );
  assert.equal(snapshotCalled, false);
});

// validateEndpoint() refuses for several distinct reasons (control characters,
// userinfo, an IPv6 zone index, an address outside the allowlist, ...), and
// each one is a different sentence. A generic replacement message here would
// make every one of those reasons read the same, so this drives a refusal
// reason that is NOT "must start with https" and checks that reason, not just
// any rejection, comes out of pullBootstrap.
test("pull bootstrap passes through validateEndpoint's own refusal reason, not a generic one (#2114)", async () => {
  const teamId = "018f3f7e-0000-7000-8000-000000000001";
  let snapshotCalled = false;
  await assert.rejects(
    pullBootstrap({ team: "clone", "team-id": teamId, endpoint: "http://[fe80::1%eth0]:8787" }, {
      publicSnapshotCall: async () => { snapshotCalled = true; throw new Error("should not be called"); },
    }),
    /zone index/,
  );
  assert.equal(snapshotCalled, false);
});

test("pull bootstrap still accepts a private-network (LAN/loopback-style) http endpoint", async () => {
  const teamId = "018f3f7e-0000-7000-8000-000000000001";
  const serverId = "018f3f7e-0000-7000-8000-000000000002";
  const result = await pullBootstrap({ team: "clone", "team-id": teamId, endpoint: "http://192.168.1.50:8787" }, {
    publicSnapshotCall: async () => ({
      server_instance_id: serverId, team_id: teamId, team_name: "source",
      min_available_seq: "0", features: [],
    }),
    requestPublicCall: async () => ({ messages: [], next_after: "0", has_more: false }),
    driverCall: async () => [{ type: "sync_apply_result", transport_cursor: "0", corrupt_count: 0 }],
    eventCall: async () => {},
  });
  assert.equal(result.team_id, teamId);
});

function sealedRosterSnapshotBlob(teamId, epoch, seq, members) {
  return sealRosterSnapshot({
    teamId, epoch, sequence: seq, cipher: "none", maxBlobBytes: 1_048_576,
    protocolVersion: 1, projection: { kind: "roster_snapshot", epoch, sequence: seq, members },
  });
}

test("pull bootstrap seeds from a roster snapshot, then applies only mutations after its sequence", async () => {
  const teamId = "018f3f7e-0000-7000-8000-000000000001";
  const serverId = "018f3f7e-0000-7000-8000-000000000002";
  const alice = { member_id: "018f3f7e-0000-7000-8000-000000000010", name: "alice" };
  const blob = sealedRosterSnapshotBlob(teamId, "0", "5", [alice]);
  const olderMutation = {
    server_seq: "3", id: "20000000-0000-4000-8000-000000000001",
    server_received_at: "2026-07-29T05:00:00.000000Z",
    envelope: { v: 1, cipher: "none", key_id: null, blob: "e30=" },
    projection: { kind: "member_joined", mutation_id: "018f3f7e-0000-7000-8000-000000000020",
      member_id: "018f3f7e-0000-7000-8000-000000000011", name: "bob",
      occurred_at: "2026-07-29T05:00:00.000000Z" },
  };
  const newerMutation = {
    server_seq: "7", id: "20000000-0000-4000-8000-000000000002",
    server_received_at: "2026-07-29T05:00:00.000000Z",
    envelope: { v: 1, cipher: "none", key_id: null, blob: "e30=" },
    projection: { kind: "member_joined", mutation_id: "018f3f7e-0000-7000-8000-000000000021",
      member_id: "018f3f7e-0000-7000-8000-000000000012", name: "carol",
      occurred_at: "2026-07-29T05:00:00.000000Z" },
  };
  const rosterInputs = [];
  await pullBootstrap({ team: "clone", "team-id": teamId, endpoint: "http://127.0.0.1:8787" }, {
    publicSnapshotCall: async () => ({
      server_instance_id: serverId, team_id: teamId, team_name: "source",
      min_available_seq: "0", features: ["roster-snapshot"],
    }),
    requestPublicCall: async (_config, path) => {
      if (path === "/v1/roster-snapshot") return { sequence: "5", epoch: 0, blob };
      return {
        messages: [olderMutation, newerMutation].map(({ projection: _p, ...m }) => m),
        next_after: "7", has_more: false,
      };
    },
    evaluateCall: async (_config, _teamSnapshot, message) => ({
      status: "importable",
      projection: [olderMutation, newerMutation].find((entry) => entry.id === message.id).projection,
    }),
    driverCall: async () => [{ type: "sync_apply_result" }],
    rosterDriverCall: async (operation, _config, input) => {
      assert.equal(operation, "apply");
      rosterInputs.push(input);
      return [{ type: "roster_sync_apply_outcome", status: "imported" }];
    },
    eventCall: async () => {},
  });
  // Call 1: the seed, from the snapshot alone.
  assert.equal(rosterInputs.length, 2);
  const seedCall = rosterInputs[0].filter((record) => record.type === "sync_pull_message");
  assert.equal(seedCall.length, 1);
  assert.equal(seedCall[0].projection.member_id, alice.member_id);
  assert.equal(seedCall[0].server_seq, "5");
  // Call 2: the page's roster mutations, with the one at-or-before sequence 5
  // (bob, server_seq "3") skipped and the one after it (carol, "7") applied.
  const pageCall = rosterInputs[1].filter((record) => record.type === "sync_pull_message");
  assert.equal(pageCall.length, 1);
  assert.equal(pageCall[0].projection.name, "carol");
});

// `--sync fetch` starts from max(snapshot sequence, retention floor), never
// from this member's own read position, so a message sent before the
// snapshot was rewritten but after this member last read can otherwise be
// skipped forever. This fixture is the `historyPage` world() shape
// from remote_sync_history.test.mjs, grown a `/v1/read-state/sync` fake and
// a tiny stateful driver so it can answer `history-bound` honestly across
// more than one `historyPage` call.
function fetchGapWorld({ teamId, serverId, memberId, floor = 0, frontier, listed = true,
  features = ["roster-snapshot", "unlisted-member-read-state"], name = "agentA" }) {
  const state = { marker: null, readPrepareCalls: [], readApplyCalls: [], readStateRequests: [],
    messagePaths: [], driverOps: [] };
  const message = (seq) => ({ server_seq: String(seq), id: `550e8400-e29b-41d4-a716-${String(seq).padStart(12, "0")}`,
    server_received_at: "2026-12-20T00:00:00.000000Z", envelope: { v: 1, cipher: "none", key_id: null, blob: "x" } });
  const deps = {
    healthCall: async () => ({ server_instance_id: serverId, team_id: teamId }),
    requestCall: async (_cfg, path, init = {}) => {
      if (path === "/v1/read-state/sync") {
        const body = JSON.parse(init.body);
        state.readStateRequests.push(body);
        // A member outside the server's own roster (`listed: false`, e.g.
        // joined after the team registered) is only answered when the
        // caller negotiated `include_unlisted_members` -- exactly the
        // capability check `unlistedReadMembers`/`askUnlisted` exist for.
        const answerable = listed || body.include_unlisted_members === true;
        // Matches the real reference server's own query (server/src/storage.ts):
        // GREATEST(COALESCE(f.server_seq, 0), floor) -- a LISTED member with
        // no real read_frontiers row still gets a frontier item, synthesized
        // at the floor, indistinguishable on the wire from one who read that
        // far for real. `frontier: null` means no real row; the server still
        // answers with the floor, never with no item at all.
        const effective = Math.max(frontier ?? 0, floor);
        return { server_instance_id: serverId, team_id: teamId, protocol_version: 1,
          min_available_seq: String(floor), current_seq: "20",
          items: answerable ? [{ kind: "frontier", member_id: memberId, server_seq: String(effective) }] : [],
          has_more: false, next_page_after: null };
      }
      if (path === "/v1/capabilities") {
        return { server_instance_id: serverId, team_id: teamId, protocol_version: 1, team_name: "n",
          min_available_seq: String(floor), current_seq: "20", next_sequence_boundary: "21",
          accepted_envelope_versions: [1], write_allowed_ciphers: ["none"], policy_revision: "0",
          effective_from_seq: "1", max_blob_bytes: "1048576", features,
          policy_history: [{ policy_revision: "0", effective_from_seq: "1",
            accepted_envelope_versions: [1], write_allowed_ciphers: ["none"] }] };
      }
      if (path === "/v1/members") {
        return { server_instance_id: serverId, team_id: teamId, protocol_version: 1,
          min_available_seq: String(floor), members_revision: "1",
          members: listed ? [{ member_id: memberId, name, registrations: [] }] : [] };
      }
      state.messagePaths.push(path);
      const [, after, limit] = path.match(/after=(\d+)&limit=(\d+)/);
      const messages = [];
      for (let seq = Number(after) + 1; messages.length < Number(limit); seq += 1) messages.push(message(seq));
      return { next_after: messages.at(-1).server_seq, has_more: true, messages };
    },
    evaluateCall: async () => ({ status: "importable", policy_revision: "0", local_security_revision: "0",
      projection: { body: "b", from_agent: "a", to_agent: "b", created_at: "2026-12-20T00:00:00.000000Z" } }),
    logApplyCall: async () => {},
    eventCall: async () => {},
    localMemberIdsCall: async () => ({ ids: new Set([memberId]), left: new Set(), names: new Map([[memberId, name]]) }),
    driverCall: async (operation, _cfg, input) => {
      state.driverOps.push(operation);
      if (operation === "capabilities") return [{ type: "sync_driver_capabilities",
        capabilities: ["stage1-sync", "stage1-resync", "stage2-read-state"] }];
      if (operation === "history-bound") {
        return [{ type: "sync_history_bound", transport_cursor: "20",
          held_low: state.marker === null ? null : String(state.marker), held_low_at: null,
          marker: state.marker === null ? null : String(state.marker) }];
      }
      if (operation === "read-prepare") { state.readPrepareCalls.push(input); return state.prepareAnswers?.length ? state.prepareAnswers.shift() : []; }
      if (operation === "read-apply") { state.readApplyCalls.push(input); return []; }
      if (operation === "apply") {
        const last = input.at(-1);
        if (last?.type === "sync_pull_cursor" && last.history_low !== undefined) {
          state.marker = Number(last.history_low);
        }
        return [{ type: "sync_apply_result" }];
      }
      throw new Error(`unexpected ${operation}`);
    },
    rosterDriverCall: async () => [{ type: "roster_sync_apply_outcome", status: "imported" }],
  };
  return { state, deps };
}

test("pull bootstrap in fetch mode walks back to this member's own read position, not just the snapshot start", async () => {
  const teamId = "018f3f7e-0000-7000-8000-000000000001";
  const serverId = "018f3f7e-0000-7000-8000-000000000002";
  const memberId = "018f3f7e-0000-7000-8000-000000000010";
  const blob = sealedRosterSnapshotBlob(teamId, "0", "20", [{ member_id: memberId, name: "agentA" }]);
  const { state, deps } = fetchGapWorld({ teamId, serverId, memberId, floor: 0, frontier: 15 });
  // A small page limit on purpose: the gap (16..20) fits in one page at the
  // default, and this test exists to prove the walk STOPS once it reaches
  // the read position rather than needing to -- it must take more than one
  // historyPage call to show that.
  await pullBootstrap({ team: "clone", "team-id": teamId, endpoint: "http://127.0.0.1:8787", sync: "fetch", limit: 3 }, {
    ...deps,
    publicSnapshotCall: async () => ({
      server_instance_id: serverId, team_id: teamId, team_name: "source",
      min_available_seq: "0", features: ["roster-snapshot"],
    }),
    requestPublicCall: async (_cfg, path) => {
      if (path === "/v1/roster-snapshot") return { sequence: "20", epoch: 0, blob };
      throw new Error(`unexpected public call ${path}`);
    },
  });
  // Covered down to the member's own read position (15): the page whose
  // `from` reaches 16 or below is the last one fetched -- walking any
  // further, all the way to the floor (0), would be needless.
  assert.ok(state.marker !== null && state.marker <= 15);
  assert.ok(state.messagePaths.length >= 2, "a small page limit must take more than one page to close this gap");
  // The member's own frontier travelled into local storage too (B2/B3's
  // read-apply), so a message already read before the wipe is not shown as
  // new once it is fetched back.
  const appliedFrontier = state.readApplyCalls.flat().find((r) => r.type === "sync_read_frontier");
  assert.equal(appliedFrontier?.server_seq, "15");
  // The real storage driver's read-apply refuses a member it was not told
  // about first (the member row must already be ACTIVE); read-prepare is
  // what makes it one, and it must name this member before any read-apply.
  assert.equal(state.readPrepareCalls.length, 1);
  assert.deepEqual(state.readPrepareCalls[0][0].members, [{ member_id: memberId, name: "agentA" }]);
});

const skippedAnswer = [{ type: "sync_read_skipped", reason: "changed" }];
async function bootstrapWithPrepareAnswers(answers) {
  const teamId = "018f3f7e-0000-7000-8000-000000000001";
  const serverId = "018f3f7e-0000-7000-8000-000000000002";
  const memberId = "018f3f7e-0000-7000-8000-000000000010";
  const blob = sealedRosterSnapshotBlob(teamId, "0", "20", [{ member_id: memberId, name: "agentA" }]);
  const { state, deps } = fetchGapWorld({ teamId, serverId, memberId, floor: 0, frontier: 15 });
  state.prepareAnswers = answers;
  const stderr = [];
  const originalWrite = process.stderr.write.bind(process.stderr);
  process.stderr.write = (text) => { stderr.push(String(text)); return true; };
  try {
    await pullBootstrap({ team: "clone", "team-id": teamId, endpoint: "http://127.0.0.1:8787", sync: "fetch", limit: 3 }, {
      ...deps,
      publicSnapshotCall: async () => ({ server_instance_id: serverId, team_id: teamId, team_name: "source",
        min_available_seq: "0", features: ["roster-snapshot"] }),
      requestPublicCall: async (_cfg, path) => {
        if (path === "/v1/roster-snapshot") return { sequence: "20", epoch: 0, blob };
        throw new Error(`unexpected public call ${path}`);
      },
    });
  } finally { process.stderr.write = originalWrite; }
  return { state, stderr: stderr.join("") };
}

test("the bootstrap read-position walk asks again when read-prepare answers skipped, and applies only after it settled", async () => {
  const { state } = await bootstrapWithPrepareAnswers([skippedAnswer]);
  assert.equal(state.readPrepareCalls.length, 2, "skipped once, then settled");
  assert.ok(state.readApplyCalls.length > 0, "the snapshot is applied once the members are written");
});

test("the bootstrap read-position walk never applies when read-prepare keeps answering skipped, and says so", async () => {
  const { state, stderr } = await bootstrapWithPrepareAnswers([skippedAnswer, skippedAnswer, skippedAnswer, skippedAnswer, skippedAnswer]);
  assert.equal(state.readPrepareCalls.length, 4, "bounded at four tries");
  assert.equal(state.readApplyCalls.length, 0, "nothing applied against members this call never wrote");
  assert.match(stderr, /would not settle/);
});

test("pull bootstrap in fetch mode says when this member's read position is below retention, and does not try to fetch below the floor", async () => {
  const teamId = "018f3f7e-0000-7000-8000-000000000001";
  const serverId = "018f3f7e-0000-7000-8000-000000000002";
  const memberId = "018f3f7e-0000-7000-8000-000000000010";
  const blob = sealedRosterSnapshotBlob(teamId, "0", "20", [{ member_id: memberId, name: "agentA" }]);
  // A real frontier (5) -- satisfying the read-state response's own floor
  // (0), as `validateReadStatePage` requires -- against a STALE, larger
  // floor from the earlier roster-snapshot fetch (15). Retention only grows
  // on a real server, so the snapshot's own floor can never legitimately
  // exceed what a later read-state call reports; this constructs the
  // inconsistent case on purpose, as a defence against a server that is
  // wrong or non-monotonic, not a case a correct server can produce. (A
  // member with no frontier at all is a DIFFERENT case -- see "no frontier"
  // below -- and no longer reaches this clamp at all: it never walks.)
  const { state, deps } = fetchGapWorld({ teamId, serverId, memberId, floor: 0, frontier: 5 });
  const stderr = [];
  const originalWrite = process.stderr.write.bind(process.stderr);
  process.stderr.write = (text) => { stderr.push(text); return true; };
  try {
    // A small page limit on purpose: the default (1000) would fetch this
    // whole 20-message history in one page, overshooting straight to the
    // real floor (0) before the clamp-to-15 stop can take effect at a page
    // boundary -- the same reason the first test above uses a small limit.
    await pullBootstrap({ team: "clone", "team-id": teamId, endpoint: "http://127.0.0.1:8787", sync: "fetch", limit: 2 }, {
      ...deps,
      publicSnapshotCall: async () => ({
        server_instance_id: serverId, team_id: teamId, team_name: "source",
        min_available_seq: "15", features: ["roster-snapshot"],
      }),
      requestPublicCall: async (_cfg, path) => {
        if (path === "/v1/roster-snapshot") return { sequence: "20", epoch: 0, blob };
        throw new Error(`unexpected public call ${path}`);
      },
    });
  } finally {
    process.stderr.write = originalWrite;
  }
  assert.ok(stderr.some((line) => line.includes("below what the server still retains")), stderr.join(""));
  // Clamped to the snapshot's stale floor (15): nothing below it was asked for.
  assert.ok(state.marker === null || state.marker >= 15);
  // The lowest message a page actually fetches is `after + 1`, not `after`
  // itself -- a page may still walk one page-worth past 15 before the stop
  // takes effect at a page boundary, but never past the floor (14 would be).
  assert.ok(state.messagePaths.every((path) => {
    const match = path.match(/after=(\d+)/);
    return !match || Number(match[1]) + 1 >= 15;
  }));
});

test("pull bootstrap in fetch mode never walks for a member not already in the pulled roster, even though the server synthesizes a floor frontier for it", async () => {
  const teamId = "018f3f7e-0000-7000-8000-000000000001";
  const serverId = "018f3f7e-0000-7000-8000-000000000002";
  const memberId = "018f3f7e-0000-7000-8000-000000000010";
  // The roster snapshot seeds a DIFFERENT member -- this install's own
  // member (`memberId`, via localMemberIdsCall) is NOT part of it, i.e. a
  // member this install created by its own join rather than one already in
  // the team's roster when it pulled. The real server cannot tell "never
  // read" from "read everything through the floor" in its own response (see
  // fetchGapWorld's synthesis comment) -- GREATEST(COALESCE(frontier,0),
  // floor) answers with the floor regardless -- so the stop here has to come
  // from this install's own knowledge of what it just pulled, not from the
  // wire. A member just created by join has nothing to have missed.
  const blob = sealedRosterSnapshotBlob(teamId, "0", "20",
    [{ member_id: "018f3f7e-0000-7000-8000-00000000009a", name: "someoneElse" }]);
  const { state, deps } = fetchGapWorld({ teamId, serverId, memberId, floor: 0, frontier: null });
  await pullBootstrap({ team: "clone", "team-id": teamId, endpoint: "http://127.0.0.1:8787", sync: "fetch" }, {
    ...deps,
    publicSnapshotCall: async () => ({
      server_instance_id: serverId, team_id: teamId, team_name: "source",
      min_available_seq: "0", features: ["roster-snapshot"],
    }),
    requestPublicCall: async (_cfg, path) => {
      if (path === "/v1/roster-snapshot") return { sequence: "20", epoch: 0, blob };
      throw new Error(`unexpected public call ${path}`);
    },
  });
  assert.equal(state.messagePaths.length, 0,
    "no history page was fetched for a member not already in the pulled roster");
});

test("pull bootstrap in fetch mode walks for a member already in the pulled roster even when the server only synthesizes its frontier at the floor", async () => {
  const teamId = "018f3f7e-0000-7000-8000-000000000001";
  const serverId = "018f3f7e-0000-7000-8000-000000000002";
  const memberId = "018f3f7e-0000-7000-8000-000000000010";
  // This member IS part of the roster the snapshot just seeded -- already
  // in the team's roster when this install pulled it -- so its frontier is
  // trusted even though the server has no real read_frontiers row for it
  // and only synthesizes one at the floor (0). This is the case review item
  // #1 exists to catch: treating a synthesized floor as "nothing to walk
  // for" here would silently skip a real gap the same way the original bug
  // did.
  const blob = sealedRosterSnapshotBlob(teamId, "0", "20", [{ member_id: memberId, name: "agentA" }]);
  const { state, deps } = fetchGapWorld({ teamId, serverId, memberId, floor: 0, frontier: null });
  await pullBootstrap({ team: "clone", "team-id": teamId, endpoint: "http://127.0.0.1:8787", sync: "fetch", limit: 3 }, {
    ...deps,
    publicSnapshotCall: async () => ({
      server_instance_id: serverId, team_id: teamId, team_name: "source",
      min_available_seq: "0", features: ["roster-snapshot"],
    }),
    requestPublicCall: async (_cfg, path) => {
      if (path === "/v1/roster-snapshot") return { sequence: "20", epoch: 0, blob };
      throw new Error(`unexpected public call ${path}`);
    },
  });
  assert.ok(state.messagePaths.length > 0,
    "a seeded member's synthesized floor frontier must still trigger the walk");
});

test("pull bootstrap in fetch mode asks for an unlisted (post-registration) member's own read state, and applies its frontier and exact reads", async () => {
  const teamId = "018f3f7e-0000-7000-8000-000000000001";
  const serverId = "018f3f7e-0000-7000-8000-000000000002";
  const memberId = "018f3f7e-0000-7000-8000-000000000010";
  const blob = sealedRosterSnapshotBlob(teamId, "0", "20", [{ member_id: memberId, name: "agentB" }]);
  // This member joined after the team registered with the server: it has no
  // row in /v1/members (`listed: false`), and only answers when the caller
  // negotiates `include_unlisted_members` the way `readStateCycle` already
  // does. Without that negotiation this install's own member looks exactly
  // like a member with no frontier at all -- the "no walk" case above -- even
  // though the server does have the answer and would give it if asked right.
  const { state, deps } = fetchGapWorld({ teamId, serverId, memberId, floor: 0, frontier: 12, listed: false,
    name: "agentB" });
  await pullBootstrap({ team: "clone", "team-id": teamId, endpoint: "http://127.0.0.1:8787", sync: "fetch", limit: 3 }, {
    ...deps,
    publicSnapshotCall: async () => ({
      server_instance_id: serverId, team_id: teamId, team_name: "source",
      min_available_seq: "0", features: ["roster-snapshot"],
    }),
    requestPublicCall: async (_cfg, path) => {
      if (path === "/v1/roster-snapshot") return { sequence: "20", epoch: 0, blob };
      throw new Error(`unexpected public call ${path}`);
    },
  });
  assert.ok(state.readStateRequests.length > 0 &&
    state.readStateRequests.every((body) => body.include_unlisted_members === true),
    "every read-state request must negotiate include_unlisted_members for an unlisted member");
  const appliedFrontier = state.readApplyCalls.flat().find((r) => r.type === "sync_read_frontier");
  assert.equal(appliedFrontier?.server_seq, "12");
  // Covered down to this member's own read position (12), not the floor (0).
  assert.ok(state.marker !== null && state.marker <= 12);
});

test("pull bootstrap in fetch mode bounds the gap-closing walk by page count, and says incomplete rather than hang", async () => {
  const teamId = "018f3f7e-0000-7000-8000-000000000001";
  const serverId = "018f3f7e-0000-7000-8000-000000000002";
  const memberId = "018f3f7e-0000-7000-8000-000000000010";
  const blob = sealedRosterSnapshotBlob(teamId, "0", "20", [{ member_id: memberId, name: "agentA" }]);
  const { deps } = fetchGapWorld({ teamId, serverId, memberId, floor: 0, frontier: 0 });
  // A server that always reports more to fetch and never lets the walk
  // reach the read position (or the floor): an unbounded walk would run
  // forever. `historyPageCall` is overridden directly so the test does not
  // depend on the mock's own page arithmetic to manufacture that -- it just
  // asserts the bound this function owns, by counting how many times it is
  // called.
  let historyPageCalls = 0;
  const stderr = [];
  const originalWrite = process.stderr.write.bind(process.stderr);
  process.stderr.write = (text) => { stderr.push(text); return true; };
  try {
    await pullBootstrap({ team: "clone", "team-id": teamId, endpoint: "http://127.0.0.1:8787", sync: "fetch" }, {
      ...deps,
      historyPageCall: async () => { historyPageCalls += 1; return { outcome: "fetched", from: "999999", more: true }; },
      publicSnapshotCall: async () => ({
        server_instance_id: serverId, team_id: teamId, team_name: "source",
        min_available_seq: "0", features: ["roster-snapshot"],
      }),
      requestPublicCall: async (_cfg, path) => {
        if (path === "/v1/roster-snapshot") return { sequence: "20", epoch: 0, blob };
        throw new Error(`unexpected public call ${path}`);
      },
    });
  } finally {
    process.stderr.write = originalWrite;
  }
  assert.ok(stderr.some((line) => line.includes("bounded number of pages")), stderr.join(""));
  assert.equal(historyPageCalls, 20, `expected exactly the 20-page bound, got ${historyPageCalls}`);
});

test("pull bootstrap in fetch mode treats an incomplete read-state stream as a visible failure, not a silent 'nothing to walk for'", async () => {
  const teamId = "018f3f7e-0000-7000-8000-000000000001";
  const serverId = "018f3f7e-0000-7000-8000-000000000002";
  const memberId = "018f3f7e-0000-7000-8000-000000000010";
  const blob = sealedRosterSnapshotBlob(teamId, "0", "20", [{ member_id: memberId, name: "agentA" }]);
  const { deps } = fetchGapWorld({ teamId, serverId, memberId, floor: 0, frontier: 5 });
  // Every member already in the pulled roster must be answered: a server
  // that silently omits one -- here, by answering with ZERO items even
  // though this member is listed and seeded -- must not be read as "no
  // frontier, no walk" (that reading is only for a member genuinely outside
  // the pulled roster). It must stop the lookup outright, visibly, so the
  // from-now cursor is kept rather than a real gap being missed quietly.
  const stderr = [];
  const originalWrite = process.stderr.write.bind(process.stderr);
  process.stderr.write = (text) => { stderr.push(text); return true; };
  try {
    await pullBootstrap({ team: "clone", "team-id": teamId, endpoint: "http://127.0.0.1:8787", sync: "fetch" }, {
      ...deps,
      requestCall: async (_cfg, path, init) => {
        if (path === "/v1/read-state/sync") {
          return { server_instance_id: serverId, team_id: teamId, protocol_version: 1,
            min_available_seq: "0", current_seq: "20", items: [], has_more: false, next_page_after: null };
        }
        return deps.requestCall(_cfg, path, init);
      },
      publicSnapshotCall: async () => ({
        server_instance_id: serverId, team_id: teamId, team_name: "source",
        min_available_seq: "0", features: ["roster-snapshot"],
      }),
      requestPublicCall: async (_cfg, path) => {
        if (path === "/v1/roster-snapshot") return { sequence: "20", epoch: 0, blob };
        throw new Error(`unexpected public call ${path}`);
      },
    });
  } finally {
    process.stderr.write = originalWrite;
  }
  assert.ok(stderr.some((line) => line.includes("could not check this member's read position") &&
    line.includes("omitted a member frontier")), stderr.join(""));
});

test("pull bootstrap in fetch mode recovers a walkable member's gap on an older server that lists a non-walkable member too", async () => {
  const teamId = "018f3f7e-0000-7000-8000-000000000001";
  const serverId = "018f3f7e-0000-7000-8000-000000000002";
  const memberId = "018f3f7e-0000-7000-8000-000000000010";
  const otherId = "018f3f7e-0000-7000-8000-000000000011";
  // Only `memberId` is in the pulled roster (seeded) and is this install's
  // own local member -- `otherId` is listed on the server (a departed
  // member, or one outside the pulled snapshot) but not walkable here.
  // Without `unlisted-member-read-state`, the server answers for every
  // LISTED member regardless of which ones this lookup cares about, so the
  // stream legitimately carries a frontier for `otherId` too. The
  // completeness check must not read that as "incomplete" just because the
  // stream is bigger than the walkable set -- it must still recover the
  // gap for the member it IS walkable for.
  const blob = sealedRosterSnapshotBlob(teamId, "0", "20", [{ member_id: memberId, name: "agentA" }]);
  const { state, deps } = fetchGapWorld({
    teamId, serverId, memberId, floor: 0, frontier: 5,
    features: ["roster-snapshot"], // no unlisted-member-read-state: an older server
  });
  await pullBootstrap({ team: "clone", "team-id": teamId, endpoint: "http://127.0.0.1:8787", sync: "fetch" }, {
    ...deps,
    requestCall: async (_cfg, path, init) => {
      if (path === "/v1/members") {
        return { server_instance_id: serverId, team_id: teamId, protocol_version: 1,
          min_available_seq: "0", members_revision: "1",
          members: [{ member_id: memberId, name: "agentA", registrations: [] },
            { member_id: otherId, name: "agentB", registrations: [] }] };
      }
      if (path === "/v1/read-state/sync") {
        return { server_instance_id: serverId, team_id: teamId, protocol_version: 1,
          min_available_seq: "0", current_seq: "20",
          items: [{ kind: "frontier", member_id: memberId, server_seq: "5" },
            { kind: "frontier", member_id: otherId, server_seq: "8" }],
          has_more: false, next_page_after: null };
      }
      return deps.requestCall(_cfg, path, init);
    },
    publicSnapshotCall: async () => ({
      server_instance_id: serverId, team_id: teamId, team_name: "source",
      min_available_seq: "0", features: ["roster-snapshot"],
    }),
    requestPublicCall: async (_cfg, path) => {
      if (path === "/v1/roster-snapshot") return { sequence: "20", epoch: 0, blob };
      throw new Error(`unexpected public call ${path}`);
    },
  });
  assert.ok(state.messagePaths.length > 0,
    "the walkable member's own gap (frontier 5, from-now 20) must still be recovered");
});

test("pull bootstrap in fetch mode starts from now on the snapshot's own sequence when the team's key is not installed yet, without replaying anything", async () => {
  const teamId = "018f3f7e-0000-7000-8000-000000000001";
  const serverId = "018f3f7e-0000-7000-8000-000000000002";
  // A sealed (age-v1) roster snapshot this install has no identity for yet --
  // the team keeps its own key (connected with --e2ee), handed over later by
  // hand through `unlock`, not available at pull time. `openAge` reports that
  // distinctly as the `pending_key` cipher state, before ever touching the
  // blob's real (here, unused) ciphertext -- this is what the fix keys off of.
  // `sequence` and `epoch` travel outside the sealed envelope, so they are
  // read in the clear regardless.
  const envelope = { v: 1, cipher: "age-v1", key_id: "team-key-1", blob: "unused" };
  const blob = Buffer.from(JSON.stringify(envelope), "utf8").toString("base64");
  const messagePaths = [];
  await pullBootstrap({ team: "clone", "team-id": teamId, endpoint: "http://127.0.0.1:8787", sync: "fetch" }, {
    publicSnapshotCall: async () => ({
      server_instance_id: serverId, team_id: teamId, team_name: "source",
      min_available_seq: "0", features: ["roster-snapshot"],
    }),
    requestPublicCall: async (_cfg, path) => {
      if (path === "/v1/roster-snapshot") return { sequence: "20", epoch: 0, blob };
      messagePaths.push(path);
      throw new Error(`unexpected message fetch ${path}`);
    },
    driverCall: async (operation) => {
      if (operation === "capabilities") return [{ type: "sync_driver_capabilities", capabilities: [] }];
      if (operation === "apply") return [{ type: "sync_apply_result" }];
      throw new Error(`unexpected driver call ${operation}`);
    },
    rosterDriverCall: async () => { throw new Error("the roster must not be written without the key"); },
    localMemberIdsCall: async () => null,
    evaluateCall: async () => { throw new Error("no message may be evaluated: nothing should be fetched"); },
    eventCall: async () => {},
  });
  assert.equal(messagePaths.length, 0, "no message page was fetched before the key is available");
});

// `unlockCatchUp` is the other half of the fix above: once `unlock` has
// imported the key, it brings in the roster `pullBootstrap` could not read
// and closes this member's own read gap -- without replaying any page
// beyond it. Unlike the `pending_key` test above, the key really is
// installed here, so opening the snapshot goes all the way through real
// age decryption (not stubbed), the same way "a fresh age-v1 connect"
// above seals one.
test("unlock catch-up seeds the roster from a real sealed snapshot and closes this member's read gap, without replaying past it", async (t) => {
  if (!realAgeAvailable()) {
    t.skip("age is not on PATH and AGMSG_AGE_BIN is not set");
    return;
  }
  const teamId = "018f3f7e-0000-7000-8000-000000000001";
  const keyId = "epoch-initial";
  const recipient = "age1ykvctct4aklx4f4mnjd8rmzqs7p2le9ufg4faydljsk5mvcy0pls27mu64";
  const identity = "AGE-SECRET-KEY-14Z7XMNPZTPEMMM6DG2FSKEH042L7UMU79T645GAQJKU2LLJGPM2S7GWNLQ";
  const alice = { member_id: "018f3f7e-0000-7000-8000-000000000010", name: "alice" };
  const blob = sealRosterSnapshot({
    teamId, epoch: "0", sequence: "20", cipher: "age-v1", keyId, recipients: [recipient],
    maxBlobBytes: 1_048_576, protocolVersion: 1,
    projection: { kind: "roster_snapshot", epoch: "0", sequence: "20", members: [alice] },
  });
  const root = await mkdtemp(join(tmpdir(), "agmsg-unlock-catch-up-"));
  const identityPath = join(root, "identity");
  await writeFile(identityPath, `${identity}\n`, { mode: 0o600 });
  try {
    const unlockedConfig = { ...config, remote_team_id: teamId, age_v1: {
      identity_files: { [keyId]: identityPath },
      epoch_snapshots: [{ history: [{ epoch_revision: "0", effective_from_seq: "1",
        cipher: "age-v1", key_id: keyId, recipients: [recipient] }] }],
    } };
    const rosterInputs = [];
    const committedReadPositionArgs = [];
    const fetchDownCalls = [];
    const result = await unlockCatchUp(unlockedConfig, {
      publicCall: async (_cfg, path) => {
        assert.equal(path, "/v1/roster-snapshot");
        return { sequence: "20", epoch: 0, blob };
      },
      rosterDriverCall: async (operation, _cfg, input) => {
        rosterInputs.push({ operation, input });
        return [{ type: "roster_sync_apply_outcome", status: "imported" }];
      },
      localMemberIdsCall: async () => ({
        ids: new Set([alice.member_id]), left: new Set(), names: new Map([[alice.member_id, "alice"]]),
      }),
      committedReadPositionCall: async (_cfg, memberIds, _known, seededMemberIds) => {
        committedReadPositionArgs.push({ memberIds: new Set(memberIds), seededMemberIds: new Set(seededMemberIds) });
        return 15n;
      },
      fetchDownToReadPositionCall: async (_cfg, readPosition) => { fetchDownCalls.push(readPosition); return { complete: true }; },
      driverCall: async (operation) => {
        if (operation === "history-bound") {
          return [{ type: "sync_history_bound", transport_cursor: "20", held_low: null, marker: null }];
        }
        throw new Error(`unexpected driver call ${operation}`);
      },
      requestCall: async (_cfg, path) => {
        assert.equal(path, "/v1/capabilities");
        return { min_available_seq: "0" };
      },
      eventCall: async () => {},
    });
    assert.equal(rosterInputs.length, 1);
    const seedCall = rosterInputs[0].input.filter((record) => record.type === "sync_pull_message");
    assert.equal(seedCall.length, 1, "the real decrypted member was seeded");
    assert.equal(seedCall[0].projection.member_id, alice.member_id);
    assert.equal(committedReadPositionArgs.length, 1);
    assert.ok(committedReadPositionArgs[0].memberIds.has(alice.member_id),
      "the newly seeded member is among the members this member's read position is checked against");
    assert.ok(committedReadPositionArgs[0].seededMemberIds.has(alice.member_id),
      "the newly seeded member is walkable");
    assert.deepEqual(fetchDownCalls, [15n], "the gap down to the read position is closed, once");
    assert.equal(result.roster_seeded, true);
    assert.equal(result.read_position, "15");
  } finally {
    await rm(root, { recursive: true });
  }
});

test("unlock catch-up does not replay anything when this member is already caught up to its own cursor", async (t) => {
  if (!realAgeAvailable()) {
    t.skip("age is not on PATH and AGMSG_AGE_BIN is not set");
    return;
  }
  const teamId = "018f3f7e-0000-7000-8000-000000000001";
  const keyId = "epoch-initial";
  const recipient = "age1ykvctct4aklx4f4mnjd8rmzqs7p2le9ufg4faydljsk5mvcy0pls27mu64";
  const identity = "AGE-SECRET-KEY-14Z7XMNPZTPEMMM6DG2FSKEH042L7UMU79T645GAQJKU2LLJGPM2S7GWNLQ";
  const alice = { member_id: "018f3f7e-0000-7000-8000-000000000010", name: "alice" };
  const blob = sealRosterSnapshot({
    teamId, epoch: "0", sequence: "20", cipher: "age-v1", keyId, recipients: [recipient],
    maxBlobBytes: 1_048_576, protocolVersion: 1,
    projection: { kind: "roster_snapshot", epoch: "0", sequence: "20", members: [alice] },
  });
  const root = await mkdtemp(join(tmpdir(), "agmsg-unlock-catch-up-caught-up-"));
  const identityPath = join(root, "identity");
  await writeFile(identityPath, `${identity}\n`, { mode: 0o600 });
  try {
    const unlockedConfig = { ...config, remote_team_id: teamId, age_v1: {
      identity_files: { [keyId]: identityPath },
      epoch_snapshots: [{ history: [{ epoch_revision: "0", effective_from_seq: "1",
        cipher: "age-v1", key_id: keyId, recipients: [recipient] }] }],
    } };
    const fetchDownCalls = [];
    const result = await unlockCatchUp(unlockedConfig, {
      publicCall: async () => ({ sequence: "20", epoch: 0, blob }),
      rosterDriverCall: async () => [{ type: "roster_sync_apply_outcome", status: "imported" }],
      localMemberIdsCall: async () => ({
        ids: new Set([alice.member_id]), left: new Set(), names: new Map([[alice.member_id, "alice"]]),
      }),
      // Already at the cursor the next line reports as this install's own --
      // nothing to walk back for.
      committedReadPositionCall: async () => 20n,
      fetchDownToReadPositionCall: async (_cfg, readPosition) => { fetchDownCalls.push(readPosition); return { complete: true }; },
      driverCall: async (operation) => {
        if (operation === "history-bound") {
          return [{ type: "sync_history_bound", transport_cursor: "20", held_low: null, marker: null }];
        }
        throw new Error(`unexpected driver call ${operation}`);
      },
      requestCall: async () => ({ min_available_seq: "0" }),
      eventCall: async () => {},
    });
    assert.deepEqual(fetchDownCalls, [], "already caught up: no page is fetched");
    assert.equal(result.read_position, "20");
  } finally {
    await rm(root, { recursive: true });
  }
});

test("unlock catch-up seeds the roster but throws, keeping the catch-up owed, when the read-position check itself fails", async (t) => {
  const root = await mkdtemp(join(tmpdir(), "agmsg-unlock-catch-up-incomplete-"));
  try {
    if (!realAgeAvailable()) { t.skip("age is not on PATH and AGMSG_AGE_BIN is not set"); return; }
    const identity = "AGE-SECRET-KEY-14Z7XMNPZTPEMMM6DG2FSKEH042L7UMU79T645GAQJKU2LLJGPM2S7GWNLQ";
    const recipient = "age1ykvctct4aklx4f4mnjd8rmzqs7p2le9ufg4faydljsk5mvcy0pls27mu64";
    const identityPath = join(root, "identity.key");
    await writeFile(identityPath, `${identity}\n`, { mode: 0o600 });
    const teamId = "018f3f7e-5555-7000-8000-000000000001";
    const keyId = "018f3f7e-5555-7000-8000-000000000002";
    const alice = { member_id: "018f3f7e-5555-7000-8000-000000000010", name: "alice" };
    const blob = sealRosterSnapshot({
      teamId, epoch: "0", sequence: "20", cipher: "age-v1", keyId, recipients: [recipient],
      maxBlobBytes: 1048576, protocolVersion: 1,
      projection: { kind: "roster_snapshot", epoch: "0", sequence: "20", members: [alice] },
    });
    const unlockedConfig = { ...config, remote_team_id: teamId, age_v1: {
      identity_files: { [keyId]: identityPath },
      epoch_snapshots: [{ history: [{ epoch_revision: "0", effective_from_seq: "1",
        cipher: "age-v1", key_id: keyId, recipients: [recipient] }] }],
    } };
    let rosterApplied = false;
    await assert.rejects(
      () => unlockCatchUp(unlockedConfig, {
        publicCall: async () => ({ sequence: "20", epoch: 0, blob }),
        rosterDriverCall: async () => {
          rosterApplied = true;
          return [{ type: "roster_sync_apply_outcome", status: "imported" }];
        },
        localMemberIdsCall: async () => ({
          ids: new Set([alice.member_id]), left: new Set(), names: new Map([[alice.member_id, "alice"]]),
        }),
        committedReadPositionCall: async () => { throw new Error("read-state outage"); },
        fetchDownToReadPositionCall: async () => { throw new Error("must not be called"); },
        driverCall: async () => { throw new Error("must not be called"); },
        requestCall: async () => { throw new Error("must not be called"); },
        eventCall: async () => {},
      }),
      /could not be fully brought in/,
      "a caught read-position failure must not be reported as a completed catch-up",
    );
    assert.equal(rosterApplied, true, "the roster half still seeds even though the read-position half failed");
  } finally {
    await rm(root, { recursive: true });
  }
});

test("unlock catch-up seeds the roster but throws, keeping the catch-up owed, when the gap walk is incomplete", async (t) => {
  const root = await mkdtemp(join(tmpdir(), "agmsg-unlock-catch-up-gap-incomplete-"));
  try {
    if (!realAgeAvailable()) { t.skip("age is not on PATH and AGMSG_AGE_BIN is not set"); return; }
    const identity = "AGE-SECRET-KEY-14Z7XMNPZTPEMMM6DG2FSKEH042L7UMU79T645GAQJKU2LLJGPM2S7GWNLQ";
    const recipient = "age1ykvctct4aklx4f4mnjd8rmzqs7p2le9ufg4faydljsk5mvcy0pls27mu64";
    const identityPath = join(root, "identity.key");
    await writeFile(identityPath, `${identity}\n`, { mode: 0o600 });
    const teamId = "018f3f7e-6666-7000-8000-000000000001";
    const keyId = "018f3f7e-6666-7000-8000-000000000002";
    const alice = { member_id: "018f3f7e-6666-7000-8000-000000000010", name: "alice" };
    const blob = sealRosterSnapshot({
      teamId, epoch: "0", sequence: "20", cipher: "age-v1", keyId, recipients: [recipient],
      maxBlobBytes: 1048576, protocolVersion: 1,
      projection: { kind: "roster_snapshot", epoch: "0", sequence: "20", members: [alice] },
    });
    const unlockedConfig = { ...config, remote_team_id: teamId, age_v1: {
      identity_files: { [keyId]: identityPath },
      epoch_snapshots: [{ history: [{ epoch_revision: "0", effective_from_seq: "1",
        cipher: "age-v1", key_id: keyId, recipients: [recipient] }] }],
    } };
    await assert.rejects(
      () => unlockCatchUp(unlockedConfig, {
        publicCall: async () => ({ sequence: "20", epoch: 0, blob }),
        rosterDriverCall: async () => [{ type: "roster_sync_apply_outcome", status: "imported" }],
        localMemberIdsCall: async () => ({
          ids: new Set([alice.member_id]), left: new Set(), names: new Map([[alice.member_id, "alice"]]),
        }),
        committedReadPositionCall: async () => 15n,
        // Looks like it ran, but says the walk did not reach the read position --
        // the shape a bounded-pages or a caught page-fetch error returns.
        fetchDownToReadPositionCall: async () => ({ complete: false }),
        driverCall: async (operation) => {
          if (operation === "history-bound") {
            return [{ type: "sync_history_bound", transport_cursor: "20", held_low: null, marker: null }];
          }
          throw new Error(`unexpected driver call ${operation}`);
        },
        requestCall: async () => ({ min_available_seq: "0" }),
        eventCall: async () => {},
      }),
      /could not be fully brought in/,
      "an incomplete gap walk must not be reported as a completed catch-up",
    );
  } finally {
    await rm(root, { recursive: true });
  }
});

test("pull bootstrap seeds from a roster snapshot even when retention has cut the mutation that is already in it", async () => {
  // min_available_seq "6" is AFTER the snapshot's own sequence "5" -- the
  // server has already dropped everything at or before 5, so a plain replay
  // starting at min_available_seq could never see the roster state the
  // snapshot captures. This is the case the feature exists for.
  const teamId = "018f3f7e-0000-7000-8000-000000000001";
  const serverId = "018f3f7e-0000-7000-8000-000000000002";
  const alice = { member_id: "018f3f7e-0000-7000-8000-000000000010", name: "alice" };
  const blob = sealedRosterSnapshotBlob(teamId, "0", "5", [alice]);
  const rosterInputs = [];
  await pullBootstrap({ team: "clone", "team-id": teamId, endpoint: "http://127.0.0.1:8787" }, {
    publicSnapshotCall: async () => ({
      server_instance_id: serverId, team_id: teamId, team_name: "source",
      min_available_seq: "6", features: ["roster-snapshot"],
    }),
    requestPublicCall: async (_config, path) => {
      if (path === "/v1/roster-snapshot") return { sequence: "5", epoch: 0, blob };
      return { messages: [], next_after: "6", has_more: false };
    },
    evaluateCall: async () => { throw new Error("no message to evaluate in this test"); },
    driverCall: async () => [{ type: "sync_apply_result" }],
    rosterDriverCall: async (operation, _config, input) => {
      rosterInputs.push(input);
      return [{ type: "roster_sync_apply_outcome", status: "imported" }];
    },
    eventCall: async () => {},
  });
  assert.equal(rosterInputs.length, 1);
  const seedCall = rosterInputs[0].filter((record) => record.type === "sync_pull_message");
  assert.equal(seedCall.length, 1);
  assert.equal(seedCall[0].projection.member_id, alice.member_id);
});

test("pull bootstrap rejects rather than silently replaying when a listed roster snapshot cannot be read and retention has cut the history", async () => {
  const teamId = "018f3f7e-0000-7000-8000-000000000001";
  const serverId = "018f3f7e-0000-7000-8000-000000000002";
  await assert.rejects(pullBootstrap(
    { team: "clone", "team-id": teamId, endpoint: "http://127.0.0.1:8787" }, {
      publicSnapshotCall: async () => ({
        server_instance_id: serverId, team_id: teamId, team_name: "source",
        // Retention has moved past sequence 1, so a plain replay from here
        // could never reconstruct the roster this snapshot would have --
        // case (b): stop before writing anything.
        min_available_seq: "10", features: ["roster-snapshot"],
      }),
      requestPublicCall: async (_config, path) => {
        if (path === "/v1/roster-snapshot") throw new Error("HTTP 503 unavailable");
        throw new Error("must not fetch messages before the snapshot read is resolved");
      },
      rosterDriverCall: async () => { throw new Error("must not seed on a failed read"); },
      eventCall: async () => {},
    },
  ), /snapshot could not be read or verified.*retention has already cut.*Rerun: bash .*remote\.sh. pull --endpoint/su);
});

test("pull bootstrap rejects rather than silently replaying when a listed roster snapshot does not open and retention has cut the history", async () => {
  const teamId = "018f3f7e-0000-7000-8000-000000000001";
  const serverId = "018f3f7e-0000-7000-8000-000000000002";
  await assert.rejects(pullBootstrap(
    { team: "clone", "team-id": teamId, endpoint: "http://127.0.0.1:8787" }, {
      publicSnapshotCall: async () => ({
        server_instance_id: serverId, team_id: teamId, team_name: "source",
        min_available_seq: "10", features: ["roster-snapshot"],
      }),
      requestPublicCall: async (_config, path) => {
        if (path === "/v1/roster-snapshot") return { sequence: "5", epoch: 0, blob: "not-canonical-base64!!" };
        throw new Error("must not fetch messages before the snapshot open is resolved");
      },
      rosterDriverCall: async () => { throw new Error("must not seed on a failed open"); },
      eventCall: async () => {},
    },
  ), /snapshot could not be read or verified.*retention has already cut.*Rerun: bash .*remote\.sh. pull --endpoint/su);
});

test("pull bootstrap warns and falls back to full replay when a snapshot read fails but the full history is still on the server", async () => {
  const teamId = "018f3f7e-0000-7000-8000-000000000001";
  const serverId = "018f3f7e-0000-7000-8000-000000000002";
  const originalWrite = process.stderr.write;
  let warned = "";
  const events = [];
  process.stderr.write = (chunk) => { warned += chunk; return true; };
  try {
    const result = await pullBootstrap(
      { team: "clone", "team-id": teamId, endpoint: "http://127.0.0.1:8787" }, {
        publicSnapshotCall: async () => ({
          server_instance_id: serverId, team_id: teamId, team_name: "source",
          // min_available_seq "0" -- nothing has ever been retention-cut, so
          // the replay below reconstructs the roster correctly on its own.
          min_available_seq: "0", features: ["roster-snapshot"],
        }),
        requestPublicCall: async (_config, path) => {
          if (path === "/v1/roster-snapshot") throw new Error("HTTP 503 unavailable");
          return { messages: [], next_after: "0", has_more: false };
        },
        rosterDriverCall: async () => { throw new Error("must not seed when the read failed"); },
        driverCall: async () => [{ type: "sync_apply_result" }],
        eventCall: async (name, fields) => { events.push([name, fields]); },
      },
    );
    assert.equal(result.imported, 0);
  } finally {
    process.stderr.write = originalWrite;
  }
  assert.match(warned, /roster snapshot could not be read or verified/u);
  assert.match(warned, /full roster history is still on the server/u);
  // The log keeps its record too, and makes no claim about a key: the field is left out.
  const unread = events.find(([name]) => name === "pull.bootstrap.roster_snapshot_unread");
  assert.ok(unread, "the unreadable snapshot is recorded in the log");
  assert.equal("key_here" in unread[1], false);
  assert.equal(unread[1].reason, "HTTP 503 unavailable");
  assert.equal(unread[1].replaying_history, true);
});

test("pull bootstrap prints nothing about the roster snapshot when this computer simply has no key yet, and still records it and replays the history", async () => {
  const teamId = "018f3f7e-0000-7000-8000-000000000001";
  const serverId = "018f3f7e-0000-7000-8000-000000000002";
  // A sealed snapshot this install has no identity for: openAge reports `pending_key` with
  // "age identity is not installed" before it touches the ciphertext. The key arrives with the
  // approval this pull is about to ask for, so this is the ordinary first pull, not a fault.
  const envelope = { v: 1, cipher: "age-v1", key_id: "team-key-1", blob: "unused" };
  const blob = Buffer.from(JSON.stringify(envelope), "utf8").toString("base64");
  const originalWrite = process.stderr.write;
  let written = "";
  const events = [];
  process.stderr.write = (chunk) => { written += chunk; return true; };
  let result;
  try {
    result = await pullBootstrap(
      { team: "clone", "team-id": teamId, endpoint: "http://127.0.0.1:8787" }, {
        publicSnapshotCall: async () => ({
          server_instance_id: serverId, team_id: teamId, team_name: "source",
          min_available_seq: "0", features: ["roster-snapshot"],
        }),
        requestPublicCall: async (_config, path) => {
          if (path === "/v1/roster-snapshot") return { sequence: "20", epoch: 0, blob };
          return { messages: [], next_after: "0", has_more: false };
        },
        rosterDriverCall: async () => { throw new Error("the roster must not be written without the key"); },
        driverCall: async () => [{ type: "sync_apply_result" }],
        eventCall: async (name, fields) => { events.push([name, fields]); },
      },
    );
  } finally {
    process.stderr.write = originalWrite;
  }
  assert.equal(result.imported, 0);
  assert.doesNotMatch(written, /roster snapshot/u);
  assert.doesNotMatch(written, /age identity/u);
  const unread = events.find(([name]) => name === "pull.bootstrap.roster_snapshot_unread");
  assert.ok(unread, "the log keeps its record");
  assert.equal(unread[1].key_here, false);
  assert.equal(unread[1].reason, "age identity is not installed");
  assert.equal(unread[1].replaying_history, true);
});

test("pull bootstrap stops, not warns, when min_available_seq is 1 -- the row at sequence 1 is already gone, not merely a floor", async () => {
  // The server's retention deletes every row with team_seq <= through and
  // THEN stores min_available_seq = through, so a floor of "1" already
  // means the row at sequence 1 is gone -- not "replay starts at 1 and
  // reaches everything", the way "<= 1" would wrongly treat it. Only "0"
  // (through has never moved) means nothing has ever been cut.
  const teamId = "018f3f7e-0000-7000-8000-000000000001";
  const serverId = "018f3f7e-0000-7000-8000-000000000002";
  await assert.rejects(pullBootstrap(
    { team: "clone", "team-id": teamId, endpoint: "http://127.0.0.1:8787" }, {
      publicSnapshotCall: async () => ({
        server_instance_id: serverId, team_id: teamId, team_name: "source",
        min_available_seq: "1", features: ["roster-snapshot"],
      }),
      requestPublicCall: async (_config, path) => {
        if (path === "/v1/roster-snapshot") throw new Error("HTTP 503 unavailable");
        throw new Error("must not fetch messages before the stop is resolved");
      },
      rosterDriverCall: async () => { throw new Error("must not seed on a failed read"); },
      eventCall: async () => {},
    },
  ), /snapshot could not be read or verified.*retention has already cut.*Rerun: bash .*remote\.sh. pull --endpoint/su);
});

test("pull bootstrap seeds the identical records on a retried bootstrap, not just the identical mutation_id", async () => {
  // roster-sync.mjs's own apply() compares a mutation_id's full projection
  // content across attempts and throws "roster mutation id maps to
  // different content" the moment anything -- including occurred_at --
  // differs from what an earlier attempt already journaled. A seed built
  // from wall-clock time would make every retry fail this way.
  const teamId = "018f3f7e-0000-7000-8000-000000000001";
  const serverId = "018f3f7e-0000-7000-8000-000000000002";
  const member = { member_id: "018f3f7e-0000-7000-8000-000000000010", name: "alice" };
  const blob = sealedRosterSnapshotBlob(teamId, "0", "5", [member]);
  const captured = [];
  const run = () => pullBootstrap(
    { team: "clone", "team-id": teamId, endpoint: "http://127.0.0.1:8787" }, {
      publicSnapshotCall: async () => ({
        server_instance_id: serverId, team_id: teamId, team_name: "source",
        min_available_seq: "0", features: ["roster-snapshot"],
      }),
      requestPublicCall: async (_config, path) => {
        if (path === "/v1/roster-snapshot") return { sequence: "5", epoch: 0, blob };
        return { messages: [], next_after: "0", has_more: false };
      },
      rosterDriverCall: async (_operation, _config, input) => {
        captured.push(input);
        return [{ type: "roster_sync_apply_outcome", status: "imported" }];
      },
      driverCall: async () => [{ type: "sync_apply_result" }],
      eventCall: async () => {},
    },
  );
  await run();
  // A real retry does not land in the same millisecond; wait long enough
  // that a wall-clock-derived record would actually differ, so this test
  // cannot pass by accident on two calls fast enough to share a timestamp.
  await new Promise((resolve) => setTimeout(resolve, 20));
  await run();
  assert.equal(captured.length, 2);
  assert.deepEqual(captured[0], captured[1]);
});

test("pull bootstrap distinguishes a local write failure from a read/verify failure, and always stops", async () => {
  const teamId = "018f3f7e-0000-7000-8000-000000000001";
  const serverId = "018f3f7e-0000-7000-8000-000000000002";
  const member = { member_id: "018f3f7e-0000-7000-8000-000000000010", name: "alice" };
  const blob = sealedRosterSnapshotBlob(teamId, "0", "5", [member]);
  await assert.rejects(pullBootstrap(
    { team: "clone", "team-id": teamId, endpoint: "http://127.0.0.1:8787" }, {
      publicSnapshotCall: async () => ({
        server_instance_id: serverId, team_id: teamId, team_name: "source",
        // Full history on the server; a write failure must still stop,
        // since it is this machine's own storage, not retention.
        min_available_seq: "0", features: ["roster-snapshot"],
      }),
      requestPublicCall: async (_config, path) => {
        if (path === "/v1/roster-snapshot") return { sequence: "5", epoch: 0, blob };
        throw new Error("must not fetch messages before the write failure is resolved");
      },
      rosterDriverCall: async () => { throw new Error("disk full"); },
      eventCall: async () => {},
    },
  ), /read and verified, but could not be written locally \(disk full\).*Rerun: bash .*remote\.sh. pull --endpoint/su);
});

test("pull bootstrap skips the roster snapshot read entirely when the feature is not listed", async () => {
  const teamId = "018f3f7e-0000-7000-8000-000000000001";
  const serverId = "018f3f7e-0000-7000-8000-000000000002";
  const requestedPaths = [];
  await pullBootstrap({ team: "clone", "team-id": teamId, endpoint: "http://127.0.0.1:8787" }, {
    publicSnapshotCall: async () => ({
      server_instance_id: serverId, team_id: teamId, team_name: "source", min_available_seq: "0",
    }),
    requestPublicCall: async (_config, path) => {
      requestedPaths.push(path);
      return { messages: [], next_after: "0", has_more: false };
    },
    driverCall: async () => [{ type: "sync_apply_result" }],
    rosterDriverCall: async () => { throw new Error("must not be called"); },
    eventCall: async () => {},
  });
  assert.ok(!requestedPaths.includes("/v1/roster-snapshot"));
});

test("pull bootstrap takes today's path for an empty team even when the feature is listed", async () => {
  // sequence null: the feature is advertised, but no snapshot has ever been
  // written (a freshly connected but still-empty team). Nothing to seed,
  // nothing to skip -- every roster mutation in the stream applies as
  // before.
  const teamId = "018f3f7e-0000-7000-8000-000000000001";
  const serverId = "018f3f7e-0000-7000-8000-000000000002";
  const rosterInputs = [];
  await pullBootstrap({ team: "clone", "team-id": teamId, endpoint: "http://127.0.0.1:8787" }, {
    publicSnapshotCall: async () => ({
      server_instance_id: serverId, team_id: teamId, team_name: "source",
      min_available_seq: "0", features: ["roster-snapshot"],
    }),
    requestPublicCall: async (_config, path) => {
      if (path === "/v1/roster-snapshot") return { sequence: null, epoch: null, blob: null };
      return { messages: [], next_after: "0", has_more: false };
    },
    driverCall: async () => [{ type: "sync_apply_result" }],
    rosterDriverCall: async (operation, _config, input) => {
      rosterInputs.push(input);
      return [{ type: "roster_sync_apply_outcome", status: "imported" }];
    },
    eventCall: async () => {},
  });
  assert.equal(rosterInputs.length, 0);
});

test("pull bootstrap rejects unsupported projection kinds before either cursor advances", async () => {
  const teamId = "018f3f7e-0000-7000-8000-000000000001";
  const serverId = "018f3f7e-0000-7000-8000-000000000002";
  let storageApplied = false;
  let rosterApplied = false;
  await assert.rejects(pullBootstrap({
    team: "clone", "team-id": teamId, endpoint: "http://127.0.0.1:8787",
  }, {
    publicSnapshotCall: async () => ({
      server_instance_id: serverId, team_id: teamId, team_name: "source",
      min_available_seq: "0",
    }),
    requestPublicCall: async () => ({
      messages: [{
        server_seq: "1", id: "10000000-0000-4000-8000-000000000001",
        server_received_at: "2026-07-29T05:00:00.000000Z",
        envelope: { v: 1, cipher: "none", key_id: null, blob: "e30=" },
      }],
      next_after: "1", has_more: false,
    }),
    evaluateCall: async () => ({
      status: "importable",
      projection: {
        kind: "key_rotated",
        mutation_id: "018f3f7e-0000-7000-8000-000000000010",
        epoch: "1", key_id: "epoch-1", fingerprint: "a".repeat(64),
        occurred_at: "2026-07-29T05:00:00.000000Z",
      },
      policy_revision: "0", local_security_revision: "0",
    }),
    driverCall: async () => { storageApplied = true; },
    rosterDriverCall: async () => { rosterApplied = true; },
    eventCall: async () => {},
  }), /cannot apply this projection kind/u);
  assert.equal(storageApplied, false);
  assert.equal(rosterApplied, false);
});

test("cycle pushes a key rotation alone and activates it once the server has acknowledged it", async () => {
  const rotationWire = "550e8400-e29b-41d4-a716-446655440003";
  const messageWire = "550e8400-e29b-41d4-a716-446655440004";
  const projection = {
    kind: "key_rotated",
    mutation_id: "018f3f7e-0000-7000-8000-000000000023",
    epoch: "1",
    key_id: "epoch-20260729010000-abcd",
    fingerprint: "c".repeat(64),
    occurred_at: "2026-07-29T01:00:00.000000Z",
  };
  let activated = 0;
  await cycle(config, { pushLimit: 100, pullLimit: 1000 }, {
    healthCall: async () => ({ server_instance_id: config.server_instance_id, team_id: config.remote_team_id }),
    requestCall: async (_config, path, init) => {
      if (path === "/v1/capabilities") return capsFor(["none"]);
      if (path === "/v1/messages" && init?.method === "POST") {
        assert.deepEqual(JSON.parse(init.body).messages.map((item) => item.id), [rotationWire]);
        return { acks: [{ id: rotationWire, server_seq: "1", disposition: "stored" }] };
      }
      if (path.startsWith("/v1/messages?after=")) {
        return { messages: [], next_after: "0", has_more: false };
      }
      throw new Error(`unexpected request ${path}`);
    },
    driverCall: async (operation) => {
      if (operation === "prepare") return [{
        type: "sync_state",
        driver_generation: "018f3f7e-0000-7000-8000-000000000099",
        transport_cursor: "0",
      }];
      if (operation === "apply") return [{ type: "sync_apply_result", transport_cursor: "0" }];
      throw new Error(`unexpected storage operation ${operation}`);
    },
    rosterDriverCall: async (operation) => {
      if (operation === "prepare") return [{
        type: "roster_sync_push_candidate",
        local_position: projection.mutation_id,
        local_id: projection.mutation_id,
        id: rotationWire,
        envelope: { v: 1, cipher: "none", key_id: null, blob: "e30=" },
        projection,
      }];
      if (operation === "reconcile") return [{ type: "roster_sync_reconcile_result", count: 1 }];
      throw new Error(`unexpected roster operation ${operation}`);
    },
    activateKeyRotationsCall: async () => { activated += 1; },
    logApplyCall: async () => {},
    eventCall: async () => {},
    readStateCycleCall: async () => {},
  });
  // Its own announcement comes back in the pull as a row this machine already
  // holds, which activates nothing, so the acknowledgement is what does it.
  assert.equal(activated, 1);
});

test("cycle records a pulled key rotation before halting for a missing replacement key", async () => {
  const projection = {
    kind: "key_rotated",
    mutation_id: "018f3f7e-0000-7000-8000-000000000024",
    epoch: "1",
    key_id: "epoch-20260729010000-bcde",
    fingerprint: "d".repeat(64),
    occurred_at: "2026-07-29T01:00:00.000000Z",
  };
  let recorded = false;
  let storageApplied = false;
  await assert.rejects(cycle(config, { pushLimit: 100, pullLimit: 1000 }, {
    healthCall: async () => ({ server_instance_id: config.server_instance_id, team_id: config.remote_team_id }),
    requestCall: async (_config, path) => {
      if (path === "/v1/capabilities") return {
        ...capsFor(["none"]), current_seq: "1", next_sequence_boundary: "2",
      };
      if (path.startsWith("/v1/messages?after=")) return {
        messages: [{
          server_seq: "1", id: "550e8400-e29b-41d4-a716-446655440005",
          server_received_at: "2026-07-29T01:00:01.000000Z",
          envelope: { v: 1, cipher: "none", key_id: null, blob: "e30=" },
        }],
        next_after: "1", has_more: false,
      };
      throw new Error(`unexpected request ${path}`);
    },
    driverCall: async (operation) => {
      if (operation === "prepare") return [{
        type: "sync_state",
        driver_generation: "018f3f7e-0000-7000-8000-000000000099",
        transport_cursor: "0",
      }];
      if (operation === "apply") storageApplied = true;
      return [];
    },
    rosterDriverCall: async (operation, _config, input) => {
      if (operation === "prepare") return [{ type: "roster_sync_state", transport_cursor: "0" }];
      if (operation === "apply") {
        assert.equal(input[0].projection.kind, "key_rotated");
        recorded = true;
        return [];
      }
      return [];
    },
    evaluateCall: async () => ({ status: "importable", projection }),
    activateKeyRotationsCall: async () => {
      throw new Error("replacement epoch is missing; import that key out of band");
    },
    eventCall: async () => {},
    readStateCycleCall: async () => {},
  }), /import that key out of band/u);
  assert.equal(recorded, true);
  assert.equal(storageApplied, false);
});

// ---- pushSaturated is computed by cycle itself (B2 test gate) ----
// These exercise cycle's own `writeProfile.eligible && candidates.length ===
// pushLimit`; the runLoop tests above hand-write pushSaturated, so without
// these a broken signal in cycle would leave every adaptive test green.

test("cycle: while a key rotation is announced but not in force, the storage driver is told not to seal new rows", async () => {
  const root = await mkdtemp(join(tmpdir(), "agmsg-rotation-hold-"));
  const saved = process.env.SKILL_DIR;
  process.env.SKILL_DIR = root;
  try {
    await mkdir(join(root, "teams", "demo"), { recursive: true });
    await writeFile(join(root, "teams", "demo", "roster.jsonl"),
      '{"type":"key_rotated","id":"x","epoch":"1","key_id":"k","fingerprint":"f"}\n');
    const seen = [];
    const sealed = { ...config, cipher_profile: "age-v1",
      age_v1: { epoch_snapshots: [{ history: [{ epoch_revision: "0", effective_from_seq: "1",
        key_id: "k0", recipients: ["age1" + "q".repeat(58)] }] }] } };
    await cycle(sealed, { pushLimit: 100, pullLimit: 1000 }, {
      healthCall: async () => ({ server_instance_id: config.server_instance_id, team_id: config.remote_team_id }),
      requestCall: async (_config, path) => {
        if (path === "/v1/capabilities") return capsFor(["age-v1"]);
        if (path.startsWith("/v1/messages?after=")) return { messages: [], next_after: "0", has_more: false };
        throw new Error(`unexpected request ${path}`);
      },
      driverCall: async (operation, _config, input) => {
        if (operation === "prepare") {
          seen.push(input[0].allow_new);
          return [{ type: "sync_state", driver_generation: "018f3f7e-0000-7000-8000-000000000099", transport_cursor: "0" }];
        }
        if (operation === "apply") return [{ type: "sync_apply_result", transport_cursor: "0" }];
        throw new Error(`unexpected storage operation ${operation}`);
      },
      rosterDriverCall: async (operation) => operation === "prepare" ?
        [{ type: "roster_sync_state", transport_cursor: "0" }] : [],
      logApplyCall: async () => {}, eventCall: async () => {}, readStateCycleCall: async () => {},
    });
    assert.deepEqual(seen, [false]);
  } finally {
    if (saved === undefined) delete process.env.SKILL_DIR; else process.env.SKILL_DIR = saved;
  }
});

test("cycle: rows already sealed to the old key go out before a key rotation announcement, which then goes alone", async () => {
  const messageWire = "550e8400-e29b-41d4-a716-446655440004";
  const rotationWire = "550e8400-e29b-41d4-a716-446655440003";
  const projection = { kind: "key_rotated", mutation_id: "018f3f7e-0000-7000-8000-000000000023", epoch: "1",
    key_id: "epoch-20260729010000-abcd", fingerprint: "c".repeat(64), occurred_at: "2026-07-29T01:00:00.000000Z" };
  const runOnce = async (sealedRows) => {
    const sent = [];
    await cycle(config, { pushLimit: 100, pullLimit: 1000 }, {
      healthCall: async () => ({ server_instance_id: config.server_instance_id, team_id: config.remote_team_id }),
      requestCall: async (_config, path, init) => {
        if (path === "/v1/capabilities") return capsFor(["none"]);
        if (path === "/v1/messages" && init?.method === "POST") {
          const ids = JSON.parse(init.body).messages.map((item) => item.id);
          sent.push(ids);
          return { acks: ids.map((id, index) => ({ id, server_seq: String(index + 1), disposition: "stored" })) };
        }
        if (path.startsWith("/v1/messages?after=")) return { messages: [], next_after: "0", has_more: false };
        throw new Error(`unexpected request ${path}`);
      },
      driverCall: async (operation) => {
        if (operation === "prepare") return [{ type: "sync_state", driver_generation: "018f3f7e-0000-7000-8000-000000000099",
          transport_cursor: "0" }, ...(sealedRows ? [{ type: "sync_push_candidate", local_position: "1", local_id: "message",
          id: messageWire, envelope: { v: 1, cipher: "none", key_id: null, blob: "e30=" } }] : [])];
        if (operation === "reconcile") return [{ type: "sync_reconcile_result", push_cursor: "1" }];
        if (operation === "apply") return [{ type: "sync_apply_result", transport_cursor: "0" }];
        throw new Error(`unexpected storage operation ${operation}`);
      },
      rosterDriverCall: async (operation) => {
        if (operation === "prepare") return [{ type: "roster_sync_push_candidate", local_position: projection.mutation_id,
          local_id: projection.mutation_id, id: rotationWire, envelope: { v: 1, cipher: "none", key_id: null, blob: "e30=" }, projection }];
        if (operation === "reconcile") return [{ type: "roster_sync_reconcile_result", count: 1 }];
        throw new Error(`unexpected roster operation ${operation}`);
      },
      activateKeyRotationsCall: async () => {}, logApplyCall: async () => {}, eventCall: async () => {}, readStateCycleCall: async () => {},
    });
    return sent;
  };
  assert.deepEqual(await runOnce(true), [[messageWire]]);
  assert.deepEqual(await runOnce(false), [[rotationWire]]);
});

function capsFor(writeCiphers) {
  return {
    protocol_version: 1, server_instance_id: config.server_instance_id,
    team_id: config.remote_team_id, team_name: "demo", min_available_seq: "0",
    current_seq: "0", next_sequence_boundary: "1", accepted_envelope_versions: [1],
    write_allowed_ciphers: writeCiphers, policy_revision: "0", effective_from_seq: "1",
    max_blob_bytes: "1048576", policy_history: [{ policy_revision: "0",
      effective_from_seq: "1", accepted_envelope_versions: [1], write_allowed_ciphers: writeCiphers }],
  };
}
function pushCandidateRecord(n) {
  return { type: "sync_push_candidate", local_position: String(n),
    id: `550e8400-e29b-41d4-a716-${String(n).padStart(12, "0")}`,
    envelope: { v: 1, cipher: "none", key_id: null, blob: "e30=" } };
}
async function runCycleWithPush({ writeCiphers, candidateCount, pushLimit }) {
  const capabilities = capsFor(writeCiphers);
  const prepared = [
    { type: "sync_state", driver_generation: "018f3f7e-0000-7000-8000-000000000099", transport_cursor: "0" },
    ...Array.from({ length: candidateCount }, (_unused, index) => pushCandidateRecord(index + 1)),
  ];
  let posted = false;
  let reconcileCalled = false;
  const result = await cycle(config, { pushLimit, pullLimit: 1000 }, {
    healthCall: async () => ({ server_instance_id: config.server_instance_id, team_id: config.remote_team_id }),
    requestCall: async (_config, path, init) => {
      if (path === "/v1/capabilities") return capabilities;
      if (path === "/v1/messages" && init?.method === "POST") {
        posted = true;
        const body = JSON.parse(init.body);
        return { acks: body.messages.map((message, index) => ({ id: message.id, server_seq: String(index + 1), disposition: "stored" })) };
      }
      if (path.startsWith("/v1/messages?after=")) return { messages: [], next_after: "0", has_more: false };
      throw new Error(`unexpected request ${path}`);
    },
    driverCall: async (operation) => {
      if (operation === "prepare") return prepared;
      if (operation === "reconcile") { reconcileCalled = true; return [{ type: "sync_reconcile_result" }]; }
      if (operation === "apply") return [{ type: "sync_apply_result", transport_cursor: "0", corrupt_count: 0 }];
      throw new Error(`unexpected driver op ${operation}`);
    },
    evaluateCall: async () => ({ status: "imported" }),
    logApplyCall: async () => {},
    eventCall: async () => {},
    readStateCycleCall: async () => {},
  });
  return { result, posted, reconcileCalled };
}

test("cycle: pushSaturated is true only for an eligible, full push page (B2 wiring)", async () => {
  const full = await runCycleWithPush({ writeCiphers: ["none"], candidateCount: 2, pushLimit: 2 });
  assert.equal(full.result.pushSaturated, true);
  assert.equal(full.posted, true);
});

test("cycle: pushSaturated is false for an eligible short push page (B2 wiring)", async () => {
  const short = await runCycleWithPush({ writeCiphers: ["none"], candidateCount: 1, pushLimit: 2 });
  assert.equal(short.result.pushSaturated, false);
});

test("cycle: pushSaturated is false when the write profile is ineligible, even with a full-shaped page (B2 wiring)", async () => {
  // ["age-v1"] with no "none" makes the plaintext profile ineligible.
  const blocked = await runCycleWithPush({ writeCiphers: ["age-v1"], candidateCount: 2, pushLimit: 2 });
  assert.equal(blocked.result.pushSaturated, false);
  assert.equal(blocked.posted, false); // ineligible profile never POSTs
  assert.equal(blocked.reconcileCalled, false);
});

test("cycle: a batch that fails after prepare re-sends the same candidates and converges on duplicate acks (B3, design-mandated)", async () => {
  const capabilities = capsFor(["none"]);
  const candidateIds = ["550e8400-e29b-41d4-a716-000000000001", "550e8400-e29b-41d4-a716-000000000002"];
  let reconciled = false;
  let postAttempts = 0;
  let reconcileAcks = null;
  const postedIdsPerAttempt = [];
  const deps = {
    healthCall: async () => ({ server_instance_id: config.server_instance_id, team_id: config.remote_team_id }),
    requestCall: async (_config, path, init) => {
      if (path === "/v1/capabilities") return capabilities;
      if (path === "/v1/messages" && init?.method === "POST") {
        postAttempts += 1;
        const body = JSON.parse(init.body);
        postedIdsPerAttempt.push(body.messages.map((message) => message.id));
        if (postAttempts === 1) { const error = new Error("network"); error.retryable = true; throw error; }
        return { acks: body.messages.map((message, index) => ({ id: message.id, server_seq: String(index + 1), disposition: "duplicate" })) };
      }
      if (path.startsWith("/v1/messages?after=")) return { messages: [], next_after: "0", has_more: false };
      throw new Error(`unexpected request ${path}`);
    },
    driverCall: async (operation, _config, input) => {
      if (operation === "prepare") {
        // The same candidates are offered until they are reconciled; a failed
        // POST leaves reconcile unrun, so the next cycle re-prepares them.
        return [{ type: "sync_state", driver_generation: "018f3f7e-0000-7000-8000-000000000099", transport_cursor: "0" },
          ...(reconciled ? [] : candidateIds.map((id, index) => ({ type: "sync_push_candidate",
            local_position: String(index + 1), id, envelope: { v: 1, cipher: "none", key_id: null, blob: "e30=" } })))];
      }
      if (operation === "reconcile") { reconciled = true; reconcileAcks = input; return [{ type: "sync_reconcile_result" }]; }
      if (operation === "apply") return [{ type: "sync_apply_result", transport_cursor: "0", corrupt_count: 0 }];
      throw new Error(`unexpected driver op ${operation}`);
    },
    evaluateCall: async () => ({ status: "imported" }),
    logApplyCall: async () => {},
    eventCall: async () => {},
    readStateCycleCall: async () => {},
  };
  // Cycle 1: POST fails after prepare -> cycle throws, reconcile is NOT run.
  await assert.rejects(() => cycle(config, { pushLimit: 100, pullLimit: 1000 }, deps), /network/);
  assert.equal(reconciled, false);
  // Cycle 2: the same candidates are re-prepared, the POST succeeds with
  // duplicate acks, and reconcile receives exactly those ids in order.
  await cycle(config, { pushLimit: 100, pullLimit: 1000 }, deps);
  assert.equal(postAttempts, 2);
  // Both attempts posted the SAME range of candidate ids (the "same range" the
  // design mandates), and reconcile received exactly those ids as duplicates.
  assert.deepEqual(postedIdsPerAttempt, [candidateIds, candidateIds]);
  assert.deepEqual(reconcileAcks.map((ack) => ack.id), candidateIds);
  assert.ok(reconcileAcks.every((ack) => ack.disposition === "duplicate"));
});

test("the roster driver is handed a resolved file path, from the connection root", async () => {
  // Only `remote.sh pull` ever set AGMSG_SYNC_LOCAL_ROSTER_FILE, so every other
  // caller left the driver to guess — and its guess was the skill directory. A
  // second machine keeps its teams under its own connection directory, so an
  // existing roster looked missing.
  //
  // The engine derives the path now and passes the file, at the one place both
  // drivers go through. This drives a stand-in driver that reports what it was
  // given, so what is measured is the value that crosses the process boundary,
  // not a re-derivation of the same expression.
  const root = await mkdtemp(join(tmpdir(), "agmsg-roster-env-"));
  const connection = join(root, "connection");
  const skill = join(root, "skill");
  await mkdir(join(connection, "teams", "demo"), { recursive: true });
  await mkdir(skill, { recursive: true });
  const script = join(root, "driver.sh");
  // The `cat` is load-bearing, not tidiness: without it this test fails on a
  // loaded CI runner with `write EPIPE` and nothing to do with what it asserts.
  // `rosterDriver` writes the driver's stdin and then ends it; a stub that only
  // prints has already exited by then, so the `end()` lands on a closed pipe and
  // `runDriver` reports a driver failure -- correctly, since a real driver reads
  // its input. Locally the parent always wins the race and it passes. It blocked
  // three unrelated landings before the mechanism was named (#755).
  await writeFile(script, `#!/usr/bin/env bash
cat >/dev/null
printf '{"type":"seen","roster":"%s","connection_dir":"%s","trust_dir":"%s"}\\n' \\
  "\${AGMSG_SYNC_LOCAL_ROSTER_FILE:-}" "\${AGMSG_SYNC_CONNECTION_DIR:-}" "\${AGMSG_SYNC_TRUST_DIR:-}"
`, { mode: 0o700 });

  const previous = {
    driver: process.env.AGMSG_SYNC_ROSTER_DRIVER,
    connection: process.env.AGMSG_SYNC_CONNECTION_DIR,
    skill: process.env.SKILL_DIR,
    roster: process.env.AGMSG_SYNC_LOCAL_ROSTER_FILE,
    trust: process.env.AGMSG_SYNC_TRUST_DIR,
  };
  process.env.AGMSG_SYNC_ROSTER_DRIVER = script;
  process.env.AGMSG_SYNC_CONNECTION_DIR = connection;
  process.env.SKILL_DIR = skill;
  delete process.env.AGMSG_SYNC_LOCAL_ROSTER_FILE;
  process.env.AGMSG_SYNC_TRUST_DIR = "/durable/trust";
  try {
    const [seen] = await rosterDriver("prepare", config, []);
    assert.equal(seen.roster, join(connection, "teams", "demo", "config.json"));
    assert.notEqual(seen.roster, join(skill, "teams", "demo", "config.json"));
    // The directories stay stripped: the driver is given the one file it needs
    // and is not put back in the business of deriving locations.
    assert.equal(seen.connection_dir, "");
    assert.equal(seen.trust_dir, "");
  } finally {
    for (const [key, value] of [
      ["AGMSG_SYNC_ROSTER_DRIVER", previous.driver],
      ["AGMSG_SYNC_CONNECTION_DIR", previous.connection],
      ["SKILL_DIR", previous.skill],
      ["AGMSG_SYNC_LOCAL_ROSTER_FILE", previous.roster],
      ["AGMSG_SYNC_TRUST_DIR", previous.trust],
    ]) {
      if (value === undefined) delete process.env[key]; else process.env[key] = value;
    }
    await rm(root, { recursive: true, force: true });
  }
});

test("only the roster file may be set after the strip — nothing else can be re-added", async () => {
  // The strip is the boundary, and it has to be one. An earlier version took a
  // general "extra environment" object applied after the deletes, which let any
  // caller put TOKEN, TRUST_DIR or an age identity back; the rule that they
  // never cross lived in a comment instead of in the function. runDriver now
  // accepts one named path and nothing else, so this asserts the shape of the
  // parameter rather than the good behaviour of today's only caller.
  const source = await readFile(new URL("../scripts/internal/remote-sync.mjs", import.meta.url), "utf8");
  const signature = /function runDriver\(\{([^}]*)\}\)/u.exec(source);
  assert.ok(signature, "runDriver's destructured parameters could not be read");
  const parameters = signature[1].split(",").map((name) => name.trim().split(/[:=]/u)[0].trim());
  // No general environment/env/extraEnv escape hatch — the reviewable property.
  for (const forbidden of ["environment", "env", "extraEnv", "envOverrides"]) {
    assert.ok(!parameters.includes(forbidden),
      `runDriver takes "${forbidden}", which re-opens the secret boundary`);
  }
  assert.ok(parameters.includes("rosterFile"), "the one permitted value is missing");
  // And exactly one assignment into the child environment after the deletes.
  const afterStrip = source.slice(source.indexOf("function runDriver"), source.indexOf("const child = spawn"));
  const assignments = afterStrip.match(/childEnvironment\.[A-Z_]+\s*=/gu) ?? [];
  assert.deepEqual(assignments, ["childEnvironment.AGMSG_SYNC_LOCAL_ROSTER_FILE ="]);
});

test("a secret handed in as the roster file cannot reach the driver as a secret", async () => {
  // The complement of the shape check: drive the real path and confirm the only
  // thing that lands is the roster variable.
  //
  // Note what this test can and cannot do. With a general environment parameter
  // it would still pass, because the only caller passes just the roster path —
  // which is exactly why the shape check above exists as well. Behaviour proves
  // today's callers behave; the parameter list proves a future one cannot.
  const root = await mkdtemp(join(tmpdir(), "agmsg-roster-allowlist-"));
  const script = join(root, "driver.sh");
  // Same race as the stub above, same reason for the `cat`. This one has not
  // been seen to fail, which is not a reason to leave it: it is the same shape,
  // and the one next door failed three times before anyone looked.
  await writeFile(script, `#!/usr/bin/env bash
cat >/dev/null
printf '{"type":"seen","token":"%s","trust":"%s","conn":"%s","identity":"%s","roster":"%s"}\\n' \\
  "\${AGMSG_SYNC_TOKEN:-}" "\${AGMSG_SYNC_TRUST_DIR:-}" "\${AGMSG_SYNC_CONNECTION_DIR:-}" \\
  "\${AGMSG_AGE_IDENTITY:-}" "\${AGMSG_SYNC_LOCAL_ROSTER_FILE:-}"
`, { mode: 0o700 });
  const previous = {
    driver: process.env.AGMSG_SYNC_ROSTER_DRIVER,
    token: process.env.AGMSG_SYNC_TOKEN,
    trust: process.env.AGMSG_SYNC_TRUST_DIR,
    connection: process.env.AGMSG_SYNC_CONNECTION_DIR,
    identity: process.env.AGMSG_AGE_IDENTITY,
    roster: process.env.AGMSG_SYNC_LOCAL_ROSTER_FILE,
  };
  process.env.AGMSG_SYNC_ROSTER_DRIVER = script;
  process.env.AGMSG_SYNC_TOKEN = "must-not-cross";
  process.env.AGMSG_SYNC_TRUST_DIR = "/durable/trust";
  process.env.AGMSG_SYNC_CONNECTION_DIR = root;
  process.env.AGMSG_AGE_IDENTITY = "AGE-SECRET-KEY-1FIXTURE";
  delete process.env.AGMSG_SYNC_LOCAL_ROSTER_FILE;
  try {
    const [seen] = await rosterDriver("prepare", config, []);
    assert.equal(seen.token, "");
    assert.equal(seen.trust, "");
    assert.equal(seen.conn, "");
    assert.equal(seen.identity, "");
    assert.equal(seen.roster, join(root, "teams", config.local_team, "config.json"));
  } finally {
    for (const [key, value] of [
      ["AGMSG_SYNC_ROSTER_DRIVER", previous.driver],
      ["AGMSG_SYNC_TOKEN", previous.token],
      ["AGMSG_SYNC_TRUST_DIR", previous.trust],
      ["AGMSG_SYNC_CONNECTION_DIR", previous.connection],
      ["AGMSG_AGE_IDENTITY", previous.identity],
      ["AGMSG_SYNC_LOCAL_ROSTER_FILE", previous.roster],
    ]) {
      if (value === undefined) delete process.env[key]; else process.env[key] = value;
    }
    await rm(root, { recursive: true, force: true });
  }
});

// --- push batching: bytes, and the 413 split ------------------------------

// A candidate whose wire size is dominated by `bytes` of blob.
function bulkyCandidate(index, bytes) {
  return {
    type: "sync_push_candidate",
    local_position: String(index + 1),
    local_id: `m${index}`,
    id: `550e8400-e29b-41d4-a716-${String(index + 1).padStart(12, "0")}`,
    envelope: { v: 1, cipher: "none", key_id: null, blob: "A".repeat(bytes) },
  };
}

function pushHarness(candidates, onPost) {
  const capabilities = {
    protocol_version: 1, server_instance_id: config.server_instance_id,
    team_id: config.remote_team_id, team_name: "demo", min_available_seq: "0",
    current_seq: "0", next_sequence_boundary: "1", accepted_envelope_versions: [1],
    write_allowed_ciphers: ["none"], policy_revision: "0", effective_from_seq: "1",
    max_blob_bytes: "1048576", policy_history: [{ policy_revision: "0",
      effective_from_seq: "1", accepted_envelope_versions: [1],
      write_allowed_ciphers: ["none"] }],
  };
  return {
    healthCall: async () => ({ server_instance_id: config.server_instance_id,
      team_id: config.remote_team_id }),
    requestCall: async (_config, path, options) => {
      if (path === "/v1/capabilities") return capabilities;
      if (path === "/v1/messages") return onPost(JSON.parse(options.body).messages);
      if (path.startsWith("/v1/messages?after=")) {
        return { messages: [], next_after: "0", has_more: false };
      }
      throw new Error(`unexpected request ${path}`);
    },
    driverCall: async (operation) => {
      if (operation === "prepare") {
        return [{ type: "sync_state",
          driver_generation: "018f3f7e-0000-7000-8000-000000000099",
          transport_cursor: "0" }, ...candidates];
      }
      if (operation === "reconcile") return [{ type: "sync_reconcile_result", count: 1 }];
      if (operation === "apply") return [{ type: "sync_apply_result", transport_cursor: "0" }];
      throw new Error(`unexpected storage operation ${operation}`);
    },
    logApplyCall: async () => {},
    eventCall: async () => {},
    readStateCycleCall: async () => {},
  };
}

// Sequences come from a counter that keeps advancing across POSTs, the way a
// real server assigns them. Restarting at 1 per response would make the
// concatenated acks non-monotonic, and validateAckMapping rejects that — a
// property of the stub, not of the split, but one that hides the real behaviour
// if it is wrong.
function ackAllFrom(counter) {
  return (messages) => ({
    protocol_version: 1, server_instance_id: config.server_instance_id,
    team_id: config.remote_team_id, team_name: "demo", min_available_seq: "0",
    current_seq: String(counter.value + messages.length), policy_revision: "0",
    acks: messages.map((message) => ({ id: message.id,
      server_seq: String(++counter.value), disposition: "stored" })),
  });
}

test("push.posted marks the end of the POST, before the acks are written", async () => {
  // push.ack and push.reconciled are both emitted after recordAcks, so a
  // reader of the log saw the POST and the reconcile as one span between
  // push.prepared and push.ack (#913). push.posted is the boundary: it carries
  // the ack count, and it arrives after the last POST answered and before the
  // reconcile driver is asked to write anything.
  const candidates = Array.from({ length: 3 }, (_unused, index) =>
    bulkyCandidate(index, 100));
  const ack = ackAllFrom({ value: 0 });
  const sequence = [];
  const harness = pushHarness(candidates, (messages) => {
    sequence.push(`POST ${messages.length}`);
    return ack(messages);
  });
  await cycle(config, { pushLimit: 100, pullLimit: 1000 }, {
    ...harness,
    eventCall: async (name, payload) => {
      if (name.startsWith("push.")) sequence.push(`${name} ${payload?.count ?? payload?.acks?.length ?? ""}`.trim());
    },
    driverCall: async (operation, driverConfig, input) => {
      if (operation === "reconcile") {
        sequence.push(`reconcile ${input.length}`);
        return [{ type: "sync_reconcile_result", count: input.length }];
      }
      return harness.driverCall(operation, driverConfig, input);
    },
  });
  assert.deepEqual(sequence, [
    "push.prepared 3",
    "POST 3",
    "push.posted 3",
    "reconcile 3",
    "push.ack 3",
    "push.reconciled",
  ]);
});

test("push.posted cannot cost the durable write: an unwritable log still reconciles", async () => {
  // The event sits between the acks and recordAcks. Emitted bare, a log
  // failure there would throw before the write and the acks would be lost to
  // this cycle; the next one would resend what the server already holds. So
  // it goes through note(): the write happens, and the failure is the log's.
  const candidates = Array.from({ length: 2 }, (_unused, index) =>
    bulkyCandidate(index, 100));
  const ack = ackAllFrom({ value: 0 });
  const reconciled = [];
  const harness = pushHarness(candidates, (messages) => ack(messages));
  await cycle(config, { pushLimit: 100, pullLimit: 1000 }, {
    ...harness,
    eventCall: async (name) => {
      if (name === "push.posted") throw new Error("event log is unwritable");
    },
    driverCall: async (operation, driverConfig, input) => {
      if (operation === "reconcile") {
        reconciled.push(...input.map((record) => record.id));
        return [{ type: "sync_reconcile_result", count: input.length }];
      }
      return harness.driverCall(operation, driverConfig, input);
    },
  });
  assert.deepEqual(reconciled, candidates.map((candidate) => candidate.id));
});

test("push splits a page by BYTES, not by message count", async () => {
  // The count limit was 1000, so a thousand small messages and a thousand large
  // ones were the same batch and only the second kind was ever refused. Twelve
  // messages of 64 KiB is far under any count limit and far over the byte one.
  const candidates = Array.from({ length: 12 }, (_unused, index) =>
    bulkyCandidate(index, 64 * 1024));
  const posts = [];
  const ack = ackAllFrom({ value: 0 });
  await cycle(config, { pushLimit: 100, pullLimit: 1000 },
    pushHarness(candidates, (messages) => { posts.push(messages.length); return ack(messages); }));
  assert.ok(posts.length > 1, `expected more than one POST, got ${posts.length}`);
  assert.equal(posts.reduce((sum, n) => sum + n, 0), 12); // every message sent exactly once
});

test("push halves on 413 and every message still lands, in order", async () => {
  // The server refuses anything above four at a time. The client does not know
  // that number and must not need to: it halves until the server accepts.
  const candidates = Array.from({ length: 8 }, (_unused, index) => bulkyCandidate(index, 64));
  const accepted = [];
  const ack = ackAllFrom({ value: 0 });
  let refusals = 0;
  await cycle(config, { pushLimit: 100, pullLimit: 1000 },
    pushHarness(candidates, (messages) => {
      if (messages.length > 4) {
        refusals += 1;
        const error = new Error("HTTP 413 request-too-large");
        error.status = 413;
        error.body = { protocol_version: 1, server_instance_id: config.server_instance_id,
          team_id: config.remote_team_id, error: { code: "request-too-large" } };
        throw error;
      }
      accepted.push(...messages.map((m) => m.id));
      return ack(messages);
    }));
  assert.ok(refusals > 0, "the server never refused, so no split was exercised");
  assert.deepEqual(accepted, candidates.map((c) => c.id)); // all of them, in send order
});

test("a POST that fails after earlier ones succeeded still records their acks", async () => {
  // Several POSTs cannot be atomic the way one was: when a later one dies, the
  // rows the earlier ones stored are committed and their acks are in hand.
  // Dropping them leaves the client with no record of messages the server holds
  // — the exact state the split has to keep from happening. Both the failure and
  // the prefix have to reach the caller.
  const candidates = Array.from({ length: 8 }, (_unused, index) =>
    bulkyCandidate(index, 256 * 1024));
  const committed = [];
  const reconciled = [];
  const events = [];
  let posts = 0;
  const ack = ackAllFrom({ value: 0 });
  const harness = pushHarness(candidates, (messages) => {
    posts += 1;
    if (posts === 2) {
      const error = new Error("HTTP 409 conflict");
      error.status = 409;
      throw error;
    }
    committed.push(...messages.map((message) => message.id));
    return ack(messages);
  });
  const dependencies = {
    ...harness,
    eventCall: async (name, payload) => { events.push([name, payload]); },
    driverCall: async (operation, driverConfig, input) => {
      if (operation === "reconcile") {
        reconciled.push(...input.map((record) => record.id));
        return [{ type: "sync_reconcile_result", count: input.length }];
      }
      return harness.driverCall(operation, driverConfig, input);
    },
  };
  await assert.rejects(cycle(config, { pushLimit: 100, pullLimit: 1000 }, dependencies),
    (error) => error.status === 409);
  assert.ok(posts > 1, `expected the page to split, got ${posts} POST(s)`);
  assert.ok(committed.length > 0, "the first POST stored nothing, so nothing was at risk");
  // What the server kept is exactly what the client wrote down — no more (it
  // must not claim rows the failed POST never stored) and no less.
  assert.deepEqual(reconciled, committed);
  assert.deepEqual(events.filter(([name]) => name === "push.partial")
    .map(([, payload]) => payload), [{ acked: committed.length, of: candidates.length }]);
});

test("a half that fails after its sibling succeeded still records the sibling's acks", async () => {
  // The same loss, one level down: the 413 halving is recursive, so a failure in
  // the second half discards the first half's acks unless every layer carries
  // them. Small messages, so the byte budget makes one group and the only split
  // is the recursive one — this reaches code the batch-level test does not.
  const candidates = Array.from({ length: 4 }, (_unused, index) => bulkyCandidate(index, 64));
  const committed = [];
  const reconciled = [];
  let refused = false;
  const ack = ackAllFrom({ value: 0 });
  const harness = pushHarness(candidates, (messages) => {
    if (messages.length > 2) { // refuse the whole group once, forcing the halving
      refused = true;
      const error = new Error("HTTP 413 request-too-large");
      error.status = 413;
      error.body = { protocol_version: 1, server_instance_id: config.server_instance_id,
        team_id: config.remote_team_id, error: { code: "request-too-large" } };
      throw error;
    }
    if (committed.length > 0) { // the second half, after the first one stored
      const error = new Error("HTTP 503 unavailable");
      error.status = 503;
      throw error;
    }
    committed.push(...messages.map((message) => message.id));
    return ack(messages);
  });
  await assert.rejects(cycle(config, { pushLimit: 100, pullLimit: 1000 }, {
    ...harness,
    driverCall: async (operation, driverConfig, input) => {
      if (operation === "reconcile") {
        reconciled.push(...input.map((record) => record.id));
        return [{ type: "sync_reconcile_result", count: input.length }];
      }
      return harness.driverCall(operation, driverConfig, input);
    },
  }), (error) => error.status === 503);
  assert.ok(refused, "the server never refused, so the recursive halving never ran");
  assert.deepEqual(reconciled, committed);
  assert.equal(committed.length, 2);
});

test("an event sink that fails costs neither the prefix nor the transport error", async () => {
  // The recovery must not depend on the reporting. An event log that cannot be
  // written is a reason to say so, never a reason to skip the durable write the
  // acks exist for, or to surface itself as the cycle's error in place of the
  // transport failure that caused it.
  const candidates = Array.from({ length: 8 }, (_unused, index) =>
    bulkyCandidate(index, 256 * 1024));
  const committed = [];
  const reconciled = [];
  let posts = 0;
  const ack = ackAllFrom({ value: 0 });
  const harness = pushHarness(candidates, (messages) => {
    posts += 1;
    if (posts === 2) {
      const error = new Error("HTTP 409 conflict");
      error.status = 409;
      throw error;
    }
    committed.push(...messages.map((message) => message.id));
    return ack(messages);
  });
  const attempted = [];
  const failed = await cycle(config, { pushLimit: 100, pullLimit: 1000 }, {
    ...harness,
    // Every event reachable once the push has failed throws — the two this
    // change added, and the two that report the reconcile. None of them may sit
    // between the acks and the durable write.
    eventCall: async (name) => {
      if (["push.partial", "push.partial-unrecorded", "push.ack", "push.reconciled"]
        .includes(name)) {
        attempted.push(name);
        throw new Error("event log is unwritable");
      }
    },
    driverCall: async (operation, driverConfig, input) => {
      if (operation === "reconcile") {
        reconciled.push(...input.map((record) => record.id));
        return [{ type: "sync_reconcile_result", count: input.length }];
      }
      return harness.driverCall(operation, driverConfig, input);
    },
  }).then(() => null, (error) => error);
  assert.ok(failed, "the cycle resolved, so the transport failure was swallowed");
  assert.equal(failed.status, 409);
  assert.match(failed.message, /409 conflict/u);
  assert.ok(committed.length > 0, "the first POST stored nothing, so nothing was at risk");
  assert.deepEqual(reconciled, committed);
  // The write succeeded and only the log failed. Saying "unrecorded" here would
  // send the next reader to resend a prefix that is already durable, so the
  // classification is the assertion — a log failure is not a write failure.
  assert.ok(!attempted.includes("push.partial-unrecorded"),
    "a durable prefix was reported as unrecorded");
  assert.equal(failed.cause, undefined, "an event failure took the cause slot");
  // Reporting was still attempted, in order, after the write.
  assert.deepEqual(attempted, ["push.partial", "push.ack", "push.reconciled"]);
});

test("push stops at one message rather than splitting forever, and names it", async () => {
  // A single message the server refuses is a permanent dead end: no batching
  // this client can do will get it across, and every later cycle retries it.
  // The failure has to say which message and how big, or an operator sees a sync
  // that stops progressing and nothing that points at the cause.
  const candidates = [bulkyCandidate(0, 4096)];
  const events = [];
  let attempts = 0;
  const harness = pushHarness(candidates, () => {
    attempts += 1;
    const error = new Error("HTTP 413 request-too-large");
    error.status = 413;
    // The HOSTED shape on purpose: a bare string, which is what the edge sends.
    // If this event read body.error.code directly it would report detail:null
    // for exactly the deployment the bridge was added for.
    error.body = { protocol_version: 1, server_instance_id: config.server_instance_id,
      team_id: config.remote_team_id, error: "payload_too_large" };
    throw error;
  });
  harness.eventCall = async (name, payload) => { events.push([name, payload]); };
  await assert.rejects(
    cycle(config, { pushLimit: 100, pullLimit: 1000 }, harness),
    (error) => {
      assert.match(error.message, /cannot be pushed by splitting/u);
      // The message a human reads has to carry the local coordinate too.
      assert.ok(error.message.includes(candidates[0].local_id),
        `error must name local_id, got: ${error.message}`);
      assert.equal(error.local_id, candidates[0].local_id);
      assert.equal(error.local_position, candidates[0].local_position);
      assert.equal(error.wire_id, candidates[0].id);
      return true;
    });
  assert.equal(attempts, 1, "a single message must not be split again");
  const oversized = events.find(([name]) => name === "push.oversized");
  assert.ok(oversized, "no push.oversized event was emitted");
  // local_id is the coordinate in THIS machine's store — the row an operator can
  // look at or delete. The wire id is a reservation this push minted and points
  // at nothing locally, so reporting only that would say "sync is stuck" without
  // saying on what. The fixture keeps them different on purpose.
  assert.notEqual(candidates[0].local_id, candidates[0].id);
  assert.equal(oversized[1].local_id, candidates[0].local_id);
  assert.equal(oversized[1].local_position, candidates[0].local_position);
  assert.equal(oversized[1].sync_axis, "messages");
  assert.equal(oversized[1].wire_id, candidates[0].id); // still there, for correlation
  assert.ok(oversized[1].bytes > 4096, "the reported size must be the real wire size");
  assert.equal(oversized[1].detail, "payload_too_large");
});

test("over_capacity: one push request, nothing split, nothing marked unsendable, and the round still succeeds", async () => {
  const candidates = [bulkyCandidate(0, 64), bulkyCandidate(1, 64), bulkyCandidate(2, 64)];
  const events = [];
  let postAttempts = 0;
  const harness = pushHarness(candidates, (messages) => {
    postAttempts += 1;
    assert.equal(messages.length, 3, "a storage refusal must not be read as a size refusal and split");
    const error = new Error("HTTP 413 over_capacity");
    error.status = 413;
    error.body = { protocol_version: 1, server_instance_id: config.server_instance_id,
      team_id: config.remote_team_id,
      error: { code: "over_capacity", message: "The team holds 100 of 100 messages." } };
    throw error;
  });
  harness.eventCall = async (name, payload) => { events.push([name, payload]); };
  const result = await cycle(config, { pushLimit: 100, pullLimit: 1000 }, harness);
  assert.equal(postAttempts, 1, "exactly one push request this round, no halving");
  assert.ok(events.find(([name]) => name === "push.storage-full"),
    "a storage-full event is recorded");
  assert.ok(!events.find(([name]) => name === "push.oversized"),
    "a full account must not be read as a single oversized message");
  assert.ok(!events.find(([name]) => name === "push.split"),
    "a full account must not be split like a size refusal");
  const refused = events.find(([name]) => name === "push.refused");
  assert.ok(refused, "the refusal is recorded");
  assert.equal(refused[1].reason, "over_capacity");
  assert.equal(refused[1].detail, "The team holds 100 of 100 messages.");
  // The round itself did not fail: pulling and read-state still ran.
  assert.equal(result.hadActivity, false, "nothing was actually pushed or pulled this round");
});

test("over_capacity: once space frees, the same queued messages go out next round, each exactly once", async () => {
  const candidates = [bulkyCandidate(0, 64), bulkyCandidate(1, 64), bulkyCandidate(2, 64)];
  const seqCounter = { value: 0 };
  let round = 0;
  const seenEachRound = [];
  const harness = pushHarness(candidates, (messages) => {
    round += 1;
    seenEachRound.push(messages.map((m) => m.id));
    if (round === 1) {
      const error = new Error("HTTP 413 over_capacity");
      error.status = 413;
      error.body = { protocol_version: 1, server_instance_id: config.server_instance_id,
        team_id: config.remote_team_id, error: { code: "over_capacity", message: "Full." } };
      throw error;
    }
    return ackAllFrom(seqCounter)(messages);
  });
  const first = await cycle(config, { pushLimit: 100, pullLimit: 1000 }, harness);
  await cycle(config, { pushLimit: 100, pullLimit: 1000, idleCheckpoint: first.checkpoint, watchPaths: first.watchPaths }, harness);
  assert.equal(round, 2, "the refused round, then one more that actually lands");
  assert.deepEqual(seenEachRound[0], candidates.map((c) => c.id),
    "the first (refused) attempt carried all three queued messages");
  assert.deepEqual(seenEachRound[1], candidates.map((c) => c.id),
    "the next round sends the exact same three, not a re-split or a partial set");
});

test("over_capacity: a push refusal does not skip pulling someone else's message or sending the read mark in the same round", async () => {
  const myCandidate = bulkyCandidate(0, 64);
  let readStateCalls = 0;
  const deps = idleCycleBaseDeps({
    extra: {
      ...idleDrivers({ candidates: [myCandidate] }),
      readStateCycleCall: async () => { readStateCalls += 1; },
    },
  });
  const baseRequest = deps.requestCall;
  deps.requestCall = async (cfg, path, init) => {
    if (path === "/v1/messages" && init?.method === "POST") {
      const error = new Error("HTTP 413 over_capacity");
      error.status = 413;
      error.body = { protocol_version: 1, server_instance_id: config.server_instance_id,
        team_id: config.remote_team_id, error: { code: "over_capacity", message: "Full." } };
      throw error;
    }
    if (path.startsWith("/v1/messages?after=")) {
      return { messages: [{ id: "550e8400-e29b-41d4-a716-446655440099", server_seq: "10",
        envelope: { v: 1, cipher: "none", key_id: null, blob: "" } }], next_after: "10", has_more: false };
    }
    return baseRequest(cfg, path, init);
  };
  deps.evaluateCall = async () => ({ status: "imported", policy_revision: "0", local_security_revision: "0" });
  const result = await cycle(config, { pushLimit: 100, pullLimit: 1000, idleCheckpoint: null, watchPaths: rosterPaths }, deps);
  assert.equal(readStateCalls, 1,
    "the read mark still goes out in the same round the push was refused for being over capacity");
  assert.ok(result.hadActivity, "a message from someone else still arrived this round");
});

test("an overlapping resend acks every message SENT, duplicates included", async () => {
  // The property the split rests on. A retry after a partial success resends
  // messages the server already has; validateAckMapping compares ack count with
  // candidate count, so a server that acked only the newly stored ones would
  // fail the whole push with "incomplete ack mapping". Nothing else in the suite
  // sends an overlapping batch, so this would break silently.
  const candidates = Array.from({ length: 4 }, (_unused, index) => bulkyCandidate(index, 64));
  const alreadyStored = new Set([candidates[0].id, candidates[1].id]);
  let seen = null;
  await cycle(config, { pushLimit: 100, pullLimit: 1000 },
    pushHarness(candidates, (messages) => {
      seen = messages.map((message) => ({ id: message.id,
        disposition: alreadyStored.has(message.id) ? "duplicate" : "stored" }));
      return { protocol_version: 1, server_instance_id: config.server_instance_id,
        team_id: config.remote_team_id, team_name: "demo", min_available_seq: "0",
        current_seq: "4", policy_revision: "0",
        acks: seen.map((ack, index) => ({ ...ack, server_seq: String(index + 1) })) };
    }));
  assert.equal(seen.length, 4);
  assert.equal(seen.filter((ack) => ack.disposition === "duplicate").length, 2);
});

test("an error code is read from the protocol shape, and from the edge's for now", () => {
  // The nested form is the protocol. The bare string is a bridge to what the
  // hosted edge sends today, and this test says so on purpose: when the edge
  // emits the nested shape, the string case here and the branch it covers both
  // go away together.
  assert.equal(errorCode({ error: { code: "request-too-large" } }), "request-too-large");
  assert.equal(errorCode({ error: "payload_too_large" }), "payload_too_large"); // bridge
  // Neither shape present, or present but empty: say so rather than inventing one.
  assert.equal(errorCode({ error: {} }), "unknown-error");
  assert.equal(errorCode({ error: "" }), "unknown-error");
  assert.equal(errorCode({}), "unknown-error");
  assert.equal(errorCode(undefined), "unknown-error");
});

// ── a refusal the caller can act on (#773) ──────────────────────────────────
//
// The engine used to leave the loop on one: not retryable, so it threw, main()
// rejected, and the process exited. `status` then said "engine stopped — run:
// remote.sh sync start", which invites the one action that cannot work.

test("isRefusal: a 4xx the retry policy does not cover, by class and not by number", () => {
  // The status in use today is deliberately not named in the engine, so it is
  // not named here either — what is asserted is the CLASS. A server may refuse
  // for reasons this protocol never enumerates.
  for (const status of [400, 401, 402, 403, 409, 422, 451]) {
    assert.equal(isRefusal({ status }), true, `${status} should be a refusal`);
  }
  // Retryable 4xx stay retryable: isRetryable is asked first.
  for (const status of [408, 429]) {
    assert.equal(isRefusal({ status }), false, `${status} is retryable, not refused`);
  }
  // 5xx is a transport failure, not a decision.
  for (const status of [500, 502, 503, 504]) {
    assert.equal(isRefusal({ status }), false, `${status} is transport, not refused`);
  }
  // An error carrying no status at all — a socket failure — is neither.
  assert.equal(isRefusal(new Error("fetch failed")), false);
  assert.equal(isRefusal({ retryable: true, status: 402 }), false);
});

test("runLoop: a refusal is recorded and does NOT leave the loop", async () => {
  const recorded = [];
  const sleeps = [];
  let i = 0;
  // An endpoint the host can actually be read from: the recorded host is the
  // one fact here that says WHERE the operator of that server would be
  // reached, and a fixture without one would let the assertion pass on null.
  const refusedConfig = { ...config, server_url: "https://sync.example.test" };
  await assert.rejects(() => runLoop(refusedConfig, {}, {
    collectInstallBaselineCall: async () => null, // not under test; skip the real scripts walk
    cycleCall: async () => {
      i += 1;
      if (i <= 2) { const refused = new Error("HTTP 402 payment_required"); refused.status = 402; refused.code = "payment_required"; throw refused; }
      // Only a DIFFERENT, non-retryable error ends the loop — which is how
      // this test can end at all. If a refusal exited, i would never reach 3.
      const stop = new Error("stop"); stop.retryable = false; throw stop;
    },
    isRetryableCall: (error) => error.retryable === true,
    isRefusalCall: (error) => typeof error.status === "number" && error.status >= 400 && error.status < 500,
    recordRefusalCall: async (team, fact) => { recorded.push({ team, ...fact }); },
    clearRefusalCall: async () => {},
    nowCall: () => "2026-08-14T00:00:00Z",
    sleepCall: async (ms) => { sleeps.push(ms); },
    eventCall: async () => {},
  }), /stop/);

  // It came back for a second cycle after the first refusal, and a third.
  assert.equal(i, 3);
  // Both refusals were written down, verbatim, with the host from the config.
  assert.equal(recorded.length, 2);
  assert.equal(recorded[0].status, 402);
  assert.equal(recorded[0].code, "payment_required");
  assert.equal(recorded[0].at, "2026-08-14T00:00:00Z");
  assert.equal(recorded[0].endpoint_host, "sync.example.test");
  // Backed off to the longest interval rather than hammering, and the failure
  // count was not advanced — a refusal is not evidence the transport is
  // degrading, so it must not shorten anything else's backoff.
  assert.deepEqual(sleeps, [60000, 60000]);
});

test("runLoop: a successful cycle clears a refusal that is no longer true", async () => {
  // A record that outlives its truth is worse than no record: `status` would
  // keep reporting a decision the server has since reversed.
  const cleared = [];
  let i = 0;
  await assert.rejects(() => runLoop(config, {}, {
    collectInstallBaselineCall: async () => null, // not under test; skip the real scripts walk
    cycleCall: async () => {
      i += 1;
      if (i === 1) { const refused = new Error("refused"); refused.status = 402; throw refused; }
      if (i === 2) return { pushSaturated: false };
      const stop = new Error("stop"); stop.retryable = false; throw stop;
    },
    isRetryableCall: (error) => error.retryable === true,
    isRefusalCall: (error) => typeof error.status === "number" && error.status >= 400 && error.status < 500,
    recordRefusalCall: async () => {},
    clearRefusalCall: async (team) => { cleared.push(team); },
    recordCycleCall: async () => {},
    nowCall: () => "2026-08-14T00:00:00Z",
    sleepCall: async () => {},
    eventCall: async () => {},
  }), /stop/);
  assert.deepEqual(cleared, [config.local_team]);
});

test("runLoop: a storage-full cycle records the refusal without clearing it, and does not route through isRefusal/backoff", async () => {
  const recorded = [];
  const cleared = [];
  const sleeps = [];
  let i = 0;
  const refusedConfig = { ...config, server_url: "https://sync.example.test" };
  await assert.rejects(() => runLoop(refusedConfig, {}, {
    collectInstallBaselineCall: async () => null,
    cycleCall: async () => {
      i += 1;
      if (i <= 2) return { pushSaturated: false, storageFull: true, storageFullDetail: "The team holds 100 of 100 messages." };
      const stop = new Error("stop"); stop.retryable = false; throw stop;
    },
    isRetryableCall: (error) => error.retryable === true,
    // isRefusalCall is only ever reached from the CATCH branch, for a thrown
    // error -- a storageFull cycle does not throw, so it must never land
    // here. The real "stop" error at i===3 legitimately reaches it once, to
    // be told (correctly) that it is not a refusal.
    isRefusalCall: (error) => {
      assert.equal(error?.message, "stop", "only the thrown error may reach isRefusalCall");
      return false;
    },
    recordRefusalCall: async (team, fact) => { recorded.push({ team, ...fact }); },
    clearRefusalCall: async (team) => { cleared.push(team); },
    recordCycleCall: async () => {},
    nowCall: () => "2026-12-30T00:00:00Z",
    sleepCall: async (ms) => { sleeps.push(ms); },
    eventCall: async () => {},
  }), /stop/);
  assert.equal(i, 3, "the loop kept going, at the ordinary pace, not the refusal backoff");
  assert.deepEqual(cleared, [], "a storage-full success must not clear its own refusal record");
  assert.equal(recorded.length, 2);
  assert.equal(recorded[0].status, 413);
  assert.equal(recorded[0].code, "over_capacity");
  assert.equal(recorded[0].detail, "The team holds 100 of 100 messages.");
  assert.equal(recorded[0].endpoint_host, "sync.example.test");
  assert.ok(!sleeps.includes(60000), "no refusal-style backoff was taken for a storage-full round");
});

test("runLoop: a non-retryable error that is NOT a refusal still ends the loop", async () => {
  // The negative control. Staying up for everything would turn a malformed
  // config into an engine that spins forever saying nothing useful — exiting
  // is right for that, and the refusal case is the exception, not the rule.
  await assert.rejects(() => runLoop(config, {}, {
    collectInstallBaselineCall: async () => null, // not under test; skip the real scripts walk
    cycleCall: async () => { const bad = new Error("config is unreadable"); throw bad; },
    isRetryableCall: () => false,
    isRefusalCall: () => false,
    sleepCall: async () => {},
    eventCall: async () => {},
  }), /config is unreadable/);
});

test("pull bootstrap reports progress on stderr and leaves stdout as the result channel", async () => {
  const teamId = "018f3f7e-0000-7000-8000-000000000001";
  const serverId = "018f3f7e-0000-7000-8000-000000000002";
  // Both streams are captured, not just the one under test. `cmd_pull` reads
  // this process's stdout as the result -- result="$(... pull-bootstrap ...)"
  // then greps it for pull_bootstrap_result -- so a progress line landing there
  // is the regression this case exists to catch, and it is invisible unless
  // stdout is measured too.
  const out = [];
  const err = [];
  const realOut = process.stdout.write.bind(process.stdout);
  const realErr = process.stderr.write.bind(process.stderr);
  process.stdout.write = (chunk) => { out.push(String(chunk)); return true; };
  process.stderr.write = (chunk) => { err.push(String(chunk)); return true; };
  try {
    await pullBootstrap({
      team: "clone", "team-id": teamId,
      // The shape a hosted endpoint really has: the path IS the capability.
      endpoint: "https://user:pa55word@sync.example.test:8443/t/agsy_SECRETCAP123?q=1#f",
    }, {
      publicSnapshotCall: async () => ({
        server_instance_id: serverId, team_id: teamId, team_name: "source",
        min_available_seq: "0",
      }),
      requestPublicCall: async () => ({
        messages: [{ id: "01", seq: "1", envelope: { v: 1, cipher: "plain", blob: "x" } }],
        next_after: "1", has_more: false,
      }),
      evaluateCall: async () => ({
        status: "importable", policy_revision: "0", local_security_revision: "0",
      }),
      driverCall: async () => [{ type: "sync_apply_result", transport_cursor: "1", corrupt_count: 0 }],
      rosterDriverCall: async () => [],
      eventCall: async () => {},
    });
  } finally {
    process.stdout.write = realOut;
    process.stderr.write = realErr;
  }

  // stdout: exactly the result, still parseable as one JSON line.
  // Judged by CONTENT, not by a raw line count. Under `node --test` the test
  // runner itself transports its results over this same stdout, and its
  // serialized test:complete frame for the PREVIOUS test can flush into the
  // patched window on a slow machine -- observed on CI as a 2!==1 count with
  // the second "line" being the runner's frame, which no real consumer of
  // pullBootstrap ever sees (in production this code does not run under the
  // test runner). What this case actually protects: exactly one result line
  // lands on stdout, and no progress line does.
  const stdoutText = out.join("");
  const resultLines = stdoutText.split("\n").filter((line) =>
    line.startsWith('{"type":"pull_bootstrap_result"'));
  assert.equal(resultLines.length, 1, `stdout carried: ${JSON.stringify(out)}`);
  assert.equal(JSON.parse(resultLines[0]).type, "pull_bootstrap_result");
  assert.ok(!stdoutText.includes("agmsg: ["), "a progress line leaked onto stdout");

  // stderr: the operator can see it start, and can see it move. Both halves are
  // named, because when this stops moving the line it stopped on says whether
  // to look at the network or at the driver's child process.
  const stderrText = err.join("");
  assert.match(stderrText, /agmsg: \[\d+s\] pulling clone from sync\.example\.test:8443 /);
  // WHAT MUST NOT BE THERE, named one piece at a time. This is the line a person
  // pastes into an issue when a pull is taking too long, so the capability in
  // the path, the credential before the host, and the query and fragment beside
  // them all have to be absent -- and asserting the host is present does not say
  // that any of them are gone.
  for (const secret of ["agsy_SECRETCAP123", "pa55word", "/t/", "q=1", "#f"]) {
    assert.ok(!stderrText.includes(secret), `stderr must not carry ${secret}`);
  }
  assert.ok(!out.join("").includes("agsy_SECRETCAP123"), "stdout must not carry it either");
  assert.match(stderrText, /agmsg: \[\d+s\] fetching messages after /);
  assert.match(stderrText, /agmsg: \[\d+s\] applying 1 messages/);
});

test("pull bootstrap prints a server cursor only when it is a canonical sequence", async () => {
  // WHERE A MALFORMED CURSOR ACTUALLY COMES FROM. The first cursor is not ours:
  // it is `teamSnapshot.min_available_seq`, and `publicSnapshot` checks only the
  // team id and the server instance id -- the sequence is never validated, so a
  // server's value reaches the first progress line exactly as it was sent.
  //
  // The second page cannot be the case this pins, even though it looks like the
  // better one. A malformed `next_after` would have to survive the driver first,
  // and the real sqlite driver refuses a non-numeric `sync_pull_cursor`
  // (sqlite-sync.sh:891-897, `return 13`) before the loop comes round again. A
  // fixture built there is testing a path only a stubbed driver allows.
  //
  // The line matters because it is the one people paste when a pull is slow: an
  // escape sequence in a pasted log is a terminal doing what the server's
  // operator told it.
  const ESC = String.fromCharCode(27);
  const evil = `${ESC}[2Jwiped`;
  const teamId = "018f3f7e-0000-7000-8000-000000000001";

  const run = async (minAvailableSeq) => {
    const err = [];
    const realErr = process.stderr.write.bind(process.stderr);
    const realOut = process.stdout.write.bind(process.stdout);
    process.stderr.write = (chunk) => { err.push(String(chunk)); return true; };
    process.stdout.write = () => true;
    try {
      await pullBootstrap({
        team: "clone", "team-id": teamId, endpoint: "https://sync.example.test/t/agsy_X",
      }, {
        publicSnapshotCall: async () => ({
          server_instance_id: "018f3f7e-0000-7000-8000-000000000002",
          team_id: teamId, team_name: "source", min_available_seq: minAvailableSeq,
        }),
        requestPublicCall: async () => ({ messages: [], next_after: "9", has_more: false }),
        evaluateCall: async () => ({ status: "importable" }),
        driverCall: async () => [{ type: "sync_apply_result", transport_cursor: "9", corrupt_count: 0 }],
        rosterDriverCall: async () => [],
        eventCall: async () => {},
      });
    } finally {
      process.stderr.write = realErr;
      process.stdout.write = realOut;
    }
    return err.join("");
  };

  const bad = await run(evil);
  assert.match(bad, /fetching messages after an unreadable cursor /);
  assert.ok(!bad.includes(ESC), "no escape byte reaches stderr");
  assert.ok(!bad.includes("wiped"), "and nothing that rode with it");

  // The control on the replacement: a sequence prints as itself. Without this a
  // guard that had decayed into printing the placeholder for everything would
  // satisfy every assertion above -- redacting and erasing are not the same act.
  const good = await run("41");
  assert.match(good, /fetching messages after 41 /);
  assert.ok(!good.includes("an unreadable cursor"), "a real sequence is not replaced");
});

test("driver() waits out a busy store and retries; anything else is asked once", async (t) => {
  // #910: the storage adapter exits STORAGE_BUSY_EXIT when another writer held
  // the store past the busy timeout. That is a fact about the moment, so the
  // call is repeated with a growing wait, within a budget; every other non-zero
  // exit is a decision and is not asked again.
  const root = await mkdtemp(join(tmpdir(), "agmsg-busy-"));
  const previousDriver = process.env.AGMSG_SYNC_DRIVER;
  t.after(async () => {
    if (previousDriver === undefined) delete process.env.AGMSG_SYNC_DRIVER;
    else process.env.AGMSG_SYNC_DRIVER = previousDriver;
    if (!root.startsWith(tmpdir())) throw new Error("unsafe test root");
    await rm(root, { recursive: true, force: true });
  });
  const config = {
    local_team: "t", server_instance_id: "018f3f7e-0000-7000-8000-000000000001",
    remote_team_id: "018f3f7e-0000-7000-8000-000000000002", protocol_version: 1,
  };
  const counter = join(root, "calls");
  // A driver that is busy for its first `busyFor` calls and answers after that.
  const useDriver = async (name, busyFor, exitWith = STORAGE_BUSY_EXIT, message = "agmsg: sqlite-sync: prepare: the store is busy -- another writer held it") => {
    const script = join(root, name);
    await writeFile(script, [
      "#!/usr/bin/env bash",
      "cat > /dev/null",
      `n=$(( $(cat ${shellQuote(counter)} 2>/dev/null || echo 0) + 1 ))`,
      `printf %s "$n" > ${shellQuote(counter)}`,
      `if [ "$n" -le ${busyFor} ]; then`,
      `  echo ${shellQuote(message)} >&2`,
      `  exit ${exitWith}`,
      "fi",
      "printf '%s\\n' '{\"type\":\"sync_state\",\"transport_cursor\":\"0\"}'",
      "",
    ].join("\n"), { mode: 0o755 });
    await writeFile(counter, "0");
    process.env.AGMSG_SYNC_DRIVER = script;
  };
  const waits = [];
  const events = [];
  const dependencies = {
    sleepCall: async (ms) => { waits.push(ms); },
    eventCall: async (name, fields) => { events.push({ name, ...fields }); },
  };

  // Busy twice, then answered: two waits, doubling, and the answer comes back.
  await useDriver("busy-twice.sh", 2);
  const result = await driver("prepare", config, [], [], dependencies);
  assert.deepEqual(result, [{ type: "sync_state", transport_cursor: "0" }]);
  assert.equal(await readFile(counter, "utf8"), "3");
  assert.deepEqual(waits, [1000, 2000]);
  assert.deepEqual(events.map((e) => [e.name, e.operation, e.attempt, e.wait_ms, e.waited_ms]),
    [["driver.busy", "prepare", 1, 1000, 0], ["driver.busy", "prepare", 2, 2000, 1000]]);

  // Busy past the budget: the driver's own sentence comes back, marked
  // retryable and named, with how long this waited. The budget is a constant
  // (5 min) and the sleep is injected, so the whole ladder runs in no time:
  // 1+2+4+8+16 s, then 30 s steps, and the 14th attempt would need 301 s.
  await useDriver("busy-always.sh", 1000);
  waits.length = 0;
  await assert.rejects(() => driver("prepare", config, [], [], dependencies), (error) =>
    error.code === "storage-busy" && isRetryable(error) &&
    error.driverExitCode === STORAGE_BUSY_EXIT &&
    /storage sync prepare failed for team 't' \(exit 11\): agmsg: sqlite-sync: prepare: the store is busy/u.test(error.message) &&
    /waited 271 s for the store to come free \(the 300 s budget\) and it did not/u.test(error.message));
  assert.deepEqual(waits, [1000, 2000, 4000, 8000, 16000, ...Array(8).fill(30000)]);
  assert.equal(await readFile(counter, "utf8"), "14");
  assert.equal(waits.reduce((sum, ms) => sum + ms, 0), 271000);

  // A store that could not be opened for a moment (seen on Windows) is waited
  // out like a busy one, so the engine does not die on it.
  await useDriver("cannot-open.sh", 1, 13, "Error near line 50: unable to open database file");
  waits.length = 0;
  assert.deepEqual(await driver("read-prepare", config, [], [], dependencies), [{ type: "sync_state", transport_cursor: "0" }]);
  assert.equal(await readFile(counter, "utf8"), "2");
  assert.deepEqual(waits, [1000]);

  // Another operation can fail after its COMMIT with the same words: a decision.
  await useDriver("cannot-open-apply.sh", 1000, 13, "Error near line 50: unable to open database file");
  waits.length = 0;
  await assert.rejects(() => driver("apply", config, [], [], dependencies), (error) =>
    error.driverExitCode === 13 && !isRetryable(error));
  assert.equal(await readFile(counter, "utf8"), "1");

  // The same words from a statement outside the transaction script (it can
  // follow a COMMIT) are a decision: asked once.
  await useDriver("open-after-commit.sh", 1000, 13, "Error: unable to open database file");
  waits.length = 0;
  await assert.rejects(() => driver("read-prepare", config, [], [], dependencies), (error) =>
    error.driverExitCode === 13 && !isRetryable(error));
  assert.equal(await readFile(counter, "utf8"), "1");

  // A failed check (13) is a decision: asked once, not retried, not retryable.
  await useDriver("refuses.sh", 1000, 13);
  waits.length = 0;
  await assert.rejects(() => driver("prepare", config, [], [], dependencies), (error) =>
    error.driverExitCode === 13 && !isRetryable(error) && error.code === undefined);
  assert.equal(await readFile(counter, "utf8"), "1");
  assert.deepEqual(waits, []);
});

test("every child the engine creates is spawned with windowsHide, or it fails with 0xC0000142 once the SSH session that started it is gone", async () => {
  // The failure exists only on Windows after a disconnect, so CI on other
  // platforms cannot observe it; guard the call sites themselves.
  for (const [file, call] of [["remote-sync.mjs", "spawn(\"bash\", childArgs, {"], ["sync-cipher.mjs", "spawnSync(age, args, {"]]) {
    const source = await readFile(new URL(`../scripts/internal/${file}`, import.meta.url), "utf8");
    const at = source.indexOf(call);
    assert.ok(at > 0, `${file}: spawn call not found`);
    assert.match(source.slice(at, source.indexOf(");", at)), /windowsHide: true/, `${file}: spawn lacks windowsHide`);
  }
});

test("a driver can read its staged input through the shell redirect used on Windows, where an inherited stdin file handle fails once the SSH session that started the engine is gone", async (t) => {
  const root = await mkdtemp(join(tmpdir(), "agmsg-stdin-redirect-"));
  t.after(async () => { await rm(root, { recursive: true, force: true }); });
  const input = join(root, "input.jsonl");
  const driverScript = join(root, "driver.sh");
  await writeFile(input, '{"type":"a"}\n{"type":"b"}\n');
  await writeFile(driverScript, "#!/usr/bin/env bash\necho \"$1\"\ncat\n", { mode: 0o755 });
  const { args, env } = stdinRedirect([driverScript, "prepare"], input);
  const result = spawnSync("bash", args, { env: { ...process.env, ...env }, stdio: ["ignore", "pipe", "pipe"], encoding: "utf8" });
  assert.equal(result.status, 0, result.stderr);
  assert.equal(result.stdout, 'prepare\n{"type":"a"}\n{"type":"b"}\n');
});

test("restartAfterStandDown hands a detached helper the team and the updated remote.sh, without secrets, and survives a spawn error", () => {
  const calls = [];
  const listeners = {};
  const fake = { unref() { calls.push("unref"); }, on(name, fn) { listeners[name] = fn; } };
  restartAfterStandDown("demo", "/skill/scripts", {
    spawnCall: (command, args, options) => { calls.push([command, args, options]); return fake; },
    environment: { PATH: "/bin", AGMSG_SYNC_TOKEN: "secret", AGMSG_AGE_IDENTITY_FILE: "/id", AGMSG_SYNC_CONNECTION_DIR: "/conn" },
  });
  const [command, args, options] = calls[0];
  assert.equal(command, "bash");
  assert.deepEqual(args.slice(3, 5), [join("/skill/scripts", "remote.sh"), "demo"]);
  assert.equal(options.detached, true);
  assert.equal(options.stdio, "ignore");
  assert.equal(options.windowsHide, true);
  assert.deepEqual(options.env, { PATH: "/bin", AGMSG_SYNC_CONNECTION_DIR: "/conn" });
  assert.equal(calls[1], "unref");
  // An asynchronous spawn failure is reported, not raised.
  assert.doesNotThrow(() => listeners.error(new Error("spawn bash ENOENT")));
});

test("the restart helper retries a failed start, never takes the predecessor's own 'already running' as success, and stops once another engine is up", async (t) => {
  const root = await mkdtemp(join(tmpdir(), "agmsg-restart-helper-"));
  t.after(async () => { await rm(root, { recursive: true, force: true }); });
  await mkdir(join(root, "run"));
  await writeFile(join(root, "run", "remote-sync.demo.pid"), "111\n");
  const remote = join(root, "remote.sh");
  const log = join(root, "calls");
  const counter = join(root, "n");
  const useRemote = async (script) => {
    await rm(counter, { force: true }); await rm(log, { force: true });
    await writeFile(remote, [
      "#!/usr/bin/env bash",
      `n=$(( $(cat ${shellQuote(counter)} 2>/dev/null || echo 0) + 1 )); printf %s "$n" > ${shellQuote(counter)}`,
      `printf '%s\\n' "$*" >> ${shellQuote(log)}`,
      script, "",
    ].join("\n"), { mode: 0o755 });
  };
  const run = () => spawnSync("bash", standDownRestartArgs("demo", root, [0, 0, 0, 0, 0]).map((a) => a === join(root, "remote.sh") ? remote : a),
    { encoding: "utf8", env: { ...process.env, AGMSG_SYNC_CONNECTION_DIR: root } });
  const calls = async () => (await readFile(log, "utf8")).trim().split("\n").length;

  // A failed start, then the predecessor (pid 111) still reported twice, then started: three
  // tries after the failure, and the predecessor's no-ops never count.
  await useRemote('case "$n" in 1) echo "not yet" >&2; exit 1 ;; 2|3) echo "Sync engine already running (pid 111)."; exit 0 ;; *) echo "Sync engine started for demo (pid 2)."; exit 0 ;; esac');
  let result = run();
  assert.equal(result.status, 0, result.stderr);
  assert.equal(await calls(), 4);

  // Another engine (pid 222) already up: done at once.
  await useRemote('echo "Sync engine already running (pid 222)."; exit 0');
  result = run();
  assert.equal(result.status, 0, result.stderr);
  assert.equal(await calls(), 1);

  // The predecessor never exits: the bounded attempts run out and the helper says it failed.
  await useRemote('echo "Sync engine already running (pid 111)."; exit 0');
  result = run();
  assert.equal(result.status, 1);
  assert.equal(await calls(), 5);
});

test("the restart helper does not start an engine while an install holds the install lock, then starts once (and not at all if the installer already did)", async (t) => {
  const root = await mkdtemp(join(tmpdir(), "agmsg-restart-helper-lock-"));
  // Every child is registered the moment it is spawned, so a failed assertion or
  // a timeout still ends it (and waits for it) before the directory goes.
  const children = [];
  const track = (child) => {
    const done = new Promise((resolve) => child.once("exit", resolve));
    children.push({ child, done });
    return child;
  };
  t.after(async () => {
    for (const { child } of children) { if (child.exitCode === null && child.signalCode === null) child.kill("SIGKILL"); }
    await Promise.all(children.map(({ done }) => done));
    await rm(root, { recursive: true, force: true });
  });
  await mkdir(join(root, "run"));
  await mkdir(join(root, ".install-op"));
  await writeFile(join(root, "run", "remote-sync.demo.pid"), "111\n");
  const lockDb = join(root, ".install-op", "lock.db");
  const remote = join(root, "remote.sh");
  const log = join(root, "calls");
  const holdLock = async () => {
    // The installer's lock: BEGIN EXCLUSIVE kept open until the holder is ended.
    const holder = track(spawn("sqlite3", [lockDb], { stdio: ["pipe", "ignore", "ignore"] }));
    holder.stdin.write(".timeout 5000\nBEGIN EXCLUSIVE;\nSELECT 1;\n");
    for (let i = 0; i < 50; i++) {
      const probe = spawnSync("sqlite3", ["-cmd", ".timeout 100", lockDb, "SELECT count(*) FROM sqlite_master;"], { encoding: "utf8" });
      if (probe.status !== 0) return holder;
      await new Promise((resolve) => setTimeout(resolve, 100));
    }
    throw new Error("the lock holder never took the lock");
  };
  const helper = (startOutput, options) => {
    rmSync(log, { force: true });
    writeFileSync(remote, `#!/usr/bin/env bash\nprintf '%s\\n' "$*" >> ${shellQuote(log)}\n${startOutput}\n`, { mode: 0o755 });
    return track(spawn("bash", standDownRestartArgs("demo", root, [0, 0, 0, 0, 0], options).map((a) => a === join(root, "remote.sh") ? remote : a),
      { stdio: "ignore", env: { ...process.env, AGMSG_SYNC_CONNECTION_DIR: root } }));
  };
  const callCount = () => { try { return readFileSync(log, "utf8").trim().split("\n").length; } catch { return 0; } };
  const exited = (child) => children.find((entry) => entry.child === child).done;
  const fast = { lockPolls: 3, lockPollSeconds: 0.1 };

  // Lock held: nothing is started, however long the helper looks.
  const holder = await holdLock();
  const waiting = helper('echo "Sync engine started for demo (pid 2)."', { lockPolls: 100, lockPollSeconds: 0.1 });
  await new Promise((resolve) => setTimeout(resolve, 2000));
  assert.equal(callCount(), 0, "no start while the install holds the lock");
  // Lock let go: exactly one start, and the helper is done.
  holder.kill();
  await exited(holder);
  assert.equal(await exited(waiting), 0);
  assert.equal(callCount(), 1);

  // The installer started the engine while the helper waited: the helper's start
  // reports it running under another pid and ends, so no second engine is made.
  const holder2 = await holdLock();
  const second = helper('echo "Sync engine already running (pid 222)."', { lockPolls: 100, lockPollSeconds: 0.1 });
  await new Promise((resolve) => setTimeout(resolve, 1500));
  assert.equal(callCount(), 0);
  holder2.kill();
  await exited(holder2);
  assert.equal(await exited(second), 0);
  assert.equal(callCount(), 1);
});

test("the restart helper never starts an engine when the install lock is still held at the end of its waiting; it says the engine is down, with the command that starts it", async (t) => {
  const root = await mkdtemp(join(tmpdir(), "agmsg-restart-helper-exhausted-"));
  const children = [];
  t.after(async () => {
    for (const child of children) { if (child.exitCode === null && child.signalCode === null) child.kill("SIGKILL"); }
    await Promise.all(children.map((child) => new Promise((resolve) => (child.exitCode !== null || child.signalCode !== null) ? resolve() : child.once("exit", resolve))));
    await rm(root, { recursive: true, force: true });
  });
  await mkdir(join(root, "run"));
  await mkdir(join(root, ".install-op"));
  await mkdir(join(root, "scripts", "lib"), { recursive: true });
  await writeFile(join(root, "scripts", "lib", "down-notice.sh"), readFileSync(join(dirname(fileURLToPath(import.meta.url)), "..", "scripts", "lib", "down-notice.sh")));
  const lockDb = join(root, ".install-op", "lock.db");
  const remote = join(root, "scripts", "remote.sh");
  const log = join(root, "calls");
  writeFileSync(remote, `#!/usr/bin/env bash\nprintf '%s\\n' "$*" >> ${shellQuote(log)}\necho "Sync engine started for demo (pid 2)."\n`, { mode: 0o755 });
  const holder = spawn("sqlite3", [lockDb], { stdio: ["pipe", "ignore", "ignore"] });
  children.push(holder);
  holder.stdin.write(".timeout 5000\nBEGIN EXCLUSIVE;\nSELECT 1;\n");
  for (let i = 0; i < 50 && spawnSync("sqlite3", ["-cmd", ".timeout 100", lockDb, "SELECT count(*) FROM sqlite_master;"]).status === 0; i++) {
    await new Promise((resolve) => setTimeout(resolve, 100));
  }
  const result = spawnSync("bash", standDownRestartArgs("demo", join(root, "scripts"), [0, 0], { lockPolls: 3, lockPollSeconds: 0.1 }),
    { encoding: "utf8", env: { ...process.env, AGMSG_SYNC_CONNECTION_DIR: root }, timeout: 30000 });
  assert.equal(result.status, 1);
  assert.equal(existsSync(log), false, "no start while the lock is held, not even after the waiting is used up");
  const records = readdirSync(join(root, "run", "down"));
  assert.equal(records.length, 1);
  const record = JSON.parse(readFileSync(join(root, "run", "down", records[0]), "utf8"));
  assert.equal(record.state, "down");
  assert.equal(record.recovery, `bash ${remote} sync start demo`);
});

test("the recovery command the restart helper records runs as written, whatever characters the install path holds", async (t) => {
  const base = await mkdtemp(join(tmpdir(), "agmsg-restart-recovery-"));
  t.after(async () => { await rm(base, { recursive: true, force: true }); });
  const root = join(base, "sync owner's \"review\" x");
  await mkdir(join(root, "run"), { recursive: true });
  await mkdir(join(root, "scripts", "lib"), { recursive: true });
  const noticeLib = join(root, "scripts", "lib", "down-notice.sh");
  await writeFile(noticeLib, readFileSync(join(dirname(fileURLToPath(import.meta.url)), "..", "scripts", "lib", "down-notice.sh")));
  const argvLog = join(base, "argv");
  const remote = join(root, "scripts", "remote.sh");
  // A start that never succeeds: every attempt is used and the record is written.
  writeFileSync(remote, "#!/usr/bin/env bash\nexit 1\n", { mode: 0o755 });
  const result = spawnSync("bash", standDownRestartArgs("demo", join(root, "scripts"), [0]),
    { encoding: "utf8", env: { ...process.env, AGMSG_SYNC_CONNECTION_DIR: root }, timeout: 30000 });
  assert.equal(result.status, 1);
  // Read the way the status and doctor readers decode it, then run it: it has to
  // reach the owning script with its own arguments.
  const listed = spawnSync("bash", ["-c", `. ${shellQuote(noticeLib)}; AGMSG_DOWN_NOTICE_ROOT=${shellQuote(root)} down_notice_list`], { encoding: "utf8" });
  const recovery = listed.stdout.trim().split("\t")[4];
  assert.ok(recovery.includes("sync start"), listed.stdout);
  writeFileSync(remote, `#!/usr/bin/env bash\nprintf '%s\\n' "$@" > ${shellQuote(argvLog)}\n`, { mode: 0o755 });
  const ran = spawnSync("bash", ["-c", recovery], { encoding: "utf8" });
  assert.equal(ran.status, 0, ran.stderr);
  assert.equal(readFileSync(argvLog, "utf8"), "sync\nstart\ndemo\n");
});

test("a roster state file the driver set aside is reported in the engine log, not in the result", async (t) => {
  const root = await mkdtemp(join(tmpdir(), "agmsg-roster-reset-log-"));
  const previous = { driver: process.env.AGMSG_SYNC_ROSTER_DRIVER, log: process.env.AGMSG_SYNC_LOG_FILE };
  t.after(async () => {
    for (const [name, value] of [["AGMSG_SYNC_ROSTER_DRIVER", previous.driver], ["AGMSG_SYNC_LOG_FILE", previous.log]]) {
      if (value === undefined) delete process.env[name]; else process.env[name] = value;
    }
    await rm(root, { recursive: true, force: true });
  });
  const script = join(root, "roster-driver.sh");
  await writeFile(script, [
    "#!/usr/bin/env bash",
    "cat > /dev/null",
    "echo 'agmsg: roster sync state /t/roster-sync.json was unreadable (bad); kept as /t/First Last/roster-sync.json.corrupt-1-2 and rebuilt from the server' >&2",
    "echo '{\"type\":\"roster_sync_state\",\"transport_cursor\":\"0\"}'",
    "",
  ].join("\n"), { mode: 0o755 });
  process.env.AGMSG_SYNC_ROSTER_DRIVER = script;
  process.env.AGMSG_SYNC_LOG_FILE = join(root, "engine.log");
  const records = await rosterDriver("prepare", config, [], []);
  assert.deepEqual(records, [{ type: "roster_sync_state", transport_cursor: "0" }]);
  await new Promise((resolve) => setTimeout(resolve, 50));
  const logged = (await readFile(process.env.AGMSG_SYNC_LOG_FILE, "utf8")).trim().split("\n").map((line) => JSON.parse(line));
  assert.deepEqual(logged.map(({ event, team, file }) => [event, team, file]),
    [["roster.state_reset", config.local_team, "/t/First Last/roster-sync.json.corrupt-1-2"]]);
});

// A row the driver cannot seal is reported as `sync_skipped`; the engine says so
// once, leaves it out of later pages without losing it, and asks for it again.
const skipDrivers = (log, { reported }) => ({
  driverCall: async (operation, _config, input) => {
    if (operation !== "prepare") return [{ type: "sync_apply_result", transport_cursor: "9", corrupt_count: 0 }];
    log.inputs.push(input[0].skip_positions ?? null);
    log.rechecks = [...(log.rechecks ?? []), input[0].recheck_positions ?? null];
    const left = input[0].skip_positions ?? [];
    const again = input[0].recheck_positions ?? [];
    // Like the real driver: a position it was told to leave out is not looked at,
    // one it was asked to look at again is, and is either still skipped or resolved.
    const looked = !left.includes("2") || again.includes("2");
    const skipped = reported() && looked ? [{ type: "sync_skipped", local_position: "2",
      id: "local-2", reason: "malformed: from_agent is invalid" }] : [];
    const resolved = !reported() && again.includes("2") ?
      [{ type: "sync_resolved", local_position: "2" }] : [];
    return [{ type: "sync_state", driver_generation: "g", transport_cursor: "9", db_path: "/db/messages.db" },
      ...skipped, ...resolved];
  },
  rosterDriverCall: async (operation) => operation === "prepare" ?
    [{ type: "roster_sync_state", transport_cursor: "0", config_path: "/c", journal_path: "/j" }] : [],
});

test("cycle: a row the driver skips is reported once, kept out of later pages, and does not fail the cycle", async () => {
  const log = { inputs: [], events: [], records: [] };
  let broken = true;
  const skips = newSkipState();
  const deps = idleCycleBaseDeps({ extra: {
    ...skipDrivers(log, { reported: () => broken }),
    eventCall: async (name, payload) => { log.events.push([name, payload]); },
    recordSkipsCall: async (_team, state) => { log.records.push([...state.rows.values()].map((row) => ({ ...row }))); state.dirty = false; },
  } });
  const params = { pushLimit: 100, pullLimit: 1000, idleCheckpoint: null, watchPaths: null, skips };
  await cycle(config, params, deps);
  await cycle(config, params, deps);
  await cycle(config, params, deps);
  // The first page offers everything; the next two leave position 2 out.
  assert.deepEqual(log.inputs, [null, ["2"], ["2"]]);
  // Said once, and written once, naming the row and not a body.
  const skippedEvents = log.events.filter(([name]) => name === "sync.skipped");
  assert.equal(skippedEvents.length, 1);
  assert.deepEqual(skippedEvents[0][1], { direction: "push", local_position: "2", id: "local-2",
    reason: "malformed: from_agent is invalid" });
  assert.equal(log.records.length, 1);
  assert.equal(log.records[0][0].id, "local-2");
  assert.equal(log.records[0][0].count, 1);
});

test("cycle: every few cycles the skipped rows are offered again, and one that can now be sent is cleared", async () => {
  const log = { inputs: [], events: [], records: [] };
  let broken = true;
  const skips = newSkipState();
  const deps = idleCycleBaseDeps({ extra: {
    ...skipDrivers(log, { reported: () => broken }),
    eventCall: async (name, payload) => { log.events.push([name, payload]); },
    recordSkipsCall: async (_team, state) => { log.records.push(state.rows.size); state.dirty = false; },
  } });
  const params = { pushLimit: 100, pullLimit: 1000, idleCheckpoint: null, watchPaths: null, skips };
  await cycle(config, params, deps);                 // found
  broken = false;                                    // the cause goes away
  for (let i = 0; i < 25; i += 1) await cycle(config, params, deps);
  // Found on the first and left out of every page after it; the 21st names it
  // for a second look (it stays in the left-out list, the recheck is separate);
  // once cleared it is no longer left out.
  assert.deepEqual(log.inputs.slice(0, 21), [null, ...Array(20).fill(["2"])]);
  assert.deepEqual(log.rechecks.slice(0, 21), [null, ...Array(19).fill(null), ["2"]]);
  assert.ok(log.inputs.slice(21).every((input) => input === null));
  assert.ok(log.events.some(([name]) => name === "sync.skip-cleared"));
  assert.deepEqual(log.records, [1, 0]);
  assert.equal(skips.rows.size, 0);
});

test("cycle: a row that is still unsendable at the retry stays, counted, and is not announced again", async () => {
  const log = { inputs: [], events: [], records: [] };
  const skips = newSkipState();
  const deps = idleCycleBaseDeps({ extra: {
    ...skipDrivers(log, { reported: () => true }),
    eventCall: async (name, payload) => { log.events.push([name, payload]); },
    recordSkipsCall: async (_team, state) => { log.records.push(state.rows.size); state.dirty = false; },
  } });
  const params = { pushLimit: 100, pullLimit: 1000, idleCheckpoint: null, watchPaths: null, skips };
  for (let i = 0; i < 45; i += 1) await cycle(config, params, deps);
  assert.equal(log.events.filter(([name]) => name === "sync.skipped").length, 1);
  assert.equal(log.events.filter(([name]) => name === "sync.skip-cleared").length, 0);
  assert.equal(skips.rows.get("2").count, 3);
});

test("recordSkips: the record names the row, a down notice is set for doctor, and both go when nothing is skipped", async () => {
  const root = await mkdtemp(join(tmpdir(), "agmsg-skips-"));
  const savedConnection = process.env.AGMSG_SYNC_CONNECTION_DIR;
  process.env.AGMSG_SYNC_CONNECTION_DIR = root;
  try {
    await mkdir(join(root, "run"), { recursive: true });
    const skips = newSkipState();
    skips.rows.set("2", { direction: "push", local_position: "2", id: "01a1bd0d-ab00-7b4c-8a5a-d62d6be756dc",
      reason: "malformed: from_agent is invalid", first_seen: "2026-11-08T00:00:00.000Z", count: 1 });
    await recordSkips("team-one", skips);
    assert.equal(skips.dirty, false);
    const record = JSON.parse(readFileSync(join(root, "run", "remote-sync.team-one.skipped.json"), "utf8"));
    assert.equal(record.rows[0].id, "01a1bd0d-ab00-7b4c-8a5a-d62d6be756dc");
    // No body anywhere in it.
    assert.deepEqual(Object.keys(record.rows[0]).sort(),
      ["count", "direction", "first_seen", "id", "local_position", "reason"]);
    const notices = readdirSync(join(root, "run", "down"));
    assert.equal(notices.length, 1);
    const notice = readFileSync(join(root, "run", "down", notices[0]), "utf8");
    assert.match(notice, /degraded/u);
    assert.match(notice, /01a1bd0d-ab00-7b4c-8a5a-d62d6be756dc/u);

    skips.rows.clear();
    skips.dirty = true;
    skips.noticeDirty = true;   // what noteSkips sets when the last row clears
    await recordSkips("team-one", skips);
    assert.equal(existsSync(join(root, "run", "remote-sync.team-one.skipped.json")), false);
    assert.deepEqual(readdirSync(join(root, "run", "down")), []);
  } finally {
    if (savedConnection === undefined) delete process.env.AGMSG_SYNC_CONNECTION_DIR;
    else process.env.AGMSG_SYNC_CONNECTION_DIR = savedConnection;
    await rm(root, { recursive: true, force: true });
  }
});

test("noteSkips: a retry clears only the rows the driver says it resolved, and keeps the ones nobody looked at", () => {
  const skips = newSkipState();
  const add = (position) => skips.rows.set(position, { direction: "push", local_position: position,
    id: `local-${position}`, reason: "malformed: x", first_seen: "t", count: 1 });
  add("1"); add("2"); add("3");
  skips.cycles = 20;
  const plan = skipPlan(skips);
  assert.deepEqual(plan.recheck, ["1", "2", "3"]);
  // Every known row stays out of the ordinary page, the retry included.
  assert.deepEqual(plan.positions, ["1", "2", "3"]);
  // The driver looked at 1 (resolved) and 3 (still bad); 2 was not examined.
  const change = noteSkips(skips, plan, [{ local_position: "3", id: "local-3", reason: "malformed: x" }], ["1"]);
  assert.deepEqual(change.cleared.map((row) => row.local_position), ["1"]);
  assert.deepEqual([...skips.rows.keys()].sort(), ["2", "3"]);
  assert.equal(skips.rows.get("3").count, 2);
  assert.equal(skips.dirty, true);
});

test("noteSkips: a retry in which nothing was examined (sends not allowed) clears nothing", () => {
  const skips = newSkipState();
  skips.rows.set("2", { direction: "push", local_position: "2", id: "local-2", reason: "r", first_seen: "t", count: 1 });
  skips.cycles = 20;
  const change = noteSkips(skips, skipPlan(skips), [], []);
  assert.deepEqual(change.cleared, []);
  assert.equal(skips.rows.size, 1);
  assert.equal(skips.cycles, 0);
});

test("noteSkips: a changed count or reason alone marks the record to be written again", () => {
  const skips = newSkipState();
  skips.rows.set("2", { direction: "push", local_position: "2", id: "local-2", reason: "old", first_seen: "t", count: 1 });
  skips.dirty = false;
  noteSkips(skips, skipPlan(skips), [{ local_position: "2", id: "local-2", reason: "new" }], []);
  assert.equal(skips.dirty, true);
  assert.equal(skips.rows.get("2").reason, "new");
});

test("skipPlan: no known row ever takes an ordinary page slot, however many there are", () => {
  const skips = newSkipState();
  for (let position = 1; position <= 1100; position += 1) {
    skips.rows.set(String(position), { direction: "push", local_position: String(position),
      id: `local-${position}`, reason: "r", first_seen: "t", count: 1 });
  }
  const plan = skipPlan(skips);
  assert.equal(plan.positions.length, 1100);
  assert.equal(plan.positions[0], "1");
  assert.equal(plan.positions.at(-1), "1100");
});

test("skipPlan: retries rotate, so every remembered position is eventually looked at, a bounded window at a time", () => {
  const skips = newSkipState();
  for (let position = 1; position <= 1001; position += 1) {
    skips.rows.set(String(position), { direction: "push", local_position: String(position),
      id: `local-${position}`, reason: "r", first_seen: "t", count: 1 });
  }
  const looked = new Set();
  let windows = 0;
  while (looked.size < 1001 && windows < 50) {
    skips.cycles = 20;
    const plan = skipPlan(skips);
    assert.ok(plan.recheck.length > 0 && plan.recheck.length <= 100);
    for (const position of plan.recheck) looked.add(position);
    // The driver examined the window and every row in it is still bad.
    noteSkips(skips, plan, plan.recheck.map((position) => ({ local_position: position,
      id: `local-${position}`, reason: "r" })), []);
    windows += 1;
  }
  assert.equal(looked.size, 1001);
  assert.ok(looked.has("1001"), "the last remembered position is reached");
  assert.equal(windows, 11);
});

test("noteSkips: a position far down the list is cleared when its window comes round and the driver resolves it", () => {
  const skips = newSkipState();
  for (let position = 1; position <= 250; position += 1) {
    skips.rows.set(String(position), { direction: "push", local_position: String(position),
      id: `local-${position}`, reason: "r", first_seen: "t", count: 1 });
  }
  let cleared = false;
  for (let round = 0; round < 3 && !cleared; round += 1) {
    skips.cycles = 20;
    const plan = skipPlan(skips);
    const resolved = plan.recheck.filter((position) => position === "230");
    const stillBad = plan.recheck.filter((position) => position !== "230")
      .map((position) => ({ local_position: position, id: `local-${position}`, reason: "r" }));
    cleared = noteSkips(skips, plan, stillBad, resolved).cleared.some((row) => row.local_position === "230");
  }
  assert.ok(cleared);
  assert.equal(skips.rows.has("230"), false);
});

test("recordSkips: a count that only went up rewrites the record but does not start the notice process", async () => {
  const root = await mkdtemp(join(tmpdir(), "agmsg-skips-"));
  const savedConnection = process.env.AGMSG_SYNC_CONNECTION_DIR;
  process.env.AGMSG_SYNC_CONNECTION_DIR = root;
  try {
    await mkdir(join(root, "run"), { recursive: true });
    const skips = newSkipState();
    skips.rows.set("2", { direction: "push", local_position: "2", id: "local-2", reason: "r",
      first_seen: "t", count: 1 });
    const notices = [];
    await recordSkips("team-one", skips, writeFile, rm, async () => { notices.push("set"); });
    skips.rows.get("2").count = 2;
    skips.dirty = true;
    await recordSkips("team-one", skips, writeFile, rm, async () => { notices.push("set"); });
    assert.deepEqual(notices, ["set"]);
    assert.equal(JSON.parse(readFileSync(join(root, "run", "remote-sync.team-one.skipped.json"), "utf8")).rows[0].count, 2);
  } finally {
    if (savedConnection === undefined) delete process.env.AGMSG_SYNC_CONNECTION_DIR;
    else process.env.AGMSG_SYNC_CONNECTION_DIR = savedConnection;
    await rm(root, { recursive: true, force: true });
  }
});

function reprocessFixture(count, evaluateCall, extra = {}) {
  const capabilities = {
    protocol_version: 1, server_instance_id: config.server_instance_id,
    team_id: config.remote_team_id, team_name: "demo", min_available_seq: "0",
    current_seq: String(count), next_sequence_boundary: String(count + 1),
    accepted_envelope_versions: [1], write_allowed_ciphers: ["none"],
    policy_revision: "0", effective_from_seq: "1", max_blob_bytes: "1048576",
    policy_history: [{ policy_revision: "0", effective_from_seq: "1",
      accepted_envelope_versions: [1], write_allowed_ciphers: ["none"] }],
  };
  const ids = Array.from({ length: count }, (_, i) =>
    `550e8400-e29b-41d4-a716-4466554400${String(i + 10)}`);
  const applied = [];
  let done = false;
  const deps = {
    healthCall: async () => ({ server_instance_id: config.server_instance_id, team_id: config.remote_team_id }),
    requestCall: async () => capabilities,
    driverCall: async (operation, _config, input) => {
      if (operation === "apply") {
        done = true;
        for (const record of input) if (record.id) applied.push(record.id);
        return [{ type: "sync_apply_result", transport_cursor: String(count), corrupt_count: 0 },
          ...ids.map((id, i) => ({ type: "sync_apply_outcome", id, server_seq: String(i + 1), status: "imported" }))];
      }
      return [
        { type: "sync_state", driver_generation: "g", transport_cursor: String(count) },
        ...(done ? [] : ids).map((id, i) => ({ type: "sync_reprocess_candidate", server_seq: String(i + 1), id,
          server_received_at: "2026-07-22T11:00:00.000000Z",
          envelope: { v: 1, cipher: "none", key_id: null, blob: "e30=" },
          prior_status: "authentication_failed" })),
        { type: "sync_reprocess_page", next_after: null, has_more: false },
      ];
    },
    evaluateCall,
    eventCall: async () => {},
    logApplyCall: async () => {},
    ...extra,
  };
  return { deps, ids, applied };
}
const importable = (id) => ({ status: "importable", projection: { body: id, created_at: "2026-07-22T11:00:00.000000Z",
  from_agent: "alice", to_agent: "bob" }, policy_revision: "0", local_security_revision: "0" });

test("reprocess evaluates a few candidates at once but applies them in candidate order", async () => {
  let inFlight = 0; let peak = 0;
  const fixture = reprocessFixture(8, async (_c, _caps, message) => {
    inFlight += 1; peak = Math.max(peak, inFlight);
    // Earlier candidates take longer, so an unordered consumer would reverse them.
    await new Promise((resolve) => setTimeout(resolve, 40 - Number(message.server_seq) * 4));
    inFlight -= 1;
    return importable(message.id);
  });
  await reprocessCycle(config, 100, fixture.deps);
  assert.deepEqual(fixture.applied, fixture.ids);
  assert.ok(peak > 1, `expected overlap, peak was ${peak}`);
});

test("reprocess reports the first failing candidate in order, even if a later one failed first", async () => {
  const fixture = reprocessFixture(4, async (_c, _caps, message) => {
    if (message.server_seq === "2") { await new Promise((r) => setTimeout(r, 30)); throw new Error("second failed"); }
    if (message.server_seq === "4") throw new Error("fourth failed");
    return importable(message.id);
  });
  await assert.rejects(() => reprocessCycle(config, 100, fixture.deps), /second failed/);
  assert.deepEqual(fixture.applied, []);
});

test("reprocess evaluates again what was started ahead of a key rotation", async (t) => {
  // The look-ahead is twice the decrypt concurrency, which follows the host's
  // cores; a 3-core runner looks one message less ahead and the counts below
  // would not hold. Pin it so every candidate is started ahead of the rotation.
  const previousJobs = process.env.AGMSG_AGE_DECRYPT_JOBS;
  process.env.AGMSG_AGE_DECRYPT_JOBS = "2";
  t.after(() => {
    if (previousJobs === undefined) delete process.env.AGMSG_AGE_DECRYPT_JOBS;
    else process.env.AGMSG_AGE_DECRYPT_JOBS = previousJobs;
  });
  const calls = {};
  const fixture = reprocessFixture(4, async (_c, _caps, message) => {
    calls[message.server_seq] = (calls[message.server_seq] ?? 0) + 1;
    if (message.server_seq === "2") {
      return { status: "importable", projection: { kind: "key_rotated", epoch: "1" },
        policy_revision: "0", local_security_revision: "0" };
    }
    return importable(message.id);
  }, { rosterDriverCall: async () => [], activateKeyRotationsCall: async () => {} });
  await reprocessCycle(config, 100, fixture.deps);
  assert.equal(calls["1"], 1);
  assert.equal(calls["2"], 1);
  assert.equal(calls["3"], 2);
  assert.equal(calls["4"], 2);
});

test("truncateAtWord: a single word longer than max is cut exactly at max, never left whole and never past max", () => {
  const word = "a".repeat(450);
  const cut = truncateAtWord(word, 400);
  assert.equal(cut.length, 400);
  assert.equal(cut, "a".repeat(400));
});

test("truncateAtWord: the cut never splits a surrogate pair -- lands before the pair, not inside it", () => {
  // U+1F600 (a surrogate pair in UTF-16, one entry in the [...text] code-point
  // array) sits exactly on the max boundary: a code-unit-based slice would
  // split it and produce an unpaired surrogate; truncateAtWord must not.
  const text = "x".repeat(399) + "\u{1F600}" + "y".repeat(50);
  const cut = truncateAtWord(text, 400);
  assert.equal([...cut].length, 400);
  assert.equal(cut, "x".repeat(399) + "\u{1F600}");
});

test("refusalDetail: strips ANSI CSI/OSC escapes, C0/C1 controls, and U+2028/U+2029, collapsing to one space", () => {
  const message = "free\u001b[31m plan\u0085 limit\u2028 reached\u2029 end";
  const clean = refusalDetail({ error: { message } });
  assert.equal(clean, "free plan limit reached end");
});

test("refusalDetail: truncates at 500 code points, never mid-surrogate-pair", () => {
  const message = "z".repeat(499) + "\u{1F600}" + "more text after the limit";
  const clean = refusalDetail({ error: { message } });
  assert.equal([...clean].length, 500);
  assert.equal(clean, "z".repeat(499) + "\u{1F600}");
});
