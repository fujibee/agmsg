// The epoch body the client sends is the one the server contract accepts: strict
// fields, the snapshot as base64 text of the bytes that were signed, and a
// signature over exactly those bytes.
import { isolateTerminalEnv } from "./fixture-env.mjs";
isolateTerminalEnv();

import assert from "node:assert/strict";
import { createHash, createPrivateKey } from "node:crypto";
import { mkdirSync, mkdtempSync, readFileSync, rmSync, writeFileSync } from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { createServer } from "node:http";
import test from "node:test";
import { ensureDevice, signEpoch } from "../scripts/internal/device-token.mjs";
import { escrowEpochBody, initialAgeSnapshot } from "../scripts/internal/remote-sync.mjs";

const vectors = JSON.parse(readFileSync(new URL("./fixtures/authz-vectors.json", import.meta.url), "utf8"));

function keyedInstall() {
  const dir = mkdtempSync(join(tmpdir(), "agmsg-epoch-wire-"));
  ensureDevice(dir);
  return dir;
}

test("the signature covers the bytes as sent, and a re-encoding needs its own signature", () => {
  const dir = keyedInstall();
  try {
    const e = vectors.epoch_as_sent;
    const sent = Buffer.from(e.snapshot_b64, "base64");
    assert.equal(sent.toString("utf8"), e.snapshot_text);
    assert.equal(createHash("sha256").update(sent).digest("hex"), e.snapshot_sha256);
    // The vector's key signs it: the module with the vector key reproduces the signature.
    const der = Buffer.concat([Buffer.from("302e020100300506032b657004220420", "hex"), Buffer.from(vectors.seed_hex, "hex")]);
    writeFileSync(join(dir, "run", "device", "sign.key"), pemFromDer(der), { mode: 0o600 });
    assert.equal(signEpoch(dir, e.teamId, e.epoch, e.keyId, sent), e.sig);
    assert.equal(signEpoch(dir, e.teamId, e.epoch, e.keyId, Buffer.from(e.canonical_text, "utf8")), e.canonical_sig);
  } finally { rmSync(dir, { recursive: true, force: true }); }
});

function pemFromDer(der) {
  return createPrivateKey({ key: der, format: "der", type: "pkcs8" }).export({ format: "pem", type: "pkcs8" });
}

async function runEscrowEpochBody(endpoint, expectBody) {
  const dir = keyedInstall();
  const work = mkdtempSync(join(tmpdir(), "agmsg-epoch-body-"));
  const previous = { dir: process.env.AGMSG_SYNC_CONNECTION_DIR, storage: process.env.AGMSG_SYNC_STORAGE_DIR, write: process.stdout.write };
  try {
    process.env.AGMSG_SYNC_CONNECTION_DIR = dir;
    process.env.AGMSG_SYNC_STORAGE_DIR = work;
    const teamId = "018f3f7e-2222-7000-8000-000000000002";
    const current = { key_id: "k2", epoch_revision: 0, writer_generation: 0,
      recipient: `age1${"q".repeat(58)}`, previous_snapshot_sha256: null };
    const config = { name: "wire", remote_key: { current, epochs: [current] }, remote_binding: {
      endpoint, server_instance_id: "018f3f7e-1111-7000-8000-000000000001",
      remote_team_id: teamId, protocol_version: 1, cipher_profile: "age-v1", team_mode: "default",
      connected_at: "2026-12-29T00:00:00Z", disconnected_at: null,
      capabilities: { write_allowed_ciphers: ["age-v1"] } } };
    mkdirSync(join(dir, "teams", "wire"), { recursive: true });
    mkdirSync(join(dir, "run", "remote-credentials", "wire", "keys"), { recursive: true });
    writeFileSync(join(dir, "teams", "wire", "config.json"), JSON.stringify(config));
    const snapshot = initialAgeSnapshot(config, "wire");
    writeFileSync(join(dir, "run", "remote-credentials", "wire", "keys", "k2.key"), "AGE-SECRET-KEY-1" + "Q".repeat(58) + "\n");
    let captured = "";
    process.stdout.write = (chunk, ...rest) => {
      if (typeof chunk === "string" && chunk.includes('"snapshot_b64"')) captured += chunk;
      else previous.write.call(process.stdout, chunk, ...rest);
      return true;
    };
    let refused = null;
    try {
      await escrowEpochBody({ team: "wire", epoch: "1" });
    } catch (error) { refused = error; }
    process.stdout.write = previous.write;
    if (!expectBody) {
      // nobody answers: the engine cannot tell what the server is, so no body is built and nothing is printed
      assert.ok(refused, "the call refuses");
      assert.equal(captured, "");
      return;
    }
    assert.equal(refused, null);
    const body = JSON.parse(captured);
    assert.deepEqual(Object.keys(body).sort(), ["epoch", "identity", "key_id", "recipient", "snapshot_b64"]);
    assert.equal("snapshot" in body, false);
    const sent = Buffer.from(body.snapshot_b64, "base64");
    assert.equal(sent.toString("base64"), body.snapshot_b64, "standard base64, no stray characters");
    assert.deepEqual(JSON.parse(sent.toString("utf8")), snapshot);
  } finally {
    process.stdout.write = previous.write;
    if (previous.storage === undefined) delete process.env.AGMSG_SYNC_STORAGE_DIR; else process.env.AGMSG_SYNC_STORAGE_DIR = previous.storage;
    if (previous.dir === undefined) delete process.env.AGMSG_SYNC_CONNECTION_DIR; else process.env.AGMSG_SYNC_CONNECTION_DIR = previous.dir;
    rmSync(dir, { recursive: true, force: true });
    rmSync(work, { recursive: true, force: true });
  }
}

test("escrowEpochBody builds the v1 fields only for a locally permitted team (a server that lists no features is an older server)", async () => {
  // The body rule asks the server what it is before a readable body is built.
  const server = createServer((request, response) => {
    response.setHeader("content-type", "application/json");
    response.setHeader("agmsg-protocol-version", "1");
    response.end(request.url === "/v1/health" ? JSON.stringify({ status: "ok" }) : "{}");
  });
  await new Promise((resolve) => server.listen(0, "127.0.0.1", resolve));
  try {
    await runEscrowEpochBody(`http://127.0.0.1:${server.address().port}`, true);
  } finally { await new Promise((resolve) => server.close(resolve)); }
});

test("escrowEpochBody builds nothing, and prints nothing, when nobody answers the health question", async () => {
  await runEscrowEpochBody("http://127.0.0.1:1", false);
});
