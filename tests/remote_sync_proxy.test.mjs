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

function connectProxy(targetPort, { refuse = 0 } = {}) {
  const connects = [];
  const proxy = http.createServer((_req, res) => { res.writeHead(405).end(); });
  proxy.on("connect", (req, client, head) => {
    connects.push(req.url);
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
try {
  const response = await requestIdentity(process.env.FIXTURE_URL, { headers: { "X-Fixture": "kept" } });
  console.log(JSON.stringify({ status: response.status, body: await response.text() }));
} catch (error) {
  console.log(JSON.stringify({ error: error.message, code: error.code ?? null, text: failureText(error) }));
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

async function fixture(t, { refuse = 0 } = {}) {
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
  const { proxy, connects } = connectProxy(targetPort, { refuse });
  const proxyPort = await listen(proxy);
  t.after(() => { target.closeAllConnections(); target.close(); proxy.closeAllConnections(); proxy.close(); });
  const env = { HTTPS_PROXY: `http://127.0.0.1:${proxyPort}`, NODE_EXTRA_CA_CERTS: certPath };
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
