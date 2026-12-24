// new-lock orchestration: the request/poll/confirm/commit sequence a connected computer runs to
// renew the account's lock when every other way in is lost. Every check of the server's answers
// is the server's own; this module's job is to never sign or show anything the server's answer
// has not first been checked against a value this device itself holds (the nonce it made, or
// the version-plus-one rule). The CLI layer (TTY reading, opening a local browser, network
// transport) is injected so this stays testable against a stub without a real terminal or HTTP
// stack; see the companion CLI wiring for how production supplies them.
import { createHash, randomBytes } from "node:crypto";
import {
  changeCommitText, checkRekeyBind, resetRequestText, signChangeCommit, signResetRequest,
} from "./account-key-rekey.mjs";
import { isRefusal } from "./remote-sync.mjs";

export class NewLockRefused extends Error {
  constructor(code, message) {
    super(message);
    this.name = "NewLockRefused";
    this.code = code;
  }
}

// A poll answer naming one of these statuses is final: it stops the run at once, with no more
// waiting out the ten minutes, because the server has already said this request will never
// become "ready". Anything else not yet "ready" (the server's own "waiting", or a transient
// failure of the poll request itself) is treated as "not yet" and retried.
const FINAL_POLL_REFUSALS = {
  expired: "the request expired before the browser step was completed",
  replaced: "another device replaced this request",
  refused: "the server refused this device's request",
};

// deps:
//   orgId, deviceId, oldVersion (this device's own current account-key read, taken right before
//   this call), signPem (this device's own sign key), postJson(path, body) -> parsed JSON,
//   getJson(path) -> parsed JSON (both throw on a non-2xx the same way the server's refusal
//   should read; getJson is also used, with path "/v1/account/key", to settle a lost commit
//   response -- see below), waitMs(ms) (overridable in tests so polling does not really sleep),
//   pollIntervalMs, pollTimeoutMs, confirmNewLock() -> boolean (the TTY y/N read, taken after
//   the binding has already been checked against the nonce this device holds; never called
//   before that), openLink(link) -> void (the local browser open; always called, whether or not
//   --print-link also prints it -- that's the caller's business), nonce/requestId/expiresAt/now
//   are overridable only for deterministic tests.
export async function runNewLock(deps) {
  const {
    orgId, deviceId, oldVersion, signPem, postJson, getJson, waitMs,
    pollIntervalMs = 2000, pollTimeoutMs = 600_000, confirmNewLock, openLink,
    nonce = randomBytes(32), requestId = randomBytes(16).toString("hex"),
    now = () => Math.floor(Date.now() / 1000),
  } = deps;

  // 540, not the server's full 600-second bound: a computer whose clock runs a little fast must
  // not be refused on every attempt for a reason it cannot fix.
  const expiresAt = deps.expiresAt ?? now() + 540;
  if (!Number.isSafeInteger(expiresAt)) throw new TypeError("expiresAt must be a safe integer (Unix seconds)");
  // The signed text and the request body carry the SAME decimal-string bytes -- not a number in
  // the body and a stringified number in the text, which could drift if either side's
  // stringification ever changed.
  const expiresAtDecimal = String(expiresAt);
  const nonceSha256Hex = createHash("sha256").update(nonce).digest("hex");
  const resetFields = { orgId, deviceId, requestId, nonceSha256Hex, expiresAt };
  const resetSig = signResetRequest(signPem, resetFields);
  const resetAnswer = await postJson("/v1/account-key/rekey", {
    request_id: requestId, nonce_sha256: nonceSha256Hex, expires_at: expiresAtDecimal, sig: resetSig,
  });

  // pageUrl: the server's own answer to the request this device just signed, not a value this
  // module builds -- the caller (the CLI) checks it against the address it actually asked before
  // opening anything there.
  await openLink({ requestId, nonceB64url: nonce.toString("base64url"), pageUrl: resetAnswer?.page_url });

  const deadline = now() + Math.ceil(pollTimeoutMs / 1000);
  let pending = null;
  while (now() < deadline) {
    let answer;
    try {
      answer = await getJson(`/v1/account-key/rekey/${requestId}`);
    } catch {
      // A transient failure of the poll request itself (a dropped connection, a 5xx) is not a
      // final answer from the server -- retry it as the next round rather than ending the run.
      await waitMs(pollIntervalMs);
      continue;
    }
    if (answer && answer.status === "ready") { pending = answer; break; }
    if (answer && Object.hasOwn(FINAL_POLL_REFUSALS, answer.status)) {
      throw new NewLockRefused(answer.status, FINAL_POLL_REFUSALS[answer.status]);
    }
    await waitMs(pollIntervalMs);
  }
  if (!pending) throw new NewLockRefused("timed_out", "the browser step was not completed in time");

  const newPub = pending.new_pub;
  // checkRekeyBind rebuilds the exact signed bytes from pending.version/new_pub and refuses
  // (rather than throwing) if either is not the type the signed text requires -- a version sent
  // as the string "4" is refused here, not silently coerced into the number 4.
  const bindOk = checkRekeyBind(nonce, { orgId, requestId, newVersion: pending.version, newPub }, pending.binding);
  if (!bindOk) throw new NewLockRefused("binding_mismatch", "the browser's answer did not match what this device asked for; nothing was signed");

  // The binding having matched proves pending.version was exactly the safe integer the signed
  // text carries -- it is used from here on without re-deriving it through Number().
  const newVersion = pending.version;
  if (newVersion !== oldVersion + 1) {
    throw new NewLockRefused("unexpected_version", `expected version ${oldVersion + 1}, the server offered ${newVersion}; nothing was signed`);
  }

  const confirmed = await confirmNewLock();
  if (!confirmed) throw new NewLockRefused("not_confirmed", "not confirmed; nothing was signed");

  const commitFields = { orgId, oldVersion, newVersion, newPub, deviceId };
  const commitSig = signChangeCommit(signPem, commitFields);
  try {
    await postJson(`/v1/account-key/rekey/${requestId}/commit`, { version: newVersion, new_pub: newPub, sig: commitSig });
  } catch (commitError) {
    // A definite 4xx answer (isRefusal: a non-retryable 4xx) means the server looked at this
    // request and declined it -- it was not applied, and there is nothing to settle by reading
    // anything back. Only the absence of an answer at all, or a 5xx, leaves the outcome genuinely
    // unknown, because a failure of THAT kind can still mean the request reached the server and
    // took effect before the failure arrived (a dropped connection, a timeout waiting for the
    // response).
    if (isRefusal(commitError)) {
      throw new NewLockRefused("commit_refused", `the server refused the commit request (${commitError.message}); nothing changed, and the new passkey that was made can be deleted`);
    }
    // A LOST answer -- no answer at all, a network error, a timeout -- is a different thing from
    // a 4xx: the request may still be sitting with the server and applied moments after this
    // failure arrived. A re-read taken right now can show the old version for that reason alone,
    // which proves nothing about what the server does next -- so the old version here must NOT
    // be read as "unchanged". Only seeing the NEW key already on the account settles this read as
    // a success; anything else, including the old key, stays unknown. (There is no server route
    // this function can ask whether the request has become terminal -- expired, replaced, or
    // refused -- so it does not guess at a wait; the caller is told to check again.) This is the
    // only retry in this function that is not a poll round, because it is reading a fact, not
    // waiting on one.
    let current;
    try {
      current = await getJson("/v1/account/key");
    } catch (rereadError) {
      throw new NewLockRefused("commit_unknown", `the commit request's outcome is unknown, and reading the account key again also failed (${rereadError?.message ?? rereadError}); keep the new passkey, and see which passkey opens the account on the agmsg page`);
    }
    if (current?.account_key_version === newVersion && current?.account_pub === newPub) {
      // The commit reached the server after all; the failure was only in hearing back from it.
      return { version: newVersion, pub: newPub };
    }
    throw new NewLockRefused("commit_unknown", "the commit request's answer was lost, and reading the account key again does not yet show the new key; the request may still be applied later -- keep the new passkey, and see which passkey opens the account on the agmsg page");
  }

  return { version: newVersion, pub: newPub };
}
