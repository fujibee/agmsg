// Account key change-record chain (C8): followChangeChain walks records from a pinned
// {account_key_version, account_pub}, verifying each link, and stops -- never crosses -- at the
// first link that does not verify. Uses the shared V7 vectors (one old-key record, one device
// record, one invalid link) so the fixture file and this logic are proven against each other.

import assert from "node:assert/strict";
import { readFileSync } from "node:fs";
import test from "node:test";
import {
  changeRecordText, deriveAccountSignSeed, ed25519RawPublicFromSeed, followChangeChain,
  signChangeRecord, verifyChangeRecord,
} from "../scripts/internal/account-key-chain.mjs";

const FILE = new URL("./fixtures/account-key-vectors.json", import.meta.url);
const vectors = JSON.parse(readFileSync(FILE, "utf8"));
const V7 = vectors.V7;

const hexPubs = (entry) => ({
  previousSignPub: entry.previousSignPub ? Buffer.from(entry.previousSignPub, "hex") : null,
  deviceSignPub: entry.deviceSignPub ? Buffer.from(entry.deviceSignPub, "hex") : null,
});

test("deriveAccountSignSeed/ed25519RawPublicFromSeed reproduce the vector's old and device keys", () => {
  const seed = deriveAccountSignSeed(Buffer.from(vectors.V1.private_hex, "hex"));
  assert.equal(seed.toString("hex"), V7.old_sign_seed_hex);
  assert.equal(ed25519RawPublicFromSeed(seed).toString("hex"), V7.old_sign_pub_hex);
});

test("signChangeRecord produces exactly the vector's link-1 (old-key) signature", () => {
  const seed = Buffer.from(V7.old_sign_seed_hex, "hex");
  const [link1] = V7.records;
  const sig = signChangeRecord(seed, { orgId: V7.org_id, oldVersion: link1.old_version, newVersion: link1.new_version, newPub: link1.new_pub, deviceId: null });
  assert.equal(sig, link1.sig);
});

test("verifyChangeRecord: the old-key link verifies against the previous version's sign_pub", () => {
  const [link1] = V7.records;
  assert.ok(verifyChangeRecord(link1, hexPubs(V7.record_sign_pubs[0])));
});

test("verifyChangeRecord: the device link verifies against the copied device sign key, not the previous account key", () => {
  const [, link2] = V7.records;
  assert.ok(verifyChangeRecord(link2, hexPubs(V7.record_sign_pubs[1])));
  // Swapping in the account's own sign pub (no device key at all) must fail -- a device record
  // is never accepted on the strength of the account's own key.
  assert.ok(!verifyChangeRecord(link2, { previousSignPub: Buffer.from(V7.new_sign_pub_hex, "hex") }));
});

test("verifyChangeRecord: a tampered signature fails", () => {
  const [, , link3] = V7.records;
  assert.ok(!verifyChangeRecord(link3, hexPubs(V7.record_sign_pubs[2])));
});

test("followChangeChain: moves across the two valid links and stops at the tampered one, never crossing it", () => {
  const recordSignPubs = V7.record_sign_pubs.map(hexPubs);
  const result = followChangeChain(V7.pin, V7.records, recordSignPubs);
  assert.equal(result.consumed, V7.expected.consumed);
  assert.equal(result.moved, V7.expected.moved);
  assert.equal(result.stoppedEarly, V7.expected.stoppedEarly);
  assert.deepEqual(result.pin, V7.expected.final_pin);
});

test("followChangeChain: an old-key link whose old_version does not match the current pin is never crossed", () => {
  const recordSignPubs = V7.record_sign_pubs.map(hexPubs);
  // Start the pin one version ahead of what link 1 expects (4, not 3): link 1's old_version (3)
  // no longer matches, so nothing moves at all.
  const result = followChangeChain({ account_key_version: 4, account_pub: V7.pin.account_pub }, V7.records, recordSignPubs);
  assert.equal(result.consumed, 0);
  assert.equal(result.moved, false);
  assert.deepEqual(result.pin, { account_key_version: 4, account_pub: V7.pin.account_pub });
});

test("followChangeChain: a validly-signed record with a non-forward new_version never moves the pin", () => {
  const seed = Buffer.from(V7.old_sign_seed_hex, "hex");
  const signPub = { previousSignPub: Buffer.from(V7.old_sign_pub_hex, "hex"), deviceSignPub: null };
  for (const newVersion of [3, 2, 0, -1, NaN, 1.5]) {
    const fields = { orgId: V7.org_id, oldVersion: V7.pin.account_key_version, newVersion, newPub: "age1somethingelse", deviceId: null };
    const record = { kind: "old-key", org_id: V7.org_id, old_version: V7.pin.account_key_version, new_version: newVersion, new_pub: "age1somethingelse", device_id: null, sig: signChangeRecord(seed, fields) };
    assert.ok(verifyChangeRecord(record, signPub), `expected a valid signature for new_version=${newVersion}`);
    const result = followChangeChain(V7.pin, [record], [V7.record_sign_pubs[0]].map(hexPubs));
    assert.equal(result.consumed, 0, `new_version=${newVersion} must not move the pin`);
    assert.deepEqual(result.pin, V7.pin);
  }
});

test("followChangeChain: an empty record list leaves the pin exactly as it was", () => {
  const result = followChangeChain(V7.pin, [], []);
  assert.equal(result.consumed, 0);
  assert.equal(result.moved, false);
  assert.equal(result.stoppedEarly, false);
  assert.deepEqual(result.pin, V7.pin);
});

test("changeRecordText matches C8's exact format, device id '-' for an old-key change", () => {
  const text = changeRecordText({ orgId: "org1", oldVersion: 3, newVersion: 4, newPub: "age1xxx", deviceId: null });
  assert.equal(text, "agmsg-account-key-change-v1\norg1\n3\n4\nage1xxx\n-");
});
