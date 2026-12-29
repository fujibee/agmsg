// agmsgd's `deliver` request (agent role): one stored message is brought to the server now,
// and the answer says what the server acknowledged for THAT id.
//
//   -> {"type":"deliver","team":"t","member":"m","id":"<message id>","timeout_ms":10000}
//   <- {"type":"delivered","id":"..","server_seq":412}
//   <- {"type":"queued","id":"..","reason":".."}
//   <- {"type":"unknown","id":"..","reason":".."}
//
// The work is scripts/internal/deliver-one.sh: it looks up the id's own sync row first (a
// retry after a lost answer finds what the server already took), runs the team's bounded round
// trip when it has none, and looks again. "delivered" exists only when that row carries the
// server's sequence number. This module only validates the request, runs that script once, and
// keeps a second request for the same id from starting a second run.
//
// Process starts: one `bash deliver-one.sh` per request (plus, inside it, the one sqlite3 per
// lookup and the same `remote.sh fetch` round trip `send` runs itself today). Nothing at idle.

import { resolveBash } from "../internal/git-bash.mjs";
import { spawn as nodeSpawn } from "node:child_process";
import { join } from "node:path";

export const DELIVER_DEFAULT_MS = 10_000;
export const DELIVER_MAX_MS = 120_000;
const ID_RE = /^[0-9A-Fa-f-]{1,64}$/;
const TEAM_RE = /^[A-Za-z0-9._-]{1,128}$/;
const TYPES = new Set(["delivered", "queued", "unknown"]);
const KILL_GRACE_MS = 5_000;

export function createDeliverHandler({ installRoot, spawnProcess = nodeSpawn, env = process.env } = {}) {
  const running = new Map();   // "team/id" -> Promise of the response

  function unknown(id, reason) { return { type: "unknown", id, reason }; }

  function run(team, id, ms) {
    return new Promise(resolve => {
      const seconds = Math.max(1, Math.ceil(ms / 1000));
      let out = "";
      let settled = false;
      let child;
      const finish = response => { if (!settled) { settled = true; clearTimeout(timer); resolve(response); } };
      const timer = setTimeout(() => {
        try { child?.kill("SIGTERM"); } catch { /* already gone */ }
        finish(unknown(id, "the round trip did not answer in time"));
      }, ms + KILL_GRACE_MS);
      try {
        child = spawnProcess(resolveBash(), [join(installRoot, "scripts", "internal", "deliver-one.sh"), team, id, String(seconds)], {
          env, stdio: ["ignore", "pipe", "ignore"],
        });
      } catch (error) {
        finish(unknown(id, `the delivery step could not start (${error.code ?? "spawn"})`));
        return;
      }
      child.stdout?.on("data", chunk => { if (out.length < 8192) out += chunk.toString("utf8"); });
      child.on?.("error", error => finish(unknown(id, `the delivery step could not start (${error.code ?? "spawn"})`)));
      child.on?.("close", () => {
        const lines = out.split("\n").filter(Boolean);
        let parsed = null;
        try { parsed = JSON.parse(lines[lines.length - 1] ?? ""); } catch { /* handled below */ }
        if (!parsed || !TYPES.has(parsed.type) || parsed.id !== id) { finish(unknown(id, "the delivery step gave no answer")); return; }
        if (parsed.type === "delivered") {
          if (!Number.isSafeInteger(parsed.server_seq) || parsed.server_seq < 0) { finish(unknown(id, "the delivery step gave no sequence number")); return; }
          finish({ type: "delivered", id, server_seq: parsed.server_seq });
          return;
        }
        finish({ type: parsed.type, id, reason: typeof parsed.reason === "string" ? parsed.reason.replace(/["\\\u0000-\u001f]/g, " ").slice(0, 300) : "" });
      });
    });
  }

  return async function deliver(msg) {
    const id = typeof msg?.id === "string" ? msg.id : "";
    if (!ID_RE.test(id)) return { type: "error", reason: "invalid id" };
    if (typeof msg.team !== "string" || !TEAM_RE.test(msg.team) || msg.team.startsWith(".")) return { type: "error", reason: "invalid team" };
    if (typeof msg.member !== "string" || msg.member === "") return { type: "error", reason: "invalid member" };
    let ms = msg.timeout_ms === undefined ? DELIVER_DEFAULT_MS : msg.timeout_ms;
    if (!Number.isInteger(ms) || ms < 1) return { type: "error", reason: "invalid timeout_ms" };
    ms = Math.min(ms, DELIVER_MAX_MS);
    const key = `${msg.team}/${id}`;
    let pending = running.get(key);
    if (!pending) {
      pending = run(msg.team, id, ms).finally(() => running.delete(key));
      running.set(key, pending);
    }
    return pending;
  };
}
