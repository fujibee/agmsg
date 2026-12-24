// Account key change-record chain: followChangeChain walks records from a pinned
// { org_id, version, pub, sign_pub }, verifying each link against a key the client already
// holds -- never against a key the same answer that is being verified also supplies -- and
// stops, never crossing, at the first link that does not verify. Uses the shared V7 vectors (one
// old-key record, one device record with its certificate, and the refused cases) so the fixture
// file and this logic are proven against each other.

import assert from "node:assert/strict";
import { readFileSync } from "node:fs";
import test from "node:test";
import {
  changeRecordText, deriveAccountSignSeed, ed25519RawPublicFromSeed, followChangeChain,
  kindOfChangeRecord, signChangeRecord,
} from "../scripts/internal/account-key-chain.mjs";

const FILE = new URL("./fixtures/account-key-vectors.json", import.meta.url);
const vectors = JSON.parse(readFileSync(FILE, "utf8"));
const V7 = vectors.V7;

test("deriveAccountSignSeed/ed25519RawPublicFromSeed reproduce the vector's version-1 key", () => {
  const seed = deriveAccountSignSeed(Buffer.from(vectors.V1.private_hex, "hex"));
  assert.equal(seed.toString("hex"), V7.sign_seed_1_hex);
  assert.equal(ed25519RawPublicFromSeed(seed).toString("hex"), V7.sign_pub_1_hex);
});

test("signChangeRecord produces exactly the vector's link-1 (old-key) signature", () => {
  const seed = Buffer.from(V7.sign_seed_1_hex, "hex");
  const [link1] = V7.records;
  const sig = signChangeRecord(seed, {
    orgId: V7.org_id, oldVersion: link1.old_version, newVersion: link1.new_version,
    newPub: link1.new_pub, newSignPub: link1.new_sign_pub, deviceId: null,
  });
  assert.equal(sig, link1.sig);
});

test("kindOfChangeRecord reads the kind from the device_id field, never a separate field", () => {
  const [link1, link2] = V7.records;
  assert.equal(kindOfChangeRecord(link1), "old-key");
  assert.equal(kindOfChangeRecord(link2), "device");
  assert.equal(kindOfChangeRecord({ device_id: null, kind: "device" }), "old-key");
});

test("followChangeChain: moves across the old-key link and the device link", () => {
  const result = followChangeChain(V7.pin, V7.records, V7.certificates);
  assert.equal(result.consumed, V7.expected.consumed);
  assert.equal(result.moved, V7.expected.moved);
  assert.equal(result.stoppedEarly, V7.expected.stoppedEarly);
  assert.deepEqual(result.pin, V7.expected.final_pin);
});

test("followChangeChain: a record from another org is refused, pin unchanged", () => {
  const [link1] = V7.records;
  const foreign = { ...link1, org_id: "another-org" };
  const result = followChangeChain(V7.pin, [foreign], []);
  assert.equal(result.consumed, 0);
  assert.deepEqual(result.pin, V7.pin);
});

test("followChangeChain: a substituted sign_pub (server's own key, not the held one) is refused", () => {
  const result = followChangeChain(V7.pin, [V7.refused.substitutedSignPub], []);
  assert.equal(result.consumed, 0);
  assert.deepEqual(result.pin, V7.pin);
});

test("followChangeChain: a device certificate signed by an unknown key is refused", () => {
  const afterLink1 = followChangeChain(V7.pin, [V7.records[0]], []);
  const result = followChangeChain(afterLink1.pin, [V7.records[1]], [V7.refused.certificateUnknownSigner]);
  assert.equal(result.consumed, 0);
  assert.deepEqual(result.pin, afterLink1.pin);
});

test("followChangeChain: a host certificate never verifies a change record", () => {
  const afterLink1 = followChangeChain(V7.pin, [V7.records[0]], []);
  const result = followChangeChain(afterLink1.pin, [V7.records[1]], [V7.refused.certificateHost]);
  assert.equal(result.consumed, 0);
  assert.deepEqual(result.pin, afterLink1.pin);
});

test("followChangeChain: a skipped version (old_version + 2) is refused", () => {
  const result = followChangeChain(V7.pin, [V7.refused.skippedVersion], []);
  assert.equal(result.consumed, 0);
  assert.deepEqual(result.pin, V7.pin);
});

test("followChangeChain: a non-integer new_version is refused, independent of the signature", () => {
  const result = followChangeChain(V7.pin, [V7.refused.nonIntegerVersion], []);
  assert.equal(result.consumed, 0);
  assert.deepEqual(result.pin, V7.pin);
});

test("followChangeChain: a certificate from an earlier version (a removed computer's) never counts, even at the version it was issued for once it has moved past", () => {
  const afterLink1 = followChangeChain(V7.pin, [V7.records[0]], []);
  const result = followChangeChain(afterLink1.pin, [V7.records[1]], [V7.refused.certificateOlderVersion]);
  assert.equal(result.consumed, 0);
  assert.deepEqual(result.pin, afterLink1.pin);
});

test("followChangeChain: two different records for the same old_version are both refused, even though one of them would otherwise verify", () => {
  const [link1] = V7.records;
  const result = followChangeChain(V7.pin, [link1, V7.refused.forkedRecord], []);
  assert.equal(result.consumed, 0);
  assert.deepEqual(result.pin, V7.pin);
  // Order does not matter.
  const reversed = followChangeChain(V7.pin, [V7.refused.forkedRecord, link1], []);
  assert.equal(reversed.consumed, 0);
  assert.deepEqual(reversed.pin, V7.pin);
});

test("followChangeChain: a device record presented as old-key, or the reverse, fails on the signed text", () => {
  const [link1, link2] = V7.records;
  // link1 (old-key) relabeled with a device id: the text now differs from what was signed.
  const relabeledOldKey = { ...link1, device_id: V7.device_id };
  assert.equal(followChangeChain(V7.pin, [relabeledOldKey], V7.certificates).consumed, 0);
  // link2 (device) relabeled as old-key (device_id stripped): same mismatch, the other way.
  const afterLink1 = followChangeChain(V7.pin, [link1], []);
  const relabeledDevice = { ...link2, device_id: null };
  assert.equal(followChangeChain(afterLink1.pin, [relabeledDevice], V7.certificates).consumed, 0);
});

test("followChangeChain: an empty record list leaves the pin exactly as it was", () => {
  const result = followChangeChain(V7.pin, [], []);
  assert.equal(result.consumed, 0);
  assert.equal(result.moved, false);
  assert.equal(result.stoppedEarly, false);
  assert.deepEqual(result.pin, V7.pin);
});

test("changeRecordText matches the exact seven-line format, device id '-' for an old-key change", () => {
  const text = changeRecordText({ orgId: "org1", oldVersion: 3, newVersion: 4, newPub: "age1xxx", newSignPub: "ab", deviceId: null });
  assert.equal(text, "agmsg-account-key-change-v1\norg1\n3\n4\nage1xxx\nab\n-");
});
