// A read the peer cuts before its answer (ECONNRESET, as when a server task is replaced during a
// deploy) is sent once more; a second cut, a write, and an HTTP answer are not retried.
import { isolateTerminalEnv } from "./fixture-env.mjs";
isolateTerminalEnv();

import assert from "node:assert/strict";
import http from "node:http";
import test from "node:test";
import { request, setResetRetryWaitForTest } from "../scripts/internal/remote-sync.mjs";

delete process.env.AGMSG_SYNC_CONNECTION_DIR;
delete process.env.SKILL_DIR;
setResetRetryWaitForTest(10);

// cut: how many of the first requests are reset without an answer.
async function withServer(cut, run, status = 200) {
  let seen = 0;
  const server = http.createServer((req, res) => {
    req.resume();
    req.on("end", () => {
      seen += 1;
      if (seen <= cut) { req.socket.destroy(); return; }
      res.writeHead(status, { "content-type": "application/json", "agmsg-protocol-version": "1" });
      res.end(JSON.stringify(status === 200 ? { protocol_version: 1, server_instance_id: "srv-1", team_id: "team-1" } : { error: { code: "x", message: "no" } }));
    });
  });
  await new Promise((r) => server.listen(0, "127.0.0.1", r));
  const origin = `http://127.0.0.1:${server.address().port}`;
  try { await run({ server_url: origin, remote_team_id: "team-1", server_instance_id: "srv-1" }, () => seen); } finally { server.close(); }
}

test("a read cut once before its answer is sent again and succeeds", async () => {
  await withServer(1, async (config, seen) => {
    await request(config, "/v1/messages");
    assert.equal(seen(), 2);
  });
});

test("a read cut twice fails after one retry, never a loop", async () => {
  await withServer(5, async (config, seen) => {
    await assert.rejects(request(config, "/v1/messages"));
    assert.equal(seen(), 2);
  });
});

test("a write cut before its answer is not sent again", async () => {
  await withServer(1, async (config, seen) => {
    await assert.rejects(request(config, "/v1/messages", { method: "POST", body: "{}", headers: { "content-type": "application/json" } }));
    assert.equal(seen(), 1);
  });
});

test("an HTTP answer is never retried as a reset", async () => {
  await withServer(0, async (config, seen) => {
    await request(config, "/v1/messages").catch(() => {});
    assert.equal(seen(), 1);
  }, 500);
});
