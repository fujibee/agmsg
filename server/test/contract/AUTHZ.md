# Accounts credential contract

`authz.contract.mjs` is the shared, HTTP-only contract for the accounts credential: device keys bound at approval, a nonce plus an Ed25519 signature that buys a 15-minute access token, and `Authorization: Bearer` with `Agmsg-Team-ID` on data routes. It replaces the capability-URL contract in `accounts.contract.mjs` (that file stays until both servers have moved). The open profile of the reference server is unauthenticated and is not covered.

```sh
node server/test/contract/authz.run.mjs --base-url "$ORIGIN" --fixture-module /path/to/fixture.mjs
```

Needs Node 22+, no package dependency. Run only against a disposable deployment.

## Wire contract the cases pin

| Step | Request | Answer |
|---|---|---|
| Code | `POST /v1/device/code {client_id, machine_name, device_recipient (age1…), device_sign_key (Ed25519, base64url, 32 bytes), team_ids?, env_markers?}` | `{device_code, user_code, verification_uri, expires_in: 900, interval: 5}`, plus an optional `verification_uri_complete`: when present it is an http(s) URL on the same origin as `verification_uri`, carrying `user_code`. A profile may omit it. Missing keys: 400 `device_keys_required` with a `message`; bad key format or unknown field: 400 `bad_request` |
| Poll | `POST /v1/device/token {device_code, client_id}` | pending/slow_down/denied/expired as before; on approval `{device_id, nonce}` once, plus an optional `team_ids` (the team ids this approval granted: the team the owner chose at issuance, or the added team for a grant-add). A profile may omit `team_ids`; when present it lists exactly the granted teams |
| Nonce | `POST /v1/token/nonce {device_id}` | `{nonce, expires_in: 60}` for any device id (no existence oracle). Single use |
| Token | `POST /v1/token {device_id, nonce, audience, sig}` | `{access_token, expires_in: 900, expires_at (ISO 8601 UTC)}`. Many tokens per device; issuing one never revokes another |
| Data | `Authorization: Bearer` + `Agmsg-Team-ID` + `Agmsg-Protocol-Version: 1` on `<origin>/v1/...` | live check on every request |

- **Signed bytes** (`authz.bytes.mjs`, pinned by `authz-vectors.json`): token `agmsg-token-v1\n<audience>\n<device_id>\n<nonce>`; epoch `agmsg-epoch-v1\n<team_id>\n<epoch>\n<key_id>\n<hex sha256 of the snapshot bytes as sent>`; grant add `agmsg-grant-add-v1\n<audience>\n<device_id>\n<nonce>\n<team ids sorted, comma joined>`.
- **Audience** is the lowercase origin: no default port, no path, no trailing slash. The client sends the audience it signed; a different string gets 401 `audience_mismatch` with `expected_audience`.
- **Before the signature verifies** every refusal (unknown device, wrong key, wrong audience in the signed bytes, tampered, spent, expired or never-issued nonce) is one identical 401 `unauthenticated`, byte for byte. That includes a request whose signature does not verify but names the wrong audience: `audience_mismatch` is only for a request whose signature verifies over the audience it sent. After it verifies, `/v1/token` may answer 401 `device_revoked`, `device_expired` or `grant_missing`.
- **Data routes** answer a missing, malformed, unknown, or revoked-device token with one identical nested 401 `unauthenticated`; an expired token with 401 `token_expired`; the response MAY carry `error.details.nonce`, and if it does the nonce is fresh, single use and good for 60 s at `/v1/token`, and if it does not the client calls `POST /v1/token/nonce` (the suite checks whichever the server does); a team outside the grants with the same 404 as a nonexistent team (header and path binding).
- **Grant add** for an existing device: `POST /v1/device/code {client_id, device_id, nonce, audience, team_ids, sig}`, same approval, no keys, same `device_id` back. While grants are the whole org it is accepted and changes nothing.
- **`team_ids` on `POST /v1/device/code` is bounded per profile**: the cloud caps it at 32 distinct ids together with any singular `team_id` already on the device (over the cap: 400 `bad_request`, no grant written); the OSS client sends at most one. No suite case: a profile-specific limit.
- **Removed**: `/t/<secret>/...`, `POST /v1/devices`, `POST /v1/device/activate` answer 404.

Proposed here and open for review: `audience` in the token body, `expected_audience` field, `expires_at` as ISO text, the grant-add body, the 401 status for `device_*` and `grant_missing`, `POST /v1/token/nonce` answering 200 for unknown devices, 404 for the removed routes.

## Fixture

`createFixture({baseUrl})` returns `{audience, teams: {primary: {teamId}, foreign: {teamId}, secondary?}, newRecipient(), approveGrant({userCode, decision, teamIds}), revokeDevice({deviceId}), expireDevice({deviceId}), dispose()}` and optionally `advanceClock(seconds)`, `expireAccessToken(token)`, `removeGrant({deviceId, teamId})`. Cases that need an optional callback skip with a stated reason. Per-device narrowing is profile-specific: the OSS reference server keeps per-device grants, the cloud gives every approved machine all of the org's teams. A fixture sets `perDeviceGrants: true` when its profile narrows; the `grant_missing` case and the several-teams case skip with a stated reason when it is not true, so the cloud profile does not fail them. The grant-add case stays shared (accepted, same device back; with whole-org grants it changes nothing visible).

## Self-check

`authz.stub.fixture.mjs` is a throwaway in-process server that satisfies the contract; `AUTHZ_STUB_MUTATE=<name>` breaks one rule (twelve mutations), and each must fail the suite:

```sh
node server/test/contract/authz.run.mjs --base-url http://127.0.0.1:18791 --fixture-module server/test/contract/authz.stub.fixture.mjs
```

## Keys on Bearer

`authz-keys.contract.mjs` (runner `authz-keys.run.mjs`) is the key-escrow contract on the same credential: `GET /v1/keys/bundle` and `POST /v1/keys/epochs` take `Authorization: Bearer` + `Agmsg-Team-ID`; there is no `/t/<secret>` path and no `POST /v1/devices` (the recipient is bound at approval, and a device that is not approved is simply unauthenticated).

**Epoch body**: strict `{epoch, key_id, identity, recipient, snapshot_b64, sig}`. `snapshot_b64` is the standard base64 of the snapshot's JSON text, the exact bytes the client signed; the server hashes the decoded bytes and parses them for validation (not base64 or not JSON: 400 `bad_request`; the old object-valued `snapshot` field is not accepted). `sig` is base64url of the 64-byte Ed25519 signature by the device key over `agmsg-epoch-v1\n<team_id>\n<epoch>\n<key_id>\n<hex sha256 of the decoded snapshot bytes>`. The signature covers the bytes as sent, not the content: the same snapshot re-serialised after signing (pretty-printed, other key order) fails with 403 `signature_invalid`, as does any change of content, another device's key, or a signature over different bytes. A missing or malformed `sig` is 400 `bad_request`. Clients should send the repository's canonical JSON (`canonicalJson`) so every digest stays stable, but the server does not require it. `authz-vectors.json` `epoch_as_sent` pins a snapshot with nested objects, numeric keys, non-ASCII text, an astral character and edge-case numbers, the bytes sent, their sha256, the signature, and the different signature the canonical re-encoding of the same content needs. The bundle returned by `GET /v1/keys/bundle` stays the existing canonical handoff JSON.

The bundle is sealed only to the recipient bound at approval, so two devices of one team each get their own copy.

Fixture: `{audience, primary, second, doomed, foreign, newEpoch, openSealed, sealMessage, revokeDevice({deviceId}), fenceEpoch({teamId, keyId}), dispose}` where each device is `{deviceId, teamId, signPrivateKey (Node KeyObject), devicePubkey, deviceIdentity, label}`. `primary`, `second` and `doomed` belong to the primary team (`doomed` is revoked mid-run); `foreign` belongs to another owner's team. The old capability-URL files stay until both servers have moved.

`authz-stub.test.mjs` runs both suites against the stub and checks nine mutations fail them; `authz-vectors.test.mjs` pins the signed bytes.
