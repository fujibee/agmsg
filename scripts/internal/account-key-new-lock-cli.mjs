// The real transport for `remote.sh account new-lock <team>`: reads this device's own identity
// and the team's cloud binding, then drives runNewLock (account-key-new-lock.mjs) over the
// actual account-key routes on the api host, a real TTY confirmation, and a real browser open.
//
// Invocation (from remote.sh, which resolves these paths): node account-key-new-lock-cli.mjs
// <team-config-path> <key-file-path> [--print-link]
//
// AGMSG_SYNC_CONNECTION_DIR (or SKILL_DIR) must be set in the environment, the same as every
// other command here that reaches the network through remote-sync.mjs's bearer-token path. The
// same bearer token names this device's own device id to the server, so the device_id in the
// signed texts below (read once from infoFor, never from a second lookup) already has to be the
// one the server reads from that token's grant -- there is nothing further to check here.
//
// The terminal confirmation reads/writes the real console device: /dev/tty on POSIX, and on
// win32 the two separate console devices \\.\CONIN$ (read) and \\.\CONOUT$ (write) -- there is
// no single /dev/tty-like device there. A session with no real console (piped, redirected, or
// run with no console at all) fails to open these, which is the refusal this command relies on.
//
// This module exports main() but never calls it itself -- see account-key-new-lock-cli-entry.mjs
// for why: a "run only when executed directly" guard comparing import.meta.url (symlinks
// resolved by Node) against argv[1] (symlinks NOT resolved) silently does nothing, exit 0, on
// any install reached through a linked directory. Moving the call out to a file nothing imports
// removes the comparison instead of trying to get it right.
import { closeSync, createReadStream, openSync, readFileSync, writeSync } from "node:fs";
import { createInterface } from "node:readline";
import { spawn } from "node:child_process";
import { apiOriginOf, infoFor } from "./device-token.mjs";
import { keyFileMaterial } from "./key-file.mjs";
import { requestUnbound } from "./remote-sync.mjs";
import { runNewLock } from "./account-key-new-lock.mjs";

function refuse(message) {
  process.stderr.write(`agmsg: ${message}\n`);
  process.exitCode = 1;
}

// The exact line for a refusal that happens after the browser step (the page_url already
// checked, an open attempted) -- exact text, pinned by tests. Every such refusal means nothing
// changed EXCEPT commit_unknown, where the commit's own outcome was never learned (one re-read
// already tried and failed to settle it): claiming "unchanged" there could tell someone to delete
// their only working passkey, so it names the account page instead and leaves it to be checked
// by hand. Returns null for a refusal before the browser step, where none of this applies and the
// caller falls back to the error's own message.
export function postBrowserOutcomeMessage(error, browserStepReached, pageOrigin) {
  if (!browserStepReached) return null;
  if (error?.code === "commit_unknown") {
    return `Could not confirm the change. Keep the new passkey and try it on the agmsg account page (${pageOrigin}). If it opens your account, you are done. If not, run this command again.`;
  }
  return "Nothing changed on your account. The passkey you just made opens nothing and can be deleted.";
}

// The real console device paths this command reads/writes, never stdin/stderr: POSIX has one
// device for both directions, win32 has two. Exported so a test can assert the platform split
// without needing a real console.
export function ttyDevicePaths(platform) {
  if (platform === "win32") return { input: "\\\\.\\CONIN$", output: "\\\\.\\CONOUT$" };
  return { input: "/dev/tty", output: "/dev/tty" };
}

// Strict: the y/N read comes only from the real console device, never stdin or an argument.
// Opening it fails (ENXIO/ENOENT/EACCES, or on win32 when there is no console at all) when there
// is none, and that failure is the refusal -- there is no fallback to fd 0 here, unlike
// _remote_prompt_read's non-interactive path, because a new-lock confirmation signed on the
// strength of a redirected file or a piped answer is exactly the thing this command exists to
// prevent.
//
// Checked once, before the reset request is even sent (hasControllingTty), so a run with no
// terminal refuses before anything is posted, a browser is opened, or a poll starts -- not only
// at the moment the confirmation would otherwise be shown.
export function hasControllingTty({ platform = process.platform, openTty = openSync } = {}) {
  const { input, output } = ttyDevicePaths(platform);
  // On POSIX, a single open in "r+" mode checks both directions at once, same as before this
  // module learned about win32's two separate devices. On win32 there is no single fd that
  // covers both, so each device is opened and checked on its own.
  if (input === output) {
    let fd;
    try {
      fd = openTty(input, "r+");
    } catch {
      return false;
    }
    closeSync(fd);
    return true;
  }
  let inFd;
  try {
    inFd = openTty(input, "r");
  } catch {
    return false;
  }
  try {
    const outFd = openTty(output, "w");
    closeSync(outFd);
  } catch {
    closeSync(inFd);
    return false;
  }
  closeSync(inFd);
  return true;
}

// How long this read is allowed to sit with nobody typing anything -- running out counts the
// same as a plain "n" (nothing changed, and nothing further is sent or opened), not as an error
// of its own. setTimeoutFn/clearTimeoutFn are overridable so a test never actually waits out
// the real two minutes.
export const CONFIRM_TIMEOUT_MS = 120_000;

// openTty is exposed only so a test can point the read/write at a real pipe instead of a real
// console device -- ttyDevicePaths itself is not overridable, matching hasControllingTty's own
// injection point above.
export async function confirmFromTty(promptText, {
  platform = process.platform, openTty = openSync, timeoutMs = CONFIRM_TIMEOUT_MS,
  setTimeoutFn = setTimeout, clearTimeoutFn = clearTimeout,
} = {}) {
  const { input, output } = ttyDevicePaths(platform);
  let outFd;
  try {
    outFd = openTty(output, "w");
  } catch {
    throw new Error("this needs a terminal to confirm; refusing to read from a pipe, a file, or an argument");
  }
  // The prompt and the read go to the real console device, never stdin/stderr: writing the
  // prompt to stderr instead means a person whose stderr is redirected to a file sees nothing
  // and the read waits forever.
  writeSync(outFd, promptText);
  closeSync(outFd);
  let inFd;
  try {
    inFd = openTty(input, "r");
  } catch {
    throw new Error("this needs a terminal to confirm; refusing to read from a pipe, a file, or an argument");
  }
  const readable = createReadStream(null, { fd: inFd, autoClose: true });
  const rl = createInterface({ input: readable, terminal: true });
  let timer;
  try {
    // Racing a timer against the 'line' event is what gives this a bound at all: an attended
    // console with nobody answering, or a hidden one nobody can see, otherwise waits forever --
    // this is exactly what win-test's case (d) measured (an agent shell's read killed only by
    // its own 20s probe timeout). Running out resolves the SAME as a plain "n" (false), never
    // as a thrown error, so the caller's one existing refusal path covers both.
    const answer = await new Promise((resolve) => {
      timer = setTimeoutFn(() => resolve(null), timeoutMs);
      rl.once("line", (line) => resolve(line));
    });
    if (answer === null) return false;
    return /^y(es)?$/iu.test(answer.trim());
  } finally {
    // rl.close() alone leaves the process alive: it stops readline from reading, but does not
    // end or destroy the stream backing it, and a live console fd never reaches EOF on its own --
    // so the open handle keeps the event loop running long after this function has returned.
    clearTimeoutFn(timer);
    rl.close();
    readable.destroy();
  }
}

// The platform's own way to open a URL in the default browser, as an argv (importable and
// testable with no network and no real spawn). On win32 this is deliberately NOT `cmd /c start`:
// cmd parses `&` as a command separator, so a fragment URL's `#r=<id>&n=<nonce>` would open the
// page with no nonce at all and run "n=<nonce>" as a second, failing command -- putting the
// nonce into a visible error line. rundll32's url handler takes the whole string as one argument
// and never parses it.
export function openerArgvFor(platform, url) {
  if (platform === "darwin") return ["open", [url]];
  if (platform === "win32") return ["rundll32", ["url.dll,FileProtocolHandler", url]];
  return ["xdg-open", [url]];
}

// Built from the PARSED page_url's origin and pathname, not the raw string pageUrlIsTrusted
// was handed: a page_url ending in a bare "#" or "?" (empty fragment/query, so the checks
// above let it through) or carrying a user:pass@ part would otherwise survive into this
// string verbatim -- a trailing "#" turns the fragment this function appends into
// "##r=...", which the page never reads a nonce from.
export function resetUrlFor(pageUrl, requestId, nonceB64url) {
  const page = new URL(pageUrl);
  return `${page.origin}${page.pathname}#r=${encodeURIComponent(requestId)}&n=${nonceB64url}`;
}

// The CLI never builds the reset page's origin itself -- it comes back in the answer to the
// reset request this device just signed (page_url), the same way remote.sh already treats a
// device-flow answer's complete_uri: checked against the server it actually asked, never opened
// on the strength of the field's mere presence. The exact rule:
//   - https;
//   - no port, no query, and no fragment of its own -- a page_url that already carries a
//     fragment would push this module's own #r=...&n=... out of the page's reach;
//   - a path of exactly /reset;
//   - the hostname equal to the api host this device is already talking to, OR differing only
//     in its left-most label (api.agmsg.cloud / app.agmsg.cloud) -- and ONLY when both hosts
//     have at least three labels, so a two-label host (agmsg.example, or an attacker's
//     other.example) is never treated as a sibling of another two-label host on the same TLD;
//     with fewer than three labels on either side the hostname must match exactly.
export function pageUrlIsTrusted(pageUrl, apiOrigin) {
  let page, api;
  try {
    page = new URL(pageUrl);
    api = new URL(apiOrigin);
  } catch {
    return false;
  }
  if (page.protocol !== "https:") return false;
  if (page.port !== "" || page.username !== "" || page.password !== "") return false;
  // page.search/page.hash read "" for a BARE trailing "?" or "#" too (URL parses
  // "https://x/reset#" with an empty hash), so check the href itself for the character
  // rather than trust the parsed, already-emptied field.
  if (page.search !== "" || page.hash !== "" || page.href.includes("?") || page.href.includes("#")) return false;
  if (page.pathname !== "/reset") return false;
  if (page.hostname === api.hostname) return true;
  const pageLabels = page.hostname.split(".");
  const apiLabels = api.hostname.split(".");
  if (pageLabels.length < 3 || apiLabels.length < 3) return false;
  return pageLabels.slice(1).join(".") === apiLabels.slice(1).join(".");
}

// Opens the fragment URL. Always attempted, independent of --print-link, which only controls
// whether the link is also printed. Resolves true only once the opener process itself has exited
// 0 -- a spawn that starts and then fails (no display reachable, as over a bare SSH session) must
// not be read as "opened", or the only trace of the link is a message nobody asked for.
export function openBrowser(url, { platform = process.platform, spawnFn = spawn } = {}) {
  const [cmd, args] = openerArgvFor(platform, url);
  return new Promise((resolve) => {
    let child;
    try {
      child = spawnFn(cmd, args, { stdio: "ignore" });
    } catch { resolve(false); return; }
    child.on("error", () => resolve(false));
    child.on("exit", (code) => resolve(code === 0));
  });
}

// The exact prompt text, pinned by tests: no short code is shown or compared, because the
// HMAC binding (checked later, with the nonce only this device holds) already proves the page
// answering is the one this device opened.
export const NEW_LOCK_PROMPT =
  "This makes a new passkey the lock of your agmsg account. The old passkey and 6 digits stop working. Continue? (y/N) ";

// A declined or timed-out confirmation, taken before anything has been sent or opened, never
// claims a passkey was made (none was) -- that sentence only belongs to a refusal reached after
// the browser step, which postBrowserOutcomeMessage covers.
export const NOTHING_CHANGED_BEFORE_ANYTHING_SENT = "Nothing changed on your account.";

export async function main({
  confirm = confirmFromTty, request = requestUnbound, refuse: refuseFn = refuse,
  checkControllingTty = hasControllingTty, argv = process.argv.slice(2),
} = {}) {
  const args = argv;
  const printLink = args.includes("--print-link");
  const [teamConfigPath, keyFilePath] = args.filter((a) => a !== "--print-link");
  if (!teamConfigPath || !keyFilePath) {
    refuseFn("account new-lock needs the team's config and this device's key file");
    return;
  }

  if (!checkControllingTty()) {
    refuseFn("this needs a terminal to confirm; refusing before sending anything or opening a browser");
    return;
  }

  const installDir = process.env.AGMSG_SYNC_CONNECTION_DIR ?? process.env.SKILL_DIR;
  if (!installDir) { refuseFn("no install directory to read this device's identity from"); return; }

  const cfg = JSON.parse(readFileSync(teamConfigPath, "utf8"));
  const binding = cfg.remote_binding;
  if (!binding?.endpoint || !binding?.remote_team_id) {
    refuseFn("this team is not connected to a server; there is no account to renew a lock for");
    return;
  }

  // Asked before ANY request is sent and before a browser is ever opened: command, y, browser
  // with the new passkey. A console nobody can see, or nobody answering within the limit, has
  // therefore sent nothing and opened nothing: a timeout reads
  // the same as a plain "n" (confirmFromTty already resolves false for both), and the message
  // below never claims a passkey was made, because at this point none has been.
  const confirmed = await confirm(NEW_LOCK_PROMPT);
  if (!confirmed) { refuseFn(NOTHING_CHANGED_BEFORE_ANYTHING_SENT); return; }

  const origin = apiOriginOf(installDir, binding.endpoint);
  const apiBinding = { server_url: origin.origin, remote_team_id: binding.remote_team_id,
    server_instance_id: binding.server_instance_id };

  let material;
  try {
    material = keyFileMaterial(keyFilePath);
  } catch (error) {
    refuseFn(error?.message ?? "this device's key file could not be read");
    return;
  }
  const orgId = material.agent.org;
  if (!orgId) { refuseFn("this device's key file has no organization on it yet"); return; }

  let current;
  try {
    current = await request(apiBinding, "/v1/account/key", { method: "GET" });
  } catch (error) {
    refuseFn(`could not read this account's current key; nothing was sent (${error?.message ?? error})`);
    return;
  }
  if (!Number.isInteger(current?.account_key_version) || current.account_key_version < 1) {
    refuseFn("this account has no key yet; there is nothing to renew a lock for");
    return;
  }

  // device_id: the same one already adopted for this team's own cloud endpoint (its data-plane
  // audience). new-lock invents no separate identity -- the team argument only picks which
  // binding supplies the account; any team of this org on this machine gives the same answer.
  const deviceId = infoFor(installDir, binding.endpoint).device_id;
  if (!deviceId) {
    refuseFn("this machine has no device id at this server yet; approve it first with `remote.sh reapprove <team>`");
    return;
  }

  // Set once the page_url check passes and the browser step is actually attempted (whether or
  // not the browser opens automatically -- the page may still be reached by hand with
  // --print-link). From that point on, a passkey may already exist on the server's page even
  // though this device's own confirmation is still pending, so any later refusal has to say so.
  let browserStepReached = false;
  // Filled in only once browserStepReached is set, from the same page_url that already passed
  // pageUrlIsTrusted -- never built separately, so it can't name anywhere the trust check did not
  // itself approve.
  let pageOrigin = null;

  let result;
  try {
    result = await runNewLock({
      orgId, deviceId, oldVersion: current.account_key_version, signPem: material.sign_pem,
      postJson: (path, body) => request(apiBinding, path, {
        method: "POST", headers: { "Content-Type": "application/json" }, body: JSON.stringify(body),
      }),
      getJson: (path) => request(apiBinding, path, { method: "GET" }),
      waitMs: (ms) => new Promise((resolve) => setTimeout(resolve, ms)),
      openLink: async ({ requestId, nonceB64url, pageUrl }) => {
        if (!pageUrlIsTrusted(pageUrl, origin.origin)) {
          throw new Error("the server's answer named a page this device did not ask for; nothing was opened");
        }
        browserStepReached = true;
        pageOrigin = new URL(pageUrl).origin;
        const url = resetUrlFor(pageUrl, requestId, nonceB64url);
        if (printLink) process.stderr.write(`Open this link to continue: ${url}\n`);
        const opened = await openBrowser(url);
        if (!opened) {
          process.stderr.write(printLink
            ? "Could not open a browser automatically; open the link printed above.\n"
            : "Could not open a browser automatically; rerun with --print-link to get the link.\n");
        }
      },
    });
  } catch (error) {
    const message = postBrowserOutcomeMessage(error, browserStepReached, pageOrigin);
    if (message !== null) {
      refuseFn(message);
      return;
    }
    if (error?.name === "NewLockRefused") {
      refuseFn(`${error.message} (${error.code})`);
      return;
    }
    refuseFn(error?.message ?? String(error));
    return;
  }

  process.stdout.write("Done. Your new passkey now opens your agmsg account.\n");
}
