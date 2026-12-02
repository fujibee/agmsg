// The epoch body the client sends is the one the server contract accepts: strict
// fields, the snapshot as base64 text of the bytes that were signed, and a
// signature over exactly those bytes.
import { isolateTerminalEnv } from "./fixture-env.mjs";
isolateTerminalEnv();

import assert from "node:assert/strict";
import { createHash, createPrivateKey, createPublicKey, verify } from "node:crypto";
import { mkdtempSync, readFileSync, rmSync, writeFileSync } from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";
import test from "node:test";
import { ensureDevice, signEpoch } from "../scripts/internal/device-token.mjs";
import { escrowEpochBody } from "../scripts/internal/remote-sync.mjs";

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

test("escrowEpochBody sends exactly epoch, key_id, recipient, identity, snapshot_b64 and sig", async () => {
  const dir = keyedInstall();
  const work = mkdtempSync(join(tmpdir(), "agmsg-epoch-body-"));
  const previous = { dir: process.env.AGMSG_SYNC_CONNECTION_DIR, write: process.stdout.write };
  try {
    process.env.AGMSG_SYNC_CONNECTION_DIR = dir;
    const snapshot = { epoch_revision: "2", history: [{ key_id: "k2", recipients: [`age1${"q".repeat(58)}`] }] };
    writeFileSync(join(work, "snapshot.json"), JSON.stringify(snapshot));
    writeFileSync(join(work, "identity"), "AGE-SECRET-KEY-1" + "Q".repeat(58) + "\n");
    let captured = "";
    process.stdout.write = (chunk, ...rest) => {
      if (typeof chunk === "string" && chunk.includes('"snapshot_b64"')) captured += chunk;
      else previous.write.call(process.stdout, chunk, ...rest);
      return true;
    };
    await escrowEpochBody({
      epoch: "2", "key-id": "k2", recipient: `age1${"q".repeat(58)}`,
      identity: join(work, "identity"), snapshot: join(work, "snapshot.json"), "team-id": "team-1",
    });
    process.stdout.write = previous.write;
    const body = JSON.parse(captured);
    assert.deepEqual(Object.keys(body).sort(), ["epoch", "identity", "key_id", "recipient", "sig", "snapshot_b64"]);
    assert.equal("snapshot" in body, false);
    const sent = Buffer.from(body.snapshot_b64, "base64");
    assert.equal(sent.toString("base64"), body.snapshot_b64, "standard base64, no stray characters");
    assert.deepEqual(JSON.parse(sent.toString("utf8")), snapshot);
    const device = ensureDevice(dir);
    const spki = Buffer.concat([Buffer.from("302a300506032b6570032100", "hex"), Buffer.from(device.sign_pub, "base64url")]);
    const message = Buffer.from(`agmsg-epoch-v1\nteam-1\n2\nk2\n${createHash("sha256").update(sent).digest("hex")}`, "utf8");
    assert.ok(verify(null, message, createPublicKey({ key: spki, format: "der", type: "spki" }), Buffer.from(body.sig, "base64url")));
  } finally {
    process.stdout.write = previous.write;
    if (previous.dir === undefined) delete process.env.AGMSG_SYNC_CONNECTION_DIR; else process.env.AGMSG_SYNC_CONNECTION_DIR = previous.dir;
    rmSync(dir, { recursive: true, force: true });
    rmSync(work, { recursive: true, force: true });
  }
});
