// This suite uses made-up local keys and a recording loopback server only.
// No recovery, platform secure store, install, or live service is invoked.
import { isolateTerminalEnv } from "./fixture-env.mjs";
isolateTerminalEnv();
import test from "node:test";
import assert from "node:assert/strict";
import http from "node:http";
import { createHash, createPublicKey, verify } from "node:crypto";
import { execFile, spawn } from "node:child_process";
import { promisify } from "node:util";
import { mkdir, mkdtemp, readFile, writeFile, copyFile, access } from "node:fs/promises";
import { tmpdir } from "node:os";
import { dirname, join } from "node:path";
import { fileURLToPath } from "node:url";
import { canonicalJson, initialAgeSnapshot, nextLocalAgeSnapshot, runEscrowSync } from "../scripts/internal/remote-sync.mjs";
import { adopt, ensureDevice } from "../scripts/internal/device-token.mjs";

const exec = promisify(execFile);
const scripts = process.env.AGMSG_GUARD_TEST_SCRIPTS ?? join(dirname(fileURLToPath(import.meta.url)), "..", "scripts");
const TEAM = "018f3f7e-2222-7000-8000-000000000002";
const INSTANCE = "018f3f7e-1111-7000-8000-000000000001";
const NOW = "2026-12-29T00:00:00Z";

async function fixture(t, mode = "own", options = {}) {
  const root = await mkdtemp(join(tmpdir(), "agmsg-own-guard-"));
  const bodies = [];
  let reads = 0, accountPub;
  const server = http.createServer(async (request, response) => {
    const chunks = [];
    for await (const chunk of request) chunks.push(chunk);
    const raw = Buffer.concat(chunks).toString();
    const send = (status, value) => {
      response.writeHead(status, { "content-type": "application/json", "agmsg-protocol-version": "1" });
      response.end(JSON.stringify(value));
    };
    if (request.url === "/v1/token") return send(200, { access_token: "fixture-access-token", expires_in: 900, expires_at: new Date(Date.now() + 900000).toISOString() });
    const capabilities = {
      protocol_version: 1, server_instance_id: INSTANCE, team_id: TEAM,
      current_seq: "3", min_available_seq: "0", policy_revision: "0", effective_from_seq: "1",
      next_sequence_boundary: "4", max_blob_bytes: "1048576",
      accepted_envelope_versions: [1], write_allowed_ciphers: ["age-v1"],
      policy_history: [{ policy_revision: "0", effective_from_seq: "1",
        accepted_envelope_versions: [1], write_allowed_ciphers: ["age-v1"] }],
    };
    if (request.url === "/v1/capabilities") return send(200, capabilities);
    if (request.url === "/v1/connect") return send(200, { ...capabilities, team_name: "t", cipher_profile: "age-v1" });
    if (request.url === "/v1/members") return send(200, { protocol_version: 1, server_instance_id: INSTANCE,
      team_id: TEAM, members_revision: "0", min_available_seq: "0", members: [] });
    if (request.url === "/v1/account/key") return options.accountMode
      ? send(200, { account_key_version: 1, account_pub: accountPub })
      : send(404, { error: { code: "no_account_key" } });
    if (request.url === `/v1/teams/${TEAM}/devices`) return send(200,
      { devices: [{ device_id: "fixture-device", recipient: accountPub, state: "ok" }] });
    if (request.url === "/v1/keys/bundle") {
      reads += 1;
      if (options.unavailable) { request.socket.destroy(); return; }
      if (options.noAnswer) { response.destroy(); return; }
      if (options.denied) return send(404, { error: { code: "not_found" } });
      if (options.limited) { response.setHeader("retry-after", "1"); return send(429, { error: { code: "rate_limited" }, retry_after_s: 1 }); }
      return options.held ? send(200, options.held) : send(409, { error: { code: "no_team_key" } });
    }
    if (request.url === "/v1/keys/epochs" && request.method === "POST") {
      const body = JSON.parse(raw);
      bodies.push(body);
      options.held = { epochs: Array.from({ length: body.epoch }, (_, index) => index + 1),
        snapshot_sha256: createHash("sha256").update(Buffer.from(body.snapshot_b64, "base64")).digest("hex"),
        ...(body.v === 2 ? { format: "agmsg_age_v1_handoff", bundle: body.device_copies[0].sealed_b64 } : {}) };
      return send(201, { protocol_version: 1, team_id: TEAM, status: "registered", epoch: body.epoch });
    }
    if (request.url === "/v1/health" || request.url === "/health") return send(200, { status: "ok", database: "ok", server_instance_id: INSTANCE, team_id: TEAM, features: ["device-approval", "key-escrow", "team-mode-header"] });
    return send(404, { error: { code: "not_found" } });
  });
  await new Promise(resolve => server.listen(0, "127.0.0.1", resolve));
  let cleanup = () => new Promise(resolve => server.close(resolve));
  t.after(() => cleanup());
  const origin = `http://127.0.0.1:${server.address().port}`;
  // Device and team keys are generated for this fixture. The device key file
  // mode is explicitly disabled here so no ambient key file is ever opened.
  const oldKeyFile = process.env.AGMSG_KEY_FILE;
  delete process.env.AGMSG_KEY_FILE;
  let device;
  try {
    device = ensureDevice(root);
    accountPub = device.recipient;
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
  await writeFile(join(root, "config.json"), JSON.stringify({ storage: "sqlite" }));
  await writeFile(join(root, "run", "sync-mode"), "standalone\n");
  const env = { ...process.env, AGMSG_SYNC_CONNECTION_DIR: root, SKILL_DIR: root,
    AGMSG_STORAGE_PATH: join(root, "db"), AGMSG_CONFIG: join(root, "config.json"), AGMSG_INSTALL_DIR: root, AGMSG_KEY_FILE: "",
    AGMSG_SELF_NAME: "off", AGMSG_DUET_IN_ACTION: "1", AGMSG_TEST_REAPPROVE_NO_ENGINE: "1" };
  const run = async (...args) => {
    try { const result = await exec("bash", [join(scripts, "remote.sh"), ...args], { env, timeout: 20000 }); return { code: 0, ...result }; }
    catch (error) { return { code: error.code, stdout: error.stdout ?? "", stderr: error.stderr ?? "" }; }
  };
  cleanup = async () => { await run("sync", "stop", "t"); server.closeAllConnections(); await new Promise(resolve => server.close(resolve)); };
  const body = async (...args) => {
    try { const result = await exec("bash", [join(scripts, "remote-sync.sh"), "escrow-epoch-body", "--team", "t", "--epoch", "1", "--team-id", TEAM, ...args], { env, timeout: 20000 }); return { code: 0, ...result }; }
    catch (error) { return { code: error.code, stdout: error.stdout ?? "", stderr: error.stderr ?? "" }; }
  };
  const snapshot = async () => {
    const path = join(root, "snapshot.json");
    await exec("bash", [join(scripts, "remote-sync.sh"), "export-age-snapshot", "--team", "t", "--out", path], { env, timeout: 20000 });
    return (await readFile(path, "utf8")).trim();
  };
  const advance = async (count = 2) => {
    const base = initialAgeSnapshot(config, "t");
    const chain = [base];
    const paths = [], identities = [`fixture-key=${join(root, "run", "remote-credentials", "t", "keys", "fixture-key.key")}`];
    for (let revision = 1; revision < count; revision += 1) {
      const previousKeyFile = process.env.AGMSG_KEY_FILE;
      delete process.env.AGMSG_KEY_FILE;
      let nextDevice;
      try { nextDevice = ensureDevice(join(root, `next-made-up-key-${revision}`)); }
      finally {
        if (previousKeyFile === undefined) delete process.env.AGMSG_KEY_FILE;
        else process.env.AGMSG_KEY_FILE = previousKeyFile;
      }
      const keyId = `fixture-key-${revision + 1}`;
      const staged = { key_id: keyId, epoch_revision: revision, writer_generation: revision,
        recipient: nextDevice.recipient, previous_snapshot_sha256: createHash("sha256").update(canonicalJson(chain.at(-1))).digest("hex") };
      config.remote_key.epochs.push(staged);
      const next = nextLocalAgeSnapshot({ age_v1: { epoch_snapshots: chain } }, config, {
        epoch: String(revision), key_id: keyId, fingerprint: createHash("sha256").update(staged.recipient).digest("hex"), server_seq: String(revision * 3) });
      assert.ok(next);
      chain.push(next);
      const nextKey = join(root, "run", "remote-credentials", "t", "keys", `${keyId}.key`);
      await copyFile(nextDevice.age_identity_file, nextKey);
      identities.push(`${keyId}=${nextKey}`);
    }
    await writeFile(join(root, "teams", "t", "config.json"), JSON.stringify(config));
    for (let i = 0; i < chain.length; i += 1) {
      const path = join(root, `snapshot-${i}.json`);
      await writeFile(path, canonicalJson(chain[i])); paths.push(path);
    }
    await exec("bash", [join(scripts, "remote-sync.sh"), "configure", "--team", "t", "--server", origin,
      "--team-id", TEAM, "--minimum-security", "e2ee-required", "--cipher", "age-v1",
      ...paths.flatMap(path => ["--age-snapshot", path]),
      "--age-checkpoint", `${count - 1}:${createHash("sha256").update(canonicalJson(chain.at(-1))).digest("hex")}`,
      "--age-confirmation", "operator-live", ...identities.flatMap(identity => ["--age-identity", identity])], { env, timeout: 20000 });
  };
  return { root, origin, bodies, run, body, snapshot, advance, setHeld(value) { options.held = value; }, setQueryUnavailable() { options.unavailable = true; }, setLimited() { options.limited = true; }, setDenied() { options.denied = true; }, setNoAnswer() { options.noAnswer = true; }, config, env, device, get reads() { return reads; } };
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
  const result = await f.run("escrow-publish", "t");
  assert.notEqual(result.code, 0);
  assert.match(result.stderr, /Could not tell/);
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


test("an old ordinary computer behind another computer's rotation stays quiet and sends no key", async t => {
  const f = await fixture(t, null, { held: { epochs: [1, 2], snapshot_sha256: "f".repeat(64) } });
  const result = await f.run("escrow-sync", "t");
  assert.equal(result.code, 0);
  assert.equal(result.stdout, ""); assert.equal(result.stderr, "");
  assert.equal(f.bodies.length, 0); assert.equal(f.reads, 1);
});

test("an unmatched legacy repeat logs divergence without reporting a pending upload", async t => {
  const f = await fixture(t, null, { held: { epochs: [1], snapshot_sha256: "f".repeat(64) } });
  const result = await f.run("escrow-sync", "t");
  assert.equal(result.code, 0);
  assert.equal(result.stdout, "");
  assert.equal(result.stderr.trim(), "agmsg: the server's copy of the key of team t differs from this computer's; nothing was sent.");
  assert.equal(f.bodies.length, 0); assert.equal(f.reads, 1);
});

test("a transport failure names the failed question rather than an unknown team kind", async t => {
  const f = await fixture(t, null); f.setQueryUnavailable();
  const result = await f.run("escrow-sync", "t");
  assert.notEqual(result.code, 0);
  assert.match(result.stderr, /could not ask the server about the team key/i);
  assert.doesNotMatch(result.stderr, /Could not tell/);
  assert.equal(f.bodies.length, 0);
});

test("a rate-limited key question preserves retry-after and sends no body", async t => {
  const f = await fixture(t, null); f.setLimited();
  const result = await f.run("escrow-sync", "t");
  assert.notEqual(result.code, 0);
  assert.match(result.stdout, /retry-after 1/);
  assert.doesNotMatch(result.stderr, /Could not tell/);
  assert.equal(f.bodies.length, 0);
});

for (const route of ["approval", "checking", "own"]) test(`persisted key state is actionable in fresh text and JSON status processes (${route})`, async t => {
  const f = await fixture(t, route === "own" ? "own" : "default");
  await writeFile(join(f.root, "run", "remote-sync.t.refusal.json"), JSON.stringify({
    type: "sync_refusal", status: null, code: route === "approval" ? "key-approval-required" : "key-import-required",
    key_route: route, at: new Date().toISOString(),
  }));
  const text = await f.run("status", "t");
  assert.equal(text.code, 0, text.stderr);
  assert.doesNotMatch(text.stdout, /encryption: age-v1, key present/);
  if (route === "approval") assert.match(text.stdout, /Messages sent since the key was changed cannot be read.*[\s\S]*escrow-install 't'/);
  if (route === "checking") assert.match(text.stdout, /could not check with the server for a newer key/);
  if (route === "own") assert.match(text.stdout, /this team keeps its own key/);
  const json = await f.run("status", "t", "--json");
  assert.equal(json.code, 0, json.stderr);
  const state = JSON.parse(json.stdout).key_status;
  assert.equal(state.state, { approval: "approval_required", checking: "checking", own: "handoff_required" }[route]);
  if (route === "approval") assert.match(state.command, /escrow-install t$/);
  else assert.equal(state.command, null);
});

for (const mode of ["own", "default", null]) for (const answer of ["no-key", "denied", "no-answer"]) {
  test(`escrow key route follows the recorded kind and exact server answer (${mode ?? "unrecorded"}/${answer})`, async t => {
    const f = await fixture(t, mode);
    if (answer === "denied") f.setDenied();
    if (answer === "no-answer") f.setNoAnswer();
    const result = await f.run("escrow-sync", "t", "--fetch");
    const expected = mode === "own" ? 11 : answer === "denied" ? 16 : answer === "no-answer" ? 1 : mode === null ? 11 : 0;
    assert.equal(result.code, expected, result.stderr);
    assert.equal(f.bodies.length, 0);
    if (mode === "own") assert.equal(f.reads, 0, "local own intent takes precedence over every server answer");
  });
}

test("an unrecorded-kind handoff route stays conditional in fresh text and JSON status", async t => {
  const f = await fixture(t, null);
  await writeFile(join(f.root, "run", "remote-sync.t.refusal.json"), JSON.stringify({
    type: "sync_refusal", status: null, code: "key-import-required", key_route: "own", at: new Date().toISOString(),
  }));
  const text = await f.run("status", "t");
  assert.equal(text.code, 0, text.stderr);
  assert.match(text.stdout, /If this team keeps its own key/);
  assert.doesNotMatch(text.stdout, /key: this team keeps its own key/);
  const json = await f.run("status", "t", "--json");
  assert.equal(json.code, 0, json.stderr);
  assert.deepEqual(JSON.parse(json.stdout).key_status, { state: "checking", command: null, handoff_if_own_key: true });
});

test("the real escrow child distinguishes an explicit key denial from an unreachable server", async t => {
  const f = await fixture(t, "default"); f.setDenied();
  const report = {};
  const spawnCall = (command, args, options) => spawn(command, args, { ...options, env: f.env });
  assert.equal(await runEscrowSync("t", scripts, true, spawnCall, report), 16);
  assert.equal(f.bodies.length, 0);
  assert.equal(report.retryAfterS, undefined);
});

for (const fetchNewer of [false, true]) test(`the engine receives the server wait through the real shell (fetch=${fetchNewer})`, async t => {
  const f = await fixture(t, null); f.setLimited();
  const report = {};
  const spawnCall = (command, args, options) => spawn(command, args, { ...options, env: f.env });
  assert.equal(await runEscrowSync("t", scripts, fetchNewer, spawnCall, report), 1);
  assert.equal(report.retryAfterS, 1);
  assert.equal(f.bodies.length, 0);
});

for (const accountMode of [false, true]) test(`one and five epochs use one bundle GET per publication run (v${accountMode ? 2 : 1})`, async t => {
  const f = await fixture(t, null, { accountMode });
  await writeFile(join(f.root, "run", "remote-credentials", "escrow-pending.t"),
    `escrow-pending-v1\n${f.origin}\n${f.origin}\nall\n`, { mode: 0o600 });
  await f.run("escrow-publish", "t");
  assert.equal(f.reads, 1); assert.deepEqual(f.bodies.map(body => body.epoch), [1]);
  await f.advance(5);
  const before = f.reads;
  const result = await f.run("escrow-sync", "t");
  assert.equal(result.code, 0, result.stderr);
  assert.deepEqual(f.bodies.map(body => body.epoch), [1, 2, 3, 4, 5]);
  assert.equal(f.reads - before, 1);
  if (accountMode) assert.ok(f.bodies.every(body => body.v === 2 && !("identity" in body)));
});


test("an abandoned ordinary connect record is removed when the same team connects with --e2ee", async t => {
  const f = await fixture(t, null);
  const pending = join(f.root, "run", "remote-credentials", "escrow-pending.t");
  await writeFile(pending, `escrow-pending-v1\n${f.origin}\n${f.origin}\nall\n`, { mode: 0o600 });
  delete f.config.remote_binding;
  await writeFile(join(f.root, "teams", "t", "config.json"), JSON.stringify(f.config));
  const result = await f.run("connect", "--endpoint", f.origin, "--e2ee", "t");
  assert.equal(result.code, 0, result.stderr);
  await assert.rejects(access(pending));
  const binding = JSON.parse(await readFile(join(f.root, "teams", "t", "config.json"), "utf8")).remote_binding;
  assert.equal(binding.team_mode, "own");
  await f.run("escrow-publish", "t");
  assert.equal(f.bodies.length, 0);
});

test("deleting a team's run records removes its unfinished first-key permission", async t => {
  const f = await fixture(t, null);
  const pending = join(f.root, "run", "remote-credentials", "escrow-pending.t");
  await writeFile(pending, `escrow-pending-v1\n${f.origin}\n${f.origin}\nall\n`, { mode: 0o600 });
  await exec("bash", ["-c", 'source "$1/lib/team-delete.sh"; _agmsg_team_delete_all_names() { :; }; agmsg_team_delete_run_records t "$SKILL_DIR/teams/t" "$SKILL_DIR/teams/t/config.json"', "fixture", scripts], { env: f.env, timeout: 20000 });
  await assert.rejects(access(pending));
});

for (const route of ["approval", "checking"]) test(`zero or blocked reprocess keeps the ${route} wait until a newer key is really held`, async t => {
  const f = await fixture(t, "default");
  await f.advance(1);
  const marker = join(f.root, "run", "remote-sync.t.refusal.json");
  const log = join(f.root, "run", "remote-sync.t.log");
  const fact = { status: null, code: route === "approval" ? "key-approval-required" : "key-import-required",
    key_route: route, held_epoch: 1, notice_said: true, at: new Date().toISOString() };
  const reprocess = async (scope) => exec("bash", [join(scripts, "remote-sync.sh"), "reprocess", "--team", "t",
    ...(scope ? ["--scope", scope] : [])], { env: f.env, timeout: 20000 });
  const endCount = async () => ((await readFile(log, "utf8").catch(() => "")).match(/now holds the newer key/gu) ?? []).length;
  await writeFile(marker, JSON.stringify(fact));
  for (const scope of ["", "malformed"]) {
    const result = await reprocess(scope);
    assert.match(result.stdout, /"imported_count":0/u);
    assert.equal(JSON.parse(await readFile(marker, "utf8")).held_epoch, 1);
    assert.equal(await endCount(), 0);
  }
  // A real retained row remains blocked after reprocess; success is not resolution.
  const db = (await exec("bash", ["-c", 'source "$1/lib/storage.sh"; agmsg_db_path t', "_", scripts], { env: f.env })).stdout.trim();
  const blockedSql = `INSERT INTO sync_quarantine
    (local_team,server_instance_id,remote_team_id,protocol_version,driver_generation,server_seq,wire_id,
     server_received_at,envelope_v,cipher,key_id,blob,status,policy_revision,local_security_revision,reason)
    SELECT local_team,server_instance_id,remote_team_id,protocol_version,driver_generation,'3',
     '550e8400-e29b-41d4-a716-446655440003','2026-12-29T00:00:00.000000Z',1,'fixture-future-cipher',NULL,'',
     'unsupported_cipher','0','0','fixture' FROM sync_bindings WHERE local_team='t' LIMIT 1;`;
  await exec("sqlite3", [db, blockedSql], { env: f.env });
  const blocked = await reprocess("");
  assert.match(blocked.stdout, /"blocking_remaining":true/u);
  assert.equal(JSON.parse(await readFile(marker, "utf8")).held_epoch, 1);
  assert.equal(await endCount(), 0);
  await exec("sqlite3", [db, "DELETE FROM sync_quarantine WHERE wire_id='550e8400-e29b-41d4-a716-446655440003';"], { env: f.env });
  const legacy = { ...fact }; delete legacy.held_epoch;
  await writeFile(marker, JSON.stringify(legacy));
  await reprocess("");
  assert.equal(JSON.parse(await readFile(marker, "utf8")).held_epoch, undefined);
  assert.equal(await endCount(), 0);
  await writeFile(marker, JSON.stringify(fact));
  await f.advance(2);
  await reprocess("malformed");
  assert.equal(JSON.parse(await readFile(marker, "utf8")).held_epoch, 1);
  assert.equal(await endCount(), 0);
  await exec("sqlite3", [db, blockedSql], { env: f.env });
  const stillBlocked = await reprocess("");
  assert.match(stillBlocked.stdout, /"blocking_remaining":true/u);
  assert.equal(JSON.parse(await readFile(marker, "utf8")).held_epoch, 1);
  assert.equal(await endCount(), 0);
  await exec("sqlite3", [db, "DELETE FROM sync_quarantine WHERE wire_id='550e8400-e29b-41d4-a716-446655440003';"], { env: f.env });
  await reprocess("");
  await assert.rejects(access(marker), { code: "ENOENT" });
  assert.equal(await endCount(), 1);
  await reprocess("");
  assert.equal(await endCount(), 1);
});
