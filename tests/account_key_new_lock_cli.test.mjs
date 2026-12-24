// Unit coverage for the parts of account-key-new-lock-cli.mjs that do not need a network, a
// real browser, or a real terminal: the URL it builds, the opener argv per platform, and that
// the opener's exit status (not merely a successful spawn) decides whether it "opened".

import assert from "node:assert/strict";
import { execFileSync } from "node:child_process";
import { EventEmitter } from "node:events";
import { closeSync, mkdirSync, mkdtempSync, openSync, rmSync, writeFileSync, writeSync } from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";
import test from "node:test";
import {
  confirmFromTty, hasControllingTty, main, NEW_LOCK_PROMPT, NOTHING_CHANGED_BEFORE_ANYTHING_SENT,
  openBrowser, openerArgvFor, pageUrlIsTrusted, postBrowserOutcomeMessage, resetUrlFor, ttyDevicePaths,
} from "../scripts/internal/account-key-new-lock-cli.mjs";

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

test("confirmFromTty destroys the input stream after reading the answer -- a console device never hits EOF on its own, so leaving the stream open (as rl.close() alone does) would keep the process alive forever", async () => {
  // A fifo stands in for a real console device here: like a live TTY, and unlike a regular
  // file, its read end never sees EOF while a writer still holds it open -- so this reproduces
  // win-test's hang (node still alive 40s after the answer) in a way a plain file read cannot.
  const dir = mkdtempSync(join(tmpdir(), "agmsg-tty-test-"));
  const fifoPath = join(dir, "fake-tty");
  execFileSync("mkfifo", [fifoPath]);
  // Opened "r+" so this call itself does not block waiting for a reader/writer pair.
  const writerFd = openSync(fifoPath, "r+");
  writeSync(writerFd, "y\n");
  try {
    const openTty = () => openSync(fifoPath, "r+");
    const answered = await confirmFromTty("continue? (y/N) ", { platform: "darwin", openTty });
    assert.equal(answered, true);
  } finally {
    try { closeSync(writerFd); } catch { /* best effort cleanup */ }
    rmSync(dir, { recursive: true, force: true });
  }
});

test("confirmFromTty: running out the limit with nobody answering resolves false (the same as a plain n), not an error, and closes its handles", async () => {
  // No writer ever sends a line on this fifo -- the read genuinely never completes on its own,
  // the same shape as win-test's case (d): an agent shell got a console, nobody is watching it,
  // and the read just waits. A short injected timeout (never the real two minutes) is what
  // gives this a bound at all.
  const dir = mkdtempSync(join(tmpdir(), "agmsg-tty-test-"));
  const fifoPath = join(dir, "fake-tty");
  execFileSync("mkfifo", [fifoPath]);
  const holderFd = openSync(fifoPath, "r+"); // keeps the fifo's write end open; nothing written
  try {
    const openTty = () => openSync(fifoPath, "r+");
    let cleared = false;
    const answered = await confirmFromTty("continue? (y/N) ", {
      platform: "darwin", openTty, timeoutMs: 20,
      setTimeoutFn: (fn, ms) => setTimeout(fn, ms),
      clearTimeoutFn: (t) => { cleared = true; clearTimeout(t); },
    });
    assert.equal(answered, false);
    assert.equal(cleared, true);
  } finally {
    try { closeSync(holderFd); } catch { /* best effort cleanup */ }
    rmSync(dir, { recursive: true, force: true });
  }
});

// A minimal fixture for main(): a team config naming a remote binding, and an empty install
// dir (never read before the confirmation, and in the declined/timed-out cases never read at
// all beyond this). Real files, not mocks, for everything main() itself opens with fs calls --
// only the network (request) and the TTY read (confirm) are stubbed. AGMSG_SYNC_CONNECTION_DIR
// is set here (and restored by run()'s finally) because main() checks it before it ever asks
// for confirmation, so every one of these tests needs it set to reach that point at all.
function makeMainFixture() {
  const dir = mkdtempSync(join(tmpdir(), "agmsg-new-lock-main-test-"));
  const installDir = join(dir, "install");
  mkdirSync(installDir, { recursive: true });
  const teamConfigPath = join(dir, "config.json");
  writeFileSync(teamConfigPath, JSON.stringify({
    remote_binding: { endpoint: "https://api.agmsg.cloud", remote_team_id: "team_1" },
  }));
  const keyFilePath = join(dir, "agmsg-keys.json");
  return { dir, installDir, teamConfigPath, keyFilePath };
}

async function withMainFixture(run) {
  const fixture = makeMainFixture();
  const previousInstallDir = process.env.AGMSG_SYNC_CONNECTION_DIR;
  process.env.AGMSG_SYNC_CONNECTION_DIR = fixture.installDir;
  try {
    await run(fixture);
  } finally {
    if (previousInstallDir === undefined) delete process.env.AGMSG_SYNC_CONNECTION_DIR;
    else process.env.AGMSG_SYNC_CONNECTION_DIR = previousInstallDir;
    rmSync(fixture.dir, { recursive: true, force: true });
  }
}

test("main(): a declined confirmation sends no request at all, opens no browser, and says plainly that nothing changed -- before anything was made", async () => {
  await withMainFixture(async (fixture) => {
    const refusals = [];
    const requests = [];
    await main({
      argv: [fixture.teamConfigPath, fixture.keyFilePath],
      checkControllingTty: () => true,
      confirm: async (prompt) => { assert.equal(prompt, NEW_LOCK_PROMPT); return false; },
      request: (...args) => { requests.push(args); throw new Error("main() must not send a request before the confirmation"); },
      refuse: (message) => refusals.push(message),
    });
    assert.deepEqual(requests, []);
    assert.deepEqual(refusals, [NOTHING_CHANGED_BEFORE_ANYTHING_SENT]);
  });
});

test("main(): a timed-out confirmation (confirmFromTty's own false) is handled exactly like a plain n -- same refusal, still zero requests", async () => {
  await withMainFixture(async (fixture) => {
    const refusals = [];
    await main({
      argv: [fixture.teamConfigPath, fixture.keyFilePath],
      checkControllingTty: () => true,
      confirm: async () => false, // confirmFromTty already folds a timeout into this same false
      request: () => { throw new Error("must not be called"); },
      refuse: (message) => refusals.push(message),
    });
    assert.deepEqual(refusals, [NOTHING_CHANGED_BEFORE_ANYTHING_SENT]);
  });
});

test("main(): with no controlling terminal at all, refuses before even asking for confirmation, and before any request", async () => {
  await withMainFixture(async (fixture) => {
    const refusals = [];
    const confirms = [];
    await main({
      argv: [fixture.teamConfigPath, fixture.keyFilePath],
      checkControllingTty: () => false,
      confirm: async () => { confirms.push(1); return true; },
      request: () => { throw new Error("must not be called"); },
      refuse: (message) => refusals.push(message),
    });
    assert.deepEqual(confirms, []);
    assert.equal(refusals.length, 1);
    assert.match(refusals[0], /needs a terminal/u);
  });
});

test("main(): a confirmed y proceeds to send the current-key request -- the confirmation is not the only thing standing before every request", async () => {
  await withMainFixture(async (fixture) => {
    execFileSync(process.execPath, [join(import.meta.dirname, "..", "scripts", "internal", "key-file-cli.mjs"), "create", fixture.keyFilePath]);
    execFileSync(process.execPath, [join(import.meta.dirname, "..", "scripts", "internal", "key-file-cli.mjs"), "set-namespace", fixture.keyFilePath, "--org", "org_1", "--agent", "device_1"]);
    const requests = [];
    const refusals = [];
    await main({
      argv: [fixture.teamConfigPath, fixture.keyFilePath],
      checkControllingTty: () => true,
      confirm: async () => true,
      request: (...args) => { requests.push(args); throw new Error("stop after the first request for this test"); },
      refuse: (message) => refusals.push(message),
    });
    assert.equal(requests.length, 1);
    assert.equal(requests[0][1], "/v1/account/key");
    assert.equal(refusals.length, 1);
    assert.match(refusals[0], /could not read this account's current key/u);
  });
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

test("postBrowserOutcomeMessage: a pre-browser refusal (binding_mismatch, etc.) returns null, so the caller uses the error's own message", () => {
  assert.equal(postBrowserOutcomeMessage({ code: "binding_mismatch" }, false, null), null);
});

test("postBrowserOutcomeMessage: commit_unknown names the account page and says to try it, never claims the lock is unchanged", () => {
  const message = postBrowserOutcomeMessage({ code: "commit_unknown" }, true, "https://app.example");
  assert.equal(message, "Could not confirm the change. Keep the new passkey and try it on the agmsg account page (https://app.example). If it opens your account, you are done. If not, run this command again.");
});

test("postBrowserOutcomeMessage: any other post-browser refusal (not_confirmed, binding_mismatch, a final poll refusal) says plainly that nothing changed", () => {
  for (const code of ["not_confirmed", "binding_mismatch", "unexpected_version", "expired", "commit_refused"]) {
    assert.equal(
      postBrowserOutcomeMessage({ code }, true, "https://app.example"),
      "Nothing changed on your account. The passkey you just made opens nothing and can be deleted.",
    );
  }
});
