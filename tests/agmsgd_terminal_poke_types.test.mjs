import assert from 'node:assert/strict';
import { mkdirSync, mkdtempSync, readFileSync, rmSync, writeFileSync } from 'node:fs';
import os from 'node:os';
import path from 'node:path';
import test from 'node:test';

import {
  hasVerifiedInputBox,
  isHookWoken,
  pokeDeliveryEnabled,
  pokeNudgeText,
  typeConfGet,
  clearTypeConfCacheForTests,
} from '../scripts/daemon/channels/terminal-poke-types.mjs';

function temporaryDirectory(t) {
  const dir = mkdtempSync(path.join(os.tmpdir(), 'agmsgd-terminal-poke-types-'));
  t.after(() => rmSync(dir, { recursive: true, force: true }));
  return dir;
}

function writeTypeConf(root, type, text) {
  const dir = path.join(root, 'scripts', 'drivers', 'types', type);
  mkdirSync(dir, { recursive: true });
  writeFileSync(path.join(dir, 'type.conf'), text);
}

test.beforeEach(() => clearTypeConfCacheForTests());

test('a missing type.conf defaults poke delivery to on', (t) => {
  const root = temporaryDirectory(t);
  assert.equal(pokeDeliveryEnabled(root, 'nosuchtype'), true);
});

test('poke_delivery=no turns a type off', (t) => {
  const root = temporaryDirectory(t);
  writeTypeConf(root, 'gemini', 'poke_delivery=no\n');
  assert.equal(pokeDeliveryEnabled(root, 'gemini'), false);
});

test('poke_delivery set to anything else stays on', (t) => {
  const root = temporaryDirectory(t);
  writeTypeConf(root, 'gemini', 'poke_delivery=yes\n');
  assert.equal(pokeDeliveryEnabled(root, 'gemini'), true);
});

test('default nudge text uses the type\'s cmd_prefix and the given command name', (t) => {
  const root = temporaryDirectory(t);
  writeTypeConf(root, 'antigravity', 'cmd_prefix=$\n');
  assert.equal(
    pokeNudgeText(root, 'antigravity', 'agmsg'),
    'agmsg: you have new messages. Run $agmsg to check your inbox.',
  );
});

test('a cmd_prefix-less type defaults the nudge text prefix to /', (t) => {
  const root = temporaryDirectory(t);
  assert.equal(
    pokeNudgeText(root, 'unknown', 'agmsg'),
    'agmsg: you have new messages. Run /agmsg to check your inbox.',
  );
});

test('poke_nudge overrides the default text entirely', (t) => {
  const root = temporaryDirectory(t);
  writeTypeConf(root, 'gemini', 'poke_nudge=check your messages now\n');
  assert.equal(pokeNudgeText(root, 'gemini', 'agmsg'), 'check your messages now');
});

test('a quoted value has its surrounding quotes stripped, same as the shell reader', (t) => {
  const root = temporaryDirectory(t);
  writeTypeConf(root, 'gemini', 'poke_nudge="go check inbox"\n');
  assert.equal(typeConfGet(root, 'gemini', 'poke_nudge'), 'go check inbox');
});

test('a comment line and blank lines are ignored', (t) => {
  const root = temporaryDirectory(t);
  writeTypeConf(root, 'gemini', '# a comment\n\npoke_delivery=no\n');
  assert.equal(pokeDeliveryEnabled(root, 'gemini'), false);
});

test('a type with no input_prompt_marker has no verified input box (scope decision, 2026-11-14)', (t) => {
  const root = temporaryDirectory(t);
  writeTypeConf(root, 'gemini', 'cli=gemini\n');
  assert.equal(hasVerifiedInputBox(root, 'gemini'), false);
});

test('a type with input_prompt_marker set has a verified input box', (t) => {
  const root = temporaryDirectory(t);
  writeTypeConf(root, 'antigravity', 'input_prompt_marker=>\n');
  assert.equal(hasVerifiedInputBox(root, 'antigravity'), true);
});

test('a missing type.conf has no verified input box (safe default: no nudge, not a guess)', (t) => {
  const root = temporaryDirectory(t);
  assert.equal(hasVerifiedInputBox(root, 'nosuchtype'), false);
});

test('wake=hook marks a hook-woken type; muse ships it and a poke type does not', (t) => {
  const root = temporaryDirectory(t);
  writeTypeConf(root, 'muse', 'wake=hook\n');
  writeTypeConf(root, 'gemini', 'poke_delivery=yes\n');
  assert.equal(isHookWoken(root, 'muse'), true);
  assert.equal(isHookWoken(root, 'gemini'), false);
  const shipped = readFileSync(path.join(import.meta.dirname, '..', 'scripts', 'drivers', 'types', 'muse', 'type.conf'), 'utf8');
  assert.match(shipped, /^wake=hook$/m);
});

test('hook-woken is decided per install from the recorded terminal; a pokeable terminal keeps poke', (t) => {
  const root = temporaryDirectory(t);
  for (const name of ['grokbot', 'dots', 'muse']) {
    const dir = path.join(root, 'scripts', 'drivers', 'terminals', name);
    mkdirSync(dir, { recursive: true });
    writeFileSync(path.join(dir, 'terminal.conf'), 'host=1\nwake=hook\n');
  }
  mkdirSync(path.join(root, 'scripts', 'drivers', 'terminals', 'tmux'), { recursive: true });
  writeFileSync(path.join(root, 'scripts', 'drivers', 'terminals', 'tmux', 'terminal.conf'), 'name=tmux\n');
  writeTypeConf(root, 'grok-build', 'name=grok-build\n');
  mkdirSync(path.join(root, 'run'), { recursive: true });
  writeFileSync(path.join(root, 'run', 'install-terminal'), 'grokbot\n');
  assert.equal(isHookWoken(root, 'grok-build'), true);
  writeFileSync(path.join(root, 'run', 'install-terminal'), 'tmux\n');
  assert.equal(isHookWoken(root, 'grok-build'), false);
  for (const name of ['grokbot', 'dots', 'muse']) {
    const conf = readFileSync(path.join(import.meta.dirname, '..', 'scripts', 'drivers', 'terminals', name, 'terminal.conf'), 'utf8');
    assert.match(conf, /^wake=hook$/m, name);
  }
});
