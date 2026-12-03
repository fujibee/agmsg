// age-keygen for a machine that has no age-keygen program: the same two uses agmsg makes of it,
// through the vendored age (see age-lib.mjs).
//
//   age-tool.mjs keygen [-o FILE]   make an identity. With -o it is written to FILE (0600, never
//                                   over an existing file) and "Public key: age1..." goes to
//                                   stderr, as age-keygen does; without -o it goes to stdout.
//   age-tool.mjs keygen -y [FILE]   print the recipient of the identity in FILE (stdin when no
//                                   FILE is given).
//
// Exit 0 on success; on failure one stated line on stderr and exit 1.

import { readFileSync, writeFileSync } from "node:fs";
import { identityFileText, jsGenerateIdentity, jsRecipientOf } from "./age-lib.mjs";

function fail(message) {
  process.stderr.write(`agmsg: ${message}\n`);
  process.exit(1);
}

const [command, ...rest] = process.argv.slice(2);
if (command !== "keygen") fail("age-tool: usage: age-tool.mjs keygen [-o FILE | -y [FILE]]");

let out = null;
let derive = false;
let file = null;
for (let i = 0; i < rest.length; i += 1) {
  if (rest[i] === "-o") { out = rest[i + 1]; i += 1; if (!out) fail("age-tool: -o needs a file name"); }
  else if (rest[i] === "-y") derive = true;
  else if (!rest[i].startsWith("-") && derive && file === null) file = rest[i];
  else fail(`age-tool: unknown argument ${rest[i]}`);
}

try {
  if (derive) {
    const text = file ? readFileSync(file, "utf8") : readFileSync(0, "utf8");
    process.stdout.write(`${await jsRecipientOf(text)}\n`);
  } else {
    const { identity, recipient } = await jsGenerateIdentity();
    const text = identityFileText(identity, recipient);
    if (out) {
      try { writeFileSync(out, text, { mode: 0o600, flag: "wx" }); } catch (error) {
        fail(error?.code === "EEXIST" ? `refusing to overwrite ${out}` : `could not write ${out}: ${error?.code ?? error}`);
      }
      process.stderr.write(`Public key: ${recipient}\n`);
    } else process.stdout.write(text);
  }
} catch (error) {
  fail(String(error?.message ?? error));
}
