// The data plane goes through global fetch, so a proxy named by the
// environment (HTTPS_PROXY with NODE_USE_ENV_PROXY=1) is honoured the same way
// the token module honours it. Each case runs in a child process because the
// proxy settings are read when Node starts. The proxy is a real CONNECT server
// and the target a real local TLS server, reachable only through that proxy
// (the host name does not resolve).
import assert from "node:assert/strict";
import { execFileSync, spawn } from "node:child_process";
import { mkdtempSync, readFileSync, rmSync } from "node:fs";
import http from "node:http";
import https from "node:https";
import net from "node:net";
import { tmpdir } from "node:os";
import path from "node:path";
import { fileURLToPath } from "node:url";
import test from "node:test";
import zlib from "node:zlib";

const module = fileURLToPath(new URL("../scripts/internal/remote-sync.mjs", import.meta.url));
const HOST = "sync.proxy-fixture.test";

function makeCertificate(directory) {
  const key = path.join(directory, "key.pem");
  const cert = path.join(directory, "cert.pem");
  execFileSync("openssl", ["req", "-x509", "-newkey", "rsa:2048", "-nodes", "-keyout", key, "-out", cert,
    "-days", "2", "-subj", `/CN=${HOST}`, "-addext", `subjectAltName=DNS:${HOST}`], { stdio: "ignore" });
  return { key: readFileSync(key), cert: readFileSync(cert), certPath: cert };
}

async function listen(server) {
  await new Promise((resolve) => server.listen(0, "127.0.0.1", resolve));
  return server.address().port;
}

function connectProxy(targetPort, { refuse = 0, auth = null } = {}) {
  const connects = [];
  const proxy = http.createServer((_req, res) => { res.writeHead(405).end(); });
  proxy.on("connect", (req, client, head) => {
    connects.push(req.url);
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
  return { proxy, connects };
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

function runChild(url, env) {
  return new Promise((resolve, reject) => {
    const child = spawn(process.execPath, ["--input-type=module", "-e", CHILD], {
      env: { PATH: process.env.PATH, NODE_USE_ENV_PROXY: "1", FIXTURE_URL: url, ...env }, stdio: ["ignore", "pipe", "pipe"],
    });
    let out = ""; let err = "";
    child.stdout.on("data", (c) => { out += c; });
    child.stderr.on("data", (c) => { err += c; });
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
  const { proxy, connects } = connectProxy(targetPort, { refuse, auth });
  const proxyPort = await listen(proxy);
  t.after(() => { target.closeAllConnections(); target.close(); proxy.closeAllConnections(); proxy.close(); });
  const env = { HTTPS_PROXY: `http://${userinfo}127.0.0.1:${proxyPort}`, NODE_EXTRA_CA_CERTS: certPath };
  return { env, seen, connects, url: `https://${HOST}:${targetPort}/v1/health` };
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
  assert.match(result.text, /proxy answered 403\) \(ERR_PROXY_TUNNEL\)$/u);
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
    assert.equal(proxyFor(target), null, "only http and https proxies are used");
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
