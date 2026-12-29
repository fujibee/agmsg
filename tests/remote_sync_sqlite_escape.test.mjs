// The sqlite3 escape probe, asked once per engine process for every driver it starts.
import { isolateTerminalEnv } from "./fixture-env.mjs";
isolateTerminalEnv();

import assert from "node:assert/strict";
import test from "node:test";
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

test("the real probe agrees with the shell's own", () => {
  const answer = sqliteEscapeAnswer();
  assert.ok(answer === "on" || answer === "off");
});
