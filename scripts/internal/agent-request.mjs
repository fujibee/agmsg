// One agent-role request to the running agmsgd, for commands on an always-on host.
//   node agent-request.mjs <install root> <timeout ms> '<request json>'
// Prints agmsgd's single answer line on stdout. Exit codes:
//   0   answered (stdout is the answer)
//   10  this agmsgd does not take the request: an older one answers an error at hello for the
//       agent role, or answers an error to the request itself. The caller falls back.
//   11  no agmsgd to talk to (not ready, no socket, refused) or no answer within the time.
//       The caller looks the same id up in the store before it says anything, then falls back.
// One connection, one process, nothing left running.

import { createConnection } from "node:net";
import { realpathSync } from "node:fs";
import { fileURLToPath } from "node:url";
import { readLivenessRecord } from "../daemon/heartbeat.mjs";

const PROTOCOL_VERSION = 1;

export function requestAgent(socketPath, request, timeoutMs) {
  return new Promise(resolve => {
    const socket = createConnection(socketPath);
    let buffer = "", stage = "hello", done = false;
    const finish = (code, line = "") => {
      if (done) return;
      done = true;
      clearTimeout(timer);
      socket.destroy();
      resolve({ code, line });
    };
    const timer = setTimeout(() => finish(11), timeoutMs);
    socket.on("connect", () => {
      socket.write(`${JSON.stringify({ type: "hello", protocol: PROTOCOL_VERSION, role: "agent" })}\n`);
    });
    socket.on("data", chunk => {
      buffer += chunk.toString("utf8");
      let at;
      while ((at = buffer.indexOf("\n")) >= 0) {
        const line = buffer.slice(0, at);
        buffer = buffer.slice(at + 1);
        let msg;
        try { msg = JSON.parse(line); } catch { finish(10); return; }
        if (stage === "hello") {
          if (msg?.type !== "hello_ok") { finish(10); return; }
          stage = "request";
          socket.write(`${JSON.stringify(request)}\n`);
        } else {
          if (msg?.type === "error") { finish(10); return; }
          finish(0, line);
          return;
        }
      }
    });
    socket.on("error", () => finish(11));
    socket.on("end", () => finish(11));
  });
}

async function main() {
  const [root, timeout, requestJson] = process.argv.slice(2);
  const timeoutMs = Number(timeout);
  let request;
  try { request = JSON.parse(requestJson); } catch { process.exit(11); }
  if (!root || !Number.isFinite(timeoutMs) || timeoutMs < 1) process.exit(11);
  let socketPath = null;
  try {
    const { owner } = readLivenessRecord(root);
    if (owner?.state === "ready" && owner.socket) socketPath = owner.socket;
  } catch { /* no record: nothing to talk to */ }
  if (!socketPath) process.exit(11);
  const { code, line } = await requestAgent(socketPath, request, timeoutMs);
  if (code === 0) process.stdout.write(`${line}\n`);
  process.exit(code);
}

if (process.argv[1] && fileURLToPath(import.meta.url) === realpathSync(process.argv[1])) await main();
