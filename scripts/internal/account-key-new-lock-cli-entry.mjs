// The only caller of account-key-new-lock-cli.mjs's main() -- remote.sh invokes THIS file
// (`node account-key-new-lock-cli-entry.mjs ...`), never the module directly. Nothing else
// imports this file, so there is nothing to guard against: an earlier "run only when executed
// directly" check inside the module itself compared import.meta.url (Node resolves symlinks)
// against argv[1] (Node does not), which silently did nothing -- exit 0, no output -- on any
// install reached through a linked directory (a linked skills directory, a Homebrew-style
// layout). Splitting the entry point out removes the comparison instead of trying to get it
// right.
import { main } from "./account-key-new-lock-cli.mjs";

main();
