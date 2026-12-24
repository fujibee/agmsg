// Unit coverage for the parts of account-key-new-lock-cli.mjs that do not need a network, a
// real browser, or a real terminal: the URL it builds, the opener argv per platform, and that
// the opener's exit status (not merely a successful spawn) decides whether it "opened".

import assert from "node:assert/strict";
import { EventEmitter } from "node:events";
import test from "node:test";
import { hasControllingTty, openBrowser, openerArgvFor, resetUrlFor } from "../scripts/internal/account-key-new-lock-cli.mjs";

test("hasControllingTty is false when opening /dev/tty fails (no controlling terminal)", () => {
  const openTty = () => { const err = new Error("ENXIO"); err.code = "ENXIO"; throw err; };
  assert.equal(hasControllingTty({ openTty }), false);
});

test("hasControllingTty is true when opening /dev/tty succeeds, and closes the fd it opened", async () => {
  const { openSync } = await import("node:fs");
  // A real fd (any one) stands in for /dev/tty here: hasControllingTty closes whatever openTty
  // hands back, so a fake non-fd number would make the real closeSync throw instead of
  // exercising the happy path this test is for.
  const openTty = () => openSync("/dev/null", "r");
  assert.equal(hasControllingTty({ openTty }), true);
});

test("resetUrlFor builds the fragment with the request id and nonce, request id percent-encoded", () => {
  const url = resetUrlFor("https://app.agmsg.cloud", "req id/with?chars", "abc123_-");
  assert.equal(url, "https://app.agmsg.cloud/reset#r=req%20id%2Fwith%3Fchars&n=abc123_-");
});

test("openerArgvFor: win32 never goes through cmd, so a fragment's & cannot be parsed as a command separator", () => {
  const [cmd, args] = openerArgvFor("win32", "https://app.agmsg.cloud/reset#r=abc&n=def");
  assert.notEqual(cmd, "cmd");
  assert.equal(args[args.length - 1], "https://app.agmsg.cloud/reset#r=abc&n=def");
});

test("openerArgvFor: darwin uses open, the url as a single argument", () => {
  assert.deepEqual(openerArgvFor("darwin", "https://x/y#z"), ["open", ["https://x/y#z"]]);
});

test("openerArgvFor: everything else uses xdg-open, the url as a single argument", () => {
  assert.deepEqual(openerArgvFor("linux", "https://x/y#z"), ["xdg-open", ["https://x/y#z"]]);
});

function fakeSpawn(exitCode) {
  return () => {
    const child = new EventEmitter();
    process.nextTick(() => child.emit("exit", exitCode));
    return child;
  };
}

test("openBrowser resolves true only when the opener process exits 0", async () => {
  const opened = await openBrowser("https://x/y", { platform: "linux", spawnFn: fakeSpawn(0) });
  assert.equal(opened, true);
});

test("openBrowser resolves false when the opener starts but exits non-zero (no display reachable)", async () => {
  const opened = await openBrowser("https://x/y", { platform: "linux", spawnFn: fakeSpawn(1) });
  assert.equal(opened, false);
});

test("openBrowser resolves false when spawning the opener itself throws", async () => {
  const opened = await openBrowser("https://x/y", { platform: "linux", spawnFn: () => { throw new Error("ENOENT"); } });
  assert.equal(opened, false);
});

test("openBrowser resolves false when the opener process emits an error", async () => {
  const spawnFn = () => {
    const child = new EventEmitter();
    process.nextTick(() => child.emit("error", new Error("ENOENT")));
    return child;
  };
  const opened = await openBrowser("https://x/y", { platform: "linux", spawnFn });
  assert.equal(opened, false);
});
