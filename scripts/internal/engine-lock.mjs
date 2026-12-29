// The lifetime lock of a team's sync engine: the one place that says "an engine for this
// team is running", taken by the engine itself for as long as it runs. Whoever starts an
// engine (agmsgd's supervisor, a session start, a unit, an old script that reaches this
// code) meets the same rule, and an engine that cannot take it ends instead of becoming
// a second writer. Pid files and "is one running" checks before a start stay as they are
// but are no longer what keeps two engines apart.
//
// The record names the engine (pid, start time, command) and, when agmsgd started it,
// that agmsgd (pid, start time), so a new agmsgd can end only the engine its own previous
// run started, and never an engine that is not its own.

import { linkSync, mkdirSync, readdirSync, readFileSync, renameSync, rmdirSync, statSync, unlinkSync, writeFileSync } from "node:fs";
import { execFile, execFileSync } from "node:child_process";
import { randomBytes } from "node:crypto";
import { hostname } from "node:os";
import { basename, join } from "node:path";

export const EXIT_SYNC_HELD = 14;
const TAKEOVER_STALE_MS = 30_000;
const UNREADABLE_GRACE_MS = 10_000;

export function engineLockPath(runDir, team) { return join(runDir, `remote-sync.${team}.lifetime`); }

export function defaultIsAlive(pid) {
  try { process.kill(pid, 0); return true; } catch (error) { return error?.code === "EPERM"; }
}

// The command line of a process, or "" when it cannot be read. One process spawn per call
// on macOS (ps) and Windows (PowerShell, bounded to 5 s); none on Linux (/proc).
// `platform` and `run` are for tests.
export function defaultCmdline(pid, { platform = process.platform, run = execFileSync } = {}) {
  if (!Number.isInteger(pid) || pid <= 0) return "";
  try {
    if (platform === "linux") return readFileSync(`/proc/${pid}/cmdline`, "utf8").split("\0").join(" ").trim();
    if (platform === "win32") {
      // CIM, not wmic (gone from current Windows). The pid is an integer checked above.
      const out = run("powershell.exe", ["-NoProfile", "-NonInteractive", "-Command",
        `(Get-CimInstance Win32_Process -Filter 'ProcessId=${pid}').CommandLine`],
      { encoding: "utf8", timeout: 5000, windowsHide: true });
      return String(out).trim();
    }
    return String(run("ps", ["-o", "command=", "-p", String(pid)], { encoding: "utf8", timeout: 2000 })).trim();
  } catch { return ""; }
}

// What Windows says about a live process: its creation time (ms since the epoch) and its command
// line, from one PowerShell CIM query, or null when it cannot be read (no such process, access
// denied, a timeout). Asynchronous, so a caller never waits for it: the query took 3.7 to 5.8 s on a
// test machine, so it gets a generous limit. Other platforms do not use it. `platform` and `run`
// are for tests.
export function defaultProcessFacts(pid, { platform = process.platform, run = execFile } = {}) {
  if (platform !== "win32" || !Number.isInteger(pid) || pid <= 0) return Promise.resolve(null);
  // The pid is an integer checked above. First line: the creation time; the rest: the command line.
  const query = `$p = Get-CimInstance Win32_Process -Filter 'ProcessId=${pid}'; if ($p) { ([DateTimeOffset]$p.CreationDate).ToUnixTimeMilliseconds(); $p.CommandLine }`;
  return new Promise((resolve) => {
    try {
      run("powershell.exe", ["-NoProfile", "-NonInteractive", "-Command", query], { encoding: "utf8", timeout: 30_000, windowsHide: true }, (error, out) => {
        if (error) { resolve(null); return; }
        resolve(parseProcessFacts(String(out)));
      });
    } catch { resolve(null); }
  });
}

export function parseProcessFacts(out) {
  const lines = out.replace(/\r/gu, "").split("\n");
  const first = (lines.shift() ?? "").trim();
  if (!/^[0-9]{10,16}$/u.test(first)) return null;
  const command = lines.join("\n").trim();
  return command === "" ? null : { startMs: Number(first), command };
}

// Splits a command line into words, honouring double quotes ("C:\Program Files\node.exe" is one
// word, as Windows writes it) and dropping the quotes.
export function splitCommandLine(command) {
  const words = [];
  let current = "";
  let inWord = false;
  let quoted = false;
  for (const ch of command) {
    if (ch === '"') { quoted = !quoted; inWord = true; continue; }
    if (!quoted && /\s/u.test(ch)) { if (inWord) { words.push(current); current = ""; inWord = false; } continue; }
    current += ch; inWord = true;
  }
  if (inWord) words.push(current);
  return words;
}

function readRecord(path) {
  try { const value = JSON.parse(readFileSync(path, "utf8")); return value && typeof value === "object" ? value : null; } catch { return null; }
}

// An engine command line names remote-sync.mjs, then `run`, and carries `--team <team>`
// as its own arguments; other options (--interval, --limit) may come before or after. A
// command line that cannot be read (Windows, a sandbox) is taken as a match: a live pid is
// treated as the holder rather than risk a second writer.
export function isEngineCommand(command, team) {
  if (command === "") return true;
  const words = splitCommandLine(command);
  const script = words.findIndex(word => /(^|[\\/])remote-sync\.mjs$/u.test(word));
  if (script < 0 || words[script + 1] !== "run") return false;
  for (let i = script + 2; i < words.length; i += 1) {
    if (words[i] === "--team") return words[i + 1] === team;
    if (words[i].startsWith("--team=")) return words[i] === `--team=${team}`;
  }
  return false;
}

// The record's engine is alive and is still this team's engine (not a reused pid).
export function liveHolder(record, team, { isAlive = defaultIsAlive, cmdlineOf = defaultCmdline } = {}) {
  if (!record || !Number.isInteger(record.pid) || record.pid <= 1) return false;
  return isAlive(record.pid) && isEngineCommand(cmdlineOf(record.pid), team);
}

// Files a contender moved aside while replacing a lock (<lock>.reap.*). Looked at right after a
// start has published its own lock, so that either the one who moved a lock aside or the one who
// published sees the other. A record whose engine is gone is deleted. A record whose engine is
// alive was moved aside by a contender that could not put it back: this start gives its own lock
// up again, puts that one back (link never overwrites) and answers with that engine as holder.
// No work has been started yet, so no running engine stops. A file that cannot be read is left.
function settleAsideLocks({ runDir, path, token, team, isAlive, cmdlineOf, restoreLink }) {
  let names = [];
  try { names = readdirSync(runDir).filter((n) => n.startsWith(`${basename(path)}.reap.`)); } catch { return null; }
  for (const name of names) {
    const file = `${runDir}/${name}`;
    const kept = readRecord(file);
    if (!kept) continue;
    // A stalled mover can have taken this start's own lock aside between its publish and this look:
    // put it back and carry on as the holder.
    if (kept.token === token) { try { restoreLink(file, path); unlinkSync(file); } catch { /* the path is taken, or it failed */ } continue; }
    if (!liveHolder(kept, team, { isAlive, cmdlineOf })) { try { unlinkSync(file); } catch { /* gone */ } continue; }
    if (readRecord(path)?.token === token) { try { unlinkSync(path); } catch { /* gone */ } }
    try { restoreLink(file, path); try { unlinkSync(file); } catch { /* gone */ } return { holder: kept }; }
    catch (error) {
      // The path taken again is not a failure: that lock is someone's, and the file stays for the
      // next start. Any other failure is reported with the file's path.
      return error?.code === "EEXIST" ? { holder: kept } : { holder: kept, kept: file, reason: error?.code ?? "unknown" };
    }
  }
  return null;
}

// Takes the lock or says who holds it. A record whose engine is gone (killed, a crash, a
// hard kill with no cleanup) is stale and is replaced; two contenders replacing it at once
// are serialised by a short-lived directory, so only one of them wins.
export function acquireEngineLock({ runDir, team, supervisor = null, isAlive = defaultIsAlive, cmdlineOf = defaultCmdline, now = Date.now, pid = process.pid, beforeUnlink = null, afterCheck = null, afterMove = null, restoreLink = linkSync, sleepMs = (ms) => Atomics.wait(new Int32Array(new SharedArrayBuffer(4)), 0, 0, ms) }) {
  mkdirSync(runDir, { recursive: true, mode: 0o700 });
  const path = engineLockPath(runDir, team);
  const token = randomBytes(12).toString("hex");
  const mine = {
    format: 1, team, pid, token, host: hostname(), started_at: new Date(now()).toISOString(),
    command: `remote-sync.mjs run --team ${team}`, supervisor,
  };
  // The record is written to its own file first and published with link(2), which fails if
  // the lock exists: a lock is never visible empty or half written, so a second contender
  // can never mistake a record being created for a stale one.
  const publish = () => {
    const staged = `${path}.${pid}.${token}.tmp`;
    writeFileSync(staged, `${JSON.stringify(mine)}\n`, { mode: 0o600 });
    try { linkSync(staged, path); return true; }
    catch (error) { if (error?.code === "EEXIST") return false; throw error; }
    finally { try { unlinkSync(staged); } catch { /* gone */ } }
  };
  for (let attempt = 0; attempt < 3; attempt += 1) {
    if (publish()) {
      const settled = settleAsideLocks({ runDir, path, token, team, isAlive, cmdlineOf, restoreLink });
      if (settled) return { held: false, ...settled };
      return { held: true, token, record: mine, release: () => releaseEngineLock({ runDir, team, token }) };
    }
    const record = readRecord(path);
    // What an unreadable file looked like when it was judged, so that only that same file is replaced.
    let unreadable = null;
    // A record that cannot be read is not stale by itself: it may be someone's, just now.
    // Only one that has stayed unreadable for a while is replaced. A path that is not there at
    // all has nothing to replace: it was just released or replaced by another contender, so
    // publish again instead of taking it over.
    if (record === null) {
      try { unreadable = statSync(path); } catch { continue; }
      if (now() - unreadable.mtimeMs < UNREADABLE_GRACE_MS) return { held: false, holder: null, busy: true };
    }
    if (record && record.pid !== pid && liveHolder(record, team, { isAlive, cmdlineOf })) return { held: false, holder: record };
    // Stale (or unreadable): replace it, one contender at a time.
    const mutex = `${path}.takeover`;
    try { mkdirSync(mutex); } catch (error) {
      if (error?.code !== "EEXIST") throw error;
      let age = 0;
      try { age = now() - statSync(mutex).mtimeMs; } catch { /* gone */ }
      if (age > TAKEOVER_STALE_MS) {
        // The holder may only be slow, so its claim is withdrawn first: it checks the claim is
        // still its own right before it replaces anything (below), and finds it gone.
        try { unlinkSync(`${mutex}/owner`); } catch { /* none, or gone */ }
        try { rmdirSync(mutex); } catch { /* another contender did */ }
      }
      continue;
    }
    // The directory is claimed with this contender's token, so a stalled holder can tell
    // afterwards whether the claim was taken from it.
    try { writeFileSync(`${mutex}/owner`, token, { mode: 0o600 }); }
    catch { try { rmdirSync(mutex); } catch { /* gone */ } continue; }
    const stillMine = () => { try { return readFileSync(`${mutex}/owner`, "utf8") === token; } catch { return false; } };
    try {
      const again = readRecord(path);
      let same = false;
      if (record) same = Boolean(again) && again.token === record.token;
      else if (again === null) {
        // Still unreadable: the same file only (a missing path, or a different file at it, is
        // someone else's fresh lock that must stay).
        try { const now_ = statSync(path); same = now_.ino === unreadable.ino && now_.mtimeMs === unreadable.mtimeMs && now_.size === unreadable.size; } catch { same = false; }
      }
      if (beforeUnlink) beforeUnlink();
      // A holder that stalled past the limit may have been taken over: what it judged is then
      // old news, and the lock at the path may be a newer contender's. Replace only while the
      // claim is still its own.
      if (same && stillMine()) {
        if (afterCheck) afterCheck();
        // Take the lock out of the way in one step and look at what was taken, so that a lock
        // that is not the one judged stale is never deleted unseen.
        const aside = `${path}.reap.${pid}.${token}`;
        let moved = false;
        try { renameSync(path, aside); moved = true; } catch { /* gone */ }
        if (moved) {
          if (afterMove) afterMove();
          const taken = readRecord(aside);
          let judged = false;
          if (record) judged = Boolean(taken) && taken.token === record.token;
          else if (taken === null) { try { judged = statSync(aside).ino === unreadable.ino; } catch { judged = false; } }
          // Not the one judged: put it back. link(2) never overwrites, so a lock published at
          // the path in the meantime stays.
          // Only a path taken again (EEXIST) is a reason to let go of what was moved. Any other
          // failure (a scanner holding the file on Windows, a full disk) is tried again a few
          // times within a second; if it still fails the file stays aside, because it may be a
          // live engine's record, and this start ends as busy instead of publishing over it.
          let exists = false;
          if (!judged) {
            let restored = false;
            let lastError = null;
            for (let tries = 0; tries < 5 && !restored; tries += 1) {
              try { restoreLink(aside, path); restored = true; }
              catch (error) {
                if (error?.code === "EEXIST" || error?.code === "ENOENT") { restored = true; exists = error.code === "EEXIST"; break; }
                lastError = error;
                sleepMs(150);
              }
            }
            if (!restored) return { held: false, holder: null, busy: true, kept: aside, reason: lastError?.code ?? "unknown" };
          }
          // The path was taken again while a live lock was aside: leave that file for the one who
          // published to find when it looks after its own publish.
          if (!(exists && taken && liveHolder(taken, team, { isAlive, cmdlineOf }))) { try { unlinkSync(aside); } catch { /* gone */ } }
        }
      }
    } finally {
      if (stillMine()) { try { unlinkSync(`${mutex}/owner`); } catch { /* gone */ } try { rmdirSync(mutex); } catch { /* gone */ } }
    }
  }
  return { held: false, holder: readRecord(path), busy: true };
}

export function releaseEngineLock({ runDir, team, token }) {
  const path = engineLockPath(runDir, team);
  if (readRecord(path)?.token === token) { try { unlinkSync(path); } catch { /* gone */ } }
}

export function readEngineLock(runDir, team) { return readRecord(engineLockPath(runDir, team)); }
