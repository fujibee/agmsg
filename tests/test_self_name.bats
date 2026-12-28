#!/usr/bin/env bats
#
# Self-naming on action (scripts/lib/self-name.sh): a seat that sends or reads
# names its own pane if it is not named, from its environment, at the cost of
# one file read in the common case. Pinned here, each with a control the other
# way, and every terminal call counted through a fake that logs its argv:
#
#   - mark present and matching       -> the terminal is not called at all
#   - mark present, pane differs       -> named again, mark rewritten
#   - mark present, server restarted   -> named again (the epoch changed)
#   - mark present, name gone, nothing else changed -> NOT seen (blind spot,
#                                         pinned as such)
#   - no mark                          -> named once, mark written
#   - another seat in the same pane    -> NOT taken while the first seat's record
#                                         claims it (#1114 placement guard, kept
#                                         alongside #1112; was "names it for itself"
#                                         and returns to that only if the guard goes)
#   - order independence: a boot path first, then the action; the action
#     first, then a boot path -- same key, one terminal call in total
#   - herdr identifies its pane from HERDR_PANE_ID with no session id
#   - the action commands (send / inbox) run the hook, and a failure
#     to name never fails the command

setup() {
  load 'test_helper'
  setup_test_env
  export SKILL_DIR="$TEST_SKILL_DIR"
  export RUN_DIR="$SKILL_DIR/run"
  mkdir -p "$RUN_DIR"
  export AGMSG_AGENT_PID=""
  FAKEBIN="$BATS_TEST_TMPDIR/bin"; mkdir -p "$FAKEBIN"
  ARGV_LOG="$BATS_TEST_TMPDIR/argv.log"; : > "$ARGV_LOG"
  export FAKEBIN ARGV_LOG
  # #1137's project/type auto-detect (self-name.sh) calls agmsg_detect_cli_type,
  # which walks up to 10 ancestor processes and shells out to a real `ps` at
  # EVERY level (compat_get_comm and compat_get_ppid, scripts/lib/compat.sh) --
  # up to ~40 forks per call. None of bats' own ancestors match a known CLI
  # type, so the walk always runs the full 10 levels. compat.sh is re-sourced
  # fresh inside self-name.sh on every slow-half call with no re-source guard,
  # so a bash-function override of compat_get_ppid/compat_get_comm would not
  # stick past the first call; stand a fake `ps` in front of the real one
  # instead, for exactly the two invocation shapes compat_get_* uses. Both
  # return nothing, so the walk's own loop condition (a non-empty next pid)
  # ends it after one hop -- the same as a real, unmatched ancestor chain
  # falling through to detect-cli-type.sh's documented "claude-code" default,
  # just without the other nine forks per call. What is under test here is
  # naming behaviour, not which real process happens to be bats' grandparent,
  # so this does not change what any assertion in this file checks: #1137's
  # tests still see project/type resolve non-empty, from the same default.
  _real_ps="$(command -v ps)"
  cat > "$FAKEBIN/ps" <<EOF
#!/usr/bin/env bash
case "\${1:-} \${2:-} \${3:-}" in
  '-o ppid= -p'|'-o comm= -p') exit 0 ;;
esac
exec "$_real_ps" "\$@"
EOF
  chmod +x "$FAKEBIN/ps"
  # No terminal by default: each test sets the environment it wants.
  unset TMUX TMUX_PANE HERDR_ENV HERDR_PANE_ID HERDR_SOCKET_PATH
  # This file's whole subject is the naming primitive itself, against fakes
  # on $FAKEBIN -- never a real terminal -- so it opts back into the
  # primitive's own default (on) rather than the harness's #1095 off
  # (test_helper.bash). Individual tests below still set AGMSG_SELF_NAME=off
  # locally to test the switch itself; that local set overrides this.
  unset AGMSG_SELF_NAME
  # shellcheck disable=SC1090
  source "$SKILL_DIR/scripts/lib/self-name.sh"
}
teardown() {
  _dest_reap_holder
  teardown_test_env
}

# The fakes below REMEMBER the label they are told to set, because #1130 makes
# the fast half read it back: a fake that accepts a name and then answers
# nothing when asked models a terminal that forgets, which is a different
# terminal from the one under test. Only the one format that asks for the label
# is answered; anything else stays silent, as before.
_install_fake_tmux() {
  export FAKE_TMUX_STATE="$FAKEBIN/tmux.labels"; : > "$FAKE_TMUX_STATE"
  cat > "$FAKEBIN/tmux" <<EOF
#!/usr/bin/env bash
{ printf 'tmux'; for a in "\$@"; do printf ' [%s]' "\$a"; done; printf '\n'; } >> "$ARGV_LOG"
state='$FAKE_TMUX_STATE'
args=("\$@"); [ "\${args[0]}" = -S ] && args=("\${args[@]:2}")
case "\${args[0]}" in
  set-option)
    if [ "\${args[4]}" = '@agmsg_agent' ]; then
      grep -v "^\${args[3]}	" "\$state" > "\$state.n" 2>/dev/null || : > "\$state.n"
      printf '%s\t%s\n' "\${args[3]}" "\${args[5]}" >> "\$state.n"; mv "\$state.n" "\$state"
    fi ;;
  display-message)
    if [ "\${args[4]}" = '#{pane_id}|#{@agmsg_agent}' ]; then
      printf '%s|%s\n' "\${args[3]}" "\$(awk -F'\t' -v p="\${args[3]}" '\$1 == p { print \$2 }' "\$state" 2>/dev/null)"
    fi ;;
esac
exit 0
EOF
  chmod +x "$FAKEBIN/tmux"
  export PATH="$FAKEBIN:$PATH"
}

# Clear the label the fake remembers for <pane>, touching neither the pane nor
# the server -- the state a hand rename leaves.
_clear_fake_label() {   # <pane>
  grep -v "^$1	" "$FAKE_TMUX_STATE" > "$FAKE_TMUX_STATE.n" 2>/dev/null || : > "$FAKE_TMUX_STATE.n"
  mv "$FAKE_TMUX_STATE.n" "$FAKE_TMUX_STATE"
}

_install_fake_herdr() {
  export FAKE_HERDR_STATE="$FAKEBIN/herdr.labels"; : > "$FAKE_HERDR_STATE"
  cat > "$FAKEBIN/herdr" <<EOF
#!/usr/bin/env bash
{ printf 'herdr'; for a in "\$@"; do printf ' [%s]' "\$a"; done; printf '\n'; } >> "$ARGV_LOG"
state='$FAKE_HERDR_STATE'
if [ "\$1" = agent ] && [ "\$2" = list ]; then
  printf '{"id":"1","result":{"type":"list","agents":[]}}\n'
elif [ "\$1" = agent ] && [ "\$2" = get ]; then
  # This fixture exercises naming marks with an initially unnamed agent.
  printf '{"result":{"agent":{"pane_id":"%s"}}}\n' "\$3"
elif [ "\$1" = pane ] && [ "\$2" = rename ]; then
  grep -v "^\$3	" "\$state" > "\$state.n" 2>/dev/null || : > "\$state.n"
  printf '%s\t%s\n' "\$3" "\$4" >> "\$state.n"; mv "\$state.n" "\$state"
elif [ "\$1" = pane ] && [ "\$2" = list ]; then
  rows=""
  while IFS=\$'\t' read -r pid lbl; do
    [ -n "\$pid" ] || continue
    [ -n "\$rows" ] && rows="\$rows,"
    rows="\$rows{\"pane_id\":\"\$pid\",\"label\":\"\$lbl\"}"
  done < "\$state"
  printf '{"id":"1","result":{"panes":[%s]}}\n' "\$rows"
elif [ "\$1" = pane ] && [ "\$2" = get ]; then
  lbl="\$(awk -F'\t' -v p="\$3" '\$1 == p { print \$2 }' "\$state" 2>/dev/null)"
  if [ -n "\$lbl" ]; then
    printf '{"result":{"pane":{"agent_status":"idle","label":"%s","terminal_title":"t"}}}\n' "\$lbl"
  else
    printf '{"result":{"pane":{"agent_status":"idle","terminal_title":"t"}}}\n'
  fi
fi
exit 0
EOF
  chmod +x "$FAKEBIN/herdr"
  export PATH="$FAKEBIN:$PATH"
}

_under_tmux() {   # <socket> <pid> <pane>
  export TMUX="$1,$2,0" TMUX_PANE="$3"
}

_under_herdr() {  # <pane> [<socket file>]
  local sock="${2:-$BATS_TEST_TMPDIR/herdr.sock}"
  [ -e "$sock" ] || : > "$sock"
  export HERDR_ENV=1 HERDR_PANE_ID="$1" HERDR_SOCKET_PATH="$sock"
}

_terminal_calls() { grep -c . "$ARGV_LOG"; }
# The tmux driver addresses the pane's server first (`tmux -S <socket> ...`),
# so the naming call is not at the start of the line.
_name_calls() { grep -cE '\[set-option\] \[-p\]|^herdr \[agent\] \[rename\]' "$ARGV_LOG"; }
# join the fixture seats with NO terminal in the environment, so the join
# path (which names too) leaves no mark and the action under test is the
# first thing that names.
_join_unnamed() {   # <team> <agent>
  env -u TMUX -u TMUX_PANE -u HERDR_ENV -u HERDR_PANE_ID -u HERDR_SOCKET_PATH \
    bash "$SKILL_DIR/scripts/join.sh" "$1" "$2" claude-code /tmp/p >/dev/null
}

_mark() {   # <team> <agent> -> "ref<TAB>epoch" or empty
  # shellcheck disable=SC1090
  source "$SKILL_DIR/scripts/lib/role-session.sh"
  agmsg_role_session_named "$1" "$2"
}

# The placement record's pane ref (its first field), or empty. This is the half
# peek/poke/despawn/team/--fix resolve through -- the half #1109 was missing.
_placement() {   # <team> <agent> -> "<terminal>:<id>" or empty
  # shellcheck disable=SC1090
  source "$SKILL_DIR/scripts/lib/actas-lock.sh"
  local rec r
  rec="$(agmsg_spawn_path "$1" "$2")" || return 0
  [ -f "$rec" ] || return 0
  IFS=$'\t' read -r r _ < "$rec" || return 0
  printf '%s' "$r"
}

# --- the three directions, tmux -----------------------------------------------------

@test "no mark: the first action names the pane once and leaves a mark with the pane and the server pid" {
  _install_fake_tmux; _under_tmux /tmp/s 4242 %3
  agmsg_self_name_on_action team alice
  [ "$(_name_calls)" -eq 1 ]
  # Addressed to the pane's OWN server (the socket from $TMUX), not to whatever
  # `tmux` would pick by default.
  grep -q 'tmux \[-S\] \[/tmp/s\] \[set-option\] \[-p\] \[-t\] \[%3\] \[@agmsg_agent\] \[team:alice\]' "$ARGV_LOG"
  [ "$(_mark team alice)" = $'tmux:/tmp/s:%3\tpid=4242' ]
}

@test "mark present and matching: the action READS the pane and writes nothing (#1130)" {
  # The invariant changed with #1130, and the change is the point: the fast half
  # no longer decides from the environment alone, because a seat whose
  # environment is somebody else's pane has a mark and a record that agree with
  # it and short-circuits forever. It asks the pane which label it carries.
  #
  # "No calls at all" is therefore gone. What must still hold -- what the old
  # assertion was protecting -- is that a settled seat does no WORK: it does not
  # relabel, rekey or rewrite anything, and it does not go listing panes.
  _join_unnamed team alice   # registered, so #1391's type-resolution refuses nothing here
  _install_fake_tmux; _under_tmux /tmp/s 4242 %3
  agmsg_self_name_on_action team alice
  : > "$ARGV_LOG"
  agmsg_self_name_on_action team alice
  agmsg_self_name_on_action team alice
  [ "$(_name_calls)" -eq 0 ]
  [ "$(grep -c '\[display-message\]' "$ARGV_LOG")" -eq 2 ]
  refute grep -q '\[list-panes\]' "$ARGV_LOG"
  [ "$(_terminal_calls)" -eq 2 ]
}

@test "mark present, but I am in another pane: named again, and the mark follows" {
  _install_fake_tmux; _under_tmux /tmp/s 4242 %3
  agmsg_self_name_on_action team alice
  : > "$ARGV_LOG"
  _under_tmux /tmp/s 4242 %7
  agmsg_self_name_on_action team alice
  [ "$(_name_calls)" -eq 1 ]
  grep -q '\[-t\] \[%7\]' "$ARGV_LOG"
  [ "$(_mark team alice)" = $'tmux:/tmp/s:%7\tpid=4242' ]
}

@test "mark present, same pane, but the tmux server restarted: named again (the pid in \$TMUX changed)" {
  # The case where the pane reference survives unchanged and the name did not.
  _install_fake_tmux; _under_tmux /tmp/s 4242 %3
  agmsg_self_name_on_action team alice
  : > "$ARGV_LOG"
  _under_tmux /tmp/s 5151 %3
  agmsg_self_name_on_action team alice
  [ "$(_name_calls)" -eq 1 ]
  [ "$(_mark team alice)" = $'tmux:/tmp/s:%3\tpid=5151' ]
}

@test "the name removed while pane and server are unchanged IS seen now (#1130)" {
  # This was the documented blind spot. Nothing in the ENVIRONMENT changes when
  # a label is cleared by hand, so a fast half that read only the environment
  # could not know, and the case was left to `team --fix` / `rename`. The #1130
  # read closes it for free: the pane is asked, and the pane says it carries no
  # agmsg label.
  _join_unnamed team alice   # registered, so #1391's type-resolution refuses nothing here
  _install_fake_tmux; _under_tmux /tmp/s 4242 %3
  agmsg_self_name_on_action team alice
  [ "$(_name_calls)" -eq 1 ]
  : > "$ARGV_LOG"

  # Settled: nothing to do.
  agmsg_self_name_on_action team alice
  [ "$(_name_calls)" -eq 0 ]

  # Someone clears the label by hand. The pane and the server are untouched, so
  # the mark still matches, and so does the record.
  _clear_fake_label %3
  [ "$(_mark team alice)" = $'tmux:/tmp/s:%3\tpid=4242' ]
  [ "$(_placement team alice)" = 'tmux:/tmp/s:%3' ]
  : > "$ARGV_LOG"

  agmsg_self_name_on_action team alice
  [ "$(_name_calls)" -eq 1 ]
  grep -q '\[-t\] \[%3\] \[@agmsg_agent\] \[team:alice\]' "$ARGV_LOG"
  # And the documentation no longer claims otherwise.
  refute grep -q 'BLIND SPOT, stated rather than papered over' "$SKILL_DIR/scripts/lib/self-name.sh"
}

@test "another seat in the same pane does NOT take it while the first seat's record claims it (#1114 placement guard)" {
  # Before the #1114 guard this test read "names it for itself": the second
  # seat relabeled the pane and marked itself there. Under the guard a pane
  # another seat's record claims is neither named, marked, nor recorded -- that
  # is the shape that stops co-located codex seats taking each other's pane, and
  # a second role acting from the SAME pane is indistinguishable from it. The
  # message says who holds the pane and how to release it (drop or despawn).
  # The guard is kept alongside #1112's label-first resolution; this test goes
  # only if the guard does, as a separate decision, and the old one returns.
  _join_unnamed team alice   # registered, so #1391's type-resolution refuses nothing here
  _install_fake_tmux; _under_tmux /tmp/s 4242 %3
  agmsg_self_name_on_action team alice
  [ "$(_placement team alice)" = 'tmux:/tmp/s:%3' ]
  : > "$ARGV_LOG"
  run agmsg_self_name_on_action team bob
  [ "$status" -eq 0 ]
  [ "$(_name_calls)" -eq 0 ]
  refute grep -q '\[team:bob\]' "$ARGV_LOG"
  [ -z "$(_mark team bob)" ]
  [ -z "$(_placement team bob)" ]
  # The claimant is named by whatever id/path scheme this pair currently
  # resolves through (legacy team__agent or, once registered like this
  # fixture now is via _join_unnamed, an id-keyed UUID pair) -- not this
  # test's concern, so it checks the message says SOMEONE already holds it
  # and how to release them, not which literal spelling names them.
  grep -q 'already recorded as' <<<"$output"
  grep -q 'drop or despawn' <<<"$output"
  # alice keeps everything.
  [ "$(_mark team alice)" = $'tmux:/tmp/s:%3\tpid=4242' ]
  [ "$(_placement team alice)" = 'tmux:/tmp/s:%3' ]

  # An actas is different: the session is declaring that it now acts as bob, and
  # alice was the name it acted as in this very pane a moment ago. Her record
  # would otherwise refuse bob forever, so the claim retires it -- but only the
  # records that point at THIS pane and belong to no other live session.
  #   - alice in another team has a record for another pane: untouched
  # An actas typed in a pane takes that pane over, whoever's record points at
  # it: the seat acting now is the one sitting there. So these are replaced
  # (placement=replaced), not obeyed:
  #   - a seat that another session holds
  #   - a seat held by ANOTHER PROCESS OF THE SAME SESSION ID
  #   - a record of ANOTHER TEAM that points at the same pane and has no lock
  # Only a caller that is not an actas (no takeover flag) still refuses; see the
  # last case.
  _join_unnamed team bob
  _join_unnamed team2 alice
  _join_unnamed team eve
  _join_unnamed team frank
  source "$SKILL_DIR/scripts/lib/actas-lock.sh"
  agmsg_write_atomic "$(agmsg_spawn_path team2 alice)" "$(printf 'tmux:/tmp/s:%%9\t/tmp/p\tclaude-code')"
  agmsg_write_atomic "$(agmsg_spawn_path team eve)" "$(printf 'tmux:/tmp/s:%%5\t/tmp/p\tclaude-code')"
  printf 'other-session.%s\n' "$$" > "$(actas_lock_path team eve)"

  run bash "$SKILL_DIR/scripts/actas-claim.sh" /tmp/p claude-code bob sid-bob
  [ "$status" -eq 0 ]
  grep -q 'status=ok' <<<"$output"
  [ "$(_placement team bob)" = 'tmux:/tmp/s:%3' ]       # bob is named and recorded here now
  [ -z "$(_placement team alice)" ]                     # alice's record for this pane is gone
  [ -z "$(_mark team alice)" ]                          # and so is the mark that said she was named here
  [ "$(_placement team2 alice)" = 'tmux:/tmp/s:%9' ]    # her other placement stays

  _under_tmux /tmp/s 4242 %5
  run bash "$SKILL_DIR/scripts/actas-claim.sh" /tmp/p claude-code frank sid-frank
  grep -q '^placement=replaced team=team previous=' <<<"$output"   # held by another session: taken over
  refute grep -q 'already recorded as' <<<"$output"
  [ "$(_placement team frank)" = 'tmux:/tmp/s:%5' ]
  [ -z "$(_placement team eve)" ]

  # Same bare session id, another live process: taken over all the same.
  _join_unnamed team gina
  _join_unnamed team hank
  agmsg_write_atomic "$(agmsg_spawn_path team gina)" "$(printf 'tmux:/tmp/s:%%6\t/tmp/p\tclaude-code')"
  printf 'sid-hank.%s\n' "$$" > "$(actas_lock_path team gina)"
  _under_tmux /tmp/s 4242 %6
  run bash "$SKILL_DIR/scripts/actas-claim.sh" /tmp/p claude-code hank sid-hank
  grep -q '^placement=replaced team=team previous=' <<<"$output"
  [ "$(_placement team hank)" = 'tmux:/tmp/s:%6' ]
  [ -z "$(_placement team gina)" ]

  # An owner whose process is gone (#1910): the session ended and left its pane
  # record behind, so it does not block the live seat that took the pane.
  _join_unnamed team olga
  _join_unnamed team pia
  agmsg_write_atomic "$(agmsg_spawn_path team olga)" "$(printf 'tmux:/tmp/s:%%10\t/tmp/p\tclaude-code')"
  ( : ) & _gone=$!
  wait "$_gone"
  printf 'sid-olga.%s\n' "$_gone" > "$(actas_lock_path team olga)"
  _under_tmux /tmp/s 4242 %10
  run bash "$SKILL_DIR/scripts/actas-claim.sh" /tmp/p claude-code pia sid-pia
  [ "${output#*already recorded as}" = "$output" ]
  [ -z "$(_placement team olga)" ]
  [ "$(_placement team pia)" = 'tmux:/tmp/s:%10' ]

  # A record of another team for the same pane, no lock: taken over as well.
  _join_unnamed team jack
  _join_unnamed team2 iris
  agmsg_write_atomic "$(agmsg_spawn_path team2 iris)" "$(printf 'tmux:/tmp/s:%%7\t/tmp/p\tclaude-code')"
  _under_tmux /tmp/s 4242 %7
  run bash "$SKILL_DIR/scripts/actas-claim.sh" /tmp/p claude-code jack sid-jack
  grep -q '^placement=replaced team=team previous=' <<<"$output"
  [ "$(_placement team jack)" = 'tmux:/tmp/s:%7' ]
  [ -z "$(_placement team2 iris)" ]

  # Owner and instance both BARE: equal, and so no proof of whose the lock is.
  # Called without the takeover flag (not an actas), so the refusal stands.
  _join_unnamed team lena
  _join_unnamed team mark
  agmsg_write_atomic "$(agmsg_spawn_path team lena)" "$(printf 'tmux:/tmp/s:%%8\t/tmp/p\tclaude-code')"
  printf 'shared\n' > "$(actas_lock_path team lena)"
  _under_tmux /tmp/s 4242 %8
  run agmsg_terminal_name_self_safe shared team mark /tmp/p claude-code record retire_previous shared
  grep -q 'already recorded as' <<<"$output"
  [ -z "$(_placement team mark)" ]
  [ "$(_placement team lena)" = 'tmux:/tmp/s:%8' ]
}

# --- order independence with the existing paths -------------------------------------

@test "a boot path names first, then the action: same key, and the action makes no second call" {
  _install_fake_tmux; _under_tmux /tmp/s 4242 %3
  # shellcheck disable=SC1090
  source "$SKILL_DIR/scripts/lib/terminal-registry.sh"
  # A recording boot (SessionStart / actas both pass `record`): it leaves BOTH
  # the mark and the placement record, so the action's fast half finds nothing to
  # do. Without the record the action would rightly act to write it (see the
  # hand-started #1109 test below) -- that is the point of checking both halves.
  agmsg_terminal_name_self_safe "sid-1" team alice /tmp/p claude-code record
  [ "$(_name_calls)" -eq 1 ]
  [ "$(_mark team alice)" = $'tmux:/tmp/s:%3\tpid=4242' ]
  [ "$(_placement team alice)" = 'tmux:/tmp/s:%3' ]
  : > "$ARGV_LOG"
  agmsg_self_name_on_action team alice
  [ "$(_name_calls)" -eq 0 ]
  # One read per action, no writes. The old assertion here was "no terminal
  # calls at all"; #1130 makes the fast half ASK the pane which label it
  # carries, because a seat whose environment is somebody else's pane has a
  # mark and a record that agree with it and short-circuits forever. What the
  # old assertion was protecting -- a settled seat does no WORK -- is kept.
  refute grep -q '\[list-panes\]' "$ARGV_LOG"
}

@test "the action names first, then a boot path: same key both times" {
  _install_fake_tmux; _under_tmux /tmp/s 4242 %3
  agmsg_self_name_on_action team alice
  first="$(grep 'set-option' "$ARGV_LOG")"
  : > "$ARGV_LOG"
  # shellcheck disable=SC1090
  source "$SKILL_DIR/scripts/lib/terminal-registry.sh"
  agmsg_terminal_name_self_safe "sid-1" team alice /tmp/p claude-code
  [ "$(grep 'set-option' "$ARGV_LOG")" = "$first" ]
}

# --- #1109: the action records placement, so a hand-started seat is reachable -------

@test "a hand-started seat: the action RECORDS its placement, not only the label (#1109)" {
  _join_unnamed team alice   # registered, so #1391's type-resolution refuses nothing here
  _install_fake_tmux; _under_tmux /tmp/s 4242 %3
  # No prior naming and no record -- a seat someone started by hand that has just
  # sent its first message.
  [ -z "$(_placement team alice)" ]
  agmsg_self_name_on_action team alice
  # The label was set AND the placement record now points at this pane -- the half
  # peek/poke/despawn/team/--fix resolve through. A test on the label alone (the
  # mark / _name_calls) passes without the fix; asserting the record is the point.
  [ "$(_name_calls)" -eq 1 ]
  [ "$(_placement team alice)" = 'tmux:/tmp/s:%3' ]
}

@test "a hand-started seat's record carries project and type, not the two empty fields arrange.sh refuses (#1137)" {
  # Registered first (join.sh, no terminal in the environment yet -- its own
  # naming attempt has nothing to resolve and leaves no mark), so the type
  # this test's action fills in is READ from that registration (#1391), not
  # guessed: this is the common, correct case #1137 exists to cover, not the
  # unregistered/undetectable one (see the dedicated #1391 test below).
  _join_unnamed team alice
  _install_fake_tmux; _under_tmux /tmp/s 4242 %3
  # None of send.sh/inbox.sh/history.sh pass project or type -- this call
  # shape (2 args) is exactly what they do.
  [ -z "$(_placement team alice)" ]
  agmsg_self_name_on_action team alice
  # shellcheck disable=SC1090
  source "$SKILL_DIR/scripts/lib/actas-lock.sh"
  local rec ref project type
  rec="$(agmsg_spawn_path team alice)"
  [ -f "$rec" ]
  IFS=$'\t' read -r ref project type < "$rec"
  [ "$ref" = 'tmux:/tmp/s:%3' ]
  [ -n "$project" ]
  [ "$type" = claude-code ]
}

@test "a hand-started, UNREGISTERED seat whose type cannot be detected either: no record, not a wrong one (#1391)" {
  # No _join_unnamed here -- this (team, agent) has no registration at all,
  # and setup()'s fake ps makes the process-tree guess fall through to
  # detect-cli-type.sh's own hardcoded default every time. Before #1391 this
  # wrote a placement record with type=claude-code regardless of the seat's
  # real type; now it writes no record at all, since a record poke/despawn
  # will trust is worse wrong than absent.
  _install_fake_tmux; _under_tmux /tmp/s 4242 %3
  [ -z "$(_placement team alice)" ]
  agmsg_self_name_on_action team alice
  [ -z "$(_placement team alice)" ]
  # The pane is still named/labeled -- only the placement claim is withheld.
  [ "$(_name_calls)" -eq 1 ]
}

@test "a caller that already supplies project and type is never second-guessed (#1137)" {
  _install_fake_tmux; _under_tmux /tmp/s 4242 %3
  agmsg_self_name_on_action team alice /explicit/project explicit-type
  # shellcheck disable=SC1090
  source "$SKILL_DIR/scripts/lib/actas-lock.sh"
  local rec ref project type
  rec="$(agmsg_spawn_path team alice)"
  IFS=$'\t' read -r ref project type < "$rec"
  [ "$project" = /explicit/project ]
  [ "$type" = explicit-type ]
}

@test "named once but never recorded: the next action writes the missing record (#1109)" {
  _join_unnamed team alice   # registered, so #1391's type-resolution refuses nothing here
  _install_fake_tmux; _under_tmux /tmp/s 4242 %3
  # A mark-only prior naming (watch.sh names with five args, no record): the mark
  # matches this pane, but no placement record exists. The old fast half trusted
  # the mark alone and short-circuited past the write forever.
  # shellcheck disable=SC1090
  source "$SKILL_DIR/scripts/lib/terminal-registry.sh"
  agmsg_terminal_name_self_safe "sid-1" team alice /tmp/p claude-code
  [ -n "$(_mark team alice)" ]
  [ -z "$(_placement team alice)" ]
  : > "$ARGV_LOG"
  agmsg_self_name_on_action team alice
  # It did not short-circuit on the mark: it wrote the record. After this a
  # further action fast-paths (the no-second-call test above proves that half).
  [ "$(_placement team alice)" = 'tmux:/tmp/s:%3' ]
}

@test "no pane in the environment: nothing is recorded, so an un-named seat stays unreachable (#1109)" {
  _install_fake_tmux                                                # a tmux binary exists, but
  unset TMUX TMUX_PANE HERDR_ENV HERDR_PANE_ID HERDR_SOCKET_PATH TERM_PROGRAM ORCA_TERMINAL_HANDLE
  agmsg_self_name_on_action team seat1
  # self_env resolves nothing -> no name, no record. This is the contrast case: a
  # real seat that never named itself (neither a naming record nor a placement one)
  # must keep reading as unreachable, not be made falsely addressable. Making
  # everything reachable would turn "cannot reach" into "said it could and could
  # not", which is worse.
  [ "$(_terminal_calls)" -eq 0 ]
  [ -z "$(_placement team seat1)" ]

  # A present but unidentifiable driver environment is also not a pane to name.
  export TERM_PROGRAM=Orca
  agmsg_self_name_on_action team seat1
  [ "$(_terminal_calls)" -eq 0 ]
  [ -z "$(_placement team seat1)" ]
}

# --- herdr ---------------------------------------------------------------------------

@test "herdr: the pane comes from HERDR_PANE_ID with no session id, and the mark carries the socket generation" {
  _install_fake_herdr; _under_herdr w1:pB
  agmsg_self_name_on_action team alice
  [ "$(_name_calls)" -eq 1 ]
  grep -q '^herdr \[agent\] \[rename\] \[w1:pB\] ' "$ARGV_LOG"
  refute grep -q '\[agent\] \[list\]' "$ARGV_LOG"
  local m; m="$(_mark team alice)"
  [ "${m%%	*}" = "herdr:$HERDR_SOCKET_PATH:w1:pB" ]
  case "${m#*	}" in sock=*:*) ;; *) echo "epoch not a socket fingerprint: $m"; return 1 ;; esac
}

@test "herdr: mark matching -> no call; socket recreated (server restart) -> named again" {
  _join_unnamed team alice   # registered, so #1391's type-resolution refuses nothing here
  _install_fake_herdr; _under_herdr w1:pB
  agmsg_self_name_on_action team alice
  : > "$ARGV_LOG"
  agmsg_self_name_on_action team alice
  [ "$(_name_calls)" -eq 0 ]
  # One read per action, no writes. The old assertion here was "no terminal
  # calls at all"; #1130 makes the fast half ASK the pane which label it
  # carries, because a seat whose environment is somebody else's pane has a
  # mark and a record that agree with it and short-circuits forever. What the
  # old assertion was protecting -- a settled seat does no WORK -- is kept.
  refute grep -q '\[list-panes\]' "$ARGV_LOG"
  # A restarted server recreates its socket. The fingerprint is inode:ctime
  # with ctime in whole seconds, and ext4 hands a just-freed inode straight
  # back (measured on the ubuntu runner: recreate within the same second and
  # the fingerprint did not move), so a recreation is only visible across a
  # second boundary -- which a real server restart always crosses. Cross it.
  rm -f "$HERDR_SOCKET_PATH"; sleep 1; : > "$HERDR_SOCKET_PATH"
  agmsg_self_name_on_action team alice
  [ "$(_name_calls)" -eq 1 ]
}

@test "herdr: a seat moved to another herdr session (a different socket path) is named again" {
  # Not a restart: a different server altogether, whose socket is another
  # file. The inode differs regardless of timing, so this holds on every
  # filesystem; the restart case above is the one that needs the second.
  _install_fake_herdr; _under_herdr w1:pB "$BATS_TEST_TMPDIR/herdr-a.sock"
  agmsg_self_name_on_action team alice
  : > "$ARGV_LOG"
  _under_herdr w1:pB "$BATS_TEST_TMPDIR/herdr-b.sock"
  agmsg_self_name_on_action team alice
  [ "$(_name_calls)" -eq 1 ]
}

@test "setup_test_env strips the developer's terminal from the environment (regression guard)" {
  # The tests in this file unset these themselves, so without this guard the
  # helper's unset could be removed and nothing here would go red -- while a
  # suite run from inside a real pane would name the developer's pane again.
  run bash -c '
    cd "$1" && load() { source "./test_helper.bash"; }; load
    export TMUX="/tmp/s,1,0" TMUX_PANE="%1" HERDR_ENV=1 HERDR_PANE_ID="w1:p1" HERDR_SOCKET_PATH=/tmp/x
    setup_test_env
    rc=0
    for v in TMUX TMUX_PANE HERDR_ENV HERDR_PANE_ID HERDR_SOCKET_PATH; do
      [ -z "$(eval "printf %s \"\${$v:-}\"")" ] || { echo "still set: $v"; rc=1; }
    done
    teardown_test_env; exit $rc
  ' _ "$BATS_TEST_DIRNAME"
  [ "$status" -eq 0 ] || { echo "$output"; return 1; }
}

@test "herdr driver: terminal_detect answers from HERDR_PANE_ID, falls back to the session lookup without it, and rejects a malformed value" {
  _install_fake_herdr
  # shellcheck disable=SC1090
  source "$SKILL_DIR/scripts/lib/terminal-registry.sh"
  export HERDR_ENV=1 HERDR_PANE_ID=w1:pB HERDR_SOCKET_PATH="$BATS_TEST_TMPDIR/herdr.sock"
  run agmsg_terminal_resolve_name ""
  [ "$status" -eq 0 ]
  [ "$output" = "$(printf 'herdr\t%s:w1:pB' "$HERDR_SOCKET_PATH")" ]
  refute grep -q '\[agent\] \[list\]' "$ARGV_LOG"
  unset HERDR_PANE_ID
  run agmsg_terminal_resolve_name ""
  [ "$status" -eq 1 ]
  export HERDR_PANE_ID='not a pane'
  run agmsg_terminal_resolve_name ""
  [ "$status" -eq 1 ]
}

# --- the commands ----------------------------------------------------------------------

@test "send.sh names the sender's pane, and a naming failure does not fail the send" {
  _install_fake_tmux; _under_tmux /tmp/s 4242 %3
  _join_unnamed team alice
  _join_unnamed team bob
  [ -z "$(_mark team alice)" ]
  : > "$ARGV_LOG"
  run bash "$SKILL_DIR/scripts/send.sh" team alice bob 'hello'
  [ "$status" -eq 0 ]
  grep -q '\[@agmsg_agent\] \[team:alice\]' "$ARGV_LOG"
  [ "$(_mark team alice)" = $'tmux:/tmp/s:%3\tpid=4242' ]
  # Re-registering does not adopt the identity or name the caller. The mark
  # from the first send remains valid, so the next send needs no naming call.
  : > "$ARGV_LOG"
  bash "$SKILL_DIR/scripts/join.sh" team alice claude-code /tmp/p >/dev/null
  [ "$(_name_calls)" -eq 0 ]
  refute grep -q '\[@agmsg_agent\]' "$ARGV_LOG"
  : > "$ARGV_LOG"
  run bash "$SKILL_DIR/scripts/send.sh" team alice bob 'hello twice'
  [ "$status" -eq 0 ]
  [ "$(_name_calls)" -eq 0 ]
  # A tmux that fails the option write: the send still succeeds.
  printf '#!/usr/bin/env bash\nexit 1\n' > "$FAKEBIN/tmux"
  _under_tmux /tmp/s 4242 %9
  run bash "$SKILL_DIR/scripts/send.sh" team alice bob 'hello again'
  [ "$status" -eq 0 ]
}

@test "inbox.sh names the reader's pane; history.sh never does, with or without an agent" {
  _install_fake_tmux; _under_tmux /tmp/s 4242 %3
  _join_unnamed team alice
  : > "$ARGV_LOG"
  bash "$SKILL_DIR/scripts/inbox.sh" team alice >/dev/null 2>&1 || true
  [ "$(_name_calls)" -eq 1 ]
  grep -q '\[@agmsg_agent\] \[team:alice\]' "$ARGV_LOG"
  : > "$ARGV_LOG"
  _under_tmux /tmp/s 4242 %4
  bash "$SKILL_DIR/scripts/history.sh" team alice 5 >/dev/null 2>&1 || true
  [ "$(_terminal_calls)" -eq 0 ]
  : > "$ARGV_LOG"
  bash "$SKILL_DIR/scripts/history.sh" team >/dev/null 2>&1 || true
  [ "$(_terminal_calls)" -eq 0 ]
}

# #1756: history's <agent> is a filter. Reading another seat's history from a
# different pane used to rewrite that seat's pane record to the reader's pane.
@test "history.sh <team> <other-agent> from another pane leaves the other seat's records alone" {
  _install_fake_tmux; _under_tmux /tmp/s 4242 %3
  _join_unnamed team alice
  _join_unnamed team bob
  bash "$SKILL_DIR/scripts/inbox.sh" team alice >/dev/null 2>&1 || true
  [ "$(_placement team alice)" = 'tmux:/tmp/s:%3' ]
  before_mark="$(_mark team alice)"
  [ -n "$before_mark" ]
  : > "$ARGV_LOG"
  _under_tmux /tmp/s 4242 %7
  run bash "$SKILL_DIR/scripts/history.sh" team alice 5
  [ "$status" -eq 0 ]
  [ "$(_placement team alice)" = 'tmux:/tmp/s:%3' ]
  [ "$(_mark team alice)" = "$before_mark" ]
  [ -z "$(_placement team bob)" ]
  [ "$(_terminal_calls)" -eq 0 ]
}

@test "AGMSG_SELF_NAME=off turns the hook off, and no terminal means no call" {
  _install_fake_tmux; _under_tmux /tmp/s 4242 %3
  AGMSG_SELF_NAME=off agmsg_self_name_on_action team alice
  [ "$(_terminal_calls)" -eq 0 ]
  unset TMUX TMUX_PANE
  agmsg_self_name_on_action team alice
  [ "$(_terminal_calls)" -eq 0 ]
}

@test "AGMSG_SELF_NAME=off never invokes an inherited herdr terminal" {
  _install_fake_herdr; _under_herdr w1:p3
  AGMSG_SELF_NAME=off agmsg_self_name_on_action team alice
  [ "$(_terminal_calls)" -eq 0 ]
}

@test "test helper load clears ambient terminal markers before setup" {
  local helper="$BATS_TEST_DIRNAME/test_helper.bash"
  run env \
    TMUX=/real/tmux,123,0 TMUX_PANE=%9 TMUX_TMPDIR=/real/tmux-dir \
    HERDR_ENV=1 HERDR_PANE_ID=w9:p9 HERDR_SOCKET_PATH=/real/herdr.sock \
    HERDR_WORKSPACE_ID=w9 HERDR_TAB_ID=w9:t9 HERDR_SESSION=real \
    HERDR_BIN_PATH=/real/bin/herdr HERDR_STARTUP_CWD=/real/cwd \
    bash -c '
      source "$1"
      for name in TMUX TMUX_PANE TMUX_TMPDIR HERDR_ENV HERDR_PANE_ID HERDR_SOCKET_PATH HERDR_WORKSPACE_ID HERDR_TAB_ID HERDR_SESSION HERDR_BIN_PATH HERDR_STARTUP_CWD; do
        [ -z "${!name:-}" ] || { printf "%s remained set\\n" "$name"; exit 1; }
      done
    ' _ "$helper"
  [ "$status" -eq 0 ]
}

@test "the record writer keeps the mark, and the mark writer keeps the record" {
  # shellcheck disable=SC1090
  source "$SKILL_DIR/scripts/lib/role-session.sh"
  agmsg_role_session_record team alice sid-1 /tmp/p claude-code
  agmsg_role_session_mark_named team alice tmux:/tmp/s:%3 pid=4242
  agmsg_role_session_record team alice sid-2 /tmp/p claude-code
  [ "$(agmsg_role_session_uuid team alice)" = sid-2 ]
  [ "$(agmsg_role_session_named team alice)" = $'tmux:/tmp/s:%3\tpid=4242' ]
  # A seat with no record yet (started by hand) gets a minimal one from the mark.
  agmsg_role_session_mark_named team carol herdr:w1:pC sock=1:2 /tmp/p codex
  [ "$(agmsg_role_session_named team carol)" = $'herdr:w1:pC\tsock=1:2' ]
  [ "$(agmsg_role_session_get team carol type)" = codex ]
  [ -z "$(agmsg_role_session_uuid team carol)" ]
}

@test "AGMSG_SELF_NAME=off turns the boot path off too, not only the hook (#1096)" {
  # spawn runs join.sh in the caller's process for the new member; join's boot
  # path calls agmsg_terminal_name_self directly, so the switch has to be
  # honoured THERE, or the caller's pane is named after the new member.
  _install_fake_tmux; _under_tmux /tmp/s 4242 %3
  # shellcheck disable=SC1090
  source "$SKILL_DIR/scripts/lib/terminal-registry.sh"
  AGMSG_SELF_NAME=off agmsg_terminal_name_self_safe "sid-1" team alice /tmp/p claude-code
  [ "$(_name_calls)" -eq 0 ]
  [ -z "$(_mark team alice)" ]
  # Control: the same call with the switch at its default names once.
  agmsg_terminal_name_self_safe "sid-1" team alice /tmp/p claude-code
  [ "$(_name_calls)" -eq 1 ]
}


# --- #1130: a seat that is WRONG but perfectly self-consistent -----------------

@test "the environment, the mark and the record all name the SAME wrong pane -- one action moves it (#1130)" {
  # The state measured on this fleet, reproduced through the code that creates
  # it rather than hand-written: a seat resolves its pane from an environment it
  # shares with a daemon, names THAT pane, and records it. Everything it can see
  # then agrees, so the fast half short-circuits -- forever. The seat acted for
  # eleven hours and its record never moved.
  #
  # Every existing test here starts from a CORRECT seat and asks that it stays
  # correct. All of them were green while this shipped. This one starts broken.
  _join_unnamed team alice   # registered, so #1391's type-resolution refuses nothing here
  _install_fake_herdr; _under_herdr w1:pDAEMON

  # Act once under the wrong environment: this is how the bad state was made.
  agmsg_self_name_on_action team alice
  [ "$(_placement team alice)" = "herdr:$HERDR_SOCKET_PATH:w1:pDAEMON" ]
  local m0; m0="$(_mark team alice)"
  [ "${m0%%	*}" = "herdr:$HERDR_SOCKET_PATH:w1:pDAEMON" ]

  # And now the truth: the daemon's pane belongs to the seat that started it,
  # and this seat's label is on a different pane. (This is what the real server
  # showed: the label was right, the record was somebody else's pane.)
  printf 'w1:pDAEMON\tteam:other\nw1:pMINE\tteam:alice\n' > "$FAKE_HERDR_STATE"
  : > "$ARGV_LOG"

  # ONE ordinary action.
  agmsg_self_name_on_action team alice

  # It moved. The record is the half peek/poke/despawn resolve through, so this
  # is the assertion that matters; a test on the label alone stays green.
  [ "$(_placement team alice)" = "herdr:$HERDR_SOCKET_PATH:w1:pMINE" ]
  local m; m="$(_mark team alice)"
  [ "${m%%	*}" = "herdr:$HERDR_SOCKET_PATH:w1:pMINE" ]
  # And it named ITS OWN pane, not the one it was squatting.
  grep -q '^herdr \[agent\] \[rename\] \[w1:pMINE\] ' "$ARGV_LOG"
  refute grep -q '\[rename\] \[w1:pDAEMON\]' "$ARGV_LOG"
}

@test "a seat whose environment IS its own pane still short-circuits (#1130 control)" {
  # The partner. "Never short-circuit" also passes the test above, and it would
  # cost every seat a full re-resolution on every action; this is what stops that
  # from being the fix.
  _join_unnamed team alice   # registered, so #1391's type-resolution refuses nothing here
  _install_fake_herdr; _under_herdr w1:pB
  agmsg_self_name_on_action team alice
  [ "$(_placement team alice)" = "herdr:$HERDR_SOCKET_PATH:w1:pB" ]
  : > "$ARGV_LOG"

  agmsg_self_name_on_action team alice
  [ "$(_name_calls)" -eq 0 ]
  # It asked the pane, and it did NOT go listing panes to do it.
  grep -q '^herdr \[pane\] \[get\] \[w1:pB\]' "$ARGV_LOG"
  refute grep -q '\[pane\] \[list\]' "$ARGV_LOG"
}

# --- #2095: the destination self-repair -------------------------------------------------
#
# A Claude Code seat on agmsgd whose record has no destination records this
# session at its first proved action, through actas-claim.sh (the same writer
# actas uses). Each case sets up: agmsgd ready, a project of its own, the seat
# joined with no terminal in the environment (join itself never names or keys).

_dest_daemon_ready() {
  sqlite3 "$RUN_DIR/install.db" < "$SKILL_DIR/scripts/daemon/schema.sql"
  local boot
  case "$(uname -s)" in
    Darwin) boot="$(sysctl -n kern.bootsessionuuid)" ;;
    Linux) boot="$(tr -d "[:space:]" < /proc/sys/kernel/random/boot_id 2>/dev/null || sed -n "s/^btime //p" /proc/stat)" ;;
    *) skip 'POSIX beta executor evidence' ;;
  esac
  sqlite3 "$RUN_DIR/install.db" "UPDATE meta SET node_path='$(command -v node)'; UPDATE daemon_intent SET desired='on';
    UPDATE daemon_owner SET state='ready', executor_pid=$$, executor_boot_id='$boot', executor_started_at=strftime('%Y-%m-%dT%H:%M:%fZ','now');"
}

# A live process standing in for another session that holds a seat. It carries a
# nonce in its argv, and it is signalled only after its argv is seen to carry
# that nonce: a pid this shell started can be reused once the process is reaped.
_DEST_HOLDER_PID=""
_DEST_HOLDER_NONCE=""
_dest_start_holder() {
  _DEST_HOLDER_NONCE="agmsg-2095-holder-$$-$RANDOM"
  # exec -a: the sleep itself is the holder, named after the nonce, so the pid
  # that is checked and signalled is the only process (no child left behind).
  bash -c 'exec -a "$1" sleep 60' holder "$_DEST_HOLDER_NONCE" &
  _DEST_HOLDER_PID=$!
}
_dest_reap_holder() {
  [ -n "${_DEST_HOLDER_PID:-}" ] || return 0
  if ps -o command= -p "$_DEST_HOLDER_PID" 2>/dev/null | grep -qF -- "$_DEST_HOLDER_NONCE"; then
    kill "$_DEST_HOLDER_PID" 2>/dev/null || true
  fi
  wait "$_DEST_HOLDER_PID" 2>/dev/null || true
  _DEST_HOLDER_PID=""
}

_dest_project() {   # -> creates and prints a project directory
  local p="$BATS_TEST_TMPDIR/proj"
  mkdir -p "$p"
  printf '%s' "$p"
}

_dest_join() {   # <team> <agent> <project>
  env -u TMUX -u TMUX_PANE -u HERDR_ENV -u HERDR_PANE_ID -u HERDR_SOCKET_PATH \
    bash "$SKILL_DIR/scripts/join.sh" "$1" "$2" claude-code "$3" >/dev/null
}

_dest_state() {   # <team> <agent>
  # shellcheck disable=SC1090
  source "$SKILL_DIR/scripts/lib/seat-destination.sh"
  agmsg_seat_destination_state "$1" "$2"
}

# Run an agmsg command as a Claude Code session <sid> in <project>.
_dest_as_session() {   # <sid> <project> <command...>
  local sid="$1" project="$2"; shift 2
  (cd "$project" && env AGMSG_RESOLVE_PROJECT=0 AGMSG_AGENT_PID=$$ \
    CLAUDE_CODE_SESSION_ID="$sid" CLAUDE_CODE_MESSAGING_SOCKET="uds:/tmp/cc-socks/$sid.sock" \
    CLAUDE_CONFIG_DIR="$BATS_TEST_TMPDIR/claude" "$@")
}

@test "#2095: a seat joined mid-session records this session as its destination at its first inbox" {
  _dest_daemon_ready
  _install_fake_tmux; _under_tmux /tmp/s 4242 %3
  local proj; proj="$(_dest_project)"
  _dest_join team alice "$proj"
  [ "$(_dest_state team alice)" = missing:no_record ]

  run _dest_as_session sid-repair "$proj" bash "$SKILL_DIR/scripts/inbox.sh" team alice
  [ "$status" -eq 0 ]
  grep -qF 'agmsg: alice@team had no delivery destination; this session is now recorded as it, and agmsgd delivers here' <<<"$output"
  [ "$(_dest_state team alice)" = ok ]
  # shellcheck disable=SC1090
  source "$SKILL_DIR/scripts/lib/role-session.sh"
  [ "$(agmsg_role_session_get team alice messaging_socket)" = /tmp/cc-socks/sid-repair.sock ]
  [ "$(agmsg_role_session_get team alice session)" = sid-repair ]

  # Recorded once: the next action is the one-file-read fast path, silently.
  run _dest_as_session sid-repair "$proj" bash "$SKILL_DIR/scripts/inbox.sh" team alice
  [ "$status" -eq 0 ]
  refute grep -qF 'delivery destination' <<<"$output"
}

@test "#2095: the self-repair never takes over a seat another live session holds" {
  _dest_daemon_ready
  _install_fake_tmux; _under_tmux /tmp/s 4242 %3
  local proj; proj="$(_dest_project)"
  _dest_join team alice "$proj"
  # Another live session (its own live process, a different session id) holds
  # alice's actas lock, and no destination is recorded.
  _dest_start_holder
  local other="$_DEST_HOLDER_PID"
  # shellcheck disable=SC1090
  source "$SKILL_DIR/scripts/lib/actas-lock.sh"
  [ "$(actas_lock_claim team alice "sid-other.$other")" = ok ]
  [ "$(_dest_state team alice)" = missing:no_record ]

  run _dest_as_session sid-intruder "$proj" bash "$SKILL_DIR/scripts/inbox.sh" team alice
  [ "$status" -eq 0 ]
  grep -qF 'agmsg: alice@team has no delivery destination, and another live session holds this name' <<<"$output"
  grep -qF 'Run /agmsg actas alice in the session that is alice' <<<"$output"
  # Nothing was written for the intruding session, and the lock is unchanged.
  case "$(_dest_state team alice)" in missing:*) ;; *) false ;; esac
  [ "$(actas_lock_read team alice | cut -f2)" = "sid-other.$other" ]
}

@test "#2095: join on another member's behalf publishes nothing for that member" {
  _dest_daemon_ready
  _install_fake_tmux; _under_tmux /tmp/s 4242 %3
  local proj; proj="$(_dest_project)"
  # pm's session registers bob: a Claude Code session with a terminal, a session
  # id and a messaging socket in its environment.
  run _dest_as_session sid-pm "$proj" bash "$SKILL_DIR/scripts/join.sh" team bob claude-code "$proj"
  [ "$status" -eq 0 ]
  [ "$(_dest_state team bob)" = missing:no_record ]
  refute grep -qF 'delivery destination' <<<"$output"
}

@test "#2095: the self-repair leaves a Monitor project's seats and locks alone" {
  # agmsgd is not on: the project keeps the Monitor path.
  _install_fake_tmux; _under_tmux /tmp/s 4242 %3
  local proj; proj="$(_dest_project)"
  _dest_join team alice "$proj"
  run _dest_as_session sid-monitor "$proj" bash "$SKILL_DIR/scripts/inbox.sh" team alice
  [ "$status" -eq 0 ]
  refute grep -qF 'delivery destination' <<<"$output"
  # Named by the action, but no destination and no claim.
  [ "$(_dest_state team alice)" = missing:no_destination ]
  # shellcheck disable=SC1090
  source "$SKILL_DIR/scripts/lib/actas-lock.sh"
  [ "$(actas_lock_read team alice | cut -f1)" != ok ]
}

@test "#2095: acting as a seat registered in another project records nothing and says nothing" {
  _dest_daemon_ready
  _install_fake_tmux; _under_tmux /tmp/s 4242 %3
  local proj other="$BATS_TEST_TMPDIR/elsewhere"
  proj="$(_dest_project)"; mkdir -p "$other"
  _dest_join team bob "$other"
  _dest_join team alice "$proj"
  # This session works in alice's project and sends as bob.
  run _dest_as_session sid-here "$proj" bash "$SKILL_DIR/scripts/send.sh" team bob alice 'hi'
  [ "$status" -eq 0 ]
  refute grep -qF 'delivery destination' <<<"$output"
  case "$(_dest_state team bob)" in missing:*) ;; *) false ;; esac
}

@test "#2095: the slow half repairs only once the placement record points at this pane" {
  _dest_daemon_ready
  _install_fake_tmux; _under_tmux /tmp/s 4242 %3
  local proj; proj="$(_dest_project)"
  _dest_join team alice "$proj"
  # The placement record cannot be written: its path is a directory. The pane is
  # still labelled, so only the label would agree.
  # shellcheck disable=SC1090
  source "$SKILL_DIR/scripts/lib/actas-lock.sh"
  mkdir -p "$(agmsg_spawn_path team alice)"
  run _dest_as_session sid-noplace "$proj" bash "$SKILL_DIR/scripts/inbox.sh" team alice
  [ "$status" -eq 0 ]
  [ -z "$(_placement team alice)" ]
  refute grep -qF 'delivery destination' <<<"$output"
  case "$(_dest_state team alice)" in missing:*) ;; *) false ;; esac
}

# --- seat self-repair: registration, project hook, Grok witness --------------------------
#
# scripts/lib/seat-self-repair.sh, from the action hook and from SessionStart. The
# roster is emptied the way a server rebuild leaves it: the member is there, with
# no registration on this machine.

_heal_empty_registrations() {   # <team> <agent>
  local cfg="$SKILL_DIR/teams/$1/config.json"
  jq --arg a "$2" '.agents[$a].registrations = []' "$cfg" > "$cfg.n" && mv "$cfg.n" "$cfg"
}
_heal_regs() {   # <team> <agent> -> "type|project" per registration
  jq -r --arg a "$2" '.agents[$a].registrations[]? | "\(.type)|\(.project)"' "$SKILL_DIR/teams/$1/config.json"
}
_heal_member_id() { jq -r --arg a "$2" '.agents[$a].member_id // ""' "$SKILL_DIR/teams/$1/config.json"; }
_heal_joined_count() { grep -c '"member_joined"' "$SKILL_DIR/teams/$1/roster.jsonl" 2>/dev/null || echo 0; }

@test "self-repair: a member pulled back with no registration registers itself at its first inbox, as the same member" {
  _install_fake_tmux; _under_tmux /tmp/s 4242 %3
  local proj; proj="$(_dest_project)"
  _dest_join team alice "$proj"
  local id joined; id="$(_heal_member_id team alice)"; joined="$(_heal_joined_count team)"
  _heal_empty_registrations team alice
  [ -z "$(_heal_regs team alice)" ]

  run _dest_as_session sid-heal "$proj" bash "$SKILL_DIR/scripts/inbox.sh" team alice
  [ "$status" -eq 0 ]
  grep -qF 'agmsg: alice@team had no registration on this machine; registered it as claude-code for this project' <<<"$output"
  [ "$(_heal_regs team alice)" = "claude-code|$proj" ]
  [ "$(_heal_member_id team alice)" = "$id" ]
  [ "$(_heal_joined_count team)" = "$joined" ]

  # Consistent now: the next action says nothing.
  run _dest_as_session sid-heal "$proj" bash "$SKILL_DIR/scripts/inbox.sh" team alice
  refute grep -qF 'registration' <<<"$output"
}

@test "self-repair: a member registered anywhere else, or not in the roster at all, gets no registration here" {
  _install_fake_tmux; _under_tmux /tmp/s 4242 %3
  local proj other="$BATS_TEST_TMPDIR/elsewhere"
  proj="$(_dest_project)"; mkdir -p "$other"
  _dest_join team bob "$other"
  _dest_join team alice "$proj"
  run _dest_as_session sid-x "$proj" bash "$SKILL_DIR/scripts/send.sh" team bob alice 'hi'
  [ "$status" -eq 0 ]
  [ "$(_heal_regs team bob)" = "claude-code|$other" ]
  refute grep -qF 'registration' <<<"$output"
  # A name the roster does not know is never created.
  run _dest_as_session sid-x "$proj" bash "$SKILL_DIR/scripts/inbox.sh" team zed
  [ "$(_heal_member_id team zed)" = "" ]
}

@test "self-repair: a seat in a project on agmsgd with no SessionStart hook installs it" {
  _dest_daemon_ready
  _install_fake_tmux; _under_tmux /tmp/s 4242 %3
  local proj; proj="$(_dest_project)"
  _dest_join team alice "$proj"
  [ ! -e "$proj/.claude/settings.local.json" ]
  run _dest_as_session sid-hook "$proj" bash "$SKILL_DIR/scripts/inbox.sh" team alice
  [ "$status" -eq 0 ]
  grep -qF 'agmsg: this project had no claude-code session hook for agmsgd; installed it' <<<"$output"
  grep -qF "$SKILL_DIR/scripts/session-start.sh" "$proj/.claude/settings.local.json"
  # It records no delivery choice: the project is on agmsgd as before.
  # shellcheck disable=SC1090
  source "$SKILL_DIR/scripts/lib/daemon-state.sh"
  [ -z "$(agmsg_delivery_choice_get claude-code "$proj")" ]
}

@test "self-repair: a Grok seat registered after its session started writes its session witness at its first inbox" {
  _install_fake_tmux; _under_tmux /tmp/s 4242 %3
  local proj; proj="$(_dest_project)"
  export GROK_HOME="$BATS_TEST_TMPDIR/grokhome"; mkdir -p "$GROK_HOME"
  cat > "$GROK_HOME/active_sessions.json" <<JSON
[ {"session_id": "sess-g", "pid": 17031, "pid_start": 1794767213378370, "cwd": "$proj", "opened_at": "2026-11-29T00:00:00Z"} ]
JSON
  env -u TMUX -u TMUX_PANE bash "$SKILL_DIR/scripts/join.sh" team gagent grok-build "$proj" >/dev/null
  [ -z "$(ls "$RUN_DIR"/grok-seat.*.json 2>/dev/null)" ]
  # RUN_DIR unset, as in a Grok tool shell: the witness path is this install's
  # own run directory all the same.
  run bash -c 'cd "$1" && env -u RUN_DIR AGMSG_RESOLVE_PROJECT=0 GROK_SESSION_ID=sess-g bash "$2/scripts/inbox.sh" team gagent' _ "$proj" "$SKILL_DIR"
  [ "$status" -eq 0 ]
  grep -qF 'agmsg: gagent@team had no session witness for this Grok session; wrote it' <<<"$output"
  grep -q '"session_id": "sess-g"' "$RUN_DIR"/grok-seat.*.json
  # Written from a tool call, inside a turn: past the welcome screen. A Stop hook
  # installed during this session would not mark it.
  grep -q '"first_turn_done": true' "$RUN_DIR"/grok-seat.*.json
}

@test "self-repair: SessionStart of a seat with no registration finds it from its own pane and records it" {
  _dest_daemon_ready
  _install_fake_tmux; _under_tmux /tmp/s 4242 %3
  local proj; proj="$(_dest_project)"
  _dest_join team alice "$proj"
  # An earlier session (its process now gone) named the pane and left the seat
  # record; then the roster was rebuilt without this machine's registration.
  (cd "$proj" && env AGMSG_RESOLVE_PROJECT=0 AGMSG_AGENT_PID=999999999 \
    CLAUDE_CODE_SESSION_ID=sid-old CLAUDE_CODE_MESSAGING_SOCKET="uds:/tmp/cc-socks/sid-old.sock" \
    CLAUDE_CONFIG_DIR="$BATS_TEST_TMPDIR/claude" bash "$SKILL_DIR/scripts/inbox.sh" team alice) >/dev/null 2>&1
  _heal_empty_registrations team alice
  rm -f "$RUN_DIR"/seat-ok.*
  run _dest_as_session sid-new "$proj" bash "$SKILL_DIR/scripts/session-start.sh" claude-code "$proj" <<< '{"session_id":"sid-new"}'
  [ "$status" -eq 0 ]
  grep -qF 'agmsg: alice@team had no registration on this machine; registered it as claude-code for this project' <<<"$output"
  [ "$(_heal_regs team alice)" = "claude-code|$proj" ]
  grep -qF 'agmsgd is running and will deliver to this session directly' <<<"$output"
  [ "$(_dest_state team alice)" = ok ]
}

@test "self-repair: a Grok SessionStart with no registration finds the seat from its own pane, registers it and writes the witness" {
  _install_fake_tmux; _under_tmux /tmp/s 4242 %3
  local proj; proj="$(_dest_project)"
  export GROK_HOME="$BATS_TEST_TMPDIR/grokhome"; mkdir -p "$GROK_HOME"
  cat > "$GROK_HOME/active_sessions.json" <<JSON
[ {"session_id": "sess-g2", "pid": 17031, "pid_start": 1794767213378370, "cwd": "$proj", "opened_at": "2026-11-29T00:00:00Z"} ]
JSON
  env -u TMUX -u TMUX_PANE bash "$SKILL_DIR/scripts/join.sh" team gagent grok-build "$proj" >/dev/null
  # An earlier action named the pane; then the roster lost this machine's
  # registration, and no witness is left.
  (cd "$proj" && env AGMSG_RESOLVE_PROJECT=0 GROK_SESSION_ID=sess-old bash "$SKILL_DIR/scripts/inbox.sh" team gagent) >/dev/null 2>&1
  _heal_empty_registrations team gagent
  rm -f "$RUN_DIR"/grok-seat.*.json "$RUN_DIR"/seat-ok.*
  run bash -c 'cd "$1" && env GROK_HOOK_EVENT=SessionStart GROK_SESSION_ID=sess-g2 bash "$2/scripts/internal/grok-session-start.sh" "$1"' _ "$proj" "$SKILL_DIR" <<<'{}'
  [ "$status" -eq 0 ]
  [ "$(_heal_regs team gagent)" = "grok-build|$proj" ]
  grep -q '"session_id": "sess-g2"' "$RUN_DIR"/grok-seat.*.json
  # From the SessionStart hook the session is still on its welcome screen.
  grep -q '"first_turn_done": false' "$RUN_DIR"/grok-seat.*.json
}

@test "self-repair: a Grok witness of another session that is still alive is kept, and this session says so" {
  _install_fake_tmux; _under_tmux /tmp/s 4242 %3
  local proj; proj="$(_dest_project)"
  export GROK_HOME="$BATS_TEST_TMPDIR/grokhome"; mkdir -p "$GROK_HOME"
  # The other session's process: this test's own shell, which is alive.
  cat > "$GROK_HOME/active_sessions.json" <<JSON
[ {"session_id": "sess-old", "pid": $$, "pid_start": 1, "cwd": "$proj", "opened_at": "2026-11-29T00:00:00Z"},
  {"session_id": "sess-new", "pid": 17031, "pid_start": 2, "cwd": "$proj", "opened_at": "2026-11-29T00:01:00Z"} ]
JSON
  env -u TMUX -u TMUX_PANE bash "$SKILL_DIR/scripts/join.sh" team gagent grok-build "$proj" >/dev/null
  (cd "$proj" && env GROK_SESSION_ID=sess-old bash "$SKILL_DIR/scripts/internal/grok-session-start.sh" "$proj" <<<'{}')
  grep -q '"session_id": "sess-old"' "$RUN_DIR"/grok-seat.*.json
  run bash -c 'cd "$1" && env AGMSG_RESOLVE_PROJECT=0 GROK_SESSION_ID=sess-new bash "$2/scripts/inbox.sh" team gagent' _ "$proj" "$SKILL_DIR"
  [ "$status" -eq 0 ]
  grep -qF "agmsg: gagent@team's session witness belongs to another Grok session (pid $$) that is not confirmed gone, so it was kept" <<<"$output"
  grep -q '"session_id": "sess-old"' "$RUN_DIR"/grok-seat.*.json
  # Not consistent, so no stamp: the next action looks again.
  [ ! -e "$RUN_DIR/seat-ok.team__gagent" ]
}

@test "self-repair: a project hook removed after the seat was found consistent is installed again at the next action" {
  _dest_daemon_ready
  _install_fake_tmux; _under_tmux /tmp/s 4242 %3
  local proj; proj="$(_dest_project)"
  _dest_join team alice "$proj"
  _dest_as_session sid-hook "$proj" bash "$SKILL_DIR/scripts/inbox.sh" team alice >/dev/null 2>&1
  [ -f "$RUN_DIR/seat-ok.team__alice" ]
  grep -qF "$SKILL_DIR/scripts/session-start.sh" "$proj/.claude/settings.local.json"
  # Time passes with the roster and the seat record untouched (the stamp is the
  # newest of them), and then only the hook goes.
  sleep 1
  touch "$RUN_DIR/seat-ok.team__alice"
  rm "$proj/.claude/settings.local.json"
  run _dest_as_session sid-hook "$proj" bash "$SKILL_DIR/scripts/inbox.sh" team alice
  [ "$status" -eq 0 ]
  grep -qF 'agmsg: this project had no claude-code session hook for agmsgd; installed it' <<<"$output"
  grep -qF "$SKILL_DIR/scripts/session-start.sh" "$proj/.claude/settings.local.json"
}

@test "self-repair: a Grok type check that fails on the stamped fast path never fails inbox, and drops the stamp" {
  _install_fake_tmux; _under_tmux /tmp/s 4242 %3
  local proj; proj="$(_dest_project)"
  export GROK_HOME="$BATS_TEST_TMPDIR/grokhome"; mkdir -p "$GROK_HOME"
  cat > "$GROK_HOME/active_sessions.json" <<JSON
[ {"session_id": "sess-old", "pid": $$, "pid_start": 1, "cwd": "$proj", "opened_at": "2026-11-29T00:00:00Z"},
  {"session_id": "sess-new", "pid": 17031, "pid_start": 2, "cwd": "$proj", "opened_at": "2026-11-29T00:01:00Z"} ]
JSON
  env -u TMUX -u TMUX_PANE bash "$SKILL_DIR/scripts/join.sh" team gagent grok-build "$proj" >/dev/null
  # The first session's own inbox writes its witness and stamps the seat.
  run bash -c 'cd "$1" && env AGMSG_RESOLVE_PROJECT=0 GROK_SESSION_ID=sess-old bash "$2/scripts/inbox.sh" team gagent' _ "$proj" "$SKILL_DIR"
  [ "$status" -eq 0 ]
  [ -f "$RUN_DIR/seat-ok.team__gagent" ]
  # A second session acts while the first is alive: the type check fails on the
  # fast path, the command still succeeds, the witness stays, the stamp goes.
  run bash -c 'cd "$1" && env AGMSG_RESOLVE_PROJECT=0 GROK_SESSION_ID=sess-new bash "$2/scripts/inbox.sh" team gagent' _ "$proj" "$SKILL_DIR"
  [ "$status" -eq 0 ]
  grep -qF 'No new messages.' <<<"$output"
  grep -q '"session_id": "sess-old"' "$RUN_DIR"/grok-seat.*.json
  [ ! -e "$RUN_DIR/seat-ok.team__gagent" ]
}
