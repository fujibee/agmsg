import assert from "node:assert/strict";
import test from "node:test";
import { resolveBash } from "../scripts/internal/git-bash.mjs";

test("Windows uses the absolute Git Bash path even when System32 comes first", () => {
  const git = "C:\\Program Files\\Git";
  const files = new Set([
    "C:\\Windows\\System32\\bash.exe",
    git + "\\bin\\bash.exe", git + "\\cmd\\git.exe",
  ]);
  assert.equal(resolveBash({
    platform: "win32", env: { Path: "C:\\Windows\\System32;" + git + "\\cmd" },
    exists: name => files.has(name),
  }), git + "\\bin\\bash.exe");
});

test("Windows does not fall back to WSL or a relative PATH entry", () => {
  assert.throws(() => resolveBash({
    platform: "win32", env: { PATH: ".;C:\\Windows\\System32" },
    exists: () => true,
  }), /Git Bash was not found/);
});

test("Unix keeps the existing command lookup", () => {
  for (const platform of ["linux", "darwin"]) {
    assert.equal(resolveBash({ platform, exists: () => { throw new Error("unexpected probe"); } }), "bash");
  }
});

test("Windows prefers GIT_BASH, then AGMSG_BASH", () => {
  const first = "D:\\tools\\bin\\bash.exe";
  const second = "E:\\tools\\bin\\bash.exe";
  const env = { GIT_BASH: "/d/tools/bin/bash.exe", AGMSG_BASH: second };
  assert.equal(resolveBash({ platform: "win32", env, exists: name => [first, second].includes(name) }), first);
  assert.equal(resolveBash({ platform: "win32", env, exists: name => name === second }), second);
});

test("Windows falls back to the first usable absolute PATH Bash", () => {
  const path = "C:\\Windows\\System32;C:\\Users\\demo\\AppData\\Local\\Microsoft\\WindowsApps;D:\\msys64\\usr\\bin;E:\\portable\\bin";
  const files = new Set(path.split(";").map(dir => dir + "\\bash.exe"));
  assert.equal(resolveBash({ platform: "win32", env: { Path: path }, exists: name => files.has(name) }), "D:\\msys64\\usr\\bin\\bash.exe");
});
