// The only caller of account-key-new-lock-cli.mjs's main() -- remote.sh invokes THIS file
// (`node account-key-new-lock-cli-entry.mjs ...`), never the module directly. Nothing else
// imports this file, so there is nothing to guard against: an earlier "run only when executed
// directly" check inside the module itself compared import.meta.url (Node resolves symlinks)
// against argv[1] (Node does not), which silently did nothing -- exit 0, no output -- on any
// install reached through a linked directory (a linked skills directory, a Homebrew-style
// layout). Splitting the entry point out removes the comparison instead of trying to get it
// right.
import { main } from "./account-key-new-lock-cli.mjs";

// win-test measured this hang directly: after confirmFromTty resolves and the command has
// already printed its result, node does not exit on its own -- a live console fd never reaches
// EOF, so whatever reads it (readline's stream, or a lower-level async read still in flight on
// node's own threadpool) can keep the process alive long after there is nothing left for this
// command to do. Closing the handle (done in confirmFromTty's own cleanup) is not enough of a
// guarantee by itself -- an in-flight blocking read already handed to the threadpool cannot be
// cancelled from here -- so this calls process.exit() explicitly once main() is done, which ends
// the process regardless of what is still open.
main().then(
  () => process.exit(process.exitCode ?? 0),
  (error) => {
    process.stderr.write(`agmsg: ${error?.message ?? error}\n`);
    process.exit(1);
  },
);
