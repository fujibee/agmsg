#!/usr/bin/env node
// One `wait` request to a running agmsgd, for `inbox.sh --wait N`.
//
//   node agent-wait-client.mjs <installRoot> <team> <member> <seconds> [session]
//   node agent-wait-client.mjs --check <installRoot> <team> <member> [session]
//
// Prints ONE line of JSON on stdout and exits 0:
//   {"type":"messages",...} | {"type":"nothing",...} | {"type":"could_not_check",...}
//   | {"type":"busy"} | {"type":"ended"}
//   | {"type":"unavailable","reason":...}   BEFORE the wait was sent: agmsgd is not running, is
//                                            too old to know the agent role, or the socket
//                                            could not be used.
//   | {"type":"server_synced"}              the team has a live server binding: no wait yet (stage gate).
//   | {"type":"failed","reason":...}        AFTER the wait was sent: an error answer, a socket
//                                            error, or no answer in time.
// "unavailable" is the caller's cue to fall back to today's plain check; "failed" is a wait that
// started and did not finish, which must be said, never read as "nothing new". Neither is an
// answer about messages. "ended" is a connection that closed with no answer (the wait was
// replaced, or agmsgd went away).

import { createConnection } from "node:net";
import { pathToFileURL } from "node:url";
import { PROTOCOL_VERSION } from "./control.mjs";
import { readFileSync } from "node:fs";
import { join } from "node:path";
import { readLivenessRecord } from "./heartbeat.mjs";

export function waitViaDaemon({ socketPath, team, member, seconds, session, check = false, serverBound = false, connectMs = 3000, extraMs = 10000 }) {
  return new Promise((resolve) => {
    let finished = false;
    let helloDone = false;
    let buffer = "";
    const socket = createConnection(socketPath);
    const done = (result) => {
      if (finished) return;
      finished = true;
      clearTimeout(timer);
      socket.destroy();
      resolve(result);
    };
    // Before the daemon answers hello it should be quick; after the wait request the
    // answer may take the whole wait, plus a little slack for the last poll round.
    const fail = (reason) => done(helloDone ? { type: "failed", reason } : { type: "unavailable", reason });
    let timer = setTimeout(() => fail("agmsgd did not answer"), connectMs);
    socket.on("connect", () => {
      socket.write(JSON.stringify({ type: "hello", protocol: PROTOCOL_VERSION, role: "agent" }) + "\n");
    });
    socket.on("data", (chunk) => {
      buffer += chunk.toString("utf8");
      let nl;
      while ((nl = buffer.indexOf("\n")) >= 0) {
        const line = buffer.slice(0, nl);
        buffer = buffer.slice(nl + 1);
        let msg;
        try { msg = JSON.parse(line); } catch { return fail("agmsgd sent something that is not JSON"); }
        if (!helloDone) {
          if (msg?.type !== "hello_ok") return done({ type: "unavailable", reason: msg?.reason ?? "agmsgd refused the agent role" });
          helloDone = true;
          // A team with a server binding waits only on an agmsgd that answers it from sync rounds
          // (hello_ok.wait_server). An older agmsgd reads only the local store, and its "nothing"
          // would not be true for such a team: the ordinary check is used instead.
          if (serverBound && !check && msg.wait_server !== true) return done({ type: "server_synced" });
          clearTimeout(timer);
          timer = setTimeout(() => fail("agmsgd did not answer the wait"), seconds * 1000 + extraMs);
          // check: one plain `check` instead of a wait. Used by a plain inbox on an always-on
          // host, only to learn "busy" (a wait is open for this member) or to end an older wait
          // when it carries a session; its answer's messages are not used, the ordinary read shows them.
          const request = check ? { type: "check", team, member } : { type: "wait", team, member, timeout_ms: seconds * 1000 };
          if (session) request.session = session;
          socket.write(JSON.stringify(request) + "\n");
          continue;
        }
        if (msg?.type === "error") return fail(msg.reason ?? "agmsgd refused the wait");
        // Only the answers a wait or a check can give pass through; anything else is a wait or
        // check that did not finish, never an answer about messages.
        if (!["messages", "nothing", "could_not_check", "busy", "ended"].includes(msg?.type)) return fail(`agmsgd sent an answer this client does not know (${String(msg?.type).slice(0, 40)})`);
        // "ended" is only ever the end of a wait; a check cannot be ended.
        if (check && msg.type === "ended") return fail("agmsgd answered the check with ended");
        return done(msg);
      }
    });
    socket.on("error", (error) => fail(error.code ?? error.message));
    socket.on("end", () => done(helloDone ? (check ? { type: "failed", reason: "agmsgd closed the connection without answering the check" } : { type: "ended" }) : { type: "unavailable", reason: "agmsgd closed the connection" }));
    socket.on("close", () => done(helloDone ? (check ? { type: "failed", reason: "agmsgd closed the connection without answering the check" } : { type: "ended" }) : { type: "unavailable", reason: "agmsgd closed the connection" }));
  });
}

// Stage gate: agmsgd's wait reads only this machine's store, so a team with a live server binding
// (fetch mode OR engine mode, whatever the engine is doing right now) must not wait yet. The same
// facts listConnectedTeams uses: an endpoint, no disconnect, a connect time. The endpoint is never
// returned or printed.
export function hasServerBinding(installRoot, team, env = process.env) {
  try {
    const root = env.AGMSG_SYNC_CONNECTION_DIR || installRoot;
    const binding = JSON.parse(readFileSync(join(root, "teams", team, "config.json"), "utf8"))?.remote_binding;
    return Boolean(binding && typeof binding.endpoint === "string" && binding.endpoint.length > 0 &&
      binding.disconnected_at === null && typeof binding.connected_at === "string");
  } catch (error) {
    // No config at all is a team with no binding. A config that exists and cannot be read or parsed
    // is not known to be local-only, so it stays on the ordinary check.
    return error?.code === "ENOENT" ? false : true;
  }
}

export function ownerSocket(installRoot) {
  try {
    const { owner } = readLivenessRecord(installRoot);
    return owner?.state === "ready" && owner.socket ? owner.socket : null;
  } catch {
    return null;
  }
}

if (process.argv[1] && import.meta.url === pathToFileURL(process.argv[1]).href) {
  const args = process.argv.slice(2);
  const check = args[0] === "--check";
  if (check) args.shift();
  const [installRoot, team, member, secondsText, session] = check ? [args[0], args[1], args[2], "1", args[3]] : args;
  const seconds = Number(secondsText);
  let result;
  if (!installRoot || !team || !member || !Number.isInteger(seconds) || seconds <= 0 || seconds > 3600) {
    result = { type: "unavailable", reason: "usage: agent-wait-client.mjs <installRoot> <team> <member> <seconds 1..3600> [session]" };
  } else {
    const socketPath = ownerSocket(installRoot);
    result = socketPath
      ? await waitViaDaemon({ socketPath, team, member, seconds, session, check, serverBound: hasServerBinding(installRoot, team) })
      : { type: "unavailable", reason: "agmsgd is not running" };
  }
  process.stdout.write(JSON.stringify(result) + "\n");
}
