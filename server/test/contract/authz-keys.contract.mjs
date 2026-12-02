// HTTP-only key contract. Fixtures own key generation and real age decryption.
import assert from "node:assert/strict";
import { readFileSync } from "node:fs";
import { randomBytes, randomUUID } from "node:crypto";
import { after, before, describe, it } from "node:test";
import { canonicalJson, ageSnapshotDigest, validateAgeConfiguration } from "../../../scripts/internal/remote-sync.mjs";
import { epochBytes, normaliseAudience, signBytes, tokenBytes } from "./authz.bytes.mjs";

const KEY_ID = /^[a-z0-9][a-z0-9._-]{0,63}$/;
const RECIPIENT = /^age1[0-9a-z]{58}$/;
const METADATA = ["protocol_version", "server_instance_id", "team_id"];

function object(value, required, label, optional = []) {
  assert.ok(value && typeof value === "object" && !Array.isArray(value), `${label}: expected an object`);
  assert.ok(required.every(name => Object.hasOwn(value, name)) && Object.keys(value).every(name => required.includes(name) || optional.includes(name)), `${label}: unexpected response fields`);
}
const text = (value, label) => nonempty(value, label);
function nonempty(value, label) {
  assert.ok(typeof value === "string" && value.length > 0, `${label}: expected a nonempty string`);
}
function urlOf(value) {
  let url;
  try { url = new URL(value); } catch { throw new Error("invalid contract URL"); }
  assert.ok(["http:", "https:"].includes(url.protocol) && !url.username && !url.password && !url.search && !url.hash, "contract URL must use HTTP(S) without extra credentials");
  return url;
}

// These validate untrusted HTTP/plaintext values. Keep diagnostics fixed:
// equality assertions would include the server-controlled actual value.
export function assertKeyMetadata(body, teamId) {
  if (Object.hasOwn(body, "protocol_version")) assert.ok(body.protocol_version === 1, "response protocol version differs");
  if (Object.hasOwn(body, "team_id")) assert.ok(body.team_id === teamId, "response team binding differs");
  if (Object.hasOwn(body, "server_instance_id")) nonempty(body.server_instance_id, "response server ID");
}
export function assertKeyEpoch(body, epoch) {
  assert.ok(body.epoch === epoch, "response epoch differs");
}
export function assertKeyHandoffHeader(body) {
  object(body, ["format_version", "type", "snapshots", "identities"], "handoff plaintext");
  assert.ok(body.format_version === 1, "handoff format version differs");
  assert.ok(body.type === "agmsg_age_v1_handoff", "handoff type differs");
}

export function defineKeysContract({ baseUrl, fixture, requestTimeoutMs = 5000 }) {
  const origin = urlOf(baseUrl).href.replace(/\/$/, "");
  text(fixture.audience, "fixture.audience");
  assert.equal(fixture.audience, normaliseAudience(fixture.audience), "fixture.audience must be the normalised origin");
  // Four approved devices, each with its own Ed25519 signing key and an age recipient bound at approval:
  // primary and second belong to the primary team, foreign to another owner's team, doomed is revoked mid-run.
  for (const name of ["primary", "second", "foreign", "doomed"]) {
    const identity = fixture[name];
    object(identity, ["deviceId", "teamId", "signPrivateKey", "devicePubkey", "deviceIdentity", "label"], `fixture.${name}`);
    nonempty(identity.deviceId, "fixture device ID"); nonempty(identity.teamId, "fixture team ID");
    assert.ok(RECIPIENT.test(identity.devicePubkey), "fixture must provide a real device age recipient");
    nonempty(identity.deviceIdentity, "fixture device identity");
    assert.ok(identity.signPrivateKey && typeof identity.signPrivateKey === "object", "fixture must provide the device's Ed25519 private KeyObject");
  }
  assert.ok(fixture.primary.teamId === fixture.second.teamId && fixture.primary.teamId === fixture.doomed.teamId, "primary, second and doomed belong to the primary team");
  assert.notEqual(fixture.primary.teamId, fixture.foreign.teamId, "fixtures must cross an ownership boundary");
  assert.equal(new Set([fixture.primary, fixture.second, fixture.foreign].map(i => i.devicePubkey)).size, 3, "fixture devices must use different age keys");
  for (const name of ["newEpoch", "openSealed", "sealMessage", "revokeDevice", "fenceEpoch", "dispose"]) assert.equal(typeof fixture[name], "function", `fixture.${name} is required`);
  const unknownToken = randomBytes(32).toString("base64url");
  const forbiddenText = new Set([unknownToken, fixture.primary.deviceIdentity, fixture.second.deviceIdentity, fixture.foreign.deviceIdentity]);
  let serverId;
  let retained = [];
  let fencedMessage;

  async function request(path, { method = "GET", headers = {}, body, raw: rawBody } = {}) {
    let response, raw;
    try {
      const payload = rawBody ?? (body === undefined ? undefined : JSON.stringify(body));
      response = await fetch(`${origin}${path}`, {
        method, headers: { ...(payload === undefined ? {} : { "content-type": "application/json" }), ...headers },
        ...(payload === undefined ? {} : { body: payload }),
        signal: AbortSignal.timeout(requestTimeoutMs), redirect: "error",
      });
      raw = await response.text();
    } catch { throw new Error(`${method} key contract request failed or timed out`); }
    let bodyJson;
    try { bodyJson = JSON.parse(raw); } catch { throw new Error(`${method} key contract response is not JSON`); }
    return { status: response.status, headers: response.headers, body: bodyJson, raw };
  }
  // A caller is a fixture device (or the unknown token). Its access token is fetched by the
  // contract's own nonce + signature exchange, once, and kept for the run (tokens are independent).
  const tokens = new Map();
  async function tokenOf(caller) {
    if (caller === unknown) return unknownToken;
    if (tokens.has(caller)) return tokens.get(caller);
    const n = await request("/v1/token/nonce", { method: "POST", body: { device_id: caller.deviceId } });
    assert.equal(n.status, 200, "nonce request failed");
    const nonce = n.body.nonce;
    const sig = signBytes(caller.signPrivateKey, tokenBytes({ audience: fixture.audience, deviceId: caller.deviceId, nonce }));
    const t = await request("/v1/token", { method: "POST", body: { device_id: caller.deviceId, nonce, audience: fixture.audience, sig } });
    assert.equal(t.status, 200, "token exchange failed for a fixture device");
    forbiddenText.add(t.body.access_token);
    tokens.set(caller, t.body.access_token);
    return t.body.access_token;
  }
  const unknown = { unknown: true, signPrivateKey: null };
  // POST /v1/keys/epochs carries the snapshot as base64 text (snapshot_b64) so "the bytes as sent" is
  // exact, and sig is Ed25519 by the device key over agmsg-epoch-v1 bytes with the sha256 of those very
  // bytes. A fixture epoch has the snapshot as an object; by default it is sent as its canonical JSON text.
  // Options: omitSig, signer (another device's key), snapshotText (the bytes sent), signedText (the bytes
  // the signature covers, when different), sig (an explicit signature string).
  async function data(caller, path, teamId, options = {}) {
    const { omitSig = false, signer, snapshotText, signedText, sig: sigOverride, ...rest } = options;
    const headers = { "agmsg-protocol-version": "1", "agmsg-team-id": teamId, authorization: `Bearer ${await tokenOf(caller)}`, ...rest.headers };
    const body = rest.body;
    if (path === "/keys/epochs" && rest.method === "POST" && body && typeof body.key_id === "string" && body.snapshot && typeof body.snapshot === "object") {
      const text = snapshotText ?? canonicalJson(body.snapshot);
      const { snapshot: _object, ...others } = body;
      const full = { ...others, snapshot_b64: Buffer.from(text, "utf8").toString("base64") };
      if (!omitSig) {
        const key = (signer ?? caller).signPrivateKey ?? fixture.primary.signPrivateKey;
        full.sig = sigOverride ?? signBytes(key, epochBytes({ teamId, epoch: body.epoch, keyId: body.key_id, snapshotBytes: Buffer.from(signedText ?? text, "utf8") }));
      }
      return request(`/v1${path}`, { ...rest, body: full, headers });
    }
    return request(`/v1${path}`, { ...rest, headers });
  }
  const primary = fixture.primary, foreign = fixture.foreign, second = fixture.second, doomed = fixture.doomed;
  function noStore(response) {
    assert.ok(response.headers.get("cache-control")?.split(/\s*,\s*/).includes("no-store"), "key response must be no-store");
  }
  function noSecretEcho(response) {
    assert.ok([...forbiddenText].every(value => !response.raw.includes(value)), "response reflected private key material or a capability secret");
  }
  function metadata(response, teamId) {
    assertKeyMetadata(response.body, teamId);
  }
  function error(response, status, codes, teamId, { requireNoStore = true } = {}) {
    noSecretEcho(response);
    assert.equal(response.status, status, "key refusal status");
    object(response.body, ["error"], "key refusal", METADATA);
    object(response.body.error, ["code"], "key error", ["message", "details"]);
    assert.ok([codes].flat().includes(response.body.error.code), "key error code differs");
    if (Object.hasOwn(response.body.error, "message")) assert.equal(typeof response.body.error.message, "string");
    if (Object.hasOwn(response.body.error, "details")) {
      const details = response.body.error.details;
      assert.ok(details && typeof details === "object" && !Array.isArray(details), "key error details must be an object");
    }
    metadata(response, teamId);
    if (requireNoStore) noStore(response);
  }
  function validateChain(snapshots) {
    const latest = snapshots.at(-1);
    try {
      validateAgeConfiguration({
        server_instance_id: serverId, remote_team_id: fixture.primary.teamId,
        age_v1: {
          epoch_snapshots: snapshots, age_version: "contract",
          identity_files: Object.fromEntries(latest.history.map(row => [row.key_id, `fixture:${row.key_id}`])),
          checkpoint: {
            epoch_revision: latest.epoch_revision, writer_generation: latest.writer_generation,
            snapshot_sha256: ageSnapshotDigest(latest), confirmed_at: new Date().toISOString(),
          },
        },
      });
    } catch { throw new Error("handoff snapshot chain failed the existing local validator"); }
  }
  async function material(epoch, previous) {
    let value;
    try { value = await fixture.newEpoch({ epoch, teamId: fixture.primary.teamId, previous }); }
    catch { throw new Error("fixture could not create a real key epoch"); }
    object(value, ["key_id", "identity", "recipient", "snapshot"], "fixture epoch");
    assert.ok(KEY_ID.test(value.key_id) && RECIPIENT.test(value.recipient), "fixture epoch has invalid public material");
    nonempty(value.identity, "fixture epoch identity");
    forbiddenText.add(value.identity);
    assert.ok(value.snapshot.epoch_revision === String(epoch - 1), "fixture snapshot revision differs");
    return { ...value, epoch };
  }
  function epochResponse(response, status, epoch, winner) {
    noSecretEcho(response);
    assert.equal(response.status, status);
    object(response.body, status === 201 ? ["status", "epoch"] : ["status", "epoch", "key_id", "recipient"], "epoch result", METADATA);
    assert.ok(response.body.status === (status === 201 ? "registered" : "exists"), "epoch result status differs");
    assertKeyEpoch(response.body, epoch);
    if (status === 200) assert.ok(response.body.key_id === winner.key_id && response.body.recipient === winner.recipient, "existing epoch must return the winner's public half");
    metadata(response, fixture.primary.teamId); noStore(response);
  }
  async function bundle(expected, caller = primary, callerIdentity = fixture.primary.deviceIdentity) {
    const response = await data(caller, "/keys/bundle", fixture.primary.teamId);
    noSecretEcho(response);
    assert.equal(response.status, 200);
    object(response.body, ["format", "epochs", "snapshot_sha256", "bundle"], "sealed bundle", METADATA);
    assert.ok(response.body.format === "agmsg_age_v1_handoff", "bundle format differs");
    assert.ok(canonicalJson(response.body.epochs) === canonicalJson(expected.map(row => row.epoch)), "bundle must retain all registered epochs in order");
    assert.ok(typeof response.body.bundle === "string" && response.body.bundle.length > 0 && Buffer.from(response.body.bundle, "base64").toString("base64") === response.body.bundle, "bundle must be base64 ciphertext");
    const sealed = response.body.bundle;
    noStore(response); metadata(response, fixture.primary.teamId);
    forbiddenText.add(sealed);
    let plaintext, opened;
    try {
      plaintext = await fixture.openSealed(sealed, callerIdentity);
      opened = JSON.parse(plaintext);
      assert.ok(plaintext === canonicalJson(opened));
    } catch { throw new Error("bundle must decrypt to canonical JSON for the calling device"); }
    assertKeyHandoffHeader(opened);
    assert.ok(canonicalJson(opened.snapshots) === canonicalJson(expected.map(row => row.snapshot)), "handoff must contain exactly the retained snapshots");
    validateChain(opened.snapshots);
    assert.ok(response.body.snapshot_sha256 === ageSnapshotDigest(opened.snapshots.at(-1)), "returned digest must match the locally computed latest snapshot digest");
    assert.ok(Array.isArray(opened.identities) && opened.identities.length === expected.length, "handoff must contain every retained identity");
    const seen = new Set();
    for (const row of opened.identities) {
      object(row, ["key_id", "identity"], "handoff identity");
      const known = expected.find(epoch => epoch.key_id === row.key_id);
      assert.ok(known && !seen.has(row.key_id) && row.identity === known.identity, "handoff identity must match its retained epoch");
      seen.add(row.key_id);
    }
    let wrongRecipientRejected = false;
    try { await fixture.openSealed(sealed, fixture.foreign.deviceIdentity); } catch { wrongRecipientRejected = true; }
    assert.ok(wrongRecipientRejected, "bundle must be sealed only to the calling device");
  }
  async function encryptedMessage(epoch) {
    const plaintext = JSON.stringify({
      body: "fence-contract", created_at: new Date().toISOString(),
      from_agent: "contract-writer", to_agent: "contract-reader",
    });
    let blob;
    try {
      blob = await fixture.sealMessage(plaintext, epoch.recipient);
      assert.ok(typeof blob === "string" && blob.length > 0 && Buffer.from(blob, "base64").toString("base64") === blob);
      assert.ok(await fixture.openSealed(blob, epoch.identity) === plaintext);
    } catch { throw new Error("fixture could not seal a real message to the retained epoch"); }
    return { messages: [{ id: randomUUID(), envelope: { v: 1, cipher: "age-v1", key_id: epoch.key_id, blob } }] };
  }
  async function write(body) {
    const response = await data(primary, "/messages", fixture.primary.teamId, { method: "POST", body });
    noSecretEcho(response);
    return response;
  }

  describe("device registration and escrow HTTP contract", { concurrency: false }, () => {
    after(async () => { await fixture.dispose(); });
    before(async () => {
      const response = await data(primary, "/capabilities", fixture.primary.teamId);
      assert.equal(response.status, 200);
      serverId = response.body.server_instance_id;
      nonempty(serverId, "capabilities server ID");
    });

    it("advertises configured key escrow on unauthenticated origin health", async () => {
      const response = await request("/v1/health");
      noSecretEcho(response);
      assert.equal(response.status, 200);
      assert.ok(Array.isArray(response.body.features) && response.body.features.every(name => typeof name === "string"), "origin health must expose string feature names");
      assert.ok(response.body.features.includes("key-escrow"), "configured origin must advertise key escrow");
    });

    it("shows each device's recipient as bound at approval, and no route lets a caller change it", async () => {
      for (const identity of [primary, second, foreign]) {
        const response = await request("/v1/devices", { headers: { authorization: `Bearer ${await tokenOf(identity)}` } });
        assert.equal(response.status, 200);
        const own = response.body.devices.find(row => row.id === identity.deviceId);
        assert.ok(own?.thisMachine === true && own.devicePubkey === identity.devicePubkey, "the recipient must be the one bound at approval");
        noStore(response); noSecretEcho(response);
      }
      const registration = await request("/v1/devices", { method: "POST", headers: { authorization: `Bearer ${await tokenOf(primary)}` }, body: { team_id: primary.teamId, device_pubkey: foreign.devicePubkey, label: "x" } });
      assert.equal(registration.status, 404, "recipient registration is gone; binding is part of approval");
    });

    it("distinguishes malformed requests from invalid epoch material without retaining it", async () => {
      const candidate = await material(1, null);
      validateChain([candidate.snapshot]);
      const post = body => data(primary, "/keys/epochs", fixture.primary.teamId, { method: "POST", body });
      for (const body of [{}, { ...candidate, epoch: "1" }, { ...candidate, extra: true }]) {
        error(await post(body), 400, "bad_request", fixture.primary.teamId);
      }
      for (const [body, code] of [
        [{ ...candidate, epoch: 0, snapshot: { ...candidate.snapshot, epoch_revision: "-1" } }, "epoch_invalid"],
        [{ ...candidate, key_id: "INVALID" }, "key_id_invalid"],
        [{ ...candidate, recipient: "not-an-age-recipient" }, "recipient_invalid"],
        [{ ...candidate, identity: fixture.foreign.deviceIdentity }, "identity_mismatch"],
        [{ ...candidate, snapshot: { ...candidate.snapshot, epoch_revision: "99" } }, "snapshot_mismatch"],
        [await material(2, candidate), "previous_epoch_missing"],
      ]) error(await post(body), 422, code, fixture.primary.teamId);
      error(await data(primary, "/keys/bundle", fixture.primary.teamId), 409, "no_team_key", fixture.primary.teamId);
    });

    it("requires a valid device signature over the snapshot bytes exactly as sent", async () => {
      const candidate = await material(1, null);
      validateChain([candidate.snapshot]);
      const teamId = fixture.primary.teamId;
      const post = (options = {}) => data(primary, "/keys/epochs", teamId, { method: "POST", body: candidate, ...options });
      // missing signature, or one that is not base64url of 64 bytes: the strict body refuses it
      error(await post({ omitSig: true }), 400, "bad_request", teamId);
      error(await post({ sig: "not-a-signature" }), 400, "bad_request", teamId);
      // the old object-valued snapshot field is not accepted; the bytes travel as snapshot_b64
      const { snapshot, ...others } = candidate;
      error(await data(primary, "/keys/epochs", teamId, { method: "POST", body: undefined, raw: JSON.stringify({ ...others, snapshot, sig: "x".repeat(86) }) }), 400, "bad_request", teamId);
      // snapshot_b64 that is not base64, or not JSON once decoded
      for (const bad of ["***not base64***", Buffer.from("not json").toString("base64")]) {
        error(await data(primary, "/keys/epochs", teamId, { method: "POST", body: undefined, raw: JSON.stringify({ ...others, snapshot_b64: bad, sig: "x".repeat(86) }) }), 400, "bad_request", teamId);
      }
      // another device's key signs the right bytes: it does not verify for this device
      error(await post({ signer: foreign }), 403, "signature_invalid", teamId);
      // this device signs different bytes than the ones it sends: re-serialised after signing fails,
      // even though the content is the same
      error(await post({ snapshotText: JSON.stringify(candidate.snapshot, null, 2), signedText: canonicalJson(candidate.snapshot) }), 403, "signature_invalid", teamId);
      // and so does any change of content after signing
      const altered = { ...candidate.snapshot, writer_generation: "7" };
      error(await post({ snapshotText: canonicalJson(altered), signedText: canonicalJson(candidate.snapshot) }), 403, "signature_invalid", teamId);
      // none of the refused candidates registered an epoch
      error(await data(primary, "/keys/bundle", teamId), 409, "no_team_key", teamId);
    });

    it("registers one concurrent winner and returns a sealed complete retained chain", async () => {
      error(await data(primary, "/keys/bundle", fixture.primary.teamId), 409, "no_team_key", fixture.primary.teamId);
      const candidates = await Promise.all([material(1, null), material(1, null)]);
      assert.notEqual(candidates[0].key_id, candidates[1].key_id, "fixture epoch candidates must use distinct keys");
      for (const candidate of candidates) validateChain([candidate.snapshot]);
      const results = await Promise.all(candidates.map(body => data(primary, "/keys/epochs", fixture.primary.teamId, { method: "POST", body })));
      assert.equal(results.filter(response => response.status === 201).length, 1, "exactly one concurrent registration wins");
      assert.equal(results.filter(response => response.status === 200).length, 1, "the concurrent loser receives the existing public key");
      const winnerIndex = results.findIndex(response => response.status === 201);
      const winner = candidates[winnerIndex];
      epochResponse(results[winnerIndex], 201, 1, winner);
      epochResponse(results[1 - winnerIndex], 200, 1, winner);
      for (const candidate of candidates) epochResponse(await data(primary, "/keys/epochs", fixture.primary.teamId, { method: "POST", body: candidate }), 200, 1, winner);
      await bundle([winner]);
      const second = await material(2, winner);
      validateChain([winner.snapshot, second.snapshot]);
      error(await data(primary, "/keys/epochs", fixture.primary.teamId, { method: "POST", body: { ...second, key_id: winner.key_id } }), 422, "key_id_conflict", fixture.primary.teamId);
      epochResponse(await data(primary, "/keys/epochs", fixture.primary.teamId, { method: "POST", body: second }), 201, 2, second);
      epochResponse(await data(primary, "/keys/epochs", fixture.primary.teamId, { method: "POST", body: second }), 200, 2, second);
      // The bytes that were signed are the bytes that were sent: the same epoch sent again with a
      // pretty-printed snapshot is accepted (200 exists) when that is what was signed, and refused when
      // the signature covers other bytes.
      const teamId = fixture.primary.teamId;
      const pretty = JSON.stringify(second.snapshot, null, 2);
      epochResponse(await data(primary, "/keys/epochs", teamId, { method: "POST", body: second, snapshotText: pretty }), 200, 2, second);
      error(await data(primary, "/keys/epochs", teamId, { method: "POST", body: second, snapshotText: pretty, signedText: canonicalJson(second.snapshot) }), 403, "signature_invalid", teamId);
      await bundle([winner, second]);
      retained = [winner, second];
    });

    it("keeps unknown/revoked credentials and foreign/nonexistent teams indistinguishable", async () => {
      const absentTeam = "018f3f7e-ffff-7fff-8fff-ffffffffffff";
      await tokenOf(doomed); // a live token, then the device is removed
      await fixture.revokeDevice({ deviceId: doomed.deviceId });
      for (const [path, options] of [["/keys/bundle", {}], ["/keys/epochs", { method: "POST", body: {} }]]) {
        const a = await data(unknown, path, fixture.primary.teamId, options);
        const b = await data(doomed, path, fixture.primary.teamId, options);
        error(a, 401, "unauthenticated", fixture.primary.teamId); error(b, 401, "unauthenticated", fixture.primary.teamId);
        assert.ok(a.raw === b.raw, "unknown and revoked key credentials must be indistinguishable");
        const existing = await data(primary, path, fixture.foreign.teamId, options);
        const absent = await data(primary, path, absentTeam, options);
        error(existing, 404, ["not_found", "team-not-found"], fixture.foreign.teamId);
        error(absent, 404, ["not_found", "team-not-found"], absentTeam);
        assert.ok(existing.raw === absent.raw, "foreign and nonexistent key teams must be indistinguishable");
      }
    });

    it("seals the bundle only to the approval-bound recipient: the second device gets its own copy", async () => {
      assert.ok(retained.length === 2, "the complete retained chain must be registered first");
      await bundle(retained, second, second.deviceIdentity);
    });

    it("refuses writes under a controlled epoch fence while other retained keys still write", async () => {
      assert.equal(retained.length, 2, "the complete retained chain must be registered first");
      const previous = retained.at(-1);
      assert.equal((await write(await encryptedMessage(previous))).status, 200, "the current epoch must write before removal");
      try { await fixture.fenceEpoch({ teamId: fixture.primary.teamId, keyId: previous.key_id }); }
      catch { throw new Error("fixture could not establish a controlled epoch fence"); }
      const blocked = await encryptedMessage(previous);
      fencedMessage = blocked;
      for (let attempt = 0; attempt < 2; attempt++) {
        const response = await write(blocked);
        error(response, 409, "epoch-fenced", fixture.primary.teamId, { requireNoStore: false });
        object(response.body.error.details, ["team_id", "key_id"], "fenced epoch details");
        assert.ok(response.body.error.details.team_id === fixture.primary.teamId && response.body.error.details.key_id === previous.key_id, "fence must identify exactly the removed device's current team key");
      }
      assert.equal((await write(await encryptedMessage(retained[0]))).status, 200, "a different retained key must remain unfenced");
    });

    it("publishing the next epoch lifts the fence and accepts its previously refused write", async () => {
      assert.ok(retained.length === 2 && fencedMessage, "the controlled fence must be established first");
      const previous = retained.at(-1);
      const next = await material(3, previous);
      validateChain([...retained.map(row => row.snapshot), next.snapshot]);
      epochResponse(await data(primary, "/keys/epochs", fixture.primary.teamId, { method: "POST", body: next }), 201, 3, next);
      const accepted = await write(fencedMessage);
      assert.equal(accepted.status, 200, "publishing the next epoch must lift the old epoch fence");
      assert.ok(Array.isArray(accepted.body.acks) && accepted.body.acks.length === 1, "lifted write must acknowledge its message");
      const ack = accepted.body.acks[0];
      assert.ok(ack.id === fencedMessage.messages[0].id && ack.disposition === "stored" && typeof ack.server_seq === "string" && /^[1-9][0-9]*$/.test(ack.server_seq), "the previously refused message must be newly stored after lift");
      const replayed = await write(fencedMessage);
      assert.equal(replayed.status, 200);
      assert.ok(Array.isArray(replayed.body.acks) && replayed.body.acks.length === 1 && replayed.body.acks[0].id === ack.id && replayed.body.acks[0].disposition === "duplicate" && replayed.body.acks[0].server_seq === ack.server_seq, "replaying the lifted write must keep its stored sequence");
      assert.equal((await write(await encryptedMessage(next))).status, 200, "the new epoch must accept writes");
      await bundle([...retained, next]);
      retained = [...retained, next];
    });
  });
}
