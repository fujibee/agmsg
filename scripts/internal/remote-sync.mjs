#!/usr/bin/env node
import { createHash, randomBytes } from "node:crypto";
import { constants } from "node:fs";
import { spawn, spawnSync } from "node:child_process";
import { appendFile, chmod, link, lstat, mkdir, mkdtemp, open, readFile, readdir, rename, rm, stat, writeFile } from "node:fs/promises";
import { basename, dirname, join, resolve, sep } from "node:path";
import { acquireEngineLock, EXIT_SYNC_HELD } from "./engine-lock.mjs";
import { supervisorServesTeam } from "../daemon/sync-supervisor.mjs";
import { unsentCount } from "./fetch-status.mjs";
import { downNoticeClear, downNoticeKey } from "../daemon/down-notice.mjs";
import process from "node:process";
import http from "node:http";
import https from "node:https";
import net from "node:net";
import tls from "node:tls";
import { Duplex } from "node:stream";
import { closeSync, linkSync, mkdirSync, mkdtempSync, openSync, readFileSync, realpathSync, renameSync, rmdirSync,
  rmSync, unlinkSync, writeFileSync } from "node:fs";
import { hostname, tmpdir } from "node:os";
import { fileURLToPath } from "node:url";
import { ageMode, jsDecrypt, jsEncrypt } from "./age-lib.mjs";
import { ageExecutableVersion, CipherStateError, decryptConcurrency, openEnvelope,
  openRosterSnapshot, readNativeAgeIdentity, sealRosterSnapshot } from "./sync-cipher.mjs";
import { apiOriginOf, epochV2SignedText, nonceFromRefusal, retryAfterOf, signEpoch, signEpochText, tokenFor } from "./device-token.mjs";
import { parseStrictJson, parseStrictJsonl } from "./strict-jsonl.mjs";
import { MEMBER_JOINED_KIND, STORAGE_ROSTER_KINDS } from "./wire-kinds.mjs";
export { parseStrictJson, parseStrictJsonl } from "./strict-jsonl.mjs";

const UUID_V7 = /^[0-9a-f]{8}-[0-9a-f]{4}-7[0-9a-f]{3}-[89ab][0-9a-f]{3}-[0-9a-f]{12}$/;
const UUID_V4 = /^[0-9a-f]{8}-[0-9a-f]{4}-4[0-9a-f]{3}-[89ab][0-9a-f]{3}-[0-9a-f]{12}$/;
const SEQUENCE = /^(0|[1-9][0-9]*)$/;
const TIMESTAMP = /^\d{4}-\d{2}-\d{2}T\d{2}:\d{2}:\d{2}\.\d{6}Z$/;
const PROTOCOL = "1";
const MAX_SEQUENCE = 9_223_372_036_854_775_807n;
const MAX_CONNECTION_CONFIG_BYTES = 2 * 1024 * 1024;
// Held here as well as on the server, and deliberately not read from the
// answer: a bound a server can raise by saying so is not a bound. If the two
// ever disagree, the client refuses rather than accepts the larger list.
const MAX_TEAMS_PER_NAME = 16;
const MAX_CLIENT_VERSION_LENGTH = 64;

// Read once, on first use, and cached for the life of the process -- SKILL_DIR
// (the install this process was launched from) does not change underneath a
// running engine. "unknown" whenever the value cannot be produced (no
// SKILL_DIR, no VERSION file, or a read failure): never empty and never
// omitted, so a server can tell "announced, but unreadable" apart from "an
// older client that never announces a version at all" (see the client version
// header section of server/spec/v1.md). Only printable ASCII belongs in a
// header value, so anything else -- a stray control byte or
// non-ASCII character from a corrupted or hand-edited VERSION file -- is
// dropped rather than sent raw, and the result is capped well past any real
// git-describe string but bounded regardless of what actually landed in the
// file.
let cachedClientVersion;
function clientVersion() {
  if (cachedClientVersion !== undefined) return cachedClientVersion;
  const skillDir = process.env.SKILL_DIR;
  let firstLine = "";
  if (skillDir) {
    try {
      firstLine = readFileSync(join(skillDir, "VERSION"), "utf8").split(/\r?\n/u)[0] ?? "";
    } catch {
      firstLine = "";
    }
  }
  const sanitized = [...firstLine].filter((ch) => ch >= " " && ch <= "~").join("")
    .slice(0, MAX_CLIENT_VERSION_LENGTH).trim();
  cachedClientVersion = sanitized || "unknown";
  return cachedClientVersion;
}

function usage() {
  return `usage:
  remote-sync.sh configure --team NAME --server URL --team-id UUID --minimum-security e2ee-required \\
    --cipher age-v1 --age-snapshot FILE [--age-snapshot FILE ...] \\
    --age-checkpoint REVISION:SHA256 \\
    --age-confirmation operator-live \\
    [--age-identity KEY_ID=FILE ...]
  remote-sync.sh export-age-snapshot --team NAME [--out FILE]
  remote-sync.sh verify-age-snapshot --team NAME --age-snapshot FILE
  remote-sync.sh export-age-handoff --team NAME --out FILE
  remote-sync.sh verify-age-handoff --team NAME --bundle FILE --out-dir DIRECTORY
  remote-sync.sh install-age-handoff-identities --team NAME --bundle FILE
  remote-sync.sh escrow-epoch-body --team NAME --epoch N --team-id UUID
  remote-sync.sh escrow-open-bundle --response FILE --identity FILE --out FILE
  remote-sync.sh check-epoch-keys --team NAME
  remote-sync.sh export-age-chain --team NAME --out-dir DIRECTORY
  remote-sync.sh once --team NAME [--limit N]
  remote-sync.sh history --team NAME [--limit N]
  remote-sync.sh run --team NAME [--limit N] [--interval SECONDS]
  remote-sync.sh reprocess --team NAME [--limit N] [--scope malformed]
  remote-sync.sh resync --team NAME --accept-floor SEQUENCE
  remote-sync.sh unblock-read --team NAME --member-id UUID
  remote-sync.sh set-endpoint --team NAME
  remote-sync.sh write-roster-snapshot --team NAME
  remote-sync.sh unlock-catch-up --team NAME

Run remote.sh connect first. The engine reads that team's connection binding
directly; the remote-sync data plane carries no per-request credential — see
docs/design/remote-sync.md.`;
}

function options(args) {
  const result = { _: [] };
  for (let index = 0; index < args.length; index += 1) {
    const value = args[index];
    if (!value.startsWith("--")) { result._.push(value); continue; }
    const next = args[index + 1];
    if (next === undefined || next.startsWith("--")) throw new Error(`missing value for ${value}`);
    const key = value.slice(2);
    if (key === "age-identity" || key === "age-snapshot") {
      if (!Array.isArray(result[key])) result[key] = [];
      result[key].push(next);
    } else {
      result[key] = next;
    }
    index += 1;
  }
  return result;
}

function requireName(value, label) {
  if (typeof value !== "string" || [...value].length < 1 || [...value].length > 128 ||
      value.startsWith("-") || value === "." || value === ".." ||
      /[./\\"\[\]\u0000-\u001f\u007f]/u.test(value) || value !== value.normalize("NFC")) {
    throw new Error(`${label} is invalid`);
  }
  return value;
}

function sequence(value, label) {
  if (typeof value !== "string" || !SEQUENCE.test(value) || BigInt(value) > MAX_SEQUENCE) {
    throw new Error(`${label} is not a canonical sequence`);
  }
  return value;
}

function configPath(team) {
  const root = process.env.AGMSG_SYNC_STORAGE_DIR;
  if (!root) throw new Error("AGMSG_SYNC_STORAGE_DIR is not set");
  return join(root, "remote-sync", `${encodeURIComponent(team)}.json`);
}

function teamConfigPath(team) {
  const connectionRoot = process.env.AGMSG_SYNC_CONNECTION_DIR ?? process.env.SKILL_DIR;
  if (!connectionRoot) throw new Error("sync connection root is unavailable");
  return join(connectionRoot, "teams", team, "config.json");
}

function teamAliasesPath() {
  const connectionRoot = process.env.AGMSG_SYNC_CONNECTION_DIR ?? process.env.SKILL_DIR;
  if (!connectionRoot) throw new Error("sync connection root is unavailable");
  return join(connectionRoot, "teams", ".aliases");
}

function teamDirPath(team) {
  const connectionRoot = process.env.AGMSG_SYNC_CONNECTION_DIR ?? process.env.SKILL_DIR;
  if (!connectionRoot) throw new Error("sync connection root is unavailable");
  return join(connectionRoot, "teams", team);
}

// The only local team this ever follows (mirrors scripts/lib/team-alias.sh's
// own constant). Any other local name was chosen on purpose -- a rename done
// locally, or a pull that landed under a different name because a local
// team of the server's name already existed -- and never changes here, not
// even its shown name.
const TEAM_ALIAS_SOURCE_TEAM = "my-team";
const TEAM_ALIAS_UNFOLLOWABLE_KEY = "my-team-unfollowable";

// A positive rule, not a deny-list against requireName's own (requireName
// rejects every dot at all, which is a real name this feature must still be
// able to follow): letters and digits of any language, dot, dash, and
// underscore, 1-128 code points, NFC-normalized. Anything else -- whitespace,
// a comma, a shell-special character, a control character, a slash -- is
// simply not in the set, so none of it needs its own rejection rule. Mirrors
// scripts/lib/team-alias.sh's own rule 2, enforced here since this is the
// only writer.
function isFollowableAliasName(name) {
  if (typeof name !== "string" || name.startsWith("-") || name === "." || name === "..") return false;
  const length = [...name].length;
  return length >= 1 && length <= 128 &&
    /^[\p{L}\p{N}._-]+$/u.test(name) && name === name.normalize("NFC");
}

function teamAliasLines(text) {
  return text.split("\n").filter((line) => line.length > 0);
}

// The fields that decide whether an alias write is still talking about the
// SAME local team and the SAME server binding it was asked about -- read
// fresh, right before the write, never reused from the snapshot `config`
// was built from. A pull that takes a while can straddle a rename: "my-team"
// renamed away and a fresh "my-team" created while the old one's answer was
// still in flight would otherwise bind that answer's name to whatever the
// folder holds by the time the write happens, not to the team the answer was
// actually about.
async function currentTeamBinding(team, dependencies) {
  const readFileCall = dependencies.readFileCall ?? readFile;
  try {
    const raw = JSON.parse(await readFileCall(teamConfigPath(team), "utf8"));
    return {
      team_id: typeof raw?.team_id === "string" ? raw.team_id : null,
      remote_team_id: raw?.remote_binding?.remote_team_id ?? null,
      server_instance_id: raw?.remote_binding?.server_instance_id ?? null,
    };
  } catch {
    return null;
  }
}

// team_name rides on every ordinary pull and push response already (both wrap
// the server's common() envelope) -- so following the server's name costs
// nothing extra to READ. A WRITE only happens when something actually
// changed from what's on file, which is the ordinary case's fast path: one
// read, one or two string compares, no write. An absent or invalid
// team_name (the field missing, or failing the same shape check
// requireName() already enforces for every other name in this protocol)
// changes nothing -- this never throws, since a malformed courtesy field
// must never break a sync cycle. Format matches scripts/lib/team-alias.sh:
//   "<local team>\t<team id>\t<shown name>"
//   "my-team-unfollowable\t\t<name that failed the shape check, display only>"
// This is the ONLY writer of teams/.aliases, on purpose -- scripts/lib/team-alias.sh
// only ever reads it. One writer means a reader can never see a half-written
// line: every update below goes to a fresh temp file, then one rename (atomic
// on both POSIX and Windows when source and destination are the same volume,
// which a sibling temp file in the same directory always is).
async function writeTeamAliasesFile(file, lines, dependencies = {}) {
  const writeFileCall = dependencies.writeFileCall ?? writeFile;
  const renameCall = dependencies.renameCall ?? rename;
  const tmp = `${file}.tmp.${process.pid}.${Date.now()}`;
  const text = lines.length > 0 ? `${lines.join("\n")}\n` : "";
  await writeFileCall(tmp, text, "utf8");
  await renameCall(tmp, file);
}

export async function followRemoteTeamName(config, remoteTeamName, dependencies = {}) {
  const readFileCall = dependencies.readFileCall ?? readFile;
  const statCall = dependencies.statCall ?? stat;
  const currentBindingCall = dependencies.currentBindingCall ?? ((team) => currentTeamBinding(team, dependencies));
  // Rule 1: only the default fresh team follows at all.
  if (config.local_team !== TEAM_ALIAS_SOURCE_TEAM) return;
  // "Missing" only -- shape (rule 2, including the protocol's own general
  // bounds) is judged below, by isFollowableAliasName, not by requireName:
  // requireName also exists to keep a name out of a filesystem path, which
  // is a stricter job than "safe to print and safe to split on" and wrongly
  // excludes a dot this feature is meant to follow.
  if (typeof remoteTeamName !== "string") return;

  let file;
  try {
    file = teamAliasesPath();
  } catch {
    return;
  }
  let lines = [];
  try {
    lines = teamAliasLines(await readFileCall(file, "utf8"));
  } catch {
    // Missing file (no alias ever recorded) is the ordinary case, not a fault.
  }
  const aliasPrefix = `${TEAM_ALIAS_SOURCE_TEAM}\t`;
  const unfollowablePrefix = `${TEAM_ALIAS_UNFOLLOWABLE_KEY}\t`;
  const currentAliasLine = lines.find((line) => line.startsWith(aliasPrefix));
  const currentUnfollowableLine = lines.find((line) => line.startsWith(unfollowablePrefix));
  const others = lines.filter((line) => !line.startsWith(aliasPrefix) && !line.startsWith(unfollowablePrefix));

  // The server reverted to the local name: both rows are now stale.
  if (remoteTeamName === config.local_team) {
    if (currentAliasLine !== undefined || currentUnfollowableLine !== undefined) {
      await writeTeamAliasesFile(file, others, dependencies);
    }
    return;
  }

  // Rule 2: a name that doesn't follow never becomes a usable alias. It is
  // recorded for display only (remote status reads this row), and a good
  // alias gone bad does NOT keep the old one active -- this server has
  // stopped offering that name, so routing mail by it is exactly as stale
  // as the rename-and-recreate race rule 3 exists to catch. The row's
  // middle column is never left empty: an empty field next to another tab
  // collapses under bash's `read` (tab is whitespace there, so two of them
  // in a row act as one delimiter), which silently shifts every field after
  // it. A "-" placeholder when no id is known keeps the column non-empty
  // either way.
  if (!isFollowableAliasName(remoteTeamName)) {
    const idColumn = config.team_id || "-";
    const wanted = `${TEAM_ALIAS_UNFOLLOWABLE_KEY}\t${idColumn}\t${remoteTeamName}`;
    if (currentUnfollowableLine !== wanted || currentAliasLine !== undefined) {
      await writeTeamAliasesFile(file, [...others, wanted], dependencies);
    }
    return;
  }

  // From here the name is followable in shape; a stale "unfollowable" note
  // from an earlier round no longer applies, whatever happens below.
  const dropUnfollowable = currentUnfollowableLine !== undefined;

  // Rule 4: a real folder always wins, including one that appears AFTER an
  // alias was written -- self-heal by dropping the alias row (the
  // unfollowable note, if any, is equally stale and drops with it).
  let realFolderExists = false;
  try {
    await statCall(teamDirPath(remoteTeamName));
    realFolderExists = true;
  } catch {
    realFolderExists = false;
  }
  if (realFolderExists) {
    if (currentAliasLine !== undefined || dropUnfollowable) {
      await writeTeamAliasesFile(file, others, dependencies);
    }
    return;
  }

  // Rule 3: bind the alias to the team's own immutable id -- the one this
  // whole `config` was snapshotted with, at the START of this cycle, never
  // one re-read at write time -- and validate that snapshot is STILL
  // current right before writing. A pull spans network time; a rename-away
  // and a fresh my-team created in between would otherwise let this round's
  // (old) answer get bound to whatever now lives in the folder. If the id,
  // the remote team id, or the server instance id have moved since the
  // snapshot was taken, this round's answer is stale for whatever is here
  // now -- skip it rather than publish a wrong binding.
  if (typeof config.team_id !== "string" || config.team_id.length === 0) return;
  const fresh = await currentBindingCall(config.local_team);
  if (!fresh || fresh.team_id !== config.team_id ||
      fresh.remote_team_id !== config.remote_team_id ||
      fresh.server_instance_id !== config.server_instance_id) {
    return;
  }
  const wantedAliasLine = `${TEAM_ALIAS_SOURCE_TEAM}\t${config.team_id}\t${remoteTeamName}`;
  if (currentAliasLine === wantedAliasLine && !dropUnfollowable) return;
  await writeTeamAliasesFile(file, [...others, wantedAliasLine], dependencies);
}

function replacementIdentityPath(team, keyId) {
  const connectionRoot = process.env.AGMSG_SYNC_CONNECTION_DIR ?? process.env.SKILL_DIR;
  if (!connectionRoot) throw new Error("sync connection root is unavailable");
  return join(connectionRoot, "run", "remote-credentials", team, "keys", `${keyId}.key`);
}

function rosterJournalPath(team) {
  return join(dirname(teamConfigPath(team)), "roster.jsonl");
}

// A fingerprint of every path in `paths` as (mtime, size), or null the
// instant ANY of them cannot even be stat'd -- a permission error, a store
// mid-recreate, something unanticipated. null is treated by the caller
// exactly like "changed": run the driver rather than guess (#1836 -- when
// unsure, favor running it). A missing file (ENOENT -- ordinary before the
// store or the roster journal is first created) is not that: it is a
// definite, stable fact, so it is fingerprinted as "absent" rather than
// disarming the whole check.
//
// Takes the paths rather than resolving them: an earlier version of this
// resolved the real message-store path itself, with its own `bash -c
// agmsg_db_path` call and its own cache, and every round of review on it
// found another way that guess (or its cache invalidation) could miss a
// real partition/driver change (#1836 review, three rounds). The storage
// and roster drivers already resolve their own paths correctly on every
// `prepare` call they make regardless -- see `db_path` on the storage
// driver's `sync_state` record and `config_path`/`journal_path` on the
// roster driver's -- so `cycle()` below reads the paths back from THAT,
// never re-derives them, and this function is reduced to the one thing it
// cannot get wrong: stat the paths it was handed.
//
// `storeCall`, when given, asks the storage driver for its own fingerprint of
// what a push `prepare` would read (sqlite-sync.sh
// storage_sync_push_fingerprint) and puts it first. The message store is
// watched that way rather than by its files: `prepare` and the read-state
// step write bookkeeping rows on every cycle, so the store's -wal file moved
// on every cycle and the skip never armed on a real store. Anything other
// than exactly one fingerprint record -- an older driver without the
// operation, no binding yet, a failed read -- is null, like a failed stat.
export async function localStoreFingerprint(paths, statCall = stat, storeCall = null) {
  const parts = [];
  if (storeCall !== null) {
    let records;
    try { records = await storeCall(); } catch { return null; }
    const found = Array.isArray(records) ?
      records.filter((record) => record?.type === "sync_push_fingerprint") : [];
    if (found.length !== 1) return null;
    const value = found[0].fingerprint;
    if (value === undefined || value === null) return null;
    parts.push(`store:${JSON.stringify(value)}`);
  }
  for (const path of paths) {
    try {
      const info = await statCall(path);
      parts.push(`${path}:${info.mtimeMs}:${info.size}`);
    } catch (error) {
      if (error?.code === "ENOENT") { parts.push(`${path}:absent`); continue; }
      return null;
    }
  }
  return parts.join("|");
}

// Where the engine records that a cycle has actually completed.
//
// `status` could report `connected (engine running, pid N)` forever while every
// cycle failed, because a live process is all it could see. The engine knows the
// difference and had nowhere to put it: the fact existed only in the log, and
// `status` deliberately does not read the log for state -- the one place it does
// is the start handshake, which is bounded and immediate. A rolling log is the
// wrong source for a durable claim (#756).
//
// It sits beside the pidfile, in the same run directory and derived the same
// way, because it has the same lifetime: both describe this engine, and both are
// meaningless once it is gone.
function cycleStampPath(team) {
  const connectionRoot = process.env.AGMSG_SYNC_CONNECTION_DIR ?? process.env.SKILL_DIR;
  if (!connectionRoot) throw new Error("sync connection root is unavailable");
  return join(connectionRoot, "run", `remote-sync.${team}.cycles.json`);
}

// Progress shares the cycle stamp; it never claims a completed cycle. Only the
// read-before-seal branch calls this, in the existing Node process.
export async function recordReadBeforeSend(config, progress) {
  try {
    const path = cycleStampPath(config.local_team);
    let stamp = {};
    try { stamp = JSON.parse(await readFile(path, "utf8")); } catch { /* first read */ }
    const next = { ...stamp };
    if (progress === null) delete next.read_before_send;
    else next.read_before_send = { ...progress, pid: process.pid,
      server_instance_id: config.server_instance_id, remote_team_id: config.remote_team_id,
      at: new Date().toISOString() };
    const temporary = `${path}.${process.pid}.tmp`;
    await writeFile(temporary, `${JSON.stringify(next)}\n`, { mode: 0o600 });
    await rename(temporary, path);
  } catch { /* progress is best-effort, never a reason to stop reading */ }
}

// Written after a cycle returns, which is the only place a cycle is known to
// have completed. Best-effort on purpose: an unwritable run directory must not
// take down syncing, which is the thing that is working. The cost of failing to
// write is that `status` under-reports -- it says "no cycle recorded" when one
// happened -- and that direction is the safe one. Claiming a success that did
// not happen is the failure this exists to prevent.
export async function recordCycleSuccess(team, at, writeFileCall = writeFile, durationMs = null, engineId = null) {
  try {
    const path = cycleStampPath(team);
    let first = at;
    try {
      const existing = JSON.parse(await readFile(path, "utf8"));
      if (typeof existing?.first_success_at === "string") first = existing.first_success_at;
    } catch { /* no stamp yet, or unreadable: this cycle is the first we can name */ }
    await writeFileCall(path, `${JSON.stringify({
      type: "sync_cycle_stamp", first_success_at: first, last_success_at: at,
      ...(Number.isFinite(durationMs) ? { last_duration_ms: Math.round(durationMs) } : {}),
      ...(typeof engineId === "string" && engineId !== "" ? { engine_id: engineId } : {}),
    })}\n`);
  } catch { /* best-effort: never fail a working cycle over its own bookkeeping */ }
}

// A refusal the caller can act on, recorded where something can read it (#773).
//
// A remote may answer a write with a status meaning "the caller must do
// something" rather than "try again later". The engine used to treat that as a
// transport failure: not retryable, so it left the loop, and the process
// exited. `status` then said "engine stopped -- run: remote.sh sync start",
// which invites the one action that cannot work; starting it again produces
// the same refusal and the same exit, for as long as the server's answer
// stands.
//
// THE REASON WAS NEVER MISSING. `event()` writes `fatal` to stdout and
// `sync start` captures it into `run/remote-sync.<team>.log`, with a
// timestamp, at a known path. What was missing is a place to READ it from:
// `status` opens a pidfile and the cycle stamp, and nothing an agent consults
// mentions the log. So this is one more fact beside the cycle stamp, not a new
// mechanism -- the same move #760 made.
//
// WHAT IS STORED, AND WHAT IS DELIBERATELY NOT.
//
// Stored: the status, the code, the time, and the host from the endpoint the
// config already holds. Verbatim, as the server said them.
//
// Not stored: any sentence about what the refusal MEANS or what to do about
// it. This engine talks to *a* remote -- self-hosted, someone else's, or a
// service -- and it cannot know why a particular one refused. A sentence it
// invents is wrong for some server. Interpretation belongs to whoever operates
// that server, and the host is there so a reader knows who that is.
function refusalPath(team) {
  const connectionRoot = process.env.AGMSG_SYNC_CONNECTION_DIR ?? process.env.SKILL_DIR;
  if (!connectionRoot) throw new Error("sync connection root is unavailable");
  return join(connectionRoot, "run", `remote-sync.${team}.refusal.json`);
}

/**
 * A refusal is a 4xx the retry policy does not cover.
 *
 * BY CLASS, NOT BY NUMBER. There is one such status in use today, and it is
 * deliberately not named anywhere in this file — not in the code and not in
 * this comment, which a check enforces. A server may refuse for reasons this
 * protocol never enumerates, and every one of them is "the server decided, and
 * said so" rather than "ask again later"; naming one would invite the next
 * reader to special-case it, and the one after that to add a sentence about
 * what it means.
 *
 * Everything in the 4xx range that the retry policy does not cover lands here,
 * for that same reason. 5xx stays a transport failure and the retryable
 * statuses stay retryable, because `isRetryable` is asked first.
 *
 * 5xx stays a transport failure, and the retryable 4xx (408, 429) stay
 * retryable, because `isRetryable` is asked first.
 */
/** The host of an endpoint, or null when it cannot be read as a URL. */
function hostOf(endpoint) {
  try {
    return new URL(endpoint).host;
  } catch {
    return null;
  }
}

// Rows the engine has found it cannot send, and has left out of the push so the
// rows behind them still go.
//
// ONE ROW MUST NOT STOP THE REST. A local row the wire cannot carry (a name or
// timestamp the seal refuses, a body past the blob limit) used to fail the whole
// prepare every cycle, forever, because the same row came back first each time.
// The driver now reports it as `sync_skipped` and prepares everything else; this
// is what the engine does with the report.
//
// NOTHING IS DROPPED. A skipped row has no reservation, so the push cursor stays
// under it while rows behind it are acknowledged, and any later prepare that can
// seal it sends it. Meanwhile the engine hands the driver the positions it has
// already found unsendable (`skip_positions`) so they do not take page slots, and
// asks again for all of them every SKIP_RETRY_CYCLES prepares, and on every
// restart (the memory is not persisted). A row whose cause has gone is sent then.
//
// IT IS SAID, ONCE. A skipped row is named in `run/remote-sync.<team>.skipped.json`
// (what `status` and `doctor` read) and in one `sync.skipped` event when first
// seen, one `sync.skip-cleared` when it stops being skipped; not once per cycle.
// Position, id, direction and the driver's own fixed-text reason; never a body.
const SKIP_RETRY_CYCLES = 20;
// How many remembered rows one retry looks at again. A row can be a megabyte, so
// the retry's cost is bounded; the retries ROTATE (each continues after the last
// position the previous one examined) so every remembered row is eventually
// looked at. The exclusion list has no bound: every known row stays out of
// ordinary pages, or a pile of bad rows would fill the page again.
const SKIP_RECHECK_MAX = 100;

export function newSkipState() {
  // `dirty`: the record file is out of date. `noticeDirty`: the SET of rows
  // changed (one added, one cleared), which is all the notice's text depends on, so
  // a count that only went up does not start a process.
  return { rows: new Map(), cycles: 0, dirty: true, noticeDirty: true, recheckAfter: null };
}

function skippedPath(team) {
  const connectionRoot = process.env.AGMSG_SYNC_CONNECTION_DIR ?? process.env.SKILL_DIR;
  if (!connectionRoot) throw new Error("sync connection root is unavailable");
  return join(connectionRoot, "run", `remote-sync.${team}.skipped.json`);
}

// What to leave out of this prepare, and whether this is the retry of everything.
//
// A retry names the next window of remembered positions (`recheck`) for the
// driver to look at again whatever its page limit, continuing after the last one
// the previous retry examined and wrapping at the end. Every known position stays
// in `positions` (out of the ordinary page) either way.
const byPosition = (left, right) =>
  left.length - right.length || (left < right ? -1 : left > right ? 1 : 0);

export function skipPlan(skips) {
  const retrying = skips.rows.size > 0 && skips.cycles >= SKIP_RETRY_CYCLES;
  const keys = [...skips.rows.keys()].sort(byPosition);
  let recheck = [];
  if (retrying) {
    const after = skips.recheckAfter;
    const start = after === null ? 0 : keys.findIndex((key) => byPosition(key, after) > 0);
    const from = start === -1 ? 0 : start;
    recheck = [...keys.slice(from), ...keys.slice(0, from)].slice(0, SKIP_RECHECK_MAX);
  }
  return { retrying, positions: keys, recheck };
}

// Fold one prepare's `sync_skipped` records into the memory. Returns what changed.
//
// A remembered row is cleared only on positive evidence: the driver says it
// RESOLVED that position (`resolved`: it looked at the row again and it is no
// longer skipped, because it sealed, was already reserved or acknowledged, or is
// gone). A row nobody looked at (sends not allowed, more rows than one retry
// covers) is kept, and the driver is not claimed to have read it.
export function noteSkips(skips, plan, reported, resolved = [], now = new Date()) {
  const added = [];
  const cleared = [];
  const seen = new Set();
  for (const record of reported) {
    const key = String(record.local_position);
    seen.add(key);
    const known = skips.rows.get(key);
    if (known) {
      known.count += 1;
      if (known.reason !== record.reason) known.reason = record.reason;
      skips.dirty = true;
    } else {
      skips.rows.set(key, { direction: "push", local_position: key, id: record.id,
        reason: record.reason, first_seen: now.toISOString(), count: 1 });
      added.push(skips.rows.get(key));
    }
  }
  if (plan.retrying) {
    for (const position of resolved) {
      const key = String(position);
      const row = skips.rows.get(key);
      if (row && !seen.has(key)) { skips.rows.delete(key); cleared.push(row); }
    }
    skips.cycles = 0;
    if (plan.recheck.length > 0) skips.recheckAfter = plan.recheck.at(-1);
  } else {
    skips.cycles += 1;
  }
  if (added.length > 0 || cleared.length > 0) { skips.dirty = true; skips.noticeDirty = true; }
  return { added, cleared };
}

// The same fact, for the places that already list what is degraded (`doctor`):
// one down-notice record per team, set when rows are skipped and cleared when none
// are. One short bash per CHANGE (a row first skipped, or the last one cleared),
// never per cycle.
const SKIP_NOTICE_SCRIPT = [
  'lib="$1/lib/down-notice.sh"; [ -f "$lib" ] || exit 0; . "$lib" || exit 0',
  'root="$2"; team="$3"; key="$(down_notice_key sync "$team skipped")" || exit 0',
  'if [ -z "$4" ]; then AGMSG_DOWN_NOTICE_ROOT="$root" down_notice_clear "$key"',
  'else AGMSG_DOWN_NOTICE_ROOT="$root" down_notice_set "$key" degraded "$4" "bash $(printf %q "$1/remote.sh") status $(printf %q "$team")"; fi',
].join("\n");

function skipNoticeReason(team, skips) {
  const rows = [...skips.rows.values()];
  const named = rows.slice(0, 3).map((row) => `${row.id} (${row.reason})`).join(", ");
  const more = rows.length > 3 ? ` and ${rows.length - 3} more` : "";
  return `${rows.length} message${rows.length === 1 ? "" : "s"} in team ${team} could not be sent and ` +
    `${rows.length === 1 ? "was" : "were"} skipped: ${named}${more}. The rest of each batch went through; ` +
    "the engine offers them again and sends them once they can be sent.";
}

function setSkipNotice(team, skips, scriptsRoot) {
  const root = process.env.AGMSG_SYNC_CONNECTION_DIR ?? process.env.SKILL_DIR;
  if (!root) return Promise.resolve();
  const reason = skips.rows.size === 0 ? "" : skipNoticeReason(team, skips);
  return new Promise((done) => {
    try {
      const writer = spawn("bash", ["-c", SKIP_NOTICE_SCRIPT, "skip-notice", scriptsRoot, root, team, reason],
        { stdio: "ignore" });
      const timer = setTimeout(() => { try { writer.kill("SIGKILL"); } catch { /* gone */ } done(); }, 5000);
      writer.on("error", () => { clearTimeout(timer); done(); });
      writer.on("close", () => { clearTimeout(timer); done(); });
    } catch { done(); }
  });
}

// Best-effort, like the cycle stamp: bookkeeping must never take syncing down.
export async function recordSkips(team, skips, writeFileCall = writeFile, rmCall = rm,
  noticeCall = setSkipNotice) {
  try {
    if (skips.rows.size === 0) {
      await rmCall(skippedPath(team), { force: true });
    } else {
      await writeFileCall(skippedPath(team), `${JSON.stringify({
        type: "sync_skipped_rows", updated_at: new Date().toISOString(),
        rows: [...skips.rows.values()] })}\n`);
    }
    if (skips.noticeDirty) {
      await noticeCall(team, skips, resolve(dirname(fileURLToPath(import.meta.url)), ".."));
      skips.noticeDirty = false;
    }
    skips.dirty = false;
  } catch { /* best-effort: the next change tries again */ }
}

// READ MARKS PAUSED, SAID WHERE `status` LOOKS (#2467). A member the server
// refused for too many exact reads is left out of read updates until the cause
// can have gone; the driver then tries it again by itself. While it is out,
// `run/remote-sync.<team>.read-paused.json` names it, so `remote.sh status` can
// say whose read marks are waiting and that nothing needs to be run. Written
// only when the set changes (and once after a restart), and removed when it is
// empty. Best-effort, like the other records: bookkeeping must never take
// syncing down.
function readPausedPath(team) {
  const connectionRoot = process.env.AGMSG_SYNC_CONNECTION_DIR ?? process.env.SKILL_DIR;
  if (!connectionRoot) throw new Error("sync connection root is unavailable");
  return join(connectionRoot, "run", `remote-sync.${team}.read-paused.json`);
}

const readPausedLogged = new Map();

export async function recordReadPaused(team, paused, memo = readPausedLogged,
  eventCall = async () => {}, writeFileCall = writeFile, rmCall = rm) {
  // The reason and the sequence are part of the key: a member that moves from clipped to deferred,
  // or whose clipped tail moves, is written again.
  const key = JSON.stringify(paused.map((member) =>
    [member.member_id, member.reason ?? null, member.above ?? null]));
  const last = memo.get(team);
  if (last?.key === key) return;
  for (const member of last?.paused ?? []) {
    if (!paused.some((now) => now.member_id === member.member_id)) {
      await eventCall("read-state.resumed", { member_id: member.member_id, agent: member.agent });
    }
  }
  memo.set(team, { key, paused });
  try {
    if (paused.length === 0) {
      await rmCall(readPausedPath(team), { force: true });
    } else {
      await writeFileCall(readPausedPath(team), `${JSON.stringify({
        type: "sync_read_paused", updated_at: new Date().toISOString(),
        reason: "read-state-limit-exceeded", members: paused })}\n`);
    }
  } catch { /* best-effort: a restarted engine writes it again */ }
}

export function isRefusal(error) {
  const status = error?.status;
  if (typeof status !== "number") return false;
  if (isRetryable(error)) return false;
  return status >= 400 && status < 500;
}

/**
 * Write the refusal down. Best-effort, like the cycle stamp and for the same
 * reason: bookkeeping must never be the thing that takes syncing down.
 */
// While the newest key epoch has not reached the server, a record `status` shows. Removed when it lands.
function escrowPendingPath(team) {
  return refusalPath(team).replace(/\.refusal\.json$/u, ".escrow-pending.json");
}
export async function setEscrowPending(team, fact) {
  try {
    if (fact === null) await rm(escrowPendingPath(team), { force: true });
    else await writeFile(escrowPendingPath(team), `${JSON.stringify({ type: "escrow_publish_pending", ...fact })}\n`);
  } catch { /* best-effort */ }
}

async function recordRefusal(team, fact, writeFileCall = writeFile) {
  try {
    await writeFileCall(refusalPath(team), `${JSON.stringify({
      type: "sync_refusal", ...fact,
    })}\n`);
  } catch { /* best-effort */ }
}

async function readKeyWait(team) {
  try {
    const fact = JSON.parse(await readFile(refusalPath(team), "utf8"));
    if (fact.status !== null || ![KEY_IMPORT_REQUIRED, "key-approval-required"].includes(fact.code)) return null;
    try {
      const cycle = JSON.parse(await readFile(cycleStampPath(team), "utf8"));
      if (cycle.last_success_at > fact.at) return null;
    } catch { /* no successful cycle recorded */ }
    return fact;
  } catch { return null; }
}

async function logKeyWait(team, line) {
  try {
    const path = refusalPath(team).replace(/\.refusal\.json$/u, ".log");
    await mkdir(dirname(path), { recursive: true });
    await appendFile(path, `${line}\n`, { mode: 0o600 });
  } catch { process.stderr.write(`${line}\n`); }
}

function keyWaitLine(team, scriptsRoot, route) {
  return route === "approval"
    ? `agmsg: this computer needs the newer key of team '${team}' and has to be approved once more to get it. Messages sent since the key was changed cannot be read here until then; messages you send are kept and go out after that. Run: bash ${shellQuote(join(scriptsRoot, "remote.sh"))} escrow-install ${shellQuote(team)}`
    : route === "own"
      ? `agmsg: another machine rotated the team key, and the server holds no copy of it; queued messages are kept and it will keep asking once a minute. If this team keeps its own key (it was connected with --e2ee), the new one comes by hand. ${keyImportRoute(team, scriptsRoot, true)}`
      : `agmsg: the key of team '${team}' was changed on another computer and the new one could not be fetched yet. Messages you send are kept and go out later; it is tried again automatically.`;
}

async function recordKeyWait(team, route, scriptsRoot, dependencies = {}) {
  const previous = await (dependencies.readKeyWaitCall ?? readKeyWait)(team);
  const alreadySaid = previous?.key_route === route && previous?.notice_said === true;
  let heldEpoch = Number.isSafeInteger(previous?.held_epoch) && previous.held_epoch >= 0
    ? previous.held_epoch : null;
  if (heldEpoch === null) {
    try { heldEpoch = await (dependencies.waitHeldEpochCall ?? heldKeyEpochForNotice)(team, true); }
    catch { /* An unreadable baseline cannot prove a later key advance. */ }
  }
  if (!Number.isSafeInteger(heldEpoch) || heldEpoch < 0) heldEpoch = null;
  await (dependencies.recordRefusalCall ?? recordRefusal)(team, {
    status: null, code: route === "approval" ? "key-approval-required" : KEY_IMPORT_REQUIRED,
    key_route: route, held_epoch: heldEpoch, notice_said: true,
    at: (dependencies.nowCall ?? (() => new Date().toISOString()))(),
    ...(dependencies.endpoint ? { endpoint_host: hostOf(dependencies.endpoint) } : {}),
  });
  if (!alreadySaid) await (dependencies.keyWaitLogCall ?? logKeyWait)(team, keyWaitLine(team, scriptsRoot, route));
}

async function clearKeyWait(team, dependencies = {}) {
  const fact = await readKeyWait(team);
  if (!fact) return;
  // A successful load/reprocess with the old key is not a key acquisition.
  // Older markers without a baseline stay until there is evidence to replace them.
  if (!Number.isSafeInteger(fact.held_epoch) || fact.held_epoch < 0) return;
  let heldEpoch;
  try { heldEpoch = await (dependencies.confirmedHeldEpochCall ?? heldKeyEpochForNotice)(team, false); }
  catch { return; }
  if (!Number.isSafeInteger(heldEpoch) || heldEpoch <= fact.held_epoch) return;
  try {
    await rm(refusalPath(team), { force: true });
    if (fact.notice_said) await logKeyWait(team,
      `agmsg: this computer now holds the newer key of team '${team}'. Messages kept here are sent now.`);
  } catch { /* best-effort */ }
}

/**
 * Forget it, because a cycle has since succeeded.
 *
 * A refusal that outlives its truth is worse than no record: `status` would
 * keep reporting a server decision that has been reversed, and the operator
 * would keep acting on it.
 *
 * BEST-EFFORT, AND NOT WHAT MAKES THAT TRUE. This removal can fail — an
 * unwritable run directory, a permission change, a crash between the two
 * writes — and it is deliberately not retried or escalated, for the same
 * reason `recordCycleSuccess` is not: bookkeeping must never take down a cycle
 * that worked.
 *
 * What makes the guarantee hold is on the READING side: `remote.sh` compares
 * the record to the last successful cycle and reports nothing older. Deleting
 * can fail; comparing cannot. An earlier version of this comment said the two
 * facts were written in the same place and so could never disagree — they are,
 * and they still could, because one of the two writes is allowed to fail
 * (raised in review).
 */
async function clearRefusal(team, rmCall = rm) {
  try {
    await rmCall(refusalPath(team), { force: true });
  } catch { /* best-effort */ }
}

// What a finished round, success or storageFull, leaves behind for a reader
// outside this process (status, send, inbox) -- the ONE place both runLoop's
// continuous cycle and `once`'s single round trip go through, so the two
// never again disagree about which of them owns clearing or writing the
// record. Called only after `cycle`/the round trip has already succeeded
// (did not throw): storageFull did not fail the round -- pulling and the
// read mark ran as usual -- so this always counts as a successful cycle
// either way, and only the refusal record differs.
//
// The record names WHOSE answer it is -- team_id (the local team), and the
// binding it was refused under (remote_team_id, server_instance_id) -- so a
// reader can refuse to show it once the team has moved: a rebind changes
// these even when the host string happens to stay the same (two teams on
// one host, or a server rebuilt under the same address).
async function finishRound(team, config, result, { at, durationMs = null, engineId = null,
  recordCycleCall = recordCycleSuccess, recordRefusalCall = recordRefusal, clearRefusalCall = clearRefusal } = {}) {
  await recordCycleCall(team, at, undefined, durationMs, engineId);
  if (result?.storageFull) {
    // Written AFTER the cycle stamp above, so its `at` is newer than
    // `last_success_at` and a currency check that excludes an outdated
    // refusal still shows this one even though the round counts success.
    await recordRefusalCall(team, { status: 413, code: "over_capacity", at,
      endpoint_host: hostOf(config.server_url),
      // The full endpoint can carry a path, and a path can carry a token
      // (server/spec/v1.md's own /t/<token> shape) -- never store it as
      // text. A digest lets a reader confirm the binding is still the SAME
      // endpoint (not just the same host) without repeating the secret.
      endpoint_sha256: createHash("sha256").update(config.server_url, "utf8").digest("hex"),
      team_id: team,
      remote_team_id: config.remote_team_id ?? null,
      server_instance_id: config.server_instance_id ?? null,
      detail: result.storageFullDetail ?? "" });
  } else {
    // A success outdates any refusal on record. Cleared HERE, beside the
    // stamp, so a reader that never looks at the timestamps still sees the
    // right thing most of the time -- but the guarantee is the reader's
    // comparison, not this line, because this line may fail.
    await clearRefusalCall(team);
  }
}

// The down record the restart helper of an update writes when it could not start this
// team's engine again ("stood down for an update and could not be started again by
// itself"). Nothing else removes it, so one left by an earlier build stays in the
// session-start warning after the engine is running again. A cycle that finished is the
// proof the record is stale: this engine is up and syncing. Only that key (`sync <team>`,
// not the skipped-rows record's `sync <team skipped>`), and only from the loop that has
// just seen a cycle finish, never from a start. A file removal, no process; the key and
// the record's place are the ones the helper (down-notice.sh) and this file's node reader
// agree on (tests/down_notice_node.test.mjs).
function clearStandDownDown(team) {
  const root = process.env.AGMSG_SYNC_CONNECTION_DIR ?? process.env.SKILL_DIR;
  if (!root) return;
  downNoticeClear(root, downNoticeKey("sync", team));
}

// What actually went wrong, when the thing that threw is a wrapper.
//
// `fetch` rejects with a bare `TypeError: fetch failed` whose own `code` is
// undefined; the diagnosis is one level down, in `cause`. Reporting
// `error.code ?? null` therefore logged `{"message":"fetch failed","code":null}`
// once a second, forever, for a TLS trust failure that Node had already named
// (`DEPTH_ZERO_SELF_SIGNED_CERT`, `UNABLE_TO_VERIFY_LEAF_SIGNATURE`, …). The
// operator who hit this had to reproduce the request by hand with curl and with
// a raw Node client to find out which one was refusing the certificate (#744).
//
// The chain is walked rather than read one level deep because an agent-wrapped
// or proxied request nests further. The depth bound is what makes that safe: a
// cause chain is not guaranteed to be a tree, and `a.cause = b; b.cause = a` is
// reachable from user-supplied errors. A visited-set was tried here as well and
// removed — with the bound in place it changes no output, and a mechanism no
// test can distinguish is one the next reader has to reason about for nothing.
function causeOf(error) {
  let current = error;
  let code = current?.code ?? null;
  let cause = null;
  for (let depth = 0; depth < 8 && current?.cause; depth += 1) {
    current = current.cause;
    if (code === null && current?.code !== undefined) code = current.code;
    if (typeof current?.message === "string" && current.message !== "") cause = current.message;
  }
  return { code, ...(cause === null ? {} : { cause }) };
}

// Node's undici reports every transport failure as the bare `fetch failed` and keeps the real reason
// in `cause`. A line a person reads says it: `fetch failed (ECONNRESET, request sent, 3 tries)`: the
// cause's code, or its message when it has no code, with any address cut out, then the stage this
// attempt reached and how many tries it took (requestIdentity/sendOnceRetrying), when known -- so a
// failure on a resident engine says where it got to, not just that it failed. Never a URL, header or body.
function stageAndTries(error) {
  return [
    typeof error?.stage === "string" ? error.stage : "",
    typeof error?.tries === "number" && error.tries > 0 ? `${error.tries} ${error.tries === 1 ? "try" : "tries"}` : "",
  ].filter(Boolean).join(", ");
}

export function failureText(error) {
  // Our own deadline reads as a timeout, not as a network failure: one request has a limit of 15 s.
  if (error?.name === "TimeoutError") {
    const message = "a request timed out after 15 s (the limit for one request)";
    const detail = stageAndTries(error);
    return detail ? `${message} (${detail})` : message;
  }
  const message = String(error?.message ?? error);
  if (!/^fetch failed/u.test(message) || !error?.cause) return message;
  const { code, cause } = causeOf(error);
  // A code is printed only when it has the shape of one. Otherwise the cause's message is used, and
  // it is untrusted text: the same terminal-safe reduction a server's explanation gets
  // (refusalDetail), then every address and anything that reads like a secret is cut out.
  let why = typeof code === "string" && /^[A-Z0-9_]{1,40}$/u.test(code) ? code : "";
  if (!why && typeof cause === "string") {
    why = refusalDetail({ error: { message: cause } })
      .replace(/\b[a-z][a-z0-9+.-]*:\/\/\S+/giu, "<address>")
      .replace(/\bagsy_\S*/gu, "<hidden>")
      .replace(/\b(token|secret|password|authorization|bearer|api[_-]?key)\b\s*[:=]?\s*\S+/giu, "$1 <hidden>")
      .slice(0, 80).trim();
  }
  const detail = [
    why,
    typeof error.stage === "string" ? error.stage : "",
    typeof error.tries === "number" && error.tries > 0 ? `${error.tries} ${error.tries === 1 ? "try" : "tries"}` : "",
  ].filter(Boolean).join(", ");
  return detail && !message.includes(detail) ? `${message} (${detail})` : message;
}

async function journalKeyRotations(config) {
  let records;
  try {
    records = parseStrictJsonl(await readFile(rosterJournalPath(config.local_team), "utf8"));
  } catch (error) {
    if (error?.code === "ENOENT") return [];
    throw error;
  }
  const sequences = new Map(records.filter((record) =>
    record.type === "roster_synced" &&
    record.server_instance_id === config.server_instance_id &&
    record.remote_team_id === config.remote_team_id)
    .map((record) => [record.mutation_id, sequence(record.server_seq, "key rotation server sequence")]));
  return records.filter((record) => record.type === "key_rotated" && sequences.has(record.id))
    .map((record) => ({ ...record, server_seq: sequences.get(record.id) }))
    .sort((left, right) => BigInt(left.server_seq) < BigInt(right.server_seq) ? -1 :
      BigInt(left.server_seq) > BigInt(right.server_seq) ? 1 : 0);
}

// Whether this machine has announced (or been told of) a key rotation that is
// not yet in force here. While one is pending, new messages are not sealed: the
// storage driver seals a row the first time it prepares it and keeps that seal,
// so a row sealed now would carry the old key into positions where the new key
// is required, and every machine (this one included) would quarantine it. They
// are sealed on a later cycle, once the rotation is active.
export async function keyRotationPending(config) {
  if (config.cipher_profile !== "age-v1" || !config.age_v1) return false;
  let text;
  try {
    text = await readFile(rosterJournalPath(config.local_team), "utf8");
  } catch (error) {
    if (error?.code === "ENOENT") return false;
    throw error;
  }
  if (!text.includes('"key_rotated"')) return false;
  const history = ageHistory(config);
  const revision = BigInt(history.at(-1)?.epoch_revision ?? "0");
  return parseStrictJsonl(text).some((record) => {
    if (record.type !== "key_rotated") return false;
    try { return BigInt(record.epoch) > revision; } catch { return false; }
  });
}

// A computer that holds the key chain up to a newer epoch must also have that epoch's
// change record in its journal, or the epoch is not in force here and nothing may be
// sealed (see selectWriteProfile). Normally the record arrives with a pull. A computer
// that STARTED above it (a host, or a snapshot written after the change) never pulls it,
// so the place is taken from the held chain (effective_from_seq - 1) and CHECKED against
// the stream: the one message at that place is fetched, opened and compared with the
// held epoch (number, key id, key fingerprint), then journaled like any pulled record.
//   - the record does not match the held epoch: this computer goes on with the chain it holds,
//     as it always did for a record it never pulled; one engine-log event names the two key ids.
//     (A record that was PULLED and does not fit still stops in activateKeyRotations, as before.)
//   - the place is below the server's retention floor, or the record cannot be opened
//     here: the held chain alone puts the epoch in force, said in the engine log only;
//   - the request fails: the error goes up and the next cycle asks again.
export async function confirmKeyChanges(config, capabilities, dependencies = {}) {
  if (config.cipher_profile !== "age-v1" || !config.age_v1) return;
  const chain = ageSnapshotChain(config.age_v1);
  if (chain.length < 2) return;
  const requestCall = dependencies.requestCall ?? request;
  const evaluateCall = dependencies.evaluateCall ?? evaluatePull;
  const rosterDriverCall = dependencies.rosterDriverCall ?? rosterDriver;
  const eventCall = dependencies.eventCall ?? event;
  const activateCall = dependencies.activateKeyRotationsCall ?? activateKeyRotations;
  const floor = BigInt(capabilities.min_available_seq);
  const current = BigInt(capabilities.current_seq);
  let journaledNow = false;
  for (let index = 1; index < chain.length; index += 1) {
    const epoch = chain[index].history?.at(-1);
    if (!epoch) continue;
    const revision = String(epoch.epoch_revision);
    // Already in force here (journaled, or taken from the chain before): nothing to look up.
    if (ageHistory(config).some((entry) => String(entry.epoch_revision) === revision)) continue;
    const known = (await journalKeyRotations(config)).some((rotation) => String(rotation.epoch) === revision);
    if (known || (await readChainOnly(config)).has(revision)) continue;
    const place = BigInt(epoch.effective_from_seq) - 1n;
    const chainOnly = async (why) => {
      await recordChainOnly(config, revision);
      await activateCall(config);
      journaledNow = true;
      await note(eventCall, "key-change.chain-only", { epoch: revision, server_seq: String(place), why });
    };
    if (place < 1n || place < floor || place > current) { await chainOnly("record-not-on-server"); continue; }
    const page = await requestCall(config, `/v1/messages?after=${place - 1n}&limit=1`);
    const message = page?.messages?.[0];
    if (!message || BigInt(message.server_seq) !== place) { await chainOnly("record-not-on-server"); continue; }
    const evaluated = await evaluateCall(config, capabilities, message);
    if (evaluated.status !== "importable") { await chainOnly(`cannot-open:${evaluated.status}`); continue; }
    const projection = evaluated.projection;
    const fingerprint = epoch.recipients?.length === 1 ?
      createHash("sha256").update(epoch.recipients[0], "utf8").digest("hex") : null;
    if (projection?.kind !== "key_rotated" || String(projection.epoch) !== revision ||
        projection.key_id !== epoch.key_id || projection.fingerprint !== fingerprint) {
      // Not a new stop: a computer that never pulled this record does what it always did and
      // trusts the key chain it holds. One event with the two key ids (ids only), once per start.
      await note(eventCall, "key-change.mismatch", { epoch: revision, server_seq: String(place),
        held_key_id: epoch.key_id, record_key_id: projection?.key_id ?? null });
      await recordChainOnly(config, revision);
      await activateCall(config);
      journaledNow = true;
      continue;
    }
    await rosterDriverCall("apply", config, [{ type: "sync_pull_message", ...message, ...evaluated }]);
    await activateCall(config);
    journaledNow = true;
  }
  return journaledNow;
}

// Epochs of the HELD, authority-confirmed chain whose change record could not be checked
// against the stream (gone below the server's retention floor, or not openable here, or not
// matching: see confirmKeyChanges). Kept in memory only, on the configuration of this engine
// start, and worked out again at every start from the held chain, the journal and this
// server's own answer: nothing durable, so nothing can outlive the binding it was decided for.
// They take part in the ONE ordered walk in activateKeyRotations, between the journaled changes.
async function readChainOnly(config) {
  return new Set((config.age_v1_chain_only ?? []).map(String));
}
async function recordChainOnly(config, revision) {
  config.age_v1_chain_only = [...await readChainOnly(config), String(revision)]
    .filter((value, index, list) => list.indexOf(value) === index);
}

async function registerHeldIdentity(config, epoch, where) {
  const identityPath = replacementIdentityPath(config.local_team, epoch.key_id);
  try {
    await lstat(identityPath);
  } catch (error) {
    if (error?.code === "ENOENT") {
      const missing = new Error(
        `key rotation ${where} selected epoch ${epoch.epoch_revision} with key_id=${epoch.key_id}; ` +
        "import that key out of band before sync can continue");
      missing.code = KEY_IMPORT_REQUIRED;
      throw missing;
    }
    throw error;
  }
  const identity = readNativeAgeIdentity(identityPath);
  if (identity.recipient !== epoch.recipients[0]) {
    throw new Error(
      `replacement key ${epoch.key_id} for epoch ${epoch.epoch_revision} does not match ` +
      "the authority-confirmed recipient manifest");
  }
  config.age_v1.identity_files[epoch.key_id] = identityPath;
}

// Rows a pull stored while the sync was not yet set up ("age-v1 is not configured") may be
// opened by a key held here, among them the record of a key change. Nothing else reads them
// again (the cursor is past them), and a message sealed before they are read would use the
// old key. So this runs BEFORE the first seal of an engine's life (and of every fetch round):
// one local look at the store; only when such rows exist, the reprocess, then the key history is
// built again. A failure is returned, not thrown: the cycle goes on receiving, seals nothing, and
// asks again next cycle.
export async function catchUpStoredRows(config, dependencies = {}) {
  if (config.cipher_profile !== "age-v1" || !config.age_v1 || config.age_v1_catch_up_done === true) {
    return { ok: true };
  }
  const driverCall = dependencies.driverCall ?? driver;
  const eventCall = dependencies.eventCall ?? event;
  const reprocessCall = dependencies.reprocessCall ?? reprocessCycle;
  const activateCall = dependencies.activateKeyRotationsCall ?? activateKeyRotations;
  try {
    // A driver that does not state the scope among its capabilities (an outside driver written
    // before it) cannot tell: go on as before, said once. A driver that states it and then fails
    // is a real failure and holds the sealing (below). Told apart by the stated capability, never
    // by the text of an error.
    const stated = dependencies.driverCall ? await driverCall("capabilities", config, [])
      : await driverCapabilitiesOnce(config, driverCall);
    if (!Array.isArray(stated?.[0]?.capabilities) || !stated[0].capabilities.includes("reprocess-unconfigured")) {
      await eventCall("catch-up.unavailable", { reason: "driver-does-not-state-the-scope" });
      config.age_v1_catch_up_done = true;
      return { ok: true };
    }
    const probe = await driverCall("reprocess", config, [], ["1", "", "unconfigured"]);
    const { candidates } = validateReprocessDriverPage(probe, 1, null);
    if (candidates.length > 0) {
      await eventCall("catch-up.started", {});
      const result = await reprocessCall(config, 100, {}, "unconfigured");
      await activateCall(config);
      // Rows that arrived while it ran, or that it could not finish, are still owed: not done,
      // nothing sealed this cycle, asked again next cycle. A row no held key opens leaves this
      // state (its reason changes), so it never waits for ever.
      if (result?.blocking_remaining === true) {
        await eventCall("catch-up.pending", {});
        return { ok: false };
      }
    }
    config.age_v1_catch_up_done = true;
    return { ok: true };
  } catch (error) {
    // A key that has to be imported is the usual stop, and says so itself; anything else is
    // tried again next cycle.
    if (error?.code === KEY_IMPORT_REQUIRED) throw error;
    await eventCall("catch-up.failed", { message: String(error?.message ?? error).slice(0, 160) });
    return { ok: false };
  }
}

export async function activateKeyRotations(config) {
  const rotations = await journalKeyRotations(config);
  const chainOnly = await readChainOnly(config);
  if (rotations.length === 0 && chainOnly.size === 0) {
    config.age_v1_runtime_history = [];
    return;
  }
  if (config.cipher_profile !== "age-v1" || !config.age_v1) {
    throw new Error("key rotation requires an age-v1 sync configuration");
  }
  const ageSnapshots = ageSnapshotChain(config.age_v1);
  const base = ageSnapshots[0].history;
  let revision = BigInt(base.at(-1).epoch_revision);
  const winners = [];
  const announcedEpochs = new Set();
  for (const rotation of rotations) {
    if (!UUID_V7.test(rotation.id ?? "") ||
        !SEQUENCE.test(rotation.epoch ?? "") ||
        BigInt(rotation.epoch) > MAX_SEQUENCE ||
        !/^[a-z0-9][a-z0-9._-]{0,63}$/u.test(rotation.key_id ?? "") ||
        !/^[0-9a-f]{64}$/u.test(rotation.fingerprint ?? "")) {
      throw new Error("key rotation journal record is invalid");
    }
    if (BigInt(rotation.epoch) <= revision || announcedEpochs.has(rotation.epoch)) continue;
    announcedEpochs.add(rotation.epoch);
    winners.push(rotation);
  }
  const runtime = [];
  // A checked chain-only epoch that comes next is taken from the held chain alone.
  const takeChainOnly = async () => {
    while (chainOnly.has(String(revision + 1n)) && !winners.some((entry) => entry.epoch === String(revision + 1n))) {
      const held = ageSnapshots[Number(revision + 1n)]?.history?.at(-1);
      if (!held || String(held.epoch_revision) !== String(revision + 1n) || held.recipients?.length !== 1) break;
      await registerHeldIdentity(config, held, `of the held chain at epoch ${held.epoch_revision}`);
      runtime.push(held);
      revision += 1n;
    }
  };
  for (const rotation of winners) {
    await takeChainOnly();
    const expectedRevision = revision + 1n;
    if (BigInt(rotation.epoch) !== expectedRevision && ageSnapshots[Number(expectedRevision)]) {
      // The held chain names the epoch in between and nothing has confirmed it yet (a restart
      // forgets what was worked out): the walk stops here, the later journaled changes wait, and
      // the cycle's check of the held chain (confirmKeyChanges) decides, then walks again.
      break;
    }
    if (BigInt(rotation.epoch) !== expectedRevision) {
      throw new Error(
        `key rotation epoch ${rotation.epoch} is not the next epoch ${expectedRevision}`);
    }
    const ageSnapshot = ageSnapshots[Number(expectedRevision)];
    if (!ageSnapshot && await provisionLocalAgeSnapshot(config, rotation)) {
      ageSnapshots.push(ageSnapshotChain(config.age_v1).at(-1));
    }
    const confirmedAgeSnapshot = ageSnapshots[Number(expectedRevision)];
    if (!confirmedAgeSnapshot) {
      const missingSnapshot = new Error(
        `key rotation at server sequence ${rotation.server_seq} selected epoch ` +
        `${rotation.epoch}; import its authority-confirmed epoch snapshot before sync can continue`);
      missingSnapshot.code = KEY_IMPORT_REQUIRED;
      throw missingSnapshot;
    }
    if (BigInt(rotation.server_seq) === MAX_SEQUENCE) {
      throw new Error("key rotation cannot be activated at the final server sequence");
    }
    const epoch = confirmedAgeSnapshot.history.at(-1);
    const effectiveFrom = (BigInt(rotation.server_seq) + 1n).toString();
    if (epoch.epoch_revision !== rotation.epoch ||
        epoch.key_id !== rotation.key_id ||
        epoch.effective_from_seq !== effectiveFrom ||
        epoch.recipients.length !== 1 ||
        createHash("sha256").update(epoch.recipients[0], "utf8").digest("hex") !==
          rotation.fingerprint) {
      throw new Error(
        `authority-confirmed epoch snapshot ${rotation.epoch} does not match ` +
        `the key rotation at server sequence ${rotation.server_seq}`);
    }
    const identityPath = replacementIdentityPath(config.local_team, rotation.key_id);
    try {
      await lstat(identityPath);
    } catch (error) {
      if (error?.code === "ENOENT") {
        const missing = new Error(
          `key rotation at server sequence ${rotation.server_seq} selected epoch ` +
          `${rotation.epoch} with key_id=${rotation.key_id}; import that key out of band ` +
          "before sync can continue");
        missing.code = KEY_IMPORT_REQUIRED;
        throw missing;
      }
      throw error;
    }
    const identity = readNativeAgeIdentity(identityPath);
    if (identity.recipient !== epoch.recipients[0]) {
      throw new Error(
        `replacement key ${rotation.key_id} for epoch ${rotation.epoch} does not match ` +
        "the authority-confirmed recipient manifest");
    }
    revision = expectedRevision;
    config.age_v1.identity_files[rotation.key_id] = identityPath;
    runtime.push(epoch);
  }
  await takeChainOnly();
  config.age_v1_runtime_history = runtime;
}

// Whether this endpoint may be used, with the operator-facing reason when it
// may not. Connect, pull and continued sync all call this implementation; a
// second parser used to approximate it and disagreed in five separate ways
// (#722).
//
// The rule is "IP literal in a private range", not "loopback". What the strict
// parsing exists to stop is a NAME dressed as a safe host —
// `127.0.0.1.evil.com` reads like loopback and resolves wherever its owner
// points it. A literal has no such gap: what is written is where the
// connection goes. So names stay https-only (`localhost` excepted) and a LAN
// address over http is allowed, because two machines on a network you control
// talking over http is ordinary and should not require a tunnel. A Tailscale
// tailnet is the same case: its 100.64/10 addresses and its MagicDNS names
// (*.ts.net, resolvable only inside the tailnet) are accepted over http too.
//
// It takes the RAW endpoint, not a parsed hostname, and that is the whole
// difficulty. `new URL("http://2130706433/").hostname` is "127.0.0.1" — the
// platform helpfully rewrites decimal, hex and zero-padded octal forms into
// dotted quads, so a check on the parsed host accepts spellings a reader would
// never recognise as an address. The former Python entry validator rejected
// those spellings while Node accepted them. Measured: five forms disagreed
// before both call sites were moved to this raw-input implementation.
//
// The premise of the whole rule is "what is written in the URL is where the
// connection goes". A form that has to be decoded first is not that.
const GENERAL_HTTP_REFUSAL =
  "--endpoint must be https://, or http:// to a private IP address " +
  "(10/8, 172.16/12, 192.168/16, 169.254/16, 127/8, ::1, fc00::/7, " +
  "fe80::/10), a Tailscale address (100.64/10) or a Tailscale MagicDNS " +
  "name (<machine>.<tailnet>.ts.net). Over plaintext http the message " +
  "bodies of a team synced without encryption cross the network in the " +
  "clear. Either use https://, or give the LAN IP of the server (or its " +
  "tailnet IP) instead of a name (http://192.168.1.10:8787), or use an " +
  "encrypted team (connect or pull with --e2ee), whose contents are sealed " +
  "before they leave this machine.";

// A Tailscale MagicDNS name: one or more DNS labels, then ".ts.net". It
// resolves only inside the tailnet, so the connection stays on the tailnet's
// own encrypted tunnel (a Funnel name on the public internet is https anyway).
// Strict label syntax, so a name merely containing ".ts.net" (a.ts.net.evil.com),
// the bare domain, or a trailing dot is not one.
const TS_NET_NAME = /^(?:[a-z0-9](?:[a-z0-9-]{0,61}[a-z0-9])?\.)+ts\.net$/;

function rejected(message) {
  return { ok: false, message };
}

// The address rule for a team whose message bodies are sealed (age-v1): any
// http:// address is accepted, because what the rule protects -- the bodies
// of a team synced without encryption -- never crosses in the clear. Only the
// plaintext-address refusal is lifted; a malformed endpoint, userinfo, control
// characters or a scheme other than http/https are refused the same as for any
// team. `sealed` comes from what this machine already knows before any
// request: the --e2ee flag, or the age-v1 binding the team was connected with.
export function validateEndpointFor(rawEndpoint, { sealed = false } = {}) {
  const verdict = validateEndpoint(rawEndpoint);
  if (!verdict.ok && sealed && verdict.message === GENERAL_HTTP_REFUSAL) return { ok: true };
  return verdict;
}

function rawAuthority(rawEndpoint) {
  return /^[a-z][a-z0-9+.-]*:\/\/([^/?#]*)/i.exec(rawEndpoint)?.[1];
}

function rawZoneHost(authority) {
  if (!authority?.startsWith("[")) return null;
  const end = authority.indexOf("]");
  if (end < 0) return null;
  const host = authority.slice(1, end);
  return host.includes("%") ? host : null;
}

function zoneRefusal(host) {
  return rejected(
    "--endpoint cannot carry an IPv6 zone index " +
    `(the '%...' part of '${host}'). Write the address without the zone ` +
    "(http://[fe80::1]:8787), or use another address. The zone names an " +
    "interface on this machine, and the URL parser the sync engine uses " +
    "rejects it outright — accepting it here would let the team connect " +
    "and then fail on every sync.",
  );
}

export function validateEndpoint(rawEndpoint) {
  // The WHATWG parser DELETES ASCII tab and newline (and trims leading and
  // trailing C0/space) before parsing, so a URL carrying them can validate
  // while the raw string -- which is what gets stored in the binding and
  // later read back line-wise by consumers such as `remote status` -- still
  // contains them. The premise of this validator (stated above) is that what
  // is written in the URL is where the connection goes; a byte the parser
  // silently removes breaks that premise, so it is refused rather than
  // repaired (#849 review).
  if (/[\u0000-\u001f\u007f]/.test(rawEndpoint)) {
    return rejected(
      "--endpoint must not contain control characters " +
      "(tab, newline, any byte below 0x20, or DEL)",
    );
  }
  const authority = rawAuthority(rawEndpoint);
  if (authority === undefined) {
    return rejected("--endpoint must start with https:// (or http:// to a private IP address)");
  }
  const zoneHost = rawZoneHost(authority);
  if (zoneHost !== null) return zoneRefusal(zoneHost);

  let url;
  try {
    url = new URL(rawEndpoint);
  } catch {
    if (authority !== undefined) {
      const hostPort = authority.includes("@") ? authority.slice(authority.lastIndexOf("@") + 1) : authority;
      const port = hostPort.startsWith("[")
        ? hostPort.slice(hostPort.indexOf("]") + 1)
        : hostPort.includes(":") ? hostPort.slice(hostPort.lastIndexOf(":")) : "";
      if (port.startsWith(":") && port.length > 1) {
        return rejected("--endpoint has an invalid port (must be a number from 0 to 65535)");
      }
      if (/\s|%(?![0-9a-f]{2})/i.test(hostPort)) {
        return rejected("--endpoint has a malformed host");
      }
    }
    return rejected("--endpoint could not be parsed as a URL");
  }
  if (url.protocol === "https:") return { ok: true };
  if (url.protocol !== "http:") {
    return rejected("--endpoint must start with https:// (or http:// to a private IP address)");
  }
  // `http://evil.com@192.168.1.1/` parses with host 192.168.1.1; the userinfo
  // is what a reader's eye lands on. The connect-time validator refuses these
  // outright and so does this, rather than relying on the host check behind it.
  if (url.username || url.password) {
    return rejected("--endpoint must not contain userinfo (user@ or user:pass@)");
  }

  if (authority === undefined || authority.includes("@")) {
    return rejected("--endpoint must not contain userinfo (user@ or user:pass@)");
  }

  let host;
  if (authority.startsWith("[")) {
    const end = authority.indexOf("]");
    if (end < 0) return rejected("--endpoint could not be parsed as a URL");
    host = authority.slice(1, end).toLowerCase();
  } else {
    host = authority.split(":")[0].toLowerCase();
    // Each octet is a bare decimal with NO leading zero. `\d{1,3}` would take
    // `192.168.01.1` and Number() would read `01` as 1, so it would pass here
    // while the former Python entry validator rejected it (found in review).
    // A leading zero is also how the octal forms are
    // written, and the point of this rule is that the address is readable as
    // written — `01` is not.
    const v4 = /^(0|[1-9]\d{0,2})\.(0|[1-9]\d{0,2})\.(0|[1-9]\d{0,2})\.(0|[1-9]\d{0,2})$/.exec(host);
    if (host === "localhost") return { ok: true };
    if (!v4 && TS_NET_NAME.test(host)) return { ok: true };  // Tailscale MagicDNS
    if (!v4) return rejected(GENERAL_HTTP_REFUSAL); // a name, or a form needing decoding
    const octets = v4.slice(1).map(Number);
    if (octets.some((o) => o > 255)) return rejected(GENERAL_HTTP_REFUSAL);
    const [a, b] = octets;
    if (a === 127) return { ok: true };                        // 127/8 loopback
    if (a === 10) return { ok: true };                         // 10/8
    if (a === 172 && b >= 16 && b <= 31) return { ok: true };  // 172.16/12
    if (a === 192 && b === 168) return { ok: true };           // 192.168/16
    if (a === 169 && b === 254) return { ok: true };           // 169.254/16 link-local
    if (a === 100 && b >= 64 && b <= 127) return { ok: true }; // 100.64/10 Tailscale (CGNAT)
    return rejected(GENERAL_HTTP_REFUSAL);
  }

  const groups = ipv6Groups(host);
  if (groups === null) return rejected(GENERAL_HTTP_REFUSAL);
  // ::1
  if (groups.slice(0, 7).every((g) => g === 0) && groups[7] === 1) return { ok: true };
  const first = groups[0];
  if (first >= 0xfc00 && first <= 0xfdff) return { ok: true };  // fc00::/7 unique local
  if (first >= 0xfe80 && first <= 0xfebf) return { ok: true };  // fe80::/10 link-local
  return rejected(GENERAL_HTTP_REFUSAL);
}

// An IPv6 literal as eight numeric groups, or null when it is not one.
//
// Numeric, because the prefixes here are numeric ranges and the spelling does
// not track them: `fc::1` starts with the group 0x00fc, which is nowhere near
// fc00::/7, yet reads like it. A check on the leading characters accepts it —
// measured, that is what the first version of this did, and Node hands the
// short form through unchanged. `fe8::1` is the same trap against fe80::/10.
//
// Forms carrying an embedded IPv4 (`::ffff:192.168.1.1`) contain dots, fail the
// character test, and are refused.
function ipv6Groups(host) {
  if (!/^[0-9a-f:]+$/.test(host)) return null;
  const halves = host.split("::");
  if (halves.length > 2) return null;
  const head = halves[0] ? halves[0].split(":") : [];
  const tail = halves.length === 2 ? (halves[1] ? halves[1].split(":") : []) : null;
  let groups;
  if (tail === null) {
    groups = head;
    if (groups.length !== 8) return null;
  } else {
    const fill = 8 - head.length - tail.length;
    if (fill < 0) return null;
    groups = [...head, ...new Array(fill).fill("0"), ...tail];
  }
  if (groups.some((g) => !/^[0-9a-f]{1,4}$/.test(g))) return null;
  return groups.map((g) => parseInt(g, 16));
}

// Exported so the endpoint rule can be exercised through the path production
// actually takes. A test that calls the helper directly leaves the CALL SITE
// unbound: revert this function to its old inline loopback list and every such
// test stays green while continued sync refuses LAN addresses again. That is
// the failure this whole change exists to prevent, so the test drives it from
// here (#717, review).
export function connectedBinding(value, team) {
  const binding = value?.remote_binding;
  if (value?.name !== team || !binding || typeof binding !== "object" ||
      typeof binding.endpoint !== "string" || binding.endpoint.length < 1 ||
      !UUID_V7.test(binding.server_instance_id ?? "") ||
      !UUID_V7.test(binding.remote_team_id ?? "") || binding.protocol_version !== 1 ||
      typeof binding.connected_at !== "string" || Number.isNaN(Date.parse(binding.connected_at)) ||
      binding.disconnected_at !== null || !binding.capabilities ||
      !Array.isArray(binding.capabilities.write_allowed_ciphers) ||
      binding.capabilities.write_allowed_ciphers.some((cipher) => typeof cipher !== "string")) {
    throw new Error("connected team binding is invalid or disconnected");
  }
  // Plaintext teams must stay on https:// or a local, LAN or tailnet http://
  // address. An age-v1 team seals the message body before it reaches the
  // endpoint, so it may use any http:// address (#1019); the address rule
  // applies to it only for what is malformed.
  const endpointVerdict = validateEndpointFor(binding.endpoint,
    { sealed: binding.cipher_profile === "age-v1" });
  if (!endpointVerdict.ok) {
    throw new Error(
      "connected team endpoint is refused: " +
      endpointVerdict.message.replace(/^--endpoint /, "it ") +
      " Move the team with `remote.sh set-endpoint --endpoint <url> <team>`.");
  }
  endpoint(binding.endpoint, "/v1/health");
  return binding;
}

// What disqualifies a file this process is about to trust, said in the words of
// the condition that actually failed -- or null when nothing does.
//
// One function rather than a condition here and a sentence there. The two had
// drifted: the sentence named a permission problem while the condition had
// already excluded permissions on win32 (#781), so a Windows operator who hit a
// missing file, a symlink or an oversized one was told to go and look at modes
// that platform never carried. Someone did, after the same message on Linux had
// been a real `0664`. The message was right once and wrong once, for the same
// bytes.
//
// Returning the fault instead of throwing lets each caller name its own subject
// while the reason stays derived from the check that produced it.
export function authorityFileFault(stats, { maxBytes, privateFile }) {
  if (stats.isSymbolicLink()) return "must not be a symbolic link";
  if (!stats.isFile()) return "must be a regular file";
  if (maxBytes !== undefined && stats.size > maxBytes) {
    return `must not be larger than ${maxBytes} bytes (it is ${stats.size})`;
  }
  // POSIX modes only. Windows does not carry them, so this is not consulted
  // there -- and because it is the LAST thing consulted, no message above can
  // be about it. That ordering is the fix, not a detail of it.
  if (process.platform !== "win32" && (stats.mode & (privateFile ? 0o077 : 0o022)) !== 0) {
    // The mode it HAS, not only the mode it may not have. An operator reading
    // "must not be writable by group or others" cannot tell whether they are
    // looking at 0664 or 0666 or a directory bit, and the two remedies differ.
    // Printed the way `chmod` and `ls` speak, four digits, so it can be
    // compared with what `stat` prints without arithmetic.
    const mode = (stats.mode & 0o7777).toString(8).padStart(4, "0");
    return privateFile
      ? `must not be readable or writable by group or others (it is ${mode})`
      : `must not be writable by group or others (it is ${mode})`;
  }
  return null;
}

// The command that clears the fault above, or null when there is nothing to
// type. Same conditions, same function pair, deliberately: the sentence and
// the condition drifted apart once already (#781), and a remedy derived by
// re-reading the SENTENCE would drift the same way the moment the wording
// changes. This re-asks the stats.
//
// Only the permission fault has one. A symlink, a directory or an oversized
// file are not fixed by a mode change, and offering `chmod` for them would send
// someone to do the wrong thing confidently.
//
// `go-w` and `go-rwx` rather than `644` and `600`: the check is about the group
// and other bits, so the remedy touches those and leaves the owner's alone. A
// numeric mode would also silently strip a read bit the operator meant to keep.
// A path as ONE shell argument, for a command someone is expected to paste and
// run. Same scheme as scripts/lib/shquote.sh: wrap in single quotes and replace
// each embedded ' with '\'' -- close the quote, emit an escaped literal quote,
// reopen it.
//
// Not cosmetic. A team name is validated only against empty / `.` / `..` / `/`
// / `\` / a leading `-` / control characters (lib/validate.sh), so a space and
// a single quote are both legal in one, and the store lives under $HOME, which
// is outside our control entirely. An unquoted path turns the remedy we printed
// into a command that operates on a DIFFERENT file, or on several -- the worst
// possible outcome for a line whose whole job is "run this and you are fixed".
export function shellQuote(value) {
  return `'${String(value).replace(/'/g, "'\\''")}'`;
}

export function authorityFileRemedy(stats, { privateFile }) {
  if (process.platform === "win32") return null;
  if (stats.isSymbolicLink() || !stats.isFile()) return null;
  if ((stats.mode & (privateFile ? 0o077 : 0o022)) === 0) return null;
  return privateFile ? "chmod go-rwx" : "chmod go-w";
}
// One sentence, built in one place. `authorityFileFault` exists as a single
// function because the wording and the condition drifted apart once (#781);
// two call sites assembling the sentence around it is the same hazard one level
// out. Measured: unquoting the path at only the checkpoint site left the whole
// suite green, because nothing drove that site -- so the pin has to be on the
// construction, not on each caller.
//
// The remedy goes last, so the sentence still reads as a diagnosis first. An
// operator who already knows what to do stops at the path; one who does not
// gets a line to paste, quoted, about the file that is actually wrong.
export function authorityFileError(subject, path, stats, { maxBytes, privateFile }) {
  // `maxBytes` is forwarded, not dropped. Omitting it made this return null for
  // an oversized file whose caller had already decided there WAS a fault, and
  // the caller then threw that null. The suite caught it; the lesson is that a
  // wrapper around a predicate has to take every argument the predicate reads.
  const fault = authorityFileFault(stats, { maxBytes, privateFile });
  if (!fault) return null;
  const remedy = authorityFileRemedy(stats, { privateFile });
  return new Error(
    `${subject} ${fault}: ${path}` +
    (remedy ? ` — fix it with: ${remedy} ${shellQuote(path)}` : ""));
}


async function readBoundedAuthorityFile(path, maxBytes, privateFile) {
  const before = await lstat(path);
  const fault = authorityFileFault(before, { maxBytes, privateFile });
  if (fault) {
    // The path too: the previous message named a property without naming what
    // had it, on a machine that may hold several.
    throw authorityFileError(
      privateFile ? "remote credential" : "connected team binding",
      path, before, { maxBytes, privateFile });
  }
  const handle = await open(path, constants.O_RDONLY | (constants.O_NOFOLLOW ?? 0));
  try {
    const metadata = await handle.stat();
    const changed = !metadata.isFile() || metadata.dev !== before.dev || metadata.ino !== before.ino ||
      metadata.size > maxBytes || (process.platform !== "win32" &&
      (metadata.mode & (privateFile ? 0o077 : 0o022)) !== 0);
    if (changed) throw new Error("connection authority changed while it was being opened");
    const chunks = [];
    let total = 0;
    for (;;) {
      const buffer = Buffer.alloc(Math.min(64 * 1024, maxBytes - total + 1));
      const { bytesRead } = await handle.read(buffer, 0, buffer.length, null);
      if (bytesRead === 0) break;
      total += bytesRead;
      if (total > maxBytes) throw new Error("connection authority exceeds its byte limit");
      chunks.push(buffer.subarray(0, bytesRead));
    }
    return Buffer.concat(chunks);
  } finally {
    await handle.close();
  }
}

async function readConnectedBinding(team) {
  const bytes = await readBoundedAuthorityFile(
    teamConfigPath(team), MAX_CONNECTION_CONFIG_BYTES, false);
  const source = new TextDecoder("utf-8", { fatal: true }).decode(bytes);
  const parsed = parseStrictJson(source);
  const binding = connectedBinding(parsed, team);
  // The LOCAL team's own immutable id (minted once by join.sh, never moved by
  // a rename) rides along too -- not part of remote_binding, but every caller
  // that needs to tell "this team" apart from "whatever is in this folder
  // now" needs it from the same read as the rest of the snapshot.
  binding.local_team_id = typeof parsed?.team_id === "string" ? parsed.team_id : null;
  return binding;
}

function ageTrustPath(config) {
  const root = process.env.AGMSG_SYNC_TRUST_DIR;
  if (!root) throw new Error("AGMSG_SYNC_TRUST_DIR is required for age-v1 and must survive sync-state reset");
  const resolvedRoot = resolve(root);
  const storageRoot = resolve(process.env.AGMSG_SYNC_STORAGE_DIR ?? "");
  if (resolvedRoot === storageRoot || resolvedRoot.startsWith(`${storageRoot}${sep}`)) {
    throw new Error("AGMSG_SYNC_TRUST_DIR must be outside the resettable sync storage directory");
  }
  return join(resolvedRoot,
    `age-v1-${config.server_instance_id}-${config.remote_team_id}-v${config.protocol_version}.json`);
}

async function writeConfig(path, value) {
  const directory = dirname(path);
  await mkdir(directory, { recursive: true, mode: 0o700 });
  const temporary = join(directory, `.${basename(path)}.${process.pid}.tmp`);
  await writeFile(temporary, `${JSON.stringify(value, null, 2)}\n`, { mode: 0o600, flag: "wx" });
  await rename(temporary, path);
}

async function readStoredSyncConfig(team) {
  const bytes = await readBoundedAuthorityFile(
    configPath(team), MAX_CONNECTION_CONFIG_BYTES, false);
  return parseStrictJson(new TextDecoder("utf-8", { fatal: true }).decode(bytes));
}

export async function loadConfig(team) {
  const binding = await readConnectedBinding(team);
  const selectedCipher = binding.cipher_profile ?? "none";
  // "unknown" is what `pull` writes when the server holds no declaration for
  // the team. It is refused separately from a garbled value because the remedy
  // differs and is knowable: the setting is recorded the next time the machine
  // that already has the team sends to it. Starting the engine on a guess is
  // the failure this path exists to remove.
  if (selectedCipher === "unknown") {
    throw new Error(
      "the encryption setting for this team is not known to the server; it is recorded when the machine that already has the team next sends a message, after which pull the team here again");
  }
  if (!["none", "age-v1"].includes(selectedCipher)) {
    throw new Error("connected team binding selects an unsupported cipher profile");
  }
  let value;
  try {
    value = await readStoredSyncConfig(team);
  } catch (error) {
    if (error?.code !== "ENOENT") throw error;
    if (selectedCipher !== "none") {
      const missing = new Error(
        `connected team selected ${selectedCipher} but its authenticated sync configuration is missing`);
      missing.code = SYNC_CONFIG_MISSING;
      throw missing;
    }
    if (!binding.capabilities.write_allowed_ciphers.includes("none")) {
      throw new Error("connected team requires an authenticated age-v1 sync configuration");
    }
    value = {
      format_version: 1,
      local_team: team,
      server_url: binding.endpoint,
      server_instance_id: binding.server_instance_id,
      remote_team_id: binding.remote_team_id,
      protocol_version: binding.protocol_version,
      cipher_profile: "none",
      local_security_history: [{ local_security_revision: "0", effective_from_seq: "1",
        minimum_security_mode: "plaintext-allowed" }],
    };
  }
  value.cipher_profile ??= "none";
  if (binding.cipher_profile !== undefined && value.cipher_profile !== selectedCipher) {
    throw new Error("sync configuration cipher does not match the connected team binding");
  }
  if (value.server_url !== binding.endpoint ||
      value.server_instance_id !== binding.server_instance_id ||
      value.remote_team_id !== binding.remote_team_id ||
      value.protocol_version !== binding.protocol_version) {
    throw new Error("sync configuration does not match the connected team binding");
  }
  if (value.local_team !== team || value.protocol_version !== 1 ||
      !UUID_V7.test(value.server_instance_id) || !UUID_V7.test(value.remote_team_id)) {
    throw new Error("sync config binding is invalid");
  }
  validateLocalSecurityHistory(value.local_security_history);
  if (value.cipher_profile === "age-v1") {
    validateAgeConfiguration(value);
    // A local authority advance retains its checkpoint before atomically
    // replacing the sync config. Let that narrowly authenticated transition
    // finish first so a crash between those writes is retryable; every other
    // rollback still fails the retained-checkpoint comparison below.
    await activateKeyRotations(value);
    await validateRetainedAgeCheckpoint(value);
  }
  else if (value.cipher_profile !== "none") throw new Error("sync cipher profile is unsupported");
  // Read live from the binding, not persisted into the stored sync config: this is the
  // same own/default-or-absent value remote.sh's connect already decided and wrote, and a
  // fresh read here means an old sync config file never needs a migration for it.
  value.team_mode = binding.team_mode;
  // Snapshotted at cycle start, alongside server_instance_id/remote_team_id --
  // the id this whole config object speaks for. followRemoteTeamName checks
  // it again, fresh, right before writing: this alone only proves what the
  // folder's id was when the cycle BEGAN, which is not enough on its own.
  value.team_id = binding.local_team_id;
  return value;
}

// teamHeaders(config) -> the two headers every request naming a team sends together:
// Agmsg-Team-ID always, Agmsg-Team-Mode only when this team's binding has one (an unbound
// team, or one connected before this build, or to a server with no opinion on it, sends
// Agmsg-Team-ID alone -- no record is exactly the right answer for all three).
function teamHeaders(config) {
  const headers = { "Agmsg-Team-ID": config.remote_team_id };
  if (config.team_mode) headers["Agmsg-Team-Mode"] = config.team_mode;
  return headers;
}

async function localAgentRoster(team) {
  // One derivation for this path, shared with teamConfigPath: the connection
  // root when there is one, the skill directory only as the single-machine
  // default. This read used SKILL_DIR alone, so on a second machine — which
  // always has its own connection directory — it looked in a directory nothing
  // had written and reported the roster missing.
  const supplied = process.env.AGMSG_SYNC_LOCAL_ROSTER_FILE;
  const path = supplied || teamConfigPath(team);
  if (!path) throw new Error("local team roster path is unavailable");
  const value = JSON.parse(await readFile(path, "utf8"));
  if (!value?.agents || typeof value.agents !== "object" || Array.isArray(value.agents)) {
    throw new Error("local team roster is invalid");
  }
  const names = Object.keys(value.agents).map((name) => requireName(name, "local agent name")).sort();
  if (names.length > 1000 || new Set(names).size !== names.length) {
    throw new Error("local team roster is invalid");
  }
  return names;
}

function requireUnicodeScalars(value, label) {
  for (let index = 0; index < value.length; index += 1) {
    const unit = value.charCodeAt(index);
    if (unit >= 0xd800 && unit <= 0xdbff) {
      const next = value.charCodeAt(index + 1);
      if (index + 1 >= value.length || next < 0xdc00 || next > 0xdfff) {
        throw new Error(`${label} contains a lone surrogate`);
      }
      index += 1;
    } else if (unit >= 0xdc00 && unit <= 0xdfff) {
      throw new Error(`${label} contains a lone surrogate`);
    }
  }
}

export function canonicalJson(value) {
  if (value === null || typeof value === "boolean") return JSON.stringify(value);
  if (typeof value === "string") {
    requireUnicodeScalars(value, "age snapshot string");
    return JSON.stringify(value);
  }
  if (typeof value === "number") {
    if (!Number.isFinite(value)) throw new Error("age snapshot contains a non-finite number");
    return JSON.stringify(value);
  }
  if (Array.isArray(value)) return `[${value.map(canonicalJson).join(",")}]`;
  if (typeof value === "object") {
    return `{${Object.keys(value).sort().map((key) => {
      requireUnicodeScalars(key, "age snapshot key");
      return `${JSON.stringify(key)}:${canonicalJson(value[key])}`;
    }).join(",")}}`;
  }
  throw new Error("age snapshot contains a non-JSON value");
}

export function ageSnapshotDigest(value) {
  return createHash("sha256").update(canonicalJson(value), "utf8").digest("hex");
}

export function initialAgeSnapshot(teamConfig, team = teamConfig?.name) {
  const binding = connectedBinding(teamConfig, team);
  const current = teamConfig?.remote_key?.current;
  const epochs = teamConfig?.remote_key?.epochs;
  if (!current || !Array.isArray(epochs) || epochs.length !== 1 ||
      (current !== epochs[0] && canonicalJson(current) !== canonicalJson(epochs[0])) ||
      current.epoch_revision !== 0 || current.writer_generation !== 0 ||
      typeof current.key_id !== "string" ||
      !/^[a-z0-9][a-z0-9._-]{0,63}$/u.test(current.key_id) ||
      typeof current.recipient !== "string" ||
      !/^age1[0-9a-z]{58}$/u.test(current.recipient) ||
      current.previous_snapshot_sha256 !== null) {
    throw new Error("team does not have one canonical initial age epoch");
  }
  return {
    profile: "age-v1",
    server_instance_id: binding.server_instance_id,
    team_id: binding.remote_team_id,
    epoch_revision: "0",
    writer_generation: "0",
    authorized_writers: [current.key_id],
    previous_snapshot_sha256: null,
    history: [{
      epoch_revision: "0",
      effective_from_seq: "1",
      cipher: "age-v1",
      key_id: current.key_id,
      recipients: [current.recipient],
    }],
  };
}

export function nextLocalAgeSnapshot(config, teamConfig, rotation) {
  const ageSnapshots = ageSnapshotChain(config.age_v1);
  const previous = ageSnapshots.at(-1);
  const localEpochs = teamConfig?.remote_key?.epochs;
  const localEpoch = Array.isArray(localEpochs) ? localEpochs.find((epoch) =>
    String(epoch?.epoch_revision) === rotation.epoch && epoch?.key_id === rotation.key_id) : null;
  if (!previous || !localEpoch ||
      localEpoch.key_id !== rotation.key_id ||
      localEpoch.recipient === undefined ||
      createHash("sha256").update(localEpoch.recipient, "utf8").digest("hex") !==
        rotation.fingerprint ||
      localEpoch.previous_snapshot_sha256 !== ageSnapshotDigest(previous)) {
    return null;
  }
  if (BigInt(rotation.server_seq) === MAX_SEQUENCE) {
    throw new Error("key rotation cannot be activated at the final server sequence");
  }
  const revision = sequence(rotation.epoch, "local key epoch revision");
  const writerGeneration = sequence(
    String(localEpoch.writer_generation), "local key writer generation");
  const snapshot = {
    ...previous,
    epoch_revision: revision,
    writer_generation: writerGeneration,
    authorized_writers: [localEpoch.key_id],
    previous_snapshot_sha256: ageSnapshotDigest(previous),
    history: [...previous.history, {
      epoch_revision: revision,
      effective_from_seq: (BigInt(rotation.server_seq) + 1n).toString(),
      cipher: "age-v1",
      key_id: localEpoch.key_id,
      recipients: [localEpoch.recipient],
    }],
  };
  return snapshot;
}

async function provisionLocalAgeSnapshot(config, rotation) {
  let bytes;
  try {
    bytes = await readBoundedAuthorityFile(
      teamConfigPath(config.local_team), MAX_CONNECTION_CONFIG_BYTES, false);
  } catch (error) {
    if (error?.code === "ENOENT") return false;
    throw error;
  }
  const teamConfig = parseStrictJson(new TextDecoder("utf-8", { fatal: true }).decode(bytes));
  const snapshot = nextLocalAgeSnapshot(config, teamConfig, rotation);
  if (!snapshot) return false;
  const identityPath = replacementIdentityPath(config.local_team, rotation.key_id);
  const proposed = structuredClone(config);
  delete proposed.age_v1_runtime_history;
  proposed.age_v1.epoch_snapshots = [...ageSnapshotChain(config.age_v1), snapshot];
  delete proposed.age_v1.epoch_snapshot;
  proposed.age_v1.checkpoint = {
    epoch_revision: snapshot.epoch_revision,
    snapshot_sha256: ageSnapshotDigest(snapshot),
    writer_generation: snapshot.writer_generation,
    confirmed_at: new Date().toISOString(),
  };
  proposed.age_v1.identity_files[rotation.key_id] = identityPath;
  validateAgeConfiguration(proposed);
  validateConfiguredAgeIdentities(proposed);
  const retained = await retainAgeCheckpoint(proposed, "operator-live");
  proposed.age_v1.checkpoint.confirmed_at = retained.confirmation.confirmed_at;
  await writeConfig(configPath(config.local_team), proposed);
  Object.assign(config, proposed);
  return true;
}

// Every epoch's snapshot this machine holds, oldest first (the first epoch is
// the whole chain before any sync configuration exists).
async function localSnapshotChain(team) {
  const bytes = await readBoundedAuthorityFile(
    teamConfigPath(team), MAX_CONNECTION_CONFIG_BYTES, false);
  const teamConfig = parseStrictJson(new TextDecoder("utf-8", { fatal: true }).decode(bytes));
  try {
    const config = await readStoredSyncConfig(team);
    if (config.cipher_profile !== "age-v1") throw new Error("team is not configured for age-v1");
    validateAgeConfiguration(config);
    await validateRetainedAgeCheckpoint(config);
    return ageSnapshotChain(config.age_v1);
  } catch (error) {
    if (error?.code !== "ENOENT") throw error;
    return [initialAgeSnapshot(teamConfig, team)];
  }
}

// A public counter for refresh questions, never authority to seal or publish.
// During authenticated import the team already holds every key before the
// sync configuration is written; do not invent a single-epoch snapshot then.
export async function heldAgeState(team) {
  team = requireName(team, "team");
  let stored;
  try { stored = await readStoredSyncConfig(team); }
  catch (error) { if (error?.code !== "ENOENT") throw error; }
  if (stored) {
    validateAgeConfiguration(stored);
    await validateRetainedAgeCheckpoint(stored);
    const latest = ageSnapshotChain(stored.age_v1).at(-1);
    return { epoch: Number(latest.epoch_revision) + 1, snapshot_sha256: ageSnapshotDigest(latest), source: "chain" };
  }
  const config = parseStrictJson(new TextDecoder("utf-8", { fatal: true }).decode(
    await readBoundedAuthorityFile(teamConfigPath(team), MAX_CONNECTION_CONFIG_BYTES, false)));
  const current = config.remote_key?.current;
  if (!Number.isSafeInteger(current?.epoch_revision) || current.epoch_revision < 0 ||
      !config.remote_key?.epochs?.some(epoch => epoch.key_id === current.key_id && epoch.epoch_revision === current.epoch_revision)) {
    throw new Error("this computer's held key epoch could not be read");
  }
  // Before configure has written the confirmed chain, an authenticated import
  // can already hold several identities while current still names the first.
  // This counter is only for display/freshness; it grants no signing authority.
  let heldRevision = -1;
  for (const epoch of config.remote_key.epochs) {
    if (!Number.isSafeInteger(epoch?.epoch_revision) || epoch.epoch_revision <= heldRevision ||
        typeof epoch.key_id !== "string" || !/^[A-Za-z0-9_-]+$/u.test(epoch.key_id)) continue;
    const identity = await lstat(replacementIdentityPath(team, epoch.key_id)).catch(error => {
      if (error?.code === "ENOENT") return null;
      throw error;
    });
    if (identity?.isFile() && !identity.isSymbolicLink()) heldRevision = epoch.epoch_revision;
  }
  if (heldRevision < 0) throw new Error("this computer's held key epoch could not be read");
  const initial = heldRevision === 0 && config.remote_key.epochs.length === 1
    ? initialAgeSnapshot(config, team) : null;
  return { epoch: heldRevision + 1, snapshot_sha256: initial ? ageSnapshotDigest(initial) : null, source: "keys" };
}

// Notice resolution needs the actual private identity, not just the public
// freshness counter. It never changes the authority used to seal or publish.
async function heldKeyEpochForNotice(team, allowUnconfigured) {
  let stored;
  try { stored = await readStoredSyncConfig(team); }
  catch (error) {
    if (!allowUnconfigured || error?.code !== "ENOENT") throw error;
    let local;
    try { local = parseStrictJson(new TextDecoder("utf-8", { fatal: true }).decode(
      await readBoundedAuthorityFile(teamConfigPath(team), MAX_CONNECTION_CONFIG_BYTES, false))); }
    catch (missing) { if (missing?.code === "ENOENT") return 0; throw missing; }
    if (!local.remote_key?.current && (!local.remote_key?.epochs || local.remote_key.epochs.length === 0)) return 0;
    return (await heldAgeState(team)).epoch;
  }
  validateAgeConfiguration(stored);
  await validateRetainedAgeCheckpoint(stored);
  const latest = ageSnapshotChain(stored.age_v1).at(-1);
  let heldEpoch = 0;
  for (const epoch of latest.history) {
    const path = stored.age_v1.identity_files?.[epoch.key_id];
    if (!path) continue;
    const present = await lstat(path).catch(error => { if (error?.code === "ENOENT") return null; throw error; });
    if (!present) continue;
    let identity;
    try { identity = readNativeAgeIdentity(path); }
    catch (error) { if (error?.code === "ENOENT") continue; throw error; }
    if (!epoch.recipients.includes(identity.recipient)) throw new Error("held key does not match its confirmed recipient");
    heldEpoch = Math.max(heldEpoch, Number(epoch.epoch_revision) + 1);
  }
  if (!allowUnconfigured && heldEpoch !== Number(latest.epoch_revision) + 1) {
    throw new Error("this computer does not hold the latest confirmed key");
  }
  return heldEpoch;
}

export async function exportAgeSnapshot(args) {
  const team = requireName(args.team, "team");
  const snapshot = (await localSnapshotChain(team)).at(-1);
  const canonical = canonicalJson(snapshot);
  const outputPath = args.out ? resolve(args.out) : null;
  if (outputPath) {
    const directory = dirname(outputPath);
    await mkdir(directory, { recursive: true });
    const temporary = join(directory, `.${basename(outputPath)}.${process.pid}.tmp`);
    await writeFile(temporary, canonical, { mode: 0o600, flag: "wx" });
    await rename(temporary, outputPath);
  } else {
    process.stdout.write(`${canonical}\n`);
  }
  process.stderr.write(`Snapshot SHA-256: ${ageSnapshotDigest(snapshot)}\n`);
}

// Every snapshot of this team's local key chain, one file per revision (000000.json, 000001.json, ...) in
// --out-dir, in order; prints the digest of the newest one. The snapshots are public; no key is written.
export async function exportAgeChain(args) {
  const team = requireName(args.team, "team");
  if (!args["out-dir"]) throw new Error("export-age-chain requires --out-dir");
  const chain = await localSnapshotChain(team);
  const directory = resolve(args["out-dir"]);
  await mkdir(directory, { recursive: true, mode: 0o700 });
  for (let index = 0; index < chain.length; index += 1) {
    const path = join(directory, `${String(index).padStart(6, "0")}.json`);
    await writeFile(path, canonicalJson(chain[index]), { mode: 0o600, flag: "wx" });
  }
  process.stdout.write(`${canonicalJson({ snapshots: chain.length, newest_revision: chain.at(-1).epoch_revision, newest_sha256: ageSnapshotDigest(chain.at(-1)) })}\n`);
}

export async function exportAgeHandoff(args) {
  const team = requireName(args.team, "team");
  if (!args.out) throw new Error("export-age-handoff requires --out");
  const config = await readStoredSyncConfig(team);
  if (config.cipher_profile !== "age-v1") throw new Error("team is not configured for age-v1");
  validateAgeConfiguration(config);
  await validateRetainedAgeCheckpoint(config);
  validateConfiguredAgeIdentities(config);
  const snapshots = ageSnapshotChain(config.age_v1);
  const latest = snapshots.at(-1);
  const teamConfig = parseStrictJson(new TextDecoder("utf-8", { fatal: true }).decode(
    await readBoundedAuthorityFile(teamConfigPath(team), MAX_CONNECTION_CONFIG_BYTES, false)));
  const staged = (teamConfig.remote_key?.epochs ?? []).some(epoch =>
    /^(0|[1-9][0-9]*)$/u.test(String(epoch?.epoch_revision)) &&
    BigInt(epoch.epoch_revision) > BigInt(latest.epoch_revision));
  if (staged || await keyRotationPending(config)) {
    process.stderr.write(`agmsg: a key change of team '${team}' is not finished on this computer. This handoff holds the older keys only and cannot open messages written with the new one. When the change is finished, make a new handoff.\n`);
  }
  const identities = [];
  const seen = new Set();
  for (const epoch of latest.history) {
    if (seen.has(epoch.key_id)) continue;
    seen.add(epoch.key_id);
    const path = config.age_v1.identity_files[epoch.key_id];
    if (!path) throw new Error(`local identity is missing for ${epoch.key_id}`);
    const identity = (await readFile(path, "utf8")).trim();
    identities.push({ key_id: epoch.key_id, identity });
  }
  const bundle = {
    format_version: 1,
    type: "agmsg_age_v1_handoff",
    snapshots,
    identities,
  };
  const canonical = canonicalJson(bundle);
  const outputPath = resolve(args.out);
  const directory = dirname(outputPath);
  await mkdir(directory, { recursive: true });
  const temporary = join(directory, `.${basename(outputPath)}.${process.pid}.tmp`);
  await writeFile(temporary, canonical, { mode: 0o600, flag: "wx" });
  await rename(temporary, outputPath);
  process.stderr.write(`Snapshot SHA-256: ${ageSnapshotDigest(latest)}\n`);
}

export async function verifyAgeHandoff(args) {
  const team = requireName(args.team, "team");
  if (!args.bundle || !args["out-dir"]) {
    throw new Error("verify-age-handoff requires --bundle and --out-dir");
  }
  const text = await readFile(resolve(args.bundle), "utf8");
  const bundle = parseStrictJson(text);
  if (text.trim() !== canonicalJson(bundle)) {
    throw new Error("age handoff bundle must be RFC 8785 JCS without duplicate or noncanonical fields");
  }
  if (!bundle || bundle.format_version !== 1 || bundle.type !== "agmsg_age_v1_handoff" ||
      !Array.isArray(bundle.snapshots) || bundle.snapshots.length < 1 ||
      !Array.isArray(bundle.identities) ||
      Object.keys(bundle).sort().join(",") !== "format_version,identities,snapshots,type") {
    throw new Error("age handoff bundle is invalid");
  }
  const outputDirectory = resolve(args["out-dir"]);
  await mkdir(outputDirectory, { recursive: true, mode: 0o700 });
  const snapshotPaths = [];
  for (let index = 0; index < bundle.snapshots.length; index += 1) {
    const path = join(outputDirectory, `snapshot-${String(index).padStart(4, "0")}.json`);
    await writeFile(path, canonicalJson(bundle.snapshots[index]), { mode: 0o600, flag: "wx" });
    snapshotPaths.push(path);
  }
  const identityMappings = [];
  const seen = new Set();
  for (const entry of bundle.identities) {
    if (!entry || Object.keys(entry).sort().join(",") !== "identity,key_id" ||
        typeof entry.key_id !== "string" || !/^[a-z0-9][a-z0-9._-]{0,63}$/u.test(entry.key_id) ||
        typeof entry.identity !== "string" || seen.has(entry.key_id)) {
      throw new Error("age handoff identity is invalid");
    }
    seen.add(entry.key_id);
    const path = join(outputDirectory, `identity-${entry.key_id}.key`);
    await writeFile(path, `${entry.identity.trim()}\n`, { mode: 0o600, flag: "wx" });
    identityMappings.push({ key_id: entry.key_id, path });
  }
  const binding = await readConnectedBinding(team);
  const latest = bundle.snapshots.at(-1);
  const digest = ageSnapshotDigest(latest);
  const config = {
    format_version: 1,
    local_team: team,
    server_url: binding.endpoint,
    server_instance_id: binding.server_instance_id,
    remote_team_id: binding.remote_team_id,
    protocol_version: binding.protocol_version,
    cipher_profile: "age-v1",
    local_security_history: [{ local_security_revision: "0", effective_from_seq: "1",
      minimum_security_mode: "e2ee-required" }],
    age_v1: {
      epoch_snapshots: bundle.snapshots,
      checkpoint: { epoch_revision: latest.epoch_revision, snapshot_sha256: digest,
        writer_generation: latest.writer_generation, confirmed_at: new Date().toISOString() },
      identity_files: Object.fromEntries(identityMappings.map(({ key_id, path }) => [key_id, path])),
      age_version: "verification-only",
    },
  };
  validateAgeConfiguration(config);
  const expectedKeyIds = [...new Set(latest.history.map((epoch) => epoch.key_id))];
  if (expectedKeyIds.length !== identityMappings.length ||
      expectedKeyIds.some((keyId) => !seen.has(keyId))) {
    throw new Error("age handoff bundle does not contain every epoch identity exactly once");
  }
  validateConfiguredAgeIdentities(config);
  const result = {
    type: "age_handoff_verified",
    snapshot_sha256: digest,
    epoch_revision: latest.epoch_revision,
    first_key_id: bundle.snapshots[0].history[0].key_id,
    first_epoch: { key_id: bundle.snapshots[0].history[0].key_id,
      recipients: bundle.snapshots[0].history[0].recipients },
    snapshot_paths: snapshotPaths,
    identities: identityMappings,
  };
  if (!args.quiet) process.stdout.write(`${JSON.stringify(result)}\n`);
  return result;
}

// Puts `sourcePath`'s identity at `destination` only if nothing is there: the
// file is linked into place, which fails when the name exists, so two writers
// cannot both succeed with different keys. A name already held for the same key
// is left alone; held for a different key is an error and is never replaced.
export async function publishIdentityExclusive(destination, sourcePath) {
  const incoming = readNativeAgeIdentity(sourcePath);
  await mkdir(dirname(destination), { recursive: true, mode: 0o700 });
  const temporary = `${destination}.${process.pid}.${randomBytes(4).toString("hex")}.tmp`;
  await writeFile(temporary, `${(await readFile(sourcePath, "utf8")).trim()}\n`, { mode: 0o600, flag: "wx" });
  try {
    await link(temporary, destination);
  } catch (error) {
    if (error?.code !== "EEXIST") throw error;
    if (readNativeAgeIdentity(destination).recipient !== incoming.recipient) {
      throw new Error(`key id ${basename(destination, ".key")} is already held for a different key`);
    }
  } finally {
    await rm(temporary, { force: true });
  }
}

// Keeps this machine's copy of every epoch identity of a handed key bundle, in one operation that first verifies the bundle itself:
// the whole snapshot chain (each epoch linked to the one before it), each
// identity against its epoch's recipient manifest, and the chain's first epoch
// against the first epoch this team was set up with. Nothing is written unless
// all of that holds, and a file already held under a key id is never replaced by
// a different key. Starting the team's key record (the first epoch, on a team
// that has none) is `key.sh import`'s job and happens before this.
export async function installAgeHandoffIdentities(args) {
  const team = requireName(args.team, "team");
  if (!args.bundle) throw new Error("install-age-handoff-identities requires --bundle");
  const scratch = await mkdtemp(join(tmpdir(), "agmsg-handoff-install-"));
  try {
    await chmod(scratch, 0o700);
    // Everything below is decided from what this one verification read.
    const verified = await verifyAgeHandoff({ team, bundle: args.bundle, "out-dir": scratch, quiet: true });
    const bytes = await readBoundedAuthorityFile(
      teamConfigPath(team), MAX_CONNECTION_CONFIG_BYTES, false);
    const teamConfig = parseStrictJson(new TextDecoder("utf-8", { fatal: true }).decode(bytes));
    // The first epoch this team was set up with, which stays put when the
    // current epoch moves on.
    const anchor = teamConfig?.remote_key?.epochs?.[0];
    const first = verified.first_epoch;
    if (!anchor || anchor.key_id !== first.key_id ||
        !Array.isArray(first.recipients) || !first.recipients.includes(anchor.recipient)) {
      throw new Error("the bundle's first epoch is not the first epoch of this team");
    }
    for (const mapping of verified.identities) {
      await publishIdentityExclusive(replacementIdentityPath(team, mapping.key_id), mapping.path);
    }
  } finally {
    await rm(scratch, { recursive: true, force: true });
  }
}

export async function verifyAgeSnapshot(args) {
  const team = requireName(args.team, "team");
  if (!args["age-snapshot"]) throw new Error("age-snapshot is required");
  const snapshotPaths = Array.isArray(args["age-snapshot"]) ?
    args["age-snapshot"] : [args["age-snapshot"]];
  if (snapshotPaths.length < 1 || snapshotPaths.some((path) => typeof path !== "string"))
    throw new Error("verify-age-snapshot requires at least one age-snapshot");
  const snapshots = [];
  for (const path of snapshotPaths) {
    const snapshotText = await readFile(resolve(path), "utf8");
    const value = parseStrictJson(snapshotText);
    if (snapshotText.trim() !== canonicalJson(value))
      throw new Error("age snapshot must be RFC 8785 JCS without duplicate or noncanonical fields");
    snapshots.push(value);
  }
  const snapshot = snapshots.at(-1);
  const binding = await readConnectedBinding(team);
  const digest = ageSnapshotDigest(snapshot);
  const config = {
    format_version: 1,
    local_team: team,
    server_url: binding.endpoint,
    server_instance_id: binding.server_instance_id,
    remote_team_id: binding.remote_team_id,
    protocol_version: binding.protocol_version,
    cipher_profile: "age-v1",
    local_security_history: [{
      local_security_revision: "0",
      effective_from_seq: "1",
      minimum_security_mode: "e2ee-required",
    }],
    age_v1: {
      epoch_snapshots: snapshots,
      checkpoint: {
        epoch_revision: snapshot.epoch_revision,
        snapshot_sha256: digest,
        writer_generation: snapshot.writer_generation,
        confirmed_at: new Date().toISOString(),
      },
      identity_files: {},
      age_version: "verification-only",
    },
  };
  validateAgeConfiguration(config);
  const epoch = snapshot.history.at(-1);
  if (epoch.recipients.length !== 1) {
    throw new Error("unlock requires an epoch with exactly one handed recipient");
  }
  // Compare before unlock writes anything. Confirmation timestamps and file
  // mtimes are not new key material; a missing identity or a new snapshot is.
  let keyMaterialChanged = true;
  if (process.env.AGMSG_SYNC_STORAGE_DIR) {
    try {
      const previous = await readStoredSyncConfig(team);
      if (previous.cipher_profile === "age-v1" &&
          ageSnapshotDigest(ageSnapshotChain(previous.age_v1).at(-1)) === digest &&
          snapshot.history.every(entry => previous.age_v1.identity_files?.[entry.key_id])) {
        validateAgeConfiguration(previous);
        validateConfiguredAgeIdentities(previous);
        keyMaterialChanged = false;
      }
    } catch {
      // This is a restart hint, never an extra condition on importing a key.
      // The normal verification/configure path still decides what can be installed.
    }
  }
  const result = {
    type: "age_snapshot_verified",
    key_material_changed: keyMaterialChanged,
    epoch_revision: snapshot.epoch_revision,
    snapshot_sha256: digest,
    key_id: epoch.key_id,
    recipient: epoch.recipients[0],
  };
  process.stdout.write(`${JSON.stringify(result)}\n`);
  return result;
}

function ageSnapshotChain(age) {
  if (Array.isArray(age?.epoch_snapshots)) return age.epoch_snapshots;
  return age?.epoch_snapshot ? [age.epoch_snapshot] : [];
}

function validateLocalSecurityHistory(history) {
  if (!Array.isArray(history) || history.length < 1 || history.length > 4096) {
    throw new Error("local security history is invalid");
  }
  let priorRevision = -1n;
  let priorBoundary = 0n;
  for (const entry of history) {
    const revision = BigInt(sequence(entry.local_security_revision, "local security revision"));
    const boundary = BigInt(sequence(entry.effective_from_seq, "local security boundary"));
    if (revision <= priorRevision || boundary <= priorBoundary ||
        !["plaintext-allowed", "e2ee-required"].includes(entry.minimum_security_mode)) {
      throw new Error("local security history is not canonical");
    }
    priorRevision = revision;
    priorBoundary = boundary;
  }
  if (history[0].effective_from_seq !== "1") throw new Error("local security history must begin at 1");
}

export function validateAgeConfiguration(config) {
  const age = config.age_v1;
  const ageSnapshots = ageSnapshotChain(age);
  const latestAgeSnapshot = ageSnapshots.at(-1);
  const checkpoint = age?.checkpoint;
  if (!age || ageSnapshots.length < 1 || ageSnapshots.length > 4096 || !checkpoint ||
      !age.identity_files || typeof age.identity_files !== "object" || Array.isArray(age.identity_files) ||
      Object.entries(age.identity_files).some(([keyId, path]) =>
        !/^[a-z0-9][a-z0-9._-]{0,63}$/u.test(keyId) || typeof path !== "string" || path.length < 1) ||
      typeof age.age_version !== "string" || age.age_version.length < 1) {
    throw new Error("age-v1 configuration is invalid");
  }
  let previousAgeSnapshot;
  let previousGeneration = -1n;
  const recipientManifests = new Map();
  for (let ageSnapshotIndex = 0;
    ageSnapshotIndex < ageSnapshots.length;
    ageSnapshotIndex += 1) {
    const ageSnapshot = ageSnapshots[ageSnapshotIndex];
    if (!ageSnapshot || ageSnapshot.profile !== "age-v1" ||
        ageSnapshot.server_instance_id !== config.server_instance_id ||
        ageSnapshot.team_id !== config.remote_team_id ||
        !Array.isArray(ageSnapshot.authorized_writers) ||
        ageSnapshot.authorized_writers.length < 1 ||
        new Set(ageSnapshot.authorized_writers).size !== ageSnapshot.authorized_writers.length ||
        ageSnapshot.authorized_writers.some((writer) =>
          typeof writer !== "string" || writer.length < 1) ||
        !Array.isArray(ageSnapshot.history) || ageSnapshot.history.length < 1 ||
        ageSnapshot.history.length > 4096) {
      throw new Error("age epoch snapshot is invalid");
    }
    const ageSnapshotRevision = BigInt(
      sequence(ageSnapshot.epoch_revision, "epoch_revision"));
    const writerGeneration = BigInt(sequence(ageSnapshot.writer_generation, "writer_generation"));
    if (ageSnapshotRevision !== BigInt(ageSnapshotIndex)) {
      throw new Error("age epoch snapshot chain has a missing revision");
    }
    if (writerGeneration <= previousGeneration) {
      throw new Error("age epoch snapshot writer generation is not strictly increasing");
    }
    const expectedPrevious = previousAgeSnapshot ? ageSnapshotDigest(previousAgeSnapshot) : null;
    if (ageSnapshot.previous_snapshot_sha256 !== expectedPrevious) {
      throw new Error("age epoch snapshot hash chain is broken");
    }
    let priorRevision = -1n;
    let priorBoundary = 0n;
    for (let historyIndex = 0; historyIndex < ageSnapshot.history.length; historyIndex += 1) {
      const entry = ageSnapshot.history[historyIndex];
      const revision = BigInt(sequence(entry.epoch_revision, "epoch history revision"));
      const boundary = BigInt(sequence(entry.effective_from_seq, "epoch history boundary"));
      if (revision !== BigInt(historyIndex) || boundary <= priorBoundary ||
          entry.cipher !== "age-v1" ||
          typeof entry.key_id !== "string" || !/^[a-z0-9][a-z0-9._-]{0,63}$/u.test(entry.key_id) ||
          !Array.isArray(entry.recipients) || entry.recipients.length < 1 ||
          entry.recipients.length > 256 ||
          new Set(entry.recipients).size !== entry.recipients.length ||
          entry.recipients.some((recipient) =>
            typeof recipient !== "string" || !/^age1[0-9a-z]{58}$/u.test(recipient))) {
        throw new Error("age epoch history is not canonical");
      }
      const manifest = canonicalJson(entry.recipients);
      const existingManifest = recipientManifests.get(entry.key_id);
      if (existingManifest !== undefined && existingManifest !== manifest) {
        throw new Error("age key_id is bound to conflicting recipient manifests");
      }
      recipientManifests.set(entry.key_id, manifest);
      priorRevision = revision;
      priorBoundary = boundary;
    }
    if (ageSnapshot.history[0].effective_from_seq !== "1" ||
        priorRevision !== ageSnapshotRevision ||
        (previousAgeSnapshot &&
          canonicalJson(ageSnapshot.history.slice(0, -1)) !==
            canonicalJson(previousAgeSnapshot.history))) {
      throw new Error("age epoch snapshot does not contain the complete immutable history");
    }
    previousAgeSnapshot = ageSnapshot;
    previousGeneration = writerGeneration;
  }
  const digest = ageSnapshotDigest(latestAgeSnapshot);
  if (checkpoint.epoch_revision !== latestAgeSnapshot.epoch_revision ||
      checkpoint.snapshot_sha256 !== digest ||
      checkpoint.writer_generation !== latestAgeSnapshot.writer_generation ||
      typeof checkpoint.confirmed_at !== "string" || Number.isNaN(Date.parse(checkpoint.confirmed_at))) {
    throw new Error("age epoch checkpoint does not match the epoch snapshot");
  }
  return digest;
}

export function validateConfiguredAgeIdentities(config) {
  const latestAgeSnapshot = ageSnapshotChain(config.age_v1).at(-1);
  for (const [keyId, path] of Object.entries(config.age_v1.identity_files)) {
    const identity = readNativeAgeIdentity(path);
    const matchingEpochs = latestAgeSnapshot.history.filter((entry) => entry.key_id === keyId);
    if (matchingEpochs.length < 1 || matchingEpochs.some((entry) => !entry.recipients.includes(identity.recipient))) {
      throw new Error(`age identity for ${keyId} does not match its recipient manifest`);
    }
  }
}

function checkpointRecord(config, confirmation) {
  return {
    format_version: 1,
    profile: "age-v1",
    server_instance_id: config.server_instance_id,
    team_id: config.remote_team_id,
    protocol_version: config.protocol_version,
    epoch_revision: config.age_v1.checkpoint.epoch_revision,
    snapshot_sha256: config.age_v1.checkpoint.snapshot_sha256,
    writer_generation: config.age_v1.checkpoint.writer_generation,
    confirmation: { method: confirmation, confirmed_at: config.age_v1.checkpoint.confirmed_at },
  };
}

function compareRetainedCheckpoint(config, retained) {
  const proposed = checkpointRecord(config, retained.confirmation?.method);
  if (retained.format_version !== 1 || retained.profile !== "age-v1" ||
      retained.server_instance_id !== proposed.server_instance_id || retained.team_id !== proposed.team_id ||
      retained.protocol_version !== proposed.protocol_version ||
      typeof retained.snapshot_sha256 !== "string" ||
      !/^[0-9a-f]{64}$/u.test(retained.snapshot_sha256) ||
      retained.confirmation?.method !== "operator-live" ||
      typeof retained.confirmation.confirmed_at !== "string" ||
      Number.isNaN(Date.parse(retained.confirmation.confirmed_at))) {
    throw new Error("retained age checkpoint is invalid");
  }
  const retainedRevision = BigInt(sequence(retained.epoch_revision, "retained epoch revision"));
  const proposedRevision = BigInt(sequence(proposed.epoch_revision, "proposed epoch revision"));
  const retainedGeneration = BigInt(sequence(retained.writer_generation, "retained writer generation"));
  const proposedGeneration = BigInt(sequence(proposed.writer_generation, "proposed writer generation"));
  const retainedAgeSnapshot = ageSnapshotChain(config.age_v1)
    .find((ageSnapshot) => ageSnapshot.epoch_revision === retained.epoch_revision);
  if (proposedRevision < retainedRevision || proposedGeneration < retainedGeneration ||
      !retainedAgeSnapshot ||
      ageSnapshotDigest(retainedAgeSnapshot) !== retained.snapshot_sha256 ||
      retainedAgeSnapshot.writer_generation !== retained.writer_generation) {
    throw new Error("age checkpoint rollback or same-revision conflict detected");
  }
  if (proposedRevision === retainedRevision &&
      (proposed.snapshot_sha256 !== retained.snapshot_sha256 ||
       proposedGeneration !== retainedGeneration)) {
    throw new Error("age checkpoint rollback or same-revision conflict detected");
  }
  return proposedRevision === retainedRevision ? "same" : "advance";
}

async function readRetainedCheckpointFile(path) {
  const metadata = await lstat(path);
  const checkpointFault = authorityFileError(
    "retained age checkpoint", path, metadata, { privateFile: true });
  if (checkpointFault) throw checkpointFault;
  const records = parseStrictJsonl(await readFile(path, "utf8"));
  if (records.length < 1 || records.length > 4096) {
    throw new Error("retained age checkpoint history is invalid");
  }
  return records;
}

export async function retainAgeCheckpoint(config, confirmation) {
  const path = ageTrustPath(config);
  let records;
  try {
    records = await readRetainedCheckpointFile(path);
  } catch (error) {
    if (error?.code !== "ENOENT") throw error;
  }
  if (confirmation !== "operator-live") {
    throw new Error("age checkpoint import requires --age-confirmation operator-live");
  }
  if (records) {
    let current;
    for (const retained of records) {
      const relation = compareRetainedCheckpoint(config, retained);
      if (relation === "same") current = retained;
    }
    if (current) return current;
    if (records.length >= 4096) {
      throw new Error("retained age checkpoint history reached the 4096 entry limit");
    }
    const retained = checkpointRecord(config, confirmation);
    const handle = await open(path, "a", 0o600);
    try {
      await handle.writeFile(`${JSON.stringify(retained)}\n`, "utf8");
      await handle.sync();
    } finally {
      await handle.close();
    }
    return retained;
  }
  const retained = checkpointRecord(config, confirmation);
  await mkdir(dirname(path), { recursive: true, mode: 0o700 });
  const trustDirectory = dirname(path);
  const directoryMetadata = await lstat(trustDirectory);
  // Not in the report that prompted this, and the same shape as the two above:
  // on win32 "private" is the half that was never checked, so it was the half
  // the message must not lead with. Fixing the other two and leaving this one
  // would have reproduced the defect from here.
  if (!directoryMetadata.isDirectory()) {
    throw new Error(`AGMSG_SYNC_TRUST_DIR must be a directory: ${trustDirectory}`);
  }
  if (process.platform !== "win32" && (directoryMetadata.mode & 0o077) !== 0) {
    throw new Error(
      `AGMSG_SYNC_TRUST_DIR must not be readable or writable by group or others: ${trustDirectory}`);
  }
  try {
    const handle = await open(path, "wx", 0o600);
    try {
      await handle.writeFile(`${JSON.stringify(retained)}\n`, "utf8");
      await handle.sync();
    } finally {
      await handle.close();
    }
    if (process.platform !== "win32") {
      const directoryHandle = await open(dirname(path), "r");
      try {
        await directoryHandle.sync();
      } finally {
        await directoryHandle.close();
      }
    }
    return retained;
  } catch (error) {
    if (error?.code !== "EEXIST") throw error;
    return retainAgeCheckpoint(config, confirmation);
  }
}

export async function validateRetainedAgeCheckpoint(config) {
  const records = await readRetainedCheckpointFile(ageTrustPath(config));
  let retained;
  for (const record of records) {
    if (compareRetainedCheckpoint(config, record) === "same") retained = record;
  }
  if (!retained) {
    throw new Error("sync config is behind the retained age checkpoint");
  }
  if (retained.confirmation.confirmed_at !== config.age_v1.checkpoint.confirmed_at) {
    throw new Error("sync config does not match the retained age checkpoint confirmation");
  }
}

// An ALB-style fixed response for an unknown path answers JSON 404 but, being
// fixed at the load balancer, cannot set a per-route header -- so a 404 with
// no agmsg-protocol-version header at all names an address that does not serve
// this route, not a server speaking a different protocol back. Any other
// status with no header, or any status with the wrong header value, is still
// the real mismatch.
function notFoundNoProtocolError(url) {
  // A 1.9 agmsg cloud address carries its secret in the path (/t/<secret>/...): never in a message.
  const shown = String(url).replace(/\/t\/[^/?#]+/u, "/t/<hidden>");
  const error = new Error(`${shown} does not serve this route (HTTP 404, no agmsg-protocol-version header)`);
  error.httpStatus = 404;
  error.status = 404;
  error.notFoundNoProtocol = true;
  return error;
}

function endpoint(base, path) {
  const root = new URL(base);
  if (root.username || root.password || root.search || root.hash) {
    throw new Error("server URL must not contain credentials, query, or fragment");
  }
  const prefix = root.pathname.replace(/\/$/, "");
  const separator = path.indexOf("?");
  const pathname = separator === -1 ? path : path.slice(0, separator);
  const query = separator === -1 ? "" : path.slice(separator + 1);
  root.pathname = `${prefix}${pathname}`;
  root.search = query;
  return root;
}

// Raw HTTP never selects a content decoder. Reject an encoded response in
// the headers callback, before attaching any body consumer. fetch cannot do
// this: its decoder can receive bytes before its response promise resolves.
// A bound on one `once` round trip, enforced where a round trip waits on the
// network: past the deadline the request in flight is aborted and no new one
// starts, so the round trip ends at its next network call. A running storage or
// roster driver is never cut: it finishes, which is why the round trip can end a
// little after its bound but never leaves a driver (and its locks) behind.
const roundTrip = { controller: null, expired: false, reason: "", timer: null, deadlineAt: null };
export function roundTripExpired() { return roundTrip.expired; }
// Milliseconds left of a bounded round trip, or null when it has no bound.
export function roundTripMsLeft() { return roundTrip.deadlineAt === null ? null : roundTrip.deadlineAt - Date.now(); }
export function startRoundTripDeadline(seconds) {
  roundTrip.controller = new AbortController();
  roundTrip.expired = false; roundTrip.reason = "";
  roundTrip.deadlineAt = seconds === null ? null : Date.now() + seconds * 1000;
  if (seconds !== null) {
    roundTrip.timer = setTimeout(() => expireRoundTrip(`the round trip timed out after ${seconds} s (bound ${seconds} s)`), seconds * 1000);
  }
}
export function expireRoundTrip(reason) {
  if (!roundTrip.controller || roundTrip.expired) return;
  roundTrip.expired = true; roundTrip.reason = reason;
  roundTrip.controller.abort(new Error(reason));
}
export function stopRoundTripDeadline() {
  if (roundTrip.timer) clearTimeout(roundTrip.timer);
  roundTrip.timer = null; roundTrip.controller = null; roundTrip.deadlineAt = null;
}
function withRoundTrip(signal) {
  if (!roundTrip.controller) return signal;
  if (roundTrip.expired) throw Object.assign(new Error(roundTrip.reason), { code: "round-trip-deadline" });
  return AbortSignal.any([signal, roundTrip.controller.signal]);
}

// ---- the proxy named by the environment ------------------------------------
//
// The data plane keeps node:https/node:http, so an encoded response is refused
// before anything is decoded (fetch would feed a decoder what had already
// arrived). Node's own https client does not take HTTPS_PROXY, so the proxy is
// applied here, by the same rules the global fetch applies when
// NODE_USE_ENV_PROXY is set: HTTPS_PROXY/https_proxy for https targets,
// HTTP_PROXY/http_proxy for http targets, NO_PROXY/no_proxy to bypass. An https
// target is reached by a CONNECT tunnel we open ourselves; an http target is
// sent to the proxy as an absolute-URI request.
//
// Exactly which rules (measured against Node 24's fetch, which the token module
// uses): only when NODE_USE_ENV_PROXY is 1/true; https targets read
// https_proxy, then HTTPS_PROXY; http targets read http_proxy, then HTTP_PROXY
// (the lower-case name wins, as in fetch); ALL_PROXY is not read by either;
// NO_PROXY/no_proxy is read as a comma or space list of `*`, `host`, `.suffix`,
// `*.suffix`, and any of those with `:port`, including a bracketed or bare
// IPv6 address. Where fetch rejects an unusable value by ending the process at
// start, the data plane stops the request with an error that names the
// variable (never its value). A proxy address is http:// or https:// (no
// scheme means http://).
function envValue(...names) {
  for (const name of names) {
    const value = process.env[name];
    if (value !== undefined && value !== "") return { name, value };
  }
  return null;
}

function bareHost(hostname) { return hostname.toLowerCase().replace(/^\[|\]$/gu, ""); }
function authorityOf(hostname, port) {
  const host = bareHost(hostname);
  return `${host.includes(":") ? `[${host}]` : host}:${port}`;
}

function bypassesProxy(target) {
  const found = envValue("NO_PROXY", "no_proxy");
  if (found === null) return false;
  const port = target.port || (target.protocol === "https:" ? "443" : "80");
  const host = bareHost(target.hostname);
  for (const raw of found.value.toLowerCase().split(/[,\s]+/u)) {
    if (raw === "") continue;
    if (raw === "*") return true;
    let entry = raw; let entryPort;
    const bracketed = /^\[([^\]]*)\](?::(\d+))?$/u.exec(raw);
    if (bracketed) { entry = bracketed[1]; entryPort = bracketed[2]; }
    else if ((raw.match(/:/gu) ?? []).length === 1) { [entry, entryPort] = raw.split(":"); }
    if (entryPort !== undefined && entryPort !== "" && entryPort !== port) continue;
    entry = entry.replace(/^\*?\./u, "");
    if (entry !== "" && (host === entry || host.endsWith(`.${entry}`))) return true;
  }
  return false;
}

export function proxyFor(target) {
  if (!["1", "true"].includes(process.env.NODE_USE_ENV_PROXY ?? "")) return null;
  const found = target.protocol === "https:"
    ? envValue("https_proxy", "HTTPS_PROXY") : envValue("http_proxy", "HTTP_PROXY");
  if (found === null || bypassesProxy(target)) return null;
  let proxy = null;
  try {
    proxy = new URL(found.value.includes("://") ? found.value : `http://${found.value}`);
  } catch { /* named below */ }
  if (proxy !== null) {
    // Decode the credentials here, once, so a malformed %-escape is a named
    // configuration error now and can never throw from a socket callback later.
    try { decodeURIComponent(proxy.username); decodeURIComponent(proxy.password); } catch { proxy = null; }
  }
  if (proxy === null || !["http:", "https:"].includes(proxy.protocol) || proxy.hostname === "") {
    throw Object.assign(new Error(
      `${found.name} is not a usable proxy address (use http://host:port or https://host:port); ` +
      "the request was not sent, and nothing was sent directly instead"), { code: "ERR_PROXY_CONFIG" });
  }
  return proxy;
}

function proxyAuthorization(proxy) {
  if (proxy.username === "" && proxy.password === "") return {};
  const credentials = `${decodeURIComponent(proxy.username)}:${decodeURIComponent(proxy.password)}`;
  return { "Proxy-Authorization": `Basic ${Buffer.from(credentials).toString("base64")}` };
}

function tunnelRefusal(target, proxy, why, status) {
  const answer = status === undefined ? why : `proxy answered ${status}`;
  return Object.assign(new Error(
    `Failed to establish tunnel to ${authorityOf(target.hostname, target.port || 443)} via ${proxy.host}: ${answer}`),
    { code: "ERR_PROXY_TUNNEL", proxyStatus: status });
}

// Opens the CONNECT tunnel and calls back with the TLS-ready raw socket, or
// with an ERR_PROXY_TUNNEL error that says what the proxy answered.
function openTunnel(target, proxy, signal, callback) {
  const port = Number(proxy.port || (proxy.protocol === "https:" ? 443 : 80));
  const host = bareHost(proxy.hostname);
  const socket = proxy.protocol === "https:"
    ? tls.connect({ host, port, servername: net.isIP(host) ? undefined : host })
    : net.connect({ host, port });
  let settled = false;
  const finish = (error, value) => {
    if (settled) return;
    settled = true;
    signal?.removeEventListener("abort", onAbort);
    socket.removeListener("data", onData);
    socket.removeListener("error", onError);
    socket.removeListener("close", onClose);
    if (error) socket.destroy();
    callback(error, value);
  };
  const onAbort = () => finish(signal.reason ?? new Error("aborted"));
  const onError = (error) => finish(tunnelRefusal(target, proxy, error.code ?? error.message));
  const onClose = () => finish(tunnelRefusal(target, proxy, "the proxy closed the connection"));
  let received = Buffer.alloc(0);
  const onData = (chunk) => {
    received = Buffer.concat([received, chunk]);
    const end = received.indexOf("\r\n\r\n");
    if (end === -1) {
      if (received.length > 16 * 1024) finish(tunnelRefusal(target, proxy, "the proxy's answer was too long"));
      return;
    }
    const status = Number(/^HTTP\/\d(?:\.\d)? (\d{3})/u.exec(received.subarray(0, end).toString("latin1"))?.[1]);
    if (!(status >= 200 && status < 300)) { finish(tunnelRefusal(target, proxy, "no valid answer", status || undefined)); return; }
    const rest = received.subarray(end + 4);
    if (rest.length) socket.unshift(rest);
    finish(null, socket);
  };
  signal?.addEventListener("abort", onAbort, { once: true });
  socket.on("data", onData);
  socket.once("error", onError);
  socket.once("close", onClose);
  socket.once(proxy.protocol === "https:" ? "secureConnect" : "connect", () => {
    const authority = authorityOf(target.hostname, target.port || 443);
    const lines = [`CONNECT ${authority} HTTP/1.1`, `Host: ${authority}`];
    for (const [name, value] of Object.entries(proxyAuthorization(proxy))) lines.push(`${name}: ${value}`);
    socket.write(`${lines.join("\r\n")}\r\n\r\n`);
  });
}

// TLS to the target runs over a plain Duplex around the tunnel socket, not over the tunnel socket
// itself. Node 22.24 / 24.24 fail a request with "socket hang up" when the socket it is assigned is
// not still connecting and has bytes waiting in the OS buffer (their check for data on a reused
// socket asks the handle to peek at the file descriptor); a tunnel socket is already connected, so
// the first bytes of the target's handshake were enough. The TLS socket over a Duplex has Node's
// JS stream wrapper as its handle, which has no descriptor to peek at, and is otherwise the same.
function duplexAround(socket) {
  let ended = false;
  const bridge = new Duplex({
    read() { socket.resume(); },
    write(chunk, _encoding, callback) { socket.write(chunk, callback); },
    final(callback) { if (socket.destroyed) callback(); else socket.end(callback); },
    destroy(error, callback) { socket.destroy(); callback(error); },
  });
  socket.on("data", (chunk) => { if (!bridge.push(chunk)) socket.pause(); });
  socket.on("end", () => { ended = true; bridge.push(null); });
  socket.on("error", (error) => bridge.destroy(error));
  // A socket that ended cleanly closes at once, while the reader may not have taken what the bridge
  // still holds: only a close without an end cuts the bridge; after an end it finishes by itself
  // once its last chunk is read, as a net.Socket does.
  socket.on("close", () => { if (!ended) bridge.destroy(); });
  return bridge;
}

class TunnelAgent extends https.Agent {
  constructor(proxy, signal) { super({ keepAlive: false }); this.proxy = proxy; this.signal = signal; }
  createConnection(options, callback) {
    const target = new URL(`https://${authorityOf(options.host, options.port)}/`);
    openTunnel(target, this.proxy, this.signal, (error, socket) => {
      if (error) { callback(error); return; }
      const secure = tls.connect({ ...options, socket: duplexAround(socket), servername: options.servername ?? (net.isIP(bareHost(options.host)) ? undefined : bareHost(options.host)) });
      secure.once("error", () => {});
      callback(null, secure);
    });
  }
}

export function requestIdentity(url, init = {}) {
  const target = new URL(url);
  const signal = withRoundTrip(init.signal ?? AbortSignal.timeout(15_000));
  const headers = { ...init.headers };
  for (const name of Object.keys(headers)) {
    if (name.toLowerCase() === "accept-encoding") delete headers[name];
  }
  headers["Accept-Encoding"] = "identity";
  return new Promise((resolveResponse, rejectResponse) => {
    const proxy = proxyFor(target);
    // An http target sent to an https proxy is an https request to the proxy.
    const transport = (proxy !== null && target.protocol === "http:" ? proxy.protocol : target.protocol) === "https:" ? https : http;
    // An https target goes through our own CONNECT tunnel; an http target is
    // sent to the proxy as an absolute-URI request.
    let destination = target;
    const options = { method: init.method ?? "GET", headers, signal };
    if (proxy !== null && target.protocol === "https:") options.agent = new TunnelAgent(proxy, signal);
    // `freshConnection`: never hand this request to a pooled, possibly-idle connection. The
    // default Node agent keeps a connection open and will reuse it even after a middlebox has
    // silently aged its own mapping out from under it — the reuse looks healthy right up until
    // this request writes on it and the write comes back ECONNRESET. A write always asks for this;
    // a retry of anything, read or write, asks for it too, so the retry never lands on the same
    // stale connection that just failed.
    else if (init.freshConnection) options.agent = false;
    if (proxy !== null && target.protocol === "http:") {
      destination = new URL(proxy.origin);
      options.path = target.href;
      options.headers = { ...headers, Host: target.host, ...proxyAuthorization(proxy) };
    }
    // Tracks the one fact the retry decision actually needs: did this request's bytes reach the
    // wire. `finish` fires only once the request (headers and body) has been fully handed to the
    // underlying socket, which needs a completed connection/handshake/tunnel first -- so a failure
    // before `finish` means the server never saw any of it, whatever the error's code says.
    let sentToWire = false;
    // The stage a failure is reported at, named for the log and never carrying an address:
    // connecting -> (proxy tunnel) -> TLS -> request sent -> answer begun. `tcpConnected` and
    // `handshakeDone` come from the socket itself, not from guessing at timing.
    let tcpConnected = false;
    let handshakeDone = target.protocol !== "https:"; // no separate TLS stage for a plain http target
    let answerBegun = false;
    const stageReached = () => {
      if (answerBegun) return "answer begun";
      if (sentToWire) return "request sent";
      if (proxy !== null && !tcpConnected) return "proxy tunnel";
      if (tcpConnected && !handshakeDone) return "TLS";
      return "connecting";
    };
    // `finish` proves the request was handed to the wire, but a cut can in principle be noticed
    // before `finish` fires even though the connection carried every byte already -- Node gives no
    // guarantee the two orderings cannot interleave. So an unmarked write is treated as possibly
    // sent as soon as the connection itself is ready (TLS done for an https target, TCP connected
    // otherwise), not only once `finish` confirms it: when in doubt, it counts as sent.
    const possiblySent = () => sentToWire || (tcpConnected && handshakeDone);
    const request = transport.request(destination, options, (response) => {
      answerBegun = true;
      const encoding = response.headers["content-encoding"];
      if (encoding !== undefined && String(encoding).trim().toLowerCase() !== "identity") {
        response.destroy();
        rejectResponse(new Error("response Content-Encoding is not identity; encoded responses are refused"));
        return;
      }
      if (response.statusCode >= 300 && response.statusCode < 400) {
        response.destroy();
        rejectResponse(new Error(`HTTP ${response.statusCode} redirect is not allowed`));
        return;
      }
      // Leave accepted bodies paused until the caller asks for text/JSON.
      // A header/protocol refusal can discard the response without buffering it.
      response.once("error", () => {});
      let text;
      const readText = () => text ??= (async () => {
        const chunks = [];
        try {
          for await (const chunk of response) chunks.push(chunk);
        } catch (error) { throw signal.aborted ? signal.reason : error; }
        return new TextDecoder().decode(Buffer.concat(chunks));
      })();
      resolveResponse({
        status: response.statusCode,
        ok: response.statusCode >= 200 && response.statusCode < 300,
        headers: { get(name) {
          const value = response.headers[name.toLowerCase()];
          return Array.isArray(value) ? value.join(", ") : value ?? null;
        } },
        text: readText,
        json: async () => JSON.parse(await readText()),
        discard: () => response.destroy(),
      });
    });
    request.once("finish", () => { sentToWire = true; });
    request.once("socket", (socket) => {
      if (proxy !== null && target.protocol === "https:") {
        // A CONNECT tunnel, not a plain forward: by the time TunnelAgent hands this socket back,
        // the tunnel's own TCP connect and the CONNECT request/response already succeeded -- but
        // it hands the socket back right after calling tls.connect() against the real target, not
        // after that handshake finishes. A cut during it must still read as "TLS", so wait for
        // secureConnect here too, exactly as the no-proxy https case does below.
        tcpConnected = true;
        socket.once("secureConnect", () => { handshakeDone = true; });
        return;
      }
      // A plain http target through a proxy is a direct forward, not a tunnel: this socket is an
      // ordinary connection attempt (to the proxy), not yet connected -- a dead proxy must still
      // read as "never connected", the same as the no-proxy case.
      socket.once("connect", () => { tcpConnected = true; });
      if (target.protocol === "https:") socket.once("secureConnect", () => { handshakeDone = true; });
    });
    // Preserve fetch's public transport-error shape while retaining the native
    // diagnosis in cause for sync status and TLS troubleshooting (#726/#744). `stage` and
    // `proxyStatus` are carried through so a retrying caller can tell a real refusal (the proxy
    // answered, just not with 2xx) from a cut (no answer at all), and can log where this attempt
    // got to without ever naming a host.
    request.once("error", (error) => rejectResponse(Object.assign(signal.aborted
      ? signal.reason : error?.code === "ERR_PROXY_TUNNEL"
        ? Object.assign(new TypeError(`fetch failed: the proxy refused to open a tunnel${error.proxyStatus ? ` (proxy answered ${error.proxyStatus})` : ""}`, { cause: error }), { code: "ERR_PROXY_TUNNEL", proxyStatus: error.proxyStatus })
        : new TypeError("fetch failed", { cause: error }), { sentBeforeFailure: possiblySent(), stage: stageReached() })));
    try { request.end(init.body); } catch (error) {
      request.destroy();
      rejectResponse(Object.assign(error, { sentBeforeFailure: possiblySent(), stage: stageReached() }));
    }
  });
}

export async function request(config, path, init = {}) {
  return send(config, path, init);
}

// An authenticated read whose answer has no team binding (the account key, a team's device list).
export async function requestUnbound(config, path, init = {}) {
  return send(config, path, { ...init, unbound: true });
}

// The pull routes take the same credential as every other route on a server
// that issues one; on a server that does not (the open profile) there is no
// device for it and nothing is sent.
export async function requestPublic(config, path, init = {}) {
  return send(config, path, init);
}

// Stated stops from the token exchange. A refusal after the signature verified
// says why, so the engine can tell "approve this machine again" from "removed".
const AUTH_STOP = {
  device_revoked: "this machine was removed from the account; it will not sync again until it is approved again",
  device_expired: "this machine's approval expired from disuse; run `remote.sh reapprove <team>` to approve it again",
  device_replaced: "this machine was signed in again elsewhere or reinstalled; this copy no longer syncs. If this copy should be the machine, run `remote.sh reapprove <team>`",
  grant_missing: "this machine is not approved for this team; run `remote.sh reapprove <team>`",
  audience_mismatch: "the server answers to a different origin than the one this machine signed for",
  unauthenticated: "the server did not accept this machine's credential; run `remote.sh reapprove <team>`",
};

async function bearerFor(serverUrl, opts = {}) {
  const installDir = process.env.AGMSG_SYNC_CONNECTION_DIR ?? process.env.SKILL_DIR;
  if (!installDir) return {};
  let result;
  try {
    result = await tokenFor(serverUrl, installDir, opts);
  } catch (caught) {
    // A key or storage failure is a stop with its reason. It never falls back
    // to sending the request without a credential: only an install that holds
    // no device for this server (device_unapproved) talks to it unauthenticated.
    const error = new Error(
      "this machine's device key or token file could not be used" +
      `${caught && typeof caught.code === "string" ? ` (${caught.code})` : ""}; ` +
      "nothing was sent. Check the files under run/device, or approve this machine again with `remote.sh reapprove <team>`.");
    error.code = "device_key_unusable";
    error.authStop = true;
    error.retryable = false;
    throw error;
  }
  if (result.status === "device_unapproved") return {};
  if (result.status !== "ok") {
    const error = new Error(AUTH_STOP[result.status] ?? `could not get an access token (${result.status})`);
    error.code = result.status;
    error.authStop = Object.hasOwn(AUTH_STOP, result.status);
    error.retryable = !error.authStop;
    if (result.status === "rate_limited") {
      // The token exchange was answered with a 429: a wait, not a stop. Carried like any 429 so the
      // loop waits what the server asked and says so in status.
      error.status = 429;
      error.retryAfterS = result.retry_after_s ?? null;
    }
    throw error;
  }
  const cache = JSON.parse(readFileSync(result.file, "utf8"));
  return { Authorization: `Bearer ${cache.access_token}` };
}

// A connection cut before an answer (ECONNRESET, ERR_PROXY_TUNNEL, or any other network-level
// failure the server's own protocol never spoke to) is sent again, up to twice, always on a fresh
// connection -- never the one that just failed, kept-alive or not. Before the request left (no
// `finish` on the wire): any method may repeat, because nothing can have reached the server yet.
// After it left: only a write the caller has marked `safeToRepeat` (the server itself treats a
// repeat as a no-op, e.g. POST /v1/messages answering a resent id with `disposition: "duplicate"`)
// is repeated; an unmarked write is left exactly as it failed, because we cannot tell whether the
// server already acted on it.
export const RETRY_WAITS_MS = [500, 2000];
let retryWaitsMs = RETRY_WAITS_MS;
export function setRetryWaitsForTest(waitsMs) { retryWaitsMs = waitsMs; }

function connectionLevelFailure(error) {
  if (error?.status !== undefined) return false;
  const code = causeOf(error).code ?? error?.code;
  // A proxy that ANSWERED -- 407, 403, any status the CONNECT line carried -- has refused the
  // tunnel; that is a decision, not a cut, and repeating it asks the same question again for the
  // same answer. Only a tunnel that ended with no answer at all (closed, timed out, malformed) is
  // a cut.
  if (code === "ERR_PROXY_TUNNEL") return error.proxyStatus === undefined;
  return code === "ECONNRESET" || code === "ECONNREFUSED" || code === "ETIMEDOUT" || code === "EPIPE";
}

// True for an error that the round's own bound produced: the bound has expired, the server gave no
// answer (no HTTP status), and the error is the deadline's own (the code a request refuses to start
// with, or the very error the bound aborted the request with). A proxy that answered, a refused
// certificate, a binding, validation or storage error is none of these: it is a decision.
function cutByTheBound(error) {
  if (error?.status !== undefined || error?.httpStatus !== undefined) return false;
  // A driver call refused at the round trip's own deadline (nothing started, no store held).
  if (error?.roundTripBoundRefusal === true && error?.code === "storage-busy" && roundTrip.controller !== null) return true;
  return roundTrip.expired &&
    (error?.code === "round-trip-deadline" || (roundTrip.reason !== "" && error?.message === roundTrip.reason));
}

// `roundTripExpired()` alone reads stale once a round has stopped (`stopRoundTripDeadline` clears
// the controller, not the flag, since production always starts a new round before its next
// `send()`) -- this also requires a round to be live right now, so it never reads a finished
// round's leftover state as the current one's.
function roundInProgressAndExpired() { return roundTrip.controller !== null && roundTrip.expired; }

// Waits out a retry delay, but never past the round's own bound (`send`/`inbox --bound`): if the
// round trip deadline fires while this attempt is merely sleeping, the wait ends right there
// instead of running the delay out and then failing on the next request anyway.
function waitForRetry(ms) {
  return new Promise((resolve) => {
    const controller = roundTrip.controller;
    let onAbort = null;
    const timer = setTimeout(() => {
      if (onAbort) controller.signal.removeEventListener("abort", onAbort);
      resolve();
    }, ms);
    if (!controller) return;
    onAbort = () => { clearTimeout(timer); resolve(); };
    controller.signal.addEventListener("abort", onAbort, { once: true });
  });
}

// `budget`: the total attempts this call may make, including the first. A read/write cut before
// it reached the server may repeat on a fresh connection up to `budget` times; past the server
// (`sentBeforeFailure`), only a write the caller marked `safeToRepeat` repeats at all. The stage
// and try count of the LAST attempt ride on the thrown error (never an address) so a failure on
// Muse says where it got to, not just that it failed.
async function sendOnceRetrying(config, path, rawInit, authHeaders, budget = retryWaitsMs.length + 1) {
  const isWrite = (rawInit.method ?? "GET") !== "GET";
  let init = isWrite ? { ...rawInit, freshConnection: true } : rawInit;
  for (let attempt = 1; ; attempt += 1) {
    try {
      return await sendOnce(config, path, init, authHeaders);
    } catch (error) {
      error.tries = attempt;
      const outOfRetries = attempt >= budget || roundInProgressAndExpired();
      const repeatable = connectionLevelFailure(error) &&
        (!isWrite || !error.sentBeforeFailure || rawInit.safeToRepeat === true);
      if (outOfRetries || !repeatable) throw error;
      await waitForRetry(retryWaitsMs[attempt - 1]);
      if (roundInProgressAndExpired()) { error.tries = attempt; throw error; }
      init = { ...init, freshConnection: true };
    }
  }
}

// One token refresh, never a loop: an expired token carries the nonce for the next one; any
// other 401 gets one fresh token, and a refusal there is a stop. `TOTAL_TRY_BUDGET` is shared
// across both halves of one call to `send` -- the 401 answer itself is not counted against it (it
// is a decision, not a cut), but any connection-level retry spent getting to that 401 is, so an
// always-on host whose token outlives only a fraction of its sends cannot turn one logical send
// into six network attempts by hitting a 401 first.
async function send(config, path, init) {
  const authHeaders = await bearerFor(config.server_url);
  const totalTryBudget = retryWaitsMs.length + 1;
  try {
    return await sendOnceRetrying(config, path, init, authHeaders, totalTryBudget);
  } catch (error) {
    if (error.status !== 401 || !authHeaders.Authorization) throw error;
    const nonce = error.code === "token_expired" ? nonceFromRefusal(error.body) : null;
    const fresh = await bearerFor(config.server_url, { force: true, nonce });
    const spentBeforeThe401 = Math.max(0, (error.tries ?? 1) - 1);
    const remainingBudget = Math.max(1, totalTryBudget - spentBeforeThe401);
    try {
      return await sendOnceRetrying(config, path, init, fresh, remainingBudget);
    } catch (freshError) {
      // The final try count is the total across both halves of this send, not just the
      // fresh-token phase's own count from its own budget of `remainingBudget`.
      if (typeof freshError.tries === "number") freshError.tries += spentBeforeThe401;
      throw freshError;
    }
  }
}

// A gateway or edge answers these with its own page and none of this protocol's headers. They are
// weather, not a decision of the server and not a version mismatch: the loop waits and asks again.
// 429 belongs here for the same reason: an edge (a load balancer, a firewall) that limits a client
// answers with its own body, and that must never end the engine.
const WEATHER_STATUSES = [429, 502, 503, 504];

function intermediaryFailure(response, json = null) {
  const error = new Error(response.status === 429
    ? "HTTP 429 rate limited"
    : `HTTP ${response.status} intermediary failure`);
  error.status = response.status; error.retryable = true;
  if (response.status === 429) error.retryAfterS = retryAfterOf(response.headers, json);
  return error;
}

async function sendOnce(config, path, rawInit, authHeaders) {
  // `unbound`: the answer is not about one team's stream (an account key, a device list), so it
  // carries no server/team binding to check. Everything else about the request is the same.
  const { unbound = false, ...init } = rawInit;
  const headers = {
    ...init.headers,
    "Agmsg-Protocol-Version": PROTOCOL,
    "Agmsg-Client-Version": clientVersion(),
    ...teamHeaders(config),
    ...authHeaders,
  };
  const url = endpoint(config.server_url, path);
  let response;
  try {
    response = await requestIdentity(url, {
      ...init, headers, signal: AbortSignal.timeout(15_000),
    });
  } catch (error) {
    error.retryable = true;
    throw error;
  }
  const protocol = response.headers.get("agmsg-protocol-version");
  let text;
  try { text = await response.text(); } catch (error) {
    error.retryable = true;
    error.sentBeforeFailure = true; // a response arrived, so the request plainly reached the server
    error.stage = "answer begun";
    throw error;
  }
  let body;
  try { body = JSON.parse(text); } catch {
    if (!response.ok && WEATHER_STATUSES.includes(response.status)) {
      throw intermediaryFailure(response);
    }
    // httpStatus, not status: `status` decides whether a failure is retried, and
    // this error has never been retried. It only lets a caller that has to tell
    // a refused address (401, 410) from weather read what the server said.
    const invalid = new Error(`HTTP ${response.status} returned invalid JSON`);
    invalid.httpStatus = response.status;
    throw invalid;
  }
  if (protocol !== PROTOCOL) {
    if (!response.ok && WEATHER_STATUSES.includes(response.status)) {
      throw intermediaryFailure(response, body);
    }
    if (response.status === 404 && protocol === null) throw notFoundNoProtocolError(url);
    const mismatch = new Error("response protocol version mismatch");
    mismatch.httpStatus = response.status;
    throw mismatch;
  }
  if (!response.ok) {
    try {
      validateErrorBinding(config, response.status, body, { unbound });
    } catch (mismatch) {
      // The server's own status and code are kept and named: "binding mismatch" alone said nothing
      // about what the server had answered. Not `status` (that decides a retry) and not
      // `httpStatus` (a caller reads that as a refused address): the reply is not trusted as
      // being about this team's server.
      const named = errorCode(body);
      const safe = /^[a-z][a-z0-9_-]{0,63}$/.test(named) ? named : "unknown-error";
      const error = new Error(`HTTP ${response.status} ${safe}, and the reply does not name this team's server`);
      // Not `code` or `body`: callers act on those, and this reply was not shown to be from this team's server.
      error.replyStatus = response.status; error.replyCode = named; error.code = "binding-mismatch"; error.cause = mismatch;
      throw error;
    }
    const code = errorCode(body);
    // The same boundary publicGet() draws (#726/#728), for the message ONLY.
    // This message reaches raw, unescaping sinks: main()'s stderr write lands
    // it unescaped in the daemon's logfile (`run >> logfile 2>&1`) and on the
    // operator's live terminal for the foreground subcommands -- one collapse
    // at this composition point covers both readers, because the allowed
    // alphabet is safe for the stricter of them (a terminal). error.code and
    // error.body keep the server's actual value: their only sinks are the
    // JSON-escaped event lines (cycle.error/fatal, push.oversized detail),
    // and collapsing them too would erase the hosted edge's snake_case codes
    // -- re-creating the "sync stopped with no reason in the log" failure the
    // errorCode() bridge exists to prevent.
    const safeCode = /^[a-z][a-z0-9_-]{0,63}$/.test(code) ? code : "unknown-error";
    const detail = refusalDetail(body);
    const error = new Error(`HTTP ${response.status} ${safeCode}${detail ? ` ${detail}` : ""}`);
    error.status = response.status; error.code = code; error.body = body;
    if (response.status === 429) error.retryAfterS = retryAfterOf(response.headers, body);
    throw error;
  }
  if (!unbound) validateBinding(config, body);
  return body;
}

// Check the binding when the body actually carries one — not when the status
// code happens to be outside a list.
//
// The list was {400,401,426}, so every other error ran through validateBinding,
// which compares `body.team_id` to the configured one. An error body without a
// binding has `undefined` there, so it failed the comparison and every 403, 404,
// 409 and 500 arrived as "server/team binding mismatch". The one message that
// means "you are talking to the wrong team" was what a caller saw for a
// forbidden request, a missing team, a conflict, and a server crash alike.
//
// Checking presence instead is also the stronger rule: an error that DOES carry
// a binding is verified whatever its status, where the allowlist would have
// skipped a mismatched 400.
// The error code.
//
// THE PROTOCOL SHAPE IS THE NESTED ONE: `{ error: { code, message, details } }`,
// built by `errorBody()` in the reference server (server/src/errors.ts) — which
// is the definition, since server/spec/v1.md is marked SUPERSEDED. That is what
// a new implementation should emit and what a reader here should take as the
// contract.
//
// The bare-string branch is a BRIDGE, not a second valid shape. The hosted edge
// currently answers `{ error: "payload_too_large" }`, and reading only the
// nested form turned every one of its errors into `unknown-error` — a 413 that
// said nothing about being too large, which is how a real 9,784-message
// migration ended with a stopped sync and no reason in the log.
//
// Accepting both keeps that legible today; it does not make both correct. When
// the edge emits the nested shape, DELETE the string branch — leaving it is how
// "two shapes" quietly becomes the contract and a third implementation picks
// whichever it likes.
// The server's own explanation of a refusal (error.message), reduced to one
// line of printable ASCII-or-text, at most 500 characters. It is server text, so
// it is untrusted: control and escape characters are removed, whitespace runs
// collapse to one space, and nothing is added to it. A body without a string
// message gives "" and the caller's line stays as it was.
export function refusalDetail(body) {
  const message = body?.error?.message;
  if (typeof message !== "string") return "";
  const clean = message
    .replace(/\u001b\[[0-9;?]*[ -\/]*[@-~]/g, "")
    .replace(/\u001b\][^\u0007\u001b]*(?:\u0007|\u001b\\)?/g, "")
    .replace(/[\u0000-\u001f\u007f-\u009f\u2028\u2029]+/g, " ")
    .replace(/\s+/g, " ")
    .trim();
  return [...clean].slice(0, 500).join("");
}

// Shortens to at most `max` characters, never mid-word: the server's own
// sentence is what a person reads at send/inbox/status, and a truncated word
// reads as this client's own mistake, not the server's text. The slice
// itself is over `chars` (code points, from the spread above), never over
// `text` directly, so it cannot land inside a surrogate pair or a multi-byte
// character either.
//
// One word longer than `max`, with no space anywhere in the first `max`
// characters to cut back to, is cut AT `max` -- not before it, and not left
// whole past it. That is correct, not a shortcoming: the result must never
// grow past `max`, and the alternative (showing nothing, or showing the
// whole overlong word) is worse than a clean cut at the boundary. See the
// pinning test below.
export function truncateAtWord(text, max) {
  const chars = [...text];
  if (chars.length <= max) return text;
  let cut = chars.slice(0, max).join("");
  const lastSpace = cut.lastIndexOf(" ");
  if (lastSpace > 0) cut = cut.slice(0, lastSpace);
  return cut;
}

export function errorCode(body) {
  const error = body?.error;
  if (typeof error === "string" && error.length > 0) return error;
  if (typeof error?.code === "string" && error.code.length > 0) return error.code;
  return "unknown-error";
}

export function validateErrorBinding(config, status, body, { unbound = false } = {}) {
  // An identity claim is server_instance_id or team_id. Those name WHICH server
  // and WHICH team, so a reply carrying either is asserting the binding and gets
  // checked at any status.
  const claimsIdentity = body?.server_instance_id !== undefined || body?.team_id !== undefined;
  // `protocol_version` alone is not an identity claim — every well-formed reply
  // in this protocol has one, including a plain 401. But once the server has
  // resolved the request far enough to answer 403/404/409/500, a body that
  // carries the protocol envelope and omits the identity is malformed for that
  // stage, and the old code refused it. Keeping that refusal is why this is not
  // simply "check when identity is present": the inversion must not loosen a
  // path (review).
  const preResolution = status === 400 || status === 401 || status === 426;
  const claimsProtocol = body?.protocol_version !== undefined;
  // An unbound request (the account key, a team's device list) is not about one team's stream, so an
  // error answer is checked only for what it names: a server_instance_id or team_id it carries must
  // be this team's, and one it leaves out is not a mismatch (the real no-key answer names the team
  // and not the server). The OK answer of such a request follows the same rule.
  if (unbound) {
    if ((body?.server_instance_id !== undefined && body.server_instance_id !== config.server_instance_id) ||
        (body?.team_id !== undefined && body.team_id !== config.remote_team_id)) {
      throw new Error("server/team binding mismatch");
    }
    return;
  }
  if (claimsIdentity || (!preResolution && claimsProtocol)) validateBinding(config, body);
}

// A server that issues device credentials keeps its health probe open and does not say which
// team exists. For a machine that holds a device there, the team is confirmed by an authenticated
// team read instead: the answer carries the server's own binding (protocol, instance, team) and
// send() refuses one that disagrees. A server that says nothing and a machine with no device
// still end with team_id absent, which every caller treats as a disagreement.
const TEAM_CONFIRM_TTL_MS = 5 * 60_000;
const teamConfirmedUntil = new Map();

export async function confirmTeamWithCredential(serverUrl, teamId, body) {
  if (body.team_id !== undefined) return body;
  const key = `${serverUrl}|${teamId}`;
  if ((teamConfirmedUntil.get(key) ?? 0) > Date.now()) return { ...body, team_id: teamId };
  const auth = await bearerFor(serverUrl);
  if (!auth.Authorization) return body;
  const capabilities = await send(
    { server_url: serverUrl, remote_team_id: teamId, server_instance_id: body.server_instance_id },
    "/v1/capabilities", {});
  if (capabilities?.team_id !== teamId) return body;
  teamConfirmedUntil.set(key, Date.now() + TEAM_CONFIRM_TTL_MS);
  return { ...body, team_id: teamId };
}

// `teamId` is required, not optional: a health check that does not say which
// team it is asking about cannot be answered per-team, and an edge that routes
// by team would have to guess. Same header name as send() — one name for one
// fact, so a gateway does not have to know two.
//
// It carries this machine's access token when it has one. A hosted gateway answers
// an anonymous health with "up" and its features only: the server instance, the
// database state and the bound team are for a signed-in device, so without the
// token this check could never pass there.
//
// A 401 on it is handled as send() handles one on any other route: a hosted gateway answers a
// revoked or unknown token with a bare "unauthenticated" (only the token exchange says why), so
// the cached token is dropped and exchanged once, and a refusal there is the stated stop (a
// removed machine says it was removed). Without this, a removed machine whose cached token had
// not yet expired read the 401 as "server health is unavailable or unbound".
// <teamMode>: own/default/undefined, read by the caller from its own binding -- this
// function has only a bare serverUrl and teamId, never a binding to read one from
// itself. Carried whenever given, authenticated or not, the same as Agmsg-Team-ID
// right next to it: this request authenticates exactly when this machine already
// holds an approved device for the server (the `auth` built below), making it, like
// any other authenticated request naming the team, one Agmsg-Team-Mode belongs on.
export async function health(serverUrl, teamId, teamMode) {
  const ask = async (auth) => {
    try {
      return await requestIdentity(endpoint(serverUrl, "/v1/health"), {
        headers: { ...auth, "Agmsg-Team-ID": teamId,
          ...(teamMode ? { "Agmsg-Team-Mode": teamMode } : {}),
          "Agmsg-Client-Version": clientVersion() },
        signal: AbortSignal.timeout(15_000),
      });
    } catch (error) {
      error.retryable = true;
      throw error;
    }
  };
  const auth = await bearerFor(serverUrl);
  let response = await ask(auth);
  if (response.status === 401 && auth.Authorization) {
    // One retry, never a loop: an expired token carries the nonce for the next one.
    let refusal = null;
    try { refusal = JSON.parse(await response.text()); } catch { /* no body: a plain fresh token */ }
    const nonce = errorCode(refusal) === "token_expired" ? nonceFromRefusal(refusal) : null;
    response = await ask(await bearerFor(serverUrl, { force: true, nonce }));
  }
  if (response.headers.get("agmsg-protocol-version") !== PROTOCOL) {
    // A 429's body may carry the wait when no header does; read it (bounded by the response limit)
    // before the response is thrown away.
    let limitedBody = null;
    if (response.status === 429) {
      try { limitedBody = JSON.parse(await response.text()); } catch { /* the header alone, or the default */ }
    }
    response.discard();
    // AN ERROR PAGE IS NOT A PROTOCOL MISMATCH.
    //
    // A gateway that is down answers 502/503/504 with its own body and none of
    // our headers, so the version check fails for a reason that has nothing to
    // do with versions. `request()` already draws this line and names it
    // "intermediary failure"; this function did not, and this is the one the
    // engine's loop calls every cycle — so a 90-second outage ended both
    // engines permanently and silently, and the remote recovering did not
    // bring them back (#814).
    //
    // The distinction is what makes this safe: a 200 whose header says a
    // different version IS a real mismatch and must still be fatal. Only an
    // unsuccessful 502/503/504 is treated as weather.
    if (!response.ok && WEATHER_STATUSES.includes(response.status)) {
      throw intermediaryFailure(response, limitedBody);
    }
    // A 404 with no protocol header at all is an address this server no longer serves (the
    // 1.9 agmsg cloud address after the move to 1.10 answers exactly this), not a server that
    // speaks another protocol: it is a refusal, so status can name the step that fixes it.
    if (response.status === 404 && response.headers.get("agmsg-protocol-version") === null) {
      throw notFoundNoProtocolError(endpoint(serverUrl, "/v1/health"));
    }
    throw new Error("health protocol version mismatch");
  }
  // A 429 is weather whatever its body is: it is settled BEFORE the body is parsed, so a text or
  // malformed body that carries the protocol header (a gateway backfills it) cannot end the engine.
  if (response.status === 429) {
    let limited = null;
    try { limited = JSON.parse(await response.text()); } catch { /* header or default */ }
    throw intermediaryFailure(response, limited);
  }
  const body = await response.json();
  if (!response.ok || body.status !== "ok" || body.database !== "ok" || !UUID_V7.test(body.server_instance_id)) {
    const error = new Error("server health is unavailable or unbound");
    error.status = response.status;
    error.retryable = response.status === 503 || response.status === 429;
    if (response.status === 429) error.retryAfterS = retryAfterOf(response.headers, body);
    throw error;
  }
  return confirmTeamWithCredential(serverUrl, teamId, body);
}

function validateBinding(config, body) {
  if (body?.protocol_version !== 1 || body?.server_instance_id !== config.server_instance_id ||
      body?.team_id !== config.remote_team_id) {
    throw new Error("server/team binding mismatch");
  }
}

export function validateMembers(config, value) {
  validateBinding(config, value);
  sequence(value.min_available_seq, "members min_available_seq");
  sequence(value.members_revision, "members_revision");
  if (!Array.isArray(value.members) || value.members.length > 1000) {
    throw new Error("members response is invalid");
  }
  const ids = new Set();
  const names = new Set();
  const registrationIds = new Set();
  let previous = "";
  for (const member of value.members) {
    if (!member || !UUID_V7.test(member.member_id) ||
        requireName(member.name, "member name") !== member.name ||
        !Array.isArray(member.registrations) || ids.has(member.member_id) ||
        names.has(member.name) || (previous && member.member_id <= previous)) {
      throw new Error("members response is not canonical");
    }
    let priorRegistration = "";
    for (const registration of member.registrations) {
      if (Object.keys(registration).sort().join(",") !==
          "installation_id,registration_id,type" ||
          !UUID_V7.test(registration.registration_id) ||
          !UUID_V7.test(registration.installation_id) ||
          typeof registration.type !== "string" ||
          !/^[a-z0-9][a-z0-9._-]{0,63}$/u.test(registration.type) ||
          registrationIds.has(registration.registration_id) ||
          (priorRegistration && registration.registration_id <= priorRegistration)) {
        throw new Error("member registrations are not canonical");
      }
      registrationIds.add(registration.registration_id);
      priorRegistration = registration.registration_id;
    }
    ids.add(member.member_id); names.add(member.name); previous = member.member_id;
  }
  return value.members.map(({ member_id, name }) => ({ member_id, name }));
}

// One lifecycle for both drivers, because every way a driver call can fail has
// to end the same way: the promise settles exactly once, and no child outlives
// the call that started it.
//
// Each failure route used to be handled on its own and two of them escaped the
// promise entirely. A write to a driver that has stopped reading takes EPIPE on
// the *stdin stream*, and unparseable output throws inside the 'close' handler;
// an unhandled stream 'error' and a throw from a listener are both raised, not
// returned, so they bypassed the caller and killed the process. They now arrive
// here like any other failure.
//
// Killing on failure is the other half. Rejecting alone leaves the child
// running, which only trades "the process dies" for "the process cannot exit" --
// its handles pin the loop -- and lets failures pile up children as cycles
// retry.
//
// Every failure settles at 'exit' and drops our own ends of the pipes as it
// goes -- including the ordinary one, a driver that simply exits non-zero.
// 'close' waits for every stdio stream to end, and a driver's own grandchild
// inherits those pipes and can hold them open indefinitely; SIGKILL reaches the
// driver but nothing it started. So no failure route may depend on 'close', and
// only success does, because only success has to read all of stdout. What this
// process owns is what it can be sure of releasing, so that is what it releases:
// a grandchild is left to the operator, not chased through the process tree.
// A child's ending, said so that every platform's answer is legible.
//
// `signal ?? code` printed one number and hid which field produced it. On
// Windows/Git Bash a driver that died to a signal arrives through `code` as a
// raw wait status -- one report carried `3840` -- and the operator got a bare
// number with no way to tell it from an ordinary exit status (#782).
//
// Both fields are named, and a `code` outside the range an exit status can take
// is additionally shown DECOMPOSED rather than decoded. Under the POSIX
// encoding 3840 is `WIFEXITED` with status 15, while the report that raised it
// described a signal; nobody reproducing this has the platform to settle which
// layer produced the number. Printing both components lets the operator see
// which one is non-zero. Asserting one of them would put a second wrong
// sentence exactly where the first one was, which is the defect this fixes.
export function describeChildExit(code, signal) {
  if (signal) return `signal ${signal}`;
  if (typeof code !== "number") return "no exit status";
  if (code >= 0 && code <= 255) return `exit ${code}`;
  return `exit ${code}, outside the 0-255 an exit status can take; ` +
    `read as a wait status that is exit ${(code >> 8) & 0xff}, signal ${code & 0x7f}`;
}

// The team's binding path when this process can work one out, and nothing when
// it cannot. `teamConfigPath` throws without a connection root, and a caller
// that has none is a caller that still has to be able to run -- the path is for
// a sentence in a failure message, so it must not become a new way to fail.
// The team's binding path, or WHY there is none.
//
// `teamConfigPath` throws without a connection root, and a caller that has none
// still has to run -- the path is for a sentence in a failure message, so it
// must not become a new way to fail. That much was right the first time.
//
// What was wrong was returning `undefined` and dropping the reason. A failure
// turned into an ordinary value with nothing recorded is the shape #802
// collects, and it had no business being in a change whose whole subject is
// messages that say what actually happened. Swallowing is fine here. Going
// silent is not, so the reason travels with the fallback.
export function bindingPathOrReason(team, resolve = teamConfigPath) {
  try {
    return { path: resolve(team) };
  } catch (error) {
    return { unavailable: error instanceof Error ? error.message : String(error) };
  }
}

// What the diagnostic says about the binding: where it is, or why it cannot be
// named. Never nothing -- "and its binding" alone is the sentence that sent a
// reader looking for a file this process could not even locate.
function bindingNote(binding) {
  if (binding?.path !== undefined) return ` and its binding at ${binding.path}`;
  if (binding?.unavailable !== undefined) {
    return ` and its binding (its path could not be resolved: ${binding.unavailable})`;
  }
  return " and its binding";
}

// Hands the driver its input as a FILE rather than down a pipe.
//
// The driver takes that team's registry lock as its first act and holds it for
// the whole call, and every release route it has is a trap. So the parent must
// never end up in a position where it has to kill the driver: SIGKILL runs no
// trap and leaves `.config.lock` with no owner, and every later run for that
// team then waits on a directory nobody will remove. Measured, on one script
// with an EXIT/TERM trap: SIGTERM leaves no lock, SIGKILL leaves it.
//
// Sending SIGTERM instead is NOT the fix, and was measured not to be one.
// Bash defers a trap while it waits on a foreground child, so the driver --
// which is sitting in `node` -- does not run its release until that child ends;
// signalling the process group does work here, but on Windows Node's kill()
// ignores the signal and terminates forcefully whatever it is asked for, which
// is the platform the field report came from.
//
// So the kill is removed instead of being softened. Writing to a pipe was the
// one failure route that reached a LIVE driver: a write whose reader is gone
// raises on the stdin stream, and that arrived at fail() while the lock was
// held. A file cannot fail that way. It is complete before the child exists --
// therefore before the lock exists -- and the child still reads its stdin
// exactly as before, so no driver changes.
//
// ONLY the driver that holds the lock is handed its input this way, and the
// caller says which one that is. The storage driver has no registry lock, so
// nothing about it needs this, and giving it the same treatment would cost it
// two things for nothing: its input -- which after evaluatePull() is decrypted
// message content, on E2EE teams as much as plain ones -- would go to rest on
// disk where only a pipe carried it, and it would lose the bounded failure it
// has today, since a driver that stops reading a pipe fails at once while a
// driver handed a file is waited for. This is a fix for one caller and it is
// scoped to that caller.
// The command line that runs a driver with a staged file as its stdin by
// opening it in the child, rather than handing the child a file handle.
export function stdinRedirect(args, path) {
  return {
    args: ["-c", 'exec bash "$@" < "$AGMSG_DRIVER_INPUT"', "bash", ...args],
    env: { AGMSG_DRIVER_INPUT: path.replace(/\\/gu, "/") },
  };
}

function stageInput(input, staging) {
  // Filled IN PLACE, so that one cleanup path can undo whatever part of it got
  // made. The first version cleaned up inside here as well as at settle, which
  // is two routes doing the same job -- and the one in here could not be
  // reached by any test, so it was a guarantee nothing was holding up. There is
  // one route now, and the caller owns it.
  //
  // 0700 by mkdtemp and 0600 on the file. These records are message content,
  // and putting them in a file puts them at rest on disk, which a pipe did not.
  staging.directory = mkdtempSync(join(tmpdir(), "agmsg-driver-input-"));
  const path = join(staging.directory, "input.jsonl");
  writeFileSync(path, input.map((record) => `${JSON.stringify(record)}\n`).join(""),
    { mode: 0o600 });
  // A fresh read-only descriptor. Passing on the one the write used would hand
  // over a descriptor sitting at EOF, and the driver would read an empty input
  // and report a successful sync of nothing.
  staging.path = path;
  staging.fd = openSync(path, "r");
  // Then take the name away immediately, while the descriptor stays open: the
  // spawn duplicates it into the child, so both sides keep reading a file that
  // nothing can any longer open by name, and a parent that dies leaves no
  // message content behind. Windows cannot unlink an open file, so there it
  // stays until the call settles -- which is why the directory is still tracked
  // and removed there rather than only here.
  // (On Windows the child opens the file by name, so it is kept there.)
  if (process.platform === "win32") return;
  try {
    rmSync(staging.directory, { recursive: true, force: true });
    staging.directory = null;
  } catch { /* a tmpdir that will not allow it; settle cleans up */ }
}

// Removing a temp directory must not fail the call around it -- refusing a sync
// that completed, over a file the caller cannot act on, trades a real result
// for a cleanup detail. But it must not be SILENT either: what is left behind
// is message content, and a swallowed failure leaves it on disk with nobody
// told. So the failure is downgraded to a warning that names the directory,
// which is the one thing an operator needs to remove it.
export function discardInputDirectory(directory, reason) {
  try {
    rmSync(directory, { recursive: true, force: true });
  } catch (error) {
    process.emitWarning(
      `${reason}: driver input left at ${directory} (${error.message})`,
      "AgmsgDriverInputResidue");
  }
}

// How long to wait for a driver that has stopped reading its stdin to exit on
// its own before the pipe path's bound (the SIGKILL in runDriver's `fail`) is
// applied. Derived from the storage busy timeout, since the only exit worth
// waiting for is a busy child's, which comes that timeout after it starts
// waiting; a few seconds of teardown slack past it.
//
// Bounded on BOTH ends. Below: a value that is not a sane non-negative integer
// -- NaN, negative, or a huge one -- falls to the 5 s default. Above: the busy
// timeout is capped at an hour before the slack is added, so the result can
// never approach setTimeout's 32-bit millisecond limit. Past that limit Node
// clamps a delay to 1 ms and would kill a busy child almost at once -- the
// opposite of a grace -- so `Number.isSafeInteger` alone (which admits values
// far past the timer limit) is not enough; the cap is what closes that.
export function storageDriverExitGraceMs(busyTimeoutEnv = process.env.AGMSG_BUSY_TIMEOUT) {
  // Empty is the 5 s default, exactly as the child reads it: storage.sh and the
  // adapter use `${AGMSG_BUSY_TIMEOUT:-5000}`, where unset AND empty both mean
  // 5000. Number("") is 0, not that default -- so an empty value taken literally
  // would make the grace 5 s, equal to the child's busy timeout, and the SIGKILL
  // would fire at the same moment a busy child exits 11, dropping it again. So
  // normalise empty to the default before parsing, and keep this in step with
  // the child's own default if that ever changes.
  const raw = busyTimeoutEnv === undefined || busyTimeoutEnv === "" ? "5000" : busyTimeoutEnv;
  const busyTimeoutMs = Number(raw);
  const usable = Number.isSafeInteger(busyTimeoutMs) &&
    busyTimeoutMs >= 0 && busyTimeoutMs <= 3_600_000 ? busyTimeoutMs : 5000;
  return usable + 5000;
}

// The environment every child the engine starts for the drivers gets: the engine's own, without the
// sync token, the connection and trust directories, or any age identity. Those never cross to a child.
export function driverBaseEnvironment(source = process.env) {
  const environment = { ...source };
  delete environment.AGMSG_SYNC_TOKEN;
  delete environment.AGMSG_SYNC_CONNECTION_DIR;
  delete environment.AGMSG_SYNC_TRUST_DIR;
  for (const key of Object.keys(environment)) {
    if (/^(?:AGMSG_AGE_IDENTITY|AGMSG_SYNC_AGE_IDENTITY)/u.test(key)) {
      delete environment[key];
    }
  }
  return environment;
}

// Whether the sqlite3 the drivers run accepts `-escape off` (storage.sh `_agmsg_escape_flag`). Asked
// once per engine process, through bash with the drivers' own stripped environment so it finds the
// same sqlite3 and sees no secret, and handed to every driver so none of them probes again. A probe
// that cannot run leaves it unset, and each driver probes for itself as before.
let sqliteEscapeHint;
export function sqliteEscapeAnswer(spawnSyncCall = spawnSync, environment = driverBaseEnvironment()) {
  const given = environment.AGMSG_INTERNAL_SQLITE_ESCAPE;
  if (given === "on" || given === "off") return given;
  const probe = spawnSyncCall("bash", ["-c", 'sqlite3 -escape off :memory: "SELECT 1;"'],
    { stdio: "ignore", env: environment, windowsHide: true, timeout: 10_000 });
  if (probe.error || probe.signal) return null;
  return probe.status === 0 ? "on" : "off";
}

export function runDriver({ args, label, operation, parse, input, rosterFile, team, bindingPath,
  holdsRegistryLock = false, onNotice = null }) {
  return new Promise((resolve, reject) => {
    // Set in this process's own environment, once, so the copy below carries it: nothing is added to
    // the child's environment after the strip but the roster file.
    if (sqliteEscapeHint === undefined) {
      sqliteEscapeHint = sqliteEscapeAnswer();
      if (sqliteEscapeHint !== null) process.env.AGMSG_INTERNAL_SQLITE_ESCAPE = sqliteEscapeHint;
    }
    const childEnvironment = driverBaseEnvironment();
    // One named value may be set after the strip, and only this one: the roster
    // file the caller resolved. A general "extra environment" parameter would
    // make this boundary re-openable — any caller could put TOKEN, TRUST_DIR or
    // an age identity back, and the rule that they never cross would live in a
    // comment rather than in the function. Naming the single variable keeps the
    // guarantee where it can be checked.
    if (rosterFile) childEnvironment.AGMSG_SYNC_LOCAL_ROSTER_FILE = rosterFile;
    // The staged input, and the ONE place that undoes it. Whatever part of the
    // staging exists when something goes wrong -- a directory and no descriptor,
    // both, or neither -- this is what puts it back, and it is the only thing
    // that does. That matters more than it looks: the routes into it that a
    // test cannot reach are undone by the same lines as the route a test can,
    // so binding one binds them all.
    const staging = { directory: null, fd: null, path: null };
    const releaseInput = () => {
      if (staging.fd !== null) {
        try { closeSync(staging.fd); } catch { /* already closed */ }
        staging.fd = null;
      }
      // Already null whenever the file could be unlinked while still open,
      // which is everywhere except Windows.
      if (staging.directory !== null) {
        discardInputDirectory(staging.directory, "the driver call ended");
        staging.directory = null;
      }
    };

    let child;
    let inputSupplied = false;
    try {
      // Staged before the spawn, so before the lock: a failure to stage is a
      // failure with no child and no lock to leak. Only for the caller that
      // holds the lock -- everyone else keeps the pipe, and with it the bounded
      // failure a pipe gives and an input that never reaches disk.
      if (holdsRegistryLock) stageInput(input, staging);
      // On Windows a file handle handed to the child as its stdin fails to
      // initialise it (exit 0xC0000142) once the SSH session that started the
      // engine is gone, so there the child opens the staged file itself with a
      // shell redirect. The file stays (it cannot be unlinked while open, and
      // it is still removed when the call settles), the handle is closed, and
      // nothing is inherited.
      let childArgs = args;
      let stdin = staging.fd === null ? "pipe" : staging.fd;
      inputSupplied = staging.fd !== null;
      if (inputSupplied && process.platform === "win32") {
        const redirect = stdinRedirect(args, staging.path);
        childArgs = redirect.args;
        Object.assign(childEnvironment, redirect.env);
        stdin = "ignore";
      }
      // windowsHide: the same disconnect fails every child created without it.
      // On POSIX the driver leads its own process group, so a timeout or a stopped engine can end the
      // whole group: a sqlite3 started by the driver is a grandchild, and killing only the driver's pid
      // left it running (and holding the store's writer lock) after the engine had given up on it.
      child = spawn("bash", childArgs, {
        stdio: [stdin, "pipe", "pipe"],
        env: childEnvironment,
        windowsHide: true,
        detached: process.platform !== "win32",
      });
      // A driver that holds the team's registry lock is NOT put on the list the engine ends at exit: that
      // driver releases the lock from its own trap, and the group kill is a SIGKILL, which runs no trap. An
      // engine stopped while such a driver was between moving its holder record aside and removing the lock
      // left `.config.lock` behind with no holder, and the next command for the team waited 10 s on it. It
      // still leads its own group and ends by itself; only the storage drivers (a sqlite3 under them holds
      // the store's writer lock) are ended with the engine.
      if (process.platform !== "win32" && child.pid && !holdsRegistryLock) liveDriverGroups.add(child.pid);
      if (inputSupplied && process.platform === "win32") {
        // The child opens the file by name; this handle was only for the
        // unlink attempt in stageInput.
        try { closeSync(staging.fd); } catch { /* already closed */ }
        staging.fd = null;
      }
    } catch (error) {
      // Reached by a staging failure and by a synchronous spawn failure alike.
      // Neither leaves a child, and a synchronous spawn failure never reaches
      // 'error', so nothing else here would run for it.
      releaseInput();
      reject(error);
      return;
    }
    // Read once, here: `staging.fd` is nulled on release, so it cannot be asked
    // later whether there was ever a pipe to write to.
    const staged = inputSupplied;
    let stdout = ""; let stderr = ""; let settled = false; let failure = null;
    // The last stdin-write error, kept only so a child that exits 0 despite a
    // broken write is not reported as a silent success. See the stdin handler.
    let lastStdinError = null;
    // Armed when a stdin write loses its reader, cleared when the call settles.
    // See the stdin handler for what it bounds and why its length is what it is.
    let stdinExitTimer = null;

    const settle = (error, value) => {
      if (settled) return;
      settled = true;
      if (stdinExitTimer !== null) { clearTimeout(stdinExitTimer); stdinExitTimer = null; }
      releaseInput();
      if (error) reject(error); else resolve(value);
    };
    // Records the failure, stops the child, and lets go of our pipe ends; 'exit'
    // then settles. A child that never started -- a spawn failure -- has no
    // 'exit' to wait for, so that case settles here instead.
    const fail = (error) => {
      if (settled) return;
      failure ??= error;
      const running = child.pid !== undefined &&
        child.exitCode === null && child.signalCode === null;
      for (const stream of [child.stdin, child.stdout, child.stderr]) {
        stream?.destroy();
      }
      endDriverGroup(child);
      if (running) {
        try {
          // Unchanged, and it still matters: on the pipe path a write that
          // loses its reader arrives here with the driver alive, and leaving it
          // running would trade "the process dies" for "the process cannot
          // exit". What changed is only who can be on that path -- a driver
          // holding the registry lock is handed a file instead, so it is never
          // the one being killed. See the note on stageInput.
          killDriverGroup(child);
          return;
        } catch { /* already gone; fall through and settle now */ }
      }
      settle(failure, null);
    };

    child.stdout.setEncoding("utf8"); child.stderr.setEncoding("utf8");
    child.stdout.on("data", (chunk) => { stdout += chunk; });
    child.stderr.on("data", (chunk) => {
      stderr += chunk;
      // Forwarded as it arrives, not just quoted back in the failure message: a
      // bulk seal reports its progress here, and a backfill that only printed
      // how it went once it had finished would not be progress at all. stdout
      // is the JSONL event stream, so this is the only channel for it.
      process.stderr.write(chunk);
    });
    child.on("error", fail);
    // Only on the pipe path -- a staged input has no stdin stream to put this
    // on, and no write that could fail.
    //
    // A write to stdin that loses its reader is a SYMPTOM, not the verdict: the
    // child exited before the whole input was sent and closing its read end
    // turned the next write into EPIPE (on macOS -- socketpairs -- ENOTCONN or
    // EPIPE depending on how far the write got; the errno set is not closed).
    // The reason it exited is its exit code, and a busy `apply` exits 11 exactly
    // here -- its page is larger than the pipe buffer, so it waits out the busy
    // timeout and exits while the parent is still writing. Concluding
    // "stdin-write failed" on the errno, ahead of the exit, is what masked that
    // retryable 11 as an unrecoverable EPIPE and ended #910's reprocess.
    //
    // So stop writing and let 'exit' rule on the code. Keep the marker for
    // diagnostics, but do not settle on it here: `failure` stays unset, so
    // 'exit' reports the child's own answer.
    //
    // Not forever, though. This path keeps its pipe (the roster path stages, so
    // it never has a lost-reader write), and the pipe path's bound against a
    // child that stops reading AND does not exit is the SIGKILL in `fail` --
    // written for exactly this, so "the process dies" is not traded for "the
    // process cannot exit". Deferring to 'exit' must not drop that bound, so a
    // timer keeps it: if no exit arrives, `fail` runs and kills, as before.
    //
    // Its length (storageDriverExitGraceMs) is not a tuning knob and not a wait
    // the fast path ever feels: the only child worth waiting for is a busy one,
    // which exits the busy timeout after it starts waiting, so any bound past
    // that timeout catches every exit that is coming and delays only an
    // already-broken child's failure.
    //
    // `settled` first, so nothing here runs after the call has ended -- a stdin
    // error can arrive after 'exit' has already settled a non-zero exit, and
    // without this it would arm a fresh timer past the cleared one.
    child.stdin?.on("error", (error) => {
      if (settled) return;
      error.driverFailurePhase = "stdin-write";
      lastStdinError = error;
      child.stdin.destroy();
      if (stdinExitTimer === null) {
        stdinExitTimer = setTimeout(() => fail(error), storageDriverExitGraceMs());
        stdinExitTimer.unref?.();
      }
    });
    // Every failure ends here, at 'exit'. A driver that merely exits non-zero is
    // the ordinary case and it needs this as much as a stream error does: it too
    // can leave a grandchild holding the inherited pipes, and waiting for 'close'
    // would then wait forever for output nobody is going to end. Only success
    // goes on to 'close', because only success has to parse all of stdout.
    child.on("exit", (code, signal) => {
      // The driver itself is gone, whatever its status: anything it started (a sqlite3 holding the
      // store's writer lock) goes with it, and the group is no longer ours to signal afterwards.
      endDriverGroup(child);
      if (failure) { fail(failure); return; }
      // A clean exit after a broken write is not a clean sync: the child cannot
      // have read input the parent never finished sending, so a "success" here
      // would be a sync of a truncated page. Report the write failure instead.
      if (code === 0 && !signal && lastStdinError) { fail(lastStdinError); return; }
      if (code === 0 && !signal) return;
      // The team and the binding path, because the previous fallback said
      // "inspect its team storage and binding" and named neither -- on a
      // machine that may hold several teams, that is an instruction with no
      // object. Both values are the caller's; this function is handed them
      // rather than reading them back out of `args`, where they sit behind a
      // positional index that has already been miscounted once.
      const subject = team === undefined ? "" : ` for team '${team}'`;
      const diagnostic = stderr.trim() ||
        "driver returned a non-zero exit without diagnostics; inspect that team's storage" +
          bindingNote(bindingPath);
      const error = new Error(
        `${label} ${operation} failed${subject} (${describeChildExit(code, signal)}): ${diagnostic}`);
      // The raw status, for the one caller that acts on a specific value -- the
      // storage adapter's "busy" exit, see `driver` -- without parsing its own
      // sentence back out of the message.
      error.driverExitCode = code;
      // The driver's own words, apart from the label/team/path context in the
      // message, for the one caller that classifies a failure by them.
      error.driverStderr = stderr;
      fail(error);
    });
    child.on("close", () => {
      if (child.pid) liveDriverGroups.delete(child.pid);
      if (failure) { settle(failure, null); return; }
      // Order-independent with the exit above: whichever of them ran, a stdin
      // write that lost its reader means the child cannot have received the
      // whole page, so 'close' must not settle success on a truncated input --
      // it fails closed on the recorded write error instead. The exit handler
      // catches this when the exit is seen first; this catches the case where
      // the write error was recorded only after a clean exit had returned.
      if (lastStdinError) { settle(lastStdinError, null); return; }
      // What a driver said on stderr while succeeding, for the one caller that
      // reports it (a roster state it had to set aside). Never part of the result.
      if (onNotice !== null && stderr.trim()) {
        try { onNotice(stderr.trim()); } catch { /* a report must not cost the call */ }
      }
      try {
        settle(null, parse(stdout));
      } catch (error) {
        settle(error, null);
      }
    });
    // Nothing to write when the input was staged: it was complete on disk
    // before the spawn, and the child is already reading it.
    if (!staged) {
      child.stdin.end(input.map((record) => `${JSON.stringify(record)}\n`).join(""));
    }
  });
}

// The storage adapter's exit status for "the store was busy" -- another writer
// held it past the busy timeout (storage-sync-driver.sh says why it is 11). It
// is the one driver failure that is about the moment rather than the input:
// the same call succeeds once that writer is done. Every other non-zero exit
// is a decision (a failed check, an unsupported operation) and asking again
// does not change it, so nothing else is retried here.
export const STORAGE_BUSY_EXIT = 11;
// SQLite could not open a file it needed (the store, or a temporary file) --
// seen on Windows when something else held or removed it for a moment. Waited
// out like a busy store, but only where repeating the call is known to be safe:
// read-prepare, whose "Error near line N:" form names a line of its one
// BEGIN IMMEDIATE ... COMMIT script (it failed before the COMMIT, so nothing
// was committed), and whose read after the COMMIT is a separate statement that
// reports the plain "Error:" form. Other operations (apply, resync, ...) can
// fail after a COMMIT with the same words, so they stay a decision.
const STORAGE_OPEN_RETRY_OPERATIONS = new Set(["read-prepare"]);
const STORAGE_OPEN_FAILURE = /^Error near line \d+: unable to open database file/mu;
// One wait is never longer than this; the budget is the total. The budget has
// to outlast a real writer, not a polite one: the first prepare on a pulled
// store held the lock for 63 s on the machine that filed #910 (155 s on a copy
// of the same data), and that is the writer that killed the reprocess this
// exists for. 5 minutes is that with margin for a slower disk.
//
// Constants, not an environment knob. The only reason to vary the budget was
// that the right value is not settled -- #919 removes that first-prepare lock,
// and the budget can come down then, here, in one place. A knob that accepts
// an arbitrary string is a surface that has to be validated (not a number, not
// finite, not safe) and each of those was a way back to "retry forever", the
// one outcome a budget exists to rule out; the tests inject the sleep and do
// not need a shorter budget. If an operator ever needs to tune this, that is
// the moment to add the surface, with the reason.
const STORAGE_BUSY_WAIT_CAP_MS = 30000;
const STORAGE_BUSY_RETRY_BUDGET_MS = 300000;

export async function driver(operation, config, input, extra = [], dependencies = {}) {
  const script = process.env.AGMSG_SYNC_DRIVER;
  if (!script) throw new Error("AGMSG_SYNC_DRIVER is not set");
  // The wait between busy retries ends early when the round trip's bound passes.
  const sleepCall = dependencies.sleepCall ?? ((ms) => new Promise((resolve) => {
    const timer = setTimeout(resolve, ms);
    roundTrip.controller?.signal.addEventListener("abort", () => { clearTimeout(timer); resolve(); }, { once: true });
  }));
  const eventCall = dependencies.eventCall ?? event;
  const budgetMs = dependencies.busyBudgetMs ?? STORAGE_BUSY_RETRY_BUDGET_MS;
  // A caller that must finish by a wall-clock time passes `deadlineAt` (ms since
  // the epoch). It then bounds every call by real elapsed time, not by the sum of
  // the waits: each call's store wait is capped at what is left, and no retry
  // starts or sleeps past it.
  // A bounded round trip is such a caller: its bound caps each store wait too.
  const deadlineAt = dependencies.deadlineAt ?? roundTrip.deadlineAt ?? null;
  const deadlineError = (reason) => Object.assign(
    new Error(`storage sync ${operation} for team '${config.local_team}': ${reason}`),
    { code: "storage-busy", retryable: true });
  // runDriver copies the environment when it is called, so the cap on the child's
  // store wait is set around that one call and put back at once; runDriver itself
  // takes no environment parameter (the secret boundary stays a single named value).
  const run = () => {
    if (deadlineAt === null) return start();
    const previous = process.env.AGMSG_BUSY_TIMEOUT;
    process.env.AGMSG_BUSY_TIMEOUT = String(Math.min(5000, Math.max(0, Math.floor(deadlineAt - Date.now()))));
    try { return start(); } finally {
      if (previous === undefined) delete process.env.AGMSG_BUSY_TIMEOUT; else process.env.AGMSG_BUSY_TIMEOUT = previous;
    }
  };
  const start = () => runDriver({
    args: [script, operation, config.local_team, config.server_instance_id,
      config.remote_team_id, String(config.protocol_version), ...extra],
    label: "storage sync",
    operation,
    team: config.local_team,
    bindingPath: bindingPathOrReason(config.local_team),
    parse: (stdout) => (["resync-status", "resync"].includes(operation) ?
      parseStrictJsonl(stdout) : parseJsonl(stdout)),
    input,
  });
  // Retrying is safe ONLY because a busy call wrote nothing: every operation
  // that writes does so in one BEGIN IMMEDIATE transaction fed with -bail (or
  // as an argv statement, where the CLI stops at the first error), so a lock
  // lost at BEGIN leaves the store as it was, and the prepare's chunked
  // reservations are re-entrant by contract. The adapter exits 11 only when the
  // last statement was the busy one -- the operation returned at that point.
  let waitedMs = 0;
  for (let attempt = 1; ; attempt += 1) {
    // A bounded round trip that has expired starts no new driver call: only a call
    // already running is waited for.
    if (roundTrip.expired) throw Object.assign(new Error(roundTrip.reason), { code: "round-trip-deadline" });
    if (deadlineAt !== null && Date.now() >= deadlineAt) {
      const refusal = deadlineError("the store did not come free before this command's deadline; nothing was started");
      // Marked only when the deadline that ran out is the round trip's own bound (not one a caller
      // passed in): nothing was started, nothing is held, so a step that can wait for the next round
      // may read this as "cut by the bound". Every other storage-busy error stays a plain one.
      // Only when this call never started the driver (the first pass): after a busy answer the store really was held.
      if (attempt === 1 && dependencies.deadlineAt === undefined && deadlineAt === roundTrip.deadlineAt) refusal.roundTripBoundRefusal = true;
      throw refusal;
    }
    try {
      return await run();
    } catch (error) {
      const busy = error?.driverExitCode === STORAGE_BUSY_EXIT;
      if (!busy && !(STORAGE_OPEN_RETRY_OPERATIONS.has(operation) && STORAGE_OPEN_FAILURE.test(error?.driverStderr ?? ""))) throw error;
      const waitMs = Math.min(STORAGE_BUSY_WAIT_CAP_MS, 1000 * 2 ** (attempt - 1));
      if (deadlineAt !== null && Date.now() + waitMs >= deadlineAt) {
        error.message += " -- the store did not come free before this command's deadline";
        error.code = busy ? "storage-busy" : "storage-unavailable";
        error.retryable = true;
        throw error;
      }
      if (deadlineAt === null && waitedMs + waitMs > budgetMs) {
        // The driver's own sentence stays in front; what is added is how long
        // this waited, so the operator can tell "held for minutes" from
        // "held forever".
        error.message += ` -- waited ${Math.round(waitedMs / 1000)} s for the store to come free ` +
          `(the ${budgetMs / 1000} s budget) and it did not`;
        error.code = busy ? "storage-busy" : "storage-unavailable";
        error.retryable = true;
        throw error;
      }
      await eventCall(busy ? "driver.busy" : "driver.unavailable", { operation, attempt, wait_ms: waitMs, waited_ms: waitedMs });
      await sleepCall(waitMs);
      waitedMs += waitMs;
    }
  }
}

// The roster file to hand the driver, when this process can work it out.
//
// Passing an explicit path is what keeps the driver out of the location
// business: it receives one file rather than a directory to build a path from.
// When neither a connection root nor a skill directory is set there is nothing
// to derive, so nothing is passed and the driver's own fallback applies —
// failing here instead would break callers that never had a root to begin with.
function rosterFileFor(team) {
  const supplied = process.env.AGMSG_SYNC_LOCAL_ROSTER_FILE;
  if (supplied) return supplied;
  if (!(process.env.AGMSG_SYNC_CONNECTION_DIR ?? process.env.SKILL_DIR)) return undefined;
  return teamConfigPath(team);
}

export async function rosterDriver(operation, config, input, extra = []) {
  const script = process.env.AGMSG_SYNC_ROSTER_DRIVER ??
    join(dirname(fileURLToPath(import.meta.url)), "roster-sync-driver.sh");
  return runDriver({
    args: [script, operation, config.local_team, config.server_instance_id,
      config.remote_team_id, String(config.protocol_version), ...extra],
    label: "roster sync",
    operation,
    team: config.local_team,
    bindingPath: bindingPathOrReason(config.local_team),
    parse: parseJsonl,
    input,
    // This is the driver that takes the team's registry lock, as its first act,
    // and releases it only from a trap. It is the reason the input is staged in
    // a file: nothing here may ever be in a position to kill it. The storage
    // driver takes no such lock and is deliberately not given this.
    holdsRegistryLock: true,
    // The roster file, resolved here and handed over as one path — not the
    // directory it sits in. A directory would put the driver back in the
    // business of deriving locations, which is what AGMSG_SYNC_CONNECTION_DIR
    // was doing before it was stripped, and the driver has no business knowing
    // that layout.
    //
    // Set at this single point rather than by each subcommand that shells out.
    // `remote.sh pull` already passed this variable, and it was the ONLY caller
    // that did: every other path fell back to the driver's own guess, which
    // pointed at the skill directory and missed a second machine's teams
    // entirely. A per-subcommand fix would have left the next subcommand to
    // remember; there is nothing to remember now.
    // Derived only when a root exists to derive it from. teamConfigPath throws
    // otherwise, and throwing here would fail the call before the driver was
    // even started — turning a resolvable situation into a hard error for every
    // caller that has no connection root, which is what happened the first time
    // this was written unconditionally.
    rosterFile: rosterFileFor(config.local_team),
    // The driver sets an unreadable roster state file aside and carries on; say
    // so in the engine log, where the engine's other events are.
    onNotice: (text) => {
      const reset = /roster sync state .* was unreadable .*; kept as (.+) and rebuilt from the server$/u.exec(text);
      if (reset) {
        event("roster.state_reset", { team: config.local_team, file: reset[1] }).catch(() => {});
      }
    },
  });
}

function parseJsonl(value) {
  return value.split(/\r?\n/u).filter(Boolean).map((line) => JSON.parse(line));
}

async function event(name, fields = {}) {
  const record = { at: new Date().toISOString(), event: name, ...fields };
  const line = `${JSON.stringify(record)}\n`;
  process.stdout.write(line);
  if (process.env.AGMSG_SYNC_LOG_FILE) {
    await appendFile(process.env.AGMSG_SYNC_LOG_FILE, line, { encoding: "utf8", mode: 0o600 });
  }
}

async function logApplyOutcomes(config, records, applied) {
  for (const outcome of applied.filter((record) => record.type === "sync_apply_outcome")) {
    const source = records.find((record) => record.type === "sync_pull_message" && record.id === outcome.id);
    await event(outcome.status === "imported" ? "pull.import" :
      outcome.status === "reconciled" ? "pull.reconciled" : "pull.quarantined", {
      id: outcome.id, server_seq: outcome.server_seq, status: outcome.status,
      ...(outcome.status === "imported" && source?.projection &&
        (config.cipher_profile === "none" || process.env.AGMSG_SYNC_LOG_PLAINTEXT === "1") ? {
        from_agent: source.projection.from_agent, to_agent: source.projection.to_agent,
        body: source.projection.body,
      } : {}),
    });
  }
}

function currentPolicy(capabilities, serverSeq) {
  const target = BigInt(serverSeq);
  const candidates = capabilities.policy_history.filter((entry) =>
    BigInt(sequence(entry.effective_from_seq, "policy effective_from_seq")) <= target);
  if (candidates.length === 0) throw new Error("policy history has no effective entry");
  return candidates.reduce((best, entry) => BigInt(entry.policy_revision) > BigInt(best.policy_revision) ? entry : best);
}

function currentLocalPolicy(config, serverSeq) {
  const target = BigInt(serverSeq);
  const candidates = config.local_security_history.filter((entry) => BigInt(entry.effective_from_seq) <= target);
  if (candidates.length === 0) throw new Error("local security history has no effective entry");
  return candidates.reduce((best, entry) => BigInt(entry.local_security_revision) > BigInt(best.local_security_revision) ? entry : best);
}

function ageHistory(config) {
  const initial = ageSnapshotChain(config.age_v1)[0]?.history ?? [];
  // Journaled changes and checked chain-only epochs, in order, as activateKeyRotations built them.
  const runtime = config.age_v1_runtime_history ?? [];
  return [...initial, ...runtime]
    .sort((left, right) => BigInt(left.epoch_revision) < BigInt(right.epoch_revision) ? -1 :
      BigInt(left.epoch_revision) > BigInt(right.epoch_revision) ? 1 : 0);
}

export function ageHistoryFor(config) { return ageHistory(config); }

// The epoch entry of a key id among every key this computer holds: the history of the latest
// confirmed snapshot (it carries all epochs up to it), the first snapshot's, and the journaled
// runtime epochs. First match from the newest.
export function heldEpoch(config, keyId) {
  const chain = ageSnapshotChain(config.age_v1);
  const lists = [...chain].reverse().map((snapshot) => snapshot.history ?? []);
  lists.push(config.age_v1_runtime_history ?? []);
  for (const list of lists) {
    const entry = [...list].reverse().find((candidate) => candidate.key_id === keyId);
    if (entry) return entry;
  }
  return null;
}

// The epoch a roster snapshot AT `sequence` is sealed under: the one
// effective for the message that would come right after it (effective_from_seq
// <= sequence + 1), not currentAgeEpoch's own target (effective_from_seq <=
// sequence) -- that selector answers "which epoch sealed the message AT this
// sequence", and a snapshot taken before any message exists (sequence "0",
// a fresh connect) has no message at sequence 0 to ask that of: every epoch's
// effective_from_seq is >= "1", so currentAgeEpoch(config, "0") always finds
// no candidate and a first E2EE snapshot could never be written. A snapshot
// describes the roster as of `sequence`, sealed under whichever key is
// current for whatever comes next, which is well-defined even when nothing
// has been written yet.
function rosterSnapshotAgeEpoch(config, sequence) {
  return currentAgeEpoch(config, String(BigInt(sequence) + 1n));
}

function currentAgeEpoch(config, serverSeq) {
  const history = ageHistory(config);
  if (!Array.isArray(history) || history.length < 1) return null;
  const target = BigInt(sequence(serverSeq, "age epoch server_seq"));
  const candidates = history.filter((entry) =>
    BigInt(sequence(entry.effective_from_seq, "age epoch effective_from_seq")) <= target);
  if (candidates.length === 0) return null;
  return candidates.reduce((best, entry) =>
    BigInt(entry.epoch_revision) > BigInt(best.epoch_revision) ? entry : best);
}

// Two different refusals share the status `policy_violation` and used to share
// one text. They are not the same: a message sealed with a key OLDER than the one
// in force at its place is final (nothing will make it readable here), while one
// whose epoch is NOT IN FORCE here yet can still open once the key change is read.
// The reason is stored with the row, and the reprocess query tells them apart.
export const REFUSAL_KEY_OLDER_THAN_IN_FORCE = "key-older-than-in-force";
export const REFUSAL_EPOCH_NOT_IN_FORCE = "epoch-not-in-force";

export async function evaluatePull(config, capabilities, message) {
  sequence(message.server_seq, "message server_seq");
  if (!UUID_V4.test(message.id) || !TIMESTAMP.test(message.server_received_at) || typeof message.envelope !== "object") {
    return { status: "malformed", reason: "invalid message metadata" };
  }
  const serverPolicy = currentPolicy(capabilities, message.server_seq);
  const localPolicy = currentLocalPolicy(config, message.server_seq);
  if (!serverPolicy.accepted_envelope_versions.includes(message.envelope.v) ||
      !serverPolicy.write_allowed_ciphers.includes(message.envelope.cipher) ||
      (localPolicy.minimum_security_mode === "e2ee-required" && message.envelope.cipher === "none")) {
    return { status: "policy_violation", reason: "envelope violates effective policy",
      policy_revision: serverPolicy.policy_revision,
      local_security_revision: localPolicy.local_security_revision };
  }
  if (message.envelope.v !== 1 || !["none", "age-v1"].includes(message.envelope.cipher)) {
    return { status: "unsupported_cipher", reason: "cipher profile is not implemented",
      policy_revision: serverPolicy.policy_revision,
      local_security_revision: localPolicy.local_security_revision };
  }
  let identityFile;
  let openedEpoch;
  let effectiveEpoch;
  if (message.envelope.cipher === "age-v1") {
    if (config.cipher_profile !== "age-v1" || !config.age_v1) {
      return { status: "unsupported_cipher", reason: "age-v1 is not configured",
        policy_revision: serverPolicy.policy_revision,
        local_security_revision: localPolicy.local_security_revision };
    }
    effectiveEpoch = currentAgeEpoch(config, message.server_seq);
    if (!effectiveEpoch) {
      return { status: "policy_violation", reason: REFUSAL_EPOCH_NOT_IN_FORCE,
        policy_revision: serverPolicy.policy_revision,
        local_security_revision: localPolicy.local_security_revision };
    }
    openedEpoch = ageHistory(config).find((entry) =>
      entry.key_id === message.envelope.key_id &&
      BigInt(sequence(entry.effective_from_seq, "age epoch effective_from_seq")) <=
        BigInt(message.server_seq));
    if (!openedEpoch) {
      return { status: "policy_violation", reason: REFUSAL_EPOCH_NOT_IN_FORCE,
        policy_revision: serverPolicy.policy_revision,
        local_security_revision: localPolicy.local_security_revision };
    }
    identityFile = config.age_v1.identity_files?.[openedEpoch.key_id];
  }
  try {
    const projection = await openEnvelope({ envelope: message.envelope,
      protocol_version: config.protocol_version, team_id: config.remote_team_id,
      wire_id: message.id, identity_file: identityFile,
      expected_recipients: message.envelope.cipher === "age-v1" ?
        openedEpoch.recipients : undefined,
      max_blob_bytes: 1_048_576 });
    if (message.envelope.cipher === "age-v1" &&
        openedEpoch.key_id !== effectiveEpoch.key_id) {
      const announced = projection?.kind === "key_rotated" &&
        SEQUENCE.test(projection.epoch ?? "") &&
        BigInt(projection.epoch) === BigInt(effectiveEpoch.epoch_revision) &&
        BigInt(openedEpoch.epoch_revision) + 1n ===
          BigInt(effectiveEpoch.epoch_revision);
      if (!announced) {
        return { status: "policy_violation", reason: REFUSAL_KEY_OLDER_THAN_IN_FORCE,
          policy_revision: serverPolicy.policy_revision,
          local_security_revision: localPolicy.local_security_revision };
      }
    }
    return { status: "importable", projection,
      policy_revision: serverPolicy.policy_revision,
      local_security_revision: localPolicy.local_security_revision };
  } catch (error) {
    const status = error instanceof CipherStateError ? error.state : "malformed";
    return { status, reason: error.message,
      policy_revision: serverPolicy.policy_revision,
      local_security_revision: localPolicy.local_security_revision };
  }
}

export function validateCapabilities(config, value) {
  validateBinding(config, value);
  sequence(value.current_seq, "current_seq"); sequence(value.min_available_seq, "min_available_seq");
  if (!Array.isArray(value.policy_history) || value.policy_history.length < 1 || value.policy_history.length > 4096 ||
      !Array.isArray(value.accepted_envelope_versions) || !Array.isArray(value.write_allowed_ciphers)) {
    throw new Error("capabilities response is invalid");
  }
  const current = BigInt(value.current_seq);
  const floor = BigInt(value.min_available_seq);
  if (floor > current) throw new Error("min_available_seq exceeds current_seq");
  const currentRevision = BigInt(sequence(value.policy_revision, "policy_revision"));
  const currentBoundary = BigInt(sequence(value.effective_from_seq, "effective_from_seq"));
  sequence(value.max_blob_bytes, "max_blob_bytes");
  if (BigInt(value.max_blob_bytes) < 1n || BigInt(value.max_blob_bytes) > 1_048_576n) {
    throw new Error("max_blob_bytes is outside the protocol limit");
  }
  validatePolicySet(value.accepted_envelope_versions, value.write_allowed_ciphers, "current policy");
  let previousRevision = -1n;
  let previousBoundary = 0n;
  for (const entry of value.policy_history) {
    const revision = BigInt(sequence(entry.policy_revision, "policy history revision"));
    const boundary = BigInt(sequence(entry.effective_from_seq, "policy history boundary"));
    validatePolicySet(entry.accepted_envelope_versions, entry.write_allowed_ciphers, "policy history");
    if (revision <= previousRevision || boundary <= previousBoundary) {
      throw new Error("policy history is not canonical ascending history");
    }
    previousRevision = revision; previousBoundary = boundary;
  }
  if (BigInt(value.policy_history[0].effective_from_seq) !== 1n) {
    throw new Error("policy history must begin at sequence 1");
  }
  const final = value.policy_history.at(-1);
  if (BigInt(final.policy_revision) !== currentRevision ||
      BigInt(final.effective_from_seq) !== currentBoundary ||
      !sameArray(final.accepted_envelope_versions, value.accepted_envelope_versions) ||
      !sameArray(final.write_allowed_ciphers, value.write_allowed_ciphers)) {
    throw new Error("current policy does not match final policy history entry");
  }
  if (value.next_sequence_boundary === null) {
    if (current !== MAX_SEQUENCE) throw new Error("next_sequence_boundary is unexpectedly null");
  } else {
    const next = BigInt(sequence(value.next_sequence_boundary, "next_sequence_boundary"));
    if (current === MAX_SEQUENCE || next !== current + 1n) {
      throw new Error("next_sequence_boundary does not follow current_seq");
    }
    if (previousBoundary > next) throw new Error("policy history starts beyond the next sequence boundary");
  }
}

function validatePolicySet(versions, ciphers, label) {
  if (!Array.isArray(versions) || versions.length < 1 ||
      versions.some((version) => !Number.isInteger(version) || version < 0 || version > 0xffff_ffff) ||
      new Set(versions).size !== versions.length || !Array.isArray(ciphers) ||
      ciphers.some((cipher) => typeof cipher !== "string" || !/^[a-z0-9][a-z0-9._-]{0,63}$/u.test(cipher)) ||
      new Set(ciphers).size !== ciphers.length) {
    throw new Error(`${label} capability set is invalid`);
  }
}

function sameArray(left, right) {
  return left.length === right.length && left.every((value, index) => value === right[index]);
}

export function plaintextWriteEligible(config, value) {
  validateCapabilities(config, value);
  const boundary = value.next_sequence_boundary;
  return boundary !== null && value.accepted_envelope_versions.includes(1) &&
    value.write_allowed_ciphers.includes("none") &&
    currentLocalPolicy(config, boundary).minimum_security_mode === "plaintext-allowed";
}

export function selectWriteProfile(config, value) {
  validateCapabilities(config, value);
  const boundary = value.next_sequence_boundary;
  const profile = config.cipher_profile ?? "none";
  if (boundary === null) return { eligible: false, reason: "sequence-exhausted", profile };
  if (!value.accepted_envelope_versions.includes(1) || !value.write_allowed_ciphers.includes(profile)) {
    return { eligible: false, reason: `${profile}-write-not-allowed`, profile };
  }
  const localPolicy = currentLocalPolicy(config, boundary);
  if (profile === "none") {
    return localPolicy.minimum_security_mode === "plaintext-allowed" ?
      { eligible: true, profile, key_id: null, recipients: [] } :
      { eligible: false, reason: "local-e2ee-required", profile };
  }
  if (profile === "age-v1") {
    const epoch = currentAgeEpoch(config, boundary);
    if (!epoch || !Array.isArray(epoch.recipients)) {
      return { eligible: false, reason: "age-epoch-unavailable", profile };
    }
    // Holding a newer key is not the same as having it in force: the epoch in
    // force comes from the key changes this computer has READ. A computer whose
    // held, authority-confirmed chain names an epoch above the one in force has
    // not read that change yet, and anything sealed now would use the old key at a
    // place after the change, where every computer refuses it. Nothing is sealed
    // until the change is read. Only the confirmed chain counts: a key this
    // computer staged itself, whose announcement lost, is not in the chain and
    // holds nothing (it stays under keyRotationPending).
    const held = ageSnapshotChain(config.age_v1)
      .map((ageSnapshot) => ageSnapshot?.history?.at(-1)?.epoch_revision)
      .filter((revision) => revision !== undefined)
      .reduce((best, revision) => BigInt(revision) > best ? BigInt(revision) : best, -1n);
    const inForce = ageHistory(config)
      .reduce((best, entry) => BigInt(entry.epoch_revision) > best ? BigInt(entry.epoch_revision) : best, -1n);
    if (held > inForce) return { eligible: false, reason: "key-change-unread", profile };
    return { eligible: true, profile, key_id: epoch.key_id, recipients: epoch.recipients };
  }
  return { eligible: false, reason: "cipher-profile-unsupported", profile };
}

export function isRetryable(error) {
  if (error?.retryable === true) return true;
  return [408, 429, 500, 502, 503, 504].includes(error?.status);
}

export function validateAckMapping(candidates, acks) {
  if (!Array.isArray(acks) || acks.length !== candidates.length) {
    throw new Error("incomplete ack mapping");
  }
  const seenIds = new Set();
  const seenSequences = new Set();
  let previous = -1n;
  return acks.map((ack, index) => {
    const candidate = candidates[index];
    const fields = Object.keys(ack).sort().join(",");
    if (fields !== "disposition,id,server_seq" || ack.id !== candidate.id ||
        !["stored", "duplicate"].includes(ack.disposition)) {
      throw new Error("ack shape/order/id mismatch");
    }
    sequence(ack.server_seq, "ack server_seq");
    const current = BigInt(ack.server_seq);
    if (seenIds.has(ack.id) || seenSequences.has(ack.server_seq) || current <= previous) {
      throw new Error("ack sequence mapping is not strictly increasing and unique");
    }
    seenIds.add(ack.id); seenSequences.add(ack.server_seq); previous = current;
    return { type: "sync_push_ack", local_position: candidate.local_position, id: ack.id,
      server_seq: ack.server_seq, disposition: ack.disposition };
  });
}

export function readStateUpdateBatches(members, records) {
  const memberIds = new Set(members.map((member) => member.member_id));
  const frontiers = new Map();
  const exact = new Map(members.map((member) => [member.member_id, []]));
  const blocked = new Map();
  for (const record of records) {
    if (!memberIds.has(record.member_id)) throw new Error("driver emitted an unknown read member");
    if (record.type === "sync_read_frontier") {
      if (frontiers.has(record.member_id)) throw new Error("driver emitted duplicate read frontier");
      frontiers.set(record.member_id, sequence(record.server_seq, "prepared read frontier"));
    } else if (record.type === "sync_read_exact") {
      if (!UUID_V4.test(record.wire_id)) throw new Error("driver emitted an invalid exact wire ID");
      exact.get(record.member_id).push(record.wire_id);
    } else if (record.type === "sync_read_blocked") {
      if (blocked.has(record.member_id) ||
          !["member-name-mismatch", "read-state-limit-exceeded"].includes(record.reason)) {
        throw new Error("driver emitted an invalid blocked read member");
      }
      blocked.set(record.member_id, record.reason);
    } else {
      throw new Error("driver emitted an unknown read-state record");
    }
  }
  const entries = [];
  for (const member of members) {
    if (blocked.has(member.member_id)) {
      if (frontiers.has(member.member_id) || exact.get(member.member_id).length > 0) {
        throw new Error("driver emitted updates for a blocked read member");
      }
      continue;
    }
    const serverSeq = frontiers.get(member.member_id);
    if (serverSeq === undefined) throw new Error("driver omitted a member read frontier");
    const wires = exact.get(member.member_id);
    if (new Set(wires).size !== wires.length) throw new Error("driver emitted duplicate exact reads");
    if (wires.length === 0) {
      entries.push({ member_id: member.member_id, server_seq: serverSeq, exact_wire_ids: [] });
    } else {
      for (let offset = 0; offset < wires.length; offset += 1000) {
        entries.push({ member_id: member.member_id, server_seq: serverSeq,
          exact_wire_ids: wires.slice(offset, offset + 1000) });
      }
    }
  }
  const batches = [];
  let batch = []; let exactCount = 0; let batchMembers = new Set();
  for (const entry of entries) {
    if (batch.length >= 1000 || exactCount + entry.exact_wire_ids.length > 1000 ||
        batchMembers.has(entry.member_id)) {
      batches.push(batch); batch = []; exactCount = 0; batchMembers = new Set();
    }
    batch.push(entry); exactCount += entry.exact_wire_ids.length; batchMembers.add(entry.member_id);
  }
  if (batch.length > 0) batches.push(batch);
  return batches.length > 0 ? batches : [[]];
}

// READ STATE AS COVERED RANGES (feature read-state-ranges; docs/spec/ref/read-state-synchronization.md,
// "Covered ranges"). The driver works out every member's ranges in one call; they are sent whole,
// members filled into requests by bytes; the server's answer is applied page by page, each page a
// union, so a cycle cut off anywhere leaves only state the server confirmed. A member the server
// defers (over its range limit) and a member whose ranges were clipped are said in `status`; nothing
// is stored to clear, and both go out by themselves once the member reads the messages between.
const READ_RANGES_BYTE_BUDGET = 1024 * 1024;
const READ_RANGES_PER_MEMBER = 4097;
const readRangesMemo = new Map();

export function readRangesUpdates(members, records) {
  const memberIds = new Set(members.map((member) => member.member_id));
  const seen = new Set();
  const updates = [];
  const clipped = [];
  for (const record of records) {
    if (!memberIds.has(record?.member_id)) throw new Error("driver emitted an unknown read member");
    if (seen.has(record.member_id)) throw new Error("driver emitted a read member twice");
    seen.add(record.member_id);
    if (record.type === "sync_read_blocked") {
      if (record.reason !== "member-name-mismatch") throw new Error("driver emitted an invalid blocked read member");
      continue;
    }
    if (record.type !== "sync_read_ranges" || !Array.isArray(record.ranges) ||
        record.ranges.length === 0 || record.ranges.length > READ_RANGES_PER_MEMBER) {
      throw new Error("driver emitted an invalid read-ranges record");
    }
    let previous = null;
    for (const range of record.ranges) {
      if (!Array.isArray(range) || range.length !== 2) throw new Error("driver emitted an invalid read range");
      const lo = BigInt(sequence(range[0], "read range"));
      const hi = BigInt(sequence(range[1], "read range"));
      if (hi < lo || (previous !== null && lo <= previous + 1n) || (previous === null && lo !== 0n)) {
        throw new Error("driver emitted read ranges out of order");
      }
      previous = hi;
    }
    if (record.clipped_above !== null && record.clipped_above !== undefined) {
      clipped.push({ member_id: record.member_id, above: sequence(record.clipped_above, "clipped read range") });
    }
    updates.push({ member_id: record.member_id, ranges: record.ranges });
  }
  if (seen.size !== memberIds.size) throw new Error("driver omitted a read member");
  return { updates, clipped };
}

// Whole members, at most 1,000 to a request and filled by serialized bytes up to the budget; a
// member at the limit always fits alone.
export function readRangesBatches(updates, byteBudget = READ_RANGES_BYTE_BUDGET) {
  const batches = [];
  let batch = []; let bytes = 0;
  for (const update of updates) {
    const size = Buffer.byteLength(JSON.stringify(update), "utf8") + 1;
    if (batch.length > 0 && (batch.length >= 1000 || bytes + size > byteBudget)) {
      batches.push(batch); batch = []; bytes = 0;
    }
    batch.push(update); bytes += size;
  }
  if (batch.length > 0) batches.push(batch);
  return batches.length > 0 ? batches : [[]];
}

export function validateReadRangesPage(config, value, pageLimit, pageAfter = null) {
  validateBinding(config, value);
  const floor = BigInt(sequence(value.min_available_seq, "read-state floor"));
  const current = BigInt(sequence(value.current_seq, "read-state current_seq"));
  if (floor > current || !Array.isArray(value.items) || value.items.length > pageLimit ||
      !Array.isArray(value.deferred) || typeof value.has_more !== "boolean" ||
      (value.has_more === true && value.items.length === 0)) {
    throw new Error("read-ranges response is invalid");
  }
  let prior = pageAfter === null ? null : [pageAfter.member_id, BigInt(pageAfter.lo)];
  for (const item of value.items) {
    if (Object.keys(item ?? {}).sort().join(",") !== "hi,lo,member_id" || !UUID_V7.test(item.member_id)) {
      throw new Error("read-ranges item is invalid");
    }
    const lo = BigInt(sequence(item.lo, "read range"));
    const hi = BigInt(sequence(item.hi, "read range"));
    if (hi < lo || hi > current) throw new Error("read-ranges item is invalid");
    if (prior && (item.member_id < prior[0] || (item.member_id === prior[0] && lo <= prior[1]))) {
      throw new Error("read-ranges page order is not canonical");
    }
    prior = [item.member_id, lo];
  }
  for (const entry of value.deferred) {
    if (!UUID_V7.test(entry?.member_id ?? "") || typeof entry.reason !== "string") {
      throw new Error("read-ranges deferred entry is invalid");
    }
  }
  const last = value.items.at(-1);
  const next = value.next_page_after;
  if (value.has_more
    ? !(next && Object.keys(next).sort().join(",") === "lo,member_id" &&
        next.member_id === last.member_id && next.lo === last.lo)
    : next !== null) {
    throw new Error("read-ranges next page key is inconsistent");
  }
  return value;
}

async function readRangesExchange(config, context) {
  const { capabilities, readMembers, readMemberIds, askUnlisted, localAgents, rosterSeqs,
    limit, driverCall, requestCall, eventCall, dependencies } = context;
  // The idle-cycle skip, kept in memory only (a restarted engine computes once). The compute is
  // skipped while the store fingerprint and the context are what they were for the stored answer;
  // the request still goes out, since other machines' reads arrive only through it. An apply is
  // skipped while its page is the one applied before and the store has not moved since that apply.
  const memoMap = dependencies.readRangesMemo ?? readRangesMemo;
  const memoKey = `${config.local_team}\u0000${config.server_instance_id}\u0000${config.remote_team_id}`;
  const memo = memoMap.get(memoKey) ?? { prepKey: null, prepared: null, applyFingerprint: null,
    pages: new Map(), passPages: new Map(), resume: null };
  memoMap.set(memoKey, memo);
  const fingerprintRecord = (await driverCall("read-ranges-fingerprint", config, []))[0];
  const fingerprint = JSON.stringify(fingerprintRecord?.fingerprint ?? null);
  const readContext = { type: "sync_read_context",
    min_available_seq: capabilities.min_available_seq, current_seq: capabilities.current_seq,
    members: readMembers, local_agents: localAgents, roster_seqs: rosterSeqs };
  const prepKey = fingerprintRecord?.fingerprint ? JSON.stringify([fingerprint, readContext]) : null;
  let prepared;
  if (prepKey !== null && memo.prepKey === prepKey) {
    prepared = memo.prepared;
  } else {
    prepared = await driverCall("read-ranges-prepare", config, [readContext]);
    memo.prepKey = null;
  }
  const { updates, clipped } = readRangesUpdates(readMembers, prepared);
  memo.prepKey = prepKey; memo.prepared = prepared;
  const pageLimit = Math.min(limit, 1000);
  const body = (batch, pageAfter, pageSize) => JSON.stringify(askUnlisted
    ? { updates: batch, page_after: pageAfter, page_limit: pageSize, include_unlisted_members: true }
    : { updates: batch, page_after: pageAfter, page_limit: pageSize });
  // safeToRepeat: the server unions incoming ranges into the stored set (storage.ts syncReadRanges)
  // rather than appending a log -- a resend of the same update produces the same final ranges.
  const post = (payload) => requestCall(config, "/v1/read-state/ranges", { method: "POST", safeToRepeat: true,
    headers: { "Content-Type": "application/json" }, body: payload });
  const batches = readRangesBatches(updates);
  const deferred = new Map();
  let page = null;
  for (const [index, batch] of batches.entries()) {
    // Only the last request's answer is read in full; the earlier ones ask for one item.
    const last = index === batches.length - 1;
    const size = last ? pageLimit : 1;
    const start = last ? memo.resume : null;
    page = validateReadRangesPage(config, await post(body(batch, start, size)), size, start);
    for (const entry of page.deferred) {
      if (readMemberIds.has(entry.member_id)) deferred.set(entry.member_id, entry);
    }
  }
  // Every page is a union, so stopping between pages leaves confirmed state only. The server keeps
  // ranges for members it no longer lists, and may keep more than the limit for one after a
  // rollback, so the stream has no fixed size. A cycle reads at most a budget of pages, enough for
  // every local member at the limit; past it, the next cycle carries on from the next key, and a
  // pass that reaches the end starts again from the beginning. Keys only move forward (checked
  // page by page), so every member is reached within a bounded number of cycles.
  const budget = Math.ceil(((readMembers.length + 1) * (READ_RANGES_PER_MEMBER + 1)) / pageLimit) + 1;
  if (memo.resume === null) memo.passPages = new Map();
  let pageAfter = memo.resume;
  for (let pageCount = 1; ; pageCount += 1) {
    if (pageCount > 1) page = validateReadRangesPage(config, await post(body([], pageAfter, pageLimit)), pageLimit, pageAfter);
    const items = page.items.filter((item) => readMemberIds.has(item.member_id))
      .map(({ member_id, lo, hi }) => ({ member_id, lo, hi }));
    const record = { type: "sync_read_ranges_page",
      min_available_seq: page.min_available_seq, current_seq: page.current_seq, items };
    const pageKey = JSON.stringify(record);
    const startKey = JSON.stringify(pageAfter);
    const storeNow = memo.applyFingerprint === null ? null : fingerprint;
    if (storeNow !== null && storeNow === memo.applyFingerprint && memo.pages.get(startKey) === pageKey) {
      await eventCall("read-state.applied", { page: pageCount, item_count: page.items.length,
        result: null, unchanged: true });
    } else {
      memo.applyFingerprint = null;
      const applied = await driverCall("read-ranges-apply", config, [record]);
      memo.applyFingerprint = applied[0]?.fingerprint ? JSON.stringify(applied[0].fingerprint) : null;
      await eventCall("read-state.applied", { page: pageCount, item_count: page.items.length,
        result: applied[0] ?? null });
    }
    memo.passPages.set(startKey, pageKey);
    if (!page.has_more) {
      memo.resume = null;
      memo.pages = memo.passPages;
      break;
    }
    pageAfter = page.next_page_after;
    if (pageCount >= budget) {
      memo.resume = pageAfter;
      await eventCall("read-state.continued", { pages: pageCount, next_page_after: pageAfter });
      break;
    }
  }
  // Said where `status` looks, and in the log once per change.
  const names = new Map(readMembers.map((member) => [member.member_id, member.name]));
  const waiting = [
    ...[...deferred.values()].map((entry) => ({ member_id: entry.member_id, agent: names.get(entry.member_id),
      reason: "deferred", ...(Number.isSafeInteger(entry.limit) ? { limit: entry.limit } : {}) })),
    ...clipped.filter((entry) => !deferred.has(entry.member_id))
      .map((entry) => ({ member_id: entry.member_id, agent: names.get(entry.member_id),
        reason: "clipped", above: entry.above })),
  ].sort((left, right) => (left.member_id < right.member_id ? -1 : 1));
  const pausedMemo = dependencies.readPausedMemo ?? readPausedLogged;
  const before = new Set((pausedMemo.get(config.local_team)?.paused ?? []).map((entry) => `${entry.member_id}:${entry.reason}`));
  for (const entry of waiting) {
    if (!before.has(`${entry.member_id}:${entry.reason}`)) {
      await eventCall(entry.reason === "deferred" ? "read-state.deferred" : "read-state.clipped", entry);
    }
  }
  await (dependencies.recordReadPausedCall ?? recordReadPaused)(config.local_team, waiting, pausedMemo, eventCall);
}

export function stage2ReadStateSupported(records) {
  if (!Array.isArray(records) || records.length !== 1 ||
      records[0]?.type !== "sync_driver_capabilities" ||
      !Array.isArray(records[0].capabilities) ||
      records[0].capabilities.some((value) => typeof value !== "string")) {
    throw new Error("driver capability response is invalid");
  }
  return records[0].capabilities.includes("stage2-read-state");
}

export function stage1ResyncSupported(records) {
  if (!Array.isArray(records) || records.length !== 1 ||
      records[0]?.type !== "sync_driver_capabilities" ||
      !Array.isArray(records[0].capabilities) ||
      records[0].capabilities.some((value) => typeof value !== "string") ||
      new Set(records[0].capabilities).size !== records[0].capabilities.length) {
    throw new Error("driver capability response is invalid");
  }
  return records[0].capabilities.includes("stage1-resync");
}

function strictKeys(value, expected, label) {
  if (!value || typeof value !== "object" || Array.isArray(value) ||
      Object.keys(value).sort().join(",") !== [...expected].sort().join(",")) {
    throw new Error(`${label} shape is invalid`);
  }
}

function validDriverGeneration(value) {
  return typeof value === "string" && Buffer.byteLength(value, "utf8") >= 1 &&
    Buffer.byteLength(value, "utf8") <= 256 && !/[\u0000-\u001f\u007f]/u.test(value);
}

function validateResyncAudit(audit, floor, transportCursor, label) {
  strictKeys(audit, ["expected_transport_cursor", "accepted_floor", "gap_start",
    "gap_end", "reason"], label);
  const expected = BigInt(sequence(audit.expected_transport_cursor, `${label} expected cursor`));
  const accepted = BigInt(sequence(audit.accepted_floor, `${label} accepted floor`));
  const start = BigInt(sequence(audit.gap_start, `${label} gap start`));
  const end = BigInt(sequence(audit.gap_end, `${label} gap end`));
  const current = BigInt(sequence(transportCursor, `${label} transport cursor`));
  if (audit.accepted_floor !== floor || end !== accepted || start !== expected + 1n ||
      expected >= accepted || accepted > current || audit.reason !== "retention-gap-accepted") {
    throw new Error(`${label} is inconsistent`);
  }
  return audit;
}

export function validateResyncStatus(records, floor) {
  sequence(floor, "accepted floor");
  if (!Array.isArray(records) || records.length !== 1) {
    throw new Error("driver must emit exactly one resync status");
  }
  const status = records[0];
  strictKeys(status, ["type", "driver_generation", "transport_cursor", "audit"],
    "resync status");
  if (status.type !== "sync_resync_status" || !validDriverGeneration(status.driver_generation)) {
    throw new Error("resync status is invalid");
  }
  sequence(status.transport_cursor, "resync transport cursor");
  if (status.audit !== null) {
    validateResyncAudit(status.audit, floor, status.transport_cursor, "resync audit");
  }
  return status;
}

export function validateResyncResult(records, status, floor) {
  if (!Array.isArray(records) || records.length !== 1) {
    throw new Error("driver must emit exactly one resync result");
  }
  const result = records[0];
  strictKeys(result, ["type", "driver_generation", "expected_transport_cursor",
    "transport_cursor", "accepted_floor", "gap_start", "gap_end", "reason"],
  "resync result");
  if (result.type !== "sync_resync_result" ||
      result.driver_generation !== status.driver_generation ||
      result.transport_cursor !== floor) {
    throw new Error("resync result is invalid");
  }
  validateResyncAudit({
    expected_transport_cursor: result.expected_transport_cursor,
    accepted_floor: result.accepted_floor,
    gap_start: result.gap_start,
    gap_end: result.gap_end,
    reason: result.reason,
  }, floor, result.transport_cursor, "resync result");
  return result;
}

export function validateReadStatePage(config, value, pageLimit, pageAfter = null) {
  validateBinding(config, value);
  const floor = BigInt(sequence(value.min_available_seq, "read-state floor"));
  const current = BigInt(sequence(value.current_seq, "read-state current_seq"));
  if (floor > current || !Array.isArray(value.items) || value.items.length > pageLimit ||
      (value.has_more === true && value.items.length === 0) ||
      typeof value.has_more !== "boolean") {
    throw new Error("read-state response is invalid");
  }
  const afterKey = pageAfter === null ? null : [pageAfter.member_id,
    pageAfter.kind === "frontier" ? 0 : 1, pageAfter.wire_id ?? ""];
  let prior = afterKey;
  for (const item of value.items) {
    const fields = Object.keys(item).sort().join(",");
    if (!UUID_V7.test(item?.member_id) ||
        (item.kind === "frontier" && (fields !== "kind,member_id,server_seq" ||
          BigInt(sequence(item.server_seq, "read-state frontier")) < floor ||
          BigInt(item.server_seq) > current)) ||
        (item.kind === "exact" && (fields !== "kind,member_id,wire_id" || !UUID_V4.test(item.wire_id))) ||
        !["frontier", "exact"].includes(item.kind)) {
      throw new Error("read-state item is invalid");
    }
    const key = [item.member_id, item.kind === "frontier" ? 0 : 1, item.wire_id ?? ""];
    if (prior && (key[0] < prior[0] || (key[0] === prior[0] &&
        (key[1] < prior[1] || (key[1] === prior[1] && key[2] <= prior[2]))))) {
      throw new Error("read-state page order is not canonical");
    }
    prior = key;
  }
  const expectedNext = value.has_more && value.items.length > 0 ? (() => {
    const last = value.items.at(-1);
    return last.kind === "frontier" ? { member_id: last.member_id, kind: "frontier" } :
      { member_id: last.member_id, kind: "exact", wire_id: last.wire_id };
  })() : null;
  if (JSON.stringify(value.next_page_after) !== JSON.stringify(expectedNext)) {
    throw new Error("read-state next page key is inconsistent");
  }
  return value;
}

export async function consistentReadStateContext(config, initialCapabilities, fetcher = request) {
  let capabilities = initialCapabilities;
  for (let attempt = 0; attempt < 3; attempt += 1) {
    const roster = await fetcher(config, "/v1/members");
    const members = validateMembers(config, roster);
    if (roster.min_available_seq === capabilities.min_available_seq) {
      return { capabilities, members };
    }
    capabilities = await fetcher(config, "/v1/capabilities");
    validateCapabilities(config, capabilities);
  }
  const error = new Error("retention changed while loading the read-state context");
  error.retryable = true;
  throw error;
}

function parseCheckpoint(value) {
  const match = /^(0|[1-9][0-9]*):([0-9a-f]{64})$/u.exec(value ?? "");
  if (!match) throw new Error("age-checkpoint must be REVISION:SHA256");
  sequence(match[1], "age checkpoint revision");
  return { epoch_revision: match[1], snapshot_sha256: match[2] };
}

async function identityFiles(values) {
  const result = {};
  for (const value of values ?? []) {
    const separator = value.indexOf("=");
    const keyId = separator === -1 ? "" : value.slice(0, separator);
    const suppliedPath = separator === -1 ? "" : value.slice(separator + 1);
    if (!/^[a-z0-9][a-z0-9._-]{0,63}$/u.test(keyId) || !suppliedPath || result[keyId]) {
      throw new Error("age-identity must be a unique KEY_ID=FILE mapping");
    }
    const path = resolve(suppliedPath);
    const metadata = await stat(path);
    if (!metadata.isFile()) throw new Error(`age identity for ${keyId} is not a file`);
    if (process.platform !== "win32" && (metadata.mode & 0o077) !== 0) {
      throw new Error(`age identity for ${keyId} must not be group/world accessible`);
    }
    result[keyId] = path;
  }
  return result;
}

async function existingConfig(team) {
  try {
    return await readStoredSyncConfig(team);
  }
  catch (error) {
    if (error?.code === "ENOENT") return null;
    throw error;
  }
}

export async function configure(args) {
  const team = requireName(args.team, "team");
  if (!UUID_V7.test(args["team-id"] ?? "")) throw new Error("team-id must be a canonical UUIDv7");
  const cipherProfile = args.cipher ?? "none";
  const minimumSecurity = args["minimum-security"];
  if (!["none", "age-v1"].includes(cipherProfile)) throw new Error("cipher must be none or age-v1");
  if ((cipherProfile === "none" && minimumSecurity !== "plaintext-allowed") ||
      (cipherProfile === "age-v1" && minimumSecurity !== "e2ee-required")) {
    throw new Error(`${cipherProfile} requires its explicit matching minimum-security mode`);
  }
  // An address that is itself a credential arrives in the environment, not in argv.
  const serverUrl = new URL(args.server ?? process.env.AGMSG_REMOTE_ENDPOINT).toString().replace(/\/$/, "");
  const binding = await readConnectedBinding(team);
  if (serverUrl !== binding.endpoint || args["team-id"] !== binding.remote_team_id) {
    throw new Error("configure binding does not match remote.sh connect");
  }
  const ready = await health(serverUrl, binding.remote_team_id, binding.team_mode);
  if (ready.server_instance_id !== binding.server_instance_id) {
    throw new Error("health server instance does not match remote.sh connect");
  }
  // Read back what the server says the team is, and refuse if it disagrees.
  //
  // Sending the header alone would change nothing observable here — it would be
  // a field that exists and that nobody consults, which this file already has
  // one of (the handoff bundle's format_version is checked for `!== 1` and never
  // used to negotiate). The check is the reason the header is worth adding.
  //
  // Until now `remote_team_id` was whatever was passed in on the command line,
  // stored without ever being compared to the server. A mismatch stayed
  // invisible until the first push failed, far from the step that caused it.
  // Strict equality, with no exemption for a server that omits the field. An
  // `!== undefined` guard would let exactly the case this is meant to catch pass
  // silently — an endpoint that does not answer per-team looks identical to one
  // that agrees with us. Absent is not agreement.
  if (ready.team_id !== binding.remote_team_id) {
    throw new Error("health team does not match remote.sh connect");
  }
  const config = {
    format_version: 1, local_team: team, server_url: serverUrl,
    server_instance_id: ready.server_instance_id, remote_team_id: args["team-id"],
    protocol_version: 1, cipher_profile: cipherProfile,
    local_security_history: [{ local_security_revision: "0", effective_from_seq: "1",
      minimum_security_mode: minimumSecurity }],
  };
  if (cipherProfile === "age-v1") {
    if (!args["age-snapshot"] || !args["age-checkpoint"]) {
      throw new Error("age-v1 requires --age-snapshot and --age-checkpoint");
    }
    const ageSnapshotPaths = Array.isArray(args["age-snapshot"]) ?
      args["age-snapshot"] : [args["age-snapshot"]];
    const ageSnapshots = [];
    for (const ageSnapshotPath of ageSnapshotPaths) {
      const ageSnapshotText = await readFile(resolve(ageSnapshotPath), "utf8");
      const ageSnapshot = parseStrictJson(ageSnapshotText);
      if (ageSnapshotText.trim() !== canonicalJson(ageSnapshot)) {
        throw new Error("age snapshot must be RFC 8785 JCS without duplicate or noncanonical fields");
      }
      ageSnapshots.push(ageSnapshot);
    }
    const latestAgeSnapshot = ageSnapshots.at(-1);
    const checkpoint = parseCheckpoint(args["age-checkpoint"]);
    const confirmation = args["age-confirmation"];
    if (confirmation !== "operator-live") {
      throw new Error("age-v1 requires explicit --age-confirmation operator-live");
    }
    config.age_v1 = {
      epoch_snapshots: ageSnapshots,
      checkpoint: { ...checkpoint, writer_generation: latestAgeSnapshot.writer_generation,
        confirmed_at: new Date().toISOString() },
      identity_files: await identityFiles(args["age-identity"]),
      age_version: ageExecutableVersion(),
    };
    validateAgeConfiguration(config);
    validateConfiguredAgeIdentities(config);
  } else if (args["age-snapshot"] || args["age-checkpoint"] || args["age-confirmation"] ||
      args["age-identity"]) {
    throw new Error("age options require --cipher age-v1");
  }
  const previous = await existingConfig(team);
  if (previous) {
    previous.cipher_profile ??= "none";
    if (previous.local_team !== team || previous.protocol_version !== 1 ||
        !UUID_V7.test(previous.server_instance_id ?? "") ||
        !UUID_V7.test(previous.remote_team_id ?? "")) {
      throw new Error("existing sync config binding is invalid");
    }
    validateLocalSecurityHistory(previous.local_security_history);
    // The same server and the same team under a new address (a 1.9 agmsg cloud address that a
    // new approval replaced with the server's own) is the same binding: the address follows,
    // as set-endpoint does. Another server, team or cipher is still refused.
    if (previous.server_instance_id !== config.server_instance_id ||
        previous.remote_team_id !== config.remote_team_id ||
        previous.cipher_profile !== config.cipher_profile) {
      throw new Error("configure cannot replace an existing binding or cipher profile");
    }
    if (cipherProfile === "age-v1") {
      validateAgeConfiguration(previous);
      await validateRetainedAgeCheckpoint(previous);
      const previousSnapshots = ageSnapshotChain(previous.age_v1);
      const proposedSnapshots = ageSnapshotChain(config.age_v1);
      const prefixMatches = previousSnapshots.every((snapshot, index) =>
        proposedSnapshots[index] !== undefined &&
        ageSnapshotDigest(proposedSnapshots[index]) === ageSnapshotDigest(snapshot));
      if (!prefixMatches || proposedSnapshots.length < previousSnapshots.length) {
        throw new Error("configure cannot replace or truncate a confirmed age snapshot chain");
      }
      config.age_v1.identity_files = {
        ...previous.age_v1.identity_files,
        ...config.age_v1.identity_files,
      };
      validateAgeConfiguration(config);
      validateConfiguredAgeIdentities(config);
    }
  }
  const capabilities = await request(config, "/v1/capabilities");
  validateCapabilities(config, capabilities);
  if (cipherProfile === "age-v1") {
    const retained = await retainAgeCheckpoint(config, args["age-confirmation"]);
    config.age_v1.checkpoint.confirmed_at = retained.confirmation.confirmed_at;
  }
  await writeConfig(configPath(team), config);
  await event("configured", { team, server_instance_id: config.server_instance_id,
    remote_team_id: config.remote_team_id });
}

// The server sequences this client holds as ROSTER mutations rather than as
// messages (#968). The roster driver journals one `roster_synced` record per
// applied mutation -- on the engine pull path and on the bootstrap path alike,
// and since the same commit that put roster mutations on the transport -- so
// the journal is the complete list of sequences that will never have a
// message mapping. The read-state frontier check needs that list: without it
// every roster sequence reads as a hole, and the first hole is seq 1 (the
// founding member_joined) on every team.
//
// Failure direction: a journal that cannot be read, or a line that cannot be
// parsed, yields NO sequences, which leaves the frontier check exactly as it
// was -- pinned. A frontier is never advanced on evidence that was not read.
// And it SAYS so: a pinned frontier is also what #968 looked like before this
// change, so a silent fallback here would be indistinguishable from the bug it
// fixes. The event names the file and, for a torn journal, the line. A journal
// that does not exist yet is not an anomaly (a team has no roster before its
// first pull) and is the one case that stays quiet.
//
// The whole journal is read on every read-state cycle. It holds one record
// per roster mutation the team ever applied (30 on a 21,505-message team),
// so it grows with membership events, not with traffic; the storage driver
// bounds the list it will accept at 10,000 and refuses beyond that. Cutting
// it at the members' read floor would need that floor here, and it lives in
// storage (sync_read_members.remote_server_seq) -- a new driver op, if the
// list ever grows enough to matter.
export async function rosterSequencesFor(config, dependencies = {}) {
  const readFileCall = dependencies.readFileCall ?? readFile;
  const eventCall = dependencies.eventCall ?? event;
  const rosterFile = dependencies.rosterFile ?? rosterFileFor(config.local_team);
  if (!rosterFile) return [];
  const journalPath = join(dirname(rosterFile), "roster.jsonl");
  // The journal only grows, and every cycle used to read and parse all of it. Its size, modification
  // time and inode name the content closely enough to reuse the answer; any change reads it again,
  // and only an answer from a journal that parsed whole is kept. Injected readers (tests) skip it.
  const cacheKey = dependencies.readFileCall ? null : `${journalPath}\u0000${config.server_instance_id}\u0000${config.remote_team_id}`;
  let signature = null;
  if (cacheKey) {
    try {
      const info = await (dependencies.statCall ?? stat)(journalPath);
      signature = `${info.size}:${info.mtimeMs}:${info.ino}`;
      const kept = rosterSequenceCache.get(cacheKey);
      if (kept && kept.signature === signature) return [...kept.sequences];
    } catch { signature = null; }
  }
  let text;
  try { text = await readFileCall(journalPath, "utf8"); }
  catch (error) {
    if (error?.code !== "ENOENT") {
      try {
        await eventCall("read-state.roster-journal-unreadable", { path: journalPath,
          reason: error?.code ?? error?.message ?? String(error) });
      } catch { /* logging is best-effort */ }
    }
    return [];
  }
  const sequences = new Set();
  const lines = text.split(/\r?\n/u);
  for (const [index, line] of lines.entries()) {
    if (!line) continue;
    let record;
    try { record = JSON.parse(line); }
    catch (error) { // a torn journal is no evidence -- and is named, with its line
      try {
        await eventCall("read-state.roster-journal-unreadable", { path: journalPath,
          line: index + 1, reason: error?.message ?? String(error) });
      } catch { /* logging is best-effort */ }
      return [];
    }
    if (record?.type !== "roster_synced" ||
        record.server_instance_id !== config.server_instance_id ||
        record.remote_team_id !== config.remote_team_id) continue;
    // The sequence DOMAIN, through the one validator the rest of this file
    // uses. Shape alone let 9223372036854775808..9999999999999999999 through
    // (review finding); on the driver side the temp table's INTEGER PRIMARY
    // KEY refuses such a value outright, so the whole read-prepare
    // transaction died with a datatype mismatch -- neither a 13 nor "no
    // evidence" (measured in review). A record outside the domain is corrupt
    // evidence, treated like a torn line: named, and the whole list withheld.
    try { sequence(record.server_seq, "roster journal server_seq"); }
    catch (error) {
      try {
        await eventCall("read-state.roster-journal-unreadable", { path: journalPath,
          line: index + 1, reason: error?.message ?? String(error) });
      } catch { /* logging is best-effort */ }
      return [];
    }
    sequences.add(record.server_seq);
  }
  const sorted = [...sequences].sort((a, b) => BigInt(a) < BigInt(b) ? -1 : 1);
  if (cacheKey && signature) rosterSequenceCache.set(cacheKey, { signature, sequences: sorted });
  return sorted;
}
const rosterSequenceCache = new Map();

// Driver processes this engine started that lead their own process group (POSIX). Killing the group
// ends the driver and anything it started, which killing the driver's pid alone does not.
export const liveDriverGroups = new Set();
export function killDriverGroup(child) {
  if (process.platform !== "win32" && child.pid) {
    try { process.kill(-child.pid, "SIGKILL"); liveDriverGroups.delete(child.pid); return; }
    catch { /* the group is gone, or never existed; fall back to the pid */ }
  }
  child.kill("SIGKILL");
}
// Ends the group of a driver this engine started and forgets it. Safe to call again: a group that is
// already gone, or already forgotten, is left alone (its leader's pid cannot be reused while a
// member of the group is alive, and nothing is signalled once it is forgotten).
export function endDriverGroup(child) {
  if (process.platform === "win32" || !child.pid || !liveDriverGroups.has(child.pid)) return;
  liveDriverGroups.delete(child.pid);
  try { process.kill(-child.pid, "SIGKILL"); } catch { /* nothing left in the group */ }
}
export function killAllDriverGroups() {
  for (const pid of liveDriverGroups) {
    try { process.kill(-pid, "SIGKILL"); } catch { /* gone */ }
  }
  liveDriverGroups.clear();
}
process.on("exit", killAllDriverGroups);

// The member ids in this team's local roster, and the ids its roster journal
// records as having left. Null when either cannot be read, so the caller
// falls back to names rather than guessing.
export async function localMemberIds(config, dependencies = {}) {
  const readFileCall = dependencies.readFileCall ?? readFile;
  const rosterFile = dependencies.rosterFile ?? rosterFileFor(config.local_team);
  if (!rosterFile) return null;
  try {
    const value = JSON.parse(await readFileCall(rosterFile, "utf8"));
    if (!value?.agents || typeof value.agents !== "object" || Array.isArray(value.agents)) return null;
    const ids = new Set();
    const names = new Map();
    for (const [name, agent] of Object.entries(value.agents)) {
      if (typeof agent?.member_id !== "string" || !agent.member_id) return null;
      ids.add(agent.member_id);
      names.set(agent.member_id, name);
    }
    const left = new Set();
    let text = "";
    try { text = await readFileCall(join(dirname(rosterFile), "roster.jsonl"), "utf8"); }
    catch (error) { if (error?.code !== "ENOENT") return null; }
    for (const line of text.split(/\r?\n/u)) {
      if (!line) continue;
      let record;
      try { record = JSON.parse(line); } catch { return null; }
      if (record?.type === "member_left" && typeof record.member_id === "string") left.add(record.member_id);
    }
    return { ids, left, names };
  } catch {
    return null;
  }
}

// The members this machine syncs read state for, beyond the server's list.
//
// The server's members table is the roster the team registered with. A member
// who joins afterwards is announced only by member_joined inside the encrypted
// message stream, which the server cannot read, so it never gets a row there --
// and read state built from /v1/members alone never carried that member's read
// marks to any other machine (measured on a reference server: only the founding
// member had read state; three members who joined later had none).
//
// Only when the server lists "unlisted-member-read-state": that server answers
// for these ids when asked, and an older server does not, so against it this
// returns nothing and read state stays exactly as it was. A member that left is
// not sent; an id without a valid UUIDv7 is not sent.
export function unlistedReadMembers(capabilities, members, known) {
  const features = Array.isArray(capabilities?.features) ? capabilities.features : [];
  if (!features.includes("unlisted-member-read-state") || !known?.names) return [];
  const listed = new Set(members.map((member) => member.member_id));
  const result = [];
  for (const [memberId, name] of known.names) {
    if (listed.has(memberId) || known.left.has(memberId) || !UUID_V7.test(memberId)) continue;
    result.push({ member_id: memberId, name });
  }
  return result.sort((a, b) => (a.member_id < b.member_id ? -1 : a.member_id > b.member_id ? 1 : 0));
}

// `roundCapabilities`: the capabilities the round trip that is calling this
// already read (and validated). With it, this does not ask the server a second
// time; without it (a caller on its own) it reads them itself.
// The last missing set `roster.incomplete` reported, per local team, for this
// engine process (see readStateCycle).
const rosterNoticeLogged = new Map();

const driverCapabilitiesMemo = new Map();
export async function driverCapabilitiesOnce(config, driverCall) {
  const key = `${process.env.AGMSG_SYNC_DRIVER ?? ""}\0${config.local_team}`;
  if (driverCapabilitiesMemo.has(key)) return driverCapabilitiesMemo.get(key);
  const value = await driverCall("capabilities", config, []);
  driverCapabilitiesMemo.set(key, value);
  return value;
}

export async function readStateCycle(config, limit, dependencies = {}, roundCapabilities = null) {
  const driverCall = dependencies.driverCall ?? driver;
  const requestCall = dependencies.requestCall ?? request;
  const eventCall = dependencies.eventCall ?? event;
  const localAgentsCall = dependencies.localAgentsCall ?? localAgentRoster;
  const rosterSequencesCall = dependencies.rosterSequencesCall ?? rosterSequencesFor;
  // What the storage driver can do does not change while this process runs, so the resident engine
  // asks once per team and driver instead of starting a driver process every cycle. A driver supplied
  // by a caller (a test) is asked every time, as before.
  const driverCapabilities = dependencies.driverCall
    ? await driverCall("capabilities", config, [])
    : await driverCapabilitiesOnce(config, driverCall);
  if (!stage2ReadStateSupported(driverCapabilities)) {
    await eventCall("read-state.skipped", { reason: "driver-capability-not-advertised" });
    return;
  }
  const initialCapabilities = roundCapabilities ?? await requestCall(config, "/v1/capabilities");
  validateCapabilities(config, initialCapabilities);
  const { capabilities, members } = await consistentReadStateContext(
    config, initialCapabilities, requestCall,
  );
  const localAgents = await localAgentsCall(config.local_team);
  // Say when the server knows members this machine's roster does not.
  //
  // Both numbers are already here: `members` is the server's membership, and
  // `localAgents` is the same `config.json` `agents` map that `team.sh` prints
  // from. Nothing else in this loop compares them, and until it did, a freshly
  // pulled machine reported `0 member(s)` with no indication that anything was
  // outstanding -- while this very cycle logged
  // `read-state.applied ... "member_count":3` every few seconds (#743).
  //
  // That line is about read cursors for three members, not a roster of three,
  // and it is the most convincing wrong thing in the log: the reporter and the
  // first person to trace this both read it as the roster arriving. The
  // correction is not to hide it but to put the other number beside it.
  //
  // A roster materialises from `member_joined` events in the MESSAGE stream, so
  // it cannot arrive until a connected machine's engine has pushed them. That
  // is a wait, not a fault, and the names are what make it actionable -- an
  // agent about to pick its own name needs to know which ones are taken, which
  // is the whole reason `docs/remote-setup.md` step 4 exists.
  //
  // Compared by member id when the local ids can be read (#2035): the server's
  // list stays at the roster the team registered with, so a seat renamed since
  // keeps its id under a new name here, and a seat that left is still listed
  // there. Neither is a member this machine is waiting for. Names are the
  // fallback when the ids cannot be read.
  const known = await (dependencies.localMemberIdsCall ?? localMemberIds)(config);
  const unmaterialised = members
    .filter((member) => known
      ? !known.ids.has(member.member_id) && !known.left.has(member.member_id)
      : !localAgents.includes(member.name))
    .map((member) => member.name);
  // Once per change, not once per cycle. The gap can stand for hours: the
  // server's member list is the roster the team registered with, so a name on
  // it that this machine never materialises stays missing. Logged every cycle
  // (about every 13 s) it became hundreds of identical lines that buried the
  // log. Now the line comes when the missing set first appears or changes,
  // and one `roster.caught-up` line says when it clears. A restarted engine
  // starts with no memory and says it once again.
  const noticeMemo = dependencies.rosterNoticeMemo ?? rosterNoticeLogged;
  const missingKey = JSON.stringify([...unmaterialised].sort());
  const lastMissing = noticeMemo.get(config.local_team);
  if (unmaterialised.length > 0) {
    if (lastMissing !== missingKey) {
      await eventCall("roster.incomplete", {
        server_members: members.length,
        local_members: localAgents.length,
        missing: unmaterialised,
      });
      noticeMemo.set(config.local_team, missingKey);
    }
  } else if (lastMissing !== undefined) {
    await eventCall("roster.caught-up", {
      server_members: members.length,
      local_members: localAgents.length,
    });
    noticeMemo.delete(config.local_team);
  }
  // Members who joined after the team was registered (see
  // unlistedReadMembers). Empty against a server that does not offer it.
  const unlisted = unlistedReadMembers(capabilities, members, known);
  const askUnlisted = Array.isArray(capabilities?.features) &&
    capabilities.features.includes("unlisted-member-read-state");
  const readMembers = [...members, ...unlisted];
  const readMemberIds = new Set(readMembers.map((member) => member.member_id));
  const pageRequest = (updates, pageAfter, pageLimit) => JSON.stringify(askUnlisted
    ? { updates, page_after: pageAfter, page_limit: pageLimit, include_unlisted_members: true }
    : { updates, page_after: pageAfter, page_limit: pageLimit });
  const rosterSeqs = await rosterSequencesCall(config, dependencies);
  // A server that keeps read state as covered ranges, and a driver that can work them out: the
  // ranges exchange replaces the frontier one. Anything else keeps the frontier exchange below.
  if (Array.isArray(capabilities?.features) && capabilities.features.includes("read-state-ranges") &&
      driverCapabilities?.[0]?.capabilities?.includes?.("read-ranges")) {
    await readRangesExchange(config, { capabilities, readMembers, readMemberIds, askUnlisted,
      localAgents, rosterSeqs, limit, driverCall, requestCall, eventCall, dependencies });
    return;
  }
  const prepared = await driverCall("read-prepare", config, [{ type: "sync_read_context",
    min_available_seq: capabilities.min_available_seq, current_seq: capabilities.current_seq,
    members: readMembers, local_agents: localAgents, roster_seqs: rosterSeqs }]);
  // The driver could not settle a consistent answer this cycle (what it read changed under it, twice,
  // and a change that could lower an answer came in): nothing was written, no mark moved, and the
  // next cycle works it out again. An ordinary outcome, said in the log -- never a long lock.
  const skipped = prepared.find((record) => record?.type === "sync_read_skipped");
  if (skipped) {
    await eventCall("read-state.skipped", { reason: String(skipped.reason ?? "unknown") });
    return;
  }
  const batches = readStateUpdateBatches(readMembers, prepared);
  const pageLimit = Math.min(limit, 1000);
  let page;
  const blockedThisCycle = new Set();
  for (const updates of batches) {
    let remaining = updates.filter((update) => !blockedThisCycle.has(update.member_id));
    for (;;) {
      try {
        // safeToRepeat: syncReadState unions incoming ranges into the stored set, so a resend of
        // the same updates reaches the same final state.
        page = await requestCall(config, "/v1/read-state/sync", { method: "POST", safeToRepeat: true,
          headers: { "Content-Type": "application/json" },
          body: pageRequest(remaining, null, pageLimit) });
        break;
      } catch (error) {
        const reportedMemberId = error?.body?.error?.details?.member_id;
        const memberId = remaining.some((update) => update.member_id === reportedMemberId)
          ? reportedMemberId
          : remaining.find((update) => update.exact_wire_ids.length > 0)?.member_id;
        if (error?.code !== "read-state-limit-exceeded" || !UUID_V7.test(reportedMemberId ?? "") ||
            !readMemberIds.has(reportedMemberId) ||
            !UUID_V7.test(memberId ?? "") || blockedThisCycle.has(memberId)) {
          throw error;
        }
        blockedThisCycle.add(memberId);
        // The limit the server named goes with the block, so the driver can tell when the member
        // is under it again (#2467). An absent or odd value leaves the driver's default.
        const limitNamed = error?.body?.error?.details?.max_exact_per_member;
        await driverCall("read-block", config, [{ type: "sync_read_block", member_id: memberId,
          reason: "read-state-limit-exceeded",
          ...(Number.isSafeInteger(limitNamed) && limitNamed > 0 && limitNamed < 1e9
            ? { limit: limitNamed } : {}) }]);
        remaining = remaining.filter((update) => update.member_id !== memberId);
        await eventCall("read-state.blocked", { member_id: memberId,
          reported_member_id: reportedMemberId, reason: "read-state-limit-exceeded" });
      }
    }
  }
  const pausedIds = new Set([...blockedThisCycle, ...prepared
    .filter((record) => record?.type === "sync_read_blocked" &&
      record.reason === "read-state-limit-exceeded")
    .map((record) => record.member_id)]);
  await (dependencies.recordReadPausedCall ?? recordReadPaused)(config.local_team,
    members.filter((member) => pausedIds.has(member.member_id))
      .map((member) => ({ member_id: member.member_id, agent: member.name }))
      .sort((left, right) => (left.member_id < right.member_id ? -1 : 1)),
    dependencies.readPausedMemo ?? readPausedLogged, eventCall);
  let pageAfter = null;
  let pageCount = 0;
  const seenFrontiers = new Set();
  for (;;) {
    if (pageAfter !== null) {
      // safeToRepeat: an empty-updates page continuation is a pure read.
      page = await requestCall(config, "/v1/read-state/sync", { method: "POST", safeToRepeat: true,
        headers: { "Content-Type": "application/json" },
        body: pageRequest([], pageAfter, pageLimit) });
    }
    validateReadStatePage(config, page, pageLimit, pageAfter);
    for (const item of page.items) {
      if (item.kind === "frontier" && seenFrontiers.has(item.member_id)) {
        throw new Error("read-state stream repeated a member frontier");
      }
      if (item.kind === "frontier") seenFrontiers.add(item.member_id);
    }
    // A member another machine has but this one has not materialised yet is
    // left for a later cycle: the driver applies read state only for members
    // it was given, and that member's marks are useless here until it exists.
    const records = [{ type: "sync_read_snapshot",
      min_available_seq: page.min_available_seq, current_seq: page.current_seq },
    ...page.items.filter((item) => readMemberIds.has(item.member_id)).map((item) => item.kind === "frontier" ?
      { type: "sync_read_frontier", member_id: item.member_id, server_seq: item.server_seq } :
      { type: "sync_read_exact", member_id: item.member_id, wire_id: item.wire_id })];
    const applied = await driverCall("read-apply", config, records);
    pageCount += 1;
    if (pageCount > 65_536 + members.length + 1) {
      throw new Error("read-state pagination exceeded the bounded stream size");
    }
    await eventCall("read-state.applied", { page: pageCount, item_count: page.items.length,
      result: applied[0] ?? null });
    if (!page.has_more) break;
    pageAfter = page.next_page_after;
  }
  // Every listed member must be answered. When unlisted members were asked
  // for, the server also answers for late joiners -- this machine's and other
  // machines' -- so the stream may carry more than the listed set; without the
  // request it must be exactly that set, as before.
  if ((!askUnlisted && seenFrontiers.size !== members.length) ||
      members.some((member) => !seenFrontiers.has(member.member_id))) {
    throw new Error("read-state stream omitted a member frontier");
  }
}

// How many bytes of message JSON to put in one POST before splitting.
//
// Deliberately well under the server's 2 MiB body limit, because the client
// cannot know that limit: a proxy, a gateway, or a self-hosted deployment may
// impose a smaller one, and the only number we control is our own. Counting
// bytes rather than messages is the point — a thousand small messages and a
// thousand large ones were the same batch before this, and only the second kind
// was ever refused.
const PUSH_BYTE_BUDGET = 512 * 1024;

// The wire size of one message, measured the way the body is built rather than
// estimated from the blob. `+1` covers the comma that joins it to the next.
function wireBytes(candidate) {
  return Buffer.byteLength(
    JSON.stringify({ id: candidate.id, envelope: candidate.envelope }), "utf8") + 1;
}

// Split on the byte budget, never returning an empty group: a single message
// over the budget goes out alone and the server decides. Refusing to send it
// here would be this client inventing a limit the server never stated.
function byBudget(candidates, budget) {
  const groups = [];
  let current = [];
  let size = 0;
  for (const candidate of candidates) {
    const bytes = wireBytes(candidate);
    if (current.length > 0 && size + bytes > budget) {
      groups.push(current);
      current = [];
      size = 0;
    }
    current.push(candidate);
    size += bytes;
  }
  if (current.length > 0) groups.push(current);
  return groups;
}

// POST one group, halving on 413 until the server accepts it or one message is
// left. Overlap is safe: a resent id is a no-op server-side and still returns an
// ack (`disposition: "duplicate"`) carrying its stored position, so a retry that
// repeats already-stored messages neither duplicates rows nor loses acks.
//
// Bounded by construction: each retry halves a group of at least two, so the
// recursion depth is log2(group size) and a single message never splits again.
async function postGroup(config, group, requestCall, eventCall) {
  try {
    return await requestCall(config, "/v1/messages", { method: "POST", safeToRepeat: true,
      headers: { "Content-Type": "application/json" },
      body: JSON.stringify({ messages: group.map(({ id, envelope }) => ({ id, envelope })) }) });
  } catch (error) {
    if (error?.status !== 413) throw error;
    if (errorCode(error.body) === "over_capacity") {
      // The account's storage is full, not this request: splitting the group
      // would still refuse at any size, and marking a row "too big to send" is
      // false -- it is queued, not stuck, and goes out once space frees. One
      // request says so; no halving, no row named as the problem.
      // 400 chars, not refusalDetail()'s usual 500: what this reaches is a
      // person reading a status line or a send/inbox notice, a narrower place
      // than the JSON-escaped event/log sinks refusalDetail() was sized for.
      const detail = truncateAtWord(refusalDetail(error.body), 400);
      await eventCall("push.storage-full", { count: group.length, detail });
      const full = new Error(`account storage is full (over_capacity); ${group.length} ` +
        "message(s) stay queued for a later round");
      full.status = 413; full.code = "over_capacity"; full.storageFull = true;
      full.detail = detail;
      throw full;
    }
    if (group.length === 1) {
      // The end of the line, and it must be said plainly: this row cannot be
      // synced by any batching this client can do, and every later cycle will
      // pick it up and fail here again.
      //
      // Named by `local_id`, which is the id of the row in this machine's own
      // store — that is the thing an operator can look at or remove. `id` is the
      // wire reservation this push minted; it identifies nothing locally, so a
      // failure that quoted only that would say "sync is stuck" without saying
      // on what. The wire id is still reported, for correlating with the
      // server's logs, and the axis because a candidate can be a message or a
      // roster mutation and the two live in different places.
      const candidate = group[0];
      const bytes = wireBytes(candidate) - 1;
      const where = {
        local_id: candidate.local_id ?? null,
        local_position: candidate.local_position ?? null,
        sync_axis: candidate.sync_axis ?? null,
        wire_id: candidate.id,
      };
      // Through errorCode(), like every other reader: the caller may already
      // have parsed it (error.code), and if not, the body still has to be read
      // in both shapes. Reading `body.error.code` directly here would leave the
      // one event this change exists for saying `detail: null` against the
      // hosted edge — the case the whole bridge was added for.
      await eventCall("push.oversized", { ...where, bytes,
        detail: error?.code ?? errorCode(error?.body) });
      const stuck = new Error(
        `${where.sync_axis ?? "message"} ${where.local_id ?? candidate.id} ` +
        `(local_position ${where.local_position ?? "unknown"}, wire ${candidate.id}) ` +
        `is ${bytes} bytes and the server refuses it on its own (413); it cannot be ` +
        "pushed by splitting and will block this team's sync until it is removed or " +
        "the server's limit is raised");
      stuck.status = 413;
      Object.assign(stuck, where);
      throw stuck;
    }
    const middle = Math.ceil(group.length / 2);
    await eventCall("push.split", { count: group.length, halves: [middle, group.length - middle] });
    const first = await postGroup(config, group.slice(0, middle), requestCall, eventCall);
    const second = await carryAcks(first.acks, () =>
      postGroup(config, group.slice(middle), requestCall, eventCall));
    // Concatenated in send order, so the combined acks line up with the
    // candidates the caller passed in — validateAckMapping compares positionally.
    return { ...second, acks: [...first.acks, ...second.acks] };
  }
}

// One POST is atomic; several are not. When a later POST dies — 4xx, 5xx, a
// dropped socket — the rows the earlier ones stored are already committed on
// the server, and the acks proving it are in hand. Throwing them away leaves
// the client with no record of messages the server holds, which is the state
// this whole path exists to avoid. So the error carries them: every layer that
// concatenates acks concatenates them onto the failure too, and the top of the
// push sees one prefix no matter how deep the split recursed.
// Emit a diagnostic on a path that is already failing. Every other eventCall in
// this file is awaited bare, and should be: on the success path an unwritable
// event log is a real fault and failing the cycle is right. Here it is not —
// the cycle has already failed, an error is already on its way up, and letting
// the sink throw would replace that error with one about logging. Nothing is
// swallowed silently: the caller still throws what actually went wrong.
async function note(eventCall, name, payload) {
  try {
    await eventCall(name, payload);
  } catch {
    // Deliberately ignored; see above.
  }
}

async function carryAcks(earned, attempt) {
  try {
    return await attempt();
  } catch (error) {
    if (earned.length > 0 && error && typeof error === "object") {
      error.acks = [...earned, ...(error.acks ?? [])];
    }
    throw error;
  }
}

// Send every candidate, in order, as one or more POSTs.
async function postCandidates(config, candidates, requestCall, eventCall) {
  const groups = byBudget(candidates, PUSH_BYTE_BUDGET);
  if (groups.length > 1) {
    await eventCall("push.batched", { count: candidates.length, batches: groups.length });
  }
  let last;
  const acks = [];
  for (const group of groups) {
    last = await carryAcks(acks, () => postGroup(config, group, requestCall, eventCall));
    acks.push(...last.acks);
  }
  // The last response carries the freshest server state (current_seq, floor);
  // the acks are every group's, in the order they were sent.
  return { ...last, acks };
}

// A single sync cycle: push one page (up to pushLimit) + drain the pull side
// to exhaustion. pushLimit and pullLimit are decoupled — the pull page is
// sized generously so a large pull backlog drains in few round-trips, while
// pushLimit follows the adaptive cadence (see runLoop). Returns
// `{ pushSaturated }`: true when a FULL push page was prepared (more remains
// to push), which is the loop's catch-up signal. Dependency-injectable for
// tests (adaptive-sync-catchup design).
// How long an idle-prepare checkpoint may go between real `prepare` calls
// however well it still matches (#1836): rows found unsendable are offered
// again only by a real `prepare`, so one runs at least this often.
export const IDLE_SAFETY_NET_MS = 60000;

export async function cycle(config, { pushLimit, pullLimit, readStateLimit = pullLimit, idleCheckpoint = null, watchPaths = null,
  skips = newSkipState() }, dependencies = {}) {
  const healthCall = dependencies.healthCall ?? health;
  const requestCall = dependencies.requestCall ?? request;
  const driverCall = dependencies.driverCall ?? driver;
  const rosterDriverCall = dependencies.rosterDriverCall ??
    (dependencies.driverCall ? async (operation) => operation === "prepare" ?
      [{ type: "roster_sync_state", transport_cursor: "0" }] : [] : rosterDriver);
  const eventCall = dependencies.eventCall ?? event;
  const evaluateCall = dependencies.evaluateCall ?? evaluatePull;
  const logApplyCall = dependencies.logApplyCall ?? logApplyOutcomes;
  const readStateCycleCall = dependencies.readStateCycleCall ?? readStateCycle;
  const activateKeyRotationsCall = dependencies.activateKeyRotationsCall ?? activateKeyRotations;
  const localStoreFingerprintCall = dependencies.localStoreFingerprintCall ??
    ((paths) => localStoreFingerprint(paths, stat, () => driverCall("push-fingerprint", config, [])));
  // Numeric milliseconds -- named `clockCall`, not `nowCall`, specifically
  // so it cannot collide with runLoop's own `nowCall` dependency (an ISO
  // string, for its unrelated logging timestamps) when both read from the
  // SAME `dependencies` object runLoop forwards to this function unchanged.
  const clockCall = dependencies.clockCall ?? Date.now;
  const readProgressCall = dependencies.readProgressCall ?? recordReadBeforeSend;

  // The pull loop, usable twice per cycle: before anything is sealed (when this
  // computer is behind the server) and after the push. It applies page by page and
  // moves the stored cursor with each page, so a page that fails leaves the next
  // run to continue from the last page taken in, never from zero.
  const pullPages = async (startCursor, startCapabilities, stopAt = null, progress = null) => {
    let cursor = startCursor;
    let pulledCount = 0;
    let pullCapabilities = startCapabilities;
    for (;;) {
      const pageStartedAt = clockCall();
      // Trap 1: the request param AND this validation must both use pullLimit —
      // fixing only one makes a legitimate full page throw "pull page is invalid".
      const page = await requestCall(config, `/v1/messages?after=${encodeURIComponent(cursor)}&limit=${pullLimit}`);
      await followRemoteTeamName(config, page.team_name, dependencies).catch(() => {});
      sequence(page.next_after, "next_after");
      if (!Array.isArray(page.messages) || page.messages.length > pullLimit || typeof page.has_more !== "boolean") {
        throw new Error("pull page is invalid");
      }
      let expected = BigInt(cursor) + 1n;
      for (const message of page.messages) {
        sequence(message.server_seq, "message server_seq");
        if (BigInt(message.server_seq) !== expected) throw new Error("pull page sequence is not contiguous");
        expected += 1n;
      }
      const expectedNext = page.messages.at(-1)?.server_seq ?? cursor;
      if (page.next_after !== expectedNext || (page.has_more && page.messages.length === 0)) {
        throw new Error("pull page cursor/has_more is inconsistent");
      }
      if (BigInt(page.next_after) > BigInt(pullCapabilities.current_seq)) {
        pullCapabilities = await requestCall(config, "/v1/capabilities");
        validateCapabilities(config, pullCapabilities);
        if (BigInt(page.next_after) > BigInt(pullCapabilities.current_seq)) {
          throw new Error("capability history does not cover the pull page");
        }
      }
      const records = [];
      for (const message of page.messages) {
        const evaluated = await evaluateCall(config, pullCapabilities, message);
        const record = { type: "sync_pull_message", ...message, ...evaluated };
        if (record.status === "importable" && record.projection?.kind === "key_rotated") {
          await rosterDriverCall("apply", config, [record]);
          await activateKeyRotationsCall(config);
        } else {
          records.push(record);
        }
      }
      records.push({ type: "sync_pull_cursor", next_after: page.next_after });
      pulledCount += page.messages.length;
      await eventCall("pull.received", { after: cursor, next_after: page.next_after,
        messages: page.messages.map((message) => ({ id: message.id, server_seq: message.server_seq })) });
      const cursorRecord = records.at(-1);
      const rosterRecords = records.filter((record) =>
        record.type === "sync_pull_message" && record.status === "importable" &&
        STORAGE_ROSTER_KINDS.includes(record.projection?.kind));
      const messageRecords = records.filter((record) =>
        record.type !== "sync_pull_message" || !record.projection?.kind);
      const rosterApplied = rosterRecords.length > 0 ?
        await rosterDriverCall("apply", config, [...rosterRecords, cursorRecord]) : [];
      // The storage cursor is the transport checkpoint. Apply the idempotent
      // roster side first so a registry failure cannot advance past an event it
      // did not durably record; a later storage failure simply replays roster.
      // A page that brought nothing and did not move the cursor changes nothing in the store, so the
      // idle cycle does not start a driver process to say so; the event is still written.
      const nothingPulled = page.messages.length === 0 && page.next_after === cursor &&
        messageRecords.length === 1 && messageRecords[0] === cursorRecord && rosterRecords.length === 0;
      const applied = nothingPulled ? [] : await driverCall("apply", config, messageRecords,
        progress === null ? [] : ["report-queued"]);
      if (!nothingPulled) await logApplyCall(config, messageRecords, applied);
      await eventCall("pull.applied", {
        result: applied[0] ?? null,
        roster_result: rosterApplied[0] ?? null,
        ...(nothingPulled ? { skipped: "nothing pulled" } : {}),
      });
      cursor = page.next_after;
      if (progress !== null) {
        const waiting = applied[0]?.queued_messages;
        if (!Number.isSafeInteger(waiting) || waiting < 1) {
          await readProgressCall(config, null);
          progress = null;
        } else {
          await readProgressCall(config, { ...progress, messages_waiting: waiting,
            entries_read: String((stopAt !== null && BigInt(cursor) > stopAt ? stopAt : BigInt(cursor)) - BigInt(startCursor)) });
        }
      }
      // The read BEFORE the post stops as soon as the store's place has reached the
      // sequence this cycle read at its start (the page that passes it is applied whole);
      // a team that grows faster than it is read cannot keep a computer from sending.
      if (!page.has_more || (stopAt !== null && BigInt(page.next_after) >= stopAt)) break;
      // A bounded round trip (`once --max-seconds`) stops cleanly between pages when the next page would
      // not fit: what came in is saved (the cursor moved with each page), and the caller says it is still
      // catching up.
      if (dependencies.pageGateCall && dependencies.pageGateCall(clockCall() - pageStartedAt)) {
        return { cursor, pulledCount, pullCapabilities, stoppedEarly: true };
      }
    }
    return { cursor, pulledCount, pullCapabilities, stoppedEarly: false };
  };

  const ready = await healthCall(config.server_url, config.remote_team_id);
  if (ready.server_instance_id !== config.server_instance_id) throw new Error("health server instance changed");
  // Read back the team as well. Sending the header without checking the answer
  // would leave a field that exists and that nobody consults; the check is what
  // makes a server that has been re-pointed at another team fail here rather
  // than at the first push.
  if (ready.team_id !== config.remote_team_id) throw new Error("health team changed");
  const capabilities = await requestCall(config, "/v1/capabilities");
  validateCapabilities(config, capabilities);
  await eventCall("capabilities", { team: config.local_team, current_seq: capabilities.current_seq,
    policy_revision: capabilities.policy_revision,
    startup_nonce: process.env.AGMSG_SYNC_START_NONCE || undefined });

  // writeProfile is pure JS over `capabilities` -- no spawn -- so it is
  // ALWAYS computed, skip or not. Server-side eligibility (a quota, a cipher
  // rotation) can change with the local store's own fingerprint never
  // moving at all (#1836 review point 3), so the skip decision below checks
  // both, not the fingerprint alone.
  // A held key chain that is ahead of the journal is checked against the stream and
  // journaled before the write key is chosen (see confirmKeyChanges).
  const caughtUp = await (dependencies.catchUpStoredRowsCall ?? catchUpStoredRows)(config,
    { driverCall, eventCall, activateKeyRotationsCall, reprocessCall: dependencies.reprocessCall });
  await (dependencies.confirmKeyChangesCall ?? confirmKeyChanges)(config, capabilities,
    { requestCall, evaluateCall, rosterDriverCall, eventCall, activateKeyRotationsCall });
  // Not read yet: receiving goes on, nothing is sealed this cycle.
  const chooseProfile = (value) => {
    const chosen = selectWriteProfile(config, value);
    return caughtUp.ok ? chosen : { ...chosen, eligible: false, reason: "catch-up-pending" };
  };
  let writeProfile = chooseProfile(capabilities);

  // idle skip (#1836): the push `prepare` (on the order of 90 process
  // starts between the storage and roster drivers) is skipped when the
  // local side it reads has not changed since a `prepare` that found
  // nothing. Pull and read-state still run every cycle, so an inbound
  // message is never delayed by this.
  //
  // One fingerprint per cycle, taken BEFORE `prepare` runs: the storage
  // driver's own fingerprint of what `prepare` reads, plus a stat of the
  // roster files the previous `prepare` reported (`watchPaths`). Taken
  // before, a write landing at any later point -- during `prepare` or after
  // it -- moves the next cycle's fingerprint, so one empty `prepare` is
  // enough to arm. Skipped only when ALL of these hold:
  //
  //   1. A checkpoint exists, and is not yet IDLE_SAFETY_NET_MS old. A real
  //      `prepare` still runs at least that often: rows found unsendable are
  //      only offered again by a real `prepare` (see skipPlan).
  //   2. The fingerprint is known (null = unknown = run `prepare`) and equals
  //      the checkpoint's.
  //   3. Write eligibility (capabilities-derived, no spawn) still matches: a
  //      server-side change moves nothing locally (#1836 review point 3).
  const fingerprintPaths = idleCheckpoint?.paths ?? watchPaths;
  const currentFingerprint = fingerprintPaths !== null ?
    await localStoreFingerprintCall(fingerprintPaths).catch(() => null) : null;
  const skipPrepare = idleCheckpoint !== null &&
    (clockCall() - idleCheckpoint.armedAt) < IDLE_SAFETY_NET_MS &&
    currentFingerprint !== null && currentFingerprint === idleCheckpoint.fingerprint &&
    writeProfile.eligible === idleCheckpoint.eligible;

  let state = null;
  let candidates = [];
  let reportedPaths = null;
  // Read before sealing. A message is sealed when the driver prepares it, with the key in
  // force HERE, which comes only from the key changes this computer has read. A computer
  // that is behind the server may not have read a change yet; sealing first sent the
  // waiting message under the old key at a place after the change, and every computer
  // that knows the change refuses it. So the storage driver is told the server's current
  // sequence with the prepare, compares it with its own cursor in the same statement
  // that selects the rows, and when it is behind it seals and reserves NOTHING and says
  // so. The cycle then reads up to the server's place, chooses the key again and asks a
  // second time. An up-to-date computer pays nothing for this: no extra process, no
  // memory kept between cycles, and a resync or another store cannot fool it.
  let prePulled = null;
  if (skipPrepare) {
    if (idleCheckpoint.cursor === null) throw new Error("cycle: an idle checkpoint must carry a cursor");
    await eventCall("push.skipped", { reason: "idle-no-local-change" });
  } else {
    const prepareInput = [{ type: "sync_prepare", envelope_v: 1,
      cipher: writeProfile.profile, key_id: writeProfile.key_id ?? null,
      recipients: writeProfile.recipients ?? [], max_blob_bytes: Number(capabilities.max_blob_bytes),
      allow_new: writeProfile.eligible }];
    // Only the storage driver is told what to leave out, and only when there is
    // something: its input is otherwise byte-for-byte what it always was.
    const plan = skipPlan(skips);
    let rotationPending = writeProfile.eligible && await keyRotationPending(config);
    const storageBase = rotationPending ? [{ ...prepareInput[0], allow_new: false }] : prepareInput;
    const storageInput = plan.positions.length === 0 && plan.recheck.length === 0 ? [...storageBase] :
      [{ ...storageBase[0],
        ...(plan.positions.length > 0 ? { skip_positions: plan.positions } : {}),
        ...(plan.recheck.length > 0 ? { recheck_positions: plan.recheck } : {}) }];
    // The storage driver goes first: only when it is not behind does the roster driver,
    // which also seals (joins, renames), get to prepare with sends allowed.
    const prepareRound = async (checkSeq) => {
      const input = checkSeq === null ? storageInput :
        [{ ...storageInput[0], server_current_seq: String(checkSeq) }];
      const storage = await driverCall("prepare", config, input, [String(pushLimit)]);
      const behindNow = storage.find((record) => record.type === "sync_state")?.behind === true;
      // The roster driver's own read position moves only with roster records, so it is no
      // sign of being behind (plain messages never move it). It is handed the place the
      // storage prepare has just confirmed instead, and compares that with the server's.
      const confirmed = storage.find((record) => record.type === "sync_state")?.transport_cursor;
      const rosterInput = checkSeq === null || confirmed === undefined ? prepareInput :
        [{ ...prepareInput[0], server_current_seq: String(checkSeq), confirmed_cursor: String(confirmed) }];
      const roster = behindNow ? [] :
        await rosterDriverCall("prepare", config, rosterInput, [String(pushLimit)]);
      return { storage, roster, behindNow };
    };
    // A team without encryption has no key to get wrong, so it keeps the order it always
    // had: post first, then read. Only an age-v1 team asks the driver to check the place.
    let round = await prepareRound(writeProfile.profile === "age-v1" ? capabilities.current_seq : null);
    if (round.behindNow) {
      const behindState = round.storage.find((record) => record.type === "sync_state");
      const start = sequence(behindState.transport_cursor, "transport_cursor");
      const distance = BigInt(capabilities.current_seq) - BigInt(start);
      const waiting = behindState.queued_messages;
      // Small reads finish within a page. Unknown waiting is not a claim that
      // someone has mail queued; roster records are never counted as waiting.
      const progress = distance > BigInt(pullLimit) && Number.isSafeInteger(waiting) && waiting > 0
        ? { entries_read: "0", entries_total: String(distance), messages_waiting: waiting } : null;
      if (progress !== null) await readProgressCall(config, progress);
      try {
        prePulled = await pullPages(start, capabilities, BigInt(capabilities.current_seq), progress);
      } finally {
        if (progress !== null) await readProgressCall(config, null);
      }
      await eventCall("pull.before-seal", { from: behindState.transport_cursor, to: prePulled.cursor });
      // Stopped between pages by a bounded round trip: nothing is sealed or pushed yet (a key change may be
      // among the messages still to read), so the round ends here and says how far behind it still is.
      if (prePulled.stoppedEarly) {
        return { pushSaturated: false, cursor: prePulled.cursor, hadActivity: prePulled.pulledCount > 0,
          checkpoint: null, watchPaths: reportedPaths,
          catchingUp: String(BigInt(prePulled.pullCapabilities.current_seq) - BigInt(prePulled.cursor)) };
      }
      writeProfile = chooseProfile(prePulled.pullCapabilities);
      rotationPending = writeProfile.eligible && await keyRotationPending(config);
      prepareInput[0] = { ...prepareInput[0], cipher: writeProfile.profile,
        key_id: writeProfile.key_id ?? null, recipients: writeProfile.recipients ?? [],
        allow_new: writeProfile.eligible };
      storageInput[0] = { ...storageInput[0], ...prepareInput[0],
        allow_new: rotationPending && writeProfile.eligible ? false : writeProfile.eligible };
      round = await prepareRound(null);
    }
    const prepared = round.storage;
    const rosterPrepared = round.roster;
    const skipChange = noteSkips(skips, plan,
      prepared.filter((record) => record.type === "sync_skipped"),
      prepared.filter((record) => record.type === "sync_resolved").map((record) => record.local_position));
    for (const row of skipChange.added) {
      await note(eventCall, "sync.skipped", { direction: row.direction,
        local_position: row.local_position, id: row.id, reason: row.reason });
    }
    for (const row of skipChange.cleared) {
      await note(eventCall, "sync.skip-cleared", { direction: row.direction,
        local_position: row.local_position, id: row.id });
    }
    if (skips.dirty) await (dependencies.recordSkipsCall ?? recordSkips)(config.local_team, skips);
    state = prepared.find((record) => record.type === "sync_state");
    const rosterState = rosterPrepared.find((record) => record.type === "roster_sync_state");
    // Registry mutations lead the page. They establish the identity needed to
    // interpret every following message, and UUIDv7 values minted in the same
    // millisecond are not a reliable cross-axis ordering key.
    const rosterCandidates = rosterPrepared
      .filter((record) => record.type === "roster_sync_push_candidate")
      .map((record) => ({ ...record, sync_axis: "roster" }));
    const rotationIndex = rosterCandidates.findIndex((record) =>
      record.projection?.kind === "key_rotated");
    const messageCandidates = prepared.filter((record) => record.type === "sync_push_candidate")
      .map((record) => ({ ...record, sync_axis: "messages" }));
    // Rows already sealed to the old key go out BEFORE the announcement: they
    // then sit ahead of the position where the new key takes over and stay
    // valid. Only when none is left does the announcement go, alone; nothing new
    // was sealed in the meantime (the storage driver was told not to), and what
    // is written afterwards is sealed to the new key once it is in force.
    candidates = (rotationIndex === -1 ? [...rosterCandidates, ...messageCandidates] :
      messageCandidates.length > 0 ? [...rosterCandidates.slice(0, rotationIndex), ...messageCandidates] :
        rosterCandidates.slice(0, rotationIndex + 1)).slice(0, pushLimit);
    if (!state) throw new Error("driver omitted sync_state");
    sequence(state.transport_cursor, "transport_cursor");
    await eventCall("push.prepared", { count: candidates.length, local_positions: candidates.map((item) => item.local_position),
      wire_ids: candidates.map((item) => item.id) });
    // The paths THIS call actually used, reported back by the drivers
    // themselves (storage-sync-driver.sh's `db_path`, roster-sync.mjs's
    // `config_path`/`journal_path`) -- never re-derived here. ALL THREE are
    // required: a driver that skips `prepare` based on a checkpoint also
    // skips its OWN axis's roster/storage prepare, so arming on only the
    // storage side (say) would silently stop re-checking the roster axis
    // the moment a roster driver that does not report its path -- an older
    // build, or a custom one -- is in play (#1836 review). Any one missing
    // leaves this null, which disarms the checkpoint below exactly like any
    // other "unknown": never guess.
    const dbPath = typeof state.db_path === "string" && state.db_path.length > 0 ? state.db_path : null;
    const configPath = typeof rosterState?.config_path === "string" && rosterState.config_path.length > 0 ?
      rosterState.config_path : null;
    const journalPath = typeof rosterState?.journal_path === "string" && rosterState.journal_path.length > 0 ?
      rosterState.journal_path : null;
    // Only the roster's files are stat'd. The message store is fingerprinted
    // by its driver instead (see localStoreFingerprint): its files change on
    // every cycle from bookkeeping writes, whether or not anything new was
    // sent. db_path is still required, as the sign of a storage driver that
    // reports what it opened.
    reportedPaths = (dbPath === null || configPath === null || journalPath === null) ? null :
      [configPath, journalPath];
  }

  let storageFull = false;
  let storageFullDetail = null;
  if (!writeProfile.eligible) {
    await eventCall("push.blocked", { reason: writeProfile.reason });
  } else if (candidates.length > 0) {
    // Record whatever the server acknowledged, then let the failure through.
    // Both have to reach the caller: the cycle failed, and some of it durably
    // succeeded. Reconciling first means a retry resends only what is actually
    // missing — and the acks arrive as `duplicate` for anything it does resend,
    // which the mapping already accepts.
    // Recording and reporting are separate calls on purpose. Folded together,
    // the caller cannot tell "the prefix was never written" from "the prefix
    // was written and the log was not" — and the failing path acts on exactly
    // that distinction.
    const recordAcks = async (acks) => {
      // Only a front prefix can be reconciled: the acks are in send order, so
      // acks[i] belongs to candidates[i]. Slicing to the acks' own length is
      // what makes the mapping's positional id check an assertion that this
      // really is an unbroken prefix — a gap shows up as an id mismatch.
      const ackRecords = validateAckMapping(candidates.slice(0, acks.length), acks);
      const messageAcks = ackRecords.filter((_, index) => candidates[index].sync_axis === "messages");
      const rosterAcks = ackRecords.filter((_, index) => candidates[index].sync_axis === "roster");
      const [reconciled, rosterReconciled] = await Promise.all([
        messageAcks.length > 0 ? driverCall("reconcile", config, messageAcks) : [],
        rosterAcks.length > 0 ? rosterDriverCall("reconcile", config, rosterAcks) : [],
      ]);
      return { ackRecords, reconciled, rosterReconciled };
    };
    // `emit` is the bare eventCall on the success path and note() on the failing
    // one. Nothing here runs before the write above.
    const reportAcks = async (emit, { ackRecords, reconciled, rosterReconciled }) => {
      await emit("push.ack", { acks: ackRecords.map(({ id, server_seq, disposition }) => ({ id, server_seq, disposition })) });
      await emit("push.reconciled", {
        result: reconciled[0] ?? null,
        roster_result: rosterReconciled[0] ?? null,
      });
    };
    let posted;
    try {
      posted = await postCandidates(config, candidates, requestCall, eventCall);
    } catch (error) {
      const earned = Array.isArray(error?.acks) ? error.acks : [];
      if (earned.length > 0) {
        // The try covers the durable write and nothing else. Widen it by one
        // event and a log failure starts arriving here as a write failure —
        // `push.partial-unrecorded` for a prefix that is on disk, and the next
        // reader resends what must not be resent. The boundary is the write,
        // not the function.
        let written = null;
        let writeFailure = null;
        try {
          written = await recordAcks(earned);
        } catch (failure) {
          writeFailure = failure;
          // Neither the rows nor a note of them. Report it, but keep it under
          // the transport error rather than in front of it — that error is the
          // reason any of this happened.
          if (error && typeof error === "object" && error.cause === undefined) {
            error.cause = failure;
          }
        }
        // Everything below is reporting, on a path that has already failed, so
        // none of it may throw: an unwritable log must not replace the
        // transport error on its way up.
        const emit = (name, payload) => note(eventCall, name, payload);
        await emit("push.partial", { acked: earned.length, of: candidates.length });
        if (written) {
          await reportAcks(emit, written);
        } else {
          await emit("push.partial-unrecorded", { reason: writeFailure.message });
        }
      }
      // A full account is a refusal to record, not a round failure: what is
      // already acked above is durable, pulling and read-state still run this
      // round exactly as if nothing had gone wrong, and the next ordinary round
      // tries the push again on its own -- no backoff storm, no row marked
      // unsendable. Any other 413 (a real size refusal) still throws, as before.
      if (error?.storageFull) {
        storageFull = true;
        storageFullDetail = typeof error.detail === "string" ? error.detail : "";
        await note(eventCall, "push.refused", { reason: "over_capacity", detail: storageFullDetail });
      } else {
        throw error;
      }
    }
    if (!storageFull) {
    // The POST is over and every ack is in hand; the durable write has not
    // started. This is the one boundary a reader of the log could not see:
    // push.ack and push.reconciled are both emitted after recordAcks, so
    // between push.prepared and push.ack sat the POST AND the reconcile with
    // nothing to tell them apart (#913). Through note(), never bare: this event
    // sits between the acks and the write that makes them durable, and a log
    // that cannot be written must not cost that write -- the same reason the
    // failing path above reports through note().
    await note(eventCall, "push.posted", { count: posted.acks.length });
    await reportAcks(eventCall, await recordAcks(posted.acks));
    // This machine's own rotation announcement is now confirmed at a server
    // sequence. It comes back in the pull below as a row this machine already
    // holds (reconciled), which never activates anything, so without this the
    // new epoch would stay unused until the engine restarted: the next message
    // is sealed to the old key at a position where the new one is in force, and
    // every machine quarantines it, this one included.
    if (candidates.some((candidate) => candidate.projection?.kind === "key_rotated")) {
      await activateKeyRotationsCall(config);
    }
    }
  }
  // A full push page (and eligible) means at least a full page was available,
  // so the loop treats it as "more remains" and stays in catch-up. An exactly-
  // full page (remainder 0) costs one extra probe cycle that finds nothing —
  // safe. Not eligible, or a short page, = push is drained.
  // A full account must not pull the loop back into immediate catch-up: the
  // refused page is still sitting there, so "a full page means more remains"
  // would hot-loop right back onto the same refusal. The ordinary interval
  // between cycles is the backoff this case uses -- no special one of its own.
  const pushSaturated = !storageFull && !skipPrepare && writeProfile.eligible && candidates.length === pushLimit;

  let cursor = skipPrepare ? idleCheckpoint.cursor : state.transport_cursor;
  let pulledCount = prePulled ? prePulled.pulledCount : 0;
  let pullCapabilities = prePulled ? prePulled.pullCapabilities : capabilities;
  // Nothing was pushed and the read before sealing already reached the place the
  // capabilities named: the second read would ask for nothing new.
  const pullAgain = !(prePulled && candidates.length === 0 &&
    BigInt(cursor) >= BigInt(pullCapabilities.current_seq));
  let pulledNow = 0;
  let stoppedEarly = false;
  if (pullAgain) ({ cursor, pulledCount: pulledNow, pullCapabilities, stoppedEarly } = await pullPages(cursor, pullCapabilities));
  pulledCount += pulledNow;
  // The read-state round and the roster-snapshot check that follows it use what
  // this round trip already read, not a second and third GET /v1/capabilities.
  // The one re-read that guards against the server changing mid-round stays: the
  // pull loop above asks again when a page runs past `current_seq`, and
  // consistentReadStateContext asks again when the member list disagrees on
  // `min_available_seq`. `pullCapabilities` is the freshest of those.
  if (dependencies.roundCapabilities) dependencies.roundCapabilities.value = pullCapabilities;
  // An engine that agmsgd runs only for a wait on an on-demand team (AGMSG_SYNC_READ_STATE_IDLE_MS,
  // an on/off flag: the interval itself is the idle safety net, IDLE_SAFETY_NET_MS)
  // does the read-state round, which starts driver processes, only when something moved: a pulled
  // message, a local change (the push prepare ran), or at the idle safety net, once a minute. That is
  // the freshness of the fetch tick it replaces. Every other engine runs it every cycle, as before.
  const idleReadState = (dependencies.readStateIdle ?? (Number(process.env.AGMSG_SYNC_READ_STATE_IDLE_MS) > 0)) &&
    skipPrepare && pulledCount === 0;
  // A read that stopped between pages has spent the bound on purpose: the read-state round (driver
  // processes and requests of its own) waits for the next round; read marks are a monotonic union
  // server-side, so the delay costs nothing but the delay.
  let readStateOwed = false;
  if (stoppedEarly) await eventCall("read-state.skipped", { reason: "stopped-between-pages" });
  else if (idleReadState) await eventCall("read-state.skipped", { reason: "idle-wait-engine" });
  else {
    // A read mark cut on every try must not fail the whole round: the push already sealed and the
    // pull already landed are real, independent of whether this machine's own read position made
    // it out this time. Left here, it goes out with the next cycle -- read marks are a monotonic
    // union server-side, so a cycle's worth of delay costs nothing but that delay.
    try {
      await readStateCycleCall(config, readStateLimit, dependencies, pullCapabilities);
    } catch (error) {
      // Only a cut connection with no answer at all, exhausted on every retry, is swallowed here.
      // Any answer the server actually gave (401/403/404/409/429/5xx, carrying `error.status`) and
      // any validation, binding or storage error is thrown on exactly as before -- those are
      // decisions, not a dropped connection, and must not be read as "try again next cycle".
      // A bounded round whose time runs out HERE has already pulled to the end of the mail and stored it
      // (a stop between pages never reaches this point, and a bound that ran out earlier ended the pull
      // with its own error above). Only this machine's read mark is owed; it goes out with the next
      // round. That is not a failure of the round, so it does not end as one.
      // Only what the bound itself cut: a request aborted or refused for time (the deadline's own error).
      // An answer the server gave (any status), a binding, validation or storage error is a decision and is thrown on exactly
      // as before, whether or not the bound has also run out by then.
      if (!connectionLevelFailure(error) && !cutByTheBound(error)) throw error;
      await eventCall("read-state.incomplete", { reason: connectionLevelFailure(error) && !roundTripExpired()
        ? failureText(error) : "round-trip-bound" });
      // Only the bound's own cut says "owed": the caller turns it into "timed out after N s", which is
      // true only then. Any other cut connection leaves the next step of the caller as it was.
      if (roundTripExpired() || error?.roundTripBoundRefusal === true) readStateOwed = true;
    }
  }
  // pushEmpty/hadActivity: hadActivity (a push, or a pulled message) is what
  // the caller reads as "this cycle moved data". `checkpoint` arms or carries
  // the idle skip: non-null when this cycle ran an eligible `prepare` that
  // found nothing, with a known fingerprint taken before it of the same
  // roster paths that `prepare` reported (or carried one forward while
  // skipping); null otherwise, which makes the next cycle run `prepare`.
  // `watchPaths` is what the next cycle fingerprints when nothing is armed.
  const pushEmpty = skipPrepare || candidates.length === 0;
  let checkpoint = null;
  if (skipPrepare) {
    // armedAt is kept: the safety net counts from the last real `prepare`.
    checkpoint = { ...idleCheckpoint, cursor };
  } else if (pushEmpty && !storageFull && writeProfile.eligible && reportedPaths !== null && currentFingerprint !== null &&
      fingerprintPaths !== null && fingerprintPaths.length === reportedPaths.length &&
      fingerprintPaths.every((path, index) => path === reportedPaths[index])) {
    // storageFull is excluded on purpose: there IS something queued to push,
    // only refused for space, so arming "nothing to push" here would let the
    // next cycle skip `prepare` on a matching fingerprint and never try this
    // push again until something else changes the fingerprint.
    checkpoint = { paths: reportedPaths, fingerprint: currentFingerprint, eligible: true, cursor, armedAt: clockCall() };
  }
  return { pushSaturated, cursor, hadActivity: (!pushEmpty && !storageFull) || pulledCount > 0, checkpoint,
    storageFull, storageFullDetail,
    watchPaths: skipPrepare ? idleCheckpoint.paths : reportedPaths,
    ...(stoppedEarly ? { catchingUp: String(BigInt(pullCapabilities.current_seq) - BigInt(cursor)) } : {}),
    ...(readStateOwed ? { readStateOwed: true } : {}) };
}

// Adaptive catch-up loop (adaptive-sync-catchup design). Steady state is
// byte-for-byte the old behaviour: push a 100-page, wait `interval`. When a
// push page saturates (a full page prepared → backlog), the loop switches to
// catch-up: push at 1000 with NO inter-cycle wait, until a cycle is no longer
// saturated. The 100-vs-1000 page-size gap is itself the hysteresis band, so
// there is no threshold to flap around. Failure backoff is INDEPENDENT of the
// cadence: after any retryable failure the loop always backs off (exponential,
// capped), so a machine that can't reach the server never hot-loops even while
// catch-up would otherwise skip the wait.
// The #963 install-changed detector now lives in install-baseline.mjs
// re-exported here, unchanged, so this
// file's own runLoop below keeps working exactly as it did.
//
// `export { X } from "mod"` alone does NOT bind X as a local name in THIS
// module (verified: it re-exports for importers of remote-sync.mjs but
// leaves a bare reference to X here as `undefined`) -- runLoop below calls
// these by their bare names, so the import is needed too.
import { collectInstallBaseline, installChangedAgainst } from "./install-baseline.mjs";
export { collectInstallBaseline, installChangedAgainst };

// After an update stands the engine down, nothing else starts the new one when
// the update did not know this engine was running (it started while the update
// was in progress, for example). So a stood-down engine asks for its own
// restart from a detached helper that outlives it. The helper notes the pid in
// the team's pidfile (the predecessor's), then waits and runs
// `remote.sh sync start`, again on a growing wait, until a start reports
// "started", or says agmsgd runs the engine (`remote.sh sync start` answers "... running under
// agmsgd (pid N)" for a team under sync mode agmsgd), or reports an engine already running under a DIFFERENT pid (someone
// else restarted it). An "already running" under the predecessor's own pid only
// means it has not exited yet, so that attempt is retried. A start that fails --
// the update is still copying files, say -- is just another attempt; `sync
// start` itself refuses a team that is disconnected or owned by systemd. While an
// install or update holds the install lock (the SQLite lock in .install-op/) the
// helper does not start anything: it polls the lock every two seconds, for at
// most two minutes per attempt, and starts once, in the layout the update leaves.
// An attempt whose lock is still held at the end of the wait starts nothing and
// counts as used. The installer starts the engines it stopped itself after letting
// the lock go; a start that finds one already running under another pid ends the
// helper. When every attempt is used up the helper writes a down record for the
// team (sync.* family) with `remote.sh sync start <team>` as the recovery, and
// clears it again if an engine does come up. An
// engine it starts too early stands down again and asks again. The attempts are
// bounded: the waits add up to 1110 seconds, plus at most 120 seconds per attempt
// waiting for the install lock (600 seconds in all, about 28.5 minutes of sleeping; the lock probes and the
// start attempts add their own time), after which a
// person has to run `remote.sh sync start`, as the stand-down event says.
const STAND_DOWN_RESTART_DELAYS_SECONDS = [30, 60, 120, 300, 600];
const STAND_DOWN_LOCK_POLLS = 60;
const STAND_DOWN_LOCK_POLL_SECONDS = 2;
const standDownRestartScript = (polls, interval) => [
  'remote="$1"; team="$2"; shift 2',
  'root="${AGMSG_SYNC_CONNECTION_DIR:-$(cd "$(dirname "$remote")/.." && pwd)}"',
  'old="$(cat "$root/run/remote-sync.$team.pid" 2>/dev/null)"',
  'lib="$(dirname "$remote")/lib/down-notice.sh"; key=""',
  '[ ! -f "$lib" ] || { . "$lib" 2>/dev/null && key="$(down_notice_key sync "$team" 2>/dev/null)"; }',
  'note_up() { [ -z "$key" ] || AGMSG_DOWN_NOTICE_ROOT="$root" down_notice_clear "$key" >/dev/null 2>&1 || :; }',
  'note_down() { [ -z "$key" ] || AGMSG_DOWN_NOTICE_ROOT="$root" down_notice_set "$key" down "the sync engine for $team stood down for an update and could not be started again by itself (an install or update was still running, or the start failed)" "bash $(printf %q "$remote") sync start $(printf %q "$team")" >/dev/null 2>&1 || :; }',
  'for delay in "$@"; do',
  '  sleep "$delay"',
  '  lock="$root/.install-op/lock.db"; held=0',
  `  while [ "$held" -lt ${polls} ] && [ -f "$lock" ] && ! sqlite3 -cmd ".timeout 200" "$lock" "SELECT count(*) FROM sqlite_master;" >/dev/null 2>&1; do sleep ${interval}; held=$((held + 1)); done`,
  `  [ "$held" -lt ${polls} ] || continue`,
  '  out="$(bash "$remote" sync start "$team" 2>&1)"; rc=$?',
  '  [ "$rc" = 0 ] || continue',
  '  case "$out" in',
  '    *started*) note_up; exit 0 ;;',
  '    *"running under agmsgd"*) note_up; exit 0 ;;',
  '    *already*running*) case "$out" in *"pid $old)"*) ;; *) note_up; exit 0 ;; esac ;;',
  '  esac',
  'done',
  'note_down',
  'exit 1',
].join("\n");
export function standDownRestartArgs(team, scriptsRoot, delays = STAND_DOWN_RESTART_DELAYS_SECONDS,
  { lockPolls = STAND_DOWN_LOCK_POLLS, lockPollSeconds = STAND_DOWN_LOCK_POLL_SECONDS } = {}) {
  return ["-c", standDownRestartScript(lockPolls, lockPollSeconds), "bash", join(scriptsRoot, "remote.sh"), team, ...delays.map(String)];
}
export function restartAfterStandDown(team, scriptsRoot, { spawnCall = spawn, environment = process.env } = {}) {
  const childEnvironment = { ...environment };
  delete childEnvironment.AGMSG_SYNC_TOKEN;
  for (const key of Object.keys(childEnvironment)) {
    if (/^(?:AGMSG_AGE_IDENTITY|AGMSG_SYNC_AGE_IDENTITY)/u.test(key)) delete childEnvironment[key];
  }
  const child = spawnCall("bash", standDownRestartArgs(team, scriptsRoot),
    { detached: true, stdio: "ignore", env: childEnvironment, windowsHide: true });
  // A spawn that fails (no bash) is reported on 'error' later, not thrown.
  child.on?.("error", (error) => {
    process.stderr.write(`agmsg: could not start the restart helper for '${team}': ${error.message}\n`);
  });
  child.unref?.();
  return child;
}

// Keeps the server's copy of the team key in step (remote.sh escrow-sync). A
// team not joined by device approval has nothing to keep, and the command
// exits 0 quietly there. Stderr is inherited so its one stated line reaches the
// log; the key id is passed on the command line (it is not a secret), nothing
// else is. Resolves to the exit status (ESCROW_SYNC_INSTALLED when a newer key
// was installed, so this engine must reload its configuration), 1 when it
// could not be started.
export const ESCROW_SYNC_INSTALLED = 10;
// remote.sh escrow-sync --fetch exits with this when the server holds no key for the
// team because its local binding explicitly keeps its own key (connected with --e2ee).
// A newer key comes by hand from a computer that has it.
export const ESCROW_SYNC_OWN_KEY = 11;
// The key endpoint explicitly refused this approved device (not a network failure).
export const ESCROW_SYNC_APPROVAL_REQUIRED = 16;

// What to run when this machine does not hold the team's current key. A team that
// keeps its own key (connected with --e2ee) gets it by hand from the machine that
// rotated it; any other team takes it from the server again.
export function keyImportRoute(team, scriptsRoot, ownKey) {
  const name = shellQuote(team);
  const keySh = shellQuote(join(scriptsRoot, "key.sh"));
  const remoteSh = shellQuote(join(scriptsRoot, "remote.sh"));
  return ownKey
    ? `On the machine that rotated it, run: key.sh show <the team's name there> --key-id <key-id> --reveal-secret (that machine's own key.sh and team name, which may differ from this one's; the key id is the one key.sh rotate printed there). Here, run: bash ${keySh} import ${name} --key-id <key-id> --identity-stdin and paste that key, then bash ${remoteSh} sync start ${name}`
    : `Run: bash ${remoteSh} escrow-install ${name} and then bash ${remoteSh} sync start ${name}`;
}
// The engine ends with this status when the team has no sync configuration yet, so
// a supervisor can tell "waiting for unlock" from a crash by the exit status alone.
export const EXIT_SYNC_CONFIG_MISSING = 12;
export const EXIT_SYNC_RUNS_UNDER_AGMSGD = 13;
export const EXIT_ONCE_TIMEOUT = 14;
// `once` (a one-shot round trip) ends with this status when a newer team key is needed (a key change
// whose epoch this machine does not hold yet). Callers that can fetch the key read it and run the key
// step once. Only `once` sets it: the resident engine and every other sub-command end as before. 15 is
// taken (EXIT_SNAPSHOT_E2EE_REQUIRED) and 16 is escrow-sync's, so this is 18.
export const EXIT_KEY_IMPORT_REQUIRED = 18;
// write-roster-snapshot: the server stores end-to-end encrypted teams only (403 e2ee_required) and
// refused a plain team's snapshot. Retrying cannot help; the caller names the way out instead.
export const EXIT_SNAPSHOT_E2EE_REQUIRED = 15;
const SYNC_CONFIG_MISSING = "sync-config-missing";
export const KEY_IMPORT_REQUIRED = "key-import-required";

// `report` (optional) receives `retryAfterS` when escrow-sync printed a 'retry-after <s>' line: the wait
// the server asked for after a 429, which the caller's retry schedule must not undercut.
// One process may serve several teams. A timed-out offer still owns its slot
// until all inherited output handles close; no replacement races its import.
const escrowInFlight = new Map();
export function runEscrowSync(team, scriptsRoot, fetchNewer = false, spawnCall = spawn, report = {}, dependencies = {}) {
  const key = `${scriptsRoot}\0${team}`;
  const earlier = escrowInFlight.get(key);
  if (earlier) {
    report.reason = "timed_out";
    report.inFlight = true;
    return Promise.resolve(1);
  }
  return new Promise((resolveStatus) => {
    const childEnvironment = { ...process.env };
    childEnvironment.AGMSG_ESCROW_ENGINE_CONFIRMATION = fetchNewer ? "0" : "1";
    for (const key of Object.keys(childEnvironment)) {
      if (/^(?:AGMSG_AGE_IDENTITY|AGMSG_SYNC_AGE_IDENTITY|AGMSG_SYNC_TOKEN)/u.test(key)) delete childEnvironment[key];
    }
    const args = [join(scriptsRoot, "remote.sh"), "escrow-sync", team,
      ...(fetchNewer ? ["--fetch"] : [])];
    let child;
    try {
      child = spawnCall("bash", args, { stdio: ["ignore", "pipe", "inherit"], env: childEnvironment, windowsHide: true });
    } catch { report.reason = "could_not_start"; resolveStatus(1); return; }
    const offer = {};
    escrowInFlight.set(key, offer);
    let said = "", timedOut = false;
    child.stdout?.on?.("data", (chunk) => { if (said.length < 4096) said += String(chunk); });
    child.stdout?.on?.("error", () => {});
    child.on?.("close", () => {
      if (escrowInFlight.get(key) === offer) escrowInFlight.delete(key);
      if (timedOut) return;
      const match = /^retry-after (\d{1,4})$/mu.exec(said);
      if (match) report.retryAfterS = Number(match[1]);
      const failures = [...said.matchAll(/^escrow-result ([1-5][0-9]{2}) ([a-z0-9_-]{1,80}|-)$/gmu)];
      const failure = failures.at(-1);
      if (failure) {
        report.httpStatus = Number(failure[1]);
        if (failure[2] !== "-") report.errorCode = failure[2];
        report.reason = "server_confirmation_failed";
      }
    });
    const timer = setTimeout(() => {
      timedOut = true;
      report.reason = "timed_out";
      // Stop waiting, not the writer. Keep draining the pipe and listening for
      // close, including grandchildren that inherited it, without keeping the
      // engine alive on their behalf. No signal can interrupt an import.
      child.stdout?.unref?.();
      child.unref?.();
      resolveStatus(1);
    }, dependencies.timeoutMs ?? 120000);
    child.on?.("error", () => {
      if (escrowInFlight.get(key) === offer) escrowInFlight.delete(key);
      if (!timedOut) report.reason = "could_not_start";
      clearTimeout(timer); resolveStatus(1);
    });
    child.on?.("close", (code) => { clearTimeout(timer); resolveStatus(code ?? 1); });
  });
}

export async function loadConfigFetchingNewerKey(team, scriptsRoot, dependencies = {}) {
  const load = dependencies.loadConfigCall ?? loadConfig;
  const sync = dependencies.escrowSyncCall ?? ((name, fetchNewer, report) => runEscrowSync(name, scriptsRoot, true, spawn, report));
  const sleep = dependencies.sleepCall ?? ((ms) => new Promise((done) => setTimeout(done, ms)));
  let ownKey = false;
  for (let attempt = 1; ; attempt += 1) {
    try {
      const loaded = await load(team);
      await clearKeyWait(team, dependencies);
      return loaded;
    } catch (error) {
      if (error?.code !== KEY_IMPORT_REQUIRED) throw error;
      if (attempt > 10) {
        // The last answer decides the route: a team that keeps its own key gets
        // the newer one by hand, any other from the server again.
        error.message = `${error.message}. ${keyImportRoute(team, scriptsRoot, ownKey)}`;
        throw error;
      }
      const asked = {};
      const status = await sync(team, true, asked);
      ownKey = status === ESCROW_SYNC_OWN_KEY;
      if (status !== ESCROW_SYNC_INSTALLED) {
        await recordKeyWait(team,
          ownKey ? "own" : status === ESCROW_SYNC_APPROVAL_REQUIRED ? "approval" : "checking", scriptsRoot, dependencies);
      }
      if (status !== ESCROW_SYNC_INSTALLED) {
        const askedMs = Number.isFinite(asked.retryAfterS) ? Math.min(asked.retryAfterS * 1000, 15 * 60_000) : 0;
        await sleep(Math.max(3000, askedMs));
      }
    }
  }
}

export async function runLoop(config, options, dependencies = {}) {
  const cycleCall = dependencies.cycleCall ?? cycle;
  const sleepCall = dependencies.sleepCall ?? ((ms) => new Promise((resolve) => setTimeout(resolve, ms)));
  const eventCall = dependencies.eventCall ?? event;
  const isRetryableCall = dependencies.isRetryableCall ?? isRetryable;
  const recordCycleCall = dependencies.recordCycleCall ?? recordCycleSuccess;
  const clearRefusalCall = dependencies.clearRefusalCall ?? clearRefusal;
  const clearDownCall = dependencies.clearDownCall ?? clearStandDownDown;
  const recordRefusalCall = dependencies.recordRefusalCall ?? recordRefusal;
  const isRefusalCall = dependencies.isRefusalCall ?? isRefusal;
  const nowCall = dependencies.nowCall ?? (() => new Date().toISOString());
  const collectInstallBaselineCall = dependencies.collectInstallBaselineCall ?? collectInstallBaseline;
  const installChangedCall = dependencies.installChangedCall ?? installChangedAgainst;
  const scriptsRoot = dependencies.scriptsRoot ?? resolve(dirname(fileURLToPath(import.meta.url)), "..");
  const restartCall = dependencies.restartCall ?? restartAfterStandDown;
  const escrowSyncCall = dependencies.escrowSyncCall ??
    ((team, fetchNewer, report) => runEscrowSync(team, scriptsRoot, fetchNewer, spawn, report));
  const loadConfigCall = dependencies.loadConfigCall ?? loadConfig;
  const KEY_FETCH_LIMIT = 40;
  const KEY_FETCH_WAIT_MS = 3000;
  let keyFetchAttempts = 0;
  let keyWaitRoute = null;
  let escrowEpochsSeen = null;
  // The post-rotation publish of the newest key epoch can fail (the server limiting this machine, a
  // network fault). It is offered again at a spaced cadence, not every cycle: each attempt runs a
  // short chain of processes, so the spacing is what bounds the cost of a failure that stays.
  const clockMsCall = dependencies.clockMsCall ?? Date.now;
  const ESCROW_RETRY_BASE_MS = 60_000;
  const ESCROW_RETRY_CAP_MS = 15 * 60_000;
  const escrowPendingCall = dependencies.escrowPendingCall ?? setEscrowPending;
  let escrowRetry = null;
  let escrowWaitLogged = false;
  // A previous engine's retry is not evidence about this run. Discard it once,
  // before the first cycle; the next refused confirmation writes a fresh fact.
  try { await escrowPendingCall(config.local_team, null); } catch { /* best-effort startup cleanup */ }
  // A 429 never waits less than this, whatever the exponential step says: an edge that limits a
  // client and sends no Retry-After must not be asked again a second later.
  const RATE_LIMIT_FLOOR_MS = 5000;

  // An explicit --limit is a ceiling for BOTH push and pull (request size /
  // memory / slow-link timeout); only the default lets the loop go large.
  const ceiling = options.limit !== undefined ? Math.min(1000, options.limit) : null;
  const steadyIntervalMs = (options.interval ?? 5) * 1000;
  const STEADY_PUSH_LIMIT = 100;
  const LARGE_LIMIT = 1000;
  const BASE_BACKOFF_MS = 1000;
  const MAX_BACKOFF_MS = 60000;

  // Taken once, before the loop: the reference the update check diffs
  // against. null means the tree could not be observed COMPLETELY, and an
  // incomplete baseline must disarm the whole detector rather than arm part
  // of it (see collectInstallBaseline).
  let installBaseline = null;
  try { installBaseline = await collectInstallBaselineCall(scriptsRoot); }
  catch { installBaseline = null; } // an observation failure is not evidence (#963)

  let catchUp = false; // start steady; the first cycle reveals any backlog
  let consecutiveFailures = 0;
  // #1836 idle-skip state, produced by `cycle()` and handed back to it:
  // idleCheckpoint is non-null while the last real `prepare` found nothing
  // (or a skip carried that forward); null runs `prepare`. watchPaths are the
  // roster paths the last `prepare` reported, fingerprinted by the next cycle.
  let idleCheckpoint = null;
  let watchPaths = null;
  // Rows found unsendable, remembered across cycles (see newSkipState).
  const skips = newSkipState();
  for (;;) {
    // Checked at the cycle boundary, BEFORE any driver can be spawned: past
    // this point the loop executes scripts from disk, and executing updated
    // scripts from an engine holding pre-update code is the mixed-version
    // state watch.sh refuses by name (#963). Returning -- not throwing --
    // makes this a stand-down, not a failure: main() finishes and the
    // process exits 0. The pidfile is left for `status` to call stale; its
    // stale line already names `remote.sh sync start <team>`.
    let updatedPath = null;
    if (installBaseline !== null) {
      try { updatedPath = await installChangedCall(scriptsRoot, installBaseline); }
      catch { updatedPath = null; } // an observation failure is not evidence (#963)
    }
    if (updatedPath !== null && updatedPath !== undefined) {
      try {
        await eventCall("stand-down", {
          reason: "install-updated",
          team: config.local_team,
          changed_path: String(updatedPath),
          message: "the agmsg installation was updated while this engine was running, so it is still executing the code from before the update. Standing down rather than appearing to work.",
          restart: `remote.sh sync start ${config.local_team}`,
        });
      } catch { /* logging is best-effort; the stand-down does not depend on it */ }
      try { restartCall(config.local_team, scriptsRoot); }
      catch { /* the restart line in the event above is what remains */ }
      return;
    }
    const pushLimit = ceiling ?? (catchUp ? LARGE_LIMIT : STEADY_PUSH_LIMIT);
    const pullLimit = ceiling ?? LARGE_LIMIT;
    try {
      // When this cycle began, so the stamp can say how long it took: a reader that needs "a cycle
      // that began after time T finished" (agmsgd's wait on a server-bound team) reads
      // last_success_at minus last_duration_ms. No extra work: the clock is read twice.
      const cycleBeganMs = clockMsCall();
      const result = await cycleCall(config,
        { pushLimit, pullLimit, idleCheckpoint, watchPaths, skips }, dependencies);
      if (keyWaitRoute !== null) await clearKeyWait(config.local_team, dependencies);
      consecutiveFailures = 0;
      keyFetchAttempts = 0;
      keyWaitRoute = null;
      {
        // A key rotation became effective (pulled and activated), or the engine
        // just started on a team that has rotated: send the newest epoch to the
        // server so a second machine and the console can read it.
        const seen = config.age_v1_runtime_history?.length ?? 0;
        const pending = escrowEpochsSeen === null ? seen > 0 : seen !== escrowEpochsSeen;
        if (pending && (escrowRetry === null || clockMsCall() >= escrowRetry.notBefore)) {
          const asked = {};
          const status = await escrowSyncCall(config.local_team, false, asked);
          if (asked.inFlight) {
            if (!escrowWaitLogged) {
              try { await eventCall("escrow.sync.waiting", { reason: "previous_confirmation_still_running" }); } catch { /* best-effort */ }
              escrowWaitLogged = true;
            }
          } else {
            escrowWaitLogged = false;
            try { await eventCall("escrow.sync", { status }); } catch { /* best-effort */ }
          }
          if (status === 0 || status === ESCROW_SYNC_INSTALLED) {
            escrowEpochsSeen = seen;
            await escrowPendingCall(config.local_team, null);
            escrowRetry = null;
          } else {
            // Never given up: other machines need this key to read new messages, so the next cycle
            // after the wait asks again, doubling to the cap. `status` says it while it keeps failing.
            const attempts = (escrowRetry?.attempts ?? 0) + 1;
            // The server's own wait is a minimum, within the same 15 min cap as every background wait.
            const askedMs = Number.isFinite(asked.retryAfterS) ? asked.retryAfterS * 1000 : 0;
            const waitMs = Math.min(ESCROW_RETRY_CAP_MS,
              Math.max(ESCROW_RETRY_BASE_MS * 2 ** Math.min(attempts - 1, 20), askedMs));
            escrowRetry = { attempts, notBefore: clockMsCall() + waitMs };
            await escrowPendingCall(config.local_team, {
              attempts, pid: process.pid, at: nowCall(), retry_at: new Date(clockMsCall() + waitMs).toISOString(),
              reason: ["could_not_start", "timed_out", "server_confirmation_failed"].includes(asked.reason)
                ? asked.reason : "confirmation_failed",
              exit_status: Number.isInteger(status) ? status : null,
              ...(Number.isInteger(asked.httpStatus) && asked.httpStatus >= 100 && asked.httpStatus <= 599
                ? { http_status: asked.httpStatus } : {}),
              ...(typeof asked.errorCode === "string" && /^[a-z0-9_-]{1,80}$/u.test(asked.errorCode)
                ? { error_code: asked.errorCode } : {}),
            });
          }
        } else if (!pending) {
          if (escrowRetry !== null) await escrowPendingCall(config.local_team, null);
          escrowRetry = null;
        }
      }
      idleCheckpoint = result?.checkpoint ?? null;
      watchPaths = result?.watchPaths ?? null;
      // Here, and nowhere earlier: this is the one point at which a cycle is
      // known to have finished rather than to have been attempted.
      //
      // Guarded HERE, not only inside the writer. The writer swallows its own
      // I/O errors, but that is the writer's promise, not this loop's guarantee
      // -- and a promise kept in the callee is one a future callee can break.
      // The loop's rule is that nothing about recording a success may cost the
      // success. Same shape as the `cycle.error` logging below.
      try {
        // finishRound (shared with `once`'s single round trip, below): one
        // place decides what a finished round leaves behind, so a fetch host
        // running `once` can never again disagree with the continuous engine
        // about who clears or writes the over_capacity record. A full account
        // is not routed through isRefusal/sleep(MAX_BACKOFF_MS) above -- the
        // cycle did not throw, pulling and read-state ran as usual, and the
        // ordinary interval between cycles is this case's own backoff.
        await finishRound(config.local_team, config, result,
          { at: nowCall(), durationMs: Math.max(0, clockMsCall() - cycleBeganMs),
            engineId: process.env.AGMSG_SYNC_ENGINE_ID || null,
            recordCycleCall, recordRefusalCall, clearRefusalCall });
        // And it outdates a stale "stood down for an update" record from an earlier build.
        clearDownCall(config.local_team);
      } catch { /* bookkeeping is best-effort; the cycle already succeeded */ }
      catchUp = result?.pushSaturated === true;
      // catch-up removes the wait ONLY between successful, progress-making
      // cycles; steady keeps the interval. --interval never applies in
      // catch-up (a saturated cycle is moving real data, not empty-polling).
      // The wait is the steady interval whether or not the push `prepare` was
      // skipped: a message from another machine is pulled on the next cycle,
      // so an idle machine must not wait longer than a busy one.
      if (!catchUp) await sleepCall(steadyIntervalMs);
    } catch (error) {
      // A failed cycle is not a confirmed-idle one: whether `prepare` ran,
      // and what it saw, is now unknown. Disarm the #1836 skip rather than
      // trust a checkpoint taken before whatever just went wrong.
      idleCheckpoint = null;
      watchPaths = null;
      // Best-effort: a logging failure must not abort failure handling or the
      // backoff below (event() can throw when AGMSG_SYNC_LOG_FILE append fails).
      try {
        await eventCall("cycle.error", { message: error.message, ...causeOf(error) });
      } catch { /* logging is best-effort */ }

      // A REFUSAL DOES NOT LEAVE THE LOOP (#773).
      //
      // It is not retryable — asking again does not change a decision — and it
      // is not a transport failure either: the server has answered, and said
      // what it decided. Exiting on it turns a recoverable condition into a
      // dead process whose `status` line recommends starting it again, which
      // reproduces the refusal and the exit.
      //
      // And the answer CAN change, out of band: someone pays, a quota resets,
      // an operator fixes a setting. Staying up means the next cycle recovers
      // with nobody typing anything. So this backs off to the longest interval
      // and keeps asking quietly, and the failure count is not advanced —
      // a refusal is not evidence that the transport is degrading.
      // Another machine rotated the team key and this one does not hold the new
      // one yet. The server keeps a copy for a team that uses its key escrow:
      // fetch it (this engine then reloads its configuration and goes on), or
      // ask again. The first KEY_FETCH_LIMIT tries are KEY_FETCH_WAIT_MS apart;
      // after that it says once what to run and asks once a minute, because the
      // key may still arrive and the engine must not end while messages wait.
      if (error?.code === KEY_IMPORT_REQUIRED) {
        keyFetchAttempts += 1;
        const asked = {};
        const status = await escrowSyncCall(config.local_team, true, asked);
        try { await eventCall("escrow.fetch", { attempt: keyFetchAttempts, status }); } catch { /* best-effort */ }
        if (status === ESCROW_SYNC_INSTALLED) {
          try {
            const fresh = await loadConfigCall(config.local_team);
            for (const key of Object.keys(config)) delete config[key];
            Object.assign(config, fresh);
            escrowEpochsSeen = config.age_v1_runtime_history?.length ?? 0;
            keyFetchAttempts = 0;
            keyWaitRoute = null;
            await clearKeyWait(config.local_team, dependencies);
          } catch (reloadError) {
            process.stderr.write(`agmsg: the new team key was installed but could not be loaded (${reloadError.message}); queued messages are kept. Run: bash ${shellQuote(join(scriptsRoot, "remote.sh"))} sync start ${shellQuote(config.local_team)}\n`);
          }
          continue;
        }
        // A team that keeps its own key never gets one from the server, so asking
        // KEY_FETCH_LIMIT times first only delays the instruction: say it now.
        const ownKey = status === ESCROW_SYNC_OWN_KEY;
        const approvalRequired = status === ESCROW_SYNC_APPROVAL_REQUIRED;
        if ((ownKey || approvalRequired) && keyFetchAttempts < KEY_FETCH_LIMIT) keyFetchAttempts = KEY_FETCH_LIMIT;
        const route = ownKey ? "own" : approvalRequired ? "approval" : "checking";
        if (route !== keyWaitRoute) {
          await recordKeyWait(config.local_team, route, scriptsRoot, { ...dependencies, endpoint: config.server_url });
          keyWaitRoute = route;
        }
        // The server's own wait after a 429 is a minimum for the next ask, within the 15 min cap.
        const askedMs = Number.isFinite(asked.retryAfterS) ? Math.min(asked.retryAfterS * 1000, ESCROW_RETRY_CAP_MS) : 0;
        await sleepCall(Math.max(keyFetchAttempts >= KEY_FETCH_LIMIT ? MAX_BACKOFF_MS : KEY_FETCH_WAIT_MS, askedMs));
        continue;
      }
      if (isRefusalCall(error)) {
        try {
          await recordRefusalCall(config.local_team, {
            status: error?.status ?? null,
            code: error?.code ?? null,
            at: nowCall(),
            // From the config the engine already holds. Not an interpretation:
            // it says WHERE the operator of that server would be reached.
            endpoint_host: hostOf(config.server_url),
          });
        } catch { /* best-effort */ }
        try {
          await eventCall("cycle.refused", {
            status: error?.status ?? null, code: error?.code ?? null,
          });
        } catch { /* logging is best-effort */ }
        await sleepCall(MAX_BACKOFF_MS);
        continue;
      }

      if (!isRetryableCall(error)) throw error;
      consecutiveFailures += 1;
      let backoffMs = Math.min(MAX_BACKOFF_MS, BASE_BACKOFF_MS * 2 ** (consecutiveFailures - 1));
      if (error?.status === 429) {
        // RATE LIMITED: the server (or an edge in front of it) asked this machine to slow down. It is
        // weather of the class that retries on its own: nothing is dropped, queued messages stay, and
        // the next cycle asks again -- but not before Retry-After, which is a MINIMUM wait, and never
        // sooner than the floor. The wait is written down, so `status` and agmsgd say "rate limited,
        // retrying at <time>" instead of showing an engine that looks running and then stalled.
        const askedMs = Number.isFinite(error.retryAfterS) ? Math.min(error.retryAfterS * 1000, 15 * 60_000) : 0;
        backoffMs = Math.max(backoffMs, askedMs, RATE_LIMIT_FLOOR_MS);
        const at = nowCall();
        const startedMs = Date.parse(at);
        try {
          await recordRefusalCall(config.local_team, {
            status: 429, code: "rate_limited", at, endpoint_host: hostOf(config.server_url),
            retry_at: new Date((Number.isFinite(startedMs) ? startedMs : clockMsCall()) + backoffMs).toISOString(),
          });
        } catch { /* best-effort */ }
        try {
          await eventCall("cycle.rate_limited", { retry_after_s: error.retryAfterS ?? null, wait_ms: backoffMs });
        } catch { /* logging is best-effort */ }
      }
      await sleepCall(backoffMs); // always back off after a failure, in either cadence
    }
  }
}

function reprocessCandidateToken(candidate) {
  return `${candidate.server_seq}:${candidate.id}`;
}

function validateReprocessDriverPage(pending, limit, requestedAfter) {
  const recordKeys = (value) => Object.keys(value).sort().join(",");
  const states = pending.filter((record) => record.type === "sync_state");
  const candidates = pending.filter((record) => record.type === "sync_reprocess_candidate");
  const pages = pending.filter((record) => record.type === "sync_reprocess_page");
  if (states.length !== 1 || pages.length !== 1 || candidates.length > limit ||
      pending.length !== states.length + candidates.length + pages.length) {
    throw new Error("driver reprocess page shape is invalid");
  }
  const page = pages[0];
  if (recordKeys(page) !== "has_more,next_after,type" || typeof page.has_more !== "boolean" ||
      (page.has_more ? typeof page.next_after !== "string" : page.next_after !== null) ||
      (page.has_more && candidates.length === 0)) {
    throw new Error("driver reprocess pagination is invalid");
  }
  let previous = requestedAfter;
  for (const candidate of candidates) {
    if (recordKeys(candidate) !==
        "envelope,id,prior_status,server_received_at,server_seq,type" ||
        candidate.type !== "sync_reprocess_candidate" || !UUID_V4.test(candidate.id) ||
        typeof candidate.server_received_at !== "string" ||
        typeof candidate.prior_status !== "string" || !candidate.envelope) {
      throw new Error("driver reprocess candidate is invalid");
    }
    sequence(candidate.server_seq, "reprocess server_seq");
    const token = reprocessCandidateToken(candidate);
    if (previous !== null) {
      const separator = previous.indexOf(":");
      const previousSequence = sequence(previous.slice(0, separator), "reprocess page server_seq");
      const previousId = previous.slice(separator + 1);
      if (separator < 1 || !UUID_V4.test(previousId) ||
          BigInt(candidate.server_seq) < BigInt(previousSequence) ||
          (candidate.server_seq === previousSequence && candidate.id <= previousId)) {
        throw new Error("driver reprocess page did not advance");
      }
    }
    previous = token;
  }
  if (page.has_more && page.next_after !== previous) {
    throw new Error("driver reprocess next page token is inconsistent");
  }
  return { state: states[0], candidates, page };
}

// scope "" (default): every quarantine status cmd_unlock may recover by
// supplying new key material -- unchanged from before #1284. scope
// "malformed": only rows the receiver itself failed to understand, the set
// #1284's automatic (cmd_sync_start) and explicit (remote.sh reprocess)
// paths target -- a newer parser can revisit those; it cannot fix
// authentication_failed, corrupt_state or policy_violation, and pending_key
// stays on the unlock path.
export async function reprocessCycle(config, limit, dependencies = {}, scope = "") {
  const healthCall = dependencies.healthCall ?? health;
  const requestCall = dependencies.requestCall ?? request;
  const driverCall = dependencies.driverCall ?? driver;
  const evaluateCall = dependencies.evaluateCall ?? evaluatePull;
  const eventCall = dependencies.eventCall ?? event;
  const logApplyCall = dependencies.logApplyCall ?? logApplyOutcomes;
  const rosterDriverCall = dependencies.rosterDriverCall ?? rosterDriver;
  const activateKeyRotationsCall = dependencies.activateKeyRotationsCall ?? activateKeyRotations;
  const ready = await healthCall(config.server_url, config.remote_team_id);
  if (ready.server_instance_id !== config.server_instance_id) throw new Error("health server instance changed");
  // Read back the team as well. Sending the header without checking the answer
  // would leave a field that exists and that nobody consults; the check is what
  // makes a server that has been re-pointed at another team fail here rather
  // than at the first push.
  if (ready.team_id !== config.remote_team_id) throw new Error("health team changed");
  const capabilities = await requestCall(config, "/v1/capabilities");
  validateCapabilities(config, capabilities);
  let after = null;
  let stableState = null;
  let total = 0;
  let imported = 0;
  let importedMessages = 0;
  let pageCount = 0n;
  const retentionFloor = BigInt(capabilities.min_available_seq);
  // Locally retained quarantine may cover both the server-retained suffix and
  // the unavailable prefix, so the authenticated lifetime sequence space is
  // floor + (current-floor), rather than only the current retained window.
  const authenticatedSequenceSpace = retentionFloor +
    (BigInt(capabilities.current_seq) - retentionFloor);
  // Counted and announced BEFORE anything below applies a single row: this
  // never advances the cursor or the read frontier (comment on
  // storage_sync_reprocess), so any row it imports lands as unread the
  // instant it lands, and a caller who did not expect that deserves the
  // number first, not a surprised inbox after the fact.
  //
  // Scoped to `scope` being set (#1284's callers) only: cmd_unlock's default
  // (unscoped) call must keep exactly the event stream and log content it
  // had before this existed -- neither this extra walk nor its event fires
  // there.
  if (scope) {
    let pendingAfter = null;
    let pendingCount = 0;
    let pendingPageCount = 0n;
    for (;;) {
      pendingPageCount += 1n;
      if (pendingPageCount > authenticatedSequenceSpace + 1n) {
        throw new Error("driver reprocess pending count walk exceeds authenticated sequence space");
      }
      const pendingExtra = [String(limit), pendingAfter ?? "", scope];
      const pendingPage = await driverCall("reprocess", config, [], pendingExtra);
      const { candidates, page } = validateReprocessDriverPage(pendingPage, limit, pendingAfter);
      pendingCount += candidates.length;
      if (!page.has_more) break;
      pendingAfter = page.next_after;
    }
    await eventCall("reprocess.pending", { count: pendingCount });
  }
  const seenTokens = new Set();
  const seenSequences = new Set();
  for (;;) {
    pageCount += 1n;
    if (pageCount > authenticatedSequenceSpace + 1n) {
      throw new Error("driver reprocess walk exceeds authenticated sequence space");
    }
    const extra = scope ?
      [String(limit), after ?? "", scope] :
      [String(limit), ...(after === null ? [] : [after])];
    const pending = await driverCall("reprocess", config, [], extra);
    const { state, candidates, page } = validateReprocessDriverPage(pending, limit, after);
    sequence(state.transport_cursor, "transport_cursor");
    if (stableState && (state.transport_cursor !== stableState.transport_cursor ||
        state.driver_generation !== stableState.driver_generation)) {
      throw new Error("driver reprocess state changed between pages");
    }
    stableState ??= state;
    const records = [];
    const storageRecords = [];
    const rotationRecords = [];
    let pendingRosterRecords = [];
    const flushRosterRecords = async (cursorRecord) => {
      if (pendingRosterRecords.length === 0) return;
      await rosterDriverCall("apply", config,
        cursorRecord ? [...pendingRosterRecords, cursorRecord] : pendingRosterRecords);
      pendingRosterRecords = [];
    };
    // Candidates are evaluated a few at a time ahead of the loop (decryption is
    // an age process per message), but consumed strictly in order, so results,
    // errors and the order of everything applied are the same as one at a time.
    // A key rotation changes how every later sequence is read, so what was
    // started ahead of one is thrown away and evaluated again after it.
    const lookahead = decryptConcurrency() * 2;
    const ahead = new Map();
    const evaluateAhead = (index) => {
      for (let j = index; j < candidates.length && j < index + lookahead; j += 1) {
        if (ahead.has(j)) continue;
        const c = candidates[j];
        if (c.server_seq === "0") break;
        const promise = Promise.resolve().then(() => evaluateCall(config, capabilities,
          { server_seq: c.server_seq, id: c.id, server_received_at: c.server_received_at,
            envelope: c.envelope }));
        promise.catch(() => {});   // reported when consumed in order, not as unhandled
        ahead.set(j, promise);
      }
    };
    for (let index = 0; index < candidates.length; index += 1) {
      const candidate = candidates[index];
      const token = reprocessCandidateToken(candidate);
      if (seenTokens.has(token)) throw new Error("driver reprocess repeated a candidate");
      seenTokens.add(token);
      if (candidate.server_seq === "0") {
        throw new Error("driver reprocess candidate has no canonical server sequence");
      }
      if (seenSequences.has(candidate.server_seq)) {
        throw new Error("driver reprocess mapped one server sequence to multiple wire ids");
      }
      seenSequences.add(candidate.server_seq);
      if (BigInt(seenSequences.size) > authenticatedSequenceSpace) {
        throw new Error("driver reprocess candidate count exceeds authenticated sequence space");
      }
      if (BigInt(candidate.server_seq) > BigInt(capabilities.current_seq)) {
        throw new Error("quarantine sequence exceeds authenticated server state");
      }
      const message = { server_seq: candidate.server_seq, id: candidate.id,
        server_received_at: candidate.server_received_at, envelope: candidate.envelope };
      evaluateAhead(index);
      const evaluated = await ahead.get(index);
      ahead.delete(index);
      const record = { type: "sync_pull_message", ...message, ...evaluated };
      storageRecords.push(record);
      if (record.status === "importable" && record.projection?.kind === "key_rotated") {
        ahead.clear();
        // A rotation changes how every later sequence is interpreted. Flush
        // earlier roster mutations before publishing and activating it; a
        // page may interleave both kinds, and the journal is append-only.
        await flushRosterRecords(null);
        await rosterDriverCall("apply", config, [record]);
        await activateKeyRotationsCall(config);
        rotationRecords.push(record);
      } else {
        records.push(record);
        if (record.status === "importable" &&
            STORAGE_ROSTER_KINDS.includes(record.projection?.kind)) {
          pendingRosterRecords.push(record);
        }
      }
    }
    if (candidates.length > 0) {
      const cursorRecord = { type: "sync_pull_cursor", next_after: state.transport_cursor };
      const rosterRecords = records.filter((record) =>
        record.status === "importable" &&
        STORAGE_ROSTER_KINDS.includes(record.projection?.kind));
      const messageRecords = records.filter((record) => !record.projection?.kind);
      if (rosterRecords.length + messageRecords.length + rotationRecords.length !==
          storageRecords.length) {
        throw new Error("reprocess cannot apply this projection kind");
      }
      await flushRosterRecords(cursorRecord);
      const applied = await driverCall("apply", config, [...storageRecords, cursorRecord]);
      const messageIds = new Set(messageRecords.map((record) => record.id));
      await logApplyCall(config, messageRecords, applied.filter((record) =>
        record.type !== "sync_apply_outcome" || messageIds.has(record.id)));
      const candidateIds = new Set(candidates.map((candidate) => candidate.id));
      const importedHere = applied.filter((record) =>
        record.type === "sync_apply_outcome" &&
        candidateIds.has(record.id) &&
        ["imported", "reconciled"].includes(record.status));
      imported += importedHere.length;
      // What a person can read afterwards is a message; a roster record changes who is on the team
      // and shows up as no text. The two are told apart so the count is not read as mail.
      importedMessages += importedHere.filter((record) => messageIds.has(record.id)).length;
      total += candidates.length;
    }
    if (!page.has_more) break;
    if (seenTokens.has(page.next_after) && page.next_after === after) {
      throw new Error("driver reprocess pagination looped");
    }
    after = page.next_after;
  }
  const remainingExtra = scope ? ["1", "", scope] : ["1"];
  const remaining = validateReprocessDriverPage(
    await driverCall("reprocess", config, [], remainingExtra), 1, null);
  const result = {
    count: total,
    imported_count: imported,
    imported_messages: importedMessages,
    imported_roster: imported - importedMessages,
    blocking_remaining: remaining.candidates.length > 0,
    transport_cursor: stableState.transport_cursor,
  };
  await eventCall("reprocess.complete", result);
  return result;
}

function resultFromResyncAudit(status) {
  return {
    type: "sync_resync_result",
    driver_generation: status.driver_generation,
    expected_transport_cursor: status.audit.expected_transport_cursor,
    transport_cursor: status.audit.accepted_floor,
    accepted_floor: status.audit.accepted_floor,
    gap_start: status.audit.gap_start,
    gap_end: status.audit.gap_end,
    reason: status.audit.reason,
  };
}

export async function resyncCycle(config, acceptedFloor, dependencies = {}) {
  const driverCall = dependencies.driverCall ?? driver;
  const requestCall = dependencies.requestCall ?? request;
  const eventCall = dependencies.eventCall ?? event;
  const floor = sequence(acceptedFloor, "accepted floor");
  const driverCapabilities = await driverCall("capabilities", config, []);
  if (!stage1ResyncSupported(driverCapabilities)) {
    throw new Error("storage driver does not advertise stage1-resync");
  }
  const capabilities = await requestCall(config, "/v1/capabilities");
  validateCapabilities(config, capabilities);
  const status = validateResyncStatus(
    await driverCall("resync-status", config, [], [floor]), floor);
  const serverFloor = BigInt(capabilities.min_available_seq);
  const serverCurrent = BigInt(capabilities.current_seq);
  if (status.audit !== null) {
    if (BigInt(floor) > serverFloor || BigInt(status.transport_cursor) > serverCurrent) {
      throw new Error("recorded resync audit contradicts authenticated server state");
    }
    const result = resultFromResyncAudit(status);
    validateResyncResult([result], status, floor);
    await eventCall("resync.complete", { disposition: "already-accepted", result });
    return result;
  }
  if (floor !== capabilities.min_available_seq ||
      BigInt(status.transport_cursor) >= BigInt(floor) || BigInt(floor) > serverCurrent) {
    throw new Error("accepted floor does not match the active retention gap");
  }
  let retentionError;
  try {
    await requestCall(config,
      `/v1/messages?after=${encodeURIComponent(status.transport_cursor)}&limit=1`);
  } catch (error) {
    retentionError = error;
  }
  const details = retentionError?.body?.error?.details;
  if (retentionError?.status !== 410 || retentionError?.code !== "resync-required" ||
      retentionError.body?.min_available_seq !== floor ||
      details?.after !== status.transport_cursor || details?.min_available_seq !== floor) {
    throw new Error("server did not reproduce the authenticated retention gap");
  }
  const input = [{
    type: "sync_resync",
    expected_transport_cursor: status.transport_cursor,
    min_available_seq: floor,
    current_seq: capabilities.current_seq,
    reason: "retention-gap-accepted",
  }];
  const result = validateResyncResult(
    await driverCall("resync", config, input), status, floor);
  await eventCall("resync.complete", { disposition: "accepted", result });
  return result;
}

// A machine that has none of this taking a team from the server. It is not a
// cycle: there is no local team to reconcile against, no push side, and no
// credential. What it shares with the normal pull is the part that must not
// diverge -- evaluatePull decides what may be imported, then roster mutations
// and chat records go through the same two drivers as a connected cycle.
/**
 * A line of progress for a command that is otherwise silent for minutes (#882).
 *
 * STDERR, NEVER STDOUT. `cmd_pull` captures this process's stdout as the result
 * channel -- `result="$(... pull-bootstrap ...)"` -- so anything written there
 * is invisible until the command finishes AND rides in the same stream the
 * caller greps for `pull_bootstrap_result`. stderr is not redirected by that
 * caller, so it reaches the operator live and changes no parsing.
 *
 * WHY IT EXISTS: a verifier ran this against a real server, saw nothing for
 * five minutes, concluded it had hung, and killed it. On Linux the same command
 * takes 312 seconds and succeeds. Silence and a stall were indistinguishable,
 * so thirty minutes went into diagnosing a command that was working.
 *
 * The lines separate FETCHING from APPLYING on purpose. Applying spawns a child
 * process per batch; fetching does not. When this stops moving, which line it
 * stopped on says which half to look at -- and on Windows, where the report
 * came from, that is the whole question.
 */
function pullProgress(startedAt, message) {
  // Elapsed, because a terminal does not timestamp its own scrollback. Without
  // it a report of "it printed this and then stopped" cannot say whether the
  // stop was ten seconds or ten minutes -- and on the Linux run that finished,
  // the whole thing took 312 seconds, so a slow phase and a stuck one look the
  // same to whoever is watching.
  const elapsed = Math.round((Date.now() - startedAt) / 1000);
  process.stderr.write(`agmsg: [${elapsed}s] ${message}\n`);
}

// The member list in exactly the /v1/connect shape: {member_id, name} pairs,
// sorted ascending and duplicate-free by member_id -- canonicalRosterSnapshot
// enforces this (and the server cannot, since the blob is opaque to it), so
// sorting here is required, not cosmetic.
async function localRosterMembers(team) {
  const path = teamConfigPath(team);
  const value = JSON.parse(await readFile(path, "utf8"));
  if (!value?.agents || typeof value.agents !== "object" || Array.isArray(value.agents)) {
    throw new Error("local team roster is invalid");
  }
  return Object.entries(value.agents)
    .map(([name, agent]) => ({ member_id: agent?.member_id, name: requireName(name, "local agent name") }))
    .sort((left, right) => (left.member_id < right.member_id ? -1 : left.member_id > right.member_id ? 1 : 0));
}

// Connect writes the first roster snapshot, when the server lists the
// feature, so a second machine can later bootstrap from it instead of
// replaying the whole roster-mutation history (design: "Roster snapshot").
// Without the feature this is a no-op -- today's path is unchanged.
export async function writeRosterSnapshot(args, dependencies = {}) {
  const requestCall = dependencies.requestCall ?? request;
  const team = requireName(args.team, "team");
  const config = await loadConfig(team);
  // Fetched fresh, not read from the binding's connect-time capabilities: a
  // retry runs long after connect, and `features` can have changed, but more
  // importantly the stored current_seq is frozen at connect time while
  // `localRosterMembers` below always reads the CURRENT local roster -- pairing
  // a stale sequence with a fresh roster would write a snapshot whose "as of"
  // claim does not match what it actually contains. Fetching current_seq here,
  // immediately before reading the roster, keeps the two as close together as
  // this client can get them.
  const capabilities = await requestCall(config, "/v1/capabilities");
  const features = Array.isArray(capabilities?.features) ? capabilities.features : [];
  if (!features.includes("roster-snapshot")) {
    return { type: "roster_snapshot_skipped", reason: "server does not list roster-snapshot" };
  }
  // Valid "0" (a genuinely fresh team) and a missing/malformed current_seq
  // are different things -- `sequence()` throws on the latter rather than
  // silently treating it as "0", which would write a snapshot whose "as of"
  // claim does not match what the server actually holds.
  const rosterSequence = sequence(capabilities.current_seq, "fresh capabilities current_seq");
  const members = await localRosterMembers(team);
  let epoch = "0";
  let cipher = "none";
  let keyId;
  let recipients;
  if (config.cipher_profile === "age-v1") {
    const effectiveEpoch = rosterSnapshotAgeEpoch(config, rosterSequence);
    if (!effectiveEpoch) throw new Error("no age-v1 epoch is effective at the connect sequence");
    epoch = String(effectiveEpoch.epoch_revision);
    cipher = "age-v1";
    keyId = effectiveEpoch.key_id;
    recipients = effectiveEpoch.recipients;
  }
  const blob = sealRosterSnapshot({
    teamId: config.remote_team_id, epoch, sequence: rosterSequence, cipher, keyId, recipients,
    maxBlobBytes: 1_048_576, protocolVersion: config.protocol_version,
    projection: { kind: "roster_snapshot", epoch, sequence: rosterSequence, members },
  });
  // safeToRepeat: the server upserts by team_id with this exact sequence/epoch/blob
  // (storage.ts writeRosterSnapshot), or refuses with roster-snapshot-stale if a newer one
  // already landed -- a resend of the same content is either a no-op or a real, safe refusal.
  const result = await requestCall(config, "/v1/roster-snapshot", { method: "POST", safeToRepeat: true,
    headers: { "Content-Type": "application/json" },
    body: JSON.stringify({ sequence: rosterSequence, epoch: Number(epoch), blob }) });
  return { type: "roster_snapshot_written", sequence: result.sequence, epoch: result.epoch };
}

// The newest roster event this machine knows, by server sequence: the largest
// `server_seq` of a `roster_synced` record of this binding in the local journal.
// A snapshot older than that, or older than what the server still holds, hands a
// new machine a roster that is behind; a member's own round trip is what mends it.
async function lastKnownRosterSequence(config) {
  let text = "";
  try { text = await readFile(rosterJournalPath(config.local_team), "utf8"); } catch { return 0n; }
  let newest = 0n;
  for (const line of text.split("\n")) {
    if (!line.includes('"roster_synced"')) continue;
    let record;
    try { record = JSON.parse(line); } catch { continue; }
    if (record?.type !== "roster_synced" || record.server_instance_id !== config.server_instance_id ||
        record.remote_team_id !== config.remote_team_id || !SEQUENCE.test(String(record.server_seq))) continue;
    const seq = BigInt(record.server_seq);
    if (seq > newest) newest = seq;
  }
  return newest;
}

// After a round trip: when the server's roster snapshot is older than the newest
// roster event this machine knows, or sits below the retention floor, write a
// fresh one (the machine just pulled to the end, so its roster is current as of
// the server's sequence). Best-effort: a failure is said and never fails the
// round trip, and a server that lists no roster-snapshot is left alone.
export const SNAPSHOT_LAG = 100n;
// What a round trip says when mending the roster snapshot failed. A server that keeps end-to-end
// encrypted teams only (403 e2ee_required) refuses a plain team's snapshot every time, so the line
// names the way out instead of promising a retry that cannot succeed.
export function rosterRepairFailureLine(team, error) {
  if (error?.code === "e2ee_required") {
    return `agmsg: this server stores end-to-end encrypted teams only, so it refused the roster snapshot of plain team '${team}'; retrying will not help. Disconnect the team and connect it again without --plain.`;
  }
  return `agmsg: the roster snapshot could not be checked or rewritten (${error?.message}); it will be tried again at the next round trip`;
}

export async function repairRosterSnapshot(config, dependencies = {}) {
  const requestCall = dependencies.requestCall ?? request;
  const publicCall = dependencies.publicCall ?? requestPublic;
  const writeCall = dependencies.writeCall ?? writeRosterSnapshot;
  const capabilities = dependencies.capabilities ?? await requestCall(config, "/v1/capabilities");
  if (!Array.isArray(capabilities?.features) || !capabilities.features.includes("roster-snapshot")) {
    return { repaired: false, reason: "no-feature" };
  }
  const floor = BigInt(sequence(capabilities.min_available_seq, "min_available_seq"));
  const current = BigInt(sequence(capabilities.current_seq, "current_seq"));
  const snapshot = await publicCall(config, "/v1/roster-snapshot");
  const known = await (dependencies.lastKnownCall ?? lastKnownRosterSequence)(config);
  const snapshotSeq = snapshot?.sequence === null || snapshot?.sequence === undefined ? null : BigInt(sequence(snapshot.sequence, "snapshot sequence"));
  // `SNAPSHOT_LAG`: a quiet team's snapshot stays where connect wrote it, and a new
  // machine that starts from it replays every message since. One rewrite (one POST)
  // per this many messages keeps "start from now" close to now.
  const lag = snapshotSeq === null ? current : current - snapshotSeq;
  const behind = snapshotSeq === null ? (known > 0n || current > SNAPSHOT_LAG)
    : (snapshotSeq < known || snapshotSeq < floor || lag > SNAPSHOT_LAG);
  if (!behind) return { repaired: false, reason: "current" };
  await writeCall({ team: config.local_team });
  return { repaired: true, snapshot_sequence: snapshotSeq === null ? null : String(snapshotSeq),
    known_roster_sequence: String(known), retention_floor: String(floor), current_sequence: String(current) };
}

// The exact command that re-runs this pull, for an error that must not be
// swallowed into a silent fallback: a pull that goes on to replay the roster
// from scratch after retention has cut its early history would reconstruct
// the WRONG roster with no indication anything went wrong, which is worse
// than stopping and saying so.
//
// `serverUrl`, not `args.endpoint`: cmd_pull never puts the endpoint on
// argv at all -- it passes it as AGMSG_REMOTE_ENDPOINT, which `args.endpoint`
// is never set from. `serverUrl` is this function's caller's already-
// resolved value (args.endpoint ?? the env var), so this prints what was
// actually used instead of "--endpoint undefined".
//
// Absolute path + shellQuote, the same convention remote.sh's own printed
// recovery commands use (e.g. the stale-engine line in `status`): a bare
// "remote.sh" is not on PATH, and an unquoted team name or endpoint breaks
// on a space or a quote the same way the connect-side fix for this (#2081)
// had to stop assuming too.
function pullRerunCommand(args, serverUrl) {
  const remoteSh = resolve(dirname(fileURLToPath(import.meta.url)), "..", "remote.sh");
  const parts = ["bash", shellQuote(remoteSh), "pull", "--endpoint", shellQuote(serverUrl)];
  if (args["team-id"]) parts.push("--team-id", shellQuote(args["team-id"]));
  parts.push(shellQuote(args.team));
  return parts.join(" ");
}

// A synthetic mutation_id for a seeded member_joined, in the same spirit as
// rosterSnapshotWireId: derived from the snapshot's own identity (team,
// epoch, sequence) and the member, not random, so a repeated bootstrap (a
// retry after a failure) produces the identical record rather than a
// duplicate. UUID v7 shaped, not v4: this is a roster mutation_id, and
// canonicalRosterMutation (and the wire's own convention) requires that
// shape for one. Nothing here is ever sealed or sent back to a server under
// this id -- it exists purely as this journal's own bookkeeping key.
function seededMutationId(teamId, epoch, sequence, memberId) {
  const digest = createHash("sha256")
    .update("agmsg-roster-snapshot-seed\0").update(String(teamId)).update("\0")
    .update(String(epoch)).update("\0").update(String(sequence)).update("\0")
    .update(String(memberId)).digest();
  const bytes = Buffer.from(digest.subarray(0, 16));
  bytes[6] = (bytes[6] & 0x0f) | 0x70;
  bytes[8] = (bytes[8] & 0x3f) | 0x80;
  const hex = bytes.toString("hex");
  return `${hex.slice(0, 8)}-${hex.slice(8, 12)}-${hex.slice(12, 16)}-${hex.slice(16, 20)}-${hex.slice(20)}`;
}

// Opens and validates a roster snapshot at sequence S, WITHOUT writing
// anything -- kept separate from applySeededRoster below so a failure here
// (a network error, a bad binding id, a bad digest, a non-canonical form)
// is distinguishable from a failure writing what this already validated.
// Conflating the two would tell an operator the SERVER's data is bad when
// the real problem is this machine's own local storage, or the reverse.
async function openSnapshotForSeed(config, snapshot, identityFile, expectedRecipients) {
  const seedSequence = sequence(snapshot.sequence, "roster snapshot sequence");
  const opened = await openRosterSnapshot({
    teamId: config.remote_team_id, epoch: snapshot.epoch, sequence: snapshot.sequence,
    blob: snapshot.blob, protocolVersion: config.protocol_version, maxBlobBytes: 1_048_576,
    ...(identityFile ? { identityFile, expectedRecipients } : {}),
  });
  return { seedSequence, epoch: snapshot.epoch, members: opened.members };
}

// A sealed roster snapshot needs the team key to open. `pull --sync fetch` on a
// team that keeps its key with the server gets the key bundle BEFORE this runs
// (remote.sh opens it into AGMSG_PULL_KEY_BUNDLE); the identity for the key the
// snapshot was sealed to is written to a private file only for the one open and
// removed after. Returns null when there is no bundle or no identity for that key,
// which leaves the snapshot unreadable and the pull on its stated full-pull fallback.
export async function withSnapshotIdentity(blob, bundlePath, use) {
  if (!bundlePath) return use(null, null);
  let keyId;
  try {
    keyId = JSON.parse(Buffer.from(blob, "base64").toString("utf8"))?.key_id;
  } catch { return use(null); }
  let identity;
  let recipients;
  try {
    const bundle = JSON.parse(await readFile(bundlePath, "utf8"));
    identity = (bundle.identities ?? []).find((entry) => entry?.key_id === keyId)?.identity;
    recipients = (bundle.snapshots?.at(-1)?.history ?? []).find((epoch) => epoch?.key_id === keyId)?.recipients;
  } catch { return use(null); }
  if (typeof keyId !== "string" || typeof identity !== "string" || !Array.isArray(recipients)) return use(null);
  const scratch = await mkdtemp(join(tmpdir(), "agmsg-pull-key-"));
  // A terminating signal skips `finally`, so the secret file is removed from the
  // handler itself, synchronously, and the process ends with the signal's code.
  const handlers = [["SIGTERM", 143], ["SIGINT", 130], ["SIGHUP", 129]].map(([signal, code]) => {
    const handler = () => { try { rmSync(scratch, { recursive: true, force: true }); } catch { /* best effort */ } process.exit(code); };
    process.on(signal, handler);
    return [signal, handler];
  });
  try {
    await chmod(scratch, 0o700);
    const file = join(scratch, "identity");
    await writeFile(file, `${identity.trim()}\n`, { mode: 0o600, flag: "wx" });
    return await use(file, recipients);
  } finally {
    for (const [signal, handler] of handlers) process.removeListener(signal, handler);
    await rm(scratch, { recursive: true, force: true });
  }
}

// Writes the validated snapshot's member list AS OF S as synthetic
// member_joined records, so the driver's own roster state ends up holding
// exactly that membership before any real mutation is replayed.
//
// Returns the BigInt sequence S so the caller can skip any roster mutation
// at or before it -- replaying one after the seed can regress state (an
// older rename or leave undoing what the snapshot already reflects), and
// idempotence by mutation_id does not help here because these synthetic ids
// are not the real mutation_ids those messages carry.
// A fixed sentinel, not wall-clock time: a retried bootstrap must produce
// the IDENTICAL record on every attempt, not just the identical
// mutation_id. roster-sync.mjs's own apply() compares a mutation_id's
// full projection content across attempts (sameRecord) and throws "roster
// mutation id maps to different content" the moment anything -- including
// occurred_at -- differs from what an earlier attempt already journaled.
// The seed has no real "when" to report anyway; it is a reconstruction as
// of a sequence, not an event that happened at a moment.
const SEEDED_ROSTER_OCCURRED_AT = "1970-01-01T00:00:00.000000Z";

// This install's local members' current read state from the server, read
// only (no update is pushed -- a fresh or emptied store has generated none
// yet). Goes through the same capability-aware contract `readStateCycle`
// negotiates -- `consistentReadStateContext` for a matching
// capabilities/members pair, and `unlistedReadMembers` plus
// `include_unlisted_members` when the server offers it -- because a member
// who joined after the team's own registration has no row in `/v1/members`
// at all; without that negotiation this install's own member can look like
// it has never read anything, on a server that has the answer and would
// have given it if asked the right way. Results are applied to local
// storage with the same record shapes `readStateCycle` writes, so a message
// in the gap this walks back over is marked read, not surfaced as new, when
// it was already read by frontier or by an exact out-of-order mark before
// the wipe. Scoped to `memberIds` (never the whole roster) and paginated the
// same way, with the same bounded-stream guard.
//
// Returns the LOWEST frontier among the members of `memberIds` that are
// trusted to have one, or null when none are. Only a member already in
// `seededMemberIds` -- the roster the snapshot just seeded, i.e. a member
// that already existed in the team's roster at the moment this install
// pulled it -- has its server frontier trusted, floor included. The server
// cannot otherwise tell "never read" from "read everything through the
// floor": a listed member with no recorded read gets a frontier SYNTHESIZED
// at the floor (measured against the reference server's own query --
// GREATEST(COALESCE(frontier, 0), floor) -- for every listed member, not
// only ones with a real row), indistinguishable on the wire from a member
// who genuinely read that far. A member this install did not just pull as
// part of an existing roster has nothing to walk back for regardless of
// what the server reports; stage 2 is expected to return explicit presence
// and remove the need for this distinction at all.
async function committedReadPosition(config, memberIds, known, seededMemberIds, pageLimit, dependencies = {}) {
  const requestCall = dependencies.requestCall ?? request;
  const driverCall = dependencies.driverCall ?? driver;
  const rosterSequencesCall = dependencies.rosterSequencesCall ?? rosterSequencesFor;
  const consistentReadStateContextCall =
    dependencies.consistentReadStateContextCall ?? consistentReadStateContext;
  const walkable = new Set([...memberIds].filter((id) => seededMemberIds.has(id)));
  if (walkable.size === 0) return null;

  const driverCapabilities = await driverCall("capabilities", config, []);
  if (!stage2ReadStateSupported(driverCapabilities)) return null;
  const initialCapabilities = await requestCall(config, "/v1/capabilities");
  validateCapabilities(config, initialCapabilities);
  const { capabilities, members } = await consistentReadStateContextCall(
    config, initialCapabilities, requestCall);

  const unlisted = unlistedReadMembers(capabilities, members, known);
  const askUnlisted = Array.isArray(capabilities?.features) &&
    capabilities.features.includes("unlisted-member-read-state");
  const readMembers = [...members, ...unlisted].filter((member) => walkable.has(member.member_id));
  if (readMembers.length === 0) return null;
  const readMemberIds = new Set(readMembers.map((member) => member.member_id));

  const rosterSeqs = await rosterSequencesCall(config, dependencies);
  // The driver may answer "skipped" (what it read changed under it) and then wrote nothing: no
  // member row is activated, so the apply below would be refused or silently record nothing for
  // them. This is a one-shot, not a cycle that tries again soon, so ask again a few times, and when
  // it still will not settle say so (the callers state it and the unread gap stays open) rather
  // than apply against rows this call never wrote.
  let prepared = null;
  for (let attempt = 0; attempt < 4 && prepared === null; attempt += 1) {
    const answer = await driverCall("read-prepare", config, [{ type: "sync_read_context",
      min_available_seq: capabilities.min_available_seq, current_seq: capabilities.current_seq,
      members: readMembers, local_agents: [...new Set(readMembers.map((member) => member.name))],
      roster_seqs: rosterSeqs }]);
    if (!Array.isArray(answer) || !answer.some((record) => record?.type === "sync_read_skipped")) prepared = answer ?? [];
  }
  if (prepared === null) throw new Error("the read state would not settle (it kept changing while it was read)");

  const pageRequest = (pageAfter) => JSON.stringify(askUnlisted
    ? { updates: [], page_after: pageAfter, page_limit: pageLimit, include_unlisted_members: true }
    : { updates: [], page_after: pageAfter, page_limit: pageLimit });

  const frontiers = new Map();
  const seenFrontiers = new Set();
  let pageAfter = null;
  let pageCount = 0;
  for (;;) {
    // safeToRepeat: an empty-updates page is a pure read.
    const page = await requestCall(config, "/v1/read-state/sync", { method: "POST", safeToRepeat: true,
      headers: { "Content-Type": "application/json" }, body: pageRequest(pageAfter) });
    validateReadStatePage(config, page, pageLimit, pageAfter);
    // The same stream-integrity checks `readStateCycle` already runs:
    // `validateReadStatePage` only validates ONE page at a time, not that
    // the whole stream is coherent or complete. A member repeated across
    // pages, or a listed member the stream never answers at all, must stop
    // this with a visible error -- never a silent "nothing to walk for",
    // which would quietly drop the unread recovery this function exists for.
    for (const item of page.items) {
      if (item.kind === "frontier" && seenFrontiers.has(item.member_id)) {
        throw new Error("read-state stream repeated a member frontier");
      }
      if (item.kind === "frontier") seenFrontiers.add(item.member_id);
    }
    const records = [{ type: "sync_read_snapshot",
      min_available_seq: page.min_available_seq, current_seq: page.current_seq },
    ...page.items.filter((item) => readMemberIds.has(item.member_id)).map((item) => item.kind === "frontier" ?
      { type: "sync_read_frontier", member_id: item.member_id, server_seq: item.server_seq } :
      { type: "sync_read_exact", member_id: item.member_id, wire_id: item.wire_id })];
    await driverCall("read-apply", config, records);
    for (const item of page.items) {
      if (item.kind === "frontier" && readMemberIds.has(item.member_id)) {
        frontiers.set(item.member_id, BigInt(item.server_seq));
      }
    }
    pageCount += 1;
    if (pageCount > 65_536) throw new Error("read-state pagination exceeded the bounded stream size");
    if (!page.has_more) break;
    pageAfter = page.next_page_after;
  }
  // The size check is against the FULL listed roster (`members`), not the
  // `readMembers` this call happens to care about: without
  // `include_unlisted_members` the server answers for every listed member
  // regardless of which ones this lookup is walkable for, exactly as
  // `readStateCycle`'s own check (`members.length`) assumes. Comparing
  // against the filtered `readMembers` instead made a perfectly complete
  // stream from an older server -- one with a departed member, or a member
  // outside the pulled snapshot, neither of them walkable here -- fail this
  // check on every first pull. The presence check stays scoped to
  // `readMembers`: those are the only members this call actually depends on
  // an answer for.
  if ((!askUnlisted && seenFrontiers.size !== members.length) ||
      readMembers.some((member) => !seenFrontiers.has(member.member_id))) {
    throw new Error("read-state stream omitted a member frontier");
  }
  let lowest = null;
  for (const id of walkable) {
    const value = frontiers.get(id);
    if (value === undefined) continue;
    if (lowest === null || value < lowest) lowest = value;
  }
  return lowest;
}

// After `--sync fetch` starts from now, walk back with the existing
// older-page path (`historyPage`) until every page down to `readPosition` is
// fetched, or the server's retention floor is reached first. `historyPage`
// already stops at the floor on its own (it is the same path `history
// --before` uses), so this only adds an upper stop once the gap it exists
// to close is closed -- it is never asked to walk further than that.
//
// Bounded, two ways at once: a server that never lets `from` reach
// `readPosition` (a bug, or a floor that moved between calls) must not hang
// this pull, or run away on process count, forever. Each `historyPage` call
// spawns its own storage-driver child processes on top of its own HTTP
// request (measured: 2 driver spawns per page), so an unbounded walk during
// a plain connect is the exact shape review item 4 watches for. A SMALL page
// count caps that count outright; the shared deadline caps the wall-clock
// time across every page, not merely the one `historyPage` already gives
// itself per call. Hitting either bound is "incomplete", not a failure -- the
// pull still has everything from now on, which is the one guarantee
// `--sync fetch` makes; it says so and continues rather than throwing.
const FETCH_GAP_MAX_PAGES = 20;
const FETCH_GAP_DEADLINE_MS = 10000;
// Returns { complete: true } only when the walk is known to have reached
// readPosition (or the server's own floor/complete outcome, which means
// there was nothing further back to get). Every early-return path -- a page
// fetch throwing, or the bounded page count running out -- returns
// { complete: false } instead of silently treating "stopped" as "done": a
// caller that clears an "owed" marker on this result must see the
// difference (#2350 review).
async function fetchDownToReadPosition(config, readPosition, pageLimit, dependencies = {}) {
  const historyPageCall = dependencies.historyPageCall ?? historyPage;
  const deadlineAt = dependencies.fetchGapDeadlineAt ?? (Date.now() + FETCH_GAP_DEADLINE_MS);
  for (let pages = 0; pages < FETCH_GAP_MAX_PAGES; pages += 1) {
    let result;
    try {
      result = await historyPageCall(config, { pageLimit, deadlineAt }, dependencies);
    } catch (error) {
      process.stderr.write(
        `agmsg: could not fetch an older page toward this member's read position (${error.message}); ` +
        "stopping here -- the gap between now and that position is incomplete.\n");
      return { complete: false };
    }
    if (result.outcome === "complete" || result.outcome === "floor") return { complete: true };
    // outcome === "fetched": stop once this page's lowest sequence reaches at
    // or below readPosition -- everything above it is covered -- or once the
    // server says there is nothing more to fetch even though it has not.
    if (BigInt(result.from) <= readPosition + 1n || !result.more) return { complete: true };
  }
  process.stderr.write(
    "agmsg: --sync fetch could not walk all the way back to this member's read position within a bounded " +
    "number of pages; stopping here -- the gap between now and that position is incomplete.\n");
  return { complete: false };
}

async function applySeededRoster(config, opened, rosterDriverCall) {
  const { seedSequence, members } = opened;
  const occurredAt = SEEDED_ROSTER_OCCURRED_AT;
  const records = members.map((member) => {
    const mutationId = seededMutationId(
      config.remote_team_id, opened.epoch, seedSequence, member.member_id);
    return {
      type: "sync_pull_message", id: mutationId, server_seq: seedSequence,
      server_received_at: occurredAt, status: "importable",
      projection: { kind: MEMBER_JOINED_KIND, mutation_id: mutationId,
        member_id: member.member_id, name: member.name, occurred_at: occurredAt },
    };
  });
  await rosterDriverCall("apply", config,
    [...records, { type: "sync_pull_cursor", next_after: seedSequence }]);
  return BigInt(seedSequence);
}

export async function pullBootstrap(args, dependencies = {}) {
  const publicSnapshotCall = dependencies.publicSnapshotCall ?? publicSnapshot;
  const requestPublicCall = dependencies.requestPublicCall ?? requestPublic;
  const evaluateCall = dependencies.evaluateCall ?? evaluatePull;
  const driverCall = dependencies.driverCall ?? driver;
  const rosterDriverCall = dependencies.rosterDriverCall ?? rosterDriver;
  const eventCall = dependencies.eventCall ?? event;
  const team = requireName(args.team, "team");
  const teamId = args["team-id"] ?? "";
  if (!UUID_V7.test(teamId)) throw new Error("team-id must be a canonical UUIDv7");
  // An address that is itself a credential arrives in the environment, not in argv.
  const serverUrl = args.endpoint ?? process.env.AGMSG_REMOTE_ENDPOINT ?? "";
  if (!serverUrl) throw new Error("endpoint is required");
  // Decided before any request (the same rule connect/pull's shell wrapper
  // applies), so this entry point is safe to call on its own, not just safe
  // behind remote.sh's own check: a plain-http address to an internet host is
  // refused, unless the caller requires an age-v1 team (pull --e2ee). Then the
  // bodies are sealed, and the snapshot below refuses any other cipher before
  // a single message is fetched.
  const endpointCheck = validateEndpointFor(serverUrl,
    { sealed: args["require-cipher"] === "age-v1" });
  if (!endpointCheck.ok) throw new Error(endpointCheck.message);
  const limit = Number(args.limit ?? 1000);
  if (!Number.isInteger(limit) || limit < 1 || limit > 1000) throw new Error("limit must be 1..1000");

  // There is no connected binding yet, so this one call validates itself
  // rather than going through the checks the rest of the pull relies on.
  const pullStartedAt = Date.now();
  // THE HOST, NEVER THE ENDPOINT: the host names the destination, and nothing
  // after it belongs in a line people paste. This line is the
  // one people paste -- it exists because someone sat in front of a silent
  // command for 79 minutes and then wrote an issue about it.
  //
  // `hostOf` rather than anything written here: it is `new URL(...).host`, which
  // drops path, query, fragment AND userinfo, and is already the rule this file
  // uses for the refusal record `status` prints. `remote.sh` holds the same rule
  // in shell (`_remote_endpoint_display`), and the reason both drop the path
  // before the userinfo is that an `@` inside a path would otherwise decide
  // where the host ends -- a URL parser gets that right without being told.
  //
  // The team name is what makes host-only enough to name the destination: a
  // team has one endpoint.
  pullProgress(pullStartedAt,
    `pulling ${team} from ${hostOf(serverUrl) ?? "an unreadable endpoint"}` +
    " -- this can take several minutes");
  const teamSnapshot = await publicSnapshotCall(serverUrl, teamId);
  // pull --e2ee: the caller said the team is encrypted, and the address rule
  // was lifted on that word. The snapshot is the first answer that can confirm
  // it; a team the server declares anything else is refused here, before a
  // single message is fetched over an address chosen for sealed bodies.
  const requiredCipher = args["require-cipher"];
  if (requiredCipher !== undefined) {
    if (requiredCipher !== "age-v1") throw new Error("require-cipher must be age-v1");
    if (teamSnapshot.cipher_profile !== "age-v1") {
      throw new Error("pull --e2ee: the server declares team " +
        `'${team}' as not encrypted ` +
        `(cipher profile ${JSON.stringify(teamSnapshot.cipher_profile ?? null)}); ` +
        "nothing was fetched. Pull it without --e2ee from an https:// or " +
        "local, LAN or tailnet address.");
    }
  }
  const config = {
    format_version: 1,
    local_team: team,
    server_url: serverUrl,
    server_instance_id: teamSnapshot.server_instance_id,
    remote_team_id: teamSnapshot.team_id,
    protocol_version: Number(PROTOCOL),
    cipher_profile: "none",
    local_security_history: [{
      local_security_revision: "0", effective_from_seq: "1",
      minimum_security_mode: "plaintext-allowed",
    }],
  };
  await eventCall("pull.bootstrap.snapshot", {
    team_id: teamSnapshot.team_id, team_name: teamSnapshot.team_name,
    min_available_seq: teamSnapshot.min_available_seq,
  });

  // Decision (2026-11-28): when the server does not advertise
  // roster-snapshot, nothing here changes -- today's path (replay every
  // roster mutation from min_available_seq) is exactly what runs below.
  // Advertised, and the GET or the snapshot's own open/verify fails (a
  // network error, a bad binding id, a bad digest, a non-canonical form):
  // (a) if the full roster history is still on the server as of the start
  // of this pull (min_available_seq here was already as low as it can be,
  // so a plain replay would still reconstruct the whole roster correctly
  // on its own) -- warn once, on one stated line, and fall back to that
  // replay, exactly as today; (b) if retention has already cut that
  // history, a replay could reconstruct the WRONG roster with nothing to
  // say so, so this stops before writing anything, with the reason and the
  // exact rerun command. A failure WRITING a snapshot this machine already
  // validated (the local roster driver) is kept distinct from a failure
  // reading or verifying it: that is this machine's own storage, not the
  // server's data, and always stops the same way (b) does -- a local write
  // failure here means the replay below would likely fail the same way.
  // `seedSequence` stays null when there is nothing to skip against
  // (feature absent, a server that has never written one -- sequence null,
  // an empty team -- or (a) above): every roster mutation in the stream
  // applies exactly as it does today.
  let seedSequence = null;
  let seededMemberIds = new Set();
  // Lenient on purpose, unlike `sequence()`'s hard throw: a malformed
  // min_available_seq is an existing, unrelated display-safety case (the
  // cursor is shown as a placeholder, not trusted), and must not turn into
  // a crash of the whole bootstrap just because this feature now reads the
  // same field. Anything not recognizably canonical is treated as NOT
  // intact -- the safe default, since it forces the stop-before-writing
  // path rather than a silent replay fallback on an unverified value.
  //
  // Exactly "0", not "<= 1": the server's retention deletes every row with
  // team_seq <= through and then stores min_available_seq = through, so a
  // floor of "1" already means the row at sequence 1 itself is gone, not
  // merely that replay starts there. Only "0" (through has never moved)
  // means nothing has ever been cut.
  const historyIntact = teamSnapshot.min_available_seq === "0";
  // `--sync fetch`: start from now. The roster comes from the snapshot and the
  // cursor is set to max(snapshot sequence, retention floor) instead of replaying
  // messages. Anything that stops that (no feature, no snapshot yet, a snapshot
  // that cannot be read, a floor that is not a sequence) is a stated fallback to
  // today's full pull, never a silent one.
  const wantFetch = args.sync === "fetch";
  let fetchFallback = wantFetch && !(Array.isArray(teamSnapshot.features) &&
    teamSnapshot.features.includes("roster-snapshot")) ? "the server does not list roster-snapshot" : "";
  let fetchStart = null;
  if (Array.isArray(teamSnapshot.features) && teamSnapshot.features.includes("roster-snapshot")) {
    let opened;
    let snapshotSequence = null;
    try {
      const snapshot = await requestPublicCall(config, "/v1/roster-snapshot");
      if (snapshot.sequence !== null) {
        // `sequence` and `epoch` travel outside the sealed blob (see
        // `sealRosterSnapshot`'s own comment) and are read here whether or
        // not the blob itself can be opened: on a team that keeps its own
        // key, this install may not have it YET (key import happens by hand,
        // through `unlock`, not at pull time) -- `openAge` reports that
        // distinctly as `pending_key`, below. The sequence alone is enough to
        // start `--sync fetch` from now without ever reading the roster.
        snapshotSequence = snapshot.sequence;
        opened = await withSnapshotIdentity(snapshot.blob, process.env.AGMSG_PULL_KEY_BUNDLE,
          (identityFile, recipients) => openSnapshotForSeed(config, snapshot, identityFile, recipients));
      }
      else if (wantFetch) fetchFallback = "the server holds no roster snapshot yet";
    } catch (error) {
      // A missing key is not "the snapshot could not be read": the bytes are
      // fine, and the plaintext sequence they carry is already in hand. Do
      // not fall back to replaying everything just because the key has not
      // been handed over yet (`unlock` is how that happens) -- that would
      // pull a sealed team's entire retained history before it can even
      // decrypt any of it, which is exactly what `--sync fetch` exists to
      // avoid. Start from now on the sequence alone; the roster itself, and
      // this member's own read position, wait for `unlock`.
      if (error?.state === "pending_key" && wantFetch) {
        const floor = teamSnapshot.min_available_seq;
        if (typeof floor === "string" && /^[0-9]{1,20}$/.test(floor) &&
            typeof snapshotSequence === "string" && /^[0-9]{1,20}$/.test(snapshotSequence)) {
          fetchStart = BigInt(floor) > BigInt(snapshotSequence) ? BigInt(floor) : BigInt(snapshotSequence);
          process.stderr.write(
            "agmsg: this team's key is not installed yet; starting from now without the roster. " +
            "Run 'unlock' once you have the key, which brings in this member's read position too.\n");
        } else {
          fetchFallback = "the server's retention floor is not a readable sequence";
        }
      } else {
        if (wantFetch) fetchFallback = "the roster snapshot could not be read or verified";
        if (!historyIntact) {
          throw new Error(
            `the server's roster snapshot could not be read or verified (${error.message}), and ` +
            `retention has already cut the roster history this would otherwise replay; nothing ` +
            `was written. Rerun: ${pullRerunCommand(args, serverUrl)}`);
        }
        // A computer that simply has no key yet is not a fault: the snapshot
        // is sealed, the key arrives with the approval this pull is about to
        // ask for, and the replay below is the expected road, so nothing is
        // printed for it. Any other reason (a network error before the key was
        // looked at, a snapshot that does not open although the key is here)
        // keeps its line. Both are recorded; the record says key_here: false only
        // when the reason is exactly the missing key, and makes no claim about
        // a key otherwise.
        const noKeyYet = error?.state === "pending_key" && error.message === "age identity is not installed";
        await eventCall("pull.bootstrap.roster_snapshot_unread", {
          reason: error.message, replaying_history: true, ...(noKeyYet ? { key_here: false } : {}),
        });
        if (!noKeyYet) {
          process.stderr.write(
            `agmsg: the server's roster snapshot could not be read or verified (${error.message}); ` +
            "the full roster history is still on the server, so it will be replayed instead.\n");
        }
      }
    }
    if (opened) {
      try {
        seedSequence = await applySeededRoster(config, opened, rosterDriverCall);
      } catch (error) {
        throw new Error(
          `the roster snapshot was read and verified, but could not be written locally (${error.message}); ` +
          `nothing further was done. Rerun: ${pullRerunCommand(args, serverUrl)}`);
      }
      // Members already in the team's roster at the moment this install
      // pulled it, per the snapshot just seeded -- not members this install
      // creates afterwards by its own join. The two are indistinguishable in
      // the server's read-state response alone: a member with no recorded
      // read gets a frontier synthesized AT THE FLOOR, the same value a
      // member who genuinely read everything through the floor would show
      // (measured against the reference server's own query, GREATEST(
      // COALESCE(frontier, 0), floor)). Stage 2 is expected to return
      // explicit presence instead; until then, this is what this install
      // itself can tell -- a member it just pulled INTO an existing roster
      // did not read anything yet that this bootstrap knows of walking back
      // for, so only a member from the seeded roster has its frontier
      // trusted, floor included.
      seededMemberIds = new Set(opened.members.map((member) => member.member_id));
      await eventCall("pull.bootstrap.roster_snapshot_seeded", {
        sequence: String(seedSequence), epoch: opened.epoch,
      });
      if (wantFetch) {
        const floor = teamSnapshot.min_available_seq;
        if (typeof floor === "string" && /^[0-9]{1,20}$/.test(floor)) {
          fetchStart = BigInt(floor) > seedSequence ? BigInt(floor) : seedSequence;
        } else {
          fetchFallback = "the server's retention floor is not a readable sequence";
        }
      }
    }
  }
  if (wantFetch && fetchStart === null) {
    process.stderr.write(
      `agmsg: --sync fetch cannot start from now (${fetchFallback || "no roster snapshot was used"}); ` +
      "pulling the full history instead.\n");
  }

  let cursor = String(teamSnapshot.min_available_seq ?? "0");
  let imported = 0;
  let pulledMessages = 0;
  let pulledRoster = 0;
  let pulledSealed = 0;
  let ageV1Envelopes = 0;
  if (fetchStart !== null) {
    // From now: no message is read. The next fetch continues after this cursor.
    const startCursor = String(fetchStart);
    await driverCall("apply", config, [{ type: "sync_pull_cursor", next_after: startCursor }]);
    await eventCall("pull.bootstrap.from_now", { next_after: startCursor });
    process.stderr.write(
      `agmsg: --sync fetch starts from now: older history is not pulled; ` +
      "this member's own unread messages are checked next.\n");
    cursor = startCursor;

    // A fresh or emptied store starting from now can skip a message sent
    // just before the roster snapshot above was rewritten: `fetchStart` is
    // max(snapshot sequence, retention floor), not this member's own read
    // position, and the snapshot can be rewritten after a message this
    // member was already sent but never fetched. Close that gap against the
    // server's own record of what this member has read, never against a
    // local file -- the store that would hold one is exactly what is
    // fresh or emptied here.
    const known = await (dependencies.localMemberIdsCall ?? localMemberIds)(config);
    const memberIds = known
      ? new Set([...known.ids].filter((id) => !known.left.has(id)))
      : new Set();
    if (memberIds.size > 0) {
      let readPosition = null;
      try {
        readPosition = await (dependencies.committedReadPositionCall ?? committedReadPosition)(
          config, memberIds, known, seededMemberIds, Math.min(limit, 1000), dependencies);
      } catch (error) {
        process.stderr.write(
          `agmsg: could not check this member's read position before starting from now (${error.message}); ` +
          "starting from now without it.\n");
      }
      if (readPosition !== null && readPosition < fetchStart) {
        const floor = BigInt(teamSnapshot.min_available_seq ?? "0");
        if (readPosition < floor) {
          process.stderr.write(
            `agmsg: this member's read position (${readPosition}) is below what the server still retains ` +
            `(${floor}); the messages between them cannot be fetched.\n`);
          readPosition = floor;
        }
        if (readPosition < fetchStart) {
          await (dependencies.fetchDownToReadPositionCall ?? fetchDownToReadPosition)(
            config, readPosition, Math.min(limit, 1000), dependencies);
        }
      }
    }
  }
  for (; fetchStart === null;) {
    // The cursor is the SERVER's value, and this path does not put it through
    // `sequence()` before using it. A canonical sequence is digits; anything
    // else goes to a terminal as a placeholder rather than as itself, because
    // this line is pasted and control characters travel.
    const shownCursor = /^[0-9]{1,20}$/.test(cursor) ? cursor : "an unreadable cursor";
    pullProgress(pullStartedAt,
      `fetching messages after ${shownCursor} (${imported} pulled so far)`);
    const page = await requestPublicCall(config,
      `/v1/teams/${teamId}/messages?after=${cursor}&limit=${limit}`);
    pullProgress(pullStartedAt, `applying ${page.messages.length} messages`);
    const records = [];
    for (const message of page.messages) {
      if (message.envelope?.cipher === "age-v1") ageV1Envelopes += 1;
      records.push({ type: "sync_pull_message", ...message,
        ...(await evaluateCall(config, teamSnapshot, message)) });
    }
    const cursorRecord = { type: "sync_pull_cursor", next_after: page.next_after };
    const rosterRecords = records.filter((record) =>
      record.status === "importable" &&
      STORAGE_ROSTER_KINDS.includes(record.projection?.kind));
    const messageRecords = records.filter((record) => !record.projection?.kind);
    if (rosterRecords.length + messageRecords.length !== records.length) {
      throw new Error("pull bootstrap cannot apply this projection kind");
    }
    // Already in the seed: a roster mutation at or before the snapshot's own
    // sequence is skipped, never applied, when a snapshot was seeded above.
    // Replaying it anyway could regress the seeded state (an older rename or
    // leave undoing what the snapshot already reflects), and these records'
    // real mutation_ids are not the synthetic ones the seed used, so the
    // driver's own idempotence-by-mutation_id check would not catch this.
    const rosterRecordsToApply = seedSequence === null ? rosterRecords :
      rosterRecords.filter((record) => BigInt(record.server_seq) > seedSequence);
    const rosterApplied = rosterRecordsToApply.length > 0 ?
      await rosterDriverCall("apply", config, [...rosterRecordsToApply, cursorRecord]) : [];
    const applied = await driverCall("apply", config, [...messageRecords, cursorRecord]);
    await eventCall("pull.bootstrap.applied", {
      after: cursor, next_after: page.next_after,
      messages: page.messages.length, result: applied[0] ?? null,
      roster_result: rosterApplied[0] ?? null,
    });
    imported += page.messages.length;
    // Told apart for the caller's count: a record that opens as a message, one that opens as a roster
    // change (no text), and one that stays sealed (no key yet, so what it is is not known).
    pulledRoster += rosterRecords.length;
    pulledMessages += messageRecords.filter((record) => record.status === "importable").length;
    pulledSealed += messageRecords.filter((record) => record.status !== "importable").length;
    cursor = page.next_after;
    if (!page.has_more) break;
  }
  const result = {
    type: "pull_bootstrap_result", team: config.local_team,
    team_id: config.remote_team_id, team_name: teamSnapshot.team_name,
    server_instance_id: config.server_instance_id,
    // The binding the second machine records so it keeps syncing (the design's
    // "and continues"): the same capability snapshot connect stores, plus the
    // protocol version. Without it the pulled team has no connected binding and
    // the sync engine refuses to run.
    protocol_version: config.protocol_version,
    capabilities: teamSnapshot,
    imported,
    pulled_messages: pulledMessages,
    pulled_roster: pulledRoster,
    pulled_sealed: pulledSealed,
    age_v1_envelopes: ageV1Envelopes,
    ...(wantFetch ? { from_now: fetchStart !== null, cursor: fetchStart !== null ? String(fetchStart) : null } : {}),
  };
  process.stdout.write(`${JSON.stringify(result)}\n`);
  return result;
}

// `unlock`'s own half of the own-key `--sync fetch` gap `pullBootstrap` above
// cannot close by itself: on a team that keeps its own key, the key is not
// available at pull time, so that bootstrap starts from now WITHOUT the
// roster or this member's own read position (see the `pending_key` branch
// above). Once `unlock` has imported the key, this brings both in --
// fetching the latest roster snapshot (now readable), seeding it the same
// way a bootstrap would, and walking back only as far as this member's own
// read position -- never replaying the older pages that `--sync fetch`
// exists to skip.
//
// Idempotent and safe to run on a team whose roster was already seeded at
// pull time (ordinary own-key pull with the key already installed, or a
// repeat unlock): the seeded member_joined records reuse the same
// deterministic mutation_id as a plain re-seed at the same sequence, and
// `committedReadPosition`/`fetchDownToReadPosition` do nothing when this
// member is already caught up.
export async function unlockCatchUp(config, dependencies = {}) {
  const publicCall = dependencies.publicCall ?? requestPublic;
  const requestCall = dependencies.requestCall ?? request;
  const driverCall = dependencies.driverCall ?? driver;
  const rosterDriverCall = dependencies.rosterDriverCall ?? rosterDriver;
  const localMemberIdsCall = dependencies.localMemberIdsCall ?? localMemberIds;
  const committedReadPositionCall = dependencies.committedReadPositionCall ?? committedReadPosition;
  const fetchDownToReadPositionCall = dependencies.fetchDownToReadPositionCall ?? fetchDownToReadPosition;
  const eventCall = dependencies.eventCall ?? event;
  const pageLimit = Math.min(Number(dependencies.pageLimit ?? 1000), 1000);

  const snapshot = await publicCall(config, "/v1/roster-snapshot");
  if (snapshot.sequence === null) {
    return { type: "unlock_catch_up_result", roster_seeded: false,
      reason: "the server holds no roster snapshot yet" };
  }
  // The snapshot's own key_id, read the same way `withSnapshotIdentity` reads
  // it at pull time -- from the plaintext envelope metadata, before anything
  // is decrypted -- so a snapshot sealed under a key this install does not
  // (yet) have gets a stated reason instead of an opaque cipher error.
  let keyId;
  try {
    keyId = JSON.parse(Buffer.from(snapshot.blob, "base64").toString("utf8"))?.key_id;
  } catch {
    throw new Error("the roster snapshot blob is not a sealed envelope");
  }
  // The keys this computer HOLDS (the latest confirmed snapshot chain), not only the ones
  // in force from its journal: a computer that holds the newer key but has not yet taken in
  // the change record would otherwise say its key is "not installed" and stay locked.
  const epochEntry = typeof keyId === "string" ? heldEpoch(config, keyId) : null;
  const identityFile = epochEntry ? config.age_v1?.identity_files?.[keyId] : null;
  if (!identityFile) {
    throw new Error("this team's key is still not installed for the roster snapshot's key_id");
  }
  const opened = await openSnapshotForSeed(config, snapshot, identityFile, epochEntry.recipients);
  const seedSequence = await applySeededRoster(config, opened, rosterDriverCall);
  const seededMemberIds = new Set(opened.members.map((member) => member.member_id));
  await eventCall("unlock.catch_up.roster_snapshot_seeded", {
    sequence: String(seedSequence), epoch: opened.epoch,
  });

  const known = await localMemberIdsCall(config);
  const memberIds = known
    ? new Set([...known.ids].filter((id) => !known.left.has(id)))
    : new Set();
  // Tracks whether the read-position half genuinely finished, as distinct
  // from "there was nothing to check" (memberIds empty) or "nothing to walk"
  // (already caught up). Both of those are real completions; a caught
  // exception or an incomplete page walk are not, and must not be reported
  // as success -- the caller (cmd_unlock's catch-up-owed marker) clears its
  // "still owed" state on this function's success alone (#2350 review).
  let readPositionIncomplete = false;
  let readPosition = null;
  if (memberIds.size > 0) {
    try {
      readPosition = await committedReadPositionCall(
        config, memberIds, known, seededMemberIds, pageLimit, dependencies);
    } catch (error) {
      readPositionIncomplete = true;
      process.stderr.write(
        `agmsg: could not check this member's read position after unlock (${error.message}); ` +
        "the roster was brought in, but the unread gap could not be closed.\n");
    }
  }
  if (readPosition !== null) {
    const [bound] = await driverCall("history-bound", config, [], []);
    if (bound?.type === "sync_history_bound") {
      let top = BigInt(sequence(bound.transport_cursor, "transport cursor")) + 1n;
      for (const held of [bound.held_low, bound.marker]) {
        if (held === null || held === undefined) continue;
        const value = BigInt(sequence(held, "held history sequence"));
        if (value < top) top = value;
      }
      const capabilities = await requestCall(config, "/v1/capabilities");
      const floor = BigInt(sequence(capabilities.min_available_seq, "min_available_seq"));
      if (readPosition < floor) {
        process.stderr.write(
          `agmsg: this member's read position (${readPosition}) is below what the server still retains ` +
          `(${floor}); the messages between them cannot be fetched.\n`);
        readPosition = floor;
      }
      // Nothing to walk when this member's read position already reaches where
      // this install's own cursor stands: calling `fetchDownToReadPositionCall`
      // regardless would fetch one page it does not need, which is exactly the
      // replay `--sync fetch` exists to avoid.
      if (readPosition < top - 1n) {
        const gap = await fetchDownToReadPositionCall(config, readPosition, pageLimit, dependencies);
        if (!gap?.complete) readPositionIncomplete = true;
      }
    }
  }
  if (readPositionIncomplete) {
    // The roster is seeded (that part is done and stays done), but the read
    // position was not actually checked or the gap to it was not actually
    // closed: a nonzero exit here is what keeps the shell-side "catch-up
    // owed" marker set, so the next fetch retries just this half instead of
    // the whole unlock reporting success on an incomplete result.
    throw new Error("this member's read position could not be fully brought in after unlock " +
      "(the roster itself is seeded); rerun brings in the rest");
  }
  const result = { type: "unlock_catch_up_result", roster_seeded: true,
    sequence: String(seedSequence), epoch: opened.epoch,
    read_position: readPosition === null ? null : String(readPosition) };
  process.stdout.write(`${JSON.stringify(result)}\n`);
  return result;
}

// Resolve a team name to the teams carrying it. Like publicSnapshot this runs
// before any config exists, so it validates its own answer rather than going
// through the binding checks the rest of the client relies on.
export async function resolveTeam(args) {
  // An address that is itself a credential arrives in the environment, not in argv.
  const serverUrl = args.endpoint ?? process.env.AGMSG_REMOTE_ENDPOINT ?? "";
  if (!serverUrl) throw new Error("endpoint is required");
  const name = args.name ?? "";
  if (!name) throw new Error("name is required");
  let body;
  try {
    body = await publicGet(serverUrl, `/v1/teams?name=${encodeURIComponent(name)}`);
  } catch (error) {
    // A server that has no name lookup answers 404 for the route. That is not
    // "no such team" (an empty candidate list is a 200) and not weather, so it
    // gets its own fixed line, which pull turns into the retry instructions.
    if (error.status === 404) throw new Error("this server cannot look up teams by name");
    throw error;
  }
  // Nothing here is trusted. One candidate's team_id becomes this machine's
  // team identity; several are printed for an operator to read. Both happen
  // before a local team exists, so a bad answer has to stop the command rather
  // than thin out into "no such team" or reach a terminal as raw bytes. The
  // messages below deliberately quote no server value, for the same reason.
  const keysOf = (value) => Object.keys(value).sort().join(",");
  if (body.protocol_version !== 1 || !UUID_V7.test(body.server_instance_id ?? "") ||
      body.team_name !== name || !Array.isArray(body.teams)) {
    throw new Error("team lookup answer is not a lookup result for the requested name");
  }
  if (body.teams.length > MAX_TEAMS_PER_NAME) {
    throw new Error("team lookup returned more candidates than the protocol allows");
  }
  const teams = body.teams.map((candidate) => {
    if (!candidate || typeof candidate !== "object" ||
        keysOf(candidate) !== "current_seq,registered_at,team_id,team_name" ||
        !UUID_V7.test(candidate.team_id ?? "") || candidate.team_name !== name ||
        !TIMESTAMP.test(candidate.registered_at ?? "")) {
      throw new Error("a team lookup candidate is not a valid candidate");
    }
    sequence(candidate.current_seq, "team lookup current_seq");
    // Rebuilt field by field so only what was checked travels onward.
    return {
      team_id: candidate.team_id, team_name: candidate.team_name,
      registered_at: candidate.registered_at, current_seq: candidate.current_seq,
    };
  });
  process.stdout.write(`${JSON.stringify({
    type: "team_lookup_result", team_name: name, teams,
  })}\n`);
}

async function publicGet(serverUrl, path) {
  let response;
  const auth = await bearerFor(serverUrl);
  const teamPath = /^\/v1\/teams\/([^/?]+)/u.exec(path);
  const url = endpoint(serverUrl, path);
  try {
    response = await requestIdentity(url, {
      headers: {
        "Agmsg-Protocol-Version": PROTOCOL, "Agmsg-Client-Version": clientVersion(), ...auth,
        ...(teamPath && auth.Authorization ? { "Agmsg-Team-ID": decodeURIComponent(teamPath[1]) } : {}),
      },
      signal: AbortSignal.timeout(15_000),
    });
  } catch (error) {
    error.retryable = true;
    throw error;
  }
  const protocol = response.headers.get("agmsg-protocol-version");
  if (protocol !== PROTOCOL) {
    response.discard();
    if (response.status === 404 && protocol === null) throw notFoundNoProtocolError(url);
    throw new Error("response protocol version mismatch");
  }
  // Parsed from the raw text and the parse failure collapsed to a fixed
  // message, for the same reason the error code below is validated: a
  // malformed JSON body from an untrusted server reaches Node's own
  // SyntaxError.message as a fragment of the actual input, and that would
  // put raw response bytes on the operator's terminal now that this call's
  // stderr is not redirected away. send() below already avoids this shape
  // for the authenticated path; the public one needs the same boundary.
  let text;
  try { text = await response.text(); } catch (error) {
    error.retryable = true;
    throw error;
  }
  let body;
  try { body = JSON.parse(text); } catch {
    // httpStatus, not status: `status` decides whether a failure is retried, and
    // this error has never been retried. It only lets a caller that has to tell
    // a refused address (401, 410) from weather read what the server said.
    const invalid = new Error(`HTTP ${response.status} returned invalid JSON`);
    invalid.httpStatus = response.status;
    throw invalid;
  }
  if (!response.ok) {
    // This message is no longer only for a log: the resolve-team CLI
    // subcommand's stderr now reaches the operator's terminal directly, and
    // this call runs before any local team or credential exists, so the
    // server answering is not trusted. errorCode(body) returns whatever the
    // server put there with no format guarantee -- that is correct for its
    // other callers, but here it would let raw server bytes (control
    // characters, terminal escapes) reach a real terminal. Only a code
    // shaped like this protocol's own (lowercase kebab-case, the same shape
    // as every code this project actually defines) is echoed; anything else
    // collapses to the same fixed word errorCode() itself already falls
    // back to when no code was given at all.
    const code = errorCode(body);
    const safeCode = /^[a-z][a-z0-9-]{0,63}$/.test(code) ? code : "unknown-error";
    const error = new Error(`HTTP ${response.status} ${safeCode}`);
    error.status = response.status;
    throw error;
  }
  return body;
}

async function publicSnapshot(serverUrl, teamId) {
  const body = await publicGet(serverUrl, `/v1/teams/${teamId}`);
  if (body.team_id !== teamId || !UUID_V7.test(body.server_instance_id ?? "")) {
    throw new Error("team snapshot is not bound to the requested team");
  }
  return body;
}

// The same per-team registry lock remote.sh takes around every binding write
// (scripts/lib/registry-lock.sh): mkdir on teams/<team>/.config.lock is the
// primitive, so the two sides of the connection pair -- the shell writing the
// binding, this file writing the stored sync config -- serialize against each
// other, not just against themselves. Spin bounded the same way (~10s).
// Tracks the ONE team-config lock this process currently holds, so a
// terminating signal can release it before Node's default disposition tears
// the process down. There is at most one, because withTeamConfigLock is never
// called reentrantly within a single process (measured: SIGTERM with no
// handler installed skips a pending `finally` entirely -- the same failure
// mode as SIGKILL, not just power loss, so the ordinary stop path can leak
// this lock too).
let heldTeamConfigLock = null; // { lockDir, holderPath, token } | null

// Same ownership check as the shell side's _agmsg_lock_drop: remove the
// holder and the directory only when the recorded token is still ours. An
// operator may have removed a stuck lock and a successor taken the same path
// between our write and this call; deleting blind would take the lock away
// from whoever holds it now.
//
// Synchronous throughout, on purpose, and callable from a signal handler:
// the token compare and both removals happen on one call stack with no
// `await` anywhere in it, so process.exit() right after this returns can
// never land mid-release the way it could when this read the holder back
// asynchronously (nothing forces the event loop to run between here and the
// exit call that follows it).
function releaseTeamConfigLockSync(held) {
  // FIRST HOLD THE MARKER, THEN READ, THEN ACT (the shell side's rule): the
  // marker is renamed to this process's own name inside the directory (one
  // winner). Not there: a judge has it aside; write the mark FIRST and look
  // once more; still away = leave, the judge that puts it back frees the lock.
  // Nothing is unlinked on a look, and no marker held means nothing removed.
  const ownerPath = join(held.lockDir, ".owner");
  const mine = join(held.lockDir, `.freeing.${Math.floor(Date.now() / 1000)}.${process.pid}.${(hostname() || "h").replace(/[^A-Za-z0-9-]/g, "_")}.${randomBytes(2).toString("hex")}`);
  const claim = () => { try { renameSync(ownerPath, mine); return true; } catch { return false; } };
  if (!claim()) {
    try { writeFileSync(join(held.lockDir, `.released.${held.token}`), "", { flag: "wx", mode: 0o600 }); } catch { /* already there, or the directory is gone */ }
    if (!claim()) return;
    try { unlinkSync(join(held.lockDir, `.released.${held.token}`)); } catch { /* none */ }
  }
  let marked;
  try { marked = /^token (.+)$/m.exec(readFileSync(mine, "utf8"))?.[1]; } catch { marked = undefined; }
  if (marked !== held.token) {
    // not provably ours (another's, empty, unreadable): put it back without overwriting one that has appeared
    try { linkSync(mine, ownerPath); } catch { /* a marker is there already */ }
    try { unlinkSync(mine); } catch { /* gone */ }
    return;
  }
  // the plain copy only when it carries this token (read, then unlink)
  try {
    if (/^token (.+)$/m.exec(readFileSync(held.holderPath, "utf8"))?.[1] === held.token) unlinkSync(held.holderPath);
  } catch { /* already gone */ }
  try { unlinkSync(mine); } catch { /* already gone */ }
  try { rmdirSync(held.lockDir); } catch { /* already gone */ }
}

let teamConfigLockSignalHandlersInstalled = false;
function installTeamConfigLockSignalHandlers() {
  if (teamConfigLockSignalHandlersInstalled) return;
  teamConfigLockSignalHandlersInstalled = true;
  // $(128 + signum), the same convention registry-lock.sh's own traps use.
  // Not `async`: the handler must run start-to-finish on one call stack, the
  // same reason releaseTeamConfigLockSync is synchronous rather than a
  // sequence of awaited I/O the exit below could outrun.
  for (const [signal, exitCode] of [["SIGTERM", 143], ["SIGINT", 130]]) {
    process.on(signal, () => {
      const held = heldTeamConfigLock;
      heldTeamConfigLock = null;
      if (held) { try { releaseTeamConfigLockSync(held); } catch { /* best effort */ } }
      process.exit(exitCode);
    });
  }
}

export async function withTeamConfigLock(team, fn) {
  // Installed once, on first use: this changes shutdown behavior for the
  // whole process (Node otherwise terminates on SIGTERM/SIGINT with no
  // handler at all), so it is scoped to callers that actually take this lock
  // rather than applied unconditionally to every subcommand in this file.
  installTeamConfigLockSignalHandlers();
  const lockDir = join(dirname(teamConfigPath(team)), ".config.lock");
  const holderPath = `${lockDir}.holder`;
  const ownerPath = join(lockDir, ".owner");
  const token = randomBytes(16).toString("hex");
  const record = `token ${token}\npid ${process.pid}\ncommand remote-sync.mjs\nhost ${hostname()}\n`;
  // Ownership is the marker (same as registry-lock.sh): created exclusively
  // with the record written into it, then read back. Only a process whose own
  // token is in it owns the lock.
  const markerIsOurs = () => {
    try { return Boolean(token) && /^token (.+)$/m.exec(readFileSync(ownerPath, "utf8"))?.[1] === token; }
    catch { return false; }
  };
  const claimOwner = () => {
    try {
      writeFileSync(ownerPath, record, { flag: "wx", mode: 0o600 });
      return markerIsOurs();
    } catch { return false; }
  };
  for (let attempt = 0; ; attempt += 1) {
    try {
      mkdirSync(lockDir);
      if (claimOwner()) break;
      // a successor's marker is there: this process waits
    }
    catch (error) {
      if (error?.code !== "EEXIST") throw error;
    }
    if (markerIsOurs()) break;
    // A lock nobody holds is TAKEN OVER here the same way the shell side does
    // it: ONE judgement (scripts/lib/registry-lock.sh), asked through a helper,
    // only after a second of waiting and then once a second, so the free path
    // starts no process. The directory is never removed by the judge.
    if (attempt >= 100 && attempt % 100 === 0) {
      const judged = spawnSync("bash", [join(dirname(fileURLToPath(import.meta.url)), "lock-break-stale.sh"), lockDir],
        { encoding: "utf8", timeout: 15000, env: { ...process.env, AGMSG_TAKEOVER_RECORD: record, AGMSG_TAKEOVER_TOKEN: token } });
      if (judged.status === 0) {
        process.stderr.write(`agmsg: broke a registry lock at ${lockDir} that nobody holds (took it over): ${String(judged.stdout).trim()}\n`);
        break;
      }
      if (markerIsOurs()) break;
    }
    if (attempt >= 1000) {
      if (markerIsOurs()) break;
      throw new Error(`timed out acquiring the team registry lock at ${lockDir}; ` +
        "if no agmsg command is running against this team, remove that directory and re-run");
    }
    await new Promise((resolveSleep) => setTimeout(resolveSleep, 10));
  }
  // The copy older versions and doctor read, beside the directory; written only
  // after ownership was proven.
  const held = { lockDir, holderPath, token };
  try { writeFileSync(holderPath, record); } catch { /* best-effort: the marker already says who holds it */ }
  heldTeamConfigLock = held;
  try {
    return await fn();
  } finally {
    heldTeamConfigLock = null;
    releaseTeamConfigLockSync(held);
  }
}

// Align the stored sync configuration's server_url with the binding's endpoint
// after remote.sh has moved it. Only the ADDRESS moves: the identity triple
// (server_instance_id, remote_team_id, protocol_version) must match between the
// stored config and the binding, or this is not the same connection and nothing
// is written. The new address is then verified end-to-end -- request() checks
// the protocol header and validateBinding compares the response's identity
// against this config -- before the config is replaced. Without this step, an
// endpoint change would strand any team with a stored sync config: loadConfig
// refuses a config whose server_url differs from the binding, and configure
// refuses to replace an existing binding at all.
//
// One invariant covers both halves of the pair: EITHER file is written only
// under the team registry lock, and only against a binding_revision the writer
// verified. Binding writes (remote.sh) advance the revision under that lock;
// this write requires it unchanged, re-read under the same lock. Without the
// re-check, two concurrent set-endpoints interleave so that the slower
// alignment -- verified against a binding that has since moved again -- lands
// its stale config over the faster one's completed pair (#739 review). The
// network verification stays OUTSIDE the lock: holding a spin lock across a
// 15s-timeout request would starve every concurrent lifecycle command.
export async function setEndpoint(args) {
  const team = requireName(args.team, "team");
  const binding = await readConnectedBinding(team);
  let value;
  try {
    value = await readStoredSyncConfig(team);
  } catch (error) {
    if (error?.code !== "ENOENT") throw error;
    // Plain teams may have no stored sync config: loadConfig synthesizes one
    // from the binding on every start, so the moved endpoint is already the
    // one the engine will use. Nothing to write.
    await event("endpoint.aligned", { team, stored_config: false });
    return;
  }
  if (value.local_team !== team ||
      value.server_instance_id !== binding.server_instance_id ||
      value.remote_team_id !== binding.remote_team_id ||
      value.protocol_version !== binding.protocol_version) {
    throw new Error("stored sync configuration does not belong to this team's binding");
  }
  if (value.server_url === binding.endpoint) {
    await event("endpoint.aligned", { team, stored_config: true, changed: false });
    return;
  }
  const candidate = { ...value, server_url: binding.endpoint };
  const capabilities = await request(candidate, "/v1/capabilities");
  validateCapabilities(candidate, capabilities);
  await withTeamConfigLock(team, async () => {
    const current = await readConnectedBinding(team);
    if (current.endpoint !== binding.endpoint ||
        current.binding_revision !== binding.binding_revision) {
      throw new Error(
        "the team's binding moved while this alignment was verifying; nothing was written -- the newer set-endpoint owns the stored configuration now");
    }
    await writeConfig(configPath(team), candidate);
  });
  await event("endpoint.aligned", { team, stored_config: true, changed: true });
}

// ---- key escrow (the server holds a wrapped copy of an epoch's key) ----------
//
// Neither command talks to the server: the shell carries the request through
// curl (the address is a credential and stays out of a command line), and these
// only build a request body and open a response, so everything that touches a
// private key stays in this file.

const AGE_SECRET_KEY_LINE = /^AGE-SECRET-KEY-[0-9A-Z]+$/u;

// ---- v2 registration: the epoch's key sealed to the account key and to every live device ----
//
// The body carries NO readable key. The same cumulative handoff document (epochs 1..N, the one
// escrowOpenBundle opens) is sealed once to the account public key and once to each live device of
// the team, in this process. The answers of GET /v1/account/key and GET /v1/teams/<id>/devices
// decide who the seals are for; the server only stores them.

const ACCOUNT_PUB_RE = /^age1[0-9a-z]{58}$/u;
// The device id is opaque: whatever string the server issued at approval (device-token.mjs stores it
// per server and sends it in the token routes). No prefix is assumed.
const DEVICE_ID_RE = /^[A-Za-z0-9_-]{1,128}$/u;
const MAX_DEVICES = 256;

// null when the account has no key yet or the server has no such route (today's body stays).
export async function readAccountKey(binding, get = (path) => requestUnbound(binding, path, { method: "GET" }),
  { splitHost = false } = {}) {
  let body;
  try { body = await get("/v1/account/key"); } catch (error) {
    // The v1 body (which carries the readable key) is sent only when the server says this account has
    // no key (404 no_account_key), or when it is a server with no api/data-plane split (self-hosted,
    // OSS) and does not route this path at all. On a split host (agmsg cloud) an unknown-route 404
    // means this read went to the wrong host: that is stated and nothing is sent. Any other failure
    // is a stop as well.
    const notFound = error?.status === 404 || error?.httpStatus === 404;
    if (notFound && errorCode(error.body) === "no_account_key") return null;
    if (notFound && !splitHost) return null;
    throw notFound
      ? new Error("the server did not answer for the account key at the address this computer has recorded for it; nothing was sent. Connect the team again, or update agmsg.")
      : error;
  }
  if (!Number.isInteger(body?.account_key_version) || body.account_key_version < 1 ||
      typeof body.account_pub !== "string" || !ACCOUNT_PUB_RE.test(body.account_pub)) {
    throw new Error("the account key the server sent is not in the expected form; nothing was sent");
  }
  return { version: body.account_key_version, pub: body.account_pub };
}

// The live devices of the team (state ok), the calling device included.
export async function readTeamDevices(binding, get = (path) => requestUnbound(binding, path, { method: "GET" })) {
  const body = await get(`/v1/teams/${encodeURIComponent(binding.remote_team_id)}/devices`);
  if (!Array.isArray(body?.devices) || body.devices.length > MAX_DEVICES) {
    throw new Error("the device list the server sent is not in the expected form; nothing was sent");
  }
  const seen = new Set();
  const live = [];
  for (const device of body.devices) {
    if (typeof device?.device_id !== "string" || !DEVICE_ID_RE.test(device.device_id) ||
        typeof device.recipient !== "string" || !ACCOUNT_PUB_RE.test(device.recipient)) {
      throw new Error("the device list the server sent is not in the expected form; nothing was sent");
    }
    if (device.state !== "ok" || seen.has(device.device_id)) continue;
    seen.add(device.device_id);
    live.push({ device_id: device.device_id, recipient: device.recipient });
  }
  if (live.length === 0) throw new Error("the server lists no live device for this team; nothing was sent");
  return live;
}

// Always in this process, whatever ageMode() says: the recipients are fresh X25519 keys (an account
// key and device keys), so there is no plugin or hardware-key case for an age binary to honour, and
// one seal per device must not start one process per device.
async function sealTo(recipient, plaintext) {
  return jsEncrypt([recipient], plaintext);
}

// Pure but for the injected seal and signature: the vectors file drives this with fixed ones.
//   chain       the snapshots this machine holds, oldest first (index i is epoch i + 1)
//   identities  key_id -> the age identity text
export async function buildEscrowBodyV2({ chain, epoch, identities, account, devices, teamId,
  seal = sealTo, signText }) {
  if (!Number.isInteger(epoch) || epoch < 1) throw new Error("the epoch is not valid");
  for (let number = 1; number < epoch; number += 1) {
    if (!chain[number - 1] || chain[number - 1].epoch_revision !== String(number - 1)) {
      throw new Error(`this machine does not hold epoch ${number} of the team, so it cannot register epoch ${epoch}; ` +
        "another computer of the team that holds every epoch can rotate");
    }
  }
  const snapshot = chain[epoch - 1];
  if (!snapshot || snapshot.epoch_revision !== String(epoch - 1)) throw new Error(`this machine holds no epoch ${epoch} for the team`);
  const snapshots = chain.slice(0, epoch);
  const entries = [];
  const seenKeys = new Set();
  for (const item of snapshot.history) {
    if (seenKeys.has(item.key_id)) continue;
    seenKeys.add(item.key_id);
    const identity = identities[item.key_id];
    if (typeof identity !== "string" || !AGE_SECRET_KEY_LINE.test(identity)) throw new Error(`the local key for ${item.key_id} is missing or not an age identity`);
    entries.push({ key_id: item.key_id, identity });
  }
  const plaintext = canonicalJson({ format_version: 1, type: "agmsg_age_v1_handoff", snapshots, identities: entries });
  const epochs = Array.from({ length: epoch }, (_, index) => index + 1);
  const last = snapshot.history.at(-1);
  const snapshotBytes = Buffer.from(canonicalJson(snapshot), "utf8");
  const accountSealed = Buffer.from(await seal(account.pub, plaintext));
  const copies = [];
  for (const device of devices) {
    copies.push({ device_id: device.device_id, recipient: device.recipient,
      sealed_b64: Buffer.from(await seal(device.recipient, plaintext)).toString("base64"), epochs });
  }
  const body = {
    v: 2, epoch, key_id: last.key_id, recipient: last.recipients?.[0],
    snapshot_b64: snapshotBytes.toString("base64"),
    sig: signText(epochV2SignedText(teamId, epoch, last.key_id, snapshotBytes, account.version, accountSealed)),
    account: { account_key_version: account.version, account_pub: account.pub, sealed_b64: accountSealed.toString("base64"), epochs },
    device_copies: copies,
    account_sig: null,
  };
  const text = canonicalJson(body);
  if (text.includes("AGE-SECRET-KEY") || "identity" in body) throw new Error("the registration body would carry a readable key; nothing was sent");
  return { body, text };
}

// A local own-key decision always wins over the server. Older bindings have
// no kind: only a matching unfinished connect, or the server naming a snapshot
// already in this computer's confirmed chain, establishes publication intent.
export async function assertEscrowPublishAllowed(team, { ownOnly = false } = {}) {
  const stored = await readConnectedBinding(team);
  if (stored.team_mode === "own") {
    throw new Error(`Team '${team}' keeps its own key, so it is not sent to the server. Nothing was sent.`);
  }
  if (ownOnly) return stored;
  if (stored.team_mode === "default") return stored;
  const unknown = () => new Error(`Could not tell whether team '${team}' keeps its own key, so nothing was sent.`);
  const root = process.env.AGMSG_SYNC_CONNECTION_DIR ?? process.env.SKILL_DIR;
  if (!root) throw unknown();
  const origin = apiOriginOf(root, stored.endpoint);
  try {
    const pending = await readBoundedAuthorityFile(
      join(root, "run", "remote-credentials", `escrow-pending.${team}`), 8192, true);
    const lines = pending.toString("utf8").split("\n");
    if (lines.length === 5 && lines[4] === "" && lines[0] === "escrow-pending-v1" &&
        lines[1] === stored.endpoint.replace(/\/$/u, "") &&
        /^https?:\/\/.+/u.test(lines[2]) &&
        new URL(lines[2]).origin === new URL(stored.device_endpoint || origin.origin).origin &&
        /^(?:all|from:.+)$/u.test(lines[3])) return stored;
  } catch { /* no authenticated local connect intent; require an existing epoch */ }
  try {
    const responseFile = process.env.AGMSG_ESCROW_SERVER_RESPONSE;
    if (!responseFile) throw unknown();
    const answer = parseStrictJson((await readBoundedAuthorityFile(responseFile, 8 * 1024 * 1024, true)).toString("utf8"));
    if (!Array.isArray(answer?.epochs) || answer.epochs.length === 0 || answer.epochs.length > 1000 ||
        answer.epochs.some((epoch, index) => epoch !== index + 1) ||
        !/^[0-9a-f]{64}$/u.test(answer.snapshot_sha256 ?? "")) throw unknown();
    const chain = await localSnapshotChain(team);
    const known = chain[answer.epochs.length - 1];
    // The digest binds the key id, recipient, revision and complete history;
    // the server's uncorrelated claim that it has some key is insufficient.
    if (!known || ageSnapshotDigest(known) !== answer.snapshot_sha256) throw unknown();
    return stored;
  } catch { throw unknown(); }
}

// The v2 body for a team whose account has a key; null when it has none (today's body then).
async function escrowEpochBodyV2(args, team, epoch, { probe = false } = {}) {
  await assertEscrowPublishAllowed(team);
  const stored = await readConnectedBinding(team);
  // The account key and the device list are served by the api (app) host, not the data plane.
  const installRoot = process.env.AGMSG_SYNC_CONNECTION_DIR ?? process.env.SKILL_DIR;
  if (!installRoot) throw new Error("sync connection root is unavailable");
  const origin = apiOriginOf(installRoot, stored.endpoint);
  const binding = { server_url: origin.origin, remote_team_id: stored.remote_team_id,
    server_instance_id: stored.server_instance_id };
  const account = await readAccountKey(binding, undefined, { splitHost: origin.split });
  if (account === null) return null;
  if (probe) return "v2";
  const devices = await readTeamDevices(binding);
  const chain = await localSnapshotChain(team);
  const identities = {};
  for (const item of (chain[epoch - 1]?.history ?? [])) {
    if (identities[item.key_id] !== undefined) continue;
    const text = await readFile(replacementIdentityPath(team, item.key_id), "utf8").catch(() => "");
    const lines = text.split("\n").map((line) => line.trim()).filter((line) => AGE_SECRET_KEY_LINE.test(line));
    if (lines.length === 1) identities[item.key_id] = lines[0];
  }
  const installDir = process.env.AGMSG_SYNC_CONNECTION_DIR ?? process.env.SKILL_DIR;
  if (!installDir) throw new Error("sync connection root is unavailable");
  const { text } = await buildEscrowBodyV2({
    chain, epoch, identities, account, devices, teamId: args["team-id"],
    signText: (signed) => signEpochText(installDir, signed),
  });
  return text;
}

// A body that carries a readable key (v1) is built only for a server that does not take one kind of team only. The engine
// asks the server itself, at the moment before the body is built, so the caller, the process and a resumed or repeated
// run do not matter. One health read, and only on this path (the account has no key). A server that lists
// one-team-kind: never built. One that does not list it: as today. A health that cannot be read: not built, and the
// run can be repeated.
async function assertReadableBodyAllowed(team) {
  const stored = await readConnectedBinding(team);
  const installRoot = process.env.AGMSG_SYNC_CONNECTION_DIR ?? process.env.SKILL_DIR;
  if (!installRoot) throw new Error("sync connection root is unavailable");
  const origin = apiOriginOf(installRoot, stored.endpoint);
  const binding = { server_url: origin.origin, remote_team_id: stored.remote_team_id,
    server_instance_id: stored.server_instance_id };
  let health;
  try { health = await requestUnbound(binding, "/v1/health", { method: "GET" }); } catch { health = undefined; }
  if (health === null || typeof health !== "object" || Array.isArray(health)) {
    throw new Error(`Could not check with the server how team '${team}' keeps its key, so none of its keys were sent. Run the same command again.`);
  }
  // "features" absent: an older server, as today. Present and not a list: the answer cannot be read.
  if (health.features !== undefined && !Array.isArray(health.features)) {
    throw new Error(`Could not check with the server how team '${team}' keeps its key, so none of its keys were sent. Run the same command again.`);
  }
  if (Array.isArray(health.features) && health.features.includes("one-team-kind")) {
    throw new Error(`Your account has no key yet, so no key of team '${team}' was sent. Open the approval page again and finish setting up the key there, then run the same command again.`);
  }
}

// The body of POST <address>/v1/keys/epochs. It carries the epoch's private
// identity, so it goes to stdout for a 0600 file and nowhere else.
export async function escrowEpochBody(args) {
  // No team key is read, including for a sealed v2 body, until the local
  // binding permits publication. A server's refusal comes too late to protect
  // a readable v1 request body.
  if (args.meta === undefined) {
    if (args.team === undefined) throw new Error("Could not tell whether this team keeps its own key, so nothing was sent.");
    const allowed = await assertEscrowPublishAllowed(requireName(args.team, "team"));
    if (args["team-id"] !== undefined && args["team-id"] !== allowed.remote_team_id) {
      throw new Error("the publication team does not match the connected team; nothing was sent");
    }
  }
  const epoch = Number(args.epoch);
  if (!Number.isInteger(epoch) || epoch < 1) throw new Error("escrow-epoch-body requires --epoch >= 1");
  let keyId = args["key-id"];
  let recipient = args.recipient;
  let identityPath = args.identity;
  let snapshot;
  if (args.team !== undefined) {
    // The epoch's own snapshot, key and recipient from this machine's chain, so
    // a run that stopped part way can send the epochs that are missing in order.
    const team = requireName(args.team, "team");
    snapshot = (await localSnapshotChain(team))[epoch - 1];
    if (!snapshot) throw new Error(`this machine holds no epoch ${epoch} for the team`);
    const entry = snapshot.history.at(-1);
    keyId = entry.key_id;
    recipient = entry.recipients?.[0];
    identityPath = replacementIdentityPath(team, keyId);
  } else {
    if (!args.identity || !args.snapshot) throw new Error("escrow-epoch-body requires --identity and --snapshot");
  }
  if (!/^[a-z0-9][a-z0-9._-]{0,63}$/u.test(keyId ?? "")) throw new Error("escrow-epoch-body requires a valid --key-id");
  if (!/^age1[0-9a-z]{58}$/u.test(recipient ?? "")) throw new Error("escrow-epoch-body requires a valid --recipient");
  if (args.meta !== undefined) {
    // Only what the server is told in the clear about this epoch (no key
    // material), so a caller can compare it with the server's answer without
    // ever reading the body that holds the private key.
    process.stdout.write(`${canonicalJson({ key_id: keyId, recipient })}\n`);
    return;
  }
  if (args.team !== undefined && args["team-id"] !== undefined) {
    // A team whose account has a key registers with the v2 body (no readable key in it).
    // --probe-v2 1: only say which body this team's account takes, so a rotation can fetch its own
    // bundle before sealing (C6).
    const probing = args["probe-v2"] !== undefined;
    const v2 = await escrowEpochBodyV2(args, requireName(args.team, "team"), epoch, { probe: probing });
    if (probing) { process.stdout.write(`${v2 === null ? "v1" : "v2"}\n`); return; }
    if (v2 !== null) { process.stdout.write(`${v2}\n`); return; }
  }
  // Here a readable-key body is about to be built: the server is asked first, whoever called and whatever came before.
  if (args.team !== undefined) await assertReadableBodyAllowed(requireName(args.team, "team"));
  const identityLines = (await readFile(resolve(identityPath), "utf8")).split("\n")
    .map((line) => line.trim()).filter((line) => AGE_SECRET_KEY_LINE.test(line));
  if (identityLines.length !== 1) throw new Error("the key file does not hold exactly one age identity");
  if (snapshot === undefined) snapshot = parseStrictJson(await readFile(resolve(args.snapshot), "utf8"));
  // The snapshot travels as base64 text of its canonical JSON so "the bytes as
  // sent" is one thing: the device signs team id, epoch, key id and the sha256 of
  // exactly these bytes, and the server hashes the same decoded bytes.
  const snapshotBytes = Buffer.from(canonicalJson(snapshot), "utf8");
  const fields = {
    epoch, key_id: keyId, recipient, identity: identityLines[0], snapshot_b64: snapshotBytes.toString("base64"),
  };
  const teamId = args["team-id"];
  const installDir = process.env.AGMSG_SYNC_CONNECTION_DIR ?? process.env.SKILL_DIR;
  if (teamId !== undefined && installDir) {
    fields.sig = signEpoch(installDir, teamId, epoch, keyId, snapshotBytes);
  }
  process.stdout.write(`${canonicalJson(fields)}\n`);
}

// Opens the answer of GET <address>/v1/keys/bundle with this machine's device
// key and writes the handoff document it holds, ready for `unlock
// --authenticated-bundle-stdin`. The digest the server reported is only
// compared: the one that counts is recomputed here from the snapshot the bundle
// carries. The chain, the identity-to-key links and the rest are checked again
// by verify-age-handoff when the bundle is imported.
export async function escrowOpenBundle(args) {
  if (!args.response || !args.identity || !args.out) {
    throw new Error("escrow-open-bundle requires --response, --identity and --out");
  }
  const answer = parseStrictJson(await readFile(resolve(args.response), "utf8"));
  if (!answer || answer.format !== "agmsg_age_v1_handoff" || typeof answer.bundle !== "string" ||
      !/^[0-9a-f]{64}$/u.test(answer.snapshot_sha256 ?? "") || !Array.isArray(answer.epochs) ||
      answer.epochs.length < 1 || answer.epochs.some((epoch, index) => epoch !== index + 1)) {
    throw new Error("the key bundle the server sent is not in the expected form; nothing was installed");
  }
  let text;
  if (ageMode() === "js") {
    try {
      text = (await jsDecrypt(await readFile(resolve(args.identity), "utf8"), Buffer.from(answer.bundle, "base64"))).toString("utf8");
    } catch {
      throw new Error("could not open the key bundle with this machine's device key; nothing was installed");
    }
  } else {
    const age = process.env.AGMSG_AGE_BIN || "age";
    const opened = spawnSync(age, ["--decrypt", "--identity", resolve(args.identity)], {
      input: Buffer.from(answer.bundle, "base64"), maxBuffer: 8 * 1024 * 1024, windowsHide: true,
    });
    if (opened.error || opened.status !== 0) {
      throw new Error("could not open the key bundle with this machine's device key; nothing was installed");
    }
    text = opened.stdout.toString("utf8");
  }
  let bundle;
  try { bundle = parseStrictJson(text); } catch {
    throw new Error("the key bundle is not valid JSON once opened; nothing was installed");
  }
  if (text.trim() !== canonicalJson(bundle) || !bundle || bundle.type !== "agmsg_age_v1_handoff" ||
      !Array.isArray(bundle.snapshots) || bundle.snapshots.length !== answer.epochs.length) {
    throw new Error("the key bundle does not match what the server described; nothing was installed");
  }
  const digest = ageSnapshotDigest(bundle.snapshots.at(-1));
  if (digest !== answer.snapshot_sha256) {
    throw new Error("the key bundle's snapshot digest differs from the one the server reported; nothing was installed");
  }
  await writeFile(resolve(args.out), `${text.trim()}\n`, { mode: 0o600, flag: "wx" });
}

// Under agmsgd mode agmsgd runs the engine (it sets AGMSG_SYNC_SUPERVISED when it
// does). An engine started any other way (a session start, a user unit, an old script)
// would be a second writer, so it ends here and says who runs sync now.
function refuseWhenAgmsgdRunsSync(team) {
  if (process.env.AGMSG_SYNC_SUPERVISED === "agmsgd") return;
  let mode = "";
  try { mode = readFileSync(join(resolve(dirname(fileURLToPath(import.meta.url)), "..", ".."), "run", "sync-mode"), "utf8").split("\n")[0].trim(); } catch { /* no file: standalone */ }
  if (mode !== "agmsgd") return;
  // Only while agmsgd is really up and serving this team. With agmsgd down or turned off nothing
  // else would sync it, so a user's own unit or cron line runs as it did in 1.9; the lifetime
  // lock below still keeps two engines from writing, and when agmsgd comes back it leaves this
  // engine alone (held_elsewhere) until it ends.
  if (!supervisorServesTeam(resolve(dirname(fileURLToPath(import.meta.url)), "..", ".."), team)) return;
  const lines = [`agmsg: sync for team '${team}' is run by agmsgd (sync mode agmsgd); this engine was started another way and is ending.`,
    `  See: remote.sh sync status ${team}    Run it yourself again: remote.sh sync mode standalone`];
  if (process.env.INVOCATION_ID) lines.push(`  This was started by a systemd unit; stop it respawning: systemctl --user disable --now agmsg-remote-sync-${team}.service`);
  process.stderr.write(`${lines.join("\n")}\n`);
  process.exit(EXIT_SYNC_RUNS_UNDER_AGMSGD);
}

// The engine holds this team's lifetime lock for as long as it runs. An engine that cannot
// take it (another engine for the team is alive) ends here with a stated line instead of
// becoming a second writer. The lock is released on every ordinary exit; after a hard kill
// the next engine finds the record stale and replaces it.
export function takeEngineLifetimeLock(team) {
  const root = process.env.AGMSG_SYNC_CONNECTION_DIR ?? process.env.SKILL_DIR;
  if (!root) throw new Error("sync connection root is unavailable");
  const by = (process.env.AGMSG_SYNC_SUPERVISED_BY ?? "").split(":");
  const supervisor = process.env.AGMSG_SYNC_SUPERVISED === "agmsgd" && /^[0-9]+$/u.test(by[0] ?? "") && /^[0-9]+$/u.test(by[1] ?? "")
    ? { pid: Number(by[0]), started_at: new Date(Number(by[1])).toISOString() } : null;
  const lock = acquireEngineLock({ runDir: join(root, "run"), team, supervisor });
  if (lock.held) {
    process.on("exit", () => lock.release());
    // A stopped engine must release a held team config lock and end its drivers' process groups. The
    // config-lock handler does the first and exits, and the exit event does the second, so that one
    // handler is installed here, before anything can take the lock, instead of a second one that
    // would exit first and skip the release.
    installTeamConfigLockSignalHandlers();
    return;
  }
  const who = lock.holder ? `pid ${lock.holder.pid}${lock.holder.supervisor ? " (started by agmsgd)" : ""}` : "another process";
  process.stderr.write(`agmsg: an engine for team '${team}' is already running (${who}); this one is ending so two engines never write at once.\n  See: remote.sh sync status ${team}\n`);
  process.exit(EXIT_SYNC_HELD);
}

// The whole of `history --before` -- every storage call in it together -- waits at
// most this long for a busy store. A person is at the other end, so this is
// seconds, not the engine's five minutes; the page is written in one
// transaction, so giving up before that write leaves nothing behind.
const HISTORY_DEADLINE_MS = 10000;

// One older page of a remotely synced team, fetched on request ("start from
// now" leaves everything before the start on the server). It reads
// GET /v1/messages like a pull and goes through the same evaluation and the same
// storage apply, with three differences that keep it from disturbing the
// engine: the page lies wholly below what this machine already holds, so the
// transport cursor is handed back unchanged (the storage driver never lowers
// it); roster and key events are left out, because applying an old one after a
// newer one could undo it; and the lowest sequence reached rides in the same
// apply transaction, so the next call walks back instead of asking for the same
// page, and a page and its marker are written together or not at all.
export async function historyPage(config, { pageLimit, deadlineAt = Date.now() + HISTORY_DEADLINE_MS }, dependencies = {}) {
  const healthCall = dependencies.healthCall ?? health;
  const requestCall = dependencies.requestCall ?? request;
  const driverCall = dependencies.driverCall ??
    ((operation, cfg, input, extra) => driver(operation, cfg, input, extra, {
      eventCall: dependencies.eventCall, deadlineAt }));
  const eventCall = dependencies.eventCall ?? event;
  const evaluateCall = dependencies.evaluateCall ?? evaluatePull;
  const logApplyCall = dependencies.logApplyCall ?? logApplyOutcomes;

  const ready = await healthCall(config.server_url, config.remote_team_id);
  if (ready.server_instance_id !== config.server_instance_id) throw new Error("health server instance changed");
  if (ready.team_id !== config.remote_team_id) throw new Error("health team changed");
  const capabilities = await requestCall(config, "/v1/capabilities");
  validateCapabilities(config, capabilities);
  await eventCall("history.step", { step: "server-read" });

  const [bound] = await driverCall("history-bound", config, [], []);
  if (bound?.type !== "sync_history_bound") throw new Error("history bound is invalid");
  sequence(bound.transport_cursor, "transport cursor");
  // The lowest sequence whose predecessors this machine does not hold yet.
  let top = BigInt(bound.transport_cursor) + 1n;
  for (const held of [bound.held_low, bound.marker]) {
    if (held === null || held === undefined) continue;
    if (typeof held !== "string") throw new Error("history bound is invalid");
    const value = BigInt(sequence(held, "held history sequence"));
    if (value < top) top = value;
  }
  await eventCall("history.step", { step: "bound" });
  const floor = BigInt(capabilities.min_available_seq);
  if (top - 1n <= floor) {
    return floor === 0n ?
      { outcome: "complete" } :
      { outcome: "floor", floor: floor.toString(), since: bound.held_low_at ?? null };
  }
  const after = top - 1n - BigInt(pageLimit) > floor ? top - 1n - BigInt(pageLimit) : floor;
  const count = Number(top - 1n - after);
  const page = await requestCall(config, `/v1/messages?after=${after}&limit=${count}`);
  sequence(page.next_after, "next_after");
  // Exactly the gap, and nothing else. Everything above `after` up to the
  // sequence already held exists on the server, so a shorter page is a server
  // that did not answer the question; the marker below would otherwise move past
  // rows this call never got.
  if (!Array.isArray(page.messages) || page.messages.length !== count || typeof page.has_more !== "boolean") {
    throw new Error("history page is invalid");
  }
  let expected = after + 1n;
  for (const message of page.messages) {
    sequence(message.server_seq, "message server_seq");
    if (BigInt(message.server_seq) !== expected) throw new Error("history page sequence is not contiguous");
    expected += 1n;
  }
  if (page.next_after !== (top - 1n).toString()) throw new Error("history page cursor is inconsistent");

  await eventCall("history.step", { step: "page" });
  const records = [];
  let left = 0;
  for (const message of page.messages) {
    const record = { type: "sync_pull_message", ...message, ...(await evaluateCall(config, capabilities, message)) };
    if (record.projection?.kind) { left += 1; continue; }
    records.push(record);
  }
  await eventCall("history.step", { step: "evaluated" });
  // The cursor record is required by the apply and is the cursor already held,
  // so the apply leaves the transport cursor where it is.
  const applied = await driverCall("apply", config,
    [...records, { type: "sync_pull_cursor", next_after: bound.transport_cursor, history_low: (after + 1n).toString() }], []);
  await logApplyCall(config, records, applied);
  await eventCall("history.fetched", { after: after.toString(), through: (top - 1n).toString(),
    messages: page.messages.length, left_out: left });
  return { outcome: "fetched", fetched: records.filter((r) => r.status === "importable").length,
    from: (after + 1n).toString(), through: (top - 1n).toString(), more: after > floor };
}

// `history --team NAME`: stdout carries `fetched=N` (N messages added) and, when a
// page was fetched, `range=FROM:THROUGH` (the server sequences it covers);
// everything a person should read goes to stderr. A team with no server binding
// is a stated no-op, not a failure.
async function historyCommand(team, args) {
  const pageLimit = Number(args.limit ?? 100);
  if (!Number.isInteger(pageLimit) || pageLimit < 1 || pageLimit > 1000) throw new Error("limit must be 1..1000");
  const say = (text) => process.stderr.write(`agmsg: history --before: ${text}\n`);
  const quiet = async (name, fields = {}) => {
    if (!process.env.AGMSG_SYNC_LOG_FILE) return;
    await appendFile(process.env.AGMSG_SYNC_LOG_FILE,
      `${JSON.stringify({ at: new Date().toISOString(), event: name, ...fields })}\n`, { encoding: "utf8", mode: 0o600 });
  };
  let stored;
  try {
    stored = parseStrictJson(new TextDecoder("utf-8", { fatal: true }).decode(
      await readBoundedAuthorityFile(teamConfigPath(team), MAX_CONNECTION_CONFIG_BYTES, false)));
  } catch (error) {
    if (error?.code !== "ENOENT") throw error;
    stored = null;
  }
  if (!stored?.remote_binding) {
    say("this team is not synced with a server, so there is no older history to fetch");
    process.stdout.write("fetched=0\n");
    return;
  }
  if (stored.remote_binding.disconnected_at) {
    say("this team is disconnected from its server, so there is no older history to fetch");
    process.stdout.write("fetched=0\n");
    return;
  }
  const config = await loadConfig(team);
  let result;
  try {
    result = await historyPage(config, { pageLimit }, { eventCall: quiet });
  } catch (error) {
    if (error?.code === "storage-busy") {
      // Every storage call before the page is written only reads, and the write is
      // one transaction that a busy store refuses whole: nothing was written.
      say("another process holds this team's store right now; nothing was fetched or written, try again shortly");
      process.stdout.write("fetched=0\n");
      return;
    }
    // Exit 14 is "the loaded storage driver has no such operation".
    if (error?.driverExitCode === 14) {
      throw new Error("this team's storage driver cannot fetch older history yet (only the sqlite driver can)");
    }
    throw error;
  }
  if (result.outcome === "complete") {
    say("nothing older: this machine holds the team's history from its first message");
  } else if (result.outcome === "floor") {
    const since = result.since ? ` ${String(result.since).slice(0, 10)}` : "";
    say(`history before${since || " the oldest message held here"} is no longer on the server (retention floor ${result.floor})`);
  } else {
    say(`fetched ${result.fetched} older message(s), server sequence ${result.from}..${result.through}` +
      (result.more ? "; run it again for the page before" : "; that is as far back as the server keeps"));
  }
  process.stdout.write(`fetched=${result.fetched ?? 0}\n`);
  if (result.outcome === "fetched") process.stdout.write(`range=${result.from}:${result.through}\n`);
}

// Which epochs of this team's key history have no private key on this computer, read in this one process
// for every epoch (a connect that moves a team's key history checks it before anything is sent).
// Prints {"epochs": N, "missing": [epoch, ...]} (the epoch is the 1-based position in the chain).
export async function checkEpochKeys(args) {
  const team = requireName(args.team, "team");
  // The stored chain when this team was connected before; otherwise the epochs its own config lists.
  let chain;
  try {
    chain = await localSnapshotChain(team);
  } catch (error) {
    const bytes = await readBoundedAuthorityFile(teamConfigPath(team), MAX_CONNECTION_CONFIG_BYTES, false);
    const epochs = parseStrictJson(new TextDecoder("utf-8", { fatal: true }).decode(bytes))?.remote_key?.epochs;
    if (!Array.isArray(epochs) || epochs.length < 1) throw error;
    chain = epochs.map((epoch) => ({ history: [epoch] }));
  }
  const missing = [];
  for (let index = 0; index < chain.length; index += 1) {
    const entry = chain[index]?.history?.at(-1);
    let held = false;
    if (entry && typeof entry.key_id === "string") {
      const text = await readFile(replacementIdentityPath(team, entry.key_id), "utf8").catch(() => "");
      held = text.split("\n").map((line) => line.trim()).filter((line) => AGE_SECRET_KEY_LINE.test(line)).length === 1;
    }
    if (!held) missing.push(index + 1);
  }
  process.stdout.write(`${canonicalJson({ epochs: chain.length, missing })}\n`);
}

async function main() {
  const [command, ...rest] = process.argv.slice(2);
  const args = options(rest);
  if (!["configure", "held-age-state", "export-age-snapshot", "verify-age-snapshot", "export-age-handoff",
        "verify-age-handoff", "install-age-handoff-identities", "once", "read-flush", "history", "run", "reprocess", "resync",
        "unblock-read", "pull-bootstrap", "resolve-team", "set-endpoint", "unlock-catch-up",
        "write-roster-snapshot", "escrow-epoch-body", "escrow-open-bundle", "escrow-publish-check", "check-epoch-keys", "export-age-chain",
        "sanitize-message"].includes(command)) {
    throw new Error(usage());
  }
  if (command === "sanitize-message") {
    // The same rule connect's shell-side display of a server's error.message
    // uses for over_capacity/over_teams_cap, through the one function that
    // defines it -- refusalDetail -- rather than a second, looser copy in
    // bash (tr stripping only C0/DEL, missing C1/U+2028/U+2029/ANSI escapes,
    // then a byte-wise cut that can split a multi-byte character). stdin is
    // the raw message text itself, never JSON -- a caller passing arbitrary
    // server text has no safe way to JSON-encode it in bash, and refusalDetail
    // only ever reads the one string field anyway. One process on this one
    // display path, same as the engine itself pays to write the record this
    // reads the same rule from.
    let message = "";
    for await (const chunk of process.stdin) message += chunk;
    const max = Number(args.max ?? 500);
    process.stdout.write(truncateAtWord(refusalDetail({ error: { message } }), Number.isInteger(max) && max > 0 ? max : 500));
    return;
  }
  if (command === "configure") { await configure(args); return; }
  if (command === "held-age-state") {
    const state = args["for-key-wait"] === undefined ? await heldAgeState(args.team)
      : { epoch: await heldKeyEpochForNotice(requireName(args.team, "team"), true) };
    process.stdout.write(`${canonicalJson(state)}\n`); return;
  }
  if (command === "export-age-snapshot") { await exportAgeSnapshot(args); return; }
  if (command === "export-age-chain") { await exportAgeChain(args); return; }
  if (command === "verify-age-snapshot") { await verifyAgeSnapshot(args); return; }
  if (command === "escrow-epoch-body") { await escrowEpochBody(args); return; }
  if (command === "check-epoch-keys") { await checkEpochKeys(args); return; }
  if (command === "escrow-publish-check") { await assertEscrowPublishAllowed(requireName(args.team, "team"), { ownOnly: args["own-only"] !== undefined }); return; }
  if (command === "escrow-open-bundle") { await escrowOpenBundle(args); return; }
  if (command === "export-age-handoff") { await exportAgeHandoff(args); return; }
  if (command === "write-roster-snapshot") {
    let written;
    try {
      written = await writeRosterSnapshot(args);
    } catch (error) {
      if (error?.code !== "e2ee_required") throw error;
      process.stdout.write(`${JSON.stringify({ type: "roster_snapshot_refused", reason: "e2ee_required" })}\n`);
      process.exitCode = EXIT_SNAPSHOT_E2EE_REQUIRED;
      return;
    }
    process.stdout.write(`${JSON.stringify(written)}\n`);
    return;
  }
  if (command === "verify-age-handoff") { await verifyAgeHandoff(args); return; }
  if (command === "install-age-handoff-identities") { await installAgeHandoffIdentities(args); return; }
  // Before any local team exists, so neither can go through loadConfig.
  if (command === "resolve-team") { await resolveTeam(args); return; }
  if (command === "pull-bootstrap") { await pullBootstrap(args); return; }
  // Before loadConfig: mid-change, the stored config's server_url still names
  // the old address, and loadConfig refuses exactly that mismatch.
  if (command === "set-endpoint") { await setEndpoint(args); return; }
  const team = requireName(args.team, "team");
  if (command === "history") { await historyCommand(team, args); return; }
  if (command === "run") { refuseWhenAgmsgdRunsSync(team); takeEngineLifetimeLock(team); }
  const limit = Number(args.limit ?? 100);
  if (!Number.isInteger(limit) || limit < 1 || limit > 1000) throw new Error("limit must be 1..1000");
  // The long-running engine (every command but the one-off ones below) may start
  // on a team another machine has since rotated: it fetches the newer key from the
  // server's escrow and tries again, a bounded number of times, instead of ending.
  const scriptsRootForStart = resolve(dirname(fileURLToPath(import.meta.url)), "..");
  let config;
  if (command === "once") {
    // Said by `once` alone (the one-shot round trip), at load time as well as in the round trip itself: a host
    // whose journal already names an epoch it does not hold fails here on its next send or inbox.
    try { config = await loadConfig(team); } catch (error) {
      if (error?.code === KEY_IMPORT_REQUIRED) error.exitStatus = EXIT_KEY_IMPORT_REQUIRED;
      throw error;
    }
  } else {
    config = ["read-flush", "unblock-read", "resync", "reprocess", "unlock-catch-up"].includes(command)
      ? await loadConfig(team)
      : await loadConfigFetchingNewerKey(team, scriptsRootForStart);
  }
  if (command === "unblock-read") {
    if (!UUID_V7.test(args["member-id"] ?? "")) throw new Error("member-id must be a canonical UUIDv7");
    const result = await driver("read-unblock", config, [{
      type: "sync_read_unblock", member_id: args["member-id"],
    }]);
    await event("read-state.unblocked", { member_id: args["member-id"], result: result[0] ?? null });
    return;
  }
  if (command === "resync") {
    await resyncCycle(config, args["accept-floor"] ?? "");
    return;
  }
  if (command === "reprocess") {
    if (args.scope !== undefined && args.scope !== "malformed") {
      throw new Error("scope must be 'malformed' when given");
    }
    const result = await reprocessCycle(config, limit, {}, args.scope ?? "");
    if (!args.scope && result.blocking_remaining === false) await clearKeyWait(team);
    return;
  }
  if (command === "unlock-catch-up") {
    await unlockCatchUp(config);
    return;
  }
  if (command === "read-flush") {
    // Only this machine's read marks go to the server: the read-state step of a round
    // trip and nothing else (no push, no pull, no roster). Bounded like `once`; past
    // the bound it ends with EXIT_ONCE_TIMEOUT. A mark the server did not take stays
    // here and goes out with the next round trip.
    let seconds = null;
    if (args["max-seconds"] !== undefined) {
      seconds = Number(args["max-seconds"]);
      if (!Number.isInteger(seconds) || seconds < 1 || seconds > 3600) throw new Error("max-seconds must be 1..3600");
    }
    startRoundTripDeadline(seconds);
    for (const signal of ["SIGTERM", "SIGINT"]) process.once(signal, () => expireRoundTrip(`the round trip was asked to stop (${signal})`));
    try {
      await readStateCycle(config, 1000);
    } catch (error) {
      if (roundTripExpired()) {
        process.stderr.write(`${roundTrip.reason}\n`);
        process.exitCode = EXIT_ONCE_TIMEOUT;
        return;
      }
      throw error;
    } finally {
      stopRoundTripDeadline();
    }
    return;
  }
  // An explicit --limit caps both push and pull; the default lets pull go large.
  const explicitCeiling = args.limit !== undefined ? Math.min(1000, limit) : null;
  if (command === "once") {
    // `--max-seconds N` bounds one round trip (see startRoundTripDeadline): past it
    // the round trip ends at its next network call, with EXIT_ONCE_TIMEOUT. What the
    // server acknowledged before then is already recorded, so a later round resends
    // nothing. SIGTERM and SIGINT ask the same thing: stop at the next safe point.
    let seconds = null;
    if (args["max-seconds"] !== undefined) {
      seconds = Number(args["max-seconds"]);
      if (!Number.isInteger(seconds) || seconds < 1 || seconds > 3600) throw new Error("max-seconds must be 1..3600");
    }
    startRoundTripDeadline(seconds);
    for (const signal of ["SIGTERM", "SIGINT"]) process.once(signal, () => expireRoundTrip(`the round trip was asked to stop (${signal})`));
    // What this round trip did, said once at the end (`fetch.summary`), for the
    // caller that has to tell "on the server" from "queued": the count the
    // server acknowledged, how many were still unsent afterwards (asked of the
    // store itself, not inferred), why a push was blocked, and how many
    // messages came back.
    const tally = { sent: 0, pulled: 0, blocked: null };
    const roundTripStartedAt = Date.now();
    const tallyEvent = async (name, fields = {}) => {
      if (name === "push.ack" && Array.isArray(fields.acks)) tally.sent += fields.acks.length;
      if (name === "push.blocked") tally.blocked = String(fields.reason ?? "blocked").replace(/[^ -~]/gu, "").slice(0, 120);
      if (name === "pull.received" && Array.isArray(fields.messages)) tally.pulled += fields.messages.length;
      return event(name, fields);
    };
    try {
      const roundCapabilities = { value: null };
      // A bounded round trip reads in pages of 100 (a page of 1000 may not finish inside the bound, and
      // every call would then begin it again); an unbounded one, and the engine, keep 1000. Between pages it
      // stops cleanly when the next page would not fit in what is left of the bound.
      // The read-state round keeps its own page size (1000, as before): a bound that lowers the message
      // pages to 100 must not also split the read-state answer into more requests.
      const result = await cycle(config, { pushLimit: explicitCeiling ?? 100,
        pullLimit: explicitCeiling ?? (seconds === null ? 1000 : 100), readStateLimit: explicitCeiling ?? 1000 },
      { eventCall: tallyEvent, roundCapabilities,
        pageGateCall: seconds === null ? undefined : (lastPageMs) => {
          const left = roundTripMsLeft();
          return left !== null && left < lastPageMs * 2 + 300;
        } });
      const unsent = await unsentCount(config.local_team);
      // `more_waiting`: the push filled its batch, so messages beyond it were not
      // part of this round trip.
      await event("fetch.summary", { sent: tally.sent, queued: unsent.queued, pulled: tally.pulled,
        blocked: tally.blocked, more_waiting: result?.pushSaturated === true,
        ...(result?.catchingUp !== undefined ? { catching_up: result.catchingUp } : {}),
        ...(result?.readStateOwed === true ? { read_state_owed: true } : {}) });
      // The same bookkeeping the engine keeps (finishRound, shared with
      // runLoop above), so `status`, send and inbox can say when the last
      // round trip succeeded and what a server refused -- a fetch host has
      // no continuous engine, so THIS round trip is the only thing that will
      // ever write or clear that record for it.
      await finishRound(config.local_team, config, result,
        { at: new Date().toISOString(), durationMs: Date.now() - roundTripStartedAt });
      // A member's round trip also mends a roster snapshot that has fallen behind. A round that stopped
      // between pages has spent the bound on purpose: the repair (a request of its own) waits for the
      // next round, so the stop ends with its own status and not with the timeout.
      if (result?.catchingUp === undefined) try {
        const repair = await repairRosterSnapshot(config, { capabilities: roundCapabilities.value ?? undefined });
        if (repair.repaired) await event("roster-snapshot.repaired", repair);
      } catch (repairError) {
        if (!roundTripExpired()) process.stderr.write(`${rosterRepairFailureLine(config.local_team, repairError)}\n`);
      }
    } catch (error) {
      if (roundTripExpired()) {
        process.stderr.write(`${roundTrip.reason}\n`);
        process.exitCode = EXIT_ONCE_TIMEOUT;
        return;
      }
      if (isRefusal(error)) {
        await recordRefusal(config.local_team, {
          status: error?.status ?? null, code: error?.code ?? null,
          at: new Date().toISOString(), endpoint_host: hostOf(config.server_url),
        });
      }
      // Said only by `once` (the one-shot round trip), so the status reaches its caller and nothing else changes.
      if (error?.code === KEY_IMPORT_REQUIRED) error.exitStatus = EXIT_KEY_IMPORT_REQUIRED;
      throw error;
    } finally {
      stopRoundTripDeadline();
    }
    return;
  }
  const interval = Number(args.interval ?? 5);
  if (!Number.isFinite(interval) || interval < 0.2) throw new Error("interval must be at least 0.2 seconds");
  await runLoop(config, {
    limit: args.limit !== undefined ? limit : undefined,
    interval: args.interval !== undefined ? interval : undefined,
  });
}

// realpath on both sides: on macOS a temp dir is /var/... symlinked to
// /private/var/..., and import.meta.url resolves the link while argv[1] does
// not. Compared as strings the guard silently fails to match, so the process
// runs main() never, exits 0, and prints nothing -- a no-op that looks like a
// success. Anything invoked through a symlinked path hits this.
if (process.argv[1] &&
    realpathSync(fileURLToPath(import.meta.url)) === realpathSync(process.argv[1])) {
  main().catch(async (error) => {
    await event("fatal", { message: failureText(error), code: error.code ?? null });
    process.stderr.write(`${failureText(error)}\n`);
    // A caller that has to tell "the server no longer accepts this address"
    // (401, 410) or "does not know this team for this device" (404) from a failure that may pass names a file here, and gets the
    // status code and nothing else: no URL, no message text.
    const failureFile = process.env.AGMSG_REMOTE_FAILURE_FILE;
    const refused = error.httpStatus ?? error.status;
    if (failureFile && [401, 404, 410].includes(refused)) {
      try { writeFileSync(failureFile, `${refused}\n`); } catch { /* best effort */ }
    }
    process.exitCode = error.code === SYNC_CONFIG_MISSING ? EXIT_SYNC_CONFIG_MISSING : (error.exitStatus ?? 1);
  });
}
