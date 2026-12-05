import assert from "node:assert/strict";
import test from "node:test";
import { failureText } from "../scripts/internal/remote-sync.mjs";

async function thrownBy(cause) {
  const stub = async () => { throw new TypeError("fetch failed", { cause }); };
  try { await stub("https://sync.example/v1/x?token=SECRET"); } catch (error) { return error; }
  return null;
}

test("a failed fetch names the cause's code", async () => {
  assert.equal(failureText(await thrownBy({ code: "ECONNRESET" })), "fetch failed (ECONNRESET)");
});

test("without a code the cause's message is used, with any address cut out", async () => {
  const text = failureText(await thrownBy(new Error("connect failed to https://sync.example/v1/x?token=SECRET now")));
  assert.equal(text, "fetch failed (connect failed to <address> now)");
  assert.ok(!text.includes("SECRET") && !text.includes("sync.example"));
});

test("a failure with no cause, or another message, is unchanged", () => {
  assert.equal(failureText(new TypeError("fetch failed")), "fetch failed");
  assert.equal(failureText(new Error("interval must be at least 0.2 seconds")), "interval must be at least 0.2 seconds");
  assert.equal(failureText(Object.assign(new Error("other"), { cause: { code: "X" } })), "other");
});

test("a code found deeper in the cause chain is used", async () => {
  const inner = Object.assign(new Error("socket hang up"), { code: "UND_ERR_SOCKET" });
  const middle = new Error("wrapped"); middle.cause = inner;
  assert.equal(failureText(await thrownBy(middle)), "fetch failed (UND_ERR_SOCKET)");
});
