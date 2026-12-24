// Unit coverage for the parts of account-key-new-lock-cli.mjs that do not need a network, a
// real browser, or a real terminal: the URL it builds, the opener argv per platform, and that
// the opener's exit status (not merely a successful spawn) decides whether it "opened".

import assert from "node:assert/strict";
import { EventEmitter } from "node:events";
import test from "node:test";
import { hasControllingTty, openBrowser, openerArgvFor, pageUrlIsTrusted, postBrowserRefusalSuffix, resetUrlFor, ttyDevicePaths } from "../scripts/internal/account-key-new-lock-cli.mjs";

test("ttyDevicePaths: POSIX has one device for both directions; win32 has two, neither named /dev/tty", () => {
  const posix = ttyDevicePaths("darwin");
  assert.equal(posix.input, posix.output);
  const win = ttyDevicePaths("win32");
  assert.notEqual(win.input, win.output);
  assert.equal(win.input, "\\\\.\\CONIN$");
  assert.equal(win.output, "\\\\.\\CONOUT$");
});

test("hasControllingTty is false when opening /dev/tty fails (no controlling terminal)", () => {
  const openTty = () => { const err = new Error("ENXIO"); err.code = "ENXIO"; throw err; };
  assert.equal(hasControllingTty({ platform: "darwin", openTty }), false);
});

test("hasControllingTty is true when opening /dev/tty succeeds, and closes the fd it opened", async () => {
  const { openSync } = await import("node:fs");
  // A real fd (any one) stands in for /dev/tty here: hasControllingTty closes whatever openTty
  // hands back, so a fake non-fd number would make the real closeSync throw instead of
  // exercising the happy path this test is for.
  const openTty = () => openSync("/dev/null", "r");
  assert.equal(hasControllingTty({ platform: "darwin", openTty }), true);
});

test("hasControllingTty on POSIX opens /dev/tty in r+ (both directions checked by one open), not read-only", async () => {
  const { openSync } = await import("node:fs");
  let seenMode;
  const openTty = (path, mode) => { seenMode = mode; return openSync("/dev/null", "r"); };
  assert.equal(hasControllingTty({ platform: "darwin", openTty }), true);
  assert.equal(seenMode, "r+");
});

test("hasControllingTty on win32 opens CONIN$ and CONOUT$ separately, and is false if either fails", async () => {
  const { openSync } = await import("node:fs");
  const seen = [];
  const bothOpen = (path, mode) => { seen.push(path); return openSync("/dev/null", mode === "w" ? "w" : "r"); };
  assert.equal(hasControllingTty({ platform: "win32", openTty: bothOpen }), true);
  assert.deepEqual(seen, ["\\\\.\\CONIN$", "\\\\.\\CONOUT$"]);

  const onlyInputWorks = (path) => {
    if (path === "\\\\.\\CONOUT$") throw new Error("no console");
    return openSync("/dev/null", "r");
  };
  assert.equal(hasControllingTty({ platform: "win32", openTty: onlyInputWorks }), false);
});

test("hasControllingTty on win32 closes the input fd when the output device fails to open", async () => {
  const { fstatSync, openSync } = await import("node:fs");
  let inputFd;
  const openTty = (path) => {
    if (path === "\\\\.\\CONOUT$") throw new Error("no console");
    inputFd = openSync("/dev/null", "r");
    return inputFd;
  };
  assert.equal(hasControllingTty({ platform: "win32", openTty }), false);
  // A closed fd makes fstatSync throw EBADF; a leaked one would still answer.
  assert.throws(() => fstatSync(inputFd), /EBADF/u);
});

test("resetUrlFor adds the fragment to the server's own page_url, request id percent-encoded", () => {
  const url = resetUrlFor("https://app.agmsg.cloud/reset", "req id/with?chars", "abc123_-");
  assert.equal(url, "https://app.agmsg.cloud/reset#r=req%20id%2Fwith%3Fchars&n=abc123_-");
});

test("pageUrlIsTrusted: accepts the exact same host as the api origin", () => {
  assert.equal(pageUrlIsTrusted("https://api.agmsg.cloud/reset", "https://api.agmsg.cloud"), true);
});

test("pageUrlIsTrusted: accepts a page host differing only in its left-most label (app. vs api.)", () => {
  assert.equal(pageUrlIsTrusted("https://app.agmsg.cloud/reset", "https://api.agmsg.cloud"), true);
});

test("pageUrlIsTrusted: refuses a different domain entirely, even one ending the same way", () => {
  assert.equal(pageUrlIsTrusted("https://evil-agmsg.cloud/reset", "https://api.agmsg.cloud"), false);
  assert.equal(pageUrlIsTrusted("https://not-agmsg.cloud/reset", "https://api.agmsg.cloud"), false);
});

test("pageUrlIsTrusted: refuses a non-https page url, even on the trusted host", () => {
  assert.equal(pageUrlIsTrusted("http://api.agmsg.cloud/reset", "https://api.agmsg.cloud"), false);
});

test("pageUrlIsTrusted: refuses a malformed url rather than throwing", () => {
  assert.equal(pageUrlIsTrusted("not a url", "https://api.agmsg.cloud"), false);
  assert.equal(pageUrlIsTrusted(undefined, "https://api.agmsg.cloud"), false);
});

test("pageUrlIsTrusted: accepts a single-origin self-hosted server (page host equals api host exactly)", () => {
  assert.equal(pageUrlIsTrusted("https://agmsg.example.com/reset", "https://agmsg.example.com"), true);
});

test("pageUrlIsTrusted: with a two-label api host, the label swap is not allowed -- the host must match exactly", () => {
  assert.equal(pageUrlIsTrusted("https://other.example/reset", "https://agmsg.example"), false);
  assert.equal(pageUrlIsTrusted("https://evil.com/reset", "https://example.com"), false);
  assert.equal(pageUrlIsTrusted("https://evil.cloud/reset", "https://agmsg.cloud"), false);
});

test("pageUrlIsTrusted: refuses a page_url carrying a port, a query, or a fragment of its own", () => {
  assert.equal(pageUrlIsTrusted("https://api.agmsg.cloud:8443/reset", "https://api.agmsg.cloud"), false);
  assert.equal(pageUrlIsTrusted("https://app.agmsg.cloud/reset?x=1", "https://api.agmsg.cloud"), false);
  assert.equal(pageUrlIsTrusted("https://app.agmsg.cloud/reset#frag", "https://api.agmsg.cloud"), false);
});

test("pageUrlIsTrusted: refuses a page_url whose path is not exactly /reset", () => {
  assert.equal(pageUrlIsTrusted("https://app.agmsg.cloud/anything", "https://api.agmsg.cloud"), false);
  assert.equal(pageUrlIsTrusted("https://app.agmsg.cloud/reset/", "https://api.agmsg.cloud"), false);
  assert.equal(pageUrlIsTrusted("https://app.agmsg.cloud/", "https://api.agmsg.cloud"), false);
});

test("pageUrlIsTrusted: refuses a bare trailing ? or #, and a user:pass@ part", () => {
  assert.equal(pageUrlIsTrusted("https://app.agmsg.cloud/reset#", "https://api.agmsg.cloud"), false);
  assert.equal(pageUrlIsTrusted("https://app.agmsg.cloud/reset?", "https://api.agmsg.cloud"), false);
  assert.equal(pageUrlIsTrusted("https://user:pass@app.agmsg.cloud/reset", "https://api.agmsg.cloud"), false);
});

test("resetUrlFor builds the link from the parsed origin and pathname, never the raw page_url string", () => {
  assert.equal(resetUrlFor("https://app.agmsg.cloud/reset#", "req", "nonce"), "https://app.agmsg.cloud/reset#r=req&n=nonce");
  assert.equal(resetUrlFor("https://app.agmsg.cloud/reset?", "req", "nonce"), "https://app.agmsg.cloud/reset#r=req&n=nonce");
  assert.equal(resetUrlFor("https://user:pass@app.agmsg.cloud/reset", "req", "nonce"), "https://app.agmsg.cloud/reset#r=req&n=nonce");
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

test("postBrowserRefusalSuffix: a commit_unknown error never claims the lock is unchanged, even after the browser step", () => {
  const suffix = postBrowserRefusalSuffix({ code: "commit_unknown" }, true);
  assert.match(suffix, /not known whether/u);
  assert.doesNotMatch(suffix, /unchanged/u);
});

test("postBrowserRefusalSuffix: a pre-browser refusal (binding_mismatch, etc.) adds nothing", () => {
  assert.equal(postBrowserRefusalSuffix({ code: "binding_mismatch" }, false), "");
});

test("postBrowserRefusalSuffix: a post-browser refusal that is NOT commit_unknown says the old passkey is unchanged", () => {
  const suffix = postBrowserRefusalSuffix({ code: "not_confirmed" }, true);
  assert.match(suffix, /unchanged/u);
  assert.match(suffix, /can be deleted/u);
});

test("postBrowserRefusalSuffix: commit_lost_unchanged also says unchanged -- the re-read already confirmed it", () => {
  const suffix = postBrowserRefusalSuffix({ code: "commit_lost_unchanged" }, true);
  assert.match(suffix, /unchanged/u);
  assert.match(suffix, /can be deleted/u);
});
