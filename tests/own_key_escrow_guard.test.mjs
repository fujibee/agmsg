// This suite uses made-up local keys and a recording loopback server only.
// No recovery, platform secure store, install, or live service is invoked.
import { isolateTerminalEnv } from "./fixture-env.mjs";
isolateTerminalEnv();
import test from "node:test";
import assert from "node:assert/strict";
import http from "node:http";
import { createHash, createPublicKey, verify } from "node:crypto";
import { execFile } from "node:child_process";
import { promisify } from "node:util";
import { mkdir, mkdtemp, readFile, writeFile, copyFile } from "node:fs/promises";
import { tmpdir } from "node:os";
import { dirname, join } from "node:path";
import { fileURLToPath } from "node:url";
import { canonicalJson, initialAgeSnapshot, nextLocalAgeSnapshot } from "../scripts/internal/remote-sync.mjs";
import { adopt, ensureDevice } from "../scripts/internal/device-token.mjs";

const exec = promisify(execFile);
const scripts = process.env.AGMSG_GUARD_TEST_SCRIPTS ?? join(dirname(fileURLToPath(import.meta.url)), "..", "scripts");
const TEAM = "018f3f7e-2222-7000-8000-000000000002";
const INSTANCE = "018f3f7e-1111-7000-8000-000000000001";
const NOW = "2026-12-29T00:00:00Z";

async function fixture(t, mode = "own", options = {}) {
  const root = await mkdtemp(join(tmpdir(), "agmsg-own-guard-"));
  const bodies = [];
  let reads = 0;
  const server = http.createServer(async (request, response) => {
    const chunks = [];
    for await (const chunk of request) chunks.push(chunk);
    const raw = Buffer.concat(chunks).toString();
    const send = (status, value) => {
      response.writeHead(status, { "content-type": "application/json", "agmsg-protocol-version": "1" });
      response.end(JSON.stringify(value));
    };
    if (request.url === "/v1/token") return send(200, { access_token: "fixture-access-token", expires_in: 900, expires_at: new Date(Date.now() + 900000).toISOString() });
    if (request.url === "/v1/capabilities") return send(200, {
      protocol_version: 1, server_instance_id: INSTANCE, team_id: TEAM,
      current_seq: "3", min_available_seq: "0", policy_revision: "0", effective_from_seq: "1",
      next_sequence_boundary: "4", max_blob_bytes: "1048576",
      accepted_envelope_versions: [1], write_allowed_ciphers: ["age-v1"],
      policy_history: [{ policy_revision: "0", effective_from_seq: "1",
        accepted_envelope_versions: [1], write_allowed_ciphers: ["age-v1"] }],
    });
    if (request.url === "/v1/account/key") return send(404, { error: { code: "no_account_key" } });
    if (request.url === "/v1/keys/bundle") {
      reads += 1;
      if (options.unavailable) { request.socket.destroy(); return; }
      return options.held ? send(200, options.held) : send(409, { error: { code: "no_team_key" } });
    }
    if (request.url === "/v1/keys/epochs" && request.method === "POST") {
      const body = JSON.parse(raw);
      bodies.push(body);
      options.held = { epochs: Array.from({ length: body.epoch }, (_, index) => index + 1),
        snapshot_sha256: createHash("sha256").update(Buffer.from(body.snapshot_b64, "base64")).digest("hex") };
      return send(201, { protocol_version: 1, team_id: TEAM, status: "registered", epoch: body.epoch });
    }
    if (request.url === "/v1/health" || request.url === "/health") return send(200, { status: "ok", database: "ok", server_instance_id: INSTANCE, team_id: TEAM, features: ["device-approval", "key-escrow"] });
    return send(404, { error: { code: "not_found" } });
  });
  await new Promise(resolve => server.listen(0, "127.0.0.1", resolve));
  t.after(() => new Promise(resolve => server.close(resolve)));
  const origin = `http://127.0.0.1:${server.address().port}`;
  // Device and team keys are generated for this fixture. The device key file
  // mode is explicitly disabled here so no ambient key file is ever opened.
  const oldKeyFile = process.env.AGMSG_KEY_FILE;
  delete process.env.AGMSG_KEY_FILE;
  let device;
  try {
    device = ensureDevice(root);
    await adopt(origin, root, "fixture-device", "fixture-nonce");
  } finally {
    if (oldKeyFile === undefined) delete process.env.AGMSG_KEY_FILE;
    else process.env.AGMSG_KEY_FILE = oldKeyFile;
  }
  const current = { key_id: "fixture-key", epoch_revision: 0, writer_generation: 0,
    recipient: device.recipient, previous_snapshot_sha256: null, created_at: NOW };
  const config = { name: "t", team_id: TEAM, remote_key: { current, epochs: [current] },
    remote_binding: { endpoint: origin, remote_team_id: TEAM, server_instance_id: INSTANCE,
      protocol_version: 1, cipher_profile: "age-v1", capabilities: { write_allowed_ciphers: ["age-v1"] }, connected_at: NOW, disconnected_at: null,
      ...(mode === null ? {} : { team_mode: mode }) } };
  await mkdir(join(root, "teams", "t"), { recursive: true });
  await mkdir(join(root, "run", "remote-credentials", "t", "keys"), { recursive: true });
  await copyFile(device.age_identity_file, join(root, "run", "remote-credentials", "t", "keys", "fixture-key.key"));
  await writeFile(join(root, "teams", "t", "config.json"), JSON.stringify(config));
  await writeFile(join(root, "run", "sync-mode"), "standalone\n");
  const env = { ...process.env, AGMSG_SYNC_CONNECTION_DIR: root, SKILL_DIR: root,
    AGMSG_STORAGE_PATH: join(root, "db"), AGMSG_INSTALL_DIR: root, AGMSG_KEY_FILE: "",
    AGMSG_SELF_NAME: "off", AGMSG_TEST_REAPPROVE_NO_ENGINE: "1" };
  const run = async (...args) => {
    try { const result = await exec("bash", [join(scripts, "remote.sh"), ...args], { env, timeout: 20000 }); return { code: 0, ...result }; }
    catch (error) { return { code: error.code, stdout: error.stdout ?? "", stderr: error.stderr ?? "" }; }
  };
  const body = async (...args) => {
    try { const result = await exec("bash", [join(scripts, "remote-sync.sh"), "escrow-epoch-body", "--team", "t", "--epoch", "1", "--team-id", TEAM, ...args], { env, timeout: 20000 }); return { code: 0, ...result }; }
    catch (error) { return { code: error.code, stdout: error.stdout ?? "", stderr: error.stderr ?? "" }; }
  };
  const snapshot = async () => {
    const path = join(root, "snapshot.json");
    await exec("bash", [join(scripts, "remote-sync.sh"), "export-age-snapshot", "--team", "t", "--out", path], { env, timeout: 20000 });
    return (await readFile(path, "utf8")).trim();
  };
  const advance = async () => {
    const base = initialAgeSnapshot(config, "t");
    const previousKeyFile = process.env.AGMSG_KEY_FILE;
    delete process.env.AGMSG_KEY_FILE;
    let nextDevice;
    try { nextDevice = ensureDevice(join(root, "next-made-up-key")); }
    finally {
      if (previousKeyFile === undefined) delete process.env.AGMSG_KEY_FILE;
      else process.env.AGMSG_KEY_FILE = previousKeyFile;
    }
    const staged = { key_id: "fixture-key-2", epoch_revision: 1, writer_generation: 1,
      recipient: nextDevice.recipient, previous_snapshot_sha256: createHash("sha256").update(canonicalJson(base)).digest("hex") };
    config.remote_key.epochs.push(staged);
    const next = nextLocalAgeSnapshot({ age_v1: { epoch_snapshots: [base] } }, config, {
      epoch: "1", key_id: staged.key_id, fingerprint: createHash("sha256").update(staged.recipient).digest("hex"), server_seq: "3" });
    assert.ok(next);
    await writeFile(join(root, "teams", "t", "config.json"), JSON.stringify(config));
    const nextKey = join(root, "run", "remote-credentials", "t", "keys", "fixture-key-2.key");
    await copyFile(nextDevice.age_identity_file, nextKey);
    const basePath = join(root, "base-snapshot.json"), nextPath = join(root, "next-snapshot.json");
    await writeFile(basePath, canonicalJson(base));
    await writeFile(nextPath, canonicalJson(next));
    await exec("bash", [join(scripts, "remote-sync.sh"), "configure", "--team", "t", "--server", origin,
      "--team-id", TEAM, "--minimum-security", "e2ee-required", "--cipher", "age-v1",
      "--age-snapshot", basePath, "--age-snapshot", nextPath,
      "--age-checkpoint", `1:${createHash("sha256").update(canonicalJson(next)).digest("hex")}`,
      "--age-confirmation", "operator-live", "--age-identity", `fixture-key=${join(root, "run", "remote-credentials", "t", "keys", "fixture-key.key")}`,
      "--age-identity", `fixture-key-2=${nextKey}`], { env, timeout: 20000 });
  };
  return { root, origin, bodies, run, body, snapshot, advance, setHeld(value) { options.held = value; }, setQueryUnavailable() { options.unavailable = true; }, device, get reads() { return reads; } };
}

test("own-key manual publish never puts a readable made-up key on the recording server", async t => {
  const f = await fixture(t, "own");
  const result = await f.run("escrow-publish", "t");
  assert.equal(f.bodies.length, 0, `received ${f.bodies.length} epoch POST(s), readable identity: ${f.bodies.some(b => typeof b.identity === "string")}; command exit ${result.code}`);
  assert.match(result.stdout + result.stderr, /keeps its own key.*Nothing was sent/s);
});

test("the body builder refuses own-key material before any key body reaches stdout", async t => {
  const f = await fixture(t, "own");
  const result = await f.body();
  assert.notEqual(result.code, 0);
  assert.doesNotMatch(result.stdout, /"identity"\s*:|AGE-SECRET-KEY-/);
  assert.match(result.stderr, /keeps its own key/);
  assert.equal(f.bodies.length, 0);
});

test("an older binding with no kind and no connect record cannot publish its first key", async t => {
  const f = await fixture(t, null);
  const result = await f.run("escrow-publish", "t");
  assert.equal(f.bodies.length, 0);
  assert.match(result.stdout + result.stderr, /Could not tell whether team 't' keeps its own key/);
});

test("ordinary first key and a repeated publication still reach the recording server", async t => {
  const f = await fixture(t, "default");
  await f.run("escrow-publish", "t");
  assert.equal(f.bodies.length, 1);
  await f.run("escrow-publish", "t");
  assert.equal(f.bodies.length, 2);
  assert.equal(typeof f.bodies[0].identity, "string");
  const body = f.bodies[0];
  assert.deepEqual(Object.keys(body).sort(), ["epoch", "identity", "key_id", "recipient", "sig", "snapshot_b64"]);
  const snapshot = Buffer.from(body.snapshot_b64, "base64");
  const signed = Buffer.from(`agmsg-epoch-v1\n${TEAM}\n1\nfixture-key\n${createHash("sha256").update(snapshot).digest("hex")}`);
  const publicKey = createPublicKey({ format: "der", type: "spki", key: Buffer.concat([
    Buffer.from("302a300506032b6570032100", "hex"), Buffer.from(f.device.sign_pub, "base64url")]) });
  assert.equal(verify(null, signed, publicKey, Buffer.from(body.sig, "base64url")), true);
});


test("own-key engine retry does not publish even when the fake server claims to hold an epoch", async t => {
  const f = await fixture(t, "own", { held: { epochs: [1], snapshot_sha256: "a".repeat(64) } });
  await f.run("escrow-sync", "t");
  assert.equal(f.bodies.length, 0);
});

test("an older connect's matching pending record permits the first key and its retry", async t => {
  const f = await fixture(t, null);
  await writeFile(join(f.root, "run", "remote-credentials", "escrow-pending.t"),
    `escrow-pending-v1\n${f.origin}\n${f.origin}\nall\n`, { mode: 0o600 });
  await f.run("escrow-publish", "t");
  assert.equal(f.bodies.length, 1);
});

test("a pending record for another server cannot authorize an old binding's first key", async t => {
  const f = await fixture(t, null);
  await writeFile(join(f.root, "run", "remote-credentials", "escrow-pending.t"),
    `escrow-pending-v1\nhttps://another.example\nhttps://another.example\nall\n`, { mode: 0o600 });
  await f.run("escrow-publish", "t");
  assert.equal(f.bodies.length, 0);
});

test("a legacy retry is allowed only when the server names a snapshot from this team's confirmed history", async t => {
  const f = await fixture(t, null);
  const snapshot = await f.snapshot();
  f.setHeld({ epochs: [1], snapshot_sha256: createHash("sha256").update(snapshot).digest("hex") });
  await f.run("escrow-publish", "t");
  assert.equal(f.bodies.length, 1);
});

test("a server's unknown snapshot cannot induce a legacy client to publish a readable key", async t => {
  const f = await fixture(t, null, { held: { epochs: [1], snapshot_sha256: "f".repeat(64) } });
  await f.run("escrow-publish", "t");
  assert.equal(f.bodies.length, 0);
});


test("a legacy body without a bound team is refused before reading its identity path", async t => {
  const f = await fixture(t, null);
  const result = await f.body();
  assert.notEqual(result.code, 0);
  assert.doesNotMatch(result.stdout, /"identity"\s*:|AGE-SECRET-KEY-/);
  assert.equal(f.bodies.length, 0);
});


test("own-key intent wins even when the server names a matching confirmed snapshot", async t => {
  const f = await fixture(t, "own");
  const snapshot = await f.snapshot();
  f.setHeld({ epochs: [1], snapshot_sha256: createHash("sha256").update(snapshot).digest("hex") });
  await f.run("escrow-publish", "t");
  assert.equal(f.bodies.length, 0);
  assert.equal(f.reads, 0, "the local decision wins before asking the server");
});

test("own-key intent wins over an unfinished connect record", async t => {
  const f = await fixture(t, "own");
  await writeFile(join(f.root, "run", "remote-credentials", "escrow-pending.t"),
    `escrow-pending-v1\n${f.origin}\n${f.origin}\nall\n`, { mode: 0o600 });
  await f.run("escrow-publish", "t");
  assert.equal(f.bodies.length, 0);
});

test("a legacy key is not published when the server cannot be reached", async t => {
  const f = await fixture(t, null);
  // An existing listener that drops the key query exercises the transport
  // failure without risking a connection to any external host.
  f.setQueryUnavailable();
  const result = await f.run("escrow-publish", "t");
  assert.equal(f.bodies.length, 0);
  assert.match(result.stdout + result.stderr, /nothing was sent/);
});


for (const kind of ["default", null]) test(`ordinary confirmed rotation and retry retain publication on a ${kind ?? "legacy"} binding`, async t => {
  const f = await fixture(t, kind);
  if (kind === null) await writeFile(join(f.root, "run", "remote-credentials", "escrow-pending.t"),
    `escrow-pending-v1\n${f.origin}\n${f.origin}\nall\n`, { mode: 0o600 });
  await f.run("escrow-publish", "t");
  assert.deepEqual(f.bodies.map(body => body.epoch), [1]);
  await f.advance();
  await f.run("escrow-sync", "t");
  assert.deepEqual(f.bodies.map(body => body.epoch), [1, 2]);
  await f.run("escrow-sync", "t");
  assert.deepEqual(f.bodies.map(body => body.epoch), [1, 2, 2]);
});
