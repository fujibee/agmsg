// The v2 registration body (interface note C3, C6): built by the product code from the account key
// and the live devices, and compared with vector V5 byte for byte, with the vectors' fixed seals
// and signing key injected.

import assert from "node:assert/strict";
import { createPrivateKey, sign } from "node:crypto";
import { readFileSync } from "node:fs";
import test from "node:test";
import { jsDecrypt } from "../scripts/internal/age-lib.mjs";
import { buildEscrowBodyV2, canonicalJson, readAccountKey, readTeamDevices } from "../scripts/internal/remote-sync.mjs";

const vectors = JSON.parse(readFileSync(new URL("./fixtures/account-key-vectors.json", import.meta.url), "utf8"));
const handoff = JSON.parse(vectors.V4.plaintext);
const identities = { [vectors.epoch_key.key_id]: vectors.epoch_key.identity, [vectors.epoch_key_2.key_id]: vectors.epoch_key_2.identity };
const account = { version: vectors.V1.account_key_version, pub: vectors.V1.recipient };
const devices = [{ device_id: vectors.V2.device_id, recipient: vectors.V2.recipient }];
const fixedSeal = async (recipient) => {
  if (recipient === vectors.V1.recipient) return Buffer.from(vectors.V4.to_account.sealed_b64, "base64");
  if (recipient === vectors.V2.recipient) return Buffer.from(vectors.V4.to_device.sealed_b64, "base64");
  throw new Error("unexpected recipient");
};
const fixedSign = (text) => sign(null, Buffer.from(text, "utf8"), createPrivateKey({
  key: Buffer.concat([Buffer.from("302e020100300506032b657004220420", "hex"), Buffer.from(vectors.V5.device_sign_seed_hex, "hex")]),
  format: "der", type: "pkcs8" })).toString("base64url");
const inputs = () => ({ chain: handoff.snapshots, epoch: 2, identities, account, devices, teamId: vectors.V5.team_id, seal: fixedSeal, signText: fixedSign });

test("V5: the product builds the vector's body byte for byte", async () => {
  const { body, text } = await buildEscrowBodyV2(inputs());
  assert.deepEqual(body, vectors.V5.body);
  assert.equal(text, vectors.V5.body_canonical);
});

test("the body holds no readable key, and no identity field", async () => {
  const { text } = await buildEscrowBodyV2(inputs());
  assert.equal(text.includes("AGE-SECRET-KEY"), false);
  assert.equal(JSON.parse(text).identity, undefined);
});

test("a rotating machine missing an earlier epoch refuses before anything is sent, and names it", async () => {
  await assert.rejects(buildEscrowBodyV2({ ...inputs(), chain: [handoff.snapshots[1]] }),
    /does not hold epoch 1 of the team.*another computer/u);
  await assert.rejects(buildEscrowBodyV2({ ...inputs(), chain: [handoff.snapshots[0]], epoch: 3 }), /does not hold epoch 2/u);
});

test("a missing or unreadable local key stops the body", async () => {
  await assert.rejects(buildEscrowBodyV2({ ...inputs(), identities: { [vectors.epoch_key.key_id]: vectors.epoch_key.identity } }), /missing/u);
});

test("with the real age code, the account seal and each device seal open to the same cumulative document", async () => {
  const two = { device_id: "dev_second", recipient: vectors.epoch_key.recipient };
  const { body } = await buildEscrowBodyV2({ ...inputs(), seal: undefined, devices: [...devices, two], signText: fixedSign });
  const plain = canonicalJson(handoff);
  assert.equal((await jsDecrypt(vectors.V1.identity, Buffer.from(body.account.sealed_b64, "base64"))).toString("utf8"), plain);
  assert.equal((await jsDecrypt(vectors.V2.identity, Buffer.from(body.device_copies[0].sealed_b64, "base64"))).toString("utf8"), plain);
  assert.equal((await jsDecrypt(vectors.epoch_key.identity, Buffer.from(body.device_copies[1].sealed_b64, "base64"))).toString("utf8"), plain);
  assert.deepEqual(body.device_copies.map((copy) => copy.epochs), [[1, 2], [1, 2]]);
});

const answer = (map) => async (path) => {
  const value = map[path];
  if (value instanceof Error) throw value;
  return value;
};

test("the account key: absent (404 no_account_key) is null, a malformed answer is a stop", async () => {
  const none = Object.assign(new Error("HTTP 404"), { status: 404, body: { error: "no_account_key" } });
  assert.equal(await readAccountKey({}, answer({ "/v1/account/key": none })), null);
  // An older server with no such route: also "no key", the v1 body stays.
  assert.equal(await readAccountKey({}, answer({ "/v1/account/key": Object.assign(new Error("HTTP 404 not_found"), { status: 404, body: { error: { code: "not_found" } } }) })), null);
  assert.equal(await readAccountKey({}, answer({ "/v1/account/key": Object.assign(new Error("HTTP 404 returned invalid JSON"), { httpStatus: 404 }) })), null);
  // On a split host (agmsg cloud) an unknown-route 404 is the wrong host: stated, never v1.
  await assert.rejects(readAccountKey({}, answer({ "/v1/account/key": Object.assign(new Error("HTTP 404"), { status: 404, body: { error: { code: "not_found" } } }) }), { splitHost: true }), /nothing was sent/u);
  assert.equal(await readAccountKey({}, answer({ "/v1/account/key": none }), { splitHost: true }), null);
  // Anything else is a stop, never read as "no key".
  await assert.rejects(readAccountKey({}, answer({ "/v1/account/key": Object.assign(new Error("HTTP 500"), { status: 500 }) })), /HTTP 500/u);
  await assert.rejects(readAccountKey({}, answer({ "/v1/account/key": new Error("fetch failed") })), /fetch failed/u);
  assert.deepEqual(await readAccountKey({}, answer({ "/v1/account/key": { account_key_version: 3, account_pub: vectors.V1.recipient } })),
    { version: 3, pub: vectors.V1.recipient });
  await assert.rejects(readAccountKey({}, answer({ "/v1/account/key": { account_key_version: 0, account_pub: vectors.V1.recipient } })), /not in the expected form/u);
  await assert.rejects(readAccountKey({}, answer({ "/v1/account/key": { account_key_version: 1, account_pub: "age1bad" } })), /not in the expected form/u);
});

test("the device list: only state ok, no duplicates, an empty list is a stop", async () => {
  const path = "/v1/teams/team-x/devices";
  const binding = { remote_team_id: "team-x" };
  const live = await readTeamDevices(binding, answer({ [path]: { devices: [
    { device_id: "dev_a", recipient: vectors.V2.recipient, state: "ok" },
    { device_id: "dev_a", recipient: vectors.V2.recipient, state: "ok" },
    { device_id: "dev_b", recipient: vectors.V1.recipient, state: "revoked" }] } }));
  assert.deepEqual(live, [{ device_id: "dev_a", recipient: vectors.V2.recipient }]);
  await assert.rejects(readTeamDevices(binding, answer({ [path]: { devices: [{ device_id: "dev_b", recipient: vectors.V1.recipient, state: "revoked" }] } })), /no live device/u);
  await assert.rejects(readTeamDevices(binding, answer({ [path]: { devices: [{ device_id: "x y", recipient: "nope", state: "ok" }] } })), /not in the expected form/u);
});

test("a UUID device id from the list reaches the v2 copies unchanged", async () => {
  const path = "/v1/teams/team-x/devices";
  const uuid = "3f2a9c1e-7b4d-4e8a-9c2f-1a6b5d8e0f47";
  const live = await readTeamDevices({ remote_team_id: "team-x" }, answer({ [path]: { devices: [
    { device_id: uuid, recipient: vectors.V2.recipient, state: "ok" }] } }));
  assert.deepEqual(live, [{ device_id: uuid, recipient: vectors.V2.recipient }]);
  const { body } = await buildEscrowBodyV2({ ...inputs(), seal: undefined, devices: live, signText: fixedSign });
  assert.deepEqual(body.device_copies.map((copy) => copy.device_id), [uuid]);
});

test("the device list takes the id the server issued, whatever its prefix", async () => {
  const path = "/v1/teams/team-x/devices";
  const binding = { remote_team_id: "team-x" };
  const issued = "agdv_01JFX3Q9Z2K7M4P8R6T0V5W1YB";
  const live = await readTeamDevices(binding, answer({ [path]: { devices: [
    { device_id: issued, recipient: vectors.V2.recipient, state: "ok" }] } }));
  assert.deepEqual(live, [{ device_id: issued, recipient: vectors.V2.recipient }]);
  for (const bad of ["", "a".repeat(129), "agdv_01/2", "agdv 1", "agdv_\u00e9"]) {
    await assert.rejects(readTeamDevices(binding, answer({ [path]: { devices: [
      { device_id: bad, recipient: vectors.V2.recipient, state: "ok" }] } })), /not in the expected form/u, bad);
  }
});

import { existsSync, mkdirSync, mkdtempSync, rmSync, writeFileSync } from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { apiOriginOf, recordDataPlane } from "../scripts/internal/device-token.mjs";

test("the account reads go to the api origin that fronts the data endpoint, or to the endpoint itself when none is recorded", () => {
  const dir = mkdtempSync(join(tmpdir(), "ak-origin-"));
  try {
    mkdirSync(join(dir, "run", "device"), { recursive: true });
    assert.deepEqual(apiOriginOf(dir, "https://sync.example.test/"), { origin: "https://sync.example.test", split: false });
    assert.deepEqual(apiOriginOf(dir, "https://sync.agmsg.cloud"), { origin: "https://sync.agmsg.cloud", split: true });
    recordDataPlane(dir, "https://app.example.test", "https://sync.example.test");
    assert.deepEqual(apiOriginOf(dir, "https://sync.example.test/v1"), { origin: "https://app.example.test", split: true });
    assert.deepEqual(apiOriginOf(dir, "https://other.example.test"), { origin: "https://other.example.test", split: false });
  } finally { rmSync(dir, { recursive: true, force: true }); }
});

test("sealing runs in this process: a fake age on PATH and AGMSG_AGE_BIN is never started", async () => {
  const dir = mkdtempSync(join(tmpdir(), "ak-fakeage-"));
  const marker = join(dir, "started");
  const fake = join(dir, "age");
  writeFileSync(fake, `#!/bin/sh\necho started >> "${marker}"\nexit 1\n`, { mode: 0o755 });
  const saved = { PATH: process.env.PATH, bin: process.env.AGMSG_AGE_BIN, impl: process.env.AGMSG_AGE_IMPL };
  process.env.PATH = `${dir}:${saved.PATH}`; process.env.AGMSG_AGE_BIN = fake; process.env.AGMSG_AGE_IMPL = "binary";
  try {
    const { body } = await buildEscrowBodyV2({ ...inputs(), seal: undefined, devices: [...devices, { device_id: "dev_second", recipient: vectors.epoch_key.recipient }], signText: fixedSign });
    assert.equal(body.device_copies.length, 2);
    assert.equal(existsSync(marker), false);
  } finally {
    process.env.PATH = saved.PATH;
    for (const [name, value] of [["AGMSG_AGE_BIN", saved.bin], ["AGMSG_AGE_IMPL", saved.impl]]) {
      if (value === undefined) delete process.env[name]; else process.env[name] = value;
    }
    rmSync(dir, { recursive: true, force: true });
  }
});
