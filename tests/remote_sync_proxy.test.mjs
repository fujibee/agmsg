// The data plane goes through global fetch, so a proxy named by the
// environment (HTTPS_PROXY with NODE_USE_ENV_PROXY=1) is honoured the same way
// the token module honours it. Each case runs in a child process because the
// proxy settings are read when Node starts. The proxy is a real CONNECT server
// and the target a real local TLS server, reachable only through that proxy
// (the host name does not resolve).
import assert from "node:assert/strict";
import { execFileSync, spawn } from "node:child_process";
import { mkdtempSync, readFileSync, rmSync, writeFileSync } from "node:fs";
import http from "node:http";
import https from "node:https";
import net from "node:net";
import { tmpdir } from "node:os";
import path from "node:path";
import { fileURLToPath, pathToFileURL } from "node:url";
import test from "node:test";
import zlib from "node:zlib";

const module = fileURLToPath(new URL("../scripts/internal/remote-sync.mjs", import.meta.url));
const HOST = "sync.proxy-fixture.test";

function makeCertificate(directory) {
  const key = path.join(directory, "key.pem");
  const cert = path.join(directory, "cert.pem");
  execFileSync("openssl", ["req", "-x509", "-newkey", "rsa:2048", "-nodes", "-keyout", key, "-out", cert,
    "-days", "2", "-subj", `/CN=${HOST}`, "-addext", `subjectAltName=DNS:${HOST},IP:127.0.0.1,IP:::1`], { stdio: "ignore" });
  return { key: readFileSync(key), cert: readFileSync(cert), certPath: cert };
}

async function listen(server) {
  await new Promise((resolve) => server.listen(0, "127.0.0.1", resolve));
  return server.address().port;
}

function connectProxy(targetPort, { refuse = 0, auth = null } = {}) {
  const connects = [];
  const clients = [];
  const proxy = http.createServer((_req, res) => { res.writeHead(405).end(); });
  proxy.on("connect", (req, client, head) => {
    connects.push(req.url);
    clients.push(client);
    if (auth !== null && req.headers["proxy-authorization"] !== auth) {
      client.end("HTTP/1.1 407 Proxy Authentication Required\r\nContent-Length: 0\r\n\r\n"); return;
    }
    if (refuse) { client.end(`HTTP/1.1 ${refuse} Refused\r\nContent-Length: 0\r\n\r\n`); return; }
    const upstream = net.connect(targetPort, "127.0.0.1", () => {
      client.write("HTTP/1.1 200 Connection Established\r\n\r\n");
      if (head.length) upstream.write(head);
      upstream.pipe(client); client.pipe(upstream);
    });
    upstream.on("error", () => client.destroy());
    client.on("error", () => upstream.destroy());
  });
  return { proxy, connects, clients };
}

const CHILD = `
import { failureText, requestIdentity } from ${JSON.stringify(module)};
let decoders = 0;
if (process.env.DECODER_PROBE) {
  const zlib = await import("node:zlib");
  for (const name of ["createBrotliDecompress", "createGunzip", "createInflate", "createInflateRaw"]) {
    const d = Object.getOwnPropertyDescriptor(zlib.default, name);
    Object.defineProperty(zlib.default, name, { ...d, value(...a) { decoders++; return d.value.apply(this, a); } });
  }
}
try {
  const response = await requestIdentity(process.env.FIXTURE_URL, { headers: { "X-Fixture": "kept" } });
  console.log(JSON.stringify({ status: response.status, body: await response.text() }));
} catch (error) {
  console.log(JSON.stringify({ error: error.message, code: error.code ?? null, text: failureText(error), decoders }));
}
`;

function runChild(url, env, { script = CHILD, onStderr = null } = {}) {
  return new Promise((resolve, reject) => {
    const child = spawn(process.execPath, ["--input-type=module", "-e", script], {
      env: { PATH: process.env.PATH, NODE_USE_ENV_PROXY: "1", FIXTURE_URL: url, ...env }, stdio: ["ignore", "pipe", "pipe"],
    });
    let out = ""; let err = "";
    child.stdout.on("data", (c) => { out += c; });
    child.stderr.on("data", (c) => { err += c; onStderr?.(String(c)); });
    child.on("error", reject);
    child.on("close", () => {
      try { resolve(JSON.parse(out.trim().split("\n").pop())); } catch { reject(new Error(`child said: ${out} ${err}`)); }
    });
  });
}

async function fixture(t, { refuse = 0, auth = null, userinfo = "" } = {}) {
  const directory = mkdtempSync(path.join(tmpdir(), "agmsg-proxy-"));
  t.after(() => rmSync(directory, { recursive: true, force: true }));
  const { key, cert, certPath } = makeCertificate(directory);
  const seen = [];
  const target = https.createServer({ key, cert }, (req, res) => {
    seen.push({ url: req.url, encoding: req.headers["accept-encoding"], fixture: req.headers["x-fixture"] });
    res.writeHead(200, { "Content-Type": "application/json" });
    res.end('{"ok":true}');
  });
  const targetPort = await listen(target);
  const { proxy, connects, clients } = connectProxy(targetPort, { refuse, auth });
  const proxyPort = await listen(proxy);
  t.after(() => { target.closeAllConnections(); target.close(); proxy.closeAllConnections(); proxy.close(); });
  const env = { HTTPS_PROXY: `http://${userinfo}127.0.0.1:${proxyPort}`, NODE_EXTRA_CA_CERTS: certPath };
  return { env, seen, connects, clients, target, proxy, url: `https://${HOST}:${targetPort}/v1/health` };
}

test("a data-plane request reaches an https server through the environment's CONNECT proxy", async (t) => {
  const { env, seen, connects, url } = await fixture(t);
  const result = await runChild(url, env);
  assert.deepEqual(result, { status: 200, body: '{"ok":true}' });
  assert.equal(connects.length, 1);
  assert.match(connects[0], new RegExp(`^${HOST.replaceAll(".", "\\.")}:\\d+$`, "u"));
  assert.deepEqual(seen, [{ url: "/v1/health", encoding: "identity", fixture: "kept" }]);
});

test("a proxy that refuses CONNECT gives an error that names the tunnel, not a bare fetch failure", async (t) => {
  const { env, connects, url } = await fixture(t, { refuse: 403 });
  const result = await runChild(url, env);
  assert.equal(result.code, "ERR_PROXY_TUNNEL");
  assert.match(result.error, /^fetch failed: the proxy refused to open a tunnel \(proxy answered 403\)$/u);
  assert.match(result.text, /proxy answered 403\) \(ERR_PROXY_TUNNEL, proxy tunnel\)$/u);
  assert.equal(connects.length, 1);
});

test("proxy credentials in the proxy address are sent as Proxy-Authorization, and a wrong one is named", async (t) => {
  const good = await fixture(t, { auth: `Basic ${Buffer.from("user:p@ss").toString("base64")}`, userinfo: "user:p%40ss@" });
  assert.deepEqual(await runChild(good.url, good.env), { status: 200, body: '{"ok":true}' });
  const bad = await fixture(t, { auth: "Basic never", userinfo: "user:wrong@" });
  const result = await runChild(bad.url, bad.env);
  assert.equal(result.code, "ERR_PROXY_TUNNEL");
  assert.match(result.error, /proxy answered 407/u);
});

test("NO_PROXY keeps the request off the proxy; without NODE_USE_ENV_PROXY the proxy is not used either", async (t) => {
  const bypass = await fixture(t);
  const direct = await runChild(bypass.url, { ...bypass.env, NO_PROXY: `other.test,.proxy-fixture.test` });
  assert.ok(direct.error, "the host does not resolve, so a direct request fails");
  assert.notEqual(direct.code, "ERR_PROXY_TUNNEL");
  assert.equal(bypass.connects.length, 0);
  const off = await fixture(t);
  const ignored = await runChild(off.url, { ...off.env, NODE_USE_ENV_PROXY: "0" });
  assert.ok(ignored.error);
  assert.equal(off.connects.length, 0);
});

test("a valid high-ratio encoded response through the proxy is refused with nothing decoded", async (t) => {
  const directory = mkdtempSync(path.join(tmpdir(), "agmsg-proxy-"));
  t.after(() => rmSync(directory, { recursive: true, force: true }));
  const { key, cert, certPath } = makeCertificate(directory);
  const bomb = zlib.deflateSync(Buffer.alloc(256 * 1024 * 1024));
  const target = https.createServer({ key, cert }, (_req, res) => {
    res.writeHead(200, { "Content-Encoding": "deflate" });
    res.end(bomb);
  });
  const targetPort = await listen(target);
  const { proxy } = connectProxy(targetPort);
  const proxyPort = await listen(proxy);
  t.after(() => { target.closeAllConnections(); target.close(); proxy.closeAllConnections(); proxy.close(); });
  const result = await runChild(`https://${HOST}:${targetPort}/`, { HTTPS_PROXY: `http://127.0.0.1:${proxyPort}`, NODE_EXTRA_CA_CERTS: certPath, DECODER_PROBE: "1" });
  assert.match(result.error, /Content-Encoding is not identity/u);
  assert.equal(result.decoders, 0);
});

test("proxyFor follows the environment rules", async () => {
  const { proxyFor } = await import("../scripts/internal/remote-sync.mjs");
  const keep = { ...process.env };
  const set = (env) => { for (const name of ["HTTPS_PROXY", "https_proxy", "HTTP_PROXY", "http_proxy", "NO_PROXY", "no_proxy", "NODE_USE_ENV_PROXY"]) delete process.env[name]; Object.assign(process.env, env); };
  try {
    const target = new URL("https://sync.example.com/v1/health");
    set({ HTTPS_PROXY: "http://proxy:3128" });
    assert.equal(proxyFor(target), null, "NODE_USE_ENV_PROXY gates it, as for fetch");
    set({ NODE_USE_ENV_PROXY: "1", https_proxy: "proxy:3128" });
    assert.equal(proxyFor(target)?.host, "proxy:3128");
    assert.equal(proxyFor(new URL("http://192.168.1.5:8787/")), null, "http targets use HTTP_PROXY only");
    set({ NODE_USE_ENV_PROXY: "1", HTTPS_PROXY: "http://proxy:3128", NO_PROXY: "example.com" });
    assert.equal(proxyFor(target), null);
    set({ NODE_USE_ENV_PROXY: "1", HTTPS_PROXY: "http://proxy:3128", NO_PROXY: "other.org,*.example.com:8443" });
    assert.ok(proxyFor(target), "a different port does not match");
    set({ NODE_USE_ENV_PROXY: "1", HTTPS_PROXY: "http://proxy:3128", no_proxy: "*" });
    assert.equal(proxyFor(target), null);
    set({ NODE_USE_ENV_PROXY: "1", HTTPS_PROXY: "socks5://proxy:1080" });
    assert.throws(() => proxyFor(target), (error) => error.code === "ERR_PROXY_CONFIG" && /^HTTPS_PROXY is not a usable proxy address/u.test(error.message) && !/socks5|1080/u.test(error.message));
    set({ NODE_USE_ENV_PROXY: "1", HTTPS_PROXY: "http://u:secret@" });
    assert.throws(() => proxyFor(target), (error) => error.code === "ERR_PROXY_CONFIG" && !/secret/u.test(error.message));
    set({ NODE_USE_ENV_PROXY: "1", ALL_PROXY: "http://proxy:3128" });
    assert.equal(proxyFor(target), null, "ALL_PROXY is not read, as in fetch");
    set({ NODE_USE_ENV_PROXY: "1", HTTPS_PROXY: "http://upper:1", https_proxy: "http://lower:2" });
    assert.equal(proxyFor(target).host, "lower:2", "the lower-case name wins, as in fetch");
    const v6 = new URL("https://[::1]:8443/");
    set({ NODE_USE_ENV_PROXY: "1", HTTPS_PROXY: "http://proxy:3128", NO_PROXY: "::1" });
    assert.equal(proxyFor(v6), null);
    set({ NODE_USE_ENV_PROXY: "1", HTTPS_PROXY: "http://proxy:3128", NO_PROXY: "[::1]:8443" });
    assert.equal(proxyFor(v6), null);
    set({ NODE_USE_ENV_PROXY: "1", HTTPS_PROXY: "http://proxy:3128", NO_PROXY: "[::1]:9999,example.com:8443" });
    assert.ok(proxyFor(v6), "another port does not match");
    assert.ok(proxyFor(new URL("https://example.com/")), "example.com:8443 does not match port 443");
    assert.equal(proxyFor(new URL("https://example.com:8443/")), null);
  } finally { set(keep); }
});

async function withEnv(env, run) {
  const keep = { ...process.env };
  for (const name of ["HTTPS_PROXY", "https_proxy", "HTTP_PROXY", "http_proxy", "NO_PROXY", "no_proxy", "NODE_USE_ENV_PROXY"]) delete process.env[name];
  Object.assign(process.env, env);
  try { return await run(); } finally {
    for (const name of Object.keys(process.env)) if (!(name in keep)) delete process.env[name];
    Object.assign(process.env, keep);
  }
}

test("an http target is sent to the proxy as an absolute-URI request", async (t) => {
  const { requestIdentity } = await import("../scripts/internal/remote-sync.mjs");
  let seen;
  const proxy = http.createServer((req, res) => {
    seen = { url: req.url, host: req.headers.host, encoding: req.headers["accept-encoding"], auth: req.headers["proxy-authorization"] };
    res.end("via proxy");
  });
  const port = await listen(proxy);
  t.after(() => { proxy.closeAllConnections(); proxy.close(); });
  const response = await withEnv({ NODE_USE_ENV_PROXY: "1", HTTP_PROXY: `http://u:p@127.0.0.1:${port}` },
    () => requestIdentity("http://192.168.1.5:8787/v1/health?x=1"));
  assert.equal(await response.text(), "via proxy");
  assert.deepEqual(seen, { url: "http://192.168.1.5:8787/v1/health?x=1", host: "192.168.1.5:8787",
    encoding: "identity", auth: `Basic ${Buffer.from("u:p").toString("base64")}` });
});

test("the request's deadline ends a CONNECT the proxy never answers", async (t) => {
  const { requestIdentity } = await import("../scripts/internal/remote-sync.mjs");
  const silent = net.createServer(() => {});
  const port = await listen(silent);
  t.after(() => { silent.close(); });
  const started = Date.now();
  await assert.rejects(withEnv({ NODE_USE_ENV_PROXY: "1", HTTPS_PROXY: `http://127.0.0.1:${port}` },
    () => requestIdentity(`https://${HOST}/`, { signal: AbortSignal.timeout(300) })), (error) => error.name === "TimeoutError");
  assert.ok(Date.now() - started < 3000);
});

test("an invalid proxy setting stops the request and names the variable; nothing goes direct", async (t) => {
  const { requestIdentity } = await import("../scripts/internal/remote-sync.mjs");
  let direct = 0;
  const server = http.createServer((_req, res) => { direct += 1; res.end("{}"); });
  const port = await listen(server);
  t.after(() => { server.closeAllConnections(); server.close(); });
  await assert.rejects(withEnv({ NODE_USE_ENV_PROXY: "1", HTTP_PROXY: "socks5://user:hunter2@127.0.0.1:1080" },
    () => requestIdentity(`http://127.0.0.1:${port}/`)),
  (error) => error.code === "ERR_PROXY_CONFIG" && /^HTTP_PROXY is not a usable proxy address/u.test(error.message) && !/hunter2|socks5/u.test(error.message));
  assert.equal(direct, 0);
});

test("an http target through an https (TLS) proxy is an https request to the proxy", async (t) => {
  const directory = mkdtempSync(path.join(tmpdir(), "agmsg-proxy-"));
  t.after(() => rmSync(directory, { recursive: true, force: true }));
  const { key, cert, certPath } = makeCertificate(directory);
  let seen;
  const proxy = https.createServer({ key, cert }, (req, res) => { seen = { url: req.url, host: req.headers.host }; res.end("via tls proxy"); });
  const port = await listen(proxy);
  t.after(() => { proxy.closeAllConnections(); proxy.close(); });
  const result = await runChild("http://192.168.1.5:8787/v1/health",
    { HTTP_PROXY: `https://127.0.0.1:${port}`, NODE_EXTRA_CA_CERTS: certPath });
  assert.deepEqual(result, { status: 200, body: "via tls proxy" });
  assert.deepEqual(seen, { url: "http://192.168.1.5:8787/v1/health", host: "192.168.1.5:8787" });
});

test("an https target is tunnelled through a TLS proxy, and an IPv6 target gets one pair of brackets", async (t) => {
  const directory = mkdtempSync(path.join(tmpdir(), "agmsg-proxy-"));
  t.after(() => rmSync(directory, { recursive: true, force: true }));
  const { key, cert, certPath } = makeCertificate(directory);
  const target = https.createServer({ key, cert }, (_req, res) => { res.end("v6 ok"); });
  await new Promise((resolve) => target.listen(0, "::1", resolve));
  const targetPort = target.address().port;
  const connects = [];
  const proxy = https.createServer({ key, cert });
  proxy.on("connect", (req, client, head) => {
    connects.push(req.url);
    const upstream = net.connect(targetPort, "::1", () => {
      client.write("HTTP/1.1 200 Connection Established\r\n\r\n");
      if (head.length) upstream.write(head);
      upstream.pipe(client); client.pipe(upstream);
    });
    upstream.on("error", () => client.destroy());
    client.on("error", () => upstream.destroy());
  });
  const proxyPort = await listen(proxy);
  t.after(() => { target.closeAllConnections(); target.close(); proxy.closeAllConnections(); proxy.close(); });
  const result = await runChild(`https://[::1]:${targetPort}/`,
    { HTTPS_PROXY: `https://127.0.0.1:${proxyPort}`, NODE_EXTRA_CA_CERTS: certPath });
  assert.deepEqual(result, { status: 200, body: "v6 ok" });
  assert.deepEqual(connects, [`[::1]:${targetPort}`]);
});

for (const [label, userinfo] of [["password", "user:%ZZ@"], ["user name", "%ZZ:pass@"]]) {
  for (const [kind, name, targetUrl] of [["https (CONNECT)", "HTTPS_PROXY", `https://${HOST}/`], ["http", "HTTP_PROXY", "http://192.168.1.5:8787/"]]) {
    test(`a malformed %-escape in the proxy ${label} is a named configuration error for an ${kind} target`, async (t) => {
      const { requestIdentity } = await import("../scripts/internal/remote-sync.mjs");
      let contacts = 0;
      const proxy = net.createServer((socket) => { contacts += 1; socket.destroy(); });
      const port = await listen(proxy);
      t.after(() => { proxy.close(); });
      let uncaught = null;
      const onUncaught = (error) => { uncaught = error; };
      process.once("uncaughtException", onUncaught);
      t.after(() => process.removeListener("uncaughtException", onUncaught));
      await assert.rejects(withEnv({ NODE_USE_ENV_PROXY: "1", [name]: `http://${userinfo}127.0.0.1:${port}` },
        () => requestIdentity(targetUrl)),
      (error) => error.code === "ERR_PROXY_CONFIG" && error.message.startsWith(`${name} is not a usable proxy address`) && !/ZZ|pass/u.test(error.message));
      await new Promise((resolve) => setTimeout(resolve, 100));
      assert.equal(contacts, 0, "nothing was sent to the proxy or directly");
      assert.equal(uncaught, null);
    });
  }
}

// Node 22.24 and 24.24 reset a freshly assigned socket as "reused, with unread data" when the target's
// first TLS bytes are already waiting and the socket is not still connecting. The pause below stops the
// child's event loop, so those bytes wait in the OS buffer: once right after tls.connect returns, once
// right after the request is handed its socket and before Node's next tick.
const STALL_PRELOAD = `
import http from "node:http";
import tls from "node:tls";
const at = process.env.STALL_AT;
const stall = () => Atomics.wait(new Int32Array(new SharedArrayBuffer(4)), 0, 0, 300);
if (at === "connect") {
  const connect = tls.connect;
  tls.connect = function (...args) { const socket = connect.apply(this, args); stall(); return socket; };
}
if (at === "handover") {
  const onSocket = http.ClientRequest.prototype.onSocket;
  http.ClientRequest.prototype.onSocket = function (...args) { const result = onSocket.apply(this, args); stall(); return result; };
}
`;

for (const at of ["connect", "handover"]) {
  test(`a pause of the process ${at === "connect" ? "right after the TLS handshake starts" : "right after the request is handed its socket"} does not reset the request`, async (t) => {
    const { env, seen, url } = await fixture(t);
    const directory = mkdtempSync(path.join(tmpdir(), "agmsg-proxy-"));
    t.after(() => rmSync(directory, { recursive: true, force: true }));
    const preload = path.join(directory, "stall.mjs");
    writeFileSync(preload, STALL_PRELOAD);
    const result = await runChild(url, { ...env, NODE_OPTIONS: `--import=${pathToFileURL(preload)}`, STALL_AT: at });
    assert.deepEqual(result, { status: 200, body: '{"ok":true}' });
    assert.equal(seen.length, 1);
  });
}

// A target that takes the connection and never answers the TLS handshake, behind a real CONNECT proxy.
async function silentTarget(t) {
  const sockets = [];
  const closed = [];
  const hello = Promise.withResolvers();
  const target = net.createServer((socket) => {
    sockets.push(socket);
    closed.push(new Promise((resolve) => socket.once("close", resolve)));
    socket.once("data", () => hello.resolve());
    socket.on("error", () => {});
  });
  const targetPort = await listen(target);
  const { proxy } = connectProxy(targetPort);
  const proxyPort = await listen(proxy);
  t.after(() => { for (const socket of sockets) socket.destroy(); target.close(); proxy.closeAllConnections(); proxy.close(); });
  const oneSecond = (promise) => Promise.race([promise, new Promise((resolve) => setTimeout(() => resolve("still open"), 1000))]);
  return { env: { NODE_USE_ENV_PROXY: "1", HTTPS_PROXY: `http://127.0.0.1:${proxyPort}` }, url: `https://${HOST}:${targetPort}/`, hello: hello.promise, closed: () => oneSecond(Promise.all(closed)) };
}

test("a TLS handshake that never ends is cut by the request's time limit and its socket is closed", async (t) => {
  const { requestIdentity } = await import("../scripts/internal/remote-sync.mjs");
  const silent = await silentTarget(t);
  const started = Date.now();
  await assert.rejects(withEnv(silent.env, () => requestIdentity(silent.url, { signal: AbortSignal.timeout(400) })),
    (error) => error.name === "TimeoutError");
  assert.ok(Date.now() - started < 3000);
  await silent.hello;
  assert.notEqual(await silent.closed(), "still open", "the connection to the target was closed");
});

test("an abort during the TLS handshake ends the request at once and closes its socket", async (t) => {
  const { requestIdentity } = await import("../scripts/internal/remote-sync.mjs");
  const silent = await silentTarget(t);
  const controller = new AbortController();
  const outcome = withEnv(silent.env, () => requestIdentity(silent.url, { signal: controller.signal }));
  await silent.hello;
  controller.abort();
  await assert.rejects(outcome, (error) => error.name === "AbortError");
  assert.notEqual(await silent.closed(), "still open", "the connection to the target was closed");
});

test("a failed handshake reaches the caller with its own code, and names the TLS stage", async (t) => {
  const { requestIdentity } = await import("../scripts/internal/remote-sync.mjs");
  const directory = mkdtempSync(path.join(tmpdir(), "agmsg-proxy-"));
  t.after(() => rmSync(directory, { recursive: true, force: true }));
  const { key, cert } = makeCertificate(directory);
  const target = https.createServer({ key, cert }, (_req, res) => { res.end("{}"); });
  const targetPort = await listen(target);
  const { proxy } = connectProxy(targetPort);
  const proxyPort = await listen(proxy);
  t.after(() => { target.closeAllConnections(); target.close(); proxy.closeAllConnections(); proxy.close(); });
  // This process does not trust the fixture's certificate (the children get it through NODE_EXTRA_CA_CERTS).
  await assert.rejects(withEnv({ NODE_USE_ENV_PROXY: "1", HTTPS_PROXY: `http://127.0.0.1:${proxyPort}` },
    () => requestIdentity(`https://${HOST}:${targetPort}/`)), (error) => {
    assert.equal(error.cause?.code, "DEPTH_ZERO_SELF_SIGNED_CERT");
    assert.equal(error.stage, "TLS");
    assert.equal(error.sentBeforeFailure, false);
    return true;
  });
});

// Bytes waiting in the OS buffer when the request is handed its socket. Node 22.24 / 24.24 ask the
// socket's handle for that (a peek on the file descriptor) and fail the request with "socket hang up"
// when there are some; the TLS here runs over a Duplex that has no descriptor to peek at. The child
// reports the hand-over on stderr and pauses (its event loop stopped); the proxy then writes bytes
// into the tunnel, which wait in the child's kernel buffer. They are not valid TLS, so the request
// must end in a TLS error of its own: not in "socket hang up" / ECONNRESET from the guard.
const HANDOVER_PRELOAD = `
import http from "node:http";
import { writeSync } from "node:fs";
const onSocket = http.ClientRequest.prototype.onSocket;
http.ClientRequest.prototype.onSocket = function (...args) {
  const result = onSocket.apply(this, args);
  writeSync(2, "HANDOVER\\n");
  Atomics.wait(new Int32Array(new SharedArrayBuffer(4)), 0, 0, 300);
  return result;
};
`;

test("bytes waiting in the buffer when the request is handed its socket reach TLS, they are not taken for a stale socket", async (t) => {
  const { env, clients, url } = await fixture(t);
  const directory = mkdtempSync(path.join(tmpdir(), "agmsg-proxy-"));
  t.after(() => rmSync(directory, { recursive: true, force: true }));
  const preload = path.join(directory, "handover.mjs");
  writeFileSync(preload, HANDOVER_PRELOAD);
  let injected = false;
  const result = await runChild(url, { ...env, NODE_OPTIONS: `--import=${pathToFileURL(preload)}` }, {
    onStderr: (text) => { if (!injected && text.includes("HANDOVER")) { injected = true; clients.at(-1).write(Buffer.alloc(64, 0x17)); } },
  });
  assert.ok(injected, "the child reported the hand-over");
  assert.ok(result.error, "the bytes are not a TLS record, so the request ends in an error");
  assert.match(result.text, /ERR_SSL|EPROTO/u, `a TLS error of its own, got: ${result.text}`);
  assert.doesNotMatch(result.text, /ECONNRESET/u);
});

// A target that answers 200 and then sends its body very slowly, behind a real CONNECT proxy.
const CHILD_BODY = `
import { requestIdentity } from ${JSON.stringify(module)};
try {
  const response = await requestIdentity(process.env.FIXTURE_URL, { signal: AbortSignal.timeout(Number(process.env.TIMEOUT_MS)) });
  console.log(JSON.stringify({ status: response.status, length: (await response.text()).length }));
} catch (error) {
  console.log(JSON.stringify({ error: error.name }));
}
`;

test("the request's time limit still ends a body that arrives too slowly, and the connection is closed", async (t) => {
  const directory = mkdtempSync(path.join(tmpdir(), "agmsg-proxy-"));
  t.after(() => rmSync(directory, { recursive: true, force: true }));
  const { key, cert, certPath } = makeCertificate(directory);
  const closed = Promise.withResolvers();
  const target = https.createServer({ key, cert }, (_req, res) => {
    res.writeHead(200, { "Content-Type": "text/plain" });
    const ticker = setInterval(() => res.write("x"), 100);
    res.on("close", () => { clearInterval(ticker); closed.resolve(); });
  });
  const targetPort = await listen(target);
  const { proxy } = connectProxy(targetPort);
  const proxyPort = await listen(proxy);
  t.after(() => { target.closeAllConnections(); target.close(); proxy.closeAllConnections(); proxy.close(); });
  const started = Date.now();
  const result = await runChild(`https://${HOST}:${targetPort}/`, { HTTPS_PROXY: `http://127.0.0.1:${proxyPort}`, NODE_EXTRA_CA_CERTS: certPath, TIMEOUT_MS: "700" }, { script: CHILD_BODY });
  assert.deepEqual(result, { error: "TimeoutError" });
  assert.ok(Date.now() - started < 4000);
  await Promise.race([closed.promise, new Promise((_, reject) => setTimeout(() => reject(new Error("the target's connection was not closed")), 3000))]);
});

// Fifty requests through the proxy, one after the other, in one process.
const CHILD_MANY = `
import { requestIdentity } from ${JSON.stringify(module)};
let done = 0;
for (let i = 0; i < 50; i += 1) {
  const response = await requestIdentity(process.env.FIXTURE_URL);
  if (response.status === 200 && (await response.text()) === '{"ok":true}') done += 1;
}
await new Promise((resolve) => setTimeout(resolve, 200));
console.log(JSON.stringify({ done, sockets: process.getActiveResourcesInfo().filter((name) => /TCP|TLS/u.test(name)).length }));
`;

test("fifty requests through the proxy leave no socket or connection behind", async (t) => {
  const { env, connects, target, url } = await fixture(t);
  // The child ends by itself: a socket or listener left behind would keep it running and time this test out.
  const result = await runChild(url, env, { script: CHILD_MANY });
  assert.deepEqual(result, { done: 50, sockets: 0 });
  assert.equal(connects.length, 50);
  await new Promise((resolve) => setTimeout(resolve, 200));
  const open = async (server) => new Promise((resolve) => server.getConnections((_error, count) => resolve(count)));
  assert.equal(await open(target), 0, "no connection left open at the target");
});

// The body paths through the bridge: a large body both ways, a server that cuts the connection in the middle of a
// response, and a caller that aborts in the middle of one. Each runs in a child (it trusts the fixture's certificate).
const CHILD_BODIES = `
import { requestIdentity } from ${JSON.stringify(module)};
const mode = process.env.MODE;
try {
  if (mode === "echo") {
    const response = await requestIdentity(process.env.FIXTURE_URL, { method: "POST", body: Buffer.alloc(2 * 1024 * 1024, 0x62), headers: { "Content-Type": "application/octet-stream" } });
    console.log(JSON.stringify({ status: response.status, length: (await response.text()).length }));
  } else {
    const controller = new AbortController();
    const response = await requestIdentity(process.env.FIXTURE_URL, { signal: controller.signal });
    const pending = response.text();
    if (mode === "abort") setTimeout(() => controller.abort(), 300);
    console.log(JSON.stringify({ status: response.status, length: (await pending).length }));
  }
} catch (error) {
  console.log(JSON.stringify({ error: error.name, code: error.code ?? error.cause?.code ?? null }));
}
`;

async function bodyFixture(t, handler) {
  const directory = mkdtempSync(path.join(tmpdir(), "agmsg-proxy-"));
  t.after(() => rmSync(directory, { recursive: true, force: true }));
  const { key, cert, certPath } = makeCertificate(directory);
  const closed = Promise.withResolvers();
  const target = https.createServer({ key, cert }, (req, res) => { res.on("close", () => closed.resolve()); handler(req, res); });
  const targetPort = await listen(target);
  const { proxy } = connectProxy(targetPort);
  const proxyPort = await listen(proxy);
  t.after(() => { target.closeAllConnections(); target.close(); proxy.closeAllConnections(); proxy.close(); });
  const env = { HTTPS_PROXY: `http://127.0.0.1:${proxyPort}`, NODE_EXTRA_CA_CERTS: certPath };
  return { env, url: `https://${HOST}:${targetPort}/`, closed: closed.promise };
}

test("a large body goes through the tunnel in both directions", async (t) => {
  let received = 0;
  const { env, url } = await bodyFixture(t, (req, res) => {
    req.on("data", (chunk) => { received += chunk.length; });
    req.on("end", () => res.end(Buffer.alloc(3 * 1024 * 1024, 0x61)));
  });
  const result = await runChild(url, { ...env, MODE: "echo" }, { script: CHILD_BODIES });
  assert.deepEqual(result, { status: 200, length: 3 * 1024 * 1024 });
  assert.equal(received, 2 * 1024 * 1024);
});

test("a server that cuts the connection in the middle of a response ends the read with an error", async (t) => {
  const { env, url } = await bodyFixture(t, (_req, res) => {
    res.writeHead(200, { "Content-Length": "1000000" });
    res.write(Buffer.alloc(1000, 0x61));
    setTimeout(() => res.socket.destroy(), 100);
  });
  const started = Date.now();
  const result = await runChild(url, { ...env, MODE: "cut" }, { script: CHILD_BODIES });
  assert.ok(result.error, `an error, got ${JSON.stringify(result)}`);
  assert.ok(Date.now() - started < 4000);
});

test("a caller that aborts in the middle of a response ends the read at once and the connection is closed", async (t) => {
  const { env, url, closed } = await bodyFixture(t, (_req, res) => {
    res.writeHead(200);
    const ticker = setInterval(() => res.write("x"), 50);
    res.on("close", () => clearInterval(ticker));
  });
  const started = Date.now();
  const result = await runChild(url, { ...env, MODE: "abort" }, { script: CHILD_BODIES });
  assert.equal(result.error, "AbortError");
  assert.ok(Date.now() - started < 4000);
  await Promise.race([closed, new Promise((_, reject) => setTimeout(() => reject(new Error("the target's connection was not closed")), 3000))]);
});

// The end of a response when the reader is slower than the network: the target sends everything and closes
// right away; the caller asks for the body only later. The whole body must arrive, byte for byte.
const CHILD_SLOW_READER = `
import { createHash } from "node:crypto";
import { requestIdentity } from ${JSON.stringify(module)};
try {
  const response = await requestIdentity(process.env.FIXTURE_URL);
  await new Promise((resolve) => setTimeout(resolve, Number(process.env.PAUSE_MS)));
  const text = await response.text();
  console.log(JSON.stringify({ status: response.status, length: text.length, sha: createHash("sha256").update(text).digest("hex") }));
} catch (error) {
  console.log(JSON.stringify({ error: error.name, code: error.code ?? error.cause?.code ?? null, message: error.message }));
}
`;

for (const size of [1, 65535, 65536, 65537, 200000, 1024 * 1024, 5 * 1024 * 1024]) {
  test(`a response of ${size} bytes sent and closed at once is read whole by a caller that is slow to read`, async (t) => {
    const { createHash } = await import("node:crypto");
    const body = Buffer.alloc(size);
    for (let i = 0; i < size; i += 1) body[i] = 97 + (i % 26);
    const sha = createHash("sha256").update(body.toString("latin1")).digest("hex");
    const { env, url } = await bodyFixture(t, (_req, res) => {
      res.writeHead(200, { "Content-Type": "text/plain", Connection: "close" });
      res.end(body);
    });
    const result = await runChild(url, { ...env, PAUSE_MS: "400" }, { script: CHILD_SLOW_READER });
    assert.deepEqual(result, { status: 200, length: size, sha });
  });
}

// The writing side: a close while the caller is still sending ends the request with an error, once, and does not hang.
const CHILD_BIG_UPLOAD = `
import { requestIdentity } from ${JSON.stringify(module)};
let errors = 0;
try {
  await requestIdentity(process.env.FIXTURE_URL, { method: "POST", body: Buffer.alloc(32 * 1024 * 1024, 0x62), headers: { "Content-Type": "application/octet-stream" } });
  console.log(JSON.stringify({ errors }));
} catch (error) {
  errors += 1;
  console.log(JSON.stringify({ errors, name: error.name }));
}
`;

test("a server that closes while the caller is still sending ends the request with an error", async (t) => {
  const { env, url } = await bodyFixture(t, (req, _res) => {
    req.once("data", () => req.socket.destroy());
  });
  const started = Date.now();
  const result = await runChild(url, env, { script: CHILD_BIG_UPLOAD });
  assert.deepEqual(result, { errors: 1, name: "TypeError" });
  assert.ok(Date.now() - started < 8000);
});
