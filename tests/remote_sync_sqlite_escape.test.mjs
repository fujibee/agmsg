// The sqlite3 escape probe, asked once per engine process for every driver it starts.
import { isolateTerminalEnv } from "./fixture-env.mjs";
isolateTerminalEnv();

import assert from "node:assert/strict";
import test from "node:test";
import { spawnSync } from "node:child_process";
import { fileURLToPath } from "node:url";
import { sqliteEscapeAnswer } from "../scripts/internal/remote-sync.mjs";

// The engine asks once whether the drivers' sqlite3 takes `-escape off`, through bash with the
// drivers' environment, and hands the answer to every driver it starts.
test("the escape answer comes from one probe through bash; a given answer is kept; a probe that cannot run gives none", () => {
  const calls = [];
  const fake = (result) => (command, args, options) => { calls.push([command, args, options.env]); return result; };
  const env = { PATH: "/usr/bin" };
  assert.equal(sqliteEscapeAnswer(fake({ status: 0 }), env), "on");
  assert.deepEqual(calls[0].slice(0, 2), ["bash", ["-c", 'sqlite3 -escape off :memory: "SELECT 1;"']]);
  assert.equal(calls[0][2], env);
  assert.equal(sqliteEscapeAnswer(fake({ status: 1 }), env), "off");
  assert.equal(sqliteEscapeAnswer(fake({ error: new Error("ENOENT") }), env), null);
  assert.equal(sqliteEscapeAnswer(fake({ status: null, signal: "SIGTERM" }), env), null);
  calls.length = 0;
  assert.equal(sqliteEscapeAnswer(fake({ status: 1 }), { AGMSG_INTERNAL_SQLITE_ESCAPE: "on" }), "on");
  assert.equal(sqliteEscapeAnswer(fake({ status: 0 }), { AGMSG_INTERNAL_SQLITE_ESCAPE: "off" }), "off");
  assert.equal(calls.length, 0);
});

test("the real probe agrees with the one storage.sh makes in a driver", () => {
  const environment = { ...process.env };
  delete environment.AGMSG_INTERNAL_SQLITE_ESCAPE;
  const answer = sqliteEscapeAnswer(undefined, environment);
  const storage = fileURLToPath(new URL("../scripts/lib/storage.sh", import.meta.url));
  const shell = spawnSync("bash", ["-c", 'source "$1" >/dev/null 2>&1; _agmsg_escape_flag >/dev/null; printf "[%s]" "$_AGMSG_ESCAPE_FLAG"', "probe", storage],
    { env: environment, encoding: "utf8" });
  assert.equal(shell.status, 0);
  assert.equal(answer, shell.stdout === "[-escape off]" ? "on" : "off");
});

test("the probe runs with the drivers' stripped environment: no secret reaches it, and PATH does", () => {
  const sentinels = { AGMSG_SYNC_TOKEN: "sentinel-token", AGMSG_SYNC_CONNECTION_DIR: "/sentinel/connection",
    AGMSG_SYNC_TRUST_DIR: "/sentinel/trust", AGMSG_AGE_IDENTITY: "sentinel-age",
    AGMSG_SYNC_AGE_IDENTITY_FILE: "/sentinel/age-file" };
  const saved = Object.fromEntries(Object.keys(sentinels).map((key) => [key, process.env[key]]));
  const savedHint = process.env.AGMSG_INTERNAL_SQLITE_ESCAPE;
  let seen;
  try {
    Object.assign(process.env, sentinels);
    delete process.env.AGMSG_INTERNAL_SQLITE_ESCAPE;
    assert.equal(sqliteEscapeAnswer((command, args, options) => { seen = { ...options.env }; return { status: 0 }; }), "on");
  } finally {
    for (const [key, value] of Object.entries(saved)) {
      if (value === undefined) delete process.env[key]; else process.env[key] = value;
    }
    if (savedHint === undefined) delete process.env.AGMSG_INTERNAL_SQLITE_ESCAPE;
    else process.env.AGMSG_INTERNAL_SQLITE_ESCAPE = savedHint;
  }
  for (const key of Object.keys(sentinels)) assert.equal(seen[key], undefined, `${key} reached the probe`);
  assert.equal(JSON.stringify(seen).includes("sentinel"), false);
  assert.equal(seen.PATH, process.env.PATH);
});
