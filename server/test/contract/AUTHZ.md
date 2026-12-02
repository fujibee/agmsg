# Accounts credential contract

`authz.contract.mjs` is the shared, HTTP-only contract for the accounts credential: device keys bound at approval, a nonce plus an Ed25519 signature that buys a 15-minute access token, and `Authorization: Bearer` with `Agmsg-Team-ID` on data routes. It replaces the capability-URL contract in `accounts.contract.mjs` (that file stays until both servers have moved). The open profile of the reference server is unauthenticated and is not covered.

```sh
node server/test/contract/authz.run.mjs --base-url "$ORIGIN" --fixture-module /path/to/fixture.mjs
```

Needs Node 22+, no package dependency. Run only against a disposable deployment.

## Wire contract the cases pin

| Step | Request | Answer |
|---|---|---|
| Code | `POST /v1/device/code {client_id, machine_name, device_recipient (age1…), device_sign_key (Ed25519, base64url, 32 bytes), team_ids?, env_markers?}` | `{device_code, user_code, verification_uri, expires_in: 900, interval: 5}`; no `verification_uri_complete`. Missing keys: 400 `device_keys_required` with a `message`; bad key format or unknown field: 400 `bad_request` |
| Poll | `POST /v1/device/token {device_code, client_id}` | pending/slow_down/denied/expired as before; on approval `{device_id, nonce}` once and nothing else |
| Nonce | `POST /v1/token/nonce {device_id}` | `{nonce, expires_in: 60}` for any device id (no existence oracle). Single use |
| Token | `POST /v1/token {device_id, nonce, audience, sig}` | `{access_token, expires_in: 900, expires_at (ISO 8601 UTC)}`. Many tokens per device; issuing one never revokes another |
| Data | `Authorization: Bearer` + `Agmsg-Team-ID` + `Agmsg-Protocol-Version: 1` on `<origin>/v1/...` | live check on every request |

- **Signed bytes** (`authz.bytes.mjs`, pinned by `authz-vectors.json`): token `agmsg-token-v1\n<audience>\n<device_id>\n<nonce>`; epoch `agmsg-epoch-v1\n<team_id>\n<epoch>\n<key_id>\n<hex sha256 of the snapshot bytes as sent>`; grant add `agmsg-grant-add-v1\n<audience>\n<device_id>\n<nonce>\n<team ids sorted, comma joined>`.
- **Audience** is the lowercase origin: no default port, no path, no trailing slash. The client sends the audience it signed; a different string gets 401 `audience_mismatch` with `expected_audience`.
- **Before the signature verifies** every refusal (unknown device, wrong key, wrong audience in the signed bytes, tampered, spent, expired or never-issued nonce) is one identical 401 `unauthenticated`, byte for byte. That includes a request whose signature does not verify but names the wrong audience: `audience_mismatch` is only for a request whose signature verifies over the audience it sent. After it verifies, `/v1/token` may answer 401 `device_revoked`, `device_expired` or `grant_missing`.
- **Data routes** answer a missing, malformed, unknown, or revoked-device token with one identical nested 401 `unauthenticated`; an expired token with 401 `token_expired` and `error.details.nonce`; a team outside the grants with the same 404 as a nonexistent team (header and path binding).
- **Grant add** for an existing device: `POST /v1/device/code {client_id, device_id, nonce, audience, team_ids, sig}`, same approval, no keys, same `device_id` back. While grants are the whole org it is accepted and changes nothing.
- **Removed**: `/t/<secret>/...`, `POST /v1/devices`, `POST /v1/device/activate` answer 404.

Proposed here and open for review: `audience` in the token body, `expected_audience` field, `expires_at` as ISO text, the grant-add body, the 401 status for `device_*` and `grant_missing`, `POST /v1/token/nonce` answering 200 for unknown devices, 404 for the removed routes.

## Fixture

`createFixture({baseUrl})` returns `{audience, teams: {primary: {teamId}, foreign: {teamId}, secondary?}, newRecipient(), approveGrant({userCode, decision, teamIds}), revokeDevice({deviceId}), expireDevice({deviceId}), dispose()}` and optionally `advanceClock(seconds)`, `expireAccessToken(token)`, `removeGrant({deviceId, teamId})`. Cases that need an optional callback skip with a stated reason. The several-teams case is marked `todo` (the reference server grants a device its own team only).

## Self-check

`authz.stub.fixture.mjs` is a throwaway in-process server that satisfies the contract; `AUTHZ_STUB_MUTATE=<name>` breaks one rule (twelve mutations), and each must fail the suite:

```sh
node server/test/contract/authz.run.mjs --base-url http://127.0.0.1:18791 --fixture-module server/test/contract/authz.stub.fixture.mjs
```

## Keys on Bearer

`authz-keys.contract.mjs` (runner `authz-keys.run.mjs`, fixture `authz-keys.stub.fixture.mjs` for shape) is the key-escrow contract on the same credential: `GET /v1/keys/bundle` and `POST /v1/keys/epochs` take `Authorization: Bearer` + `Agmsg-Team-ID`; there is no `/t/<secret>` path and no `POST /v1/devices` (the recipient is bound at approval, and a device that is not approved is simply unauthenticated). Epoch bodies carry `sig`: Ed25519 by the device key over `agmsg-epoch-v1\n<team_id>\n<epoch>\n<key_id>\n<hex sha256 of the snapshot>`, where the snapshot bytes are the canonical JSON of the snapshot, which is also how it is sent.

**Canonical form** (the repository's `canonicalJson`, scripts/internal/remote-sync.mjs): UTF-8 text, no whitespace; object keys sorted by UTF-16 code unit order (so `"A"` < `"a"` < `"é"` and `"1"` < `"10"` < `"2"`); strings and numbers written as ECMAScript `JSON.stringify` writes them (`\n`, `\"`, `\\` and `\u00xx` for other control characters, everything else literal, so non-ASCII text is not `\u`-escaped; `-0` is `0`, `1e21` is `1e+21`, `1.5e-7` stays `1.5e-7`); arrays keep their order; lone surrogates and non-finite numbers are refused. For finite numbers and well-formed strings this is the same text as RFC 8785 (JCS). `authz-vectors.json` `epoch_canonical` pins an input with nested objects, numeric keys, non-ASCII text, an astral character and edge-case numbers, its canonical text, the sha256 and the signature, so the client and both servers can prove the same bytes. The signature covers this canonical text, not the bytes a client happened to send: the same epoch re-sent with the snapshot pretty-printed or its keys reordered is still that epoch (200 `exists`), and a snapshot whose content differs from what was signed is 403 `signature_invalid`. The suite pins both. A missing or malformed `sig` is 400 `bad_request`; a well-formed signature that does not verify for the calling device is 403 `signature_invalid`. The bundle is sealed only to the recipient bound at approval, so two devices of one team each get their own copy.

Fixture: `{audience, primary, second, doomed, foreign, newEpoch, openSealed, sealMessage, revokeDevice({deviceId}), fenceEpoch({teamId, keyId}), dispose}` where each device is `{deviceId, teamId, signPrivateKey (Node KeyObject), devicePubkey, deviceIdentity, label}`. `primary`, `second` and `doomed` belong to the primary team (`doomed` is revoked mid-run); `foreign` belongs to another owner's team. The old capability-URL files stay until both servers have moved.

`authz-stub.test.mjs` runs both suites against the stub and checks nine mutations fail them; `authz-vectors.test.mjs` pins the signed bytes.
