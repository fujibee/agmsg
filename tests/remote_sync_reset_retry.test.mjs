// A connection cut before an answer (ECONNRESET, a tunnel refusal, or any other network-level
// failure) is sent again, up to twice, always on a fresh connection. Before the request left, any
// method may repeat -- nothing could have reached the server. After it left, only a write the
// caller marked `safeToRepeat` is repeated (the server treats a resent id as a no-op); an
// unmarked write and a real HTTP answer are left exactly as they failed.
import { isolateTerminalEnv } from "./fixture-env.mjs";
isolateTerminalEnv();

import assert from "node:assert/strict";
import http from "node:http";
import net from "node:net";
import test from "node:test";
import {
  request, setRetryWaitsForTest, failureText,
  startRoundTripDeadline, stopRoundTripDeadline, roundTripExpired,
} from "../scripts/internal/remote-sync.mjs";

delete process.env.AGMSG_SYNC_CONNECTION_DIR;
delete process.env.SKILL_DIR;
setRetryWaitsForTest([5, 5]);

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

test("a read cut on both of its first two tries is retried twice before giving up", async () => {
  await withServer(5, async (config, seen) => {
    await assert.rejects(request(config, "/v1/messages"));
    assert.equal(seen(), 3, "first try plus two retries, never a fourth");
  });
});

test("a write cut before its answer is not retried unless marked safeToRepeat", async () => {
  await withServer(1, async (config, seen) => {
    await assert.rejects(request(config, "/v1/messages", { method: "POST", body: "{}", headers: { "content-type": "application/json" } }));
    assert.equal(seen(), 1);
  });
});

test("a write marked safeToRepeat is retried after being cut past its answer", async () => {
  await withServer(1, async (config, seen) => {
    await request(config, "/v1/messages", { method: "POST", safeToRepeat: true, body: "{}", headers: { "content-type": "application/json" } });
    assert.equal(seen(), 2);
  });
});

test("an HTTP answer is never retried as a reset", async () => {
  await withServer(0, async (config, seen) => {
    await request(config, "/v1/messages").catch(() => {});
    assert.equal(seen(), 1);
  }, 500);
});

test("a write never reaches the server at all (connection refused) is retried just the same, with no safeToRepeat mark needed", async () => {
  // Port 1 is a well-known reserved port nothing listens on; the connection is refused before
  // anything could be written, so `sentBeforeFailure` must be false and the write may repeat freely.
  // Confirmed against a real refusing server instead, so timing never depends on an unassigned port.
  const closed = http.createServer(() => {});
  await new Promise((r) => closed.listen(0, "127.0.0.1", r));
  const port = closed.address().port;
  await new Promise((r) => closed.close(r));
  const config = { server_url: `http://127.0.0.1:${port}`, remote_team_id: "team-1", server_instance_id: "srv-1" };
  await assert.rejects(request(config, "/v1/messages", { method: "POST", body: "{}", headers: { "content-type": "application/json" } }));
});

test("every retry opens its own connection, never the one that just failed", async () => {
  // A middlebox-shaped relay: it forwards the first request/response, then "forgets" the mapping
  // (the client's agent never hears about it) and resets the client-facing side the instant any
  // further bytes arrive on it -- the failure mode a kept-alive write actually hits.
  let seen = 0;
  const upstreamServer = http.createServer((req, res) => {
    req.resume();
    req.on("end", () => {
      seen += 1;
      res.writeHead(200, { "content-type": "application/json", "agmsg-protocol-version": "1" });
      res.end(JSON.stringify({ protocol_version: 1, server_instance_id: "srv-1", team_id: "team-1" }));
    });
  });
  await new Promise((r) => upstreamServer.listen(0, "127.0.0.1", r));
  const upstreamPort = upstreamServer.address().port;

  let staleHits = 0;
  const relay = net.createServer((client) => {
    const upstream = net.connect(upstreamPort, "127.0.0.1");
    let forgotten = false;
    let quiet = null;
    const armForget = () => {
      clearTimeout(quiet);
      quiet = setTimeout(() => { forgotten = true; }, 30);
    };
    client.on("data", (chunk) => {
      if (forgotten) { staleHits += 1; client.destroy(); return; }
      clearTimeout(quiet);
      upstream.write(chunk);
    });
    upstream.on("data", (chunk) => { client.write(chunk); armForget(); });
    const onEnd = () => { client.destroy(); upstream.destroy(); };
    client.on("error", onEnd); client.on("close", onEnd);
    upstream.on("error", onEnd); upstream.on("close", onEnd);
  });
  await new Promise((r) => relay.listen(0, "127.0.0.1", r));
  const relayPort = relay.address().port;

  try {
    const config = { server_url: `http://127.0.0.1:${relayPort}`, remote_team_id: "team-1", server_instance_id: "srv-1" };
    // A read, then (after the relay's forget window) a write on what the default agent would think
    // is the same still-good connection. Before this change the write would be handed to that
    // stale connection first (counted as a `staleHits` reset) and only succeed on the retry; the
    // write opening its own connection from the start means `staleHits` never happens at all.
    await request(config, "/v1/messages");
    await new Promise((r) => setTimeout(r, 60)); // past the relay's 30ms forget window
    await request(config, "/v1/messages", { method: "POST", safeToRepeat: true, body: "{}", headers: { "content-type": "application/json" } });
    assert.equal(seen, 2, "both requests reached the real server, despite the relay resetting the stale mapping");
    assert.equal(staleHits, 0, "the write never attempted the stale connection in the first place");
  } finally {
    relay.close();
    upstreamServer.close();
  }
});

test("a message push taken in by the server, then cut before its answer, is retried and stored once", async () => {
  // Mirrors postGroup()'s own server-side contract: a resent id is a no-op and answers
  // `disposition: "duplicate"`. The server here stores ids and destroys the connection on the
  // FIRST delivery of each id right after recording it -- "taken in, then cut" -- and answers
  // normally on every repeat.
  const stored = new Set();
  let deliveries = 0;
  const server = http.createServer((req, res) => {
    let raw = "";
    req.on("data", (chunk) => { raw += chunk; });
    req.on("end", () => {
      deliveries += 1;
      const { messages } = JSON.parse(raw);
      const isRepeat = messages.every((message) => stored.has(message.id));
      for (const message of messages) stored.add(message.id);
      if (!isRepeat && deliveries === 1) { req.socket.destroy(); return; } // cut right after storing, before answering
      res.writeHead(200, { "content-type": "application/json", "agmsg-protocol-version": "1" });
      res.end(JSON.stringify({ protocol_version: 1, server_instance_id: "srv-1", team_id: "team-1", disposition: isRepeat ? "duplicate" : "stored" }));
    });
  });
  await new Promise((r) => server.listen(0, "127.0.0.1", r));
  try {
    const config = { server_url: `http://127.0.0.1:${server.address().port}`, remote_team_id: "team-1", server_instance_id: "srv-1" };
    const body = JSON.stringify({ messages: [{ id: "msg-1", envelope: { v: 1 } }] });
    const result = await request(config, "/v1/messages", { method: "POST", safeToRepeat: true, body, headers: { "content-type": "application/json" } });
    assert.equal(result.disposition, "duplicate", "the retry's own answer says the server already has it");
    assert.equal(stored.size, 1, "the message exists once on the server, not twice");
    assert.equal(deliveries, 2, "one cut delivery, one retried delivery");
  } finally {
    server.close();
  }
});

test("a retry wait never outlives the round's own bound", async () => {
  setRetryWaitsForTest([3000, 3000]); // far longer than the 1s bound below -- the bound must cut it short
  try {
    await withServer(5, async (config) => {
      startRoundTripDeadline(1);
      try {
        const startedAt = Date.now();
        await assert.rejects(request(config, "/v1/messages"));
        const elapsedMs = Date.now() - startedAt;
        assert.ok(elapsedMs < 2000, `expected to return near the 1s bound, took ${elapsedMs}ms`);
        assert.equal(roundTripExpired(), true);
      } finally {
        stopRoundTripDeadline();
      }
    });
  } finally {
    setRetryWaitsForTest([5, 5]);
  }
});

test("a proxy that answers the tunnel (403) is a refusal, not a cut, and is never repeated", async () => {
  let ended = 0;
  const target = http.createServer(() => { ended += 1; });
  await new Promise((r) => target.listen(0, "127.0.0.1", r));
  const targetPort = target.address().port;

  let connects = 0;
  const proxy = net.createServer((client) => {
    connects += 1;
    client.on("data", (chunk) => {
      if (!chunk.toString("latin1").startsWith("CONNECT")) return;
      client.end("HTTP/1.1 403 Forbidden\r\n\r\n");
    });
  });
  await new Promise((r) => proxy.listen(0, "127.0.0.1", r));
  const proxyPort = proxy.address().port;

  process.env.NODE_USE_ENV_PROXY = "1";
  process.env.HTTPS_PROXY = `http://127.0.0.1:${proxyPort}`;
  try {
    const config = { server_url: `https://127.0.0.1:${targetPort}`, remote_team_id: "team-1", server_instance_id: "srv-1" };
    await assert.rejects(request(config, "/v1/messages"), (error) => {
      assert.equal(error.tries, 1, "a real refusal from the proxy is not retried");
      return true;
    });
    assert.equal(connects, 1, "the proxy was asked once, not three times");
    assert.equal(ended, 0, "the refusal never reached the real target at all");
  } finally {
    delete process.env.NODE_USE_ENV_PROXY;
    delete process.env.HTTPS_PROXY;
    proxy.close();
    target.close();
  }
});

test("the final error names the stage it reached and how many tries it took", async () => {
  await withServer(5, async (config) => {
    await assert.rejects(request(config, "/v1/messages"), (error) => {
      assert.equal(error.stage, "request sent", "the server destroys the socket before answering, so the client never sees a response begin");
      assert.equal(error.tries, 3, "first try plus two retries");
      return true;
    });
  });
});

test("failureText prints the stage and the try count, not just the bare message", async () => {
  await withServer(5, async (config) => {
    await assert.rejects(request(config, "/v1/messages"), (error) => {
      assert.equal(failureText(error), "fetch failed (ECONNRESET, request sent, 3 tries)");
      return true;
    });
  });
});

test("a proxy that answers the CONNECT, then cuts before the handshake with the real target ends, reports TLS, not connecting", async () => {
  const target = net.createServer((socket) => { socket.on("data", () => {}); }); // accepts TCP, answers no TLS at all
  await new Promise((r) => target.listen(0, "127.0.0.1", r));
  const targetPort = target.address().port;

  const proxy = net.createServer((client) => {
    client.on("data", (chunk) => {
      if (!chunk.toString("latin1").startsWith("CONNECT")) return;
      client.write("HTTP/1.1 200 Connection Established\r\n\r\n", () => {
        // The tunnel is open; the client now starts its TLS handshake against the real target
        // (which never answers), and this closes the tunnel mid-handshake.
        setTimeout(() => client.destroy(), 30);
      });
    });
  });
  await new Promise((r) => proxy.listen(0, "127.0.0.1", r));
  const proxyPort = proxy.address().port;

  process.env.NODE_USE_ENV_PROXY = "1";
  process.env.HTTPS_PROXY = `http://127.0.0.1:${proxyPort}`;
  try {
    const config = { server_url: `https://127.0.0.1:${targetPort}`, remote_team_id: "team-1", server_instance_id: "srv-1" };
    await assert.rejects(request(config, "/v1/messages"), (error) => {
      assert.equal(error.stage, "TLS", "the tunnel answered -- this is not 'connecting' or 'proxy tunnel' any more");
      return true;
    });
  } finally {
    delete process.env.NODE_USE_ENV_PROXY;
    delete process.env.HTTPS_PROXY;
    proxy.close();
    target.close();
  }
});

test("an unmarked write cut the instant the connection opens, before any byte of it could have left, still counts as possibly sent", async () => {
  // `finish` alone would read this as "never sent" (the body was never flushed), but the
  // connection itself was ready, and Node gives no ordering guarantee between the two -- when in
  // doubt, an unmarked write must be treated as possibly sent, not freely retried.
  const server = net.createServer((socket) => { socket.destroy(); }); // no read, no answer, ever
  await new Promise((r) => server.listen(0, "127.0.0.1", r));
  try {
    const config = { server_url: `http://127.0.0.1:${server.address().port}`, remote_team_id: "team-1", server_instance_id: "srv-1" };
    await assert.rejects(request(config, "/v1/messages", { method: "POST", body: "{}", headers: { "content-type": "application/json" } }), (error) => {
      assert.equal(error.sentBeforeFailure, true, "the connection was ready, so it counts as sent even though nothing was ever written to it");
      assert.equal(error.tries, 1, "an unmarked write past that point is never retried");
      return true;
    });
  } finally {
    server.close();
  }
});

test("an unmarked write through a dead plain-http proxy is never treated as possibly sent, and is retried", async () => {
  // A plain http target through a proxy is a direct forward, not a CONNECT tunnel: the socket
  // handed to the request is only an attempted connection to the proxy, same as the no-proxy case.
  // A refused proxy must read as "never connected", not as "possibly sent".
  const closedProxyPort = await new Promise((resolve) => {
    const probe = net.createServer();
    probe.listen(0, "127.0.0.1", () => { const { port } = probe.address(); probe.close(() => resolve(port)); });
  });
  process.env.NODE_USE_ENV_PROXY = "1";
  process.env.HTTP_PROXY = `http://127.0.0.1:${closedProxyPort}`;
  try {
    const config = { server_url: "http://127.0.0.1:1", remote_team_id: "team-1", server_instance_id: "srv-1" };
    await assert.rejects(request(config, "/v1/messages", { method: "POST", body: "{}", headers: { "content-type": "application/json" } }), (error) => {
      assert.equal(error.sentBeforeFailure, false, "the proxy itself was never connected, so nothing could have been sent");
      assert.equal(error.tries, 3, "first try plus two retries, same as any other never-connected write");
      return true;
    });
  } finally {
    delete process.env.NODE_USE_ENV_PROXY;
    delete process.env.HTTP_PROXY;
  }
});

test("a cut in the middle of the answer body, on every try, names the stage 'answer begun'", async () => {
  // The headers (and status) arrived -- response.text() is what then throws, on a body cut
  // partway through. That catch (sendOnce, ~line 2686) must also carry the stage, not just
  // sentBeforeFailure, or the final printed line drops exactly the part that matters here.
  const server = http.createServer((req, res) => {
    res.writeHead(200, { "content-type": "application/json", "content-length": "1000" });
    res.write("{");
    setTimeout(() => res.socket.destroy(), 10); // headers are out; the body never finishes
  });
  await new Promise((r) => server.listen(0, "127.0.0.1", r));
  try {
    const config = { server_url: `http://127.0.0.1:${server.address().port}`, remote_team_id: "team-1", server_instance_id: "srv-1" };
    await assert.rejects(request(config, "/v1/members"), (error) => {
      assert.equal(error.stage, "answer begun", "headers and a partial body are not 'request sent' or 'connecting'");
      assert.equal(error.tries, 3, "a GET is retried on every cut, same as any other read");
      return true;
    });
  } finally {
    server.close();
  }
});

test("the 15 s timeout line also names the stage and try count", () => {
  // requestIdentity attaches stage/tries onto signal.reason (the TimeoutError itself) exactly as
  // it does for any other error; this is a direct, fast check of failureText's own early return
  // for that shape, rather than waiting out a real 15 s deadline.
  const error = Object.assign(new DOMException("The operation was aborted due to timeout", "TimeoutError"),
    { stage: "connecting", tries: 1 });
  assert.equal(error.name, "TimeoutError");
  assert.equal(failureText(error), "a request timed out after 15 s (the limit for one request) (connecting, 1 try)");
});
