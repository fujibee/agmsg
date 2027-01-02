#!/usr/bin/env bats

# Terminal driver axis (v1) — registry resolution, record scheme, and the four
# drivers' ops, exercised against fake `tmux`/`herdr` binaries on PATH that
# record their argv. No real tmux server is started and no real herdr pane is
# touched (frame: the machine's tmux server must not start; live-CLI argv for
# herdr agent-prompt / pane-read is verified separately by the live matrix).
#
# The ops are sourced shell functions, so env is set via export/unset in the
# test (bats runs each test in its own subshell, so it does not leak) rather than
# `env VAR=... func` (env cannot invoke a function).

load test_helper

setup() {
  setup_test_env
  # Pin bare instance-id keying (#93): no test here is about agent-pid
  # resolution, and with no agent ancestor (CI) the ps walk to pid 1 finds
  # nothing anyway, at about 30 ps calls per join.sh. Deterministic under an
  # agent process too.
  export AGMSG_AGENT_PID=""
  export SKILL_DIR="$TEST_SKILL_DIR"
  export AGMSG_PLUGIN_DIRS=""
  export FAKEBIN="$TEST_SKILL_DIR/fakebin"
  export ARGV_LOG="$TEST_SKILL_DIR/argv.log"
  mkdir -p "$FAKEBIN"
  : > "$ARGV_LOG"
  # A clean env baseline; individual tests opt into TMUX / HERDR_ENV.
  unset TMUX TMUX_PANE HERDR_ENV HERDR_PANE_ID HERDR_SOCKET_PATH HERDR_WORKSPACE_ID AGMSG_TERMINAL
  export HERDR_SOCKET_PATH="$TEST_SKILL_DIR/herdr.sock"
  # #1095's harness default (AGMSG_SELF_NAME=off, test_helper.bash) protects a
  # test from touching a REAL terminal it happens to inherit -- this file's
  # own baseline above already does that job independently (no real TMUX/HERDR
  # ever reaches a test here; every test that wants one exports it AFTER this
  # point, pointed at a fake on $FAKEBIN). This file's whole subject is the
  # naming primitive itself, exercised in-process against that fake, so it
  # opts back into the primitive's own default (on) rather than inheriting
  # the harness's off, the same way test_self_name.bats and
  # test_self_rename.bats already do.
  unset AGMSG_SELF_NAME
  # shellcheck disable=SC1090
  source "$SKILL_DIR/scripts/lib/terminal-registry.sh"
}

teardown() { teardown_test_env; }

# One definition, in test_helper.bash: the watcher and delivery suites drive the
# terminal layer too now (#1044).
_install_fake_tmux() { agmsg_install_fake_tmux; }

# Install and trust a fourth terminal driver. Its priority puts it after herdr
# and before tmux, so every resolver can prove that it discovers manifests
# instead of consulting a built-in name list.
_install_external_terminal() {
  local d="$SKILL_DIR/plugins/terminals/probe"
  mkdir -p "$d"
  cat > "$d/terminal.conf" <<'EOF'
name=probe
priority=15
backend=test probe
capabilities=name
EOF
  cat > "$d/ops.sh" <<'EOF'
terminal_check() { echo ok; }
terminal_describe() { echo name=probe; }
terminal_detect() { printf 'probe-pane\n'; }
terminal_spawn() { printf 'probe-spawned\n'; }
terminal_despawn() { :; }
terminal_pane_state() { echo present; }
terminal_peek() { :; }
terminal_poke() { :; }
terminal_where() { echo probe-container; }
terminal_arrange() { echo unchanged; }
terminal_name() { :; }
terminal_find_by_label() { printf 'probe-pane\n'; }
terminal_label_of() { printf 'testteam:alice\n'; }
EOF
  agmsg_driver_trust terminals probe "$d"
}

# A fake `herdr` that logs argv and returns canned JSON/text for session <sid>.
_install_fake_herdr() {
  local sid="${1:-}"
  cat > "$FAKEBIN/herdr" <<EOF
#!/usr/bin/env bash
{ printf 'herdr'; for a in "\$@"; do printf ' [%s]' "\$a"; done; printf '\n'; } >> "$ARGV_LOG"
if [ "\$1" = agent ] && [ "\$2" = list ]; then
  # REAL herdr 0.8.0 shape (measured read-only): a { id, result:{ type, agents:[] } }
  # wrapper; each entry has agent_session as an OBJECT whose .value is the session
  # id, and pane_id as a top-level scalar sibling. Keeping the fixture faithful to
  # this is what the drift control below pins — a scalar agent_session was green
  # while resolving nothing on the real machine.
  printf '{"id":"1","result":{"type":"list","agents":[{"agent":"claude","agent_session":{"agent":"claude","kind":"id","source":"herdr:claude","value":"%s"},"pane_id":"wC:p4","display_agent":"team:alice","name":"a-key"}]}}\n' "$sid"
elif [ "\$1" = pane ] && [ "\$2" = split ]; then
  echo '{"result":{"pane":{"pane_id":"wC:p9"}}}'
elif [ "\$1" = agent ] && [ "\$2" = get ]; then
  if [ "\${HERDR_AGENT_GET_FAIL:-}" = 1 ]; then echo '{"error":{"code":"agent_not_found"}}' >&2; exit 1; fi
  if [ -n "\${HERDR_AGENT_GET_JSON:-}" ]; then printf '%s\n' "\$HERDR_AGENT_GET_JSON"; exit 0; fi
  printf '{"result":{"agent":{"pane_id":"%s","name":"%s"}}}\n' "\$3" "\${HERDR_AGENT_NAME:-}"
elif [ "\$1" = pane ] && [ "\$2" = get ]; then
  echo '{"result":{"pane":{"terminal_id":"term_naming"}}}'
elif [ "\$1" = tab ] && [ "\$2" = create ]; then
  echo '{"result":{"root_pane":{"pane_id":"wD:p1"}}}'
elif [ "\$1" = pane ] && [ "\$2" = read ]; then
  printf 'herdr visible text\n'
elif [ "\$1" = pane ] && [ "\$2" = rename ]; then
  exit "\${HERDR_PANE_RENAME_RC:-0}"
elif [ "\$1" = agent ] && [ "\$2" = rename ]; then
  # The key rename. Failable per test (HERDR_AGENT_RENAME_RC), because "does it
  # fire when it should" and "does it answer ok when it failed" are different
  # questions and only the first one had a control.
  exit "\${HERDR_AGENT_RENAME_RC:-0}"
elif [ "\$1" = pane ] && [ "\$2" = process-info ]; then
  # Nested-terminal tests (#1981) steer this answer: fail / garbage / spaced JSON, or
  # a chosen shell pid (default 7, which is never an ancestor of the test).
  [ "\${FAKE_HERDR_PI_MODE:-}" = fail ] && exit 1
  [ "\${FAKE_HERDR_PI_MODE:-}" = partialfail ] && { printf '{"result":{"process_info":{"shell_pid":%s}}}\n' "\${FAKE_HERDR_SHELL_PID:-7}"; exit 1; }
  [ "\${FAKE_HERDR_PI_MODE:-}" = garbage ] && { echo '{"result":{"process_info":{"shell_pid":"x"}}}'; exit 0; }
  [ "\${FAKE_HERDR_PI_MODE:-}" = spaced ] && { printf '{ "result" : { "process_info" : { "shell_pid" : %s } } }\n' "\${FAKE_HERDR_SHELL_PID:-7}"; exit 0; }
  [ -n "\${FAKE_HERDR_SHELL_PID:-}" ] && { printf '{"result":{"process_info":{"shell_pid":%s,"foreground_process_group_id":%s}}}\n' "\$FAKE_HERDR_SHELL_PID" "\$FAKE_HERDR_SHELL_PID"; exit 0; }
  # requirement 1 gate: a READY pane (foreground pgid == shell pid) so terminal_spawn
  # proceeds to type. Overridable per test via HERDR_PROCESS_INFO_RESPONSE.
  if [ -n "\${HERDR_PROCESS_INFO_RESPONSE:-}" ]; then printf '%s\n' "\$HERDR_PROCESS_INFO_RESPONSE"
  else echo '{"result":{"process_info":{"shell_pid":7,"foreground_process_group_id":7}}}'; fi
fi
exit 0
EOF
  chmod +x "$FAKEBIN/herdr"
  export PATH="$FAKEBIN:$PATH"
  export HERDR_SOCKET_PATH="$TEST_SKILL_DIR/herdr.sock"
}

# A herdr whose `agent list` ERRORS (stands in for herdr-absent/errored).
_fake_herdr_list_fails() {
  printf '#!/usr/bin/env bash\n[ "$1" = agent ] && [ "$2" = list ] && exit 1\nexit 0\n' > "$FAKEBIN/herdr"
  chmod +x "$FAKEBIN/herdr"; export PATH="$FAKEBIN:$PATH"
}
# A herdr whose `agent list` answers with a valid EMPTY agents array (real wrapper
# shape, zero live agents) — the ONLY shape that means "answered, not among agents".
_fake_herdr_list_empty() {
  printf '#!/usr/bin/env bash\n[ "$1" = agent ] && [ "$2" = list ] && { echo '\''{"id":"1","result":{"type":"list","agents":[]}}'\''; exit 0; }\nexit 0\n' > "$FAKEBIN/herdr"
  chmod +x "$FAKEBIN/herdr"; export PATH="$FAKEBIN:$PATH"
}
# A herdr whose `agent list` EXITS 0 but prints NON-JSON garbage. Exit-0 bytes are
# not proof of a readable agent set: this must classify as "could not answer"
# (return 2), NOT "answered, no match".
_fake_herdr_list_garbage() {
  printf '#!/usr/bin/env bash\n[ "$1" = agent ] && [ "$2" = list ] && { echo "not json at all"; exit 0; }\nexit 0\n' > "$FAKEBIN/herdr"
  chmod +x "$FAKEBIN/herdr"; export PATH="$FAKEBIN:$PATH"
}
# A herdr whose `agent list` EXITS 0 with VALID JSON but an UNRECOGNIZED schema (no
# agents array at any candidate path). A successful json_each on this returns 0 rows
# — so it must NOT be downgraded to "answered, not among"; it is "could not answer".
# arg 1 selects the payload: 'obj' -> {}, 'wrap' -> {"unknown":[]}.
_fake_herdr_list_unknown_schema() {
  local payload='{}'
  [ "${1:-}" = wrap ] && payload='{"unknown":[]}'
  printf '#!/usr/bin/env bash\n[ "$1" = agent ] && [ "$2" = list ] && { echo '\''%s'\''; exit 0; }\nexit 0\n' "$payload" > "$FAKEBIN/herdr"
  chmod +x "$FAKEBIN/herdr"; export PATH="$FAKEBIN:$PATH"
}
# A herdr whose `agent list` MIXES a well-formed entry (session <well_sid>, pane
# wA:p1) with a MALFORMED one (agent_session as a scalar). Absence cannot be claimed
# against this array — the searched session could be the unread malformed entry — so
# a no-match must be did-not-answer, not not-among. A match on the well-formed entry
# is still decisive.
_fake_herdr_list_mixed() {
  local well_sid="${1:-sess-OTHER}"
  printf '#!/usr/bin/env bash\n[ "$1" = agent ] && [ "$2" = list ] && { echo '\''{"id":"1","result":{"type":"list","agents":[{"agent":"claude","agent_session":{"agent":"claude","kind":"id","source":"herdr:claude","value":"%s"},"pane_id":"wA:p1"},{"agent":"codex","agent_session":"scalar-broken","pane_id":"wB:p2"}]}}'\''; exit 0; }\nexit 0\n' "$well_sid" > "$FAKEBIN/herdr"
  chmod +x "$FAKEBIN/herdr"; export PATH="$FAKEBIN:$PATH"
}
# A herdr whose `agent list` MIXES a well-formed OTHER-session entry with a MALFORMED
# entry that DOES carry agent_session.value=<target_sid> but a NUMERIC pane_id (not
# text). The malformed entry is excluded from the well-formed set, so the search must
# NOT return its 123 pane — a weaker search predicate (agent_session object + value
# only) would. No match among well-formed + a malformed sibling -> did-not-answer.
_fake_herdr_list_numeric_pane() {
  local target_sid="${1:-sess-mine}"
  printf '#!/usr/bin/env bash\n[ "$1" = agent ] && [ "$2" = list ] && { echo '\''{"id":"1","result":{"type":"list","agents":[{"agent":"claude","agent_session":{"agent":"claude","kind":"id","source":"herdr:claude","value":"sess-OTHER"},"pane_id":"wA:p1"},{"agent":"codex","agent_session":{"agent":"codex","kind":"id","source":"herdr:codex","value":"%s"},"pane_id":123}]}}'\''; exit 0; }\nexit 0\n' "$target_sid" > "$FAKEBIN/herdr"
  chmod +x "$FAKEBIN/herdr"; export PATH="$FAKEBIN:$PATH"
}
# A herdr whose `agent list` mixes a well-formed agent entry (session <sid>, pane
# w1:p4) with a BARE PANE that has NO agent_session at all (pane w5:p3). Measured on
# the real machine: a session-less pane is a NORMAL herdr member, not schema drift.
# Its membership IS decidable (it definitely is not the target), so an absent target
# must be not-among — NOT did-not-answer.
_fake_herdr_list_bare_pane() {
  local sid="${1:-sess-OTHER}"
  # The MEASURED session-less pane (live herdr, raw JSON): the agent_session
  # KEY is ABSENT entirely. B recognizes it by STRUCTURE, not by agent_status's value:
  # the pane carries the herdr-pane identity anchor (agent, terminal_id, tab_id,
  # workspace_id — measured always-present) and every field is a SCALAR. agent_status
  # here is "working" ON PURPOSE — the old code pinned "done" and this pane, alive but
  # not finished, then fell out of B (round-8 twice); the structural predicate takes it.
  printf '#!/usr/bin/env bash\n[ "$1" = agent ] && [ "$2" = list ] && { echo '\''{"id":"1","result":{"type":"list","agents":[{"agent":"claude","agent_session":{"agent":"claude","kind":"id","source":"herdr:claude","value":"%s"},"pane_id":"w1:p4","terminal_id":"tm0","tab_id":"t0","workspace_id":"w0"},{"agent":"codex","agent_status":"working","cwd":"/x","focused":false,"revision":3,"state_change_seq":9,"tab_id":"t1","terminal_id":"tm1","terminal_title":"x","workspace_id":"w1","pane_id":"w5:p3"}]}}'\''; exit 0; }\nexit 0\n' "$sid" > "$FAKEBIN/herdr"
  chmod +x "$FAKEBIN/herdr"; export PATH="$FAKEBIN:$PATH"
}
# A herdr whose `agent list` pairs a well-formed OTHER-session entry with a raw
# caller-supplied second entry (JSON object literal). Lets a test drive the A/B
# decidability boundary: an entry that is neither a session entry (A) nor a
# positively-recognized bare pane (B) must make an absent target did-not-answer.
_fake_herdr_list_plus() {
  local raw="${1:-{\}}"
  printf '#!/usr/bin/env bash\n[ "$1" = agent ] && [ "$2" = list ] && { echo '\''{"id":"1","result":{"type":"list","agents":[{"agent":"claude","agent_session":{"agent":"claude","kind":"id","source":"herdr:claude","value":"sess-OTHER"},"pane_id":"w1:p4"},%s]}}'\''; exit 0; }\nexit 0\n' "$raw" > "$FAKEBIN/herdr"
  chmod +x "$FAKEBIN/herdr"; export PATH="$FAKEBIN:$PATH"
}
# A herdr whose `agent list` has ONE entry: well-formed agent_session (value=<sid>)
# and a caller-supplied pane_id VALUE. Lets a test drive the pane-id grammar: a
# '|' or newline pane_id must be rejected (did-not-answer, and must not corrupt the
# '|'-framed / one-line read), while a real measured form (w1:p4) resolves.
_fake_herdr_list_one_pane() {
  local sid="${1:-sess-mine}" pane="${2:-w1:p4}"
  printf '#!/usr/bin/env bash\n[ "$1" = agent ] && [ "$2" = list ] && { echo '\''{"id":"1","result":{"type":"list","agents":[{"agent":"claude","agent_session":{"agent":"claude","kind":"id","source":"herdr:claude","value":"%s"},"pane_id":"%s"}]}}'\''; exit 0; }\nexit 0\n' "$sid" "$pane" > "$FAKEBIN/herdr"
  chmod +x "$FAKEBIN/herdr"; export PATH="$FAKEBIN:$PATH"
}
# A herdr whose `agent list` uses the OLD wrong shape: agent_session as a SCALAR.
# The real herdr nests it as an object under .value; this fixture must resolve
# NOTHING (the drift control — a scalar shape was green on the mock while resolving
# zero panes on the real machine).
_fake_herdr_list_scalar_session() {
  local sid="${1:-}"
  printf '#!/usr/bin/env bash\n[ "$1" = agent ] && [ "$2" = list ] && { echo '\''{"id":"1","result":{"type":"list","agents":[{"agent_session":"%s","pane_id":"wC:p4"}]}}'\''; exit 0; }\nexit 0\n' "$sid" > "$FAKEBIN/herdr"
  chmod +x "$FAKEBIN/herdr"; export PATH="$FAKEBIN:$PATH"
}
# A herdr whose `agent list` has TWO well-formed entries (#1485): lets a test
# put two DIFFERENT sessions on the map at once, each at its own pane, so a
# claimant's session can be shown live at ONE specific pane while a different
# seat's own session is live at another (or the same). Pass "" as a sid to
# omit that entry entirely (session not among the live agents at all).
_fake_herdr_list_two_sessions() {   # <sid1> <pane1> <sid2> <pane2>
  local sid1="$1" pane1="$2" sid2="$3" pane2="$4" entries="" sep=""
  if [ -n "$sid1" ]; then
    entries="{\"agent\":\"a\",\"agent_session\":{\"agent\":\"a\",\"kind\":\"id\",\"source\":\"herdr:a\",\"value\":\"$sid1\"},\"pane_id\":\"$pane1\"}"
    sep=","
  fi
  if [ -n "$sid2" ]; then
    entries="$entries$sep{\"agent\":\"b\",\"agent_session\":{\"agent\":\"b\",\"kind\":\"id\",\"source\":\"herdr:b\",\"value\":\"$sid2\"},\"pane_id\":\"$pane2\"}"
  fi
  cat > "$FAKEBIN/herdr" <<EOF
#!/usr/bin/env bash
if [ "\$1" = agent ] && [ "\$2" = list ]; then
  printf '%s\n' '{"id":"1","result":{"type":"list","agents":[$entries]}}'
elif [ "\$1" = agent ] && [ "\$2" = get ]; then
  printf '{"result":{"agent":{"pane_id":"%s"}}}\n' "\$3"
fi
exit 0
EOF
  chmod +x "$FAKEBIN/herdr"; export PATH="$FAKEBIN:$PATH"
}

# A fake `orca` that logs argv and returns canned JSON for `terminal show` and
# `terminal read`, shaped like the real 1.4.206 responses measured directly
# against real orca instances.
#   present  a live, connected terminal
#   gone     a terminal that existed and was closed (positively confirmed:
#            connected:false, orphaned:true, exitCause present)
#   stale    a handle orca does not recognize at all — show/read answer
#            ok:false, error code terminal_handle_stale, exit 1 (measured:
#            this is the SAME shape orca gives for "never existed" as for
#            "already closed" in the version measured, which is exactly why
#            pane_state must never read this as `gone`)
#   badjson  the CLI printed something that is not JSON at all
#   runtime_unavailable  the Orca APP process is dead but its terminal daemon
#            survives (measured 2026-09-23, feasibility doc Fourth pass (g)):
#            every call still EXITS 0, but answers ok:false with this error
#            code — the whole runtime is unreachable, not this one terminal.
#   tail_empty/tail_missing/tail_null/tail_object/tail_scalar  read answers
#            ok:true but `$.result.terminal.tail` is, respectively, a
#            genuinely empty array (the only one of these that must SUCCEED,
#            with empty stdout), absent, JSON null, an object, or a scalar
#            string — review (#1439): ok:true alone does not prove tail is the
#            array terminal_peek promises to emit; every non-array shape here
#            must be rejected before json_each ever sees it.
#   tail_bad_element  tail IS an array, but its second element is an object,
#            not a string — review (#1439): json_type=array on the outer
#            value does not prove every ELEMENT is a line of text.
#   send_ok  `terminal send` answers ok:true AND result.send.accepted:true
#            (poke success)
#   send_fail  `terminal send` answers ok:false with an unrelated error code
#            (poke's answered-but-failed path, distinct from runtime_unavailable)
#   send_badjson  `terminal send` prints something that is not JSON at all
#   send_accepted_false  ok:true but result.send.accepted:false — review
#            (#1443): ok:true is only the envelope succeeding, not proof the
#            bytes reached the pane; this must fail closed, not report ok
#   send_accepted_missing  ok:true but result.send has no accepted key at all
#            — same failure as send_accepted_false, different shape
#   identity_present_draft_present  show has agentIdentity:"claude"; read has
#            draft:"hello draft" — terminal_input_draft's success path
#   identity_present_draft_absent  show has agentIdentity:"claude"; read's
#            JSON has no draft key at all (idle or candidate-suggestion state)
#   identity_present_draft_multiline  draft is "line one\nline two\n" (embeds
#            a newline AND ends in one) — review (#1443): raw stdout +
#            command substitution strips every trailing newline, so this
#            exact value must survive only through base64 encoding
#   identity_present_draft_null/object/number  draft IS present but its JSON
#            type is not a string — review (#1443): _orca_json_field alone
#            folds all of these to "", which would report a malformed
#            response as a confirmed, decided empty box
#   identity_absent  show answers ok:true but reports no agentIdentity field —
#            terminal_input_draft must not call `read` at all in this case
#   list_two/list_bad_element/list_malformed_handle/list_empty_handle/
#   list_dup_handle/list_unreachable  terminal_enumerate_panes fixtures (#1441)
#   create_fails/create_no_handle/create_bad_handle/create_proc_fails
#   rename_fails/rename_proc_fails  terminal_spawn/terminal_name fixtures (#1440)
#   close_proc_fails_but_gone  terminal_despawn fixture (#1440)
_install_fake_orca() {
  local mode="${1:-present}" show_json show_rc=0 read_json read_rc=0 \
    list_json='{"ok":true,"result":{"terminals":[]}}' list_rc=0 \
    send_json='{"ok":true,"result":{"send":{"accepted":true}}}' send_rc=0
  local create_json='{"ok":true,"result":{"terminal":{"handle":"term_11111111-2222-3333-4444-555555555555"}}}' create_rc=0
  local close_json='{"ok":true,"result":{"close":{"handle":"term_abc123","ptyKilled":true}}}' close_rc=0
  local rename_json='{"ok":true,"result":{}}' rename_rc=0
  case "$mode" in
    present)
      show_json='{"ok":true,"result":{"terminal":{"connected":true,"writable":true,"tabId":"tab-1"}}}'
      read_json='{"ok":true,"result":{"terminal":{"tail":["orca visible line one","orca visible line two"]}}}'
      ;;
    gone)
      show_json='{"ok":true,"result":{"terminal":{"connected":false,"writable":false,"orphaned":true,"tabId":"tab-1","exitCause":{"kind":"operator_close"}}}}'
      read_json='{"ok":false,"error":{"code":"terminal_not_writable"}}'
      read_rc=1
      ;;
    stale)
      show_json='{"ok":false,"error":{"code":"terminal_handle_stale"}}'
      show_rc=1
      read_json='{"ok":false,"error":{"code":"terminal_handle_stale"}}'
      read_rc=1
      ;;
    runtime_unavailable)
      show_json='{"ok":false,"error":{"code":"runtime_unavailable"}}'
      read_json='{"ok":false,"error":{"code":"runtime_unavailable"}}'
      send_json='{"ok":false,"error":{"code":"runtime_unavailable"}}'
      ;;
    badjson)
      show_json='not json at all'
      read_json='not json at all'
      ;;
    tail_empty)
      show_json='{"ok":true,"result":{"terminal":{"connected":true,"tabId":"tab-1"}}}'
      read_json='{"ok":true,"result":{"terminal":{"tail":[]}}}'
      ;;
    tail_missing)
      show_json='{"ok":true,"result":{"terminal":{"connected":true,"tabId":"tab-1"}}}'
      read_json='{"ok":true,"result":{"terminal":{}}}'
      ;;
    tail_null)
      show_json='{"ok":true,"result":{"terminal":{"connected":true,"tabId":"tab-1"}}}'
      read_json='{"ok":true,"result":{"terminal":{"tail":null}}}'
      ;;
    tail_object)
      show_json='{"ok":true,"result":{"terminal":{"connected":true,"tabId":"tab-1"}}}'
      read_json='{"ok":true,"result":{"terminal":{"tail":{}}}}'
      ;;
    tail_scalar)
      show_json='{"ok":true,"result":{"terminal":{"connected":true,"tabId":"tab-1"}}}'
      read_json='{"ok":true,"result":{"terminal":{"tail":"not an array"}}}'
      ;;
    tail_bad_element)
      show_json='{"ok":true,"result":{"terminal":{"connected":true,"tabId":"tab-1"}}}'
      read_json='{"ok":true,"result":{"terminal":{"tail":["a real line",{"x":1}]}}}'
      ;;
    list_two)
      list_json='{"ok":true,"result":{"terminals":[{"handle":"term_11111111-1111-1111-1111-111111111111","executionHostId":"local"},{"handle":"term_22222222-2222-2222-2222-222222222222","executionHostId":"local"}]}}'
      ;;
    list_bad_element)
      list_json='{"ok":true,"result":{"terminals":[{"handle":"term_11111111-1111-1111-1111-111111111111"},{"nope":true}]}}'
      ;;
    list_malformed_handle)
      list_json='{"ok":true,"result":{"terminals":[{"handle":"term_11111111-1111-1111-1111-111111111111"},{"handle":"not-a-uuid"}]}}'
      ;;
    list_empty_handle)
      list_json='{"ok":true,"result":{"terminals":[{"handle":"term_11111111-1111-1111-1111-111111111111"},{"handle":""}]}}'
      ;;
    list_dup_handle)
      list_json='{"ok":true,"result":{"terminals":[{"handle":"term_11111111-1111-1111-1111-111111111111"},{"handle":"term_11111111-1111-1111-1111-111111111111"}]}}'
      ;;
    list_unreachable)
      list_json='{"ok":false,"error":{"code":"runtime_unavailable"}}'
      ;;
    # Write-op modes below reuse `present`'s show/read (mostly irrelevant to
    # what they test) and vary only the one JSON their own test cares about.
    create_fails)
      show_json='{"ok":true,"result":{"terminal":{"connected":true,"writable":true,"tabId":"tab-1"}}}'
      create_json='{"ok":false,"error":{"code":"worktree_not_found"}}'
      ;;
    create_no_handle)
      show_json='{"ok":true,"result":{"terminal":{"connected":true,"writable":true,"tabId":"tab-1"}}}'
      create_json='{"ok":true,"result":{"terminal":{}}}'
      ;;
    create_bad_handle)
      show_json='{"ok":true,"result":{"terminal":{"connected":true,"writable":true,"tabId":"tab-1"}}}'
      create_json='{"ok":true,"result":{"terminal":{"handle":"term_bad\u0007handle"}}}'
      ;;
    create_proc_fails)
      show_json='{"ok":true,"result":{"terminal":{"connected":true,"writable":true,"tabId":"tab-1"}}}'
      create_json='{"ok":false,"error":{"code":"internal_error"}}'
      create_rc=1
      ;;
    rename_fails)
      show_json='{"ok":true,"result":{"terminal":{"connected":true,"writable":true,"tabId":"tab-1"}}}'
      rename_json='{"ok":false,"error":{"code":"terminal_handle_stale"}}'
      ;;
    rename_proc_fails)
      show_json='{"ok":true,"result":{"terminal":{"connected":true,"writable":true,"tabId":"tab-1"}}}'
      rename_json='{"ok":false,"error":{"code":"internal_error"}}'
      rename_rc=1
      ;;
    close_proc_fails_but_gone)
      # The design point being pinned: close's own exit status must NOT
      # matter — despawn always proceeds to check pane_state afterward.
      show_json='{"ok":true,"result":{"terminal":{"connected":false,"writable":false,"orphaned":true,"tabId":"tab-1","exitCause":{"kind":"operator_close"}}}}'
      close_json='{"ok":false,"error":{"code":"internal_error"}}'
      close_rc=1
      ;;
    send_ok)
      send_json='{"ok":true,"result":{"send":{"accepted":true,"bytesWritten":5}}}'
      ;;
    send_fail)
      send_json='{"ok":false,"error":{"code":"terminal_not_writable"}}'
      ;;
    send_badjson)
      send_json='not json at all'
      ;;
    send_accepted_false)
      send_json='{"ok":true,"result":{"send":{"accepted":false,"bytesWritten":0}}}'
      ;;
    send_accepted_missing)
      send_json='{"ok":true,"result":{"send":{"bytesWritten":0}}}'
      ;;
    identity_present_draft_present)
      show_json='{"ok":true,"result":{"terminal":{"connected":true,"tabId":"tab-1","agentIdentity":"claude"}}}'
      read_json='{"ok":true,"result":{"terminal":{"tail":["❯"],"draft":"hello draft"}}}'
      ;;
    identity_present_draft_absent)
      show_json='{"ok":true,"result":{"terminal":{"connected":true,"tabId":"tab-1","agentIdentity":"claude"}}}'
      read_json='{"ok":true,"result":{"terminal":{"tail":["❯ Try \"fix lint errors\""]}}}'
      ;;
    identity_present_draft_multiline)
      show_json='{"ok":true,"result":{"terminal":{"connected":true,"tabId":"tab-1","agentIdentity":"claude"}}}'
      read_json='{"ok":true,"result":{"terminal":{"tail":["❯"],"draft":"line one\nline two\n"}}}'
      ;;
    identity_present_draft_null)
      show_json='{"ok":true,"result":{"terminal":{"connected":true,"tabId":"tab-1","agentIdentity":"claude"}}}'
      read_json='{"ok":true,"result":{"terminal":{"tail":["❯"],"draft":null}}}'
      ;;
    identity_present_draft_object)
      show_json='{"ok":true,"result":{"terminal":{"connected":true,"tabId":"tab-1","agentIdentity":"claude"}}}'
      read_json='{"ok":true,"result":{"terminal":{"tail":["❯"],"draft":{}}}}'
      ;;
    identity_present_draft_number)
      show_json='{"ok":true,"result":{"terminal":{"connected":true,"tabId":"tab-1","agentIdentity":"claude"}}}'
      read_json='{"ok":true,"result":{"terminal":{"tail":["❯"],"draft":42}}}'
      ;;
    identity_absent)
      show_json='{"ok":true,"result":{"terminal":{"connected":true,"tabId":"tab-1"}}}'
      read_json='{"ok":true,"result":{"terminal":{"tail":["should never be read"],"draft":"should never be seen"}}}'
      ;;
  esac
  cat > "$FAKEBIN/orca" <<EOF
#!/usr/bin/env bash
{ printf 'orca'; for a in "\$@"; do printf ' [%s]' "\$a"; done; printf '\n'; } >> "$ARGV_LOG"
if [ "\$1" = terminal ] && [ "\$2" = show ]; then
  echo '$show_json'
  exit $show_rc
elif [ "\$1" = terminal ] && [ "\$2" = read ]; then
  echo '$read_json'
  exit $read_rc
elif [ "\$1" = terminal ] && [ "\$2" = list ]; then
  echo '$list_json'
  exit $list_rc
elif [ "\$1" = terminal ] && [ "\$2" = create ]; then
  echo '$create_json'
  exit $create_rc
elif [ "\$1" = terminal ] && [ "\$2" = close ]; then
  echo '$close_json'
  exit $close_rc
elif [ "\$1" = terminal ] && [ "\$2" = rename ]; then
  echo '$rename_json'
  exit $rename_rc
elif [ "\$1" = terminal ] && [ "\$2" = send ]; then
  echo '$send_json'
  exit $send_rc
fi
exit 0
EOF
  chmod +x "$FAKEBIN/orca"
  export PATH="$FAKEBIN:$PATH"
}

# --- resolution -------------------------------------------------------------

@test "resolve: falls back to plain when neither tmux nor herdr is present" {
  run agmsg_terminal_resolve_name "sess-x"
  [ "$status" -eq 0 ]
  [ "$output" = "$(printf 'plain\t-')" ]
}

# The self id carries the SERVER, not just the pane: `<socket>:%N`. A pane id is
# not unique across tmux servers (measured — two servers both holding %0), so an
# id without its socket cannot be asked "are you still there?" of the right
# authority, and a wrong answer deletes a live member's placement record (#1051).
# $TMUX is "<socket-path>,<pid>,<session>"; the first field is the socket.
@test "resolve: picks tmux from \$TMUX and returns socket-qualified \$TMUX_PANE (#1051)" {
  _install_fake_tmux
  export TMUX="/tmp/sock,1,0" TMUX_PANE="%4"
  run agmsg_terminal_resolve_name "sess-x"
  [ "$status" -eq 0 ]
  [ "$output" = "$(printf 'tmux\t/tmp/sock:%%4')" ]
}

@test "resolve: picks herdr from HERDR_ENV and resolves the pane from the session id" {
  _install_fake_herdr "sess-abc"
  export HERDR_ENV=1
  run agmsg_terminal_resolve_name "sess-abc"
  [ "$status" -eq 0 ]
  [ "$output" = "$(printf 'herdr\t%s:wC:p4' "$HERDR_SOCKET_PATH")" ]
}

@test "resolve: detection order puts herdr before tmux when both env are present" {
  _install_fake_tmux
  _install_fake_herdr "sess-abc"
  export TMUX="/tmp/sock,1,0" TMUX_PANE="%4" HERDR_ENV=1
  run agmsg_terminal_resolve_name "sess-abc"
  [ "$status" -eq 0 ]
  [ "$output" = "$(printf 'herdr\t%s:wC:p4' "$HERDR_SOCKET_PATH")" ]
}

@test "self env asks registered drivers in nesting order and keeps unknown distinct from n/a" {
  unset TMUX TMUX_PANE HERDR_ENV HERDR_PANE_ID HERDR_SOCKET_PATH TERM_PROGRAM ORCA_TERMINAL_HANDLE
  [ -z "$(agmsg_terminal_self_env)" ] || return 1

  export TERM_PROGRAM=Apple_Terminal
  [ -z "$(agmsg_terminal_self_env)" ] || return 1

  # Self-env order is independent of the resolver's global priorities (orca,
  # herdr, tmux). A process inside the tmux pane (its pane shell is an ancestor,
  # #1981) is located by tmux even though it carries the herdr environment too.
  touch "$TEST_SKILL_DIR/herdr.sock"
  _install_fake_tmux
  _install_fake_herdr "x"
  export PATH="$FAKEBIN:$PATH" FAKE_TMUX_PANE_PID="$$"
  export TMUX="/tmp/tmux-self,321,0" TMUX_PANE='%4'
  export HERDR_ENV=1 HERDR_SOCKET_PATH="$TEST_SKILL_DIR/herdr.sock" HERDR_PANE_ID='w1:p2'
  export TERM_PROGRAM=Orca ORCA_TERMINAL_HANDLE='term_ea11f227-ca2c-44b0-a3e6-75c62b9f20ba'
  run agmsg_terminal_self_env
  [ "$status" -eq 0 ] || return 1
  [ "$output" = "$(printf 'tmux\t/tmp/tmux-self:%%4\tpid=321')" ] || return 1

  export TMUX='/tmp/tmux-self,not-a-pid,0'
  run agmsg_terminal_self_env
  [ "$status" -eq 0 ] || return 1
  [ "$output" = 'unknown:tmux:tmux_pid_malformed' ] || return 1

  unset TMUX TMUX_PANE
  run agmsg_terminal_self_env
  [ "$status" -eq 0 ] || return 1
  case "$output" in "herdr"$'\t'"$HERDR_SOCKET_PATH:w1:p2"$'\t'sock=*) ;; *) return 1 ;; esac

  unset HERDR_PANE_ID
  run agmsg_terminal_self_env
  [ "$status" -eq 0 ] || return 1
  [ "$output" = 'unknown:herdr:herdr_pane_id_unset' ] || return 1
  export HERDR_PANE_ID='w1:p2'

  unset HERDR_ENV HERDR_PANE_ID HERDR_SOCKET_PATH
  run agmsg_terminal_self_env
  [ "$status" -eq 0 ] || return 1
  [ "$output" = "$(printf 'orca\tterm_ea11f227-ca2c-44b0-a3e6-75c62b9f20ba\tn/a:no_generation')" ] || return 1

  # A trusted external hook with no self_env_order defaults last, even when
  # its ordinary detection priority would put it first.
  _install_external_terminal
  local probe_dir="$SKILL_DIR/plugins/terminals/probe"
  cat > "$probe_dir/terminal.conf" <<'EOF'
name=probe
priority=1
backend=test probe
capabilities=name
EOF
  printf 'terminal_self_env() { printf "probe-pane\\n"; }\n' >> "$probe_dir/ops.sh"
  run agmsg_terminal_self_env
  [ "$status" -eq 0 ] || return 1
  [ "$output" = "$(printf 'orca\tterm_ea11f227-ca2c-44b0-a3e6-75c62b9f20ba\tn/a:no_generation')" ] || return 1

  unset ORCA_TERMINAL_HANDLE
  run agmsg_terminal_self_env
  [ "$status" -eq 0 ] || return 1
  [ "$output" = 'unknown:orca:orca_handle_unset_or_malformed' ]
}

@test "resolve: a trusted external manifest participates in every chooser (#1133)" {
  _install_fake_tmux
  _install_external_terminal
  export TMUX="/tmp/sock,1,0" TMUX_PANE="%4"

  [ "$(agmsg_terminal_candidates)" = "$(printf 'claude-desktop\ncodex-app\nmuse\nclaude-code-remote\ndots\ngrokbot\norca\nherdr\nprobe\ntmux\nplain')" ]
  [ "$(agmsg_terminal_resolve_placement sess-x)" = "probe" ]
  [ "$(agmsg_terminal_resolve_name sess-x)" = "$(printf 'probe\tprobe-pane')" ]
  [ "$(_agmsg_terminal_resolve_by_label testteam alice)" = "$(printf 'probe\tprobe-pane')" ]
}

@test "resolve: an explicit override wins over detection" {
  _install_fake_tmux
  export TMUX="/tmp/sock,1,0" TMUX_PANE="%4" AGMSG_TERMINAL_DRIVER=plain
  run agmsg_terminal_resolve_name "sess-x"
  [ "$status" -eq 0 ]
  [ "$output" = "$(printf 'plain\t-')" ]
}

@test "selection drives ops: the RESOLVED terminal is the one whose ops run" {
  # Guards the "broken but green" a fixture invites: recording argv proves a
  # binary was CALLED, not that the RIGHT driver was selected. Here both env are
  # present (herdr must win), and we don't just assert the name — we load the
  # resolved terminal and run an op, asserting it reaches the herdr binary and
  # NEVER tmux. A resolver that wrongly returned tmux would load tmux, whose
  # despawn rejects a herdr-shaped id without calling any binary, so the herdr
  # grep fails: the selection error cannot slip through as "argv as expected".
  _install_fake_tmux
  _install_fake_herdr "sess-77"
  export TMUX="/tmp/sock,1,0" TMUX_PANE="%4" HERDR_ENV=1
  local res term
  term="$(agmsg_terminal_resolve_placement sess-77)"
  [ "$term" = "herdr" ]
  : > "$ARGV_LOG"
  agmsg_terminal_load "$term"
  terminal_despawn "wC:p9" >/dev/null
  grep -q '^herdr ' "$ARGV_LOG"
  refute grep -q '^tmux ' "$ARGV_LOG"
}

# --- record scheme ----------------------------------------------------------

@test "record: ref composes, and terminal/id split handles scheme, legacy bare, and inner colon" {
  [ "$(agmsg_terminal_ref tmux '%3')" = "tmux:%3" ]
  [ "$(agmsg_terminal_ref_terminal 'tmux:%3')" = "tmux" ]
  [ "$(agmsg_terminal_ref_terminal 'herdr:wC:pN')" = "herdr" ]
  [ "$(agmsg_terminal_ref_terminal '%3')" = "tmux" ]
  [ "$(agmsg_terminal_ref_terminal '@3')" = "tmux" ]
  [ "$(agmsg_terminal_ref_id 'herdr:wC:pN')" = "wC:pN" ]
  [ "$(agmsg_terminal_ref_id '%3')" = "%3" ]
}

@test "record: an unknown or CORRUPT ref FAILS CLOSED — validates the ID, not just the scheme" {
  # A ref is handed to a terminal as a TARGET (peek/poke/despawn). A KNOWN scheme is
  # not enough — the id after it must be a well-formed id for that terminal, or a
  # corrupt id (tmux:%9;kill, tmux:alice -> a real session, herdr:junk, plain:any)
  # reaches the backend. Unknown scheme AND malformed-id-behind-a-known-scheme both
  # -> non-zero, no output, so no terminal binary is ever invoked on it.
  local bad
  for bad in 'garbage' 'wC:p4' '%' '@abc' '% rm -rf' '%9;kill' 'herdr' '' \
             'tmux:garbage' 'tmux:%9;kill' 'tmux:alice' 'tmux:' 'tmux:@' \
             'herdr:not-a-pane' 'herdr:w1:p4:x' 'herdr:' 'plain:x' 'plain:'; do
    run agmsg_terminal_ref_terminal "$bad"
    [ "$status" -ne 0 ]   || { echo "FAIL: '$bad' resolved to a terminal ($output)"; return 1; }
    [ -z "$output" ]      || { echo "FAIL: '$bad' printed '$output'"; return 1; }
  done
  # ...and the well-formed shapes (scheme + a valid id, and the legacy bare tmux id)
  # still resolve.
  [ "$(agmsg_terminal_ref_terminal 'plain:-')" = "plain" ]
  [ "$(agmsg_terminal_ref_terminal 'tmux:%42')" = "tmux" ]
  [ "$(agmsg_terminal_ref_terminal 'tmux:@7')" = "tmux" ]
  [ "$(agmsg_terminal_ref_terminal 'herdr:wC:p4')" = "herdr" ]
  [ "$(agmsg_terminal_ref_terminal '%42')" = "tmux" ]
  [ "$(agmsg_terminal_ref_terminal '@7')" = "tmux" ]
}

# --- conf reader ------------------------------------------------------------

@test "conf: get reads a key, has tests membership, absent key returns default" {
  [ "$(agmsg_terminal_get tmux capabilities)" = "spawn despawn peek poke where arrange name" ]
  agmsg_terminal_has tmux capabilities peek
  refute agmsg_terminal_has tmux capabilities nonesuch
  [ "$(agmsg_terminal_get plain capabilities)" = "spawn despawn peek poke" ]
  [ "$(agmsg_terminal_get plain nonesuch DEFLT)" = "DEFLT" ]
}

@test "tmux hint syntax_help: executes tmux list-commands" {
  _install_fake_tmux
  agmsg_terminal_load tmux
  run terminal_describe
  grep -q '^syntax_help=tmux list-commands$' <<<"$output"
  grep -q '^intent.place_below=' <<<"$output"
  grep -q '^intent.place_right=' <<<"$output"
  tmux list-commands >/dev/null
  grep -q '^tmux \[list-commands\]$' "$ARGV_LOG"
}

@test "herdr hint syntax_help: executes herdr --help" {
  _install_fake_herdr 'sess-help'
  agmsg_terminal_load herdr
  run terminal_describe
  grep -q '^syntax_help=herdr --help$' <<<"$output"
  herdr --help >/dev/null
  grep -q '^herdr \[--help\]$' "$ARGV_LOG"
}

@test "herdr hint skill_help: executes herdr --skill" {
  _install_fake_herdr 'sess-help'
  agmsg_terminal_load herdr
  run terminal_describe
  grep -q '^skill_help=herdr --skill$' <<<"$output"
  herdr --skill >/dev/null
  grep -q '^herdr \[--skill\]$' "$ARGV_LOG"
}

# --- plain driver -----------------------------------------------------------

@test "plain: detect produces an emulator-qualified controlling tty when observable" {
  cat > "$FAKEBIN/tty" <<'EOF'
#!/usr/bin/env bash
printf '/dev/ttys040\n'
EOF
  chmod +x "$FAKEBIN/tty"
  export PATH="$FAKEBIN:$PATH" TERM_PROGRAM=iTerm.app
  agmsg_terminal_load plain
  run terminal_detect ""
  [ "$status" -eq 0 ]
  [ "$output" = 'iterm:/dev/ttys040' ]
}


@test "plain: legacy unqualified peek and poke are unsupported" {
  agmsg_terminal_load plain
  run terminal_peek "-"
  [ "$status" -eq 13 ]
  grep -q 'unsupported' <<<"$output"
  run terminal_poke "-" "hi"
  [ "$status" -eq 13 ]
  grep -q 'unsupported' <<<"$output"
}

@test "plain: check ok, describe advertises its runtime-narrowed ceiling" {
  agmsg_terminal_load plain
  run terminal_check
  [ "$status" -eq 0 ]
  [ "$output" = "ok" ]
  run terminal_describe
  grep -q '^capabilities=spawn despawn peek poke$' <<<"$output"
}

@test "plain: address grammar accepts measured emulator tty refs only" {
  agmsg_terminal_load plain
  terminal_id_ok 'iterm:/dev/ttys040'
  terminal_id_ok 'terminal:/dev/ttys039'
  terminal_id_ok '-'
  refute terminal_id_ok 'iterm:w0t0p0:inherited'
  refute terminal_id_ok 'unknown:/dev/ttys040'
  refute terminal_id_ok 'terminal:/dev/ttysx'
}

@test "plain: measured adapter support is checked again by peek and poke" {
  cat > "$FAKEBIN/uname" <<'SH'
#!/usr/bin/env bash
printf 'Darwin\n'
SH
  cat > "$FAKEBIN/osascript" <<'SH'
#!/usr/bin/env bash
printf '%s\n' "$*" >> "$ARGV_LOG"
case "$2" in
  probe*) printf 'supported\n' ;;
  peek) printf 'visible terminal text\n' ;;
  poke) : ;;
esac
SH
  chmod +x "$FAKEBIN/uname" "$FAKEBIN/osascript"
  export PATH="$FAKEBIN:$PATH"
  agmsg_terminal_load plain

  run terminal_peek 'iterm:/dev/ttys040'
  [ "$status" -eq 0 ]
  [ "$output" = 'visible terminal text' ]
  run terminal_poke 'iterm:/dev/ttys040' 'one submitted prompt'
  [ "$status" -eq 0 ]
  # Each real operation probes again immediately before touching the emulator
  # (ops.sh's own rule) -- one call for peek, one for poke, never cached
  # across operations.
  [ "$(grep -c ' probe /dev/ttys040' "$ARGV_LOG")" -eq 2 ]
  grep -q ' poke /dev/ttys040 one submitted prompt' "$ARGV_LOG"
}

@test "plain: unsupported and unknown runtime probes remain distinct" {
  cat > "$FAKEBIN/uname" <<'SH'
#!/usr/bin/env bash
printf 'Darwin\n'
SH
  cat > "$FAKEBIN/osascript" <<'SH'
#!/usr/bin/env bash
case "${FAKE_ADAPTER_RESULT:-}" in
  unsupported) printf 'unsupported: no matching tty\n' ;;
  unknown) printf 'unknown: automation permission denied\n' ;;
esac
SH
  chmod +x "$FAKEBIN/uname" "$FAKEBIN/osascript"
  export PATH="$FAKEBIN:$PATH"
  agmsg_terminal_load plain

  export FAKE_ADAPTER_RESULT=unsupported
  run terminal_poke 'terminal:/dev/ttys039' text
  [ "$status" -eq 13 ]

  export FAKE_ADAPTER_RESULT=unknown
  run terminal_poke 'terminal:/dev/ttys039' text
  [ "$status" -eq 10 ]
}

@test "plain: only measured emulator adapters may claim support" {
  local adapters_dir f
  adapters_dir="$(dirname "$BATS_TEST_DIRNAME")/scripts/drivers/terminals/plain/adapters"
  for f in "$adapters_dir"/*.applescript; do
    case "$(basename "$f")" in
      iterm.applescript|terminal.applescript) continue ;;
    esac
    if grep -q 'operation is "probe" then return "supported"' "$f"; then
      echo "$(basename "$f") claims supported for an emulator that was never measured" >&2
      return 1
    fi
  done
}

# --- tmux driver ops (fake tmux argv) --------------------------------------

@test "tmux: spawn a pane emits split-window and returns the captured id" {
  _install_fake_tmux
  agmsg_terminal_load tmux
  export TMUX_PANE='%1'      # a pane split targets the caller's pane (#990)
  run terminal_spawn alice /proj pane-v bash -lc boot
  [ "$status" -eq 0 ]
  [ "$output" = "%9" ]
  grep -q 'split-window' "$ARGV_LOG"
  grep -q '\[-v\]' "$ARGV_LOG"
}

@test "tmux: spawn --split targets the CALLER's pane, not the active window (#990)" {
  # With no -t, tmux splits the attached client's active window, so a spawn from one
  # agent's pane can land in another agent's window. Target $TMUX_PANE explicitly.
  _install_fake_tmux
  agmsg_terminal_load tmux
  export TMUX_PANE='%7'
  : > "$ARGV_LOG"
  run terminal_spawn alice /proj pane-v boot
  [ "$status" -eq 0 ]
  grep -q '\[split-window\] \[-v\] \[-t\] \[%7\]' "$ARGV_LOG"
}

@test "tmux: spawn --split FAILS CLOSED when \$TMUX_PANE is unset (no ambient guess, #990)" {
  # Not observing the caller's pane is not evidence the ambient target is the caller
  # A pane split must fail closed (13) rather than let tmux pick the attached
  # client's active window — and it must not call split-window at all.
  _install_fake_tmux
  agmsg_terminal_load tmux
  unset TMUX_PANE
  : > "$ARGV_LOG"
  run terminal_spawn alice /proj pane-v boot
  [ "$status" -eq 13 ]
  refute grep -q 'split-window' "$ARGV_LOG"
}

@test "tmux: spawn a WINDOW does not need \$TMUX_PANE (creates in the session)" {
  _install_fake_tmux
  agmsg_terminal_load tmux
  unset TMUX_PANE
  run terminal_spawn alice /proj window boot
  [ "$status" -eq 0 ]
  [ "$output" = "@7" ]
}

# A tmux stub whose split-window / new-window print a caller-supplied id.
_install_fake_tmux_id() {
  local split_id="$1" win_id="$2"
  cat > "$FAKEBIN/tmux" <<EOF
#!/usr/bin/env bash
{ printf 'tmux'; for a in "\$@"; do printf ' [%s]' "\$a"; done; printf '\n'; } >> "$ARGV_LOG"
case "\$1" in
  new-window)   printf '%s\n' '$win_id' ;;
  split-window) printf '%s\n' '$split_id' ;;
esac
exit 0
EOF
  chmod +x "$FAKEBIN/tmux"; export PATH="$FAKEBIN:$PATH"
}

@test "tmux: spawn validates the id KIND — %N for a pane, @N for a window" {
  agmsg_terminal_load tmux
  export TMUX_PANE='%0'      # pane splits target the caller pane (#990)
  # normal ids of the right kind succeed
  _install_fake_tmux_id '%3' '@4'
  run terminal_spawn a /proj pane-h boot;  [ "$status" -eq 0 ]; [ "$output" = "%3" ]
  run terminal_spawn a /proj window boot;  [ "$status" -eq 0 ]; [ "$output" = "@4" ]
}

@test "tmux: spawn fails closed on a wrong-kind / garbage / newline id" {
  agmsg_terminal_load tmux
  export TMUX_PANE='%0'      # pane splits target the caller pane (#990)
  # (1) pane target but a window id, (2) window target but a pane id,
  # (3) garbage, (4) an id carrying a newline — each must be 13, no id on stdout.
  _install_fake_tmux_id '@9' '@9'          # pane split returns a window id
  run terminal_spawn a /proj pane-h boot;  [ "$status" -eq 13 ]; [ -z "$output" ]
  _install_fake_tmux_id '%9' '%9'          # window target returns a pane id
  run terminal_spawn a /proj window boot;  [ "$status" -eq 13 ]; [ -z "$output" ]
  _install_fake_tmux_id 'garbage' 'garbage'
  run terminal_spawn a /proj pane-h boot;  [ "$status" -eq 13 ]; [ -z "$output" ]
  _install_fake_tmux_id '%1 rm -rf' '%1'   # trailing junk (would break record framing)
  run terminal_spawn a /proj pane-h boot;  [ "$status" -eq 13 ]; [ -z "$output" ]
}

@test "tmux: despawn kills a pane vs a window by id shape" {
  _install_fake_tmux
  agmsg_terminal_load tmux
  terminal_despawn '%9' >/dev/null
  grep -q '\[kill-pane\] \[-t\] \[%9\]' "$ARGV_LOG"
  : > "$ARGV_LOG"
  terminal_despawn '@7' >/dev/null
  grep -q '\[kill-window\] \[-t\] \[@7\]' "$ARGV_LOG"
}

@test "tmux: peek captures the pane, --lines adds scrollback start" {
  _install_fake_tmux
  agmsg_terminal_load tmux
  run terminal_peek '%9'
  [ "$status" -eq 0 ]
  grep -q 'line one' <<<"$output"
  grep -q '\[capture-pane\] \[-p\] \[-t\] \[%9\]' "$ARGV_LOG"
  : > "$ARGV_LOG"
  terminal_peek '%9' --lines 50 >/dev/null
  grep -q '\[-S\] \[-50\]' "$ARGV_LOG"
}

# #1389: terminal_peek_styled now exists (previously tmux's own comment said
# "unmeasured whether capture-pane -e would give the same dim-attribute
# signal herdr's ansi read does" -- measured directly against real `claude`
# and real `codex` in a throwaway tmux session: both come through with the
# same ESC[2m...ESC[0m form). Pins the one thing that distinguishes it from
# plain terminal_peek at the tmux-argv level -- the `-e` flag -- the same way
# the test above pins terminal_peek's own argv shape. The #1051 ABI sweep
# below (now that terminal_peek_styled is out of _TMUX_NO_ID_OPS) already
# covers that it exists and honours the socket/bare-ref rules the same as
# every other id-taking op; this test covers the one thing that sweep does
# not: which flag actually reaches tmux.
@test "tmux: peek_styled captures the pane WITH -e, unlike plain peek" {
  _install_fake_tmux
  agmsg_terminal_load tmux
  run terminal_peek_styled '%9'
  [ "$status" -eq 0 ]
  grep -q 'line one' <<<"$output"
  grep -q '\[capture-pane\] \[-e\] \[-p\] \[-t\] \[%9\]' "$ARGV_LOG"
  : > "$ARGV_LOG"
  terminal_peek_styled '%9' --lines 50 >/dev/null
  grep -q '\[-S\] \[-50\]' "$ARGV_LOG"
}

@test "tmux: poke sends text and the Enter in SEPARATE bursts with an arrow between (#619)" {
  _install_fake_tmux
  agmsg_terminal_load tmux
  run terminal_poke '%9' 'hello world'
  [ "$status" -eq 0 ]
  grep -q '\[send-keys\] \[-l\] \[-t\] \[%9\] \[--\] \[hello world\]' "$ARGV_LOG"
  grep -q '\[send-keys\] \[-t\] \[%9\] \[Right\] \[Enter\]' "$ARGV_LOG"
  [ "$(grep -c 'send-keys' "$ARGV_LOG")" -eq 2 ]
}

@test "tmux: name sets @agmsg_agent (resolvable) and a ':'-joined visible title" {
  _install_fake_tmux
  agmsg_terminal_load tmux
  terminal_name '%9' teamx alice >/dev/null
  grep -q '\[set-option\] \[-p\] \[-t\] \[%9\] \[@agmsg_agent\] \[teamx:alice\]' "$ARGV_LOG"
  grep -q '\[select-pane\] \[-t\] \[%9\] \[-T\] \[teamx:alice\]' "$ARGV_LOG"
  : > "$ARGV_LOG"
  terminal_name '@7' teamx alice >/dev/null
  grep -q '\[set-option\] \[-p\] \[-t\] \[@7\] \[@agmsg_agent\] \[teamx:alice\]' "$ARGV_LOG"
  grep -q '\[rename-window\] \[-t\] \[@7\] \[teamx:alice\]' "$ARGV_LOG"
}

_install_fake_tmux_layout() {
  cat > "$FAKEBIN/tmux" <<EOF
#!/usr/bin/env bash
{ printf 'tmux'; for a in "\$@"; do printf ' [%s]' "\$a"; done; printf '\n'; } >> "$ARGV_LOG"
if [ "\$1" = list-panes ]; then printf '%s\n' "\${TMUX_LAYOUT:-}"; fi
exit "\${TMUX_RC:-0}"
EOF
  chmod +x "$FAKEBIN/tmux"; export PATH="$FAKEBIN:$PATH"
}

@test "tmux: where answers the window only; a missing-after-present id is unknown, never gone" {
  _install_fake_tmux_layout
  export TMUX_LAYOUT='%1|@7|0|0|80|10'
  agmsg_terminal_load tmux
  run terminal_where '%1'
  [ "$status" -eq 0 ]
  [ "$output" = '@7' ]
  run terminal_where '@7'
  [ "$status" -eq 0 ]
  [ "$output" = '@7' ]
  run terminal_where '%9'
  [ "$status" -eq 10 ]
  printf '%s\n' "$output" | grep -q '^unknown'
  refute grep -q '^gone$' <<<"$output"
}

@test "tmux hint place_below: gates the non-idempotent move, then executes move-pane -v" {
  _install_fake_tmux_layout
  agmsg_terminal_load tmux
  terminal_describe | grep -q '^intent.place_below=tmux move-pane -s SOURCE -t TARGET -v$'
  export TMUX_LAYOUT=$'%1|@7|11|0|80|10\n%2|@7|0|0|80|10'
  run terminal_arrange '%1' place_below '%2'
  [ "$status" -eq 0 ]
  [ "$output" = unchanged ]
  refute grep -q '\[move-pane\]' "$ARGV_LOG"
  : > "$ARGV_LOG"
  export TMUX_LAYOUT=$'%1|@7|0|0|40|10\n%2|@7|12|0|40|10'
  run terminal_arrange '%1' place_below '%2'
  [ "$output" = moved ]
  grep -q '\[move-pane\] \[-s\] \[%1\] \[-t\] \[%2\] \[-v\]' "$ARGV_LOG"
}

@test "tmux hint place_right: gates the non-idempotent move, then executes move-pane -h" {
  _install_fake_tmux_layout
  agmsg_terminal_load tmux
  terminal_describe | grep -q '^intent.place_right=tmux move-pane -s SOURCE -t TARGET -h$'
  export TMUX_LAYOUT=$'%1|@7|0|41|39|23\n%2|@7|0|0|40|23'
  run terminal_arrange '%1' place_right '%2'
  [ "$status" -eq 0 ]
  [ "$output" = unchanged ]
  refute grep -q '\[move-pane\]' "$ARGV_LOG"
  : > "$ARGV_LOG"
  export TMUX_LAYOUT=$'%1|@7|12|0|40|10\n%2|@7|0|0|40|10'
  run terminal_arrange '%1' place_right '%2'
  [ "$output" = moved ]
  grep -q '\[move-pane\] \[-s\] \[%1\] \[-t\] \[%2\] \[-h\]' "$ARGV_LOG"
}

@test "tmux hint swap: two calls both move occupied panes" {
  _install_fake_tmux_layout
  agmsg_terminal_load tmux
  terminal_describe | grep -q '^intent.swap=tmux swap-pane -s SOURCE -t TARGET$'
  export TMUX_LAYOUT=$'%1|@7|0|0|40|10\n%2|@7|0|41|40|10'
  run terminal_arrange '%1' swap '%2'
  [ "$status" -eq 0 ]
  [ "$output" = moved ]
  grep -q '\[swap-pane\] \[-s\] \[%1\] \[-t\] \[%2\]' "$ARGV_LOG"
  : > "$ARGV_LOG"
  run terminal_arrange '%1' swap '%2'
  [ "$status" -eq 0 ]
  [ "$output" = moved ]
  grep -q '\[swap-pane\] \[-s\] \[%1\] \[-t\] \[%2\]' "$ARGV_LOG"
}

@test "tmux: arrange cannot locate a listed pane -> unknown/10, not runtime_error" {
  _install_fake_tmux_layout
  agmsg_terminal_load tmux
  export TMUX_LAYOUT='%2|@7|0|0|80|10'
  run terminal_arrange '%1' place_below '%2'
  [ "$status" -eq 10 ]
  [ "$output" = unknown ]
  refute grep -q '\[move-pane\]' "$ARGV_LOG"
}

# --- herdr driver ops (fake herdr argv; live-verified argv flagged) ---------

@test "herdr: detect resolves the pane for the session id via agent list" {
  _install_fake_herdr "sess-77"
  agmsg_terminal_load herdr
  export HERDR_ENV=1
  run terminal_detect "sess-77"
  [ "$status" -eq 0 ]
  [ "$output" = "$HERDR_SOCKET_PATH:wC:p4" ]
  grep -q '\[agent\] \[list\]' "$ARGV_LOG"
}

@test "herdr: detect accepts a colon-bearing socket path and names the pane" {
  _install_fake_herdr "sess-77"
  agmsg_terminal_load herdr
  export HERDR_ENV=1 HERDR_PANE_ID=wC:p4

  unset HERDR_SOCKET_PATH
  run agmsg_terminal_resolve_name "sess-77"
  [ "$status" -eq 1 ]
  [ "${output#*HERDR_SOCKET_PATH is unset}" != "$output" ]

  export HERDR_SOCKET_PATH='/run/bad:socket'
  run agmsg_terminal_resolve_name "sess-77"
  [ "$status" -eq 0 ]
  [ "$output" = "$(printf 'herdr\t/run/bad:socket:wC:p4')" ]
}

@test "herdr: spawn without an instance selector fails before creating a pane" {
  _install_fake_herdr "sess-77"
  agmsg_terminal_load herdr
  export HERDR_PANE_ID=wC:p1
  unset HERDR_SOCKET_PATH

  run terminal_spawn alice /proj pane-v bash -lc boot
  [ "$status" -eq 13 ]
  [ "${output#*HERDR_SOCKET_PATH is unset}" != "$output" ]
  refute grep -q '\[pane\] \[split\]' "$ARGV_LOG"
  refute grep -q '\[tab\] \[create\]' "$ARGV_LOG"
}

@test "herdr: spawn splits a pane, renames, runs boot, returns the new id" {
  _install_fake_herdr "sess-77"
  agmsg_terminal_load herdr
  export HERDR_PANE_ID='wC:p1'
  run terminal_spawn alice /proj pane-v bash -lc boot
  [ "$status" -eq 0 ]
  [ "$output" = "$HERDR_SOCKET_PATH:wC:p9" ]
  grep -q '\[pane\] \[split\]' "$ARGV_LOG"
  grep -q '\[pane\] \[rename\] \[wC:p9\] \[alice\]' "$ARGV_LOG"
  grep -q '\[pane\] \[run\] \[wC:p9\]' "$ARGV_LOG"
}

@test "herdr: terminal_spawn reaches the readiness arms under a NON-conditional set -e caller" {
  # The readiness classifier returns non-zero for NOT-READY/UNKNOWN; a bare
  # `classifier; ready_rc=$?` takes a set -e caller down BEFORE the arms classify. The
  # spawn.sh tests call terminal_spawn inside `$(...)`, where errexit is masked — so
  # prove the fix from a NON-conditional set -e caller (terminal_spawn called directly).
  # A non-integer process-info is UNKNOWN, which must reach arm 3 (type + exit 4), not
  # abort at the classifier.
  _install_fake_herdr "sess-77"
  export HERDR_PANE_ID='wC:p1'
  export HERDR_PROCESS_INFO_RESPONSE='{"result":{"process_info":{"shell_pid":"x","foreground_process_group_id":"x"}}}'
  run bash -c 'set -euo pipefail; . "'"$SKILL_DIR"'/scripts/drivers/terminals/herdr/ops.sh"; terminal_spawn alice /proj pane-v /boot'
  [ "$status" -eq 4 ]                        # arm 3 reached (typed, unverified) — did NOT die at the classifier
  [ "$output" = "$HERDR_SOCKET_PATH:wC:p9" ] # the qualified pane id was printed, so the boot was typed
  grep -q '\[pane\] \[run\] \[wC:p9\]' "$ARGV_LOG"
}

@test "herdr: spawn fails closed on a non-grammar pane_id (numeric, newline, '|', bad shape)" {
  # A usable pane id must match the measured grammar, not merely be non-empty text.
  # Numeric/null (malformed/partial response) AND text values carrying a newline, a
  # '|', or a wrong shape must all make terminal_spawn return 13 and touch nothing —
  # a newline would otherwise break the <terminal>:<id> record framing downstream.
  agmsg_terminal_load herdr
  export HERDR_PANE_ID='wC:p1'
  local body
  for body in '{"result":{"pane":{"pane_id":42}}}' \
              '{"result":{"pane":{"pane_id":"w1:p|4"}}}' \
              '{"result":{"pane":{"pane_id":"w1:x:p4"}}}' \
              '{"result":{"pane":{"pane_id":"w:p"}}}' \
              '{"result":{"pane":{"pane_id":"w1:p\n4"}}}'; do
    printf '#!/usr/bin/env bash\n{ printf '\''herdr'\''; for a in "$@"; do printf '\'' [%%s]'\'' "$a"; done; printf '\''\\n'\''; } >> "%s"\nif [ "$1" = pane ] && [ "$2" = split ]; then echo '\''%s'\''; fi\nexit 0\n' "$ARGV_LOG" "$body" > "$FAKEBIN/herdr"
    chmod +x "$FAKEBIN/herdr"; export PATH="$FAKEBIN:$PATH"
    : > "$ARGV_LOG"
    run terminal_spawn alice /proj pane-v bash -lc boot
    [ "$status" -eq 13 ]                       || { echo "FAIL not 13: $body"; return 1; }
    refute grep -q '\[pane\] \[rename\]' "$ARGV_LOG" || { echo "FAIL renamed: $body"; return 1; }
    refute grep -q '\[pane\] \[run\]' "$ARGV_LOG"    || { echo "FAIL ran: $body"; return 1; }
  done
}

@test "herdr: the pane-id grammar shell authority agrees with the resolver on boundary values" {
  # The resolver (SQL GLOB) and the spawn side (_herdr_pane_id_ok, bash) express
  # the SAME grammar; a drift between them would let one accept what the other rejects.
  # Cross-check both on the boundary set: the shell authority and a resolver lookup
  # (via a one-entry list whose pane_id is the value) must agree on accept/reject.
  agmsg_terminal_load herdr    # brings _herdr_pane_id_ok into scope
  export HERDR_ENV=1 HERDR_SOCKET_PATH="$TEST_SKILL_DIR/herdr.sock"
  local v want
  for v in 'w1:p4:ACCEPT' 'wC:p4:ACCEPT' 'w1:pB:ACCEPT' \
           'w:p:REJECT' 'w1:p:REJECT' 'w:p4:REJECT' 'w1:x:p4:REJECT' 'w1:p|4:REJECT'; do
    local pane="${v%:*}" want="${v##*:}"
    # shell authority
    if _herdr_pane_id_ok "$pane"; then [ "$want" = ACCEPT ] || { echo "shell accepted $pane"; return 1; }
    else [ "$want" = REJECT ] || { echo "shell rejected $pane"; return 1; }; fi
    # resolver: a well-formed session entry whose pane is $pane -> ACCEPT resolves it,
    # REJECT makes the target present-but-unaddressable (did-not-answer).
    _fake_herdr_list_one_pane "sess-mine" "$pane"
    run agmsg_terminal_resolve_name "sess-mine"
    if [ "$want" = ACCEPT ]; then
      [ "$status" -eq 0 ] && [ "$output" = "$(printf 'herdr\t%s:%s' "$HERDR_SOCKET_PATH" "$pane")" ] || { echo "resolver rejected $pane"; return 1; }
    else
      [ "$status" -ne 0 ] && grep -q "did not answer" <<<"$output" || { echo "resolver accepted $pane"; return 1; }
    fi
  done
}

@test "herdr: despawn closes the pane; peek reads visible; name sets visible ':' + derived key" {
  _install_fake_herdr "sess-77"
  agmsg_terminal_load herdr
  terminal_despawn 'wC:p9' >/dev/null
  grep -q '\[pane\] \[close\] \[wC:p9\]' "$ARGV_LOG"
  run terminal_peek 'wC:p9'
  [ "$status" -eq 0 ]
  grep -q 'herdr visible text' <<<"$output"
  grep -q '\[pane\] \[read\] \[wC:p9\] \[--source\] \[visible\]' "$ARGV_LOG"
  : > "$ARGV_LOG"
  terminal_name 'wC:p9' teamx alice >/dev/null
  # VISIBLE name is the free-text '<team>:<agent>'.
  grep -q '\[pane\] \[rename\] \[wC:p9\] \[teamx:alice\]' "$ARGV_LOG"
  # RESOLVABLE key is the injective SHA-256 derivation: 'a' + 24 hex, matching
  # herdr's [a-z][a-z0-9_-]{0,31} regex. (Exact value is asserted for distinctness
  # in the injectivity test below, not pinned here.)
  grep -qE '\[agent\] \[rename\] \[wC:p9\] \[a[0-9a-f]{24}\]' "$ARGV_LOG"
}

@test "herdr: peek passes the requested scrollback depth to pane read (#1121)" {
  _install_fake_herdr "sess-77"
  agmsg_terminal_load herdr
  terminal_peek 'wC:p9' --lines 50 >/dev/null
  grep -q '\[pane\] \[read\] \[wC:p9\] \[--source\] \[recent\] \[--lines\] \[50\]' "$ARGV_LOG"
}

_install_fake_herdr_layout() {
  cat > "$FAKEBIN/herdr" <<EOF
#!/usr/bin/env bash
{ printf 'herdr'; for a in "\$@"; do printf ' [%s]' "\$a"; done; printf '\n'; } >> "$ARGV_LOG"
if [ "\$1 \$2" = 'pane layout' ]; then
  if [ -n "\${HERDR_SOURCE_LAYOUT:-}" ] && [ "\${4:-}" = 'wA:p1' ]; then printf '%s\n' "\$HERDR_SOURCE_LAYOUT"
  else printf '%s\n' "\$HERDR_LAYOUT"
  fi
elif [ "\$1 \$2" = 'pane move' ]; then
  case " \$* " in *' --tab '*) [ "\${HERDR_SECOND_RC:-0}" -eq 0 ] || exit "\$HERDR_SECOND_RC" ;; esac
  case " \$* " in
    *' --new-tab '*)
      if [ "\${HERDR_FIRST_CHANGED:-true}" = true ]; then printf '%s\n' '{"result":{"move_result":{"changed":true,"created_tab":{"tab_id":"wA:t9"}}}}'
      else printf '%s\n' '{"result":{"move_result":{"changed":false}}}'
      fi
      ;;
    *) printf '%s\n' '{"result":{"move_result":{"changed":true}}}' ;;
  esac
elif [ "\$1 \$2" = 'pane swap' ]; then
  if [ "\${HERDR_SWAP_CHANGED:-true}" = true ]; then
    printf '%s\n' '{"result":{"swap_result":{"changed":true}}}'
  else
    printf '%s\n' '{"result":{"swap_result":{"changed":false}}}'
  fi
fi
exit 0
EOF
  chmod +x "$FAKEBIN/herdr"; export PATH="$FAKEBIN:$PATH"
}

@test "herdr: where answers the tab only and never becomes a second gone authority" {
  _install_fake_herdr_layout
  export HERDR_LAYOUT='{"result":{"layout":{"tab_id":"wA:t2","panes":[{"pane_id":"wA:p1","rect":{"x":0,"y":0,"width":10,"height":10}}],"splits":[]}}}'
  agmsg_terminal_load herdr
  run terminal_where 'wA:p1'
  [ "$status" -eq 0 ]
  [ "$output" = 'wA:t2' ]
  run terminal_where 'wA:p9'
  [ "$status" -eq 10 ]
  printf '%s\n' "$output" | grep -q '^unknown'
  refute grep -q '^gone$' <<<"$output"
}

@test "herdr hint place_below: gates the move, then executes new-tab and split down" {
  _install_fake_herdr_layout
  agmsg_terminal_load herdr
  terminal_describe | grep -q '^intent.place_below=herdr pane move SOURCE --new-tab; herdr pane move SOURCE --tab CONTAINER --split down --target-pane TARGET$'
  export HERDR_LAYOUT='{"result":{"layout":{"tab_id":"wA:t1","panes":[{"pane_id":"wA:p1","rect":{"x":0,"y":10,"width":20,"height":10}},{"pane_id":"wA:p2","rect":{"x":0,"y":0,"width":20,"height":10}}],"splits":[{"id":"opaque","direction":"down","ratio":0.5,"rect":{"x":0,"y":0,"width":20,"height":20}}]}}}'
  run terminal_arrange 'wA:p1' place_below 'wA:p2'
  [ "$status" -eq 0 ]
  [ "$output" = unchanged ]
  refute grep -q '\[pane\] \[move\]' "$ARGV_LOG"
  export HERDR_LAYOUT='{"result":{"layout":{"tab_id":"wA:t1","panes":[{"pane_id":"wA:p1","rect":{"x":0,"y":0,"width":10,"height":20}},{"pane_id":"wA:p2","rect":{"x":10,"y":0,"width":10,"height":20}}],"splits":[{"id":"opaque","direction":"right","ratio":0.5,"rect":{"x":0,"y":0,"width":20,"height":20}}]}}}'
  : > "$ARGV_LOG"
  run terminal_arrange 'wA:p1' place_below 'wA:p2'
  [ "$output" = moved ]
  grep -q '\[pane\] \[move\] \[wA:p1\] \[--new-tab\] \[--no-focus\]' "$ARGV_LOG"
  grep -q '\[--tab\] \[wA:t1\] \[--split\] \[down\] \[--target-pane\] \[wA:p2\]' "$ARGV_LOG"
}

@test "herdr hint place_right: gates the move, then executes new-tab and split right" {
  _install_fake_herdr_layout
  agmsg_terminal_load herdr
  terminal_describe | grep -q '^intent.place_right=herdr pane move SOURCE --new-tab; herdr pane move SOURCE --tab CONTAINER --split right --target-pane TARGET$'
  export HERDR_LAYOUT='{"result":{"layout":{"tab_id":"wA:t1","panes":[{"pane_id":"wA:p1","rect":{"x":10,"y":0,"width":10,"height":20}},{"pane_id":"wA:p2","rect":{"x":0,"y":0,"width":10,"height":20}}],"splits":[{"id":"opaque","direction":"right","ratio":0.5,"rect":{"x":0,"y":0,"width":20,"height":20}}]}}}'
  run terminal_arrange 'wA:p1' place_right 'wA:p2'
  [ "$status" -eq 0 ]
  [ "$output" = unchanged ]
  refute grep -q '\[pane\] \[move\]' "$ARGV_LOG"
  export HERDR_LAYOUT='{"result":{"layout":{"tab_id":"wA:t1","panes":[{"pane_id":"wA:p1","rect":{"x":0,"y":0,"width":20,"height":10}},{"pane_id":"wA:p2","rect":{"x":0,"y":10,"width":20,"height":10}}],"splits":[{"id":"opaque","direction":"down","ratio":0.5,"rect":{"x":0,"y":0,"width":20,"height":20}}]}}}'
  : > "$ARGV_LOG"
  run terminal_arrange 'wA:p1' place_right 'wA:p2'
  [ "$output" = moved ]
  grep -q '\[pane\] \[move\] \[wA:p1\] \[--new-tab\] \[--no-focus\]' "$ARGV_LOG"
  grep -q '\[--split\] \[right\]' "$ARGV_LOG"
}

@test "herdr hint swap: two calls move, explicit changed=false is unchanged" {
  _install_fake_herdr_layout
  agmsg_terminal_load herdr
  terminal_describe | grep -q '^intent.swap=herdr pane swap --source-pane SOURCE --target-pane TARGET$'
  export HERDR_LAYOUT='{"result":{"layout":{"tab_id":"wA:t1","panes":[{"pane_id":"wA:p1","rect":{"x":0,"y":0,"width":10,"height":20}},{"pane_id":"wA:p2","rect":{"x":10,"y":0,"width":10,"height":20}}],"splits":[]}}}'
  run terminal_arrange 'wA:p1' swap 'wA:p2'
  [ "$status" -eq 0 ]
  [ "$output" = moved ]
  [ "$(grep -c '\[pane\] \[layout\]' "$ARGV_LOG")" -eq 2 ]
  [ "$(grep -c '\[pane\] \[swap\]' "$ARGV_LOG")" -eq 1 ]
  : > "$ARGV_LOG"
  run terminal_arrange 'wA:p1' swap 'wA:p2'
  [ "$status" -eq 0 ]
  [ "$output" = moved ]
  [ "$(grep -c '\[pane\] \[swap\]' "$ARGV_LOG")" -eq 1 ]
  : > "$ARGV_LOG"
  export HERDR_SWAP_CHANGED=false
  run terminal_arrange 'wA:p1' swap 'wA:p2'
  [ "$status" -eq 0 ]
  [ "$output" = unchanged ]
  grep -q '\[pane\] \[swap\] \[--source-pane\] \[wA:p1\] \[--target-pane\] \[wA:p2\]' "$ARGV_LOG"
}

@test "herdr: equal-area direction-compatible split candidates fail closed" {
  _install_fake_herdr_layout
  agmsg_terminal_load herdr
  export HERDR_LAYOUT='{"result":{"layout":{"tab_id":"wA:t1","panes":[{"pane_id":"wA:p1","rect":{"x":0,"y":1,"width":10,"height":1}},{"pane_id":"wA:p2","rect":{"x":0,"y":0,"width":10,"height":1}}],"splits":[{"id":"opaque-a","direction":"down","ratio":0.5,"rect":{"x":0,"y":0,"width":10,"height":2}},{"id":"opaque-b","direction":"down","ratio":0.5,"rect":{"x":0,"y":0,"width":10,"height":2}}]}}}'
  run terminal_arrange 'wA:p1' place_below 'wA:p2'
  [ "$status" -eq 12 ]
  [ "$output" = ambiguous_layout ]
  refute grep -q '\[pane\] \[move\]' "$ARGV_LOG"
}

@test "herdr: a pane below an intervening pane is different, not directly place_below" {
  agmsg_terminal_load herdr
  local layout='{"result":{"layout":{"tab_id":"wA:t1","panes":[{"pane_id":"wA:p1","rect":{"x":0,"y":20,"width":20,"height":10}},{"pane_id":"wA:pX","rect":{"x":0,"y":10,"width":20,"height":10}},{"pane_id":"wA:p2","rect":{"x":0,"y":0,"width":20,"height":10}}],"splits":[{"id":"outer","direction":"down","ratio":0.5,"rect":{"x":0,"y":0,"width":20,"height":30}},{"id":"inner","direction":"down","ratio":0.5,"rect":{"x":0,"y":10,"width":20,"height":20}}]}}}'
  run _herdr_arrange_state "$layout" 'wA:p1' place_below 'wA:p2'
  [ "$status" -eq 0 ]
  [ "$output" = different ]
}

@test "herdr: second arrange step failure says the source may be stranded in a temporary tab" {
  _install_fake_herdr_layout
  agmsg_terminal_load herdr
  export HERDR_SECOND_RC=1
  export HERDR_LAYOUT='{"result":{"layout":{"tab_id":"wA:t1","panes":[{"pane_id":"wA:p1","rect":{"x":0,"y":0,"width":10,"height":20}},{"pane_id":"wA:p2","rect":{"x":10,"y":0,"width":10,"height":20}}],"splits":[{"id":"opaque","direction":"right","ratio":0.5,"rect":{"x":0,"y":0,"width":20,"height":20}}]}}}'
  run terminal_arrange 'wA:p1' place_below 'wA:p2'
  [ "$status" -eq 12 ]
  printf '%s\n' "$output" | grep -q '^runtime_error'
  printf '%s\n' "$output" | grep -q "left in temporary tab 'wA:t9'"
  printf '%s\n' "$output" | grep -q "placing it back in tab 'wA:t1'"
}

@test "herdr: an unchanged temporary-tab move fails before the second step" {
  _install_fake_herdr_layout
  agmsg_terminal_load herdr
  export HERDR_FIRST_CHANGED=false
  export HERDR_LAYOUT='{"result":{"layout":{"tab_id":"wA:t1","panes":[{"pane_id":"wA:p1","rect":{"x":0,"y":0,"width":10,"height":20}},{"pane_id":"wA:p2","rect":{"x":10,"y":0,"width":10,"height":20}}],"splits":[{"id":"opaque","direction":"right","ratio":0.5,"rect":{"x":0,"y":0,"width":20,"height":20}}]}}}'
  run terminal_arrange 'wA:p1' place_below 'wA:p2'
  [ "$status" -eq 12 ]
  printf '%s\n' "$output" | grep -q '^runtime_error'
  printf '%s\n' "$output" | grep -q 'did not report changed=true'
  [ "$(grep -c '\[pane\] \[move\]' "$ARGV_LOG")" -eq 1 ]
}

@test "herdr: arrange cannot locate a layout pane -> unknown/10, not runtime_error" {
  _install_fake_herdr_layout
  agmsg_terminal_load herdr
  export HERDR_LAYOUT='{"result":{"layout":{"tab_id":"wA:t1","panes":[{"pane_id":"wA:p2","rect":{"x":0,"y":0,"width":20,"height":20}}],"splits":[]}}}'
  run terminal_arrange 'wA:p1' place_below 'wA:p2'
  [ "$status" -eq 10 ]
  [ "$output" = unknown ]
  refute grep -q '\[pane\] \[move\]' "$ARGV_LOG"
}

@test "herdr: arrange moves a source proven present in a different tab" {
  _install_fake_herdr_layout
  agmsg_terminal_load herdr
  export HERDR_LAYOUT='{"result":{"layout":{"tab_id":"wA:t1","panes":[{"pane_id":"wA:p2","rect":{"x":0,"y":0,"width":20,"height":20}}],"splits":[]}}}'
  export HERDR_SOURCE_LAYOUT='{"result":{"layout":{"tab_id":"wA:t2","panes":[{"pane_id":"wA:p1","rect":{"x":0,"y":0,"width":20,"height":20}}],"splits":[]}}}'
  run terminal_arrange 'wA:p1' place_below 'wA:p2'
  [ "$status" -eq 0 ]
  [ "$output" = moved ]
  [ "$(grep -c '\[pane\] \[layout\]' "$ARGV_LOG")" -eq 2 ]
  grep -q '\[pane\] \[move\] \[wA:p1\] \[--new-tab\]' "$ARGV_LOG"
  grep -q '\[--tab\] \[wA:t1\] \[--split\] \[down\] \[--target-pane\] \[wA:p2\]' "$ARGV_LOG"
}

@test "arrange meaning: both tmux and herdr move when another pane separates source from target" {
  _install_fake_tmux_layout
  agmsg_terminal_load tmux
  export TMUX_LAYOUT=$'%1|@7|22|0|80|10\n%X|@7|11|0|80|10\n%2|@7|0|0|80|10'
  run terminal_arrange '%1' place_below '%2'
  [ "$status" -eq 0 ]
  [ "$output" = moved ]
  grep -q '\[move-pane\]' "$ARGV_LOG"

  _install_fake_herdr_layout
  agmsg_terminal_load herdr
  export HERDR_LAYOUT='{"result":{"layout":{"tab_id":"wA:t1","panes":[{"pane_id":"wA:p1","rect":{"x":0,"y":20,"width":20,"height":10}},{"pane_id":"wA:pX","rect":{"x":0,"y":10,"width":20,"height":10}},{"pane_id":"wA:p2","rect":{"x":0,"y":0,"width":20,"height":10}}],"splits":[{"id":"outer","direction":"down","ratio":0.5,"rect":{"x":0,"y":0,"width":20,"height":30}},{"id":"inner","direction":"down","ratio":0.5,"rect":{"x":0,"y":10,"width":20,"height":20}}]}}}'
  : > "$ARGV_LOG"
  run terminal_arrange 'wA:p1' place_below 'wA:p2'
  [ "$status" -eq 0 ]
  [ "$output" = moved ]
  grep -q '\[pane\] \[move\]' "$ARGV_LOG"
}

@test "herdr peek: an error body is NOT returned as content, and the single 13 is split" {
  agmsg_terminal_load herdr
  # (1) herdr answers but the pane is GONE: it exits non-zero AND writes an error JSON
  # to STDOUT. peek must NOT hand that back as the pane content (stdout empty), and it
  # must use a code distinct from plain's documented 13.
  printf '#!/usr/bin/env bash\nif [ "$1" = pane ] && [ "$2" = read ]; then echo '\''{"error":{"code":"pane_not_found","message":"gone"}}'\''; exit 13; fi\nexit 0\n' > "$FAKEBIN/herdr"
  chmod +x "$FAKEBIN/herdr"; export PATH="$FAKEBIN:$PATH"
  local out rc=0
  out="$(terminal_peek 'wC:p99' 2>/dev/null)" || rc=$?
  [ "$rc" -eq 12 ]                       # pane-gone: distinct from plain's 13
  [ -z "$out" ]                          # the error JSON did NOT reach the content channel
  # (2) herdr is UNREACHABLE (not on PATH): a third, distinct code — not 12, not 13.
  rm -f "$FAKEBIN/herdr"
  rc=0
  out="$(PATH=/usr/bin:/bin terminal_peek 'wC:p1' 2>/dev/null)" || rc=$?
  [ "$rc" -eq 10 ]
}

# Pull the internal key (4th bracket of the `agent rename` line) from the argv log.
_last_agent_rename_key() {
  sed -n 's/.*\[agent\] \[rename\] \[[^]]*\] \[\([^]]*\)\].*/\1/p' "$ARGV_LOG" | tail -1
}

@test "herdr naming: the internal key avoids the known fold/join collisions ('-' and ':')" {
  # 2026-09-01: the old fold (':' and non-regex chars -> '-') and ANY
  # literal separator have a STRUCTURAL (deterministic, reachable) collision, because
  # the separator is legal inside a name. Example:
  #     ("a-b","c") and ("a","b-c")   both fold to  a-b-c
  # and the same holds for the ':' the spec proposed as the join char:
  #     ("a:b","c") and ("a","b:c")   both join to  a:b:c
  # The newline-joined SHA-256 derivation (newline is a forbidden control char in
  # both names) removes that STRUCTURAL ambiguity, so each of these four members
  # gets a distinct key. This is NOT a proof of injectivity — a 96-bit hash of
  # arbitrary input has collisions by pigeonhole; the key is collision-RESISTANT,
  # and uniqueness is only needed among the dozens of live agents. This control
  # pins that the known fold/join collisions specifically do not recur (a test that
  # only checks "a key is produced" passes even if the fold returns).
  _install_fake_herdr "sess-77"
  agmsg_terminal_load herdr
  : > "$ARGV_LOG"; terminal_name 'p1' 'a-b' 'c'  >/dev/null; local k1; k1="$(_last_agent_rename_key)"
  : > "$ARGV_LOG"; terminal_name 'p2' 'a'   'b-c' >/dev/null; local k2; k2="$(_last_agent_rename_key)"
  : > "$ARGV_LOG"; terminal_name 'p3' 'a:b' 'c'  >/dev/null; local k3; k3="$(_last_agent_rename_key)"
  : > "$ARGV_LOG"; terminal_name 'p4' 'a'   'b:c' >/dev/null; local k4; k4="$(_last_agent_rename_key)"
  # every key is well-formed against herdr's regex ('a' + 24 hex)
  for k in "$k1" "$k2" "$k3" "$k4"; do [[ "$k" =~ ^a[0-9a-f]{24}$ ]]; done
  # the two '-' collisions are distinct, and the two ':' collisions are distinct
  [ "$k1" != "$k2" ]
  [ "$k3" != "$k4" ]
}

# --- orca driver ops (fake orca argv; read-only in this release) ------------

@test "orca: check ok when the orca binary is on PATH, missing_deps otherwise" {
  _install_fake_orca present
  agmsg_terminal_load orca
  run terminal_check
  [ "$status" -eq 0 ]
  [ "$output" = ok ]

  # A dedicated EMPTY directory, not "$PATH minus \$FAKEBIN": a real dev
  # machine plausibly has orca on PATH somewhere else too, so removing only
  # $FAKEBIN does not reliably reproduce "not found" (measured — it did not,
  # on this machine).
  local empty_path="$BATS_TEST_TMPDIR/empty-path"
  mkdir -p "$empty_path"
  PATH="$empty_path" run terminal_check
  [ "$status" -eq 10 ]
  [ "$output" = "$(printf 'AGMSG-DIRECTIVE: {"type":"install_deps","driver":"terminals/orca","reason":"orca not found"}\nmissing_deps')" ]
}

@test "orca: describe advertises exactly its read-only ceiling" {
  agmsg_terminal_load orca
  run terminal_describe
  [ "$status" -eq 0 ]
  # grep, not `[[ ]]` (#670): a non-last one cannot fail a bats test on macOS
  # bash 3.2, and consistently avoiding it here means a later edit adding a
  # line after these can't silently reintroduce that same class of bug.
  grep -qF -- 'name=orca' <<< "$output"
  grep -qF -- 'capabilities=peek where spawn despawn name' <<< "$output"
}

@test "orca: detect requires TERM_PROGRAM=Orca, prints the handle from the env" {
  agmsg_terminal_load orca
  unset TERM_PROGRAM ORCA_TERMINAL_HANDLE
  run terminal_detect ""
  [ "$status" -eq 1 ]

  export TERM_PROGRAM=Orca ORCA_TERMINAL_HANDLE='term_ea11f227-ca2c-44b0-a3e6-75c62b9f20ba'
  run terminal_detect ""
  [ "$status" -eq 0 ]
  [ "$output" = 'term_ea11f227-ca2c-44b0-a3e6-75c62b9f20ba' ]
}

@test "orca: bare refs and local locators split to the same handle and CLI target" {
  # `refute`, not `! terminal_id_ok ...` (#670): a non-last `! cmd` cannot
  # fail a bats test on any bash, and this file's own enforceable-assertions
  # CI check caught exactly that here — every one of these would have stayed
  # green even if terminal_id_ok wrongly accepted the bad input.
  agmsg_terminal_load orca
  local handle='term_ea11f227-ca2c-44b0-a3e6-75c62b9f20ba' halves
  terminal_id_ok "$handle"
  terminal_id_ok "local:$handle"
  [ "$(agmsg_terminal_ref_qualify "orca:$handle")" = "orca:local:$handle" ]
  [ "$(agmsg_terminal_ref_qualify "orca:local:$handle")" = "orca:local:$handle" ]
  halves="$(terminal_id_split "$handle")"
  [ "$halves" = "$(printf 'local\t%s' "$handle")" ]
  halves="$(terminal_id_split "local:$handle")"
  [ "$halves" = "$(printf 'local\t%s' "$handle")" ]
  _agmsg_placement_split "orca:$handle"
  [ "$_AGMSG_PS_TERM" = orca ]
  [ "$_AGMSG_PS_ID" = "local:$handle" ]
  _agmsg_placement_split "orca:local:$handle"
  [ "$_AGMSG_PS_TERM" = orca ]
  [ "$_AGMSG_PS_ID" = "local:$handle" ]
  source "$SKILL_DIR/scripts/lib/actas-lock.sh"
  mkdir -p "$SKILL_DIR/teams/seatteam"
  mkdir -p "$SKILL_DIR/run"
  local peer; peer="$(agmsg_spawn_path seatteam peer)"
  printf 'orca:local:%s\t/proj/PEER\tcodex\n' "$handle" > "$peer"
  local claimant
  claimant="$(_agmsg_placement_claimed_by "orca:$handle" seatteam mine)"
  [ "$claimant" = seatteam__peer ]
  printf 'orca:%s\t/proj/PEER\tcodex\n' "$handle" > "$peer"
  claimant="$(_agmsg_placement_claimed_by "orca:local:$handle" seatteam mine)"
  [ "$claimant" = seatteam__peer ]
  _install_fake_orca present
  run terminal_where "local:$handle"
  [ "$status" -eq 0 ]
  [ "$output" = tab-1 ]
  grep -Fqx "orca [terminal] [show] [--terminal] [$handle] [--json]" "$ARGV_LOG"
  refute grep -Fq "[--terminal] [local:$handle]" "$ARGV_LOG"
  refute terminal_id_ok "remote:$handle"
  refute terminal_id_ok 'term_abc123'
  refute terminal_id_ok ''
  refute terminal_id_ok 'not-a-handle'
  # Control/whitespace bytes that would corrupt a tab-separated placement
  # record (review, #1439) — every one must be refused, not just "no id at
  # all".
  refute terminal_id_ok "$(printf 'term_ea11f227-ca2c-44b0-a3e6-75c62b9f20ba\tinjected')"
  refute terminal_id_ok "$(printf 'term_ea11f227-ca2c-44b0-a3e6-75c62b9f20ba\ninjected')"
  refute terminal_id_ok 'term_ea11f227 ca2c-44b0-a3e6-75c62b9f20ba'
  # Five non-empty hex groups is not enough on its own (review, #1439): a
  # UUID's groups are fixed at 8-4-4-4-12, and without checking each group's
  # own length this shape — five groups, wrong lengths — passed.
  refute terminal_id_ok 'term_a-b-c-d-e'
}

@test "orca: detect refuses a malformed ORCA_TERMINAL_HANDLE — a tab/newline never reaches stdout" {
  # Same authority as terminal_id_ok (review, #1439): without this, the
  # registry's own "driver has no terminal_id_ok" fallback ACCEPTS any value,
  # and a tab or newline smuggled into the env var would corrupt the
  # tab-separated placement record terminal_detect's result gets written into.
  agmsg_terminal_load orca
  export TERM_PROGRAM=Orca
  export ORCA_TERMINAL_HANDLE
  ORCA_TERMINAL_HANDLE="$(printf 'term_ea11f227-ca2c-44b0-a3e6-75c62b9f20ba\tinjected')"
  run terminal_detect ""
  [ "$status" -eq 0 ]
  local stdout_only
  stdout_only="$(terminal_detect "" 2>/dev/null)"
  [ -z "$stdout_only" ]
}

@test "orca: detect is present-but-unresolved when TERM_PROGRAM=Orca but the handle is unset" {
  agmsg_terminal_load orca
  export TERM_PROGRAM=Orca
  unset ORCA_TERMINAL_HANDLE
  # `run` merges stdout+stderr into $output (bats default), so the assertion
  # is on the REASON reaching the caller, not on emptiness — stdout itself
  # (checked separately, since terminal_detect's real contract is "empty
  # stdout, reason on stderr") is confirmed via the stdout-only capture below.
  run terminal_detect ""
  [ "$status" -eq 0 ]
  # grep, not a non-last `[[ ]]` (#670): the latter cannot fail a bats test
  # on macOS bash 3.2 when it is not the test's own final statement.
  grep -qF -- 'ORCA_TERMINAL_HANDLE is unset' <<< "$output"
  local stdout_only
  stdout_only="$(terminal_detect "" 2>/dev/null)"
  [ -z "$stdout_only" ]
}

@test "orca: pane_state present/gone come from show's connected field, never from close" {
  _install_fake_orca present
  agmsg_terminal_load orca
  run terminal_pane_state term_abc123
  [ "$status" -eq 0 ]
  [ "$output" = present ]

  _install_fake_orca gone
  run terminal_pane_state term_abc123
  [ "$status" -eq 0 ]
  [ "$output" = gone ]
}

@test "orca: pane_state on a stale/unrecognized handle is unknown, never gone (#1051-shaped)" {
  # Measured (Third pass, 2026-09-23): orca 1.4.206 gives the SAME
  # terminal_handle_stale shape for a handle that never existed as it once did
  # (1.4.198) for one that was merely closed. A caller that read this as `gone`
  # would delete a placement record on an ambiguous signal — exactly what the
  # driver must not do.
  _install_fake_orca stale
  agmsg_terminal_load orca
  run terminal_pane_state term_abc123
  [ "$status" -eq 10 ]
  [ "$output" = unknown ]
}

@test "orca: pane_state is unknown when orca is not on PATH or answers unparsable JSON" {
  agmsg_terminal_load orca
  local empty_path="$BATS_TEST_TMPDIR/empty-path-pane-state"
  mkdir -p "$empty_path"
  PATH="$empty_path" run terminal_pane_state term_abc123
  [ "$status" -eq 10 ]
  [ "$output" = unknown ]

  _install_fake_orca badjson
  run terminal_pane_state term_abc123
  [ "$status" -eq 10 ]
  [ "$output" = unknown ]
}

@test "orca: where prints the tab id from show; unresolved is unknown, never a claim of gone" {
  _install_fake_orca present
  agmsg_terminal_load orca
  run terminal_where term_abc123
  [ "$status" -eq 0 ]
  [ "$output" = tab-1 ]

  _install_fake_orca stale
  run terminal_where term_abc123
  [ "$status" -eq 10 ]
  [ "$output" = unknown ]
}

@test "orca: peek reads via --screen and prints the rendered tail verbatim" {
  _install_fake_orca present
  agmsg_terminal_load orca
  run terminal_peek term_abc123
  [ "$status" -eq 0 ]
  [ "$output" = "$(printf 'orca visible line one\norca visible line two')" ]
  grep -qF -- '--screen' "$ARGV_LOG"
  grep -qF -- '[term_abc123]' "$ARGV_LOG"
}

@test "orca: peek --lines maps to --limit, passed through unchanged" {
  _install_fake_orca present
  agmsg_terminal_load orca
  run terminal_peek term_abc123 --lines 50
  [ "$status" -eq 0 ]
  grep -qF -- '[--limit] [50]' "$ARGV_LOG"
}

@test "orca: peek accepts a genuinely empty tail array as success, empty stdout" {
  _install_fake_orca tail_empty
  agmsg_terminal_load orca
  run terminal_peek term_abc123
  [ "$status" -eq 0 ]
  [ -z "$output" ]
}

@test "orca: peek is 12, never a false success, when tail is missing/null/object/scalar, or has a non-text element (#1439 review)" {
  # ok:true alone does not prove `tail` is the array terminal_peek promises to
  # emit. Missing/null would otherwise iterate to ZERO rows (indistinguishable
  # from tail_empty's GENUINE empty pane, tested above); a scalar would
  # iterate to ONE row holding that whole scalar as if it were real pane
  # content; and json_type=array on the OUTER value does not prove every
  # ELEMENT is text either — tail_bad_element is a real array whose second
  # element is an object. All five must be rejected with 12, and — checked on
  # stdout ALONE, since `run`'s $output merges the expected stderr reason in —
  # never emit anything on stdout, especially not a non-text element's own
  # JSON as if it were real pane content.
  agmsg_terminal_load orca
  local mode stdout_only rc

  for mode in tail_missing tail_null tail_object tail_scalar tail_bad_element; do
    _install_fake_orca "$mode"
    rc=0
    stdout_only="$(terminal_peek term_abc123 2>/dev/null)" || rc=$?
    [ "$rc" -eq 12 ]
    [ -z "$stdout_only" ]
  done
}

@test "orca: peek is 10 when unreachable, 12 when answered but failed, never 13" {
  agmsg_terminal_load orca
  local empty_path="$BATS_TEST_TMPDIR/empty-path-peek"
  mkdir -p "$empty_path"
  PATH="$empty_path" run terminal_peek term_abc123
  [ "$status" -eq 10 ]

  _install_fake_orca stale
  run terminal_peek term_abc123
  [ "$status" -eq 12 ]

  _install_fake_orca badjson
  run terminal_peek term_abc123
  [ "$status" -eq 12 ]
}

@test "orca: runtime_unavailable (app dead, daemon alive) is 10 everywhere, not 12, not gone" {
  # Measured 2026-09-23: killing the Orca APP while its terminal daemon
  # survives leaves every `orca` call exiting 0 but answering ok:false
  # with this code. Exit code alone is not evidence of success, and this
  # specific code means the whole runtime is unreachable — not this one
  # terminal being gone — so it must land on the SAME code as "not on PATH",
  # never on gone/12.
  _install_fake_orca runtime_unavailable
  agmsg_terminal_load orca
  run terminal_pane_state term_abc123
  [ "$status" -eq 10 ]
  [ "$output" = unknown ]

  run terminal_where term_abc123
  [ "$status" -eq 10 ]
  [ "$output" = unknown ]

  run terminal_peek term_abc123
  [ "$status" -eq 10 ]

  run terminal_poke term_abc123 hello
  [ "$status" -eq 10 ]

  run terminal_input_draft term_abc123
  [ "$status" -eq 10 ]
  grep -q '^unknown:orca_unreachable$' <<<"$output"
}

@test "orca: arrange stays unsupported (13) — orca's CLI has no reordering verb at all" {
  _install_fake_orca present
  agmsg_terminal_load orca
  run terminal_arrange term_abc123 place_below term_def456
  [ "$status" -eq 13 ]
  grep -q 'unsupported' <<<"$output"
  # Never touched the fake orca binary — there is no call to make.
  refute grep -q '\[rename\]' "$ARGV_LOG"
}

@test "orca: enumerate_panes lists every live handle under the one measured instance, and a payload it cannot parse is a named hole" {
  _install_fake_orca list_two
  agmsg_terminal_load orca
  run terminal_enumerate_panes
  [ "$status" -eq 0 ]
  [ "$output" = "$(printf 'local\tterm_11111111-1111-1111-1111-111111111111\nlocal\tterm_22222222-2222-2222-2222-222222222222')" ]

  # An entry missing its handle field fails the WHOLE enumeration, same
  # discipline as terminal_peek's own tail-array validation: a driver that
  # does not fully understand the payload must not silently report fewer
  # panes than are really there.
  _install_fake_orca list_bad_element
  run terminal_enumerate_panes
  [ "$status" -eq 0 ]
  [ "$output" = "$(printf '!\tlocal')" ]

  # The runtime itself unreachable is the same named hole, not a crash.
  _install_fake_orca list_unreachable
  run terminal_enumerate_panes
  [ "$status" -eq 0 ]
  [ "$output" = "$(printf '!\tlocal')" ]

  # JSON TEXT IS NOT ENOUGH (#1441 review): a handle that is a text value but
  # not this driver's own term_<uuid> grammar must fail the whole
  # enumeration, not be printed through as a pane id or silently dropped
  # while the other, real handle is reported as if the list were complete.
  _install_fake_orca list_malformed_handle
  run terminal_enumerate_panes
  [ "$status" -eq 0 ]
  [ "$output" = "$(printf '!\tlocal')" ]

  # An empty-string handle is JSON text too, and must fail the same way —
  # not be silently skipped while the real handle beside it is reported.
  _install_fake_orca list_empty_handle
  run terminal_enumerate_panes
  [ "$status" -eq 0 ]
  [ "$output" = "$(printf '!\tlocal')" ]

  # The same handle listed twice is not a set of distinct live panes; this
  # op must not report one pane as reachable through two different rows.
  _install_fake_orca list_dup_handle
  run terminal_enumerate_panes
  [ "$status" -eq 0 ]
  [ "$output" = "$(printf '!\tlocal')" ]

  # A genuinely empty terminal list is a real, valid answer -- empty stdout,
  # rc 0 -- not the same as the named `!` hole an unreadable runtime gets
  # (review: the validation loop's own heredoc supplies one empty line even
  # when there is nothing to validate, and reading that as one malformed
  # candidate wrongly turned a fine empty list into a false hole).
  # `present`'s own default list_json is already `{"terminals":[]}`.
  _install_fake_orca present
  run terminal_enumerate_panes
  [ "$status" -eq 0 ]
  [ -z "$output" ]
}

@test "orca: pane_process_observe is not defined, and self-proof reports unsupported/driver_no_process_binding — never undetermined/pane_process_unreadable (#1441 review)" {
  # orca's real show output never carries a pid field (measured live, the
  # comment where this op would otherwise live) -- so defining it and always
  # answering 12 would tell self-proof.sh the wrong kind of "no": 12 reads as
  # undetermined/pane_process_unreadable, a TEMPORARY failure the caller
  # keeps retrying. Leaving the op undefined instead reads as unsupported/
  # driver_no_process_binding (rc 3), which self-proof.sh's own contract
  # says stops the caller asking again -- the correct answer for a gap that
  # is permanent, not transient.
  _install_fake_orca present
  agmsg_terminal_load orca
  refute declare -F terminal_pane_process_observe

  # shellcheck disable=SC1091
  source "$SKILL_DIR/scripts/lib/self-proof.sh"
  run agmsg_self_proof testteam alice term_11111111-1111-1111-1111-111111111111
  [ "$status" -eq 3 ]
  [ "$output" = "$(printf 'unsupported\tdriver_no_process_binding')" ]
}

@test "orca: spawn creates via worktree path with boot as the initial command, and fails closed on every bad input" {
  _install_fake_orca present
  agmsg_terminal_load orca
  run terminal_spawn alice /proj pane-v bash -lc boot
  [ "$status" -eq 0 ]
  [ "$output" = term_11111111-2222-3333-4444-555555555555 ]
  grep -qF -- '[create]' "$ARGV_LOG"
  grep -qF -- '[--worktree] [path:/proj]' "$ARGV_LOG"
  grep -qF -- '[--title] [alice]' "$ARGV_LOG"
  grep -qF -- '[--command] [bash -lc boot]' "$ARGV_LOG"

  # An unknown target must fail, not silently default (same rule as tmux/herdr).
  run terminal_spawn alice /proj bogus-target boot
  [ "$status" -eq 13 ]
  grep -q 'unsupported' <<<"$output"

  # Unreachable, a failed create, and an ok:true create with no handle all
  # fail the same way: 13, nothing to print.
  local empty_path="$BATS_TEST_TMPDIR/empty-path-spawn"
  mkdir -p "$empty_path"
  PATH="$empty_path" run terminal_spawn alice /proj window boot
  [ "$status" -eq 13 ]

  _install_fake_orca create_fails
  run terminal_spawn alice /proj window boot
  [ "$status" -eq 13 ]

  _install_fake_orca create_no_handle
  run terminal_spawn alice /proj window boot
  [ "$status" -eq 13 ]

  # An ok:true response with a malformed handle (here: an embedded control
  # byte) must not reach a placement record -- the same boundary #1439
  # already closed for terminal_detect (review, #1440).
  _install_fake_orca create_bad_handle
  run terminal_spawn alice /proj window boot
  [ "$status" -eq 13 ]

  # The orca PROCESS itself exiting non-zero (not merely an ok:false JSON
  # body) must still land on the named 13 failure, not abort the caller out
  # from under a NON-conditional set -e (review, #1440: `json="$(orca ...)"`
  # propagates a non-zero orca exit to this assignment's own status). Same
  # proof shape as the herdr set -e test above: source ops.sh directly and
  # call the function bare, not inside `$(...)` where errexit is masked.
  _install_fake_orca create_proc_fails
  run bash -c 'set -euo pipefail; . "'"$SKILL_DIR"'/scripts/drivers/terminals/orca/ops.sh"; terminal_spawn alice /proj window boot; echo UNREACHABLE'
  [ "$status" -eq 13 ]
  refute grep -q UNREACHABLE <<<"$output"
}

@test "orca: despawn closes then confirms gone via show — never trusts close's own return" {
  # MEASURED (Third pass (d)): close's own success/error shape for an
  # already-closed handle differs across orca versions — this is exactly why
  # despawn is built to re-check through pane_state/show instead.
  _install_fake_orca gone
  agmsg_terminal_load orca
  run terminal_despawn term_abc123
  [ "$status" -eq 0 ]
  [ "$output" = ok ]
  grep -qF -- '[close]' "$ARGV_LOG"
  grep -qF -- '[show]' "$ARGV_LOG"

  # close reports success (ptyKilled:true in the default 'present' fixture)
  # but the pane is still connected:true — despawn must not trust close alone.
  _install_fake_orca present
  run terminal_despawn term_abc123
  [ "$status" -eq 13 ]
  printf '%s\n' "$output" | grep -q '^runtime_error'

  local empty_path="$BATS_TEST_TMPDIR/empty-path-despawn"
  mkdir -p "$empty_path"
  PATH="$empty_path" run terminal_despawn term_abc123
  [ "$status" -eq 13 ]
  printf '%s\n' "$output" | grep -q '^runtime_error'

  # The design point itself, proven under a NON-conditional set -e: close's
  # own exit status (non-zero here) must not matter at all -- despawn always
  # reaches the pane_state re-check afterward and reports success once THAT
  # confirms gone (review, #1440).
  _install_fake_orca close_proc_fails_but_gone
  run bash -c 'set -euo pipefail; . "'"$SKILL_DIR"'/scripts/drivers/terminals/orca/ops.sh"; terminal_despawn term_abc123'
  [ "$status" -eq 0 ]
  [ "$output" = ok ]

  # pane_state itself returns non-zero (10) for unknown -- the SAME errexit
  # hazard on the very next line (review, #1440): `state="$(terminal_pane_state
  # ...)"` must not abort the caller either, or despawn's own "anything else
  # is 13" contract silently breaks for exactly the unknown case it names.
  # 'stale' makes show answer ok:false, so pane_state is unknown/10.
  _install_fake_orca stale
  run bash -c 'set -euo pipefail; . "'"$SKILL_DIR"'/scripts/drivers/terminals/orca/ops.sh"; terminal_despawn term_abc123; echo UNREACHABLE'
  [ "$status" -eq 13 ]
  printf '%s\n' "$output" | grep -q '^runtime_error'
  refute grep -q UNREACHABLE <<<"$output"
}

@test "orca: name renames via the tab title (team:name), mode makes no difference, and fails closed" {
  # Single-name driver (only the TAB title `rename` controls, see README) —
  # `mode` (key-only vs both) has nothing separate to skip, so both must
  # produce the identical --title argument.
  _install_fake_orca present
  agmsg_terminal_load orca
  run terminal_name term_abc123 team alice
  [ "$status" -eq 0 ]
  [ "$output" = ok ]
  grep -qF -- '[rename]' "$ARGV_LOG"
  grep -qF -- '[--title] [team:alice]' "$ARGV_LOG"

  : > "$ARGV_LOG"
  run terminal_name term_abc123 team alice key
  [ "$status" -eq 0 ]
  [ "$output" = ok ]
  grep -qF -- '[--title] [team:alice]' "$ARGV_LOG"

  _install_fake_orca rename_fails
  run terminal_name term_abc123 team alice
  [ "$status" -eq 13 ]
  printf '%s\n' "$output" | grep -q '^runtime_error'

  local empty_path="$BATS_TEST_TMPDIR/empty-path-name"
  mkdir -p "$empty_path"
  PATH="$empty_path" run terminal_name term_abc123 team alice
  [ "$status" -eq 13 ]
  printf '%s\n' "$output" | grep -q '^runtime_error'

  # Same errexit hazard and proof shape as terminal_spawn's create call
  # above (review, #1440): the orca PROCESS exiting non-zero must land on
  # the named 13, not abort the caller out from under set -e.
  _install_fake_orca rename_proc_fails
  run bash -c 'set -euo pipefail; . "'"$SKILL_DIR"'/scripts/drivers/terminals/orca/ops.sh"; terminal_name term_abc123 team alice; echo UNREACHABLE'
  [ "$status" -eq 13 ]
  refute grep -q UNREACHABLE <<<"$output"
}

@test "orca: poke sends text and Enter via terminal send, argv shaped correctly" {
  _install_fake_orca send_ok
  agmsg_terminal_load orca
  run terminal_poke term_abc123 "hello world"
  [ "$status" -eq 0 ]
  grep -q '^ok$' <<<"$output"
  grep -qF -- '[terminal] [send] [--terminal] [term_abc123] [--text] [hello world] [--enter] [--json]' "$ARGV_LOG"
}

@test "orca: poke is 10 when unreachable (not on PATH, or runtime_unavailable), 12 when answered but failed, never 13" {
  agmsg_terminal_load orca
  local empty_path="$BATS_TEST_TMPDIR/empty-path-poke"
  mkdir -p "$empty_path"
  PATH="$empty_path" run terminal_poke term_abc123 hi
  [ "$status" -eq 10 ]
  grep -q '^runtime_error$' <<<"$output"

  _install_fake_orca runtime_unavailable
  run terminal_poke term_abc123 hi
  [ "$status" -eq 10 ]
  grep -q '^runtime_error$' <<<"$output"

  _install_fake_orca send_fail
  run terminal_poke term_abc123 hi
  [ "$status" -eq 12 ]
  grep -q '^runtime_error$' <<<"$output"

  _install_fake_orca send_badjson
  run terminal_poke term_abc123 hi
  [ "$status" -eq 12 ]
  grep -q '^runtime_error$' <<<"$output"
}

@test "orca: poke is 12, never ok, when ok:true but result.send.accepted is false or missing (#1443 review)" {
  agmsg_terminal_load orca
  _install_fake_orca send_accepted_false
  run terminal_poke term_abc123 hi
  [ "$status" -eq 12 ]
  grep -q '^runtime_error$' <<<"$output"

  _install_fake_orca send_accepted_missing
  run terminal_poke term_abc123 hi
  [ "$status" -eq 12 ]
  grep -q '^runtime_error$' <<<"$output"
}

@test "orca: input_draft is unknown/10 when show reports no agentIdentity, and never calls read" {
  _install_fake_orca identity_absent
  agmsg_terminal_load orca
  run terminal_input_draft term_abc123
  [ "$status" -eq 10 ]
  [ "$output" = "unknown:no_agent_identity" ]
  refute grep -q '\[read\]' "$ARGV_LOG"
}

@test "orca: input_draft returns the exact draft text, base64-encoded, when agentIdentity is present" {
  _install_fake_orca identity_present_draft_present
  agmsg_terminal_load orca
  run terminal_input_draft term_abc123
  [ "$status" -eq 0 ]
  [ "$(base64 -d <<<"$output")" = "hello draft" ]
}

@test "orca: input_draft returns empty stdout (not unknown) when agentIdentity is present but draft's key is absent" {
  _install_fake_orca identity_present_draft_absent
  agmsg_terminal_load orca
  run terminal_input_draft term_abc123
  [ "$status" -eq 0 ]
  [ "$output" = "" ]
}

@test "orca: input_draft preserves a trailing newline and embedded newlines exactly (#1443 review)" {
  # Review (#1443): raw stdout + command substitution strips every trailing
  # newline, so "line one\nline two\n" and "line one\nline two" would be
  # indistinguishable without base64 -- this is the ONE contrast that would
  # fail if the encoding were dropped.
  _install_fake_orca identity_present_draft_multiline
  agmsg_terminal_load orca
  run terminal_input_draft term_abc123
  [ "$status" -eq 0 ]
  local decoded
  decoded="$(base64 -d <<<"$output"; printf x)"
  [ "$decoded" = "$(printf 'line one\nline two\n'; printf x)" ]
}

@test "orca: input_draft is 12, never a confirmed-empty 0, when draft is present but not a string (#1443 review)" {
  local mode
  for mode in identity_present_draft_null identity_present_draft_object identity_present_draft_number; do
    _install_fake_orca "$mode"
    agmsg_terminal_load orca
    run terminal_input_draft term_abc123
    [ "$status" -eq 12 ] || { echo "$mode: status=$status output=$output"; return 1; }
    grep -q 'was not text' <<<"$output" || { echo "$mode: expected a reason naming the bad type, got: $output"; return 1; }
  done
}

@test "orca: input_draft is 12, never a leaked partial draft, when the extraction's own sqlite3 call fails (#1443 review round 2)" {
  # Review round 2: "$(sqlite3 ...; printf x)" always exits 0 regardless of
  # sqlite3's own status, so a real extraction failure would otherwise
  # silently become a confirmed-empty 0. This fake sqlite3 passes every OTHER
  # call through to the real binary (json_valid/json_bool/json_type checks
  # earlier in the same function must keep working) and only fails, after
  # emitting partial garbage, the one json_extract(...,draft) call.
  _install_fake_orca identity_present_draft_present
  agmsg_terminal_load orca
  local real_sqlite3
  real_sqlite3="$(command -v sqlite3)"
  cat > "$FAKEBIN/sqlite3" <<EOF
#!/usr/bin/env bash
for a in "\$@"; do
  case "\$a" in
    *json_extract*result.terminal.draft*)
      printf 'PARTIAL-GARBAGE-MUST-NOT-LEAK'
      exit 1
      ;;
  esac
done
exec "$real_sqlite3" "\$@"
EOF
  chmod +x "$FAKEBIN/sqlite3"
  run terminal_input_draft term_abc123
  [ "$status" -eq 12 ]
  refute grep -q 'PARTIAL-GARBAGE-MUST-NOT-LEAK' <<<"$output"
}

@test "orca: input_draft is 12, never a leaked draft, when base64-encoding itself fails (#1443 review round 2)" {
  _install_fake_orca identity_present_draft_present
  agmsg_terminal_load orca
  cat > "$FAKEBIN/base64" <<'EOF'
#!/usr/bin/env bash
echo "fake base64: simulated failure" >&2
exit 1
EOF
  chmod +x "$FAKEBIN/base64"
  run terminal_input_draft term_abc123
  [ "$status" -eq 12 ]
  refute grep -qi 'hello draft' <<<"$output"
}

@test "orca: input_draft is unknown/10 when show itself cannot be reached or answers ok:false" {
  agmsg_terminal_load orca
  local empty_path="$BATS_TEST_TMPDIR/empty-path-draft"
  mkdir -p "$empty_path"
  PATH="$empty_path" run terminal_input_draft term_abc123
  [ "$status" -eq 10 ]
  grep -q '^unknown:orca_unreachable$' <<<"$output"

  _install_fake_orca stale
  run terminal_input_draft term_abc123
  [ "$status" -eq 10 ]
  grep -q '^unknown:orca_unreachable$' <<<"$output"
}

@test "orca: input_draft is 12, distinct from 10, when identity is confirmed but the draft read itself fails" {
  _install_fake_orca identity_absent
  agmsg_terminal_load orca
  # Reuse identity_absent's show (has no agentIdentity) is the wrong fixture for
  # this case; build a targeted one: agentIdentity present, but `read` itself
  # is broken.
  cat > "$FAKEBIN/orca" <<EOF
#!/usr/bin/env bash
{ printf 'orca'; for a in "\$@"; do printf ' [%s]' "\$a"; done; printf '\n'; } >> "$ARGV_LOG"
if [ "\$1" = terminal ] && [ "\$2" = show ]; then
  echo '{"ok":true,"result":{"terminal":{"connected":true,"agentIdentity":"claude"}}}'
  exit 0
elif [ "\$1" = terminal ] && [ "\$2" = read ]; then
  echo 'not json at all'
  exit 0
fi
exit 0
EOF
  chmod +x "$FAKEBIN/orca"
  run terminal_input_draft term_abc123
  [ "$status" -eq 12 ]
  refute grep -q "unknown:" <<< "$output"
}

# --- ABI completeness + structural clobber-proofing (#1014 review) -------

@test "abi: every driver defines every required terminal_* function" {
  # The declaration/implementation match flagged in review: an ops.sh missing a verb
  # would, after a prior load, silently run the previous driver's same-named
  # function. agmsg_terminal_load verifies the full set; loading each driver must
  # therefore succeed (a missing verb fails the load loudly).
  agmsg_terminal_load plain
  agmsg_terminal_load tmux
  agmsg_terminal_load herdr
  agmsg_terminal_load orca
}

@test "abi: capabilities= verbs are actually implemented by each driver" {
  local d cap fn
  for d in plain tmux herdr orca; do
    ( agmsg_terminal_load "$d"
      for cap in $(agmsg_terminal_get "$d" capabilities); do
        fn="terminal_$cap"
        declare -F "$fn" >/dev/null 2>&1 || { echo "$d advertises $cap but lacks $fn" >&2; exit 1; }
      done )
  done
}

@test "load: switching drivers does not inherit the previous driver's ops (clobber)" {
  _install_fake_tmux
  # Load tmux, then plain. plain has NO addressable pane, so its PEEK is
  # unsupported. If plain load left tmux's terminal_peek behind, peek on a pane id
  # would call tmux; instead it must be plain's unsupported.
  agmsg_terminal_load tmux
  agmsg_terminal_load plain
  run terminal_peek '%9'
  [ "$status" -eq 13 ]
  grep -q 'unsupported' <<<"$output"
  # And the tmux binary was never invoked by plain's peek.
  refute grep -q '^tmux ' "$ARGV_LOG"
}

@test "load: a driver missing an ABI function fails the load, leaving nothing behind" {
  # Register a broken external driver (missing terminal_poke) as a trusted plugin.
  local pdir="$TEST_SKILL_DIR/plugins/terminals/broken"
  mkdir -p "$pdir"
  printf 'name=broken\ncapabilities=\n' > "$pdir/terminal.conf"
  cat > "$pdir/ops.sh" <<'OPS'
terminal_check(){ echo ok; }
terminal_describe(){ printf 'name=broken\n'; }
terminal_detect(){ printf -- '-\n'; }
terminal_spawn(){ printf -- '-\n'; }
terminal_despawn(){ echo ok; }
terminal_peek(){ echo ok; }
terminal_name(){ echo ok; }
OPS
  mkdir -p "$TEST_SKILL_DIR/db"
  printf 'terminals/broken\t%s\n' "$pdir" > "$TEST_SKILL_DIR/db/trusted-plugins"
  # First load a good driver so a leftover COULD be borrowed. Call load DIRECTLY
  # with stderr to a FILE (NOT `run` or $(...), both subshells) so its unset
  # affects THIS shell, which is where "nothing left behind" must hold.
  agmsg_terminal_load plain
  local err="$TEST_SKILL_DIR/load.err" rc=0
  agmsg_terminal_load broken 2>"$err" || rc=$?
  [ "$rc" -ne 0 ]
  grep -q 'missing ABI functions' "$err"
  grep -q 'terminal_poke' "$err"
  # Nothing partial left behind: terminal_poke must be undefined now.
  refute declare -F terminal_poke
}

# --- fail-closed resolution (#1014 review) ------------------------------

@test "detect: tmux with an empty \$TMUX_PANE still PLACES in tmux (presence)" {
  # For placement, being in tmux is enough — spawn records the pane it CREATES,
  # not the caller's own. An empty $TMUX_PANE does not fall through to plain.
  export TMUX="/tmp/sock,1,0"
  unset TMUX_PANE
  run agmsg_terminal_resolve_placement "sess-x"
  [ "$status" -eq 0 ]
  [ "$output" = "tmux" ]
}

@test "detect: tmux with an empty \$TMUX_PANE is FATAL for naming, with a reason" {
  # For naming, we must identify the pane. Present-but-no-id is fatal: say why,
  # non-zero — better than naming nothing (the fail-closed rule lives on this side).
  export TMUX="/tmp/sock,1,0"
  unset TMUX_PANE
  run agmsg_terminal_resolve_name "sess-x"
  [ "$status" -ne 0 ]
  grep -q "cannot identify this pane" <<<"$output"
  grep -q "TMUX_PANE" <<<"$output"
}

@test "resolve: an override that names no real driver fails loudly, not '<typo>\t'" {
  export AGMSG_TERMINAL_DRIVER=tnux
  run agmsg_terminal_resolve_name "sess-x"
  [ "$status" -ne 0 ]
  grep -q "unknown terminal driver 'tnux'" <<<"$output"
}

# --- plain: OS-terminal spawn/despawn; peek/poke/name unsupported ------------

@test "plain: peek/poke/name are unsupported (no addressable pane)" {
  agmsg_terminal_load plain
  local v
  for v in peek poke name; do
    run "terminal_$v" "-" x y
    [ "$status" -eq 13 ]
    grep -q 'unsupported' <<<"$output"
  done
}

@test "plain: spawn runs the boot THROUGH the {cmd} template and returns its witnessed locator" {
  agmsg_terminal_load plain
  # The fake BOOT records that IT ran — so the test proves the template actually
  # launched the boot, not merely that the template's own side effect fired. A
  # dropped/garbled {cmd} would leave $ran absent (red), which a "touch marker;
  # ignore {cmd}" template would hide.
  local ran="$TEST_SKILL_DIR/boot-ran"
  local boot="$TEST_SKILL_DIR/boot"
  printf '#!/usr/bin/env bash\ntouch %q\nprintf '\''iterm\\t/dev/ttys040\\t123\\tSTART\\n'\'' > "$AGMSG_PLAIN_SPAWN_WITNESS"\n' "$ran" > "$boot"
  chmod +x "$boot"
  # The template invokes {cmd} directly (a runnable path), like a real terminal
  # would run the boot script.
  export AGMSG_TERMINAL="{cmd}"
  export AGMSG_PLAIN_SPAWN_WITNESS="$TEST_SKILL_DIR/plain-witness"
  run terminal_spawn alice /proj window "$boot"
  [ "$status" -eq 0 ]
  [ "$output" = "iterm:/dev/ttys040" ]
  [ -f "$ran" ]     # the boot itself ran, reached via the template
  run terminal_despawn "-"
  [ "$status" -eq 13 ]
  printf '%s\n' "$output" | grep -Fq 'emulator-qualified tty'
}

@test "plain: spawn ISOLATES backend stdout — the record-op result is exactly the locator" {
  # spawn is a record op: its stdout must be the id and nothing else. A backend
  # (here a {cmd} template) that writes to stdout must not pollute the captured result
  # — otherwise the caller reads '<noise>\n-' as the placement id. Capture stdout
  # ALONE (stderr, where the noise now goes as a diagnostic, is separated).
  agmsg_terminal_load plain
  local noisy="$TEST_SKILL_DIR/noisy-boot"
  printf '#!/usr/bin/env bash\necho "BACKEND STDOUT NOISE"\nprintf "and more\\n"\nprintf '\''iterm\\t/dev/ttys040\\t123\\tSTART\\n'\'' > "$AGMSG_PLAIN_SPAWN_WITNESS"\n' > "$noisy"
  chmod +x "$noisy"
  export AGMSG_TERMINAL="{cmd}"
  export AGMSG_PLAIN_SPAWN_WITNESS="$TEST_SKILL_DIR/plain-witness"
  local out rc=0
  out="$(terminal_spawn alice /proj window "$noisy" 2>/dev/null)" || rc=$?
  [ "$rc" -eq 0 ]
  [ "$out" = "iterm:/dev/ttys040" ]      # backend noise did not leak
}

@test "plain: a launched window without a witness fails loudly instead of returning '-'" {
  agmsg_terminal_load plain
  unset AGMSG_TEST_PLAIN_WITNESS_ROW
  local launched="$TEST_SKILL_DIR/window-launched"
  export AGMSG_TERMINAL="touch $launched; {cmd}"
  export AGMSG_PLAIN_SPAWN_WITNESS="$TEST_SKILL_DIR/missing-witness"
  export AGMSG_TEST_PLAIN_WITNESS_TRIES=1
  local boot="$TEST_SKILL_DIR/no-witness-boot"
  printf '#!/usr/bin/env bash\n:\n' > "$boot"
  chmod +x "$boot"

  run terminal_spawn alice /proj window "$boot"
  [ "$status" -eq 13 ]
  printf '%s\n' "$output" | grep -Fq 'did not report its tty and owner'
  [ -f "$launched" ]
  refute grep -qx -- '-' <<<"$output"
}

@test "plain: despawn verifies the owner witness before closing exactly that tty" {
  agmsg_terminal_load plain
  cat > "$FAKEBIN/ps" <<'EOF'
#!/usr/bin/env bash
case "$*" in *'tty='*) printf 'ttys040\n' ;; *'lstart='*) printf 'Sat Sep 13 02:10:11 2026\n' ;; esac
EOF
  cat > "$FAKEBIN/osascript" <<EOF
#!/usr/bin/env bash
printf '%s\n' "\$*" >> "$ARGV_LOG"
EOF
  cat > "$FAKEBIN/uname" <<'EOF'
#!/usr/bin/env bash
printf 'Darwin\n'
EOF
  chmod +x "$FAKEBIN/ps" "$FAKEBIN/osascript" "$FAKEBIN/uname"
  export PATH="$FAKEBIN:$PATH"

  run terminal_despawn 'iterm:/dev/ttys040' 'fence=iterm:tty=/dev/ttys040,pid=123,start=Sat_Sep_13_02:10:11_2026'
  [ "$status" -eq 0 ]
  [ "$output" = ok ]
  grep -Fq 'despawn /dev/ttys040' "$ARGV_LOG"

  run terminal_despawn 'iterm:/dev/ttys040' 'fence=iterm:tty=/dev/ttys040,pid=123,start=OTHER'
  [ "$status" -eq 10 ]
  printf '%s\n' "$output" | grep -Fq 'no longer matches'
}

# --- load failure cleanup: source failure, like missing-function, leaves nothing (review round 2) ---

@test "load: a driver whose ops.sh fails to source leaves no partial functions behind" {
  local pdir="$TEST_SKILL_DIR/plugins/terminals/halfsource"
  mkdir -p "$pdir"
  printf 'name=halfsource\ncapabilities=\n' > "$pdir/terminal.conf"
  # Defines some terminal_* (these parse and DO get defined), then the source
  # returns non-zero at runtime — so `. ops.sh` fails WITH partial functions live,
  # which is exactly what the source-failure cleanup must wipe. (A parse error
  # instead would define nothing, and the pre-source unset alone would pass the
  # test — this fixture makes the source-failure arm actually load-bearing.)
  cat > "$pdir/ops.sh" <<'OPS'
terminal_check(){ echo ok; }
terminal_despawn(){ echo ok; }
false
OPS
  mkdir -p "$TEST_SKILL_DIR/db"
  printf 'terminals/halfsource\t%s\n' "$pdir" > "$TEST_SKILL_DIR/db/trusted-plugins"
  agmsg_terminal_load plain
  local err="$TEST_SKILL_DIR/src.err" rc=0
  agmsg_terminal_load halfsource 2>"$err" || rc=$?
  [ "$rc" -ne 0 ]
  # Whatever the source defined before aborting must be gone, and no prior
  # driver's ops remain either.
  refute declare -F terminal_check
  refute declare -F terminal_despawn
  [ -z "$_AGMSG_TERMINAL_LOADED" ]
}

# --- herdr spawn target validation (review round 2) --------------------------------

@test "herdr: spawn rejects an unknown target instead of defaulting" {
  _install_fake_herdr "s"
  agmsg_terminal_load herdr
  export HERDR_PANE_ID='wC:p1'
  run terminal_spawn alice /proj paen-v bash -lc boot
  [ "$status" -eq 13 ]
  grep -q 'unknown target' <<<"$output"
  # It must NOT have split anything.
  refute grep -q '\[pane\] \[split\]' "$ARGV_LOG"
}

@test "herdr: spawn window without HERDR_WORKSPACE_ID fails explicitly, not a silent split" {
  _install_fake_herdr "s"
  agmsg_terminal_load herdr
  unset HERDR_WORKSPACE_ID
  export HERDR_PANE_ID='wC:p1'
  run terminal_spawn alice /proj window bash -lc boot
  [ "$status" -eq 13 ]
  grep -q 'needs HERDR_WORKSPACE_ID' <<<"$output"
  refute grep -q '\[pane\] \[split\]' "$ARGV_LOG"
}

# --- Review round 5: presence vs binary availability; errexit-safe reason read ---

@test "herdr: HERDR_ENV=1 with NO herdr binary still PLACES in herdr (presence != binary)" {
  # Restrict PATH so `herdr` is genuinely absent (this machine has a real one),
  # keeping bash/coreutils. TMUX is also set. Presence is HERDR_ENV alone, so
  # placement must pick herdr — not fall through to tmux/plain.
  export PATH="/usr/bin:/bin"
  command -v herdr >/dev/null 2>&1 && skip "herdr on the minimal PATH; cannot test absence here"
  export HERDR_ENV=1 TMUX="/tmp/s,1,0" TMUX_PANE="%4"
  run agmsg_terminal_resolve_placement "sess-x"
  [ "$status" -eq 0 ]
  [ "$output" = "herdr" ]
}

@test "herdr naming: 'agent list' cannot answer -> fatal, reason 'did not answer'" {
  # herdr present (HERDR_ENV=1) but its list errors: resolve-for-name is fatal and
  # The driver's reason reaches the error (the reason reaches A). A real herdr
  # is on PATH here, so shadow it with a failing fake.
  _fake_herdr_list_fails
  export HERDR_ENV=1
  run agmsg_terminal_resolve_name "sess-x"
  [ "$status" -ne 0 ]
  grep -q "did not answer" <<<"$output"
  refute grep -q "not among the live agents" <<<"$output"
}

@test "herdr naming: answered but no match -> fatal, reason 'not among live agents'" {
  _fake_herdr_list_empty
  export HERDR_ENV=1
  run agmsg_terminal_resolve_name "sess-x"
  [ "$status" -ne 0 ]
  grep -q "not among the live agents" <<<"$output"
  refute grep -q "did not answer" <<<"$output"
}

@test "herdr naming: exit-0 INVALID json -> did-not-answer, NOT 'no match' (json_valid gate)" {
  # POSITIVE PROOF the json_valid gate discriminates: a herdr that exits 0 with
  # non-JSON bytes must be "could not answer" (return 2), not silently downgraded to
  # "answered, this session is not among the agents". The two reasons are the two
  # sides named in review: garbage -> did-not-answer; empty valid array -> not-among.
  _fake_herdr_list_garbage
  export HERDR_ENV=1
  run agmsg_terminal_resolve_name "sess-x"
  [ "$status" -ne 0 ]
  grep -q "did not answer" <<<"$output"
  refute grep -q "not among the live agents" <<<"$output"
}

@test "resolve_name: no set -e leak; a BARE call still reaches and PRINTS the verdict line" {
  # Review round 6: the old control wrapped the call in `|| rc=$?`, which disables set -e
  # for the ENTIRE function body — so an internal errexit leak could not be observed.
  # This is a BARE call under `set -e`: two leak-prone sites run before the verdict —
  #   (1) the loop's `id="$(_detect_one herdr ...)"` returns non-zero (HERDR_ENV unset)
  #   (2) the reason read when errf=/dev/null (mktemp forced to fail)
  # Under bash 3.2 an unguarded either would ABORT before the verdict prints, so the
  # discriminator is the LINE, not the status (a clean return 1 and a mid-body abort
  # share status). Run under /bin/bash (3.2 on macOS) where the leak actually fires.
  cat > "$FAKEBIN/mktemp" <<'M'
#!/usr/bin/env bash
exit 1
M
  chmod +x "$FAKEBIN/mktemp"; export PATH="$FAKEBIN:$PATH"
  export TMUX="/tmp/s,1,0"; unset TMUX_PANE   # tmux present, no pane -> name is fatal
  unset HERDR_ENV                             # herdr tried first, detect returns non-zero
  run /bin/bash -c 'set -euo pipefail; source "'"$SKILL_DIR"'/scripts/lib/terminal-registry.sh"; agmsg_terminal_resolve_name sess-x'
  [ "$status" -eq 1 ]
  grep -q "cannot identify this pane to name it" <<<"$output"
}

@test "herdr naming: valid JSON, UNKNOWN schema ({}) -> did-not-answer, NOT 'no match'" {
  # 2026-09-01: a SUCCESSFUL json_each is not proof of a recognized list.
  # json_each on {} returns 0 rows and succeeds, which without the json_type gate
  # would misclassify an unknown schema as "answered, session not present". Only a
  # real ARRAY at a candidate path counts as answered. This is the OTHER side of the
  # empty-valid-array control; invalid-JSON alone does not cover this hole.
  _fake_herdr_list_unknown_schema           # payload {}
  export HERDR_ENV=1
  run agmsg_terminal_resolve_name "sess-x"
  [ "$status" -ne 0 ]
  grep -q "did not answer" <<<"$output"
  refute grep -q "not among the live agents" <<<"$output"
}

@test "herdr naming: valid JSON, UNKNOWN wrapper ({\"unknown\":[]}) -> did-not-answer" {
  # An object whose only array lives at an UNRECOGNIZED key must not be read as an
  # agent list. None of the candidate paths ($.result.agents, $, $.agents, $.result)
  # is an array here, so no path is queried -> could not answer.
  _fake_herdr_list_unknown_schema wrap      # payload {"unknown":[]}
  export HERDR_ENV=1
  run agmsg_terminal_resolve_name "sess-x"
  [ "$status" -ne 0 ]
  grep -q "did not answer" <<<"$output"
  refute grep -q "not among the live agents" <<<"$output"
}

@test "herdr naming: entry-shape drift (SCALAR agent_session) is did-not-answer, NOT not-among" {
  # 2026-09-01 (3rd instance of the shape): the answer depends on the session
  # id being COMPARED against a real entry, so schema drift is NOT a positive proof
  # of absence. A non-empty array whose entries are the OLD scalar-agent_session
  # shape has 0 expected-shape entries -> did-not-answer (return 2), not "answered,
  # not among". (The earlier version of this test asserted the misclassification.)
  _fake_herdr_list_scalar_session "sess-77"
  export HERDR_ENV=1
  run agmsg_terminal_resolve_name "sess-77"
  [ "$status" -ne 0 ]
  refute grep -q 'wC:p4' <<<"$output"
  grep -q "did not answer" <<<"$output"
  refute grep -q "not among the live agents" <<<"$output"
}

@test "herdr naming: real shape, a DIFFERENT live session -> not-among (the other side)" {
  # The both-sides control: real entry shape (well-formed agents), but this session
  # id is not among them. THIS is the only 'answered, not among' case. Paired with
  # the drift test above, it pins that only a real-shape entry set answers, and a
  # scalar/ill-formed one does not.
  _install_fake_herdr "sess-OTHER"           # a well-formed list whose only agent is someone else
  export HERDR_ENV=1
  run agmsg_terminal_resolve_name "sess-mine"
  [ "$status" -ne 0 ]
  grep -q "not among the live agents" <<<"$output"
  refute grep -q "did not answer" <<<"$output"
}

@test "herdr naming: a BARE PANE (no agent_session) is decidable — absent target is not-among" {
  # Live-measured: the real machine has a session-less pane among the agents.
  # A bare pane definitely is not the target, so it does NOT block a not-among answer
  # (the earlier well==alen rule treated it as unreadable, making not-among
  # unreachable — every absent session wrongly returned did-not-answer).
  _fake_herdr_list_bare_pane "sess-OTHER"
  export HERDR_ENV=1
  run agmsg_terminal_resolve_name "sess-mine"
  [ "$status" -ne 0 ]
  grep -q "not among the live agents" <<<"$output"
  refute grep -q "did not answer" <<<"$output"
}

@test "herdr naming: a BARE PANE does not block resolving a present target" {
  _fake_herdr_list_bare_pane "sess-mine"     # the agent entry IS this session; a bare pane also present
  export HERDR_ENV=1
  run agmsg_terminal_resolve_name "sess-mine"
  [ "$status" -eq 0 ]
  [ "$output" = "$(printf 'herdr\t%s:w1:p4' "$HERDR_SOCKET_PATH")" ]
}

@test "herdr naming: the bare-pane arm is POSITIVE by STRUCTURE — an unresolvable entry is did-not-answer" {
  # B recognizes a session-less pane by structure (2026-09-04), not by a value
  # or a key-name set — both drift while a pane lives. An entry is did-not-answer, never
  # a silent not-among, unless it is provably a bare pane: agent_session key absent, a
  # valid pane_id, the fixed identity anchor present, and NO field object/array-valued.
  # The crux is (d‴): a session hidden under a RENAMED key must not pass, in ANY shape —
  # an object OR an array. Each future_* / session_ids control hides sess-mine ITSELF,
  # so a too-broad B would return not-among for a session that is actually present.
  export HERDR_ENV=1
  local raw
  for raw in '{}' \
             '{"agent":"claude","agent_status":"running","future_session":{"value":"sess-mine"},"pane_id":"w1:p4","terminal_id":"tm1","tab_id":"t1","workspace_id":"w1"}' \
             '{"agent":"claude","agent_status":"idle","future_session":{"id":"sess-mine"},"pane_id":"w1:p4","terminal_id":"tm1","tab_id":"t1","workspace_id":"w1"}' \
             '{"agent":"claude","agent_status":"running","future_sessions":[{"id":"sess-mine"}],"pane_id":"w1:p4","terminal_id":"tm1","tab_id":"t1","workspace_id":"w1"}' \
             '{"agent":"claude","agent_status":"running","session_ids":["sess-mine"],"pane_id":"w1:p4","terminal_id":"tm1","tab_id":"t1","workspace_id":"w1"}' \
             '{"agent":"grok","agent_status":"running","pane_id":"w2:p2"}' \
             '{"agent":"grok","pane_id":"w2:p2","terminal_id":"tm1","tab_id":"t1"}' \
             '{"pane_id":"w2:p2"}' \
             '{"agent":"","pane_id":"BADFORM"}' \
             '{"agent":"grok","agent_status":"done","pane_id":"BADFORM","terminal_id":"tm1","tab_id":"t1","workspace_id":"w1"}' \
             '{"agent":"grok","agent_session":null,"pane_id":"BADFORM"}' \
             '{"agent":"claude","agent_session":"scalar","pane_id":"w2:p2"}'; do
    _fake_herdr_list_plus "$raw"
    run agmsg_terminal_resolve_name "sess-mine"
    [ "$status" -ne 0 ]              || { echo "FAIL resolved: $raw"; return 1; }
    grep -q "did not answer" <<<"$output" || { echo "FAIL not did-not-answer: $raw"; return 1; }
    refute grep -q "not among the live agents" <<<"$output" || { echo "FAIL claimed not-among: $raw"; return 1; }
  done
}

@test "herdr naming: a STRUCTURE-complete bare pane reaches not-among in every agent_status, named or with an unknown scalar" {
  # The other side of the arm: a pane that IS provably session-less (anchor present, all
  # scalar, agent_session absent) must be decidable REGARDLESS of agent_status's value,
  # so an absent target is not-among. This is what the value-pinned 'done' broke — the
  # real bare pane was 'working' and fell out (round-8 twice). Each raw below hides no
  # session; the target sess-mine is genuinely absent, so the answer is not-among.
  #   - working / idle / done: the live-changing value must NOT gate the answer.
  #   - an unknown SCALAR extension key: herdr adding a scalar field must not break it.
  #   - name + display_agent (a NAMED bare pane): DEFENSIVE — this state (name present,
  #     agent_session absent) was NOT observed as of 2026-09-04 (live measurement); display_agent
  #     was a string in one 2026-09-04 agent list. Kept so naming (this driver's own job)
  #     cannot silently make a member unresolvable.
  export HERDR_ENV=1
  local anchor='"terminal_id":"tm1","tab_id":"t1","workspace_id":"w1"'
  local raw
  for raw in '{"agent":"codex","agent_status":"working","pane_id":"w5:p3",'"$anchor"'}' \
             '{"agent":"codex","agent_status":"idle","pane_id":"w5:p3",'"$anchor"'}' \
             '{"agent":"codex","agent_status":"done","pane_id":"w5:p3",'"$anchor"'}' \
             '{"agent":"codex","agent_status":"working","new_scalar_field":"whatever","pane_id":"w5:p3",'"$anchor"'}' \
             '{"agent":"codex","agent_status":"done","name":"team__codex","display_agent":"team:codex","pane_id":"w5:p3",'"$anchor"'}'; do
    _fake_herdr_list_plus "$raw"
    run agmsg_terminal_resolve_name "sess-mine"
    [ "$status" -ne 0 ]                                     || { echo "FAIL resolved: $raw"; return 1; }
    grep -q "not among the live agents" <<<"$output"       || { echo "FAIL not not-among: $raw"; return 1; }
    refute grep -q "did not answer" <<<"$output"           || { echo "FAIL claimed did-not-answer: $raw"; return 1; }
  done
}

@test "herdr naming: target session with a MISSING/null pane_id -> did-not-answer (unaddressable)" {
  # Review round 10: pane_ok must be a definite 0/1, not a boolean that goes NULL when
  # pane_id is absent — else a target session with no pane_id falls into neither hit
  # (AND pane_ok) nor badhit (AND NOT pane_ok) and, if it is the only decidable
  # entry, reads as not-among though the target is present-but-unaddressable. Both a
  # MISSING pane_id and an explicit null must land in badhit -> did-not-answer.
  export HERDR_ENV=1
  local raw
  for raw in '{"agent":"claude","agent_session":{"value":"sess-mine"}}' \
             '{"agent":"claude","agent_session":{"value":"sess-mine"},"pane_id":null}'; do
    _fake_herdr_list_plus "$raw"
    run agmsg_terminal_resolve_name "sess-mine"
    [ "$status" -ne 0 ]                    || { echo "FAIL resolved: $raw"; return 1; }
    grep -q "did not answer" <<<"$output"  || { echo "FAIL not did-not-answer: $raw"; return 1; }
    refute grep -q "not among the live agents" <<<"$output" || { echo "FAIL claimed not-among: $raw"; return 1; }
  done
}

@test "herdr naming: MIXED array, target ABSENT -> did-not-answer (cannot rule out the malformed entry)" {
  # One layer further: >=1 well-formed entry proves some entries are readable,
  # NOT that the target is not hiding in a malformed sibling. Here alen=2 (a
  # well-formed other-session entry + a malformed one) and well=1; the searched
  # session is in neither well-formed slot. Absence is NOT provable — the target
  # could be the unread malformed entry — so this is did-not-answer, not not-among.
  _fake_herdr_list_mixed "sess-OTHER"
  export HERDR_ENV=1
  run agmsg_terminal_resolve_name "sess-mine"
  [ "$status" -ne 0 ]
  grep -q "did not answer" <<<"$output"
  refute grep -q "not among the live agents" <<<"$output"
}

@test "herdr naming: MIXED array, target IS the well-formed entry -> RESOLVES (find is decisive)" {
  # A positive find is decisive regardless of malformed siblings — we located the
  # pane. The malformed entry only blocks an ABSENCE claim, not a present one.
  _fake_herdr_list_mixed "sess-mine"         # the well-formed entry IS this session
  export HERDR_ENV=1
  run agmsg_terminal_resolve_name "sess-mine"
  [ "$status" -eq 0 ]
  [ "$output" = "$(printf 'herdr\t%s:wA:p1' "$HERDR_SOCKET_PATH")" ]
}

@test "herdr naming: a pane_id containing '|' is NOT well-formed -> did-not-answer (framing-safe)" {
  # JSON text can contain the '|' this function frames on. 'w1:p|4' passes
  # the skeleton but the '|' is caught by the safety class, so it exercises that
  # guard (not just the skeleton). Its entry is not well-formed -> the sole entry is
  # ill-formed -> did-not-answer, and no truncated/garbled pane is resolved.
  _fake_herdr_list_one_pane "sess-mine" 'w1:p|4'
  export HERDR_ENV=1
  run agmsg_terminal_resolve_name "sess-mine"
  [ "$status" -ne 0 ]
  grep -q "did not answer" <<<"$output"
  refute grep -q "not among the live agents" <<<"$output"
}

@test "herdr naming: a pane_id containing a newline is NOT well-formed -> did-not-answer" {
  # 'w1:p\n4' passes the skeleton (w…:p…) but the newline is caught by the safety
  # class, so this exercises the '*[^…]*' guard specifically, not just the skeleton.
  _fake_herdr_list_one_pane "sess-mine" 'w1:p\n4'    # \n is a JSON string escape -> a real newline
  export HERDR_ENV=1
  run agmsg_terminal_resolve_name "sess-mine"
  [ "$status" -ne 0 ]
  grep -q "did not answer" <<<"$output"
}

@test "herdr naming: the MEASURED real pane-id form (w1:p4) still RESOLVES (not over-narrowed)" {
  # Assert with the measured value that narrowing did not reject the real form.
  # Real herdr 0.8.0 on this machine emits w<n>:p<x> (w1:p4, w1:pB, w5:p3).
  _fake_herdr_list_one_pane "sess-mine" 'w1:p4'
  export HERDR_ENV=1
  run agmsg_terminal_resolve_name "sess-mine"
  [ "$status" -eq 0 ]
  [ "$output" = "$(printf 'herdr\t%s:w1:p4' "$HERDR_SOCKET_PATH")" ]
}

@test "herdr naming: the SEARCH predicate == the well-formed predicate (no numeric pane_id find)" {
  # The search must not be weaker than the count. A malformed entry that carries
  # the target agent_session.value but a NUMERIC pane_id is NOT well-formed; the
  # search must skip it (not return pane 123), and with a well-formed sibling present
  # the set is not fully comparable -> did-not-answer. A search predicate of only
  # (agent_session object + value match) would resolve '123' here.
  _fake_herdr_list_numeric_pane "sess-mine"
  export HERDR_ENV=1
  run agmsg_terminal_resolve_name "sess-mine"
  [ "$status" -ne 0 ]
  refute grep -q '123' <<<"$output"
  grep -q "did not answer" <<<"$output"
  refute grep -q "not among the live agents" <<<"$output"
}

@test "resolve order: NESTED herdr-in-tmux — tmux (produces %0) wins over herdr (present, no id)" {
  # 2026-09-01: a nested herdr-in-tmux inherits HERDR_* into a tmux server it
  # spawned. herdr says 'present' but resolves no pane; tmux CAN produce %0. The
  # id-producer must win (record tmux:%0 — the pane really is a tmux pane), not the
  # first-present. herdr is tried first in declaration order, so this proves the
  # preference is by id-produced, not by order.
  _fake_herdr_list_empty                       # herdr present, resolves nothing
  export HERDR_ENV=1
  export TMUX="/tmp/s,1,0" TMUX_PANE="%0"      # tmux present, has a pane
  run agmsg_terminal_resolve_name "sess-x"
  [ "$status" -eq 0 ]
  [ "$output" = "$(printf 'tmux\t/tmp/s:%%0')" ]
}

@test "resolve order: herdr broken AND no tmux pane -> FATAL with BOTH reasons, not silent plain" {
  # The load-bearing case: real herdr with the lookup broken, and $TMUX_PANE empty.
  # No candidate produces a nameable id. This must fail LOUDLY with EVERY present
  # candidate's reason (not one), rather than fall through to plain's '-' and succeed
  # silently. 'noisy wrong' beats 'silent wrong'.
  _fake_herdr_list_fails                        # herdr present, 'did not answer'
  export HERDR_ENV=1
  export TMUX="/tmp/s,1,0"; unset TMUX_PANE     # tmux present, no pane
  run agmsg_terminal_resolve_name "sess-x"
  [ "$status" -ne 0 ]
  refute grep -q $'^plain\t-' <<<"$output"      # did NOT silently resolve to plain
  grep -q "herdr:" <<<"$output"                 # BOTH reasons present, not one
  grep -q "tmux:" <<<"$output"
}

@test "resolve order: BOTH produce an id -> declaration order wins (herdr over tmux)" {
  # When more than one candidate produces a nameable id, the declaration order
  # (herdr > tmux > plain) is the tiebreak. herdr resolves its pane AND tmux has a
  # pane; herdr must win.
  _install_fake_herdr "sess-77"                 # herdr resolves wC:p4 for sess-77
  export HERDR_ENV=1
  export TMUX="/tmp/s,1,0" TMUX_PANE="%0"       # tmux also has a pane
  run agmsg_terminal_resolve_name "sess-77"
  [ "$status" -eq 0 ]
  [ "$output" = "$(printf 'herdr\t%s:wC:p4' "$HERDR_SOCKET_PATH")" ]
}

# --- naming vs placement: join must not take a seat's record ------------------
#
# The record is what peek/poke/despawn resolve a member's pane through, so the
# pane it names has to be the one HOLDING the seat. `join` proves nothing about
# that: the same identity can be joined from a second session while a first one
# holds it through actas. The assertion is deliberately on the OLD value's
# survival, not on "nothing broke" — a version that wiped the record to empty
# would pass the weaker form.
@test "terminal_name_self: without 'record' the seat's existing placement is untouched" {
  _install_fake_tmux
  export PATH="$FAKEBIN:$PATH"
  export TMUX="/tmp/fake,1,0" TMUX_PANE="%1"
  source "$SKILL_DIR/scripts/lib/actas-lock.sh"

  local rec; rec="$(agmsg_spawn_path seatteam alice)"
  mkdir -p "$(dirname "$rec")"
  printf 'tmux:%%HELD\t/proj/A\tclaude-code\n' > "$rec"
  local snapshot="$BATS_TEST_TMPDIR/placement.snapshot"
  cp "$rec" "$snapshot"

  # The second session names its own pane for the same identity, without claiming
  # the seat: the 6th argument is omitted, which is the default.
  run agmsg_terminal_name_self "" seatteam alice /proj/B claude-code
  [ "$status" -eq 0 ]

  # Positive control first: the pane WAS named, so a green result below cannot be
  # "the call did nothing".
  grep -q '\[select-pane\]' "$ARGV_LOG" || grep -q '\[set-option\]' "$ARGV_LOG"

  # `cmp`, not a captured string: command substitution strips trailing newlines,
  # so the string form cannot see a rewrite that changes only that. The sibling
  # test below had the same blind spot and was narrowed with it.
  cmp -s "$rec" "$snapshot"
  grep -q '%HELD' "$rec"
}

@test "terminal_name_self: with 'record' the placement is written" {
  _install_fake_tmux
  export PATH="$FAKEBIN:$PATH"
  export TMUX="/tmp/fake,1,0" TMUX_PANE="%1"
  source "$SKILL_DIR/scripts/lib/actas-lock.sh"

  local rec; rec="$(agmsg_spawn_path seatteam bob)"
  run agmsg_terminal_name_self "" seatteam bob /proj/B claude-code record
  [ "$status" -eq 0 ]
  [ -f "$rec" ]
  grep -q 'tmux:/tmp/fake:%1' "$rec"
}

@test "terminal_name_self: a failed record re-write leaves the EXISTING correct record intact (atomic)" {
  # SessionStart / actas re-name a pane that ALREADY has a correct record. A raw
  # `>` truncates it at open, so a write that then fails (ENOSPC / permission) has
  # destroyed the authority peek/poke/despawn depend on BEFORE it can report the
  # failure. agmsg_write_atomic writes a temp beside the record and renames, so a
  # failed write leaves the old record whole — the point of routing both writers
  # through it. Here the run dir is made read-only so the temp cannot be created.
  _install_fake_tmux
  export PATH="$FAKEBIN:$PATH"
  export TMUX="/tmp/fake,1,0" TMUX_PANE="%1"
  source "$SKILL_DIR/scripts/lib/actas-lock.sh"

  local rec; rec="$(agmsg_spawn_path seatteam carol)"
  mkdir -p "$(dirname "$rec")"
  printf 'tmux:%%OLD\t/proj/OLD\tclaude-code\n' > "$rec"    # a correct existing record
  chmod 500 "$(dirname "$rec")"                             # the re-write will fail

  run agmsg_terminal_name_self "" seatteam carol /proj/NEW claude-code record
  chmod 700 "$(dirname "$rec")"                             # restore for teardown
  [ "$status" -ne 0 ]                                       # the write failed and said so
  # the OLD record survives byte-for-byte — never truncated to empty or partial
  grep -q 'tmux:%OLD' "$rec"
  grep -q '/proj/OLD' "$rec"
}

# --- actas hands the terminal the identifier the TERMINAL knows ---------------
#
# The lock token and the terminal's identifier are different things. actas
# normalizes its argument into the composite "<sid>.<pid>" — a token that exists
# only inside agmsg — and that is right for the lock; herdr's agent_session.value
# is the BARE sid the CLI published. Passing the composite asks herdr a question
# it cannot answer, the answer is "cannot identify this pane", and the `|| true`
# on the naming call means the CLAIM still reports success. So a hand-started
# herdr seat claims its role and is silently unreachable to peek/poke.
#
# Driven through actas-claim.sh rather than the helper, because the defect is in
# what the caller passes. The sid goes in already composite so the normalizer's
# pid discovery cannot change what is under test.
@test "actas-claim: names the pane when the sid arrives COMPOSITE and herdr knows the bare one" {
  _install_fake_herdr "sess-bare"
  export HERDR_ENV=1
  export AGMSG_STORAGE_PATH="$TEST_SKILL_DIR/db/messages.db"
  bash "$SKILL_DIR/scripts/join.sh" seatteam alice claude-code /proj/A >/dev/null

  run bash "$SKILL_DIR/scripts/actas-claim.sh" /proj/A claude-code alice "sess-bare.4242"
  [ "$status" -eq 0 ]
  # Positive controls, both before the claim under test can be read as a pass:
  # the claim really happened, and the fake herdr really was reached (otherwise
  # "no rename" would only mean the resolver never ran).
  printf '%s' "$output" | grep -Fq 'status=ok'
  grep -Fq 'herdr [agent] [list]' "$ARGV_LOG"

  # The pane was named for this role.
  grep -Fq 'herdr [pane] [rename] [wC:p4] [seatteam:alice]' "$ARGV_LOG"

  # ...and the placement record points peek/poke at that pane.
  source "$SKILL_DIR/scripts/lib/actas-lock.sh"
  local rec; rec="$(agmsg_spawn_path seatteam alice)"
  [ -f "$rec" ]
  grep -Fq "herdr:$HERDR_SOCKET_PATH:wC:p4" "$rec"
}

# --- Registration does not adopt a terminal identity ------------------------

@test "join: tmux registration neither names the caller nor takes placement" {
  _install_fake_tmux
  export PATH="$FAKEBIN:$PATH"
  export TMUX="/tmp/fake,1,0" TMUX_PANE="%1"
  export AGMSG_STORAGE_PATH="$TEST_SKILL_DIR/db/messages.db"
  source "$SKILL_DIR/scripts/lib/actas-lock.sh"

  # A placement already held for this identity by whoever actually claimed it,
  # and a byte-for-byte snapshot of it to compare against afterwards.
  local rec; rec="$(agmsg_spawn_path seatteam alice)"
  mkdir -p "$(dirname "$rec")"
  printf 'tmux:%%HELD\t/proj/OLD\tclaude-code\n' > "$rec"
  local snapshot="$BATS_TEST_TMPDIR/placement.snapshot"
  cp "$rec" "$snapshot"

  run bash "$SKILL_DIR/scripts/join.sh" seatteam alice claude-code /proj/A
  [ "$status" -eq 0 ]

  refute grep -q '\[select-pane\]\|\[set-option\]' "$ARGV_LOG"

  # The seat's placement is not join's to take. `cmp`, not `[ "$(cat …)" = … ]`:
  # command substitution strips every trailing newline, so the string form is
  # blind to a rewrite that changes only that — measured, both ways, before this
  # line was written. Compared against the whole file, not against "a record
  # exists": a version that emptied it would pass the weaker form.
  cmp -s "$rec" "$snapshot"
  # What that file still says, spelled out for the next reader.
  grep -q '%HELD' "$rec"
  grep -q '/proj/OLD' "$rec"
}

@test "join: proxy registration leaves the caller untouched and actas records the member pane" {
  export CODEX_HOME="$TEST_SKILL_DIR/codex-profile"
  export AGMSG_CONFIG="$TEST_SKILL_DIR/config.json"
  export AGMSG_APP_BASE="$TEST_SKILL_DIR/app"
  export AGMSG_STORAGE_PATH="$TEST_SKILL_DIR/db/messages.db"
  export HERDR_ENV=1 HERDR_PANE_ID=wA:p1
  export LABEL_STATE="$TEST_SKILL_DIR/labels"
  printf 'caller:original' > "$LABEL_STATE"
  cat > "$FAKEBIN/herdr" <<'STUB'
#!/usr/bin/env bash
printf '%s\n' "$*" >> "$ARGV_LOG"
case "$1/$2" in
  pane/list)
    printf '{"result":{"panes":[{"pane_id":"wA:p1","label":"%s"}]}}\n' "$(cat "$LABEL_STATE")" ;;
  pane/get)
    label=member
    [ "$3" != wA:p1 ] || label="$(cat "$LABEL_STATE")"
    printf '{"result":{"pane":{"pane_id":"%s","label":"%s"}}}\n' "$3" "$label" ;;
  pane/rename)
    [ "$3" != wA:p1 ] || printf '%s' "$4" > "$LABEL_STATE" ;;
  agent/list) printf '{"result":{"agents":[]}}\n' ;;
  agent/get) printf '{"result":{"agent":{"pane_id":"%s"}}}\n' "$3" ;;
  agent/rename) : ;;
  *) exit 1 ;;
esac
STUB
  chmod +x "$FAKEBIN/herdr"
  export PATH="$FAKEBIN:$PATH"
  local project="$TEST_SKILL_DIR/project"
  mkdir -p "$project"
  run bash "$SKILL_DIR/scripts/join.sh" seatteam alice claude-code "$project"
  [ "$status" -eq 0 ]

  # Claim from the member's pane after registration by a different caller.
  export HERDR_PANE_ID=wB:p2
  run bash "$SKILL_DIR/scripts/actas-claim.sh" "$project" claude-code alice member-session
  [ "$status" -eq 0 ]
  source "$SKILL_DIR/scripts/lib/role-session.sh"
  local named
  named="$(agmsg_role_session_named seatteam alice)"
  [ "${named%%$'\t'*}" = "herdr:$HERDR_SOCKET_PATH:wB:p2" ]
  [ "$(cat "$LABEL_STATE")" = caller:original ]
  refute grep -Eq '^(pane|agent) rename wA:p1 ' "$ARGV_LOG"
  grep -Fq 'pane rename wB:p2 seatteam:alice' "$ARGV_LOG"
}

@test "join: a dedicated session_env does not authorize pane naming" {
  _install_fake_herdr "thread-right"
  export HERDR_ENV=1 CODEX_SANDBOX=marker CODEX_THREAD_ID=thread-right
  export CODEX_HOME="$TEST_SKILL_DIR/codex-profile"
  export AGMSG_STORAGE_PATH="$TEST_SKILL_DIR/db/messages.db"
  run bash "$SKILL_DIR/scripts/join.sh" seatteam alice codex /proj/A
  [ "$status" -eq 0 ]
  refute grep -q '\[rename\]' "$ARGV_LOG"
  source "$SKILL_DIR/scripts/lib/actas-lock.sh"
  local rec; rec="$(agmsg_spawn_path seatteam alice)"
  refute test -e "$rec"
}

# --- AGMSG_TERMINAL_NAMING=off drops the label and keeps the key (#1044) ------
#
# Two names, and only one of them is optional. The key is the name the TERMINAL
# addresses the agent by in its own namespace; the label is what a person reads.
# (peek/poke/despawn in this repo resolve through the placement record's pane id
# — an earlier version of this comment said the key, and that is false here.) A
# caller that wants no terminal writes at all is describing `plain`.
#
# Both drivers are exercised because the split is not the same shape in each:
# herdr has two commands (`pane rename` / `agent rename`), tmux has a pane option
# and a title. "Same idea, so same result" is not a measurement.
@test "naming off (tmux): the pane option is set and the title is not (#1044)" {
  _install_fake_tmux
  export PATH="$FAKEBIN:$PATH"
  export TMUX="/tmp/fake,1,0" TMUX_PANE="%1"
  export AGMSG_TERMINAL_NAMING=off

  run agmsg_terminal_name_self "" offteam alice /proj/A claude-code
  [ "$status" -eq 0 ]

  # The key: still set, because it is addressing.
  # The op and its arguments. The line now leads with `[-S] [<socket>]` — every
  # call is aimed at the server that owns the pane (#1051) — so anchoring on
  # `tmux [set-option]` would be asserting the absence of that fix.
  grep -Fq '[set-option] [-p] [-t] [%1] [@agmsg_agent] [offteam:alice]' "$ARGV_LOG"
  # And the aim itself, which is the new behaviour worth pinning.
  grep -Fq '[-S] [/tmp/fake]' "$ARGV_LOG"
  # The decoration: not set.
  refute grep -Fq 'select-pane' "$ARGV_LOG"
  refute grep -Fq 'rename-window' "$ARGV_LOG"
}

@test "naming ON by default (tmux): both the option and the title (#1044)" {
  _install_fake_tmux
  export PATH="$FAKEBIN:$PATH"
  export TMUX="/tmp/fake,1,0" TMUX_PANE="%1"
  unset AGMSG_TERMINAL_NAMING

  run agmsg_terminal_name_self "" onteam alice /proj/A claude-code
  [ "$status" -eq 0 ]
  grep -Fq '[@agmsg_agent] [onteam:alice]' "$ARGV_LOG"
  grep -Fq 'select-pane' "$ARGV_LOG"
}

@test "naming off (herdr): agent rename happens, pane rename does not (#1044)" {
  _install_fake_herdr "sess-off"
  export HERDR_ENV=1
  export AGMSG_TERMINAL_NAMING=off

  run agmsg_terminal_name_self "sess-off" offteam alice /proj/A claude-code
  [ "$status" -eq 0 ]

  # The key: still set.
  grep -Fq 'herdr [agent] [rename]' "$ARGV_LOG"
  # The visible label: not set.
  refute grep -Fq 'herdr [pane] [rename]' "$ARGV_LOG"
}

@test "naming ON by default (herdr): keeps existing names and records placement (#1631)" {
  _install_fake_herdr "sess-on"
  agmsg_terminal_load herdr
  source "$SKILL_DIR/scripts/lib/actas-lock.sh"
  export HERDR_ENV=1
  unset AGMSG_TERMINAL_NAMING

  export HERDR_AGENT_NAME=reviewer
  run agmsg_terminal_name_self "sess-on" onteam alice /proj/A claude-code record
  [ "$status" -eq 0 ]
  grep -Fq 'herdr [pane] [rename] [wC:p4] [onteam:alice]' "$ARGV_LOG"
  refute grep -Fq 'herdr [agent] [rename]' "$ARGV_LOG"
  local rec; rec="$(agmsg_spawn_path onteam alice)"
  grep -Fq "herdr:$HERDR_SOCKET_PATH:wC:p4" "$rec"
  [ "$(terminal_expected_label onteam alice "$HERDR_SOCKET_PATH:wC:p4")" = reviewer ]
  : > "$ARGV_LOG"
  AGMSG_TERMINAL_NAMING=off run agmsg_terminal_name_self "sess-on" onteam alice /proj/A claude-code record
  [ "$status" -eq 0 ]
  refute grep -Fq 'herdr [agent] [rename]' "$ARGV_LOG"
  refute grep -Fq 'herdr [pane] [rename]' "$ARGV_LOG"

  # A readable but unnamed agent still gets the internal key and placement.
  : > "$ARGV_LOG"
  unset HERDR_AGENT_NAME
  run agmsg_terminal_name_self "sess-on" onteam alice /proj/A claude-code record
  [ "$status" -eq 0 ]
  grep -Fq 'herdr [agent] [rename]' "$ARGV_LOG"
  grep -Fq 'herdr [pane] [rename] [wC:p4] [onteam:alice]' "$ARGV_LOG"
  grep -Fq "herdr:$HERDR_SOCKET_PATH:wC:p4" "$rec"
  [ "$(terminal_expected_label onteam alice "$HERDR_SOCKET_PATH:wC:p4")" = "$(_herdr_internal_key onteam alice)" ]

  # Unknown is not unnamed: malformed replies and replies about another pane
  # cannot authorize either rename or turn a retained name into a hash.
  local reply
  local kept_record; kept_record="$(_herdr_name_record_path onteam alice)"
  for reply in 'not json' '{}' '{"result":{"agent":{"pane_id":"w9:p9","name":"reviewer"}}}' \
    '{"result":{"agent":{"pane_id":"wC:p4","name":"reviewer\n"}}}' \
    '{"result":{"agent":{"pane_id":"wC:p4","name":"reviewer\u0000hidden"}}}'; do
    : > "$ARGV_LOG"
    printf 'existing decision\n' > "$kept_record"
    HERDR_AGENT_GET_JSON="$reply" run agmsg_terminal_name_self "sess-on" onteam alice /proj/A claude-code record
    [ "$status" -ne 0 ]
    refute grep -Fq 'herdr [agent] [rename]' "$ARGV_LOG"
    refute grep -Fq 'herdr [pane] [rename]' "$ARGV_LOG"
    [ "$(cat "$kept_record")" = 'existing decision' ]
  done
  : > "$ARGV_LOG"
  HERDR_AGENT_GET_FAIL=1 run agmsg_terminal_name_self "sess-on" onteam alice /proj/A claude-code record
  [ "$status" -ne 0 ]
  grep -Fq agent_not_found <<< "$output"
  refute grep -Fq 'herdr [agent] [rename]' "$ARGV_LOG"
  [ "$(cat "$kept_record")" = 'existing decision' ]
}

# --- a failed KEY is a failure, in the mode everybody uses (#1044) ------------
#
# The severities were backwards: the label's failure was fatal and the key's was
# swallowed with `|| true`, so "a member's name is never absent" held strictly in
# the reduced mode and not in the default one. Measured by a reviewer, not
# reasoned about: with the key rename failing, default mode returned rc=0 and
# printed `ok`.
#
# Both modes are asserted, because "it goes red under `off`" is not evidence
# about the default — that split is exactly what hid this.
@test "a failed key rename fails the naming, in DEFAULT mode (#1044)" {
  _install_fake_herdr "sess-k"
  export HERDR_ENV=1
  export HERDR_AGENT_RENAME_RC=1
  unset AGMSG_TERMINAL_NAMING

  run agmsg_terminal_name_self "sess-k" keyteam alice /proj/A claude-code
  [ "$status" -ne 0 ]

  # It really did get as far as trying, rather than failing earlier for some
  # other reason. The evidence used to be "the label was set first" — that was an
  # artefact of the old order, and the key now goes first precisely so a failed
  # label cannot take addressing down with it.
  grep -Fq 'herdr [agent] [rename]' "$ARGV_LOG"
}

@test "a failed key rename fails the naming, in KEY-ONLY mode too (#1044)" {
  _install_fake_herdr "sess-k"
  export HERDR_ENV=1
  export HERDR_AGENT_RENAME_RC=1
  export AGMSG_TERMINAL_NAMING=off

  run agmsg_terminal_name_self "sess-k" keyteam alice /proj/A claude-code
  [ "$status" -ne 0 ]
  grep -Fq 'herdr [agent] [rename]' "$ARGV_LOG"
}

# And the paired positive: the same setup with the rename succeeding must pass,
# or the two tests above are satisfied by naming being broken outright.
@test "the same setup with the key rename succeeding is green (#1044)" {
  _install_fake_herdr "sess-k"
  export HERDR_ENV=1
  export HERDR_AGENT_RENAME_RC=0
  unset AGMSG_TERMINAL_NAMING

  run agmsg_terminal_name_self "sess-k" keyteam alice /proj/A claude-code
  [ "$status" -eq 0 ]
}

# --- the label is decoration: its failure must not cost the addressing (#1044) -
#
# Reported by a reviewer against the previous revision: with the label renamed
# first and its failure fatal, a failed decoration returned 13 before the key was
# ever attempted. The requirement — a member's pane is never without a name —
# broke through a second door, and the fix for the first door (the key's failure
# no longer swallowed) did not touch it.
@test "a failed LABEL rename still leaves the member addressable (#1044)" {
  _install_fake_herdr "sess-l"
  export HERDR_ENV=1
  export HERDR_PANE_RENAME_RC=1     # the decoration fails
  export HERDR_AGENT_RENAME_RC=0    # the key would succeed, if it is reached
  unset AGMSG_TERMINAL_NAMING

  run agmsg_terminal_name_self "sess-l" labelteam alice /proj/A claude-code
  # Not fatal: the caller writes the placement record only on 0, and that record
  # is the other half of addressing — so failing here would throw away exactly
  # what this test is about.
  [ "$status" -eq 0 ]

  # The key was set. This is the assertion the previous revision could not pass.
  grep -Fq 'herdr [agent] [rename]' "$ARGV_LOG"
  # ...and the label really was attempted and really did fail, or the line above
  # proves nothing about this scenario.
  grep -Fq 'herdr [pane] [rename]' "$ARGV_LOG"
}

# --- a key that cannot be DERIVED is a failure, not an ok (#1044) -------------
#
# The commit that made the key fatal claimed this branch in a comment and left it
# unguarded: a reviewer's mutation that returned ok for an underivable key failed
# no test. A comment is not a check.
#
# `_herdr_internal_key` can fail three ways — the lib directory not resolving,
# `hash.sh` missing, and the hash itself failing. This drives the third: a
# `agmsg_sha256` that is present and returns non-zero. The other two are the same
# `return 1` one line apart and are not separately exercised.
@test "a key that cannot be derived fails the naming (#1044)" {
  _install_fake_herdr "sess-h"
  export HERDR_ENV=1
  unset AGMSG_TERMINAL_NAMING

  # Present, so the `command -v` guard passes, and failing, so the hash does not.
  agmsg_sha256() { return 1; }
  export -f agmsg_sha256 2>/dev/null || true

  run agmsg_terminal_name_self "sess-h" hashteam alice /proj/A claude-code
  [ "$status" -ne 0 ]

  # Nothing was renamed: no key could be built, so the member is not addressable
  # and saying `ok` would have claimed that it was.
  refute grep -Fq 'herdr [agent] [rename]' "$ARGV_LOG"
}

# A herdr whose `agent rename` answers `agent_not_found` (herdr's real shape,
# measured live: `{"error":{"code":"agent_not_found","message":"agent target
# <id> not found"}}` on stderr, exit 1) for the first N attempts, then
# succeeds -- standing in for the pane whose running process just restarted
# (measured: `codex resume` after the bridge was lost, #1631), where herdr's
# own passive detection of the new process takes a few seconds and has not
# caught up yet. Everything else matches _install_fake_herdr.
_install_fake_herdr_rename_recovers_from_not_found() {
  local sid="${1:-}" fail_times="${2:-1}" get_fail_times="${3:-0}"
  printf '%s' "$fail_times" > "$TEST_SKILL_DIR/rename-not-found-remaining"
  printf '%s' "$get_fail_times" > "$TEST_SKILL_DIR/get-not-found-remaining"
  cat > "$FAKEBIN/herdr" <<EOF
#!/usr/bin/env bash
{ printf 'herdr'; for a in "\$@"; do printf ' [%s]' "\$a"; done; printf '\n'; } >> "$ARGV_LOG"
counter="$TEST_SKILL_DIR/rename-not-found-remaining"
get_counter="$TEST_SKILL_DIR/get-not-found-remaining"
if [ "\$1" = agent ] && [ "\$2" = list ]; then
  printf '{"id":"1","result":{"type":"list","agents":[{"agent":"claude","agent_session":{"agent":"claude","kind":"id","source":"herdr:claude","value":"%s"},"pane_id":"wC:p4","display_agent":"team:alice","name":"a-key"}]}}\n' "$sid"
elif [ "\$1" = agent ] && [ "\$2" = get ]; then
  if [ "\${HERDR_QUERY_OTHER_ERROR:-}" = 1 ]; then
    echo '{"error":{"code":"permission_denied"}}' >&2; exit 1
  fi
  remaining="\$(cat "\$get_counter")"
  if [ "\$remaining" -gt 0 ]; then
    echo "\$((remaining - 1))" > "\$get_counter"
    echo '{"error":{"code":"agent_not_found"}}' >&2; exit 1
  fi
  kept="\${HERDR_AFTER_DETECTION_NAME:-}"
  if [ -n "\${HERDR_AFTER_RENAME_NAME:-}" ] && [ "\$(cat "\$counter")" = 0 ]; then
    kept="\$HERDR_AFTER_RENAME_NAME"
  fi
  printf '{"result":{"agent":{"pane_id":"%s","name":"%s"}}}\n' "\$3" "\$kept"
elif [ "\$1" = pane ] && [ "\$2" = get ]; then
  echo '{"result":{"pane":{"terminal_id":"term_retry"}}}'
elif [ "\$1" = pane ] && [ "\$2" = rename ]; then
  exit 0
elif [ "\$1" = agent ] && [ "\$2" = rename ]; then
  remaining="\$(cat "\$counter" 2>/dev/null || echo 0)"
  if [ "\$remaining" -gt 0 ]; then
    echo "\$((remaining - 1))" > "\$counter"
    echo '{"error":{"code":"agent_not_found","message":"agent target wC:p9 not found"},"id":"cli:agent:rename"}' >&2
    exit 1
  fi
  exit 0
fi
exit 0
EOF
  chmod +x "$FAKEBIN/herdr"
  export PATH="$FAKEBIN:$PATH"
  export HERDR_SOCKET_PATH="$TEST_SKILL_DIR/herdr.sock"
}

# --- a rename that fails only because herdr has not detected the agent YET
# retries instead of failing the seat outright (#1631: `codex resume` after
# the bridge was lost left the key unset, and re-running `/agmsg actas` right
# after did not fix it -- herdr's own passive detection of the newly
# (re)started process is not instant, and the single rename attempt this
# driver made before this fix landed in exactly that few-second window).
@test "terminal_name retries an 'agent_not_found' rename and succeeds once herdr catches up (#1631)" {
  _install_fake_herdr_rename_recovers_from_not_found "sess-retry" 3
  agmsg_terminal_load herdr

  run terminal_name 'wC:p9' teamx alice
  [ "$status" -eq 0 ]
  [ "$output" = ok ]
  # Three agent_not_found answers, then the one that actually renamed it.
  [ "$(grep -c '\[agent\] \[rename\]' "$ARGV_LOG")" -eq 4 ]

  # A real not-yet-detected agent makes get fail too, rather than returning
  # empty successful output. Keep a name that appears when detection catches up.
  : > "$ARGV_LOG"
  _install_fake_herdr_rename_recovers_from_not_found sess-retry 0 3
  HERDR_AFTER_DETECTION_NAME=reviewer run terminal_name wC:p9 teamx alice
  [ "$status" -eq 0 ]
  [ "$output" = ok ]
  [ "$(grep -c '\[agent\] \[get\]' "$ARGV_LOG")" -eq 4 ]
  refute grep -q '\[agent\] \[rename\]' "$ARGV_LOG"
  [ "$(terminal_expected_label teamx alice wC:p9)" = reviewer ]

  # Re-observe after rename fails: a newly registered, externally named agent
  # is not permission to retry the stale plan to overwrite its name.
  : > "$ARGV_LOG"
  _install_fake_herdr_rename_recovers_from_not_found sess-retry 1
  HERDR_AFTER_RENAME_NAME=reviewer run terminal_name wC:p9 teamx alice
  [ "$status" -eq 0 ]
  [ "$(grep -c '\[agent\] \[rename\]' "$ARGV_LOG")" -eq 1 ]
  [ "$(grep -c '\[agent\] \[get\]' "$ARGV_LOG")" -eq 2 ]
  [ "$(terminal_expected_label teamx alice wC:p9)" = reviewer ]

  : > "$ARGV_LOG"
  _install_fake_herdr_rename_recovers_from_not_found sess-retry 0 99
  run terminal_name wC:p9 teamx alice
  [ "$status" -eq 13 ]
  [ "$(grep -c '\[agent\] \[get\]' "$ARGV_LOG")" -eq 51 ]
  refute grep -q '\[agent\] \[rename\]' "$ARGV_LOG"

  # Unrelated observation failures are refused immediately, not retried.
  : > "$ARGV_LOG"
  HERDR_QUERY_OTHER_ERROR=1 run terminal_name wC:p9 teamx alice
  [ "$status" -eq 13 ]
  [ "$(grep -c '\[agent\] \[get\]' "$ARGV_LOG")" -eq 1 ]
  refute grep -q '\[agent\] \[rename\]' "$ARGV_LOG"
}

# The retry is bounded and specific to agent_not_found: a rename that never
# recovers still fails (no infinite loop), and a DIFFERENT failure (no
# agent_not_found body at all, same shape test_terminal_registry.bats's other
# HERDR_AGENT_RENAME_RC=1 tests already use) is not retried at all -- which
# this asserts directly, by call count, rather than only by the end result
# those other tests already cover.
@test "terminal_name does not retry a rename failure that is not 'agent_not_found' (#1631)" {
  _install_fake_herdr "sess-k"
  export HERDR_AGENT_RENAME_RC=1
  agmsg_terminal_load herdr

  run terminal_name 'wC:p9' teamx alice
  [ "$status" -ne 0 ]
  [ "$(grep -c '\[agent\] \[rename\]' "$ARGV_LOG")" -eq 1 ]
}

# --- a driver that is missing a required op does not load (#1051) -------------
#
# The registry has always refused a driver missing an ABI function; what it did
# not have is anything that NOTICES when the required set grows. #1051 adds
# `terminal_pane_state`, and the failure mode named when it was approved is
# "someone adds an op and forgets to add it to `_AGMSG_TERMINAL_REQUIRED`" — a
# hole that leaves the op optional in practice while the contract says otherwise.
#
# So this asserts the coupling in both directions:
#   a driver missing the NEW op is refused  — the required set really includes it
#   the refusal names the missing function  — an operator can act on it
#   the shipped drivers all satisfy it      — the requirement is not vacuous
@test "a driver missing terminal_pane_state is refused, by name (#1051)" {
  local d="$TEST_SKILL_DIR/scripts/drivers/terminals/stubby"
  mkdir -p "$d"
  printf 'name=stubby\ncapabilities=\n' > "$d/terminal.conf"
  # DERIVE the set from the registry, minus the one op under test. An enumerated
  # list here silently falls behind the moment another op joins the required set:
  # the stub is then missing two ops, the loader names whichever it finds first,
  # and the positive control below cannot load at all. (Measured — terminal_where
  # and terminal_arrange landed on the base and did exactly that.)
  local fn
  : > "$d/ops.sh"
  for fn in $_AGMSG_TERMINAL_REQUIRED; do
    [ "$fn" = terminal_pane_state ] && continue
    printf '%s() { return 0; }\n' "$fn" >> "$d/ops.sh"
  done
  # The derivation is only meaningful if it actually left the op out, and only
  # honest if it wrote the others.
  refute grep -q 'terminal_pane_state' "$d/ops.sh"
  [ "$(grep -c '() { return 0; }' "$d/ops.sh")" -ge 8 ]

  run agmsg_terminal_load stubby
  [ "$status" -ne 0 ]
  printf '%s' "$output" | grep -Fq 'terminal_pane_state'

  # Positive control: the same driver WITH the op loads. Without it, this test
  # also passes when `agmsg_terminal_load` is broken for every input.
  printf 'terminal_pane_state() { echo unknown; return 13; }\n' >> "$d/ops.sh"
  run agmsg_terminal_load stubby
  [ "$status" -eq 0 ]
}

@test "every shipped driver implements the required set (#1051)" {
  local drv
  for drv in tmux herdr plain; do
    run agmsg_terminal_load "$drv"
    [ "$status" -eq 0 ] || { echo "driver $drv failed to load: $output"; return 1; }
  done
}

# --- terminal_pane_state: the three answers, and what earns each one (#1051) --
#
# `terminal_despawn` cannot answer "is that pane still there?": measured on a
# throwaway server, `kill-pane` returns non-zero both for a pane already gone and
# for one it could not close, and the driver maps both to 13. So a graceful
# teardown that WORKED would have had to report needs-force.
#
# The answers are not symmetric in cost. `present` and `unknown` keep the
# placement record; `gone` DELETES it, and that is the only irreversible one — so
# `gone` has to be earned, and every uncertainty resolves to `unknown`.
_fake_tmux_server() {   # <mode: alive|empty|noserver|broken>
  local mode="$1"
  cat > "$FAKEBIN/tmux" <<EOF
#!/usr/bin/env bash
{ printf 'tmux'; for a in "\$@"; do printf ' [%s]' "\$a"; done; printf '\n'; } >> "$ARGV_LOG"
# Skip the server selector the driver puts first, the way real tmux does.
if [ "\$1" = -S ]; then shift 2; fi
case "$mode" in
  alive)    [ "\$1" = list-panes ] && echo '%1'; exit 0 ;;
  empty)    [ "\$1" = list-panes ] && exit 0; exit 0 ;;
  noserver) echo "no server running on /tmp/fake-sock" >&2; exit 1 ;;
  broken)   echo "some other tmux failure" >&2; exit 1 ;;
esac
EOF
  chmod +x "$FAKEBIN/tmux"
  export PATH="$FAKEBIN:$PATH"
}

@test "pane_state: the pane is in its server's list -> present (#1051)" {
  _fake_tmux_server alive
  agmsg_terminal_load tmux
  run terminal_pane_state "/tmp/fake-sock:%1"
  [ "$status" -eq 0 ]
  [ "$output" = present ]
  # Asked the server the ref names, not whichever one was reachable.
  grep -Fq '[-S] [/tmp/fake-sock]' "$ARGV_LOG"
}

@test "pane_state: the server answers and the pane is not in it -> gone (#1051)" {
  _fake_tmux_server empty
  agmsg_terminal_load tmux
  run terminal_pane_state "/tmp/fake-sock:%1"
  [ "$status" -eq 0 ]
  [ "$output" = gone ]
}

@test "pane_state: the server is no longer running -> gone (#1051)" {
  # The ordinary case for a member that had its own window: closing the last pane
  # ends the server. Measured — without this the answer was `unknown` exactly
  # when the teardown had worked. The discriminator is tmux SAYING so; the socket
  # file survives the server's exit and proves nothing.
  _fake_tmux_server noserver
  agmsg_terminal_load tmux
  run terminal_pane_state "/tmp/fake-sock:%1"
  [ "$status" -eq 0 ]
  [ "$output" = gone ]
}

@test "pane_state: any OTHER failure is unknown, not gone (#1051)" {
  _fake_tmux_server broken
  agmsg_terminal_load tmux
  run terminal_pane_state "/tmp/fake-sock:%1"
  [ "$status" -eq 10 ]
  [ "$output" = unknown ]
}

@test "pane_state: an id with no socket cannot name an authority -> unknown (#1051)" {
  # A record written before refs carried the server. Two servers can both hold
  # `%1`, so there is no one to ask — and answering `gone` here is what deletes a
  # live member's record.
  _fake_tmux_server alive
  agmsg_terminal_load tmux
  run terminal_pane_state "%1"
  [ "$status" -eq 10 ]
  [ "$output" = unknown ]
}

@test "pane_state: plain says it cannot be asked, and that is not 'gone' (#1051)" {
  agmsg_terminal_load plain
  run terminal_pane_state "-"
  [ "$status" -eq 13 ]
  [ "$output" = unknown ]
}

# --- herdr pane_state: `gone` is a claim about the WHOLE list (#1051) ---------
#
# The first version asked only "is the container an array?" and then read "no
# entry matched" as absence. An array whose entries were never inspected proves
# nothing: a target sitting in an entry this driver cannot read came back as
# `gone`, and `gone` is the answer that deletes the record. Aligned with
# `_herdr_pane_for_session`, which only says not-among when EVERY entry is
# decidable.
#
# A herdr `agent list` carrying the two MEASURED decidable entries plus one raw
# caller-supplied entry, so a test can add exactly one undecidable entry and
# nothing else. The two fixed entries both carry a grammatical pane_id and the
# identity anchor (agent/terminal_id/tab_id/workspace_id), so on their own the
# list is fully decidable.
_fake_herdr_list_anchored_plus() {
  local raw="$1"
  printf '#!/usr/bin/env bash\n[ "$1" = agent ] && [ "$2" = list ] && { echo '"'"'{"id":"1","result":{"type":"list","agents":[{"agent":"claude","agent_session":{"agent":"claude","kind":"id","source":"herdr:claude","value":"sess-OTHER"},"pane_id":"w1:p4","terminal_id":"tm0","tab_id":"t0","workspace_id":"w0"},{"agent":"codex","agent_status":"working","tab_id":"t1","terminal_id":"tm1","workspace_id":"w1","pane_id":"w5:p3"}%s]}}'"'"'; exit 0; }\nexit 0\n' "$raw" > "$FAKEBIN/herdr"
  chmod +x "$FAKEBIN/herdr"; export PATH="$FAKEBIN:$PATH"
}

# --- every id-taking tmux op honours BOTH ref forms (#1051, review) ----------
#
# Putting the socket in the ref made the WRITERS emit `<socket>:%N`; the READERS
# were not counted at the same time, and four of them pattern-matched a bare
# `%`/`@` and called an ambient `tmux`. Those are TWO defects per site, not one:
# a ref stripped but not routed reaches whatever server is ambient, where the
# same pane id is a DIFFERENT pane — which is where #1051 started.
#
# The op list is DERIVED, not typed: the ABI minus the ops that take no pane id.
# A new id-taking op therefore fails this test until it is covered, instead of
# quietly inheriting the old assumption (the fixture-enumeration mistake, again).
# terminal_find_by_label is on this list because its argument is a LABEL, not a
# ref: it searches for the pane rather than being told which one, so there is no
# owning server in its input to honour -- it asks the server the caller is on.
# Its confirmation partner terminal_label_of DOES take a ref and is swept.
# terminal_id_ok takes a ref STRING but never addresses a server: it is the
# grammar the sweep's own refs must pass (#1141 review moved it into the
# driver), so "did it reach the owning server" does not apply. What keeps it
# honest is the oracle table in the "#1141 review" section: the socket form
# and the legacy bare form are both accepted, as the registry accepted them.
# terminal_enumerate_panes takes NO argument at all: it is the op that DISCOVERS
# servers rather than being handed one, so there is no owning server in its input
# either. It still honours #1051 -- it addresses each server it found with that
# server's own socket and emits every row socket-qualified -- and that is checked
# where it belongs, in test_sweep_enumeration.bats, against a fake tmux whose
# per-socket answers the test writes.
# terminal_peek_styled (#1389): tmux implements it now (`capture-pane -e`,
# measured live against real `claude` and real `codex` to give the same SGR
# dim signal herdr's `pane read --format ansi` does), so it is an ordinary
# id-taking op and belongs in the sweep below like terminal_peek, not in
# this exclusion list -- removed from here on purpose.
# terminal_enumerate_agent_panes (#2000) lists every pane's agent and directory so a
# hand-started agent's pane can be found; it takes no id, and tmux does not expose the
# agent per pane, so tmux has no such op by design (a seat there stays no_pane).
# terminal_input_draft is different in kind from the rest of this list: it DOES
# take a pane id and DOES address a server, but tmux/herdr solve "is there a
# real draft in the box" a different way already (peek_styled + a two-snapshot
# screen diff, in scripts/lib/safe-poke.sh) and are staying on that method —
# this hook exists only because orca has no styled-screen read to build that on.
# So it is excluded here not because it has no id/server, but because tmux
# genuinely does not implement it, by design, this release; wiring it in is a
# separate, later decision, not an oversight this sweep should flag.
_TMUX_NO_ID_OPS="terminal_check terminal_describe terminal_detect terminal_spawn terminal_capability terminal_find_by_label terminal_id_ok terminal_enumerate_panes terminal_enumerate_agent_panes terminal_input_draft terminal_expected_label terminal_instance_for_ref terminal_id_split terminal_self_env terminal_epoch"

# op -> the argument list to call it with, using SOCKID/BAREID as the id slot.
_tmux_op_args() {
  case "$1" in
    terminal_arrange) printf '%s place_below %s' "$2" "$2" ;;
    terminal_poke)    printf '%s hello' "$2" ;;
    terminal_name)    printf '%s k label' "$2" ;;
    terminal_team_input_ready) printf '%s claude' "$2" ;;
    *)                printf '%s' "$2" ;;
  esac
}

@test "every id-taking tmux op derives from the ABI and is covered here (#1051)" {
  # The guard for the table above: if the ABI grows an id-taking op, this fails
  # until _tmux_op_args and the two tests below have seen it. Without this the
  # coverage claim is only as current as the day it was typed.
  local op uncovered=""
  for op in $_AGMSG_TERMINAL_REQUIRED $_AGMSG_TERMINAL_OPTIONAL; do
    case " $_TMUX_NO_ID_OPS " in *" $op "*) continue ;; esac
    grep -q "^${op}() {" scripts/drivers/terminals/tmux/ops.sh || uncovered="$uncovered $op(missing)"
  done
  [ -z "$uncovered" ] || { echo "not implemented by the tmux driver:$uncovered"; return 1; }
  # And the exclusion list is not a place to hide an op: every name in it must be
  # a real ABI op, or a typo silently drops a reader from the sweep.
  for op in $_TMUX_NO_ID_OPS; do
    case " $_AGMSG_TERMINAL_REQUIRED $_AGMSG_TERMINAL_OPTIONAL " in
      *" $op "*) : ;;
      *) echo "exclusion names a non-op: $op"; return 1 ;;
    esac
  done
}

@test "a socket-qualified ref reaches the OWNING server, with a bare -t (#1051)" {
  _fake_tmux_server alive
  agmsg_terminal_load tmux
  local op args n=0 want=0
  for op in $_AGMSG_TERMINAL_REQUIRED $_AGMSG_TERMINAL_OPTIONAL; do
    case " $_TMUX_NO_ID_OPS " in *" $op "*) continue ;; esac
    want=$((want + 1))
    : > "$ARGV_LOG"
    # shellcheck disable=SC2046
    run $op $(_tmux_op_args "$op" '/tmp/fake-sock:%1')
    # Not asserting success: some ops legitimately answer unsupported/unknown
    # against a stub. What must hold is HOW they asked.
    if [ -s "$ARGV_LOG" ]; then
      n=$((n + 1))
      grep -Fq '[-S] [/tmp/fake-sock]' "$ARGV_LOG" \
        || { echo "$op: did not select the owning server"; cat "$ARGV_LOG"; return 1; }
      refute grep -Fq '[/tmp/fake-sock:%1]' "$ARGV_LOG" \
        || { echo "$op: passed the socket-qualified id through as a target"; cat "$ARGV_LOG"; return 1; }
    fi
  done
  # Positive control. Every assertion above is inside `if [ -s ... ]`, so an op
  # that stops invoking tmux is checked by nothing and the sweep shrinks in
  # silence — "0 findings" and "never ran" would look identical. Measured: all
  # of them invoke tmux today, so anything less is a real change to explain.
  [ "$n" -eq "$want" ] || { echo "only $n of $want id-taking ops reached tmux"; return 1; }
}

@test "a LEGACY bare ref still works and selects no server (#1051)" {
  # Without this half, making every op REQUIRE a socket would pass the test
  # above. Legacy bare refs are real input: agmsg_terminal_ref_terminal accepts
  # a schemeless bare tmux id on purpose, and records written before the socket
  # axis carry exactly that.
  _fake_tmux_server alive
  agmsg_terminal_load tmux
  local op silent=""
  for op in $_AGMSG_TERMINAL_REQUIRED $_AGMSG_TERMINAL_OPTIONAL; do
    case " $_TMUX_NO_ID_OPS " in *" $op "*) continue ;; esac
    : > "$ARGV_LOG"
    # shellcheck disable=SC2046
    run $op $(_tmux_op_args "$op" '%1')
    if [ -s "$ARGV_LOG" ]; then
      refute grep -Fq '[-S]' "$ARGV_LOG" \
        || { echo "$op: selected a server for a ref that names none"; cat "$ARGV_LOG"; return 1; }
      continue
    fi
    silent="$silent $op"
    # An op that invoked nothing asserted nothing, so name why it is allowed to.
    # `pane_state` is the ONE deliberate abstainer: a bare id names no server, so
    # there is nobody to ask, and `gone` here would delete a live member's
    # record. It must say so — unknown/10 — rather than merely doing nothing.
    [ "$op" = terminal_pane_state ] \
      || { echo "$op invoked no tmux for a legacy bare ref (silently refused?)"; return 1; }
    [ "$status" -eq 10 ] && [ "$output" = unknown ] \
      || { echo "pane_state abstained without saying unknown/10: status=$status out=$output"; return 1; }
  done
  # The abstainer list is pinned, not counted: a second op going quiet would keep
  # any >=N count green while its half of the sweep asserted nothing, and
  # "everything now requires a socket" would read as a pass.
  [ "$silent" = " terminal_pane_state" ] \
    || { echo "unexpected set of ops invoking nothing:$silent"; return 1; }
}

@test "pane_state (herdr): the pane is in the list -> present (#1051)" {
  _fake_herdr_list_anchored_plus ""
  agmsg_terminal_load herdr
  run terminal_pane_state "w5:p3"
  [ "$status" -eq 0 ]
  [ "$output" = present ]
}

@test "pane_state (herdr): every entry decidable and no match -> gone (#1051)" {
  # The positive control for the one below: with the SAME two entries and nothing
  # added, an absent pane is honestly gone. Without this, the `unknown` test
  # cannot tell "the extra entry made it undecidable" from "this driver can never
  # say gone".
  _fake_herdr_list_anchored_plus ""
  agmsg_terminal_load herdr
  run terminal_pane_state "w9:p9"
  [ "$status" -eq 0 ]
  [ "$output" = gone ]
}

@test "pane_state (herdr): ONE undecidable entry and no match -> unknown, not gone (#1051)" {
  # Differs from the control above by exactly one array element: an object with a
  # grammatical pane_id but no identity anchor, so this driver cannot say it is a
  # herdr pane at all. The target could be that entry under a shape we do not
  # read, so absence is not established — and `gone` here would delete a live
  # member's record.
  _fake_herdr_list_anchored_plus ',{"pane_id":"w2:p2"}'
  agmsg_terminal_load herdr
  run terminal_pane_state "w9:p9"
  [ "$status" -eq 10 ]
  [ "$output" = unknown ]
}

@test "pane_state (herdr): an undecidable entry does not hide a MATCH (#1051)" {
  # `hit` is deliberately looser than the decidability test: an exact pane_id
  # match is evidence the pane exists whatever else the list looks like, and
  # `present` keeps the record. Being permissive toward the cheap answer is not
  # the same mistake as being permissive toward the destructive one.
  _fake_herdr_list_anchored_plus ',{"pane_id":"w2:p2"}'
  agmsg_terminal_load herdr
  run terminal_pane_state "w2:p2"
  [ "$status" -eq 0 ]
  [ "$output" = present ]
}

# --- a socket path may contain a space (#1051) --------------------------------
#
# The record is one TAB-separated line, so what breaks it is a TAB or a newline.
# An ordinary space does not, and a socket under a home directory with a space in
# it is perfectly normal — refusing 0x20 would reject a legitimate ref.
@test "ref grammar: a tmux socket path containing a SPACE is accepted (#1051)" {
  [ "$(agmsg_terminal_ref_terminal 'tmux:/Users/A B/tmp/s:%3')" = 'tmux' ]
  [ "$(agmsg_terminal_ref_id 'tmux:/Users/A B/tmp/s:%3')" = '/Users/A B/tmp/s:%3' ]
}

@test "ref grammar: a tmux socket path containing a TAB or newline is refused (#1051)" {
  # These are the bytes that actually corrupt the record's framing — it is one
  # TAB-separated line — and they are the only ones that need refusing.
  local bad
  for bad in "$(printf 'tmux:/tmp/a\tb:%%3')" "$(printf 'tmux:/tmp/a\nb:%%3')"; do
    run agmsg_terminal_ref_terminal "$bad"
    [ "$status" -ne 0 ] || { echo "FAIL: control byte accepted in '$bad'"; return 1; }
    [ -z "$output" ]    || { echo "FAIL: printed '$output'"; return 1; }
  done
}

# --- #1114 placement guard: a seat does not take a pane another seat already records ---
#
# Four directions, because the guard is only worth anything if it also gets out
# of the way: another seat holds it -> neither named nor marked nor recorded;
# nobody holds it -> named and recorded; this seat's own record holds it ->
# rewritten; this SEAT under another TEAM holds it -> recorded. The guard is
# kept alongside #1112's label-first resolution (a label makes a wrong answer
# less likely, not impossible); these go only if the guard does, as a separate
# decision. The "seam" tests further down pin the two mechanisms together.

@test "terminal_name_self record: a pane ANOTHER seat's record claims is neither named, marked, nor recorded (#1114)" {
  _install_fake_tmux
  export PATH="$FAKEBIN:$PATH"
  export TMUX="/tmp/fake,1,0" TMUX_PANE="%1"
  source "$SKILL_DIR/scripts/lib/actas-lock.sh"
  source "$SKILL_DIR/scripts/lib/role-session.sh"

  # A peer already records the very pane this seat is about to resolve. That is
  # the codex shape: three seats inherit one daemon's environment, so all three
  # resolve the same pane. The check has to sit BEFORE the rename: a guard that
  # spared only the record still let each seat relabel and rekey the daemon's
  # pane (another seat's) and mark itself as named there.
  local peer; peer="$(agmsg_spawn_path seatteam peer)"
  mkdir -p "$(dirname "$peer")"
  # The ref carries the socket (#1051), so the fixture has to spell it the way
  # resolution does -- `tmux:%1` claims a DIFFERENT pane and the guard would
  # correctly not fire. (Measured: the first version of this test wrote the
  # short form and passed for the wrong reason.)
  printf 'tmux:/tmp/fake:%%1\t/proj/PEER\tclaude-code\n' > "$peer"
  local peer_snapshot="$BATS_TEST_TMPDIR/peer.snapshot"
  cp "$peer" "$peer_snapshot"

  local mine; mine="$(agmsg_spawn_path seatteam taker)"
  refute test -e "$mine"
  : > "$ARGV_LOG"

  run agmsg_terminal_name_self "" seatteam taker /proj/MINE claude-code record
  # Declined, not failed: the seat is fine, the pane is somebody else's.
  [ "$status" -eq 0 ]

  # The reason is said, not swallowed -- it names both sides and the way out.
  grep -q 'did not name or record' <<<"$output"
  grep -q 'tmux:/tmp/fake:%1' <<<"$output"
  grep -q "peer" <<<"$output"
  grep -q 'drop or despawn' <<<"$output"

  # NOT named: no write reached the terminal (the resolve-time reads may).
  refute grep -qE '\[set-option\]|\[select-pane\]' "$ARGV_LOG"
  # NOT marked: this seat does not believe it is named on that pane.
  [ -z "$(agmsg_role_session_named seatteam taker 2>/dev/null)" ]
  # NOT recorded, and the peer's record is byte-identical.
  cmp -s "$peer" "$peer_snapshot"
  refute test -e "$mine"
}

@test "terminal_name_self record: still names and records when no other seat claims the pane (#1114)" {
  # The partner. Without it, a guard that refused every write would pass the test
  # above, and #1111 -- the reason placement is recorded at all -- would be dead.
  _install_fake_tmux
  export PATH="$FAKEBIN:$PATH"
  export TMUX="/tmp/fake,1,0" TMUX_PANE="%1"
  source "$SKILL_DIR/scripts/lib/actas-lock.sh"

  # A peer exists, but on a DIFFERENT pane: the directory is not empty, so this
  # also shows the scan distinguishes panes rather than merely finding files.
  local peer; peer="$(agmsg_spawn_path seatteam elsewhere)"
  mkdir -p "$(dirname "$peer")"
  printf 'tmux:/tmp/fake:%%2\t/proj/PEER\tclaude-code\n' > "$peer"

  local mine; mine="$(agmsg_spawn_path seatteam writer)"
  run agmsg_terminal_name_self "" seatteam writer /proj/MINE claude-code record
  [ "$status" -eq 0 ]
  refute grep -q 'did NOT record it' <<<"$output"
  grep -q '^tmux:/tmp/fake:%1	/proj/MINE	claude-code$' "$mine"
}

@test "terminal_name_self record: re-recording its OWN pane is not a conflict (#1114)" {
  # The seat's own record names the same pane. The scan must skip the seat's own
  # file, or every seat would refuse to refresh itself after the first write.
  # The seed and the expectation differ in the project field, so a refresh that
  # did not happen is visible.
  _install_fake_tmux
  export PATH="$FAKEBIN:$PATH"
  export TMUX="/tmp/fake,1,0" TMUX_PANE="%1"
  source "$SKILL_DIR/scripts/lib/actas-lock.sh"

  local mine; mine="$(agmsg_spawn_path seatteam again)"
  mkdir -p "$(dirname "$mine")"
  printf 'tmux:/tmp/fake:%%1\t/proj/OLD\tclaude-code\n' > "$mine"

  run agmsg_terminal_name_self "" seatteam again /proj/NEW claude-code record
  [ "$status" -eq 0 ]
  refute grep -q 'did not name or record' <<<"$output"
  grep -q '^tmux:/tmp/fake:%1	/proj/NEW	claude-code$' "$mine"
}

@test "terminal_name_self record: a seat's own record is rewritten from an OLD pane to the one it is in (#1114)" {
  # The seat moved (or its record was stale): its own row holds a different
  # pane. Its own row never blocks it, and the row ends up saying where it is.
  # Seed and expectation differ in the REF, so "left as it was" is red.
  _install_fake_tmux
  export PATH="$FAKEBIN:$PATH"
  export TMUX="/tmp/fake,1,0" TMUX_PANE="%1"
  source "$SKILL_DIR/scripts/lib/actas-lock.sh"

  local mine; mine="$(agmsg_spawn_path seatteam mover)"
  mkdir -p "$(dirname "$mine")"
  printf 'tmux:/tmp/fake:%%OLD\t/proj/MINE\tclaude-code\n' > "$mine"

  run agmsg_terminal_name_self "" seatteam mover /proj/MINE claude-code record
  [ "$status" -eq 0 ]
  refute grep -q 'did not name or record' <<<"$output"
  grep -q '\[set-option\]' "$ARGV_LOG"
  grep -q '^tmux:/tmp/fake:%1	/proj/MINE	claude-code$' "$mine"
  refute grep -q '%OLD' "$mine"
}

@test "terminal_name_self record: the same SEAT under another TEAM is not a rival claim (#1114)" {
  # run/ is flat: one seat in two teams has two records for the same pane. The
  # first version of the guard scanned every team and blocked a seat with its
  # own other-team record, so a seat acting in its second team was never
  # recorded there (measured on a host where every seat is in two teams).
  _install_fake_tmux
  export PATH="$FAKEBIN:$PATH"
  export TMUX="/tmp/fake,1,0" TMUX_PANE="%1"
  source "$SKILL_DIR/scripts/lib/actas-lock.sh"

  # Both teams exist on disk: "this seat under another team" is decided by
  # rebuilding this agent's record path for each existing team, never by
  # cutting the file name.
  mkdir -p "$SKILL_DIR/teams/otherteam" "$SKILL_DIR/teams/seatteam"
  local other_team; other_team="$(agmsg_spawn_path otherteam twice)"
  mkdir -p "$(dirname "$other_team")"
  printf 'tmux:/tmp/fake:%%1\t/proj/MINE\tclaude-code\n' > "$other_team"

  local mine; mine="$(agmsg_spawn_path seatteam twice)"
  refute test -e "$mine"

  run agmsg_terminal_name_self "" seatteam twice /proj/MINE claude-code record
  [ "$status" -eq 0 ]
  refute grep -q 'did not name or record' <<<"$output"
  grep -q '^tmux:/tmp/fake:%1	/proj/MINE	claude-code$' "$mine"
  # A different seat on the same pane is still refused (the same scan).
  local rival; rival="$(agmsg_spawn_path seatteam rival)"
  run agmsg_terminal_name_self "" seatteam rival /proj/MINE claude-code record
  [ "$status" -eq 0 ]
  grep -q 'did not name or record' <<<"$output"
  refute test -e "$rival"
}

# --- #1114 follow-up: refs are compared as PANES, not as strings --------------------

@test "placement guard: a LEGACY socket-less peer record still claims the pane (#1114 follow-up)" {
  # The record format accepts `%N` / `@N` from before refs carried the server
  # (#1051), and those are the oldest records -- the ones most likely to belong
  # to somebody else. Compared as strings, `%1` never matches `tmux:<sock>:%1`,
  # so the guard waves the write through exactly there. Compared as panes, it
  # claims.
  _install_fake_tmux
  export PATH="$FAKEBIN:$PATH"
  export TMUX="/tmp/fake,1,0" TMUX_PANE="%1"
  source "$SKILL_DIR/scripts/lib/actas-lock.sh"

  local peer; peer="$(agmsg_spawn_path seatteam legacypeer)"
  mkdir -p "$(dirname "$peer")"
  printf '%%1\t/proj/PEER\tclaude-code\n' > "$peer"

  local mine; mine="$(agmsg_spawn_path seatteam newcomer)"
  : > "$ARGV_LOG"
  run agmsg_terminal_name_self "" seatteam newcomer /proj/MINE claude-code record
  [ "$status" -eq 0 ]
  grep -q 'did not name or record' <<<"$output"
  grep -q 'seatteam__legacypeer' <<<"$output"
  refute grep -qE '\[set-option\]|\[select-pane\]' "$ARGV_LOG"
  refute test -e "$mine"
}

@test "placement guard: a peer on a DIFFERENT tmux server is not a claim (#1114 follow-up)" {
  # The partner, and the reason the rule is scoped rather than "same pane id
  # wins": a pane id is not unique across tmux servers (#1051). When BOTH refs
  # name a server and the servers differ, they are different panes and the write
  # proceeds. Only an UNKNOWN server counts as a claim.
  _install_fake_tmux
  export PATH="$FAKEBIN:$PATH"
  export TMUX="/tmp/fake,1,0" TMUX_PANE="%1"
  source "$SKILL_DIR/scripts/lib/actas-lock.sh"

  local peer; peer="$(agmsg_spawn_path seatteam otherserver)"
  mkdir -p "$(dirname "$peer")"
  printf 'tmux:/tmp/OTHERSOCK:%%1\t/proj/PEER\tclaude-code\n' > "$peer"

  local mine; mine="$(agmsg_spawn_path seatteam sameid)"
  run agmsg_terminal_name_self "" seatteam sameid /proj/MINE claude-code record
  [ "$status" -eq 0 ]
  refute grep -q 'did not name or record' <<<"$output"
  grep -q '^tmux:/tmp/fake:%1	/proj/MINE	claude-code$' "$mine"
}

@test "placement guard: the pane splitter agrees with the registry's own ref parsers on every accepted form (#1114 follow-up)" {
  # The splitter mirrors agmsg_terminal_ref_terminal / agmsg_terminal_ref_id
  # inline (no fork per scanned record). Two grammars for one format drift; this
  # pins them together on the bare legacy id, the scheme without a socket, the
  # full tmux form, and herdr (whose ids contain a colon that is NOT a socket).
  local ref term id sock halves instance pane
  for ref in '%7' '@3' 'tmux:%7' 'tmux:/tmp/s:%7' 'tmux:/tmp/with:colon:%7' 'herdr:w1:pB' 'herdr:v2:/run/a%3Ab.sock:w1:pB' 'plain:-' 'orca:term_11111111-2222-3333-4444-555555555555'; do
    _agmsg_placement_split "$ref" || { echo "FAIL: split refused $ref"; return 1; }
    term="$(agmsg_terminal_ref_terminal "$ref")" || { echo "FAIL: registry refused $ref"; return 1; }
    id="$(agmsg_terminal_ref_id "$ref")"
    [ "$_AGMSG_PS_TERM" = "$term" ] || { echo "FAIL: $ref term $_AGMSG_PS_TERM vs $term"; return 1; }
    case "$term" in
      tmux) sock="${id%:*}"; [ "$sock" = "$id" ] && sock=""; id="${id##*:}"
            [ "$_AGMSG_PS_SOCK" = "$sock" ] || { echo "FAIL: $ref sock $_AGMSG_PS_SOCK vs $sock"; return 1; } ;;
      *)    [ -z "$_AGMSG_PS_SOCK" ] || { echo "FAIL: $ref has a socket on $term"; return 1; }; sock="" ;;
    esac
    if halves="$(_agmsg_terminal_id_split "$term" "$id")"; then
      instance="${halves%%$'\t'*}"; pane="${halves#*$'\t'}"
      if [ -z "$sock" ] && [ "$id" = "$pane" ]; then id="$instance:$pane"; fi
    fi
    [ "$_AGMSG_PS_ID" = "$id" ] || { echo "FAIL: $ref id $_AGMSG_PS_ID vs $id"; return 1; }
  done
  # And an unknown scheme is refused by all three readers.
  refute _agmsg_placement_split 'bogus:thing'
  refute agmsg_terminal_ref_terminal 'bogus:thing'
  refute agmsg_terminal_ref_id 'bogus:thing'
  # A registered generic driver still owns its id grammar; this malformed
  # handle must not become readable just because the scheme is recognized.
  refute agmsg_terminal_ref_terminal 'orca:term_not-a-uuid'
  refute agmsg_terminal_ref_id 'orca:term_not-a-uuid'
  refute _agmsg_placement_split 'orca:term_not-a-uuid'
}

# --- #1114 follow-up (review): "this seat" is exact, and unreadable is a claim ------

@test "placement guard: a peer whose name ENDS in this seat's name is another seat (#1114 review)" {
  # "__" is legal inside an agent name (validate allows it). Cutting the record
  # file name at the last "__" made peer foo__bar look like bar, and bar took
  # foo__bar's pane. The comparison is on whole record paths built by the
  # encoder for each existing team, so the peer is a rival here.
  _install_fake_tmux
  export PATH="$FAKEBIN:$PATH"
  export TMUX="/tmp/fake,1,0" TMUX_PANE="%1"
  source "$SKILL_DIR/scripts/lib/actas-lock.sh"
  mkdir -p "$SKILL_DIR/teams/seatteam"

  local peer; peer="$(agmsg_spawn_path seatteam foo__bar)"
  mkdir -p "$(dirname "$peer")"
  printf 'tmux:/tmp/fake:%%1\t/proj/PEER\tclaude-code\n' > "$peer"

  local mine; mine="$(agmsg_spawn_path seatteam bar)"
  : > "$ARGV_LOG"
  run agmsg_terminal_name_self "" seatteam bar /proj/MINE claude-code record
  [ "$status" -eq 0 ]
  grep -q 'did not name or record' <<<"$output"
  grep -q 'seatteam__foo__bar' <<<"$output"
  refute grep -qE '\[set-option\]|\[select-pane\]' "$ARGV_LOG"
  refute test -e "$mine"

  # And the mirror: this seat is foo__bar, the peer is bar -- still a rival.
  rm -f "$peer"
  peer="$(agmsg_spawn_path seatteam bar)"
  printf 'tmux:/tmp/fake:%%1\t/proj/PEER\tclaude-code\n' > "$peer"
  mine="$(agmsg_spawn_path seatteam foo__bar)"
  run agmsg_terminal_name_self "" seatteam foo__bar /proj/MINE claude-code record
  [ "$status" -eq 0 ]
  grep -q 'seatteam__bar' <<<"$output"
  refute test -e "$mine"
}

@test "placement guard: a peer record whose ref cannot be read as a pane is a CLAIM, not a pass (#1114 review)" {
  # unknown spelling, and an empty record: neither can be ruled out as this
  # pane, so both claim and are named, so a person can drop them.
  _install_fake_tmux
  export PATH="$FAKEBIN:$PATH"
  export TMUX="/tmp/fake,1,0" TMUX_PANE="%1"
  source "$SKILL_DIR/scripts/lib/actas-lock.sh"

  local peer; peer="$(agmsg_spawn_path seatteam garbled)"
  mkdir -p "$(dirname "$peer")"
  printf 'unknown:ref\t/proj/PEER\tclaude-code\n' > "$peer"
  local mine; mine="$(agmsg_spawn_path seatteam careful)"
  : > "$ARGV_LOG"
  run agmsg_terminal_name_self "" seatteam careful /proj/MINE claude-code record
  [ "$status" -eq 0 ]
  grep -q 'did not name or record' <<<"$output"
  grep -q 'seatteam__garbled' <<<"$output"
  refute grep -qE '\[set-option\]|\[select-pane\]' "$ARGV_LOG"
  refute test -e "$mine"

  rm -f "$peer"
  peer="$(agmsg_spawn_path seatteam blank)"
  : > "$peer"
  run agmsg_terminal_name_self "" seatteam careful /proj/MINE claude-code record
  [ "$status" -eq 0 ]
  grep -q 'seatteam__blank' <<<"$output"
  refute test -e "$mine"

  # A registered driver with a malformed id is still unreadable, not a
  # different pane. Otherwise a valid self ref could pass the guard beside a
  # peer record that claims an unparseable handle.
  rm -f "$peer"
  peer="$(agmsg_spawn_path seatteam invalidorca)"
  mkdir -p "$(dirname "$peer")"
  printf 'orca:term_not-a-uuid\t/proj/PEER\tclaude-code\n' > "$peer"
  run _agmsg_placement_claimed_by 'orca:term_11111111-2222-3333-4444-555555555555' seatteam careful
  [ "$status" -eq 0 ] || return 1
  [ "$output" = 'seatteam__invalidorca' ]
}

@test "placement guard: this seat's OWN ref unreadable as a pane is undecidable -> neither named nor recorded (#1114 review)" {
  _install_fake_tmux
  export PATH="$FAKEBIN:$PATH"
  export TMUX="/tmp/fake,1,0" TMUX_PANE="%1"
  source "$SKILL_DIR/scripts/lib/actas-lock.sh"
  mkdir -p "$SKILL_DIR/run"

  # The helper itself: rc 1, prints nothing.
  run _agmsg_placement_claimed_by 'bogus:thing' seatteam who
  [ "$status" -eq 1 ]
  [ -z "$output" ]

  # Through the naming function, with the ref composer handing back a spelling
  # the guard cannot read: the seat says so, types nothing, records nothing.
  agmsg_terminal_ref() { printf 'bogus:thing\n'; }
  local mine; mine="$(agmsg_spawn_path seatteam who)"
  : > "$ARGV_LOG"
  run agmsg_terminal_name_self "" seatteam who /proj/MINE claude-code record
  [ "$status" -eq 0 ]
  grep -q 'cannot be read as a pane' <<<"$output"
  refute grep -qE '\[set-option\]|\[select-pane\]' "$ARGV_LOG"
  refute test -e "$mine"
}

@test "placement guard: a record under a VANISHED team is dropped and the seat acting now is recorded, without a warning" {
  # A team dropped with its run/ record left behind: the record is older than
  # any seat now acting, so it is replaced rather than left to warn on every
  # action. A claimant whose team still exists keeps the guard (control below).
  _install_fake_tmux
  export PATH="$FAKEBIN:$PATH"
  export TMUX="/tmp/fake,1,0" TMUX_PANE="%1"
  source "$SKILL_DIR/scripts/lib/actas-lock.sh"
  mkdir -p "$SKILL_DIR/teams/seatteam"          # the live team exists; "gone" does not

  local stale; stale="$(agmsg_spawn_path gone alice)"
  mkdir -p "$(dirname "$stale")"
  printf 'tmux:/tmp/fake:%%1\t/proj/OLD\tclaude-code\n' > "$stale"

  local mine; mine="$(agmsg_spawn_path seatteam alice)"
  : > "$ARGV_LOG"
  run agmsg_terminal_name_self "" seatteam alice /proj/MINE claude-code record
  [ "$status" -eq 0 ]
  refute grep -q 'did not name or record' <<<"$output"
  refute test -e "$stale"
  grep -q '^tmux:/tmp/fake:%1	/proj/MINE	claude-code$' "$mine"

  # Control: a genuine other seat gets no such hint.
  rm -f "$stale"
  local rival; rival="$(agmsg_spawn_path seatteam bob)"
  printf 'tmux:/tmp/fake:%%1\t/proj/PEER\tclaude-code\n' > "$rival"
  run agmsg_terminal_name_self "" seatteam alice /proj/MINE claude-code record
  grep -q "recorded as seatteam__bob's" <<<"$output"
  refute grep -q 'no longer exists' <<<"$output"

  # No proof the team is gone, no drop: a name without a team/agent split, and
  # a teams directory that cannot be listed, both keep the claimant.
  rm -f "$rival"
  local nosplit; nosplit="$(dirname "$mine")/spawn.unsplittable"
  printf 'tmux:/tmp/fake:%%1\t/proj/PEER\tclaude-code\n' > "$nosplit"
  run agmsg_terminal_name_self "" seatteam alice /proj/MINE claude-code record
  grep -q "recorded as unsplittable's" <<<"$output"
  test -e "$nosplit"
  rm -f "$nosplit"
  printf 'tmux:/tmp/fake:%%1\t/proj/PEER\tclaude-code\n' > "$stale"
  chmod 111 "$SKILL_DIR/teams"
  run agmsg_terminal_name_self "" seatteam alice /proj/MINE claude-code record
  chmod 755 "$SKILL_DIR/teams"
  grep -q "recorded as gone__alice's" <<<"$output"
  test -e "$stale"

  # The record is re-read before it is dropped: one that moved to another pane
  # while the owner was being looked up is not the record that was judged.
  chmod 755 "$SKILL_DIR/teams"
  # The record moves during the LAST owner lookup, the one right before removal.
  _agmsg_placement_claimant_here_now() {
    if [ -e "$BATS_TEST_TMPDIR/asked" ]; then
      printf 'tmux:/tmp/fake:%%2\t/proj/LIVE\tclaude-code\n' > "$stale"
    fi
    : > "$BATS_TEST_TMPDIR/asked"
    echo unknown
  }
  run agmsg_terminal_name_self "" seatteam alice /proj/MINE claude-code record
  test -e "$stale"
  grep -q '%2' "$stale"
}

@test "placement guard: a claimant whose session is confirmed gone lets a live seat take the pane; a claimant still there still refuses (#1485)" {
  # elder's session ended; resumer's fresh session now sits in the same
  # herdr pane. elder's spawn record still claims it (first-writer-wins,
  # #1114), but elder's own role-session record names the session that used
  # to hold it.
  export HERDR_ENV=1 HERDR_PANE_ID='wC:p4'
  unset TMUX TMUX_PANE
  export AGMSG_TERMINAL_DRIVER=herdr
  source "$SKILL_DIR/scripts/lib/actas-lock.sh"
  source "$SKILL_DIR/scripts/lib/role-session.sh"

  local rival; rival="$(agmsg_spawn_path seatteam elder)"
  mkdir -p "$(dirname "$rival")"
  printf 'herdr:%s:wC:p4\t/proj/OLD\tclaude-code\n' "$HERDR_SOCKET_PATH" > "$rival"
  agmsg_role_session_record seatteam elder old-sid /proj/OLD claude-code
  agmsg_role_session_mark_named seatteam elder "herdr:$HERDR_SOCKET_PATH:wC:p4" 1

  local mine; mine="$(agmsg_spawn_path seatteam resumer)"

  # CONTROL: elder's session is confirmed STILL live in this exact pane ->
  # refuse, exactly as before this existed. named_ref is untouched.
  _fake_herdr_list_two_sessions old-sid wC:p4 my-sid wC:p4
  run agmsg_terminal_name_self "my-sid" seatteam resumer /proj/MINE codex record
  [ "$status" -eq 0 ]
  grep -q "recorded as seatteam__elder's" <<<"$output"
  refute test -e "$mine"
  [ "$(agmsg_role_session_named seatteam elder)" = "$(printf 'herdr:%s:wC:p4\t1' "$HERDR_SOCKET_PATH")" ]

  # TAKEOVER: elder's session is gone (not among the live agents at all); this
  # seat's OWN session is confirmed live in the disputed pane -> take it over,
  # and drop elder's now-unbacked naming mark. elder's OTHER fields (its own
  # registration) are untouched.
  _fake_herdr_list_two_sessions "" "" my-sid wC:p4
  run agmsg_terminal_name_self "my-sid" seatteam resumer /proj/MINE codex record
  [ "$status" -eq 0 ]
  refute grep -q 'did not name or record' <<<"$output"
  grep -q "^herdr:$HERDR_SOCKET_PATH:wC:p4	/proj/MINE	codex" "$mine"
  [ -z "$(agmsg_role_session_named seatteam elder)" ]
  [ "$(agmsg_role_session_get seatteam elder session)" = old-sid ]

  # COLLIDING PAIR (#1023/#1482 review): team "a__b" agent "c" and team "a"
  # agent "b__c" both spell the legacy suffix "a__b__c" -- neither name can be
  # split out of it. A rival record under that suffix must refuse even though
  # its (unrelated) role-session file at the SAME suffix names a session that
  # is, in fact, gone: reading it anyway would be reading (and clearing the
  # named_ref of) a THIRD pair's record, chosen by a guess, not a decided pane.
  # elder's own (already-stale) record is removed first so it is not the one
  # the claim scan happens to find at this same pane.
  rm -f "$rival"
  local ambiguous; ambiguous="$(agmsg_spawn_path a__b c)"
  [ "$ambiguous" = "$(agmsg_spawn_path a b__c)" ]   # the collision itself, pinned
  mkdir -p "$(dirname "$ambiguous")"
  printf 'herdr:%s:wC:p4\t/proj/GHOST\tcodex\n' "$HERDR_SOCKET_PATH" > "$ambiguous"
  local ghost_role; ghost_role="$(dirname "$ambiguous")/role-session.${ambiguous##*/spawn.}"
  printf 'session=ghost-sid\nname=x\nteam=x\nagent=x\ntype=codex\nproject=/proj/GHOST\n' > "$ghost_role"

  _fake_herdr_list_two_sessions "" "" my-sid wC:p4   # ghost-sid: gone; my-sid: here
  run agmsg_terminal_name_self "my-sid" seatteam resumer /proj/MINE codex record
  [ "$status" -eq 0 ]
  grep -q "recorded as a__b__c's" <<<"$output"
  cmp -s "$ghost_role" <(printf 'session=ghost-sid\nname=x\nteam=x\nagent=x\ntype=codex\nproject=/proj/GHOST\n')
}

@test "placement guard: a Codex claimant is never read as gone from herdr's agent list (it cannot answer for those threads)" {
  export HERDR_ENV=1 HERDR_PANE_ID='wC:p4'
  unset TMUX TMUX_PANE
  export AGMSG_TERMINAL_DRIVER=herdr
  source "$SKILL_DIR/scripts/lib/actas-lock.sh"
  source "$SKILL_DIR/scripts/lib/role-session.sh"

  local rival; rival="$(agmsg_spawn_path seatteam elder)"
  mkdir -p "$(dirname "$rival")"
  printf 'herdr:%s:wC:p4\t/proj/OLD\tcodex\n' "$HERDR_SOCKET_PATH" > "$rival"
  agmsg_role_session_record seatteam elder old-sid /proj/OLD codex
  agmsg_role_session_mark_named seatteam elder "herdr:$HERDR_SOCKET_PATH:wC:p4" 1
  local mine; mine="$(agmsg_spawn_path seatteam resumer)"

  # Same lists that let a non-Codex claimant be taken over: the claimant's
  # session is absent, the asking seat's own is listed at the pane.
  _fake_herdr_list_two_sessions "" "" my-sid wC:p4
  run agmsg_terminal_name_self "my-sid" seatteam resumer /proj/MINE codex record
  [ "$status" -eq 0 ]
  grep -q "recorded as seatteam__elder's" <<<"$output"
  # Not a silent refusal: the reason and the way out are both printed.
  grep -q "Codex seat" <<<"$output"
  grep -q "cannot be read from the terminal" <<<"$output"
  grep -q "drop or despawn that seat" <<<"$output"
  refute test -e "$mine"
  [ "$(agmsg_role_session_named seatteam elder)" = "$(printf 'herdr:%s:wC:p4\t1' "$HERDR_SOCKET_PATH")" ]
}

# --- #1112: a seat identifies its own pane by its LABEL ------------------------

#
# The environment and the session id both read the process tree, and for a seat
# whose commands run somewhere other than its pane (codex, under one shared
# app-server) the process tree is not where it lives: three seats resolve one
# pane while sitting in three. The label does not depend on either.
#
# A fake herdr that answers `pane list` from a fixture, so the 1 / 0 / many cases
# are set exactly rather than hoped for.
_fake_herdr_labels() {   # <pane_id=label> ...
  local entries="" first=1 pair id label
  for pair in "$@"; do
    id="${pair%%=*}"; label="${pair#*=}"
    [ "$first" = 1 ] || entries="$entries,"
    first=0
    if [ "$label" = "null" ]; then
      entries="$entries{\"pane_id\":\"$id\",\"label\":null}"
    else
      entries="$entries{\"pane_id\":\"$id\",\"label\":\"$label\"}"
    fi
  done
  cat > "$FAKEBIN/herdr" <<EOF
#!/usr/bin/env bash
{ printf 'herdr'; for a in "\$@"; do printf ' [%s]' "\$a"; done; printf '\n'; } >> "$ARGV_LOG"
if [ "\$1" = pane ] && [ "\$2" = list ]; then
  printf '%s\n' '{"id":"cli:pane:list","result":{"panes":[$entries]}}'
elif [ "\$1" = pane ] && [ "\$2" = process-info ]; then
  printf '{"result":{"process_info":{"pane_id":"%s","shell_pid":%s}}}\n' "\$4" "\${FAKE_HERDR_SHELL_PID:-7}"
elif [ "\$1" = pane ] && [ "\$2" = get ]; then
  # terminal_team_observe reads label from here; answer from the same fixture so
  # the confirmation step cannot disagree with the listing by construction.
  case "\$3" in
$(for pair in "$@"; do id="${pair%%=*}"; label="${pair#*=}"
    printf '    %s) printf %s;;\n' "$id" "'{\"result\":{\"pane\":{\"agent_status\":\"idle\",\"label\":\"$label\",\"terminal_title\":\"t\"}}}\\n'"
  done)
    *) printf '{"result":{"pane":{}}}\n';;
  esac
elif [ "\$1" = agent ] && [ "\$2" = list ]; then
  printf '{"id":"1","result":{"type":"list","agents":[]}}\n'
elif [ "\$1" = agent ] && [ "\$2" = get ]; then
  printf '{"result":{"agent":{"pane_id":"%s"}}}\n' "\$3"
elif [ "\$1" = pane ] && [ "\$2" = rename ]; then exit 0
elif [ "\$1" = agent ] && [ "\$2" = rename ]; then exit 0
fi
exit 0
EOF
  chmod +x "$FAKEBIN/herdr"
  export PATH="$FAKEBIN:$PATH"
  export HERDR_SOCKET_PATH="$TEST_SKILL_DIR/herdr.sock"
}

@test "self-identity: the LABEL wins over an environment pointing at another pane (#1112)" {
  # #1112 itself. The environment says w1:pDAEMON -- what a codex seat inherits
  # from the shared app-server -- while the label says this seat is at w1:pMINE.
  _fake_herdr_labels "w1:pDAEMON=agmsg:other" "w1:pMINE=team:alice"
  export HERDR_ENV=1 HERDR_PANE_ID="w1:pDAEMON"
  unset TMUX TMUX_PANE
  export AGMSG_TERMINAL_DRIVER=herdr

  run _agmsg_terminal_resolve_by_label team alice
  [ "$status" -eq 0 ]
  [ "$output" = "$(printf 'herdr\t%s:w1:pMINE' "$HERDR_SOCKET_PATH")" ]
}

@test "self-identity: no label match falls through, it does not invent a pane (#1112)" {
  # The ordinary bootstrap state: nothing has named this seat yet. Falling
  # through is right; answering anything would be worse than answering nothing.
  _fake_herdr_labels "w1:pDAEMON=agmsg:other" "w1:pX=null"
  export HERDR_ENV=1 HERDR_PANE_ID="w1:pDAEMON"
  unset TMUX TMUX_PANE
  export AGMSG_TERMINAL_DRIVER=herdr

  run _agmsg_terminal_resolve_by_label team alice
  [ "$status" -ne 0 ]
  [ -z "$output" ]
}

@test "self-identity: TWO panes with the same label fall through, the first is NOT taken (#1112)" {
  # The partner that keeps "exactly one" honest. Picking the first would choose
  # silently between panes, one of which is somebody else's -- the same failure
  # this change exists to stop, one layer up.
  _fake_herdr_labels "w1:pONE=team:alice" "w1:pTWO=team:alice"
  export HERDR_ENV=1 HERDR_PANE_ID="w1:pDAEMON"
  unset TMUX TMUX_PANE
  export AGMSG_TERMINAL_DRIVER=herdr

  run _agmsg_terminal_resolve_by_label team alice
  [ "$status" -ne 0 ]
  refute grep -q 'pONE' <<<"$output"
  refute grep -q 'pTWO' <<<"$output"
}

@test "self-identity: a driver whose filter is loose is caught by the confirmation (#1112)" {
  # The count says one; that is not the same as it being the RIGHT one. If a
  # driver's own filter were loose, the count would happily report a single
  # match that belongs to another seat. The pane is asked what label it carries
  # before the answer is used.
  _fake_herdr_labels "w1:pWRONG=team:someone-else"
  # The listing is made to answer for a label it does not carry: `pane list`
  # returns the entry, `pane get` reports the truth, and they disagree.
  cat > "$FAKEBIN/herdr" <<EOF
#!/usr/bin/env bash
if [ "\$1" = pane ] && [ "\$2" = list ]; then
  printf '%s\n' '{"id":"1","result":{"panes":[{"pane_id":"w1:pWRONG","label":"team:alice"}]}}'
elif [ "\$1" = pane ] && [ "\$2" = get ]; then
  printf '%s\n' '{"result":{"pane":{"agent_status":"idle","label":"team:someone-else","terminal_title":"t"}}}'
elif [ "\$1" = agent ] && [ "\$2" = list ]; then
  printf '{"id":"1","result":{"type":"list","agents":[]}}\n'
fi
exit 0
EOF
  chmod +x "$FAKEBIN/herdr"; export PATH="$FAKEBIN:$PATH"
  export HERDR_ENV=1 HERDR_PANE_ID="w1:pDAEMON"
  unset TMUX TMUX_PANE
  export AGMSG_TERMINAL_DRIVER=herdr

  run _agmsg_terminal_resolve_by_label team alice
  [ "$status" -ne 0 ]
}

@test "self-identity: the claude-code/tmux path still answers from the environment (#1112 regression)" {
  # claude-code resolves correctly from its environment today, and that must not
  # change. With no label anywhere, resolution falls through to exactly what it
  # did before.
  _install_fake_tmux
  export PATH="$FAKEBIN:$PATH"
  export TMUX="/tmp/fake,1,0" TMUX_PANE="%1"
  unset HERDR_ENV HERDR_PANE_ID
  export AGMSG_TERMINAL_DRIVER=tmux

  run agmsg_terminal_resolve_name ""
  [ "$status" -eq 0 ]
  [ "$output" = "tmux$(printf '\t')/tmp/fake:%1" ]
}

@test "self-identity: an exclusive driver skips label lookup entirely and still records (#1563)" {
  # A stale team:agent label sits on an unrelated herdr pane -- #1112's own
  # label-first resolution would otherwise prefer it over a live desktop
  # session's own id, exactly the failure the #1563 review found. claude-
  # desktop's exclusive=1 manifest flag must make name_self skip the label
  # lookup altogether once it is present, never merely lose a tiebreak to it.
  _fake_herdr_labels "w1:pDAEMON=agmsg:other" "w1:pMINE=deskteam:alice"
  export HERDR_ENV=1 HERDR_PANE_ID="w1:pDAEMON"
  export CLAUDE_CODE_ENTRYPOINT=claude-desktop CLAUDE_CODE_HOST_SESSION_ID=desk-sid-9
  unset TMUX TMUX_PANE AGMSG_TERMINAL_DRIVER
  source "$SKILL_DIR/scripts/lib/actas-lock.sh"

  local rec; rec="$(agmsg_spawn_path deskteam alice)"
  run agmsg_terminal_name_self "" deskteam alice /proj/DESK claude-code record
  [ "$status" -eq 0 ]

  # record_without_name=1: no pane to rename, so herdr's own rename ops were
  # never called at all -- the record alone is this driver's whole contract.
  refute grep -q 'herdr \[' "$ARGV_LOG"

  # The record names the live desktop session, never the stale herdr label's
  # pane -- this is what later makes team.sh report claude-desktop instead of
  # unknown:no_placement_record, through the same generic ref-prefix read
  # every other driver's placement record already goes through.
  [ -f "$rec" ]
  grep -q '^claude-desktop:desk-sid-9	/proj/DESK	claude-code$' "$rec"
  refute grep -q 'w1:pMINE' "$rec"
  refute grep -q 'herdr' "$rec"
}

@test "codex-app: desktop thread wins over panes, records without naming, and fails closed" {
  _fake_herdr_labels "w1:pDAEMON=agmsg:other" "w1:pMINE=deskteam:alice"
  export HERDR_ENV=1 HERDR_PANE_ID=w1:pDAEMON
  export CODEX_INTERNAL_ORIGINATOR_OVERRIDE='Codex Desktop'
  export CODEX_THREAD_ID=01a101a5-3599-7d62-a149-4c8182bcf007
  unset CLAUDE_CODE_ENTRYPOINT AGMSG_TERMINAL_DRIVER
  source "$SKILL_DIR/scripts/lib/actas-lock.sh"
  run agmsg_terminal_resolve_name ""
  [ "$status" -eq 0 ]
  [ "$output" = "$(printf 'codex-app\t%s' "$CODEX_THREAD_ID")" ]
  local rec
  rec="$(agmsg_spawn_path deskteam alice)"
  run agmsg_terminal_name_self "" deskteam alice /proj/DESK codex record
  [ "$status" -eq 0 ]
  [ "$(cat "$rec")" = "$(printf 'codex-app:%s\t/proj/DESK\tcodex' "$CODEX_THREAD_ID")" ]
  refute grep -q 'herdr \[' "$ARGV_LOG"
  agmsg_terminal_load codex-app
  [ "$(terminal_self_env)" = "$CODEX_THREAD_ID" ]
  [ "$(terminal_where "$CODEX_THREAD_ID")" = n/a:no_container_concept ]
  [ "$(agmsg_terminal_get codex-app capabilities)" = where ]
  # No instance to add, and nothing said about it on every command.
  run agmsg_terminal_ref_qualify "codex-app:$CODEX_THREAD_ID"
  [ "$status" -eq 0 ]
  [ "$output" = "codex-app:$CODEX_THREAD_ID" ]
  local verb
  for verb in spawn despawn peek poke arrange name pane_state; do
    run "terminal_$verb" "$CODEX_THREAD_ID"
    [ "$status" -eq 13 ]
    printf '%s\n' "$output" | grep -Fq 'Codex desktop app'
  done
  refute terminal_id_ok $'bad\tthread'
  refute terminal_id_ok $'bad\nthread'
  refute terminal_id_ok $'bad\rthread'
  unset CODEX_THREAD_ID
  export CODEX_SESSION_ID=stale-session
  run agmsg_terminal_resolve_name ""
  [ "$status" -ne 0 ]
  printf '%s\n' "$output" | grep -Fq codex-app
  export CODEX_INTERNAL_ORIGINATOR_OVERRIDE=Codex
  run terminal_detect "a-thread"
  [ "$status" -eq 1 ]
  unset CODEX_INTERNAL_ORIGINATOR_OVERRIDE
  run terminal_detect "a-thread"
  [ "$status" -eq 1 ]
}

@test "self-identity: name_self actually USES the label path, not just the helper (#1112)" {
  # The three tests above call the resolver directly, so all of them stay green
  # with the call site deleted from agmsg_terminal_name_self -- measured: the
  # mutation that removes the wiring produced no red at all. This one goes
  # through name_self and looks at WHICH PANE the driver was told to rename, so
  # the wiring is what it pins, not the helper.
  _fake_herdr_labels "w1:pDAEMON=agmsg:other" "w1:pMINE=team:alice"
  export HERDR_ENV=1 HERDR_PANE_ID="w1:pDAEMON"
  unset TMUX TMUX_PANE
  export AGMSG_TERMINAL_DRIVER=herdr
  : > "$ARGV_LOG"

  run agmsg_terminal_name_self "" team alice /proj/A claude-code
  [ "$status" -eq 0 ]

  # Positive control: the driver was called at all, so an absence below is real.
  grep -q 'herdr \[' "$ARGV_LOG"
  # The pane it named is the label's, not the inherited environment's.
  grep -q 'w1:pMINE' "$ARGV_LOG"
  refute grep -q 'w1:pDAEMON' "$ARGV_LOG"
}

@test "self-identity: the tmux duplicate seen on a REAL server falls through (#1112)" {
  # Shaped after the measured case, not an invented one. On a real tmux server
  # two panes carried the same @agmsg_agent -- both alive (pane_dead=0, both with
  # pids), one running a CLI and one a bare shell. A duplicate is not a dead
  # leftover, and it is not `split` inheriting the option either: measured on a
  # dedicated server, splitting a labelled pane leaves the new pane's option
  # EMPTY. So the likely origin is a seat that wrote its label onto a pane it does
  # not live in -- the tmux face of the very bug this resolution exists to fix,
  # which is exactly why the resolution must not then trust it.
  #
  # A local fake, because the shared one does not answer list-panes and other
  # tests depend on its shape.
  cat > "$FAKEBIN/tmux" <<EOF
#!/usr/bin/env bash
{ printf 'tmux'; for a in "\$@"; do printf ' [%s]' "\$a"; done; printf '\n'; } >> "$ARGV_LOG"
if [ "\$1" = -S ]; then shift 2; fi
if [ "\$1" = list-panes ]; then
  printf '%s\n' '%5|team:alice' '%6|team:alice'   # one CLI, one bare shell -- same label
elif [ "\$1" = display-message ]; then
  # BOTH panes confirm the label, because on the real server both really carried
  # it. Without this the fake would refuse the confirmation instead, and the
  # count -- the thing this test is about -- would never be what says no:
  # measured, the 'exactly one -> at least one' mutation left this test GREEN.
  printf '%s|%s\n' "\$4" 'team:alice'
fi
exit 0
EOF
  chmod +x "$FAKEBIN/tmux"
  export PATH="$FAKEBIN:$PATH"
  export TMUX="/tmp/fake,1,0" TMUX_PANE="%9"
  unset HERDR_ENV HERDR_PANE_ID
  export AGMSG_TERMINAL_DRIVER=tmux

  run _agmsg_terminal_resolve_by_label team alice
  [ "$status" -ne 0 ]
  # Neither is chosen. Naming the panes individually, so a future change that
  # returns "the first" or "the last" is caught either way.
  refute grep -q '%5' <<<"$output"
  refute grep -q '%6' <<<"$output"
}

# --- #1112 on tmux: the label path had no test that ever SUCCEEDED -------------
#
# Everything above that reaches a resolution is a herdr test. The tmux side was
# only ever exercised in its falling-through directions -- no match, two matches,
# the environment regression -- so the confirmation step could read the wrong
# observation field and fail on EVERY tmux pane without a single red (#1122
# review). These fill that in: one tmux success, and the two ways it breaks.
#
# A fake tmux that answers `list-panes` AND `display-message` from ONE fixture,
# so the listing and the confirmation cannot disagree by accident -- when a test
# wants them to disagree it says so, in its own fake.
_fake_tmux_labels() {   # <pane_id=label> ...
  local pair id label rows="" cases=""
  for pair in "$@"; do
    id="${pair%%=*}"; label="${pair#*=}"
    rows="$rows$id|$label
"
    cases="$cases    '$id') printf '%s|%s\n' '$id' '$label';;
"
  done
  cat > "$FAKEBIN/tmux" <<EOF
#!/usr/bin/env bash
{ printf 'tmux'; for a in "\$@"; do printf ' [%s]' "\$a"; done; printf '\n'; } >> "$ARGV_LOG"
if [ "\$1" = -S ]; then shift 2; fi
if [ "\$1" = list-panes ]; then
  cat <<'ROWS'
$rows
ROWS
elif [ "\$1" = display-message ]; then
  # display-message -p -t <id> <format>: \$4 is the pane asked about. The format
  # asks for the pane's own id first and its @agmsg_agent second -- answer in
  # that shape, from the same fixture the listing came from.
  case "\$4" in
$cases    *) exit 1;;
  esac
fi
exit 0
EOF
  chmod +x "$FAKEBIN/tmux"
  export PATH="$FAKEBIN:$PATH"
}

@test "self-identity: a unique tmux label RESOLVES, and it is socket-qualified (#1112)" {
  # The success this suite never had. Without it the confirmation could read a
  # field that on tmux can never hold the label -- which is what shipped -- and
  # every test here stayed green because falling through is what they all
  # assert.
  _fake_tmux_labels "%5=team:alice" "%6=agmsg:other"
  export TMUX="/tmp/fake,1,0" TMUX_PANE="%9"
  unset HERDR_ENV HERDR_PANE_ID
  export AGMSG_TERMINAL_DRIVER=tmux

  run _agmsg_terminal_resolve_by_label team alice
  [ "$status" -eq 0 ]
  # Socket-qualified: a bare %5 would address whichever server the ambient
  # environment happens to point at.
  [ "$output" = "tmux$(printf '\t')/tmp/fake:%5" ]
}

@test "self-identity: a tmux label containing '|' resolves to ITS pane, not another (#1112)" {
  # '|' is legal in both halves of the pair -- validate.sh denies path and JSON
  # hazards and deliberately not this -- so `team|x:alice` is a label a real seat
  # can carry. The listing separates the id from the label with '|', so a split
  # that takes "field 2" reads `team` and calls it the whole label: it would
  # match this pane for the DIFFERENT label `team`, and miss it for its own.
  #
  # Both directions, in one fixture: %5 carries the '|' label, %7 carries the
  # truncation of it.
  _fake_tmux_labels "%5=team|x:alice" "%7=team"
  export TMUX="/tmp/fake,1,0" TMUX_PANE="%9"
  unset HERDR_ENV HERDR_PANE_ID
  export AGMSG_TERMINAL_DRIVER=tmux

  run _agmsg_terminal_resolve_by_label 'team|x' alice
  [ "$status" -eq 0 ]
  [ "$output" = "tmux$(printf '\t')/tmp/fake:%5" ]

  # ... and the truncation is not the same pane. Asking for `team` finds %7 only.
  run _agmsg_terminal_resolve_by_label 'team' ''
  [ "$status" -ne 0 ]
}

@test "self-identity: a loose tmux listing is caught by the confirmation (#1112)" {
  # The tmux partner of the herdr looseness test. The listing claims %5 carries
  # the label; the pane itself says otherwise. One match is not the same as the
  # right match, and the count cannot tell the difference.
  cat > "$FAKEBIN/tmux" <<EOF
#!/usr/bin/env bash
{ printf 'tmux'; for a in "\$@"; do printf ' [%s]' "\$a"; done; printf '\n'; } >> "$ARGV_LOG"
if [ "\$1" = -S ]; then shift 2; fi
if [ "\$1" = list-panes ]; then
  printf '%s\n' '%5|team:alice'
elif [ "\$1" = display-message ]; then
  printf '%s\n' '%5|agmsg:somebody-else'
fi
exit 0
EOF
  chmod +x "$FAKEBIN/tmux"
  export PATH="$FAKEBIN:$PATH"
  export TMUX="/tmp/fake,1,0" TMUX_PANE="%9"
  unset HERDR_ENV HERDR_PANE_ID
  export AGMSG_TERMINAL_DRIVER=tmux

  run _agmsg_terminal_resolve_by_label team alice
  [ "$status" -ne 0 ]
  refute grep -q '%5' <<<"$output"
}

@test "self-identity: a tmux pane that answers about ANOTHER pane is not confirmed (#1112)" {
  # The identity canary, on the confirmation. `display-message -t %5` routed to
  # the wrong server answers about that server's %5 -- confidently, and about a
  # pane nobody asked about. Here it answers as %9 while carrying the label, so
  # only the canary can refuse it.
  cat > "$FAKEBIN/tmux" <<EOF
#!/usr/bin/env bash
{ printf 'tmux'; for a in "\$@"; do printf ' [%s]' "\$a"; done; printf '\n'; } >> "$ARGV_LOG"
if [ "\$1" = -S ]; then shift 2; fi
if [ "\$1" = list-panes ]; then
  printf '%s\n' '%5|team:alice'
elif [ "\$1" = display-message ]; then
  printf '%s\n' '%9|team:alice'
fi
exit 0
EOF
  chmod +x "$FAKEBIN/tmux"
  export PATH="$FAKEBIN:$PATH"
  export TMUX="/tmp/fake,1,0" TMUX_PANE="%9"
  unset HERDR_ENV HERDR_PANE_ID
  export AGMSG_TERMINAL_DRIVER=tmux

  run _agmsg_terminal_resolve_by_label team alice
  [ "$status" -ne 0 ]
}

# --- seam: #1112's label-first resolution feeds #1117's placement guard ---------------
#
# Both touch "which pane is mine": #1112 decides it (label first, environment
# second) and #1117 refuses to take it when another seat's record claims it.
# Each is tested alone above; this pins the JOIN -- whichever path resolved the
# pane, the guard judges THAT pane, and only that pane.

@test "seam: a seat resolved by its LABEL is refused when a peer's record claims the label's pane (#1112 x #1114)" {
  # The environment points at the shared daemon pane; the label says this seat
  # is at w1:pMINE. A peer record already claims w1:pMINE.
  _fake_herdr_labels "w1:pDAEMON=agmsg:other" "w1:pMINE=team:alice"
  export HERDR_ENV=1 HERDR_PANE_ID="w1:pDAEMON"
  unset TMUX TMUX_PANE
  export AGMSG_TERMINAL_DRIVER=herdr
  source "$SKILL_DIR/scripts/lib/actas-lock.sh"
  local peer; peer="$(agmsg_spawn_path team peer)"
  mkdir -p "$(dirname "$peer")"
  printf 'herdr:%s:w1:pMINE\t/proj/PEER\tclaude-code\n' "$HERDR_SOCKET_PATH" > "$peer"
  local mine; mine="$(agmsg_spawn_path team alice)"
  : > "$ARGV_LOG"

  run agmsg_terminal_name_self "" team alice /proj/A claude-code record
  [ "$status" -eq 0 ]
  grep -q 'did not name or record' <<<"$output"
  grep -Fq "herdr:$HERDR_SOCKET_PATH:w1:pMINE" <<<"$output"
  grep -q "team__peer" <<<"$output"
  # The guard judged the LABEL's pane (w1:pMINE), and nothing was renamed.
  refute grep -qE '\[rename\]' "$ARGV_LOG"
  refute test -e "$mine"

  # Control 1: the same peer claiming the ENVIRONMENT's pane instead does not
  # block a seat the label placed elsewhere -- the guard judges the resolved
  # pane, not the inherited one.
  printf 'herdr:%s:w1:pDAEMON\t/proj/PEER\tclaude-code\n' "$HERDR_SOCKET_PATH" > "$peer"
  : > "$ARGV_LOG"
  run agmsg_terminal_name_self "" team alice /proj/A claude-code record
  [ "$status" -eq 0 ]
  refute grep -q 'did not name or record' <<<"$output"
  grep -q 'w1:pMINE' "$ARGV_LOG"
  refute grep -q 'w1:pDAEMON' "$ARGV_LOG"
  grep -Fq "herdr:$HERDR_SOCKET_PATH:w1:pMINE" "$mine"
}

@test "seam: a seat that fell through to its ENVIRONMENT is refused when a peer's record claims that pane (#1112 x #1114)" {
  # No label matches, so resolution falls back to the environment (w1:pDAEMON);
  # a peer record claims exactly that pane -- the co-located codex shape.
  _fake_herdr_labels "w1:pDAEMON=agmsg:other" "w1:pX=null"
  export HERDR_ENV=1 HERDR_PANE_ID="w1:pDAEMON"
  unset TMUX TMUX_PANE
  export AGMSG_TERMINAL_DRIVER=herdr
  source "$SKILL_DIR/scripts/lib/actas-lock.sh"
  local peer; peer="$(agmsg_spawn_path team other)"
  mkdir -p "$(dirname "$peer")"
  printf 'herdr:%s:w1:pDAEMON\t/proj/PEER\tcodex\n' "$HERDR_SOCKET_PATH" > "$peer"
  local mine; mine="$(agmsg_spawn_path team alice)"
  : > "$ARGV_LOG"

  run agmsg_terminal_name_self "" team alice /proj/A codex record
  [ "$status" -eq 0 ]
  grep -q 'did not name or record' <<<"$output"
  grep -Fq "herdr:$HERDR_SOCKET_PATH:w1:pDAEMON" <<<"$output"
  grep -q "team__other" <<<"$output"
  refute grep -qE '\[rename\]' "$ARGV_LOG"
  refute test -e "$mine"

  # Control 2: with no claim on the environment's pane, the fallback names and
  # records it -- the guard got out of the way on this path too.
  rm -f "$peer"
  : > "$ARGV_LOG"
  run agmsg_terminal_name_self "" team alice /proj/A codex record
  [ "$status" -eq 0 ]
  refute grep -q 'did not name or record' <<<"$output"
  grep -q 'w1:pDAEMON' "$ARGV_LOG"
  grep -Fq "herdr:$HERDR_SOCKET_PATH:w1:pDAEMON" "$mine"
}

# --- #1126: the label search must survive `set -u` ----------------------------
#
# Every entry point that self-names carries `set -euo pipefail` -- join.sh,
# actas-claim.sh, watch.sh, session-start.sh. This suite sources the library
# WITHOUT `set -u`, which is exactly why a bare `${TMUX%%,*}` in
# terminal_find_by_label went unnoticed: under -u it kills the function's
# subshell, the caller discards stderr and skips the driver, and resolution
# falls back to the environment with nothing said.
#
# So the probe runs in a real `bash -u` child. Two facts have to hold together:
# the resolver must not die, AND the harness must actually have -u on -- a probe
# whose -u silently went missing would pass no matter what the driver does.
_probe_under_set_u() {   # <extra shell lines>  -> prints the child's combined output
  cat > "$BATS_TEST_TMPDIR/probe.sh" <<EOF
set -euo pipefail
export SKILL_DIR='$SKILL_DIR'
. "\$SKILL_DIR/scripts/lib/terminal-registry.sh"
export PATH='$FAKEBIN':"\$PATH"
export AGMSG_TERMINAL_DRIVER=tmux
$1
EOF
  bash "$BATS_TEST_TMPDIR/probe.sh" 2>&1
}

_fake_tmux_one_label() {   # <pane_id> <label>
  cat > "$FAKEBIN/tmux" <<EOF
#!/usr/bin/env bash
if [ "\$1" = -S ]; then shift 2; fi
case "\$1" in
  list-panes)      printf '%s|%s\n' '$1' '$2' ;;
  display-message) printf '%s|%s\n' "\$4" '$2' ;;
esac
exit 0
EOF
  chmod +x "$FAKEBIN/tmux"
}

@test "self-identity: the harness really has set -u (canary for the two below) (#1126)" {
  # Without this, "no unbound-variable error" proves nothing: it would also be
  # the result of a probe that quietly lost -u.
  run _probe_under_set_u 'printf "%s\n" "${DEFINITELY_NOT_SET_1126}"'
  [ "$status" -ne 0 ]
  grep -q 'unbound variable' <<<"$output"
}

@test "self-identity: the tmux label search does not die on an unset \$TMUX (#1126)" {
  # The defect: `sock="${TMUX%%,*}"` with no default. The function's subshell
  # died, the caller's `|| continue` swallowed it, and the label path was gone.
  _fake_tmux_one_label '%5' 'team:alice'
  run _probe_under_set_u 'unset TMUX TMUX_PANE
agmsg_terminal_load tmux
terminal_find_by_label "team:alice" || echo "refused rc=$?"
echo done'
  refute grep -q 'unbound variable' <<<"$output"
  grep -q 'done' <<<"$output"
  # Refusing is the right answer -- see the partner test below -- but it must be
  # a REFUSAL, not a pane.
  refute grep -q '%5' <<<"$output"
}

@test "self-identity: with \$TMUX set, the same search still finds the pane (#1126)" {
  # The differential control. "Return nothing for everything" also passes the
  # test above; this is what stops that from being the fix.
  _fake_tmux_one_label '%5' 'team:alice'
  run _probe_under_set_u 'export TMUX="/tmp/sock,1,0"
unset TMUX_PANE
agmsg_terminal_load tmux
terminal_find_by_label "team:alice"'
  [ "$status" -eq 0 ]
  refute grep -q 'unbound variable' <<<"$output"
  # Socket-qualified, so the id names the server it came from.
  grep -q '/tmp/sock:%5' <<<"$output"
}

@test "self-identity: an unset \$TMUX resolves NOTHING rather than a socket-less pane (#1126)" {
  # The second half of the fix, and the reason the answer is "refuse" and not
  # "search the ambient default server": with no socket there is no way to say
  # WHICH server an id came from, and a bare `%N` in a placement record is the
  # legacy form a pane id is not unique across (#1051). `terminal_detect` has
  # always treated an unset $TMUX as "not under tmux"; this now agrees with it.
  _fake_tmux_one_label '%5' 'team:alice'
  run _probe_under_set_u 'unset TMUX TMUX_PANE
_agmsg_terminal_resolve_by_label team alice && echo "RESOLVED: $?"
echo "fell through"'
  grep -q 'fell through' <<<"$output"
  refute grep -q 'RESOLVED' <<<"$output"
  refute grep -q '%5' <<<"$output"
}

# --- #1127: a naming failure says WHICH step failed, and what the server said --
#
# Measured on this fleet: a seat's placement record was repaired in the same
# action that failed to name its pane, and all the operator got was
# `(runtime_error)`. Two different failures print that word -- the key could not
# be COMPUTED, and the server refused to APPLY it -- and both discarded the
# server's own stderr, so the case could not be narrowed at all.
#
# The token stays: `runtime_error` on stdout is the driver contract and callers
# read it. What these pin is that the reason is no longer thrown away.

@test "naming failure: herdr says the server refused, and passes its words on (#1127)" {
  cat > "$FAKEBIN/herdr" <<'EOF'
#!/usr/bin/env bash
if [ "$1" = agent ] && [ "$2" = rename ]; then
  echo 'herdr: pane w1:pX is gone' >&2
  exit 4
fi
if [ "$1" = agent ] && [ "$2" = get ]; then
  echo '{"result":{"agent":{"pane_id":"w1:pX"}}}'
fi
exit 0
EOF
  chmod +x "$FAKEBIN/herdr"
  export PATH="$FAKEBIN:$PATH"
  agmsg_terminal_load herdr

  run terminal_name w1:pX team alice
  [ "$status" -eq 13 ]
  # The contract token is unchanged -- callers switch on it.
  grep -q '^runtime_error$' <<<"$output"
  # WHICH step, and the server's own words.
  grep -q 'agent rename' <<<"$output"
  grep -q 'pane w1:pX is gone' <<<"$output"
}

@test "naming failure: herdr distinguishes a key it cannot COMPUTE (#1127)" {
  # The partner. Without it, one message for both failures passes the test above
  # -- which is the state #1127 is about.
  cat > "$FAKEBIN/herdr" <<'EOF'
#!/usr/bin/env bash
if [ "$1" = agent ] && [ "$2" = get ]; then
  echo '{"result":{"agent":{"pane_id":"w1:pX"}}}'
fi
exit 0
EOF
  chmod +x "$FAKEBIN/herdr"
  export PATH="$FAKEBIN:$PATH"
  agmsg_terminal_load herdr
  # No sha256 helper: the key cannot be built. Shadow it for this test only.
  agmsg_sha256() { return 1; }
  _herdr_internal_key() { return 1; }

  run terminal_name w1:pX team alice
  [ "$status" -eq 13 ]
  grep -q '^runtime_error$' <<<"$output"
  grep -q 'internal key' <<<"$output"
  # And it does NOT claim the server refused, which is the other failure.
  refute grep -q 'agent rename' <<<"$output"
}

@test "naming failure: tmux passes the server's words on too (#1127)" {
  cat > "$FAKEBIN/tmux" <<'EOF'
#!/usr/bin/env bash
echo "can't find pane %9" >&2
exit 1
EOF
  chmod +x "$FAKEBIN/tmux"
  export PATH="$FAKEBIN:$PATH"
  agmsg_terminal_load tmux

  run terminal_name %9 team alice
  [ "$status" -eq 13 ]
  grep -q '^runtime_error$' <<<"$output"
  grep -q '@agmsg_agent' <<<"$output"
  grep -q "can't find pane %9" <<<"$output"
}

@test "naming SUCCESS still prints only the token, on both drivers (#1127 control)" {
  # "Print the reason always" would pass all three tests above. A successful
  # naming must stay quiet: callers read stdout, and a stray line there is a
  # different bug.
  _install_fake_tmux
  export PATH="$FAKEBIN:$PATH"
  agmsg_terminal_load tmux
  run terminal_name %1 team alice
  [ "$status" -eq 0 ]
  [ "$output" = ok ]
}

# --- #1134: a malformed row from one driver must not suppress another's answer -----
#
# Two halves, each with its own red. The READER half (the resolver counts only
# rows in the driver's grammar) is tested with a driver FILE that emits a
# malformed row directly, so the emitter fix cannot make it pass. The EMITTER
# half (the herdr driver prints only well-formed ids) is tested by calling the
# real driver against a fake herdr, so the reader fix cannot make it pass.

@test "resolve_by_label: one driver's malformed row does not suppress another driver's correct pane (#1134 reader)" {
  # herdr speaks badly: its label search hands back `bad|id`, which is no pane in
  # any grammar. tmux speaks well: the seat's label is on %5 of its server.
  printf '\nterminal_find_by_label() { printf "bad|id\\n"; }\n' >> "$SKILL_DIR/scripts/drivers/terminals/herdr/ops.sh"
  _fake_tmux_labels "%5=team:alice"
  export TMUX="/tmp/fake,1,0" TMUX_PANE="%5"
  unset HERDR_ENV HERDR_PANE_ID AGMSG_TERMINAL_DRIVER

  run _agmsg_terminal_resolve_by_label team alice
  [ "$status" -eq 0 ]
  [ "$output" = "tmux$(printf '\t')/tmp/fake:%5" ]
}

@test "herdr find_by_label: a listing row whose pane id is outside the grammar is not emitted (#1134 emitter)" {
  # The listing carries the right label on two rows; one row's id is garbage.
  # The driver prints the well-formed id only, and still exits 0.
  _fake_herdr_labels "bad|id=team:alice" "w1:pOK=team:alice"
  # shellcheck disable=SC1090
  source "$SKILL_DIR/scripts/drivers/terminals/herdr/ops.sh"
  run terminal_find_by_label team:alice
  [ "$status" -eq 0 ]
  [ "$output" = "$HERDR_SOCKET_PATH:w1:pOK" ]
}

@test "resolve_by_label: two WELL-FORMED candidates from two drivers are still refused (#1134 keeps #1112)" {
  # The fix removes "refused because one driver spoke badly"; it must not remove
  # "refused because two panes genuinely carry the label".
  _fake_herdr_labels "w1:pONE=team:alice"
  _fake_tmux_labels "%7=team:alice"
  export HERDR_ENV=1 HERDR_PANE_ID="w1:pDAEMON" TMUX="/tmp/fake,1,0" TMUX_PANE="%7"
  unset AGMSG_TERMINAL_DRIVER

  run _agmsg_terminal_resolve_by_label team alice
  [ "$status" -ne 0 ]
  [ -z "$output" ]
}

# --- #1141 review: the id grammar is the driver's, and the registry asks --------------
#
# _agmsg_terminal_id_ok used to hold a case over herdr/tmux/plain. Composed with
# #1143 (trusted external drivers in every chooser) that case called every
# external row malformed, and the label resolver -- which now validates rows
# before counting -- dropped the external driver's correct pane. The registry
# now asks the driver's terminal_id_ok; a driver without the hook is ACCEPTED.

_install_external_terminal_nohook() {   # <name> [with-hook]
  local d="$SKILL_DIR/plugins/terminals/$1"
  mkdir -p "$d" "$SKILL_DIR/db"
  printf 'name=%s\npriority=15\nbackend=test %s\ncapabilities=name\n' "$1" "$1" > "$d/terminal.conf"
  cat > "$d/ops.sh" <<'OPS'
terminal_check() { echo ok; }
terminal_describe() { echo name=ext; }
terminal_detect() { printf 'ext-pane\n'; }
terminal_spawn() { printf 'ext-spawned\n'; }
terminal_despawn() { :; }
terminal_pane_state() { echo present; }
terminal_peek() { :; }
terminal_poke() { :; }
terminal_where() { echo ext-container; }
terminal_arrange() { echo unchanged; }
terminal_name() { :; }
terminal_find_by_label() { printf 'ext-pane\n'; }
terminal_label_of() { printf 'testteam:alice\n'; }
OPS
  [ "${2:-}" = with-hook ] && printf 'terminal_id_ok() { [ "$1" = ext-pane ]; }\n' >> "$d/ops.sh"
  printf 'terminals/%s\t%s\n' "$1" "$d" >> "$SKILL_DIR/db/trusted-plugins"
}

@test "id grammar: the three built-in drivers answer exactly as the registry's table did (#1141 review)" {
  # The table this replaces, as an oracle. One wrong verdict on any row is a
  # behaviour change for a built-in driver, which this move must not make.
  # Rows are ';'-separated because an id under test may itself contain '|'.
  local row term id want got rows=0
  while IFS=';' read -r term id want; do
    [ -n "$term" ] || continue
    rows=$((rows + 1))
    _agmsg_terminal_id_ok "$term" "$id" && got=0 || got=1
    [ "$got" = "$want" ] || { echo "FAIL: $term '$id' -> $got, want $want"; return 1; }
  done <<'TABLE'
herdr;w1:pB;0
herdr;wT:pSelf;0
herdr;w1:p2:x;1
herdr;bad|id;1
herdr;%1;1
herdr;/tmp/s:%1;1
herdr;w1:p B;1
tmux;%1;0
tmux;@2;0
tmux;/tmp/s:%7;0
tmux;/tmp/with:colon:%7;0
tmux;/home/a b/sock:%3;0
tmux;:%1;1
tmux;%x;1
tmux;%;1
tmux;w1:pB;1
tmux;ext-pane;1
plain;-;0
plain;x;1
bogus;w1:pB;1
TABLE
  # The loop ran over the whole table, not over nothing.
  [ "$rows" -eq 20 ]
}

@test "id grammar: asking about another driver does not replace the caller's loaded driver (#1141 review)" {
  _fake_tmux_labels "%5=team:alice"
  export TMUX="/tmp/fake,1,0" TMUX_PANE="%5"
  agmsg_terminal_load tmux
  [ "$_AGMSG_TERMINAL_LOADED" = tmux ]
  # Validate a herdr id while tmux is the loaded driver...
  _agmsg_terminal_id_ok herdr w1:pB
  refute _agmsg_terminal_id_ok herdr bad_id
  # ...and tmux is still the loaded driver, with its own functions intact.
  [ "$_AGMSG_TERMINAL_LOADED" = tmux ]
  [ "$(terminal_find_by_label team:alice)" = '/tmp/fake:%5' ]
}

@test "id grammar: a trusted external driver without terminal_id_ok is accepted, with it its verdict is used (#1141 review)" {
  _install_external_terminal_nohook ext
  _agmsg_terminal_id_ok ext ext-pane
  _agmsg_terminal_id_ok ext 'anything|goes'        # no hook: the driver is the authority
  refute _agmsg_terminal_id_ok nosuchdriver ext-pane   # unknown driver: still refused
  rm -rf "$SKILL_DIR/plugins/terminals/ext"; : > "$SKILL_DIR/db/trusted-plugins"
  _install_external_terminal_nohook ext2 with-hook
  _agmsg_terminal_id_ok ext2 ext-pane
  refute _agmsg_terminal_id_ok ext2 'anything|goes'   # hook present: its grammar decides
}

@test "resolve_by_label: a trusted external driver's row is counted, not filtered as malformed (#1141 x #1143)" {
  # The composition the review found: with #1141's per-row validation and a
  # registry that only knew three grammars, an external driver's correct row
  # read as garbage. Now it resolves. The external driver has no id hook.
  #
  # Reached through the driver override: on this branch the resolver still
  # iterates the three built-in names, and putting external drivers into that
  # list is #1143's change. #1143 carries the auto-discovery composition test;
  # this one pins the half that is this branch's -- the row is accepted.
  _install_external_terminal_nohook probe
  unset TMUX TMUX_PANE HERDR_ENV HERDR_PANE_ID
  export AGMSG_TERMINAL_DRIVER=probe
  run _agmsg_terminal_resolve_by_label testteam alice
  [ "$status" -eq 0 ]
  [ "$output" = "probe$(printf '\t')ext-pane" ]
}

@test "id grammar: a driver name that is not a plain word is refused before anything is loaded (#1141 review)" {
  # A hostile name that resolves, as a path, from the builtin base into a plugin
  # directory. The plugin's ops.sh would leave a marker if it were ever sourced.
  local d="$SKILL_DIR/plugins/terminals/evil"
  mkdir -p "$d"
  printf 'name=evil\npriority=1\nbackend=evil\ncapabilities=name\n' > "$d/terminal.conf"
  printf ': > "%s/evil-was-sourced"\nterminal_id_ok() { return 0; }\n' "$BATS_TEST_TMPDIR" > "$d/ops.sh"
  refute _agmsg_terminal_id_ok '../../../plugins/terminals/evil' evil-id
  refute _agmsg_terminal_id_ok 'plugins/terminals/evil' evil-id
  refute _agmsg_terminal_id_ok 'herdr:w1' w1:pB
  refute test -e "$BATS_TEST_TMPDIR/evil-was-sourced"
  # Control: a plain-word name of a real driver still answers.
  _agmsg_terminal_id_ok herdr w1:pB
}

# --- placement report: a refused or unwritten record is said on stdout ---------
# The refusal above went to stderr only, and actas callers drop stderr, so a seat
# was told it was connected while peek/poke could not find it.

@test "placement report: a pane another seat records prints one placement=unrecorded line" {
  _install_fake_tmux
  export PATH="$FAKEBIN:$PATH"
  export TMUX="/tmp/fake,1,0" TMUX_PANE="%1"
  source "$SKILL_DIR/scripts/lib/actas-lock.sh"
  source "$SKILL_DIR/scripts/lib/placement-report.sh"
  local peer; peer="$(agmsg_spawn_path seatteam peer)"
  mkdir -p "$(dirname "$peer")"
  printf 'tmux:/tmp/fake:%%1\t/proj/PEER\tclaude-code\n' > "$peer"

  run --separate-stderr agmsg_placement_report "" seatteam taker /proj/MINE codex record
  [ "$status" -eq 0 ]
  [ "$(printf '%s\n' "$output" | grep -c '^placement=unrecorded team=seatteam reason=')" -eq 1 ]
  grep -q 'already recorded as' <<<"$output"
  # the original stderr is still there
  grep -q 'did not name or record' <<<"$stderr"
  refute test -e "$(agmsg_spawn_path seatteam taker)"
}

@test "placement report: a pane nobody holds is recorded and prints nothing" {
  _install_fake_tmux
  export PATH="$FAKEBIN:$PATH"
  export TMUX="/tmp/fake,1,0" TMUX_PANE="%1"
  source "$SKILL_DIR/scripts/lib/actas-lock.sh"
  source "$SKILL_DIR/scripts/lib/placement-report.sh"

  run --separate-stderr agmsg_placement_report "" seatteam taker /proj/MINE codex record
  [ "$status" -eq 0 ]
  [ -z "$output" ]
  test -s "$(agmsg_spawn_path seatteam taker)"
}

@test "actas-claim: a pane that cannot be identified is still claimed, and says placement=unrecorded" {
  _install_fake_herdr "some-other-sess"
  export HERDR_ENV=1
  unset HERDR_PANE_ID
  export AGMSG_STORAGE_PATH="$TEST_SKILL_DIR/db/messages.db"
  bash "$SKILL_DIR/scripts/join.sh" seatteam alice claude-code /proj/A >/dev/null 2>&1

  run --separate-stderr bash "$SKILL_DIR/scripts/actas-claim.sh" /proj/A claude-code alice "sess-bare.4242"
  [ "$status" -eq 0 ]
  printf '%s' "$output" | grep -Fq 'status=ok'
  [ "$(printf '%s\n' "$output" | grep -c '^placement=unrecorded team=seatteam reason=')" -eq 1 ]
  source "$SKILL_DIR/scripts/lib/actas-lock.sh"
  refute test -e "$(agmsg_spawn_path seatteam alice)"
}

@test "replace_claim: a seat that proved its pane replaces another seat's record and says so" {
  _install_fake_tmux
  export PATH="$FAKEBIN:$PATH"
  export TMUX="/tmp/fake,1,0" TMUX_PANE="%1"
  source "$SKILL_DIR/scripts/lib/actas-lock.sh"
  source "$SKILL_DIR/scripts/lib/placement-report.sh"
  local peer; peer="$(agmsg_spawn_path seatteam peer)"
  mkdir -p "$(dirname "$peer")"
  printf 'tmux:/tmp/fake:%%1\t/proj/PEER\tclaude-code\n' > "$peer"

  run --separate-stderr agmsg_placement_report "" seatteam taker /proj/MINE codex record "" "" replace_claim
  [ "$status" -eq 0 ]
  [ "$(printf '%s\n' "$output" | grep -c '^placement=replaced team=seatteam previous=seatteam__peer recorded_at=')" -eq 1 ]
  refute grep -q 'placement=unrecorded' <<<"$output"
  refute test -e "$peer"
  grep -Fq 'tmux:/tmp/fake:%1' "$(agmsg_spawn_path seatteam taker)"
}

@test "replace_claim: without the flag another seat's record still stands (#1114)" {
  _install_fake_tmux
  export PATH="$FAKEBIN:$PATH"
  export TMUX="/tmp/fake,1,0" TMUX_PANE="%1"
  source "$SKILL_DIR/scripts/lib/actas-lock.sh"
  source "$SKILL_DIR/scripts/lib/placement-report.sh"
  local peer; peer="$(agmsg_spawn_path seatteam peer)"
  mkdir -p "$(dirname "$peer")"
  printf 'tmux:/tmp/fake:%%1\t/proj/PEER\tclaude-code\n' > "$peer"
  run --separate-stderr agmsg_placement_report "" seatteam taker /proj/MINE codex record "" "" ""
  grep -q '^placement=unrecorded' <<<"$output"
  test -e "$peer"
  refute test -e "$(agmsg_spawn_path seatteam taker)"
}

@test "actas-claim: a session proved in the pane replaces another seat's stale record" {
  _install_fake_herdr "sess-bare"
  export HERDR_ENV=1
  export AGMSG_STORAGE_PATH="$TEST_SKILL_DIR/db/messages.db"
  bash "$SKILL_DIR/scripts/join.sh" seatteam alice claude-code /proj/A >/dev/null 2>&1
  source "$SKILL_DIR/scripts/lib/actas-lock.sh"
  local peer; peer="$(agmsg_spawn_path seatteam stale)"
  mkdir -p "$(dirname "$peer")"
  printf 'herdr:%s:wC:p4\t/proj/OLD\tclaude-code\n' "$HERDR_SOCKET_PATH" > "$peer"

  run --separate-stderr bash "$SKILL_DIR/scripts/actas-claim.sh" /proj/A claude-code alice "sess-bare.4242"
  [ "$status" -eq 0 ]
  printf '%s' "$output" | grep -Fq 'status=ok'
  [ "$(printf '%s\n' "$output" | grep -c '^placement=replaced team=seatteam previous=seatteam__stale recorded_at=')" -eq 1 ]
  refute test -e "$peer"
  grep -Fq "herdr:$HERDR_SOCKET_PATH:wC:p4" "$(agmsg_spawn_path seatteam alice)"
}

# An actas typed in a pane takes that pane over: the seat acting now is the one
# sitting in it. Here the pane comes from this process's own HERDR_PANE_ID, while
# herdr still lists an earlier session there (the shape a /clear or a restart
# leaves) -- the older record is replaced, not obeyed.
@test "actas-claim: the pane this process is in is taken over from a stale record of an earlier session" {
  _install_fake_herdr "someone-else"
  export HERDR_ENV=1
  export HERDR_PANE_ID="wC:p4"
  export AGMSG_STORAGE_PATH="$TEST_SKILL_DIR/db/messages.db"
  bash "$SKILL_DIR/scripts/join.sh" seatteam alice claude-code /proj/A >/dev/null 2>&1
  source "$SKILL_DIR/scripts/lib/actas-lock.sh"
  local peer; peer="$(agmsg_spawn_path seatteam stale)"
  mkdir -p "$(dirname "$peer")"
  printf 'herdr:%s:wC:p4\t/proj/OLD\tclaude-code\n' "$HERDR_SOCKET_PATH" > "$peer"

  run --separate-stderr bash "$SKILL_DIR/scripts/actas-claim.sh" /proj/A claude-code alice "sess-bare.4242"
  [ "$status" -eq 0 ]
  printf '%s' "$output" | grep -Fq 'status=ok'
  [ "$(printf '%s\n' "$output" | grep -c '^placement=replaced team=seatteam previous=seatteam__stale recorded_at=')" -eq 1 ]
  refute grep -q '^placement=unrecorded' <<<"$output"
  refute test -e "$peer"
  grep -Fq "herdr:$HERDR_SOCKET_PATH:wC:p4" "$(agmsg_spawn_path seatteam alice)"
}

@test "actas-claim: a different seat's old record from another team in this pane is replaced" {
  _install_fake_herdr "someone-else"
  export HERDR_ENV=1 HERDR_PANE_ID="wC:p4"
  export AGMSG_STORAGE_PATH="$TEST_SKILL_DIR/db/messages.db"
  bash "$SKILL_DIR/scripts/join.sh" seatteam alice claude-code /proj/A >/dev/null 2>&1
  bash "$SKILL_DIR/scripts/join.sh" oldteam bob claude-code /proj/B >/dev/null 2>&1
  source "$SKILL_DIR/scripts/lib/actas-lock.sh"
  local peer; peer="$(agmsg_spawn_path oldteam bob)"
  mkdir -p "$(dirname "$peer")"
  printf 'herdr:%s:wC:p4\t/proj/B\tclaude-code\n' "$HERDR_SOCKET_PATH" > "$peer"

  run --separate-stderr bash "$SKILL_DIR/scripts/actas-claim.sh" /proj/A claude-code alice "sess-bare.4242"
  [ "$status" -eq 0 ]
  [ "$(printf '%s\n' "$output" | grep -c "^placement=replaced team=seatteam previous=${peer##*/spawn.} recorded_at=")" -eq 1 ]
  refute grep -q '^placement=unrecorded' <<<"$output"
  refute test -e "$peer"
  grep -Fq "herdr:$HERDR_SOCKET_PATH:wC:p4" "$(agmsg_spawn_path seatteam alice)"
}

@test "actas-claim: every record pointing at this pane is replaced, one line each" {
  _install_fake_herdr "someone-else"
  export HERDR_ENV=1 HERDR_PANE_ID="wC:p4"
  export AGMSG_STORAGE_PATH="$TEST_SKILL_DIR/db/messages.db"
  bash "$SKILL_DIR/scripts/join.sh" seatteam alice claude-code /proj/A >/dev/null 2>&1
  source "$SKILL_DIR/scripts/lib/actas-lock.sh"
  local p1 p2
  p1="$(agmsg_spawn_path seatteam old1)"; p2="$(agmsg_spawn_path seatteam old2)"
  mkdir -p "$(dirname "$p1")"
  printf 'herdr:%s:wC:p4\t/proj/O1\tclaude-code\n' "$HERDR_SOCKET_PATH" > "$p1"
  printf 'herdr:%s:wC:p4\t/proj/O2\tclaude-code\n' "$HERDR_SOCKET_PATH" > "$p2"

  run --separate-stderr bash "$SKILL_DIR/scripts/actas-claim.sh" /proj/A claude-code alice "sess-bare.4242"
  [ "$status" -eq 0 ]
  [ "$(printf '%s\n' "$output" | grep -c '^placement=replaced team=seatteam previous=seatteam__old1 recorded_at=')" -eq 1 ]
  [ "$(printf '%s\n' "$output" | grep -c '^placement=replaced team=seatteam previous=seatteam__old2 recorded_at=')" -eq 1 ]
  refute test -e "$p1"
  refute test -e "$p2"
  grep -Fq "herdr:$HERDR_SOCKET_PATH:wC:p4" "$(agmsg_spawn_path seatteam alice)"
}

# The same seat in a second team whose members are keyed by id: its record there
# is named "<team id>__<member id>" and carries no agent name, so a name-suffix
# test read it as another seat's and refused this seat its own pane.
@test "actas-claim: this seat's own id-keyed record in another team is not a rival" {
  _install_fake_herdr "someone-else"
  export HERDR_ENV=1 HERDR_PANE_ID="wC:p4"
  export AGMSG_STORAGE_PATH="$TEST_SKILL_DIR/db/messages.db"
  bash "$SKILL_DIR/scripts/join.sh" seatteam alice claude-code /proj/A >/dev/null 2>&1
  local tid=01a002db-0be8-7b0a-8c75-8d021054d5f8 mid=01a01ca2-6d50-7147-8aa3-92ac272ff7e2
  mkdir -p "$SKILL_DIR/teams/idteam"
  printf '{"name":"idteam","team_id":"%s","agents":{}}' "$tid" > "$SKILL_DIR/teams/idteam/config.json"
  printf '{"type":"member_joined","id":"ev-fixture","member_id":"%s","name":"alice","at":"2026-01-01T00:00:00Z"}\n' "$mid" > "$SKILL_DIR/teams/idteam/roster.jsonl"
  source "$SKILL_DIR/scripts/lib/actas-lock.sh"
  local own_other="$SKILL_DIR/run/spawn.${tid}__${mid}"
  mkdir -p "$SKILL_DIR/run"
  printf 'herdr:%s:wC:p4\t/proj/A\tclaude-code\n' "$HERDR_SOCKET_PATH" > "$own_other"
  [ "$(agmsg_spawn_path idteam alice)" = "$own_other" ]

  run --separate-stderr bash "$SKILL_DIR/scripts/actas-claim.sh" /proj/A claude-code alice "sess-bare.4242"
  [ "$status" -eq 0 ]
  refute grep -q '^placement=unrecorded' <<<"$output"
  refute grep -q '^placement=replaced' <<<"$output"
  test -e "$own_other"
  grep -Fq "herdr:$HERDR_SOCKET_PATH:wC:p4" "$(agmsg_spawn_path seatteam alice)"
}

# A Codex seat's commands can run under a shared app-server whose environment is
# another pane's (#1736), so its HERDR_PANE_ID is not proof: the takeover still
# waits for the terminal to show this session in the pane.
@test "actas-claim: a Codex seat without its session shown in the pane keeps the other seat's record" {
  _install_fake_herdr "someone-else"
  export HERDR_ENV=1
  export HERDR_PANE_ID="wC:p4"
  export AGMSG_STORAGE_PATH="$TEST_SKILL_DIR/db/messages.db"
  bash "$SKILL_DIR/scripts/join.sh" seatteam alice codex /proj/A >/dev/null 2>&1
  source "$SKILL_DIR/scripts/lib/actas-lock.sh"
  local peer; peer="$(agmsg_spawn_path seatteam stale)"
  mkdir -p "$(dirname "$peer")"
  printf 'herdr:%s:wC:p4\t/proj/OLD\tcodex\n' "$HERDR_SOCKET_PATH" > "$peer"

  run --separate-stderr bash "$SKILL_DIR/scripts/actas-claim.sh" /proj/A codex alice "sess-bare.4242"
  [ "$status" -eq 0 ]
  refute grep -q '^placement=replaced' <<<"$output"
  test -e "$peer"
  refute test -e "$(agmsg_spawn_path seatteam alice)"
}

@test "codex actas: a pane picked by label is never the one a replacement is proved for" {
  _fake_herdr_labels "w1:pHERE=other:seat" "w1:pTHERE=seatteam:alice"
  export HERDR_ENV=1 HERDR_PANE_ID=w1:pHERE CODEX_THREAD_ID=t-own
  export CODEX_HOME="$TEST_SKILL_DIR/profile"
  mkdir -p "$CODEX_HOME" "$SKILL_DIR/run" "$TEST_SKILL_DIR/project"
  printf 'trusted|%s||||\n' "$(date +%s)" > "$SKILL_DIR/run/codex-own-pane.t-own"
  source "$SKILL_DIR/scripts/lib/actas-lock.sh"
  local peer; peer="$(agmsg_spawn_path seatteam peer)"
  printf 'herdr:%s:w1:pTHERE\t/proj/PEER\tcodex\n' "$HERDR_SOCKET_PATH" > "$peer"
  run bash "$SKILL_DIR/scripts/drivers/types/codex/codex-record-session.sh" seatteam alice "$TEST_SKILL_DIR/project"
  [ -f "$peer" ]
  refute grep -q '^placement=replaced' <<<"$output"
}

@test "codex actas: a project the poison guard rejects is not recorded and replaces nothing" {
  _install_fake_tmux
  export PATH="$FAKEBIN:$PATH" TMUX="/tmp/fake,1,0" TMUX_PANE="%1" CODEX_THREAD_ID=t-own
  export CODEX_HOME="$TEST_SKILL_DIR/profile"
  mkdir -p "$CODEX_HOME" "$SKILL_DIR/run"
  printf 'trusted|%s||||\n' "$(date +%s)" > "$SKILL_DIR/run/codex-own-pane.t-own"
  source "$SKILL_DIR/scripts/lib/actas-lock.sh"
  local peer; peer="$(agmsg_spawn_path seatteam peer)"
  printf 'tmux:/tmp/fake:%%1\t/proj/PEER\tcodex\n' > "$peer"
  run bash "$SKILL_DIR/scripts/drivers/types/codex/codex-record-session.sh" seatteam alice /no/such/project
  [ -f "$peer" ]
  [ ! -f "$(agmsg_spawn_path seatteam alice)" ]
}

@test "replace_claim: when this seat cannot be named, the other seat's record is kept" {
  _install_fake_herdr "x"
  export HERDR_ENV=1 HERDR_PANE_ID="wC:p4" HERDR_AGENT_GET_FAIL=1
  source "$SKILL_DIR/scripts/lib/actas-lock.sh"
  source "$SKILL_DIR/scripts/lib/placement-report.sh"
  local peer; peer="$(agmsg_spawn_path seatteam stale)"
  mkdir -p "$(dirname "$peer")"
  printf 'herdr:%s:wC:p4\t/proj/OLD\tclaude-code\n' "$HERDR_SOCKET_PATH" > "$peer"

  run --separate-stderr agmsg_placement_report "" seatteam taker /proj/MINE codex record "" "" replace_claim
  [ "$status" -eq 0 ]
  grep -q '^placement=unrecorded' <<<"$output"
  refute grep -q '^placement=replaced' <<<"$output"
  test -e "$peer"
  refute test -e "$(agmsg_spawn_path seatteam taker)"
}

@test "replace_claim: a tmux seat nested in a herdr pane never replaces the herdr pane's record" {
  _install_fake_herdr "x"
  _install_fake_tmux
  export PATH="$FAKEBIN:$PATH"
  export HERDR_ENV=1 HERDR_PANE_ID="wC:p4"
  export TMUX="/tmp/fake,1,0" TMUX_PANE="%1"
  source "$SKILL_DIR/scripts/lib/actas-lock.sh"
  source "$SKILL_DIR/scripts/lib/placement-report.sh"
  local peer; peer="$(agmsg_spawn_path seatteam outer)"
  mkdir -p "$(dirname "$peer")"
  printf 'herdr:%s:wC:p4\t/proj/OUTER\tclaude-code\n' "$HERDR_SOCKET_PATH" > "$peer"

  run --separate-stderr agmsg_placement_report "" seatteam inner /proj/IN codex record "" "" replace_claim
  [ "$status" -eq 0 ]
  refute grep -q '^placement=replaced' <<<"$output"
  test -e "$peer"
}

@test "replace_claim: a tmux seat nested in a herdr pane takes over nothing, not even a vanished team's record" {
  _install_fake_herdr "x"
  _install_fake_tmux
  export PATH="$FAKEBIN:$PATH"
  export HERDR_ENV=1 HERDR_PANE_ID="wC:p4"
  export TMUX="/tmp/fake,1,0" TMUX_PANE="%1"
  source "$SKILL_DIR/scripts/lib/actas-lock.sh"
  source "$SKILL_DIR/scripts/lib/placement-report.sh"
  # the claimant's team is not on disk, which the ordinary takeover treats as stale
  mkdir -p "$TEST_SKILL_DIR/teams/seatteam"
  local peer; peer="$(agmsg_spawn_path vanished outer)"
  mkdir -p "$(dirname "$peer")"
  printf 'herdr:%s:wC:p4\t/proj/OUTER\tclaude-code\n' "$HERDR_SOCKET_PATH" > "$peer"

  run --separate-stderr agmsg_placement_report "" seatteam inner /proj/IN codex record "" "" replace_claim
  [ "$status" -eq 0 ]
  grep -q '^placement=unrecorded .*nested terminals' <<<"$output"
  refute grep -q '^placement=replaced' <<<"$output"
  test -e "$peer"
  refute test -e "$(agmsg_spawn_path seatteam inner)"
}

# --- #1981: the innermost of tmux / herdr names the pane ------------------------
# A tmux session started in a herdr pane inherits that pane's HERDR_* variables.
# Which terminal a process is inside is read from its ancestry: it is inside the
# tmux pane iff the pane's shell pid is one of its ancestors.

_nested_env() {   # <tmux pane pid the fake reports>
  _install_fake_herdr "x"
  _install_fake_tmux
  export PATH="$FAKEBIN:$PATH"
  export HERDR_ENV=1 HERDR_PANE_ID="wC:p4"
  export TMUX="/tmp/fake,1,0" TMUX_PANE="%1"
  export FAKE_TMUX_PANE_PID="$1"
}

@test "nested (#1981): a process inside the tmux pane is located by tmux, not the enclosing herdr pane" {
  _nested_env "$$"
  run agmsg_terminal_resolve_name ""
  [ "$status" -eq 0 ]
  [ "$output" = "$(printf 'tmux\t/tmp/fake:%%1')" ]
  run agmsg_terminal_self_env
  [ "$status" -eq 0 ]
  case "$output" in "tmux"$'\t'"/tmp/fake:%1"$'\t'*) ;; *) echo "$output"; return 1 ;; esac
}

@test "nested (#1981): a herdr pane that merely inherited TMUX is located by herdr" {
  _nested_env 999999
  run agmsg_terminal_resolve_name ""
  [ "$status" -eq 0 ]
  case "$output" in "herdr"$'\t'*":wC:p4") ;; *) echo "$output"; return 1 ;; esac
  run agmsg_terminal_self_env
  case "$output" in "herdr"$'\t'*":wC:p4"$'\t'*) ;; *) echo "$output"; return 1 ;; esac
}

@test "nested (#1981): when the innermost cannot be told, nothing is named and the reason is said" {
  _nested_env ""
  run --separate-stderr agmsg_terminal_resolve_name ""
  [ "$status" -eq 1 ]
  grep -q 'both a tmux and a herdr environment' <<<"$stderr"
  run agmsg_terminal_self_env
  [ "$output" = "unknown:tmux:nested_terminals_innermost_unknown" ]
}

@test "nested (#1981): with only one terminal's environment no tmux process is started to decide" {
  _install_fake_tmux
  export PATH="$FAKEBIN:$PATH"
  export TMUX="/tmp/fake,1,0" TMUX_PANE="%1"
  unset HERDR_ENV HERDR_PANE_ID
  : > "$ARGV_LOG"
  run agmsg_terminal_resolve_name ""
  [ "$status" -eq 0 ]
  refute grep -q 'pane_pid' "$ARGV_LOG"
}

@test "nested (#1981): a pane label on the enclosing herdr pane does not pull a tmux seat out to it" {
  _fake_herdr_labels "wC:p4=seatteam:alice"
  _install_fake_tmux
  export PATH="$FAKEBIN:$PATH"
  export HERDR_ENV=1 HERDR_PANE_ID="wC:p4"
  export TMUX="/tmp/fake,1,0" TMUX_PANE="%1"
  source "$SKILL_DIR/scripts/lib/actas-lock.sh"
  export FAKE_TMUX_PANE_PID="$$"
  run agmsg_terminal_name_self "" seatteam alice /proj/A claude-code record
  [ "$status" -eq 0 ]
  grep -Fq 'tmux:/tmp/fake:%1' "$(agmsg_spawn_path seatteam alice)"
  refute grep -q 'herdr' "$(agmsg_spawn_path seatteam alice)"
  rm -f "$(agmsg_spawn_path seatteam alice)"
  # undecidable: nothing is named or recorded, and the label does not decide it
  export FAKE_TMUX_PANE_PID=""
  run agmsg_terminal_name_self "" seatteam alice /proj/A claude-code record
  refute test -e "$(agmsg_spawn_path seatteam alice)"
}

@test "nested (#1981): an empty-sid naming that cannot tell the innermost terminal says why and stops nothing" {
  _nested_env ""
  source "$SKILL_DIR/scripts/lib/actas-lock.sh"
  run --separate-stderr agmsg_terminal_name_self "" seatteam alice /proj/A codex record
  [ "$status" -eq 0 ]
  grep -q 'did not name or record this pane.*nested terminals' <<<"$stderr"
  refute test -e "$(agmsg_spawn_path seatteam alice)"
}

# Integration of the two nested rules (#1980 refusal, #1981 decision): which of the
# two terminals the process is inside decides whether it may replace a record.
@test "nested (#1981): a herdr pane that inherited TMUX is located by herdr and may replace its own pane's stale record" {
  _nested_env 999999        # the tmux pane's shell is NOT an ancestor: this is a herdr pane
  source "$SKILL_DIR/scripts/lib/actas-lock.sh"
  source "$SKILL_DIR/scripts/lib/placement-report.sh"
  local peer; peer="$(agmsg_spawn_path seatteam stale)"
  mkdir -p "$(dirname "$peer")"
  printf 'herdr:%s:wC:p4\t/proj/OLD\tclaude-code\n' "$HERDR_SOCKET_PATH" > "$peer"
  run --separate-stderr agmsg_placement_report "" seatteam taker /proj/MINE codex record "" "" replace_claim
  [ "$status" -eq 0 ]
  [ "$(printf '%s\n' "$output" | grep -c '^placement=replaced team=seatteam previous=seatteam__stale ')" -eq 1 ]
  refute test -e "$peer"
  grep -Fq "herdr:$HERDR_SOCKET_PATH:wC:p4" "$(agmsg_spawn_path seatteam taker)"
}

@test "nested (#1981): a seat the ancestry shows inside the tmux pane records the tmux pane and leaves the herdr record alone" {
  _nested_env "$$"
  source "$SKILL_DIR/scripts/lib/actas-lock.sh"
  source "$SKILL_DIR/scripts/lib/placement-report.sh"
  local peer; peer="$(agmsg_spawn_path seatteam outer)"
  mkdir -p "$(dirname "$peer")"
  printf 'herdr:%s:wC:p4\t/proj/OUTER\tclaude-code\n' "$HERDR_SOCKET_PATH" > "$peer"
  run --separate-stderr agmsg_placement_report "" seatteam inner /proj/IN codex record "" "" replace_claim
  [ "$status" -eq 0 ]
  test -e "$peer"
  grep -Fq 'tmux:/tmp/fake:%1' "$(agmsg_spawn_path seatteam inner)"
}

@test "nested (#1981): a herdr server started in the foreground of a tmux pane still locates its own panes by herdr (nearest pane shell wins)" {
  _nested_env "$PPID"              # the tmux pane's shell is an ancestor, but ABOVE the herdr pane's
  export FAKE_HERDR_SHELL_PID="$$"
  run agmsg_terminal_resolve_name ""
  [ "$status" -eq 0 ]
  case "$output" in "herdr"$'\t'*":wC:p4") ;; *) echo "$output"; return 1 ;; esac
  # and with the herdr shell not among the ancestors, the tmux pane decides again
  export FAKE_HERDR_SHELL_PID=999998
  run agmsg_terminal_resolve_name ""
  [ "$output" = "$(printf 'tmux\t/tmp/fake:%%1')" ]
}

@test "nested (#1981): herdr's shell pid is read from valid JSON whatever its spacing" {
  _nested_env "$PPID"
  export FAKE_HERDR_SHELL_PID="$$" FAKE_HERDR_PI_MODE=spaced
  run agmsg_terminal_resolve_name ""
  [ "$status" -eq 0 ]
  case "$output" in "herdr"$'\t'*":wC:p4") ;; *) echo "$output"; return 1 ;; esac
}

@test "nested (#1981): when herdr cannot say where its pane's shell is, nothing is chosen on tmux's word alone" {
  local mode
  for mode in fail garbage partialfail; do
    _nested_env "$PPID"
    export FAKE_HERDR_PI_MODE="$mode"
    run --separate-stderr agmsg_terminal_resolve_name ""
    [ "$status" -eq 1 ] || { echo "mode=$mode status=$status output=$output"; return 1; }
    grep -q 'both a tmux and a herdr environment' <<<"$stderr"
  done
  # herdr not on PATH at all
  _nested_env "$PPID"
  rm -f "$FAKEBIN/herdr"
  PATH="$FAKEBIN:/usr/bin:/bin" run --separate-stderr agmsg_terminal_resolve_name ""
  [ "$status" -eq 1 ]
}

@test "nested (#1981): a failed process-info that printed a pid first is not trusted, with or without pipefail" {
  _nested_env "$PPID"
  export FAKE_HERDR_SHELL_PID="$$" FAKE_HERDR_PI_MODE=partialfail
  set +o pipefail
  run agmsg_terminal_resolve_name ""
  set -o pipefail
  [ "$status" -eq 1 ]
}
