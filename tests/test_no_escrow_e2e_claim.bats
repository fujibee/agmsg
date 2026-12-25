#!/usr/bin/env bats

# A team whose server keeps a wrapped copy of its key (key escrow) is encrypted,
# but the server's operator can open that copy, so it is not end-to-end encrypted.
# Only a team that keeps its own key (--e2ee) is. User-facing text must never call
# an escrowed team end-to-end encrypted: that claim once made a user believe their
# own escrowed team was end-to-end.
#
# The check works sentence by sentence: a sentence that names the server's copy of
# the key (escrow, wrapped copy) and also says end-to-end fails, unless it says the
# team is NOT end-to-end ("not end-to-end", "never call|answer ... end-to-end") or the
# words name the own-key path itself ("end-to-end ... with a hand-carried key",
# "the end-to-end path (the team keeps its own key ...").

load test_helper

# The user-facing text: the skill (rendered and its base) and the remote setup
# guide, read as prose (sentences may wrap across lines).
_public_docs() {
  local root="$BATS_TEST_DIRNAME/.."
  cat "$root/SKILL.md" "$root/scripts/skill-base.md" "$root/docs/remote-setup.md"
}

# The lines remote.sh and key.sh print, each its own text.
_printed_lines() {
  local root="$BATS_TEST_DIRNAME/.."
  grep -h -E '^\s*(echo|printf)\b' "$root/scripts/remote.sh" "$root/scripts/key.sh"
}

# Prints each offending sentence. --lines keeps every input line separate.
_escrow_e2e_sentences() {
  if [ "${1:-}" = --lines ]; then cat; else tr '\n' ' '; fi | sed -E 's/([.;!?]) +/\1\n/g' |
    grep -i -E 'escrow|wrapped copy|copy of the (team )?key' |
    grep -i -E 'end[- ]to[- ]end' |
    grep -v -i -E 'not end[- ]to[- ]end|never (call|answer) [^.]* end[- ]to[- ]end|end[- ]to[- ]end (encryption )?(path )?(with a hand-carried key|[(]the team keeps its own key)' || true
}

@test "no-escrow-e2e-claim: no user-facing sentence calls an escrowed team end-to-end" {
  local hits
  hits="$(_public_docs | _escrow_e2e_sentences; _printed_lines | _escrow_e2e_sentences --lines)"
  [ -z "$hits" ] || { printf 'escrowed team called end-to-end:\n%s\n' "$hits" >&2; return 1; }
}

@test "no-escrow-e2e-claim: the check catches the old wording" {
  local hits
  hits="$(printf '%s\n' 'A server that keeps a wrapped copy of the team key (key escrow) makes a new team end-to-end encrypted by default; a server without that offers plain sync.' | _escrow_e2e_sentences)"
  [ -n "$hits" ]
}

@test "no-escrow-e2e-claim: a sentence saying escrow is not end-to-end passes" {
  local hits
  hits="$(printf '%s\n' 'The server keeps a wrapped copy, so this is not end-to-end encryption.' | _escrow_e2e_sentences)"
  [ -z "$hits" ]
}

@test "no-escrow-e2e-claim: naming --e2ee in the same sentence does not excuse the claim" {
  local hits
  hits="$(printf '%s\n' 'Escrowed teams are end-to-end, like --e2ee ones with their own key.' | _escrow_e2e_sentences)"
  [ -n "$hits" ]
}
