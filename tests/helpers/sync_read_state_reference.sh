# The read-state preparation as it was before the store-lock fix (release/1.10.0-prep 46058b15),
# kept ONLY as the reference the equivalence test runs the new one against. It rebuilds every
# member's frontier from the whole history inside one writer transaction on every call. Do not
# call it from product code.
#
# It is sourced after sqlite-sync.sh and uses that file's helpers.
storage_sync_prepare_read_state_reference() {
  local team="$1" server="$2" remote="$3" protocol="$4"
  _sqlite_sync_valid_binding "$server" "$remote" "$protocol" || { _sqlite_sync_why; return 13; }
  # Resolve the jq capability ONCE per entry, in this function's own shell.
  # The wrapper caches in `_AGMSG_JQ_BINARY_OK`, but nearly every call site here
  # is a `$( )` or a pipeline, so the probe ran in a subshell and the cached
  # answer died with it -- measured: 10 probes for one
  # `storage_sync_prepare_read_state`, against 1 for `storage_sync_prepare_push`,
  # which already resolved it at function scope. Warming it here makes the
  # subshells inherit `yes` and collapses that to 1.
  _sqlite_sync_require_jq_binary || { _sqlite_sync_why; return 13; }
  _sqlite_sync_schema "$team" || return $?
  local generation db tl context floor current members local_agents count values="" local_values=""
  local member id name agent insert_members="" insert_local_agents=""
  generation=$(_sqlite_sync_generation "$team") || { _sqlite_sync_why; return 13; }
  db="$(_sqlite_db "$team")"; tl="$(_sqlite_lit "$team")"
  _sqlite_sync_ensure_binding "$team" "$server" "$remote" "$protocol" "$generation" || { _sqlite_sync_why; return 13; }
  context=$(cat)
  [ "$(printf '%s\n' "$context" | _sqlite_sync_jq -r '
    select(.type=="sync_read_context" and (.min_available_seq|type)=="string" and
      (.current_seq|type)=="string" and (.members|type)=="array" and
      (.local_agents|type)=="array" and (.local_agents|length)<=1000 and
      ((.local_agents|unique|length)==(.local_agents|length)) and all(.local_agents[];
        (type=="string") and length>0) and
      (.members|length)<=1000 and all(.members[];
        ((.member_id|type)=="string") and ((.name|type)=="string") and (.name|length)>0)) | "ok"' \
      2>/dev/null)" = ok ] || { _sqlite_sync_why; return 13; }
  # ...and the roster list on its own line, so a refusal here is told apart
  # from the eight context checks above by the line number _sqlite_sync_why
  # prints (#911) -- and says what it is in words as well. The bound is the
  # size the contract test actually passes through this path (10,000): the
  # list is one entry per roster mutation the team ever applied, so a team
  # past it has had ten thousand joins, leaves or renames, which is a signal
  # to look at the design, not a size to wave through. Over the bound is
  # refused (13), which leaves the frontier where it was -- the safe side.
  # Shape and size in jq, then the DOMAIN per entry through
  # _sqlite_sync_sequence -- the same bound (9223372036854775807) this
  # function already holds current_seq to, a hundred lines above. Two review
  # findings shaped this:
  #   - Shape alone let 9223372036854775808..9999999999999999999 through. The
  #     temp table's INTEGER PRIMARY KEY (a rowid alias) refuses such a value
  #     outright, so the whole read-prepare transaction died with a datatype
  #     mismatch -- neither a 13 nor "no evidence", a way of failing the
  #     contract does not name. Hence the domain check.
  #   - The shape test is anchored \A..\z, not ^..$: in jq's regex engine $
  #     also matches before one trailing newline, so "1\n" passed as a
  #     sequence; the per-entry loop below then read "1", skipped the empty
  #     line, and the SQL got (1\n), which SQLite accepts as 1 -- a malformed
  #     entry exempting a real sequence, the one direction this must never
  #     take. With absolute anchors no accepted entry can carry a newline, so
  #     the line-framed loop sees exactly the entries jq accepted.
  # Pure bash per entry, no fork; at most 10,000 entries.
  # The jq program lives in a variable: bash 3.2 misparses the backslashes of
  # \A and \z when they sit in a quoted string inside $( ), and the check
  # then fails closed for every list (macOS CI, and the same 3.2 divergence
  # #928 met with a quote). The same reason _SQLITE_SYNC_WIRE_RE is a variable.
  local roster_seqs_jq
  roster_seqs_jq='select((.roster_seqs|type)=="null" or ((.roster_seqs|type)=="array" and
      (.roster_seqs|length)<=10000 and all(.roster_seqs[];
        (type=="string") and test("\\A(0|[1-9][0-9]{0,18})\\z")))) | "ok"'
  [ "$(printf '%s\n' "$context" | _sqlite_sync_jq -r "$roster_seqs_jq" 2>/dev/null)" = ok ] || {
    echo "agmsg: sqlite-sync: roster_seqs is not a list of at most 10000 canonical sequences (#968)" >&2
    _sqlite_sync_why; return 13
  }
  local roster_seq
  while IFS= read -r roster_seq; do
    [ -n "$roster_seq" ] || continue
    _sqlite_sync_sequence "$roster_seq" || {
      echo "agmsg: sqlite-sync: roster_seqs carries '$roster_seq', which is not a canonical sequence (#968)" >&2
      _sqlite_sync_why; return 13
    }
  done <<EOF
$(printf '%s\n' "$context" | _sqlite_sync_jq -r '.roster_seqs // [] | .[]')
EOF
  floor=$(printf '%s\n' "$context" | _sqlite_sync_jq -r '.min_available_seq')
  current=$(printf '%s\n' "$context" | _sqlite_sync_jq -r '.current_seq')
  case "$floor:$current" in *[!0-9:]*) _sqlite_sync_why; return 13 ;; esac
  _sqlite_sync_decimal_le "$floor" "$current" &&
    _sqlite_sync_decimal_le "$current" 9223372036854775807 || { _sqlite_sync_why; return 13; }
  members=$(printf '%s\n' "$context" | _sqlite_sync_jq -c '.members[]')
  count=0
  while IFS= read -r member; do
    [ -n "$member" ] || continue
    id=$(printf '%s\n' "$member" | _sqlite_sync_jq -r '.member_id')
    name=$(printf '%s\n' "$member" | _sqlite_sync_jq -r '.name')
    printf '%s\n' "$id" | grep -Eq \
      '^[0-9a-f]{8}-[0-9a-f]{4}-7[0-9a-f]{3}-[89ab][0-9a-f]{3}-[0-9a-f]{12}$' || { _sqlite_sync_why; return 13; }
    values="${values}${values:+,}('$id','$(_sqlite_lit "$name")')"
    count=$((count + 1))
  done <<EOF
$members
EOF
  local_agents=$(printf '%s\n' "$context" | _sqlite_sync_jq -r '.local_agents[]')
  while IFS= read -r agent; do
    [ -n "$agent" ] || continue
    local_values="${local_values}${local_values:+,}('$(_sqlite_lit "$agent")')"
  done <<EOF
$local_agents
EOF
  if [ "$count" -gt 0 ]; then
    insert_members="INSERT INTO incoming_read_members VALUES $values;"
  fi
  # Sequences the engine knows to be roster mutations (#968). They occupy
  # server sequence numbers but are, by design, not messages: the engine routes
  # them to the roster driver, so they never gain a sync_messages mapping and
  # (on the engine pull path) never enter sync_quarantine at all. Without this
  # list the contiguity check below reads every one of them as a hole and pins
  # the frontier at the first -- which is seq 1, the founding member_joined, on
  # every team ever created. Validated above as decimal strings, so they are
  # emitted as integers here without further quoting. Absent list => empty
  # table => today's behavior (a frontier that cannot advance), never a
  # frontier advanced on evidence that was not supplied.
  local insert_roster_seqs="" roster_values
  roster_values=$(printf '%s\n' "$context" |
    _sqlite_sync_jq -r '[.roster_seqs // [] | .[] | "(" + . + ")"] | join(",")')
  if [ -n "$roster_values" ]; then
    insert_roster_seqs="INSERT OR IGNORE INTO roster_read_seqs VALUES $roster_values;"
  fi
  if [ -n "$local_values" ]; then
    insert_local_agents="INSERT INTO local_read_agents VALUES $local_values;"
  fi

  # Stdin, third of the same kind (#882): `$insert_members` carries one row per
  # roster member and `$insert_local_agents` one per local agent.
  _sqlite_exec_stdin "$db" "BEGIN IMMEDIATE;
    CREATE TEMP TABLE incoming_read_members(member_id TEXT UNIQUE,agent TEXT UNIQUE);
    CREATE TEMP TABLE local_read_agents(agent TEXT PRIMARY KEY);
    CREATE TEMP TABLE roster_read_seqs(server_seq INTEGER PRIMARY KEY);
    $insert_members
    $insert_local_agents
    $insert_roster_seqs
    UPDATE sync_read_members SET active=0 WHERE local_team='$tl'
      AND server_instance_id='$server' AND remote_team_id='$remote'
      AND protocol_version=$protocol AND driver_generation='$generation';
    INSERT INTO sync_read_members
      (local_team,server_instance_id,remote_team_id,protocol_version,
       driver_generation,member_id,agent,remote_agent,active,name_mismatch,
       remote_server_seq,min_available_seq)
    SELECT '$tl','$server','$remote',$protocol,'$generation',member_id,agent,agent,1,
           CASE WHEN EXISTS(SELECT 1 FROM local_read_agents l WHERE l.agent=incoming_read_members.agent)
                THEN 0 ELSE 1 END,
           '$floor','$floor' FROM incoming_read_members WHERE 1
    ON CONFLICT(local_team,server_instance_id,remote_team_id,protocol_version,
                driver_generation,member_id) DO UPDATE SET
      remote_agent=excluded.agent,active=1,
      name_mismatch=CASE WHEN sync_read_members.agent=excluded.agent
        AND EXISTS(SELECT 1 FROM local_read_agents l WHERE l.agent=excluded.agent)
        THEN 0 ELSE 1 END,
      remote_server_seq=CAST(MAX(CAST(sync_read_members.remote_server_seq AS INTEGER),$floor) AS TEXT),
      min_available_seq=CAST(MAX(CAST(sync_read_members.min_available_seq AS INTEGER),$floor) AS TEXT);
    INSERT OR IGNORE INTO sync_read_aliases
      (local_team,server_instance_id,remote_team_id,protocol_version,
       driver_generation,agent,local_id,wire_id,server_seq)
    SELECT m.local_team,m.server_instance_id,m.remote_team_id,m.protocol_version,
           m.driver_generation,e.to_agent,m.local_id,m.wire_id,m.server_seq
      FROM sync_messages m JOIN events e ON e.seq=m.local_position
     WHERE m.local_team='$tl' AND m.server_instance_id='$server'
       AND m.remote_team_id='$remote' AND m.protocol_version=$protocol
       AND m.driver_generation='$generation' AND m.server_seq IS NOT NULL
       AND EXISTS(SELECT 1 FROM events r WHERE r.type='message_read'
         AND r.team=e.team AND r.agent=e.to_agent AND r.msg_id=e.id);
    UPDATE sync_read_aliases AS x SET server_seq=(
      SELECT m.server_seq FROM sync_messages m
       WHERE m.local_team=x.local_team AND m.server_instance_id=x.server_instance_id
         AND m.remote_team_id=x.remote_team_id AND m.protocol_version=x.protocol_version
         AND m.driver_generation=x.driver_generation AND m.local_id=x.local_id
         AND m.wire_id=x.wire_id)
     WHERE x.local_team='$tl' AND x.server_instance_id='$server'
       AND x.remote_team_id='$remote' AND x.protocol_version=$protocol
       AND x.driver_generation='$generation' AND x.server_seq IS NULL;
    DELETE FROM sync_read_prepared WHERE local_team='$tl'
      AND server_instance_id='$server' AND remote_team_id='$remote'
      AND protocol_version=$protocol AND driver_generation='$generation';
    -- Every held sequence once, with what the frontier walk needs from it.
    -- The walk used to run over this set once per member, so its cost was
    -- members x messages, all inside this write transaction: 64 members over
    -- 48,766 pulled messages held the store for ~8 s, past every other
    -- writer's 5 s busy timeout. Now the set is built once and each member
    -- reads it through indexed lookups and its own messages only.
    CREATE TEMP TABLE read_held(seq INTEGER NOT NULL,viol INTEGER NOT NULL,
      to_agent TEXT,local_position INTEGER,msg_id TEXT);
    INSERT INTO read_held(seq,viol,to_agent,local_position,msg_id)
    WITH held AS (
      -- The sequence space this client is expected to hold (#968): every
      -- message in quarantine, plus every sequence the roster driver applied
      -- as a roster mutation. A roster sequence that also has a quarantine row
      -- (the bootstrap path quarantines them) is one row here, flagged roster.
      SELECT q.local_team,q.server_instance_id,q.remote_team_id,q.protocol_version,
             q.driver_generation,CAST(q.server_seq AS INTEGER) AS seq,q.status,q.wire_id,
             EXISTS(SELECT 1 FROM roster_read_seqs r
                     WHERE r.server_seq=CAST(q.server_seq AS INTEGER)) AS roster
        FROM sync_quarantine q
       WHERE q.local_team='$tl' AND q.server_instance_id='$server'
         AND q.remote_team_id='$remote' AND q.protocol_version=$protocol
         AND q.driver_generation='$generation'
      UNION ALL
      SELECT '$tl','$server','$remote',$protocol,'$generation',r.server_seq,'imported',NULL,1
        FROM roster_read_seqs r
       WHERE NOT EXISTS(SELECT 1 FROM sync_quarantine q
                         WHERE q.local_team='$tl' AND q.server_instance_id='$server'
                           AND q.remote_team_id='$remote' AND q.protocol_version=$protocol
                           AND q.driver_generation='$generation'
                           AND q.server_seq=CAST(r.server_seq AS TEXT))
      UNION ALL
      -- Both NOT EXISTS lookups above and below compare server_seq as the
      -- stored TEXT, which is canonical: the sync engine validates every pull
      -- sequence and push ack against /^(0|[1-9][0-9]*)$/ before this driver
      -- writes it, unchanged since the first sync release. So they go through sync_quarantine's UNIQUE(...,server_seq) index. Wrapped in
      -- CAST they could not, and each row scanned the team's whole quarantine:
      -- messages x quarantine inside this write transaction, 548 s on a
      -- 32,000-message store with half its quarantine swept, holding the store
      -- so every send failed.
      -- A message whose quarantine row the cleanup removed (#1966) is held by
      -- its mapping: the cursor only passes a sequence in the same transaction
      -- that quarantines it, and the cleanup removes only imported/reconciled
      -- rows that have an identical mapping, so a mapping with a server
      -- sequence at or below the cursor is the same fact the row was.
      SELECT m.local_team,m.server_instance_id,m.remote_team_id,m.protocol_version,
             m.driver_generation,CAST(m.server_seq AS INTEGER),
             CASE WHEN m.direction='pull' THEN 'imported' ELSE 'reconciled' END,m.wire_id,
             EXISTS(SELECT 1 FROM roster_read_seqs r
                     WHERE r.server_seq=CAST(m.server_seq AS INTEGER))
        FROM sync_messages m
       WHERE m.local_team='$tl' AND m.server_instance_id='$server'
         AND m.remote_team_id='$remote' AND m.protocol_version=$protocol
         AND m.driver_generation='$generation' AND m.server_seq IS NOT NULL
         AND NOT EXISTS(SELECT 1 FROM sync_quarantine q
                         WHERE q.local_team='$tl' AND q.server_instance_id='$server'
                           AND q.remote_team_id='$remote' AND q.protocol_version=$protocol
                           AND q.driver_generation='$generation'
                           AND q.server_seq=m.server_seq)
    ), joined AS (
      -- A roster sequence is accounted for by being a roster sequence: it has
      -- no message mapping and never will. Everything else keeps the strict
      -- reading -- a message sequence with no mapping, or missing from the
      -- space entirely, is still a hole, so a lost message still pins.
      SELECT h.seq,
             CASE WHEN h.status NOT IN ('imported','reconciled')
                    OR (m.local_position IS NULL AND h.roster=0) THEN 1 ELSE 0 END AS viol,
             e.to_agent,m.local_position,e.id AS msg_id
        FROM held h
        LEFT JOIN sync_messages m ON m.server_instance_id=h.server_instance_id
         AND m.remote_team_id=h.remote_team_id AND m.protocol_version=h.protocol_version
         AND m.wire_id=h.wire_id
        LEFT JOIN events e ON e.seq=m.local_position
    )
    SELECT seq,viol,to_agent,local_position,msg_id FROM joined;
    CREATE INDEX temp.read_held_agent ON read_held(to_agent,seq);
    -- One row per distinct sequence: whether any row at it fails on its own,
    -- and whether it is held twice (a duplicate shifts every later row number
    -- in the per-member walk this replaces, which read as a hole at seq+1).
    CREATE TEMP TABLE read_seq(seq INTEGER PRIMARY KEY,viol INTEGER NOT NULL,dup INTEGER NOT NULL);
    INSERT INTO read_seq SELECT seq,MAX(viol),COUNT(*)>1 FROM read_held GROUP BY seq;
    -- The first missing sequence after each held run. The largest sequence
    -- (9223372036854775807, the bound current_seq is held to) has no next
    -- one: seq+1 would overflow, and nothing above it can be within top.
    CREATE TEMP TABLE read_gap(seq INTEGER PRIMARY KEY);
    INSERT INTO read_gap SELECT s.seq+1 FROM read_seq s
     WHERE s.seq<9223372036854775807
       AND NOT EXISTS(SELECT 1 FROM read_seq n WHERE n.seq=s.seq+1);
    INSERT INTO sync_read_prepared
      (local_team,server_instance_id,remote_team_id,protocol_version,
       driver_generation,member_id,server_seq)
    WITH members AS (
      SELECT rm.member_id,rm.agent,CAST(rm.remote_server_seq AS INTEGER) AS base,
             CAST(b.transport_cursor AS INTEGER) AS tip,
             MIN(CAST(b.transport_cursor AS INTEGER),$current) AS top
        FROM sync_read_members rm JOIN sync_bindings b
          ON b.local_team=rm.local_team AND b.server_instance_id=rm.server_instance_id
         AND b.remote_team_id=rm.remote_team_id AND b.protocol_version=rm.protocol_version
         AND b.driver_generation=rm.driver_generation
       WHERE rm.local_team='$tl' AND rm.server_instance_id='$server'
         AND rm.remote_team_id='$remote' AND rm.protocol_version=$protocol
         AND rm.driver_generation='$generation' AND rm.active=1
         AND rm.name_mismatch=0
    ), runs AS (
      -- hole is the first sequence after base that is not held, so
      -- base+1..hole-1 is the unbroken run a member's frontier can cover.
      -- It is NULL when the run reaches the largest sequence, which has no
      -- next one in read_gap: the run then ends at top, never nowhere.
      SELECT members.*,
             CASE WHEN NOT EXISTS(SELECT 1 FROM read_seq s WHERE s.seq=members.base+1)
                  THEN members.base+1
                  ELSE (SELECT MIN(g.seq) FROM read_gap g WHERE g.seq>members.base+1) END AS hole
        FROM members
    ), bad AS (
      -- The first sequence this member's frontier must stop before, or NULL.
      -- Same reading as the per-member row walk it replaces:
      --   - nothing held in (base, top] at all: base+1;
      --   - a hole with something held above it, up to top: the hole;
      --   - inside the run: a sequence that fails on its own, a duplicate
      --     (as seq+1), or one of the member's own messages that is past its
      --     read cursor and not marked read.
      SELECT runs.member_id,(SELECT MIN(v) FROM (
          SELECT runs.base+1 AS v
           WHERE NOT EXISTS(SELECT 1 FROM read_seq s
                             WHERE s.seq>runs.base AND s.seq<=runs.top)
          UNION ALL
          SELECT runs.hole
           WHERE EXISTS(SELECT 1 FROM read_seq s
                         WHERE s.seq>runs.hole AND s.seq<=runs.top)
          UNION ALL
          SELECT MIN(s.seq) FROM read_seq s
           WHERE s.seq>runs.base AND s.seq<=MIN(runs.top,COALESCE(runs.hole-1,runs.top)) AND s.viol=1
          UNION ALL
          SELECT MIN(s.seq)+1 FROM read_seq s
           WHERE s.seq>runs.base AND s.seq<=MIN(runs.top,COALESCE(runs.hole-1,runs.top)) AND s.dup=1
          UNION ALL
          SELECT MIN(h.seq) FROM read_held h
           WHERE h.to_agent=runs.agent
             AND h.seq>runs.base AND h.seq<=MIN(runs.top,COALESCE(runs.hole-1,runs.top))
             AND h.local_position>COALESCE((SELECT local_position FROM read_cursors c
                   WHERE c.team='$tl' AND c.agent=runs.agent),0)
             AND NOT EXISTS(SELECT 1 FROM events r WHERE r.type='message_read'
                   AND r.team='$tl' AND r.agent=runs.agent AND r.msg_id=h.msg_id))) AS seq
        FROM runs
    )
    SELECT '$tl','$server','$remote',$protocol,'$generation',runs.member_id,
      CAST(MAX(runs.base,MIN(runs.tip,$current,COALESCE(bad.seq-1,$current))) AS TEXT)
      FROM runs JOIN bad ON bad.member_id=runs.member_id;
    COMMIT;" >/dev/null || { _sqlite_sync_why; return 13; }

  _sqlite_data "$team" "SELECT json_object('type','sync_read_frontier','member_id',f.member_id,
      'server_seq',f.server_seq) FROM sync_read_prepared f JOIN sync_read_members rm
      ON rm.local_team=f.local_team AND rm.server_instance_id=f.server_instance_id
     AND rm.remote_team_id=f.remote_team_id AND rm.protocol_version=f.protocol_version
     AND rm.driver_generation=f.driver_generation AND rm.member_id=f.member_id
     WHERE f.local_team='$tl' AND f.server_instance_id='$server' AND f.remote_team_id='$remote'
      AND f.protocol_version=$protocol AND f.driver_generation='$generation'
      AND rm.blocked_reason IS NULL ORDER BY f.member_id;
    SELECT json_object('type','sync_read_exact','member_id',rm.member_id,'wire_id',x.wire_id)
      FROM sync_read_aliases x JOIN sync_read_members rm
        ON rm.local_team=x.local_team AND rm.server_instance_id=x.server_instance_id
       AND rm.remote_team_id=x.remote_team_id AND rm.protocol_version=x.protocol_version
       AND rm.driver_generation=x.driver_generation AND rm.agent=x.agent AND rm.active=1
       AND rm.blocked_reason IS NULL
      JOIN sync_read_prepared f ON f.local_team=rm.local_team
       AND f.server_instance_id=rm.server_instance_id AND f.remote_team_id=rm.remote_team_id
       AND f.protocol_version=rm.protocol_version AND f.driver_generation=rm.driver_generation
       AND f.member_id=rm.member_id
     WHERE x.local_team='$tl' AND x.server_instance_id='$server'
       AND x.remote_team_id='$remote' AND x.protocol_version=$protocol
       AND x.driver_generation='$generation' AND x.server_seq IS NOT NULL
       AND CAST(x.server_seq AS INTEGER)>f.server_seq
     ORDER BY rm.member_id,x.wire_id;"
  _sqlite_data "$team" "SELECT json_object('type','sync_read_blocked','member_id',member_id,
      'reason',CASE WHEN name_mismatch=1 THEN 'member-name-mismatch' ELSE blocked_reason END)
      FROM sync_read_members WHERE local_team='$tl' AND server_instance_id='$server'
       AND remote_team_id='$remote' AND protocol_version=$protocol
       AND driver_generation='$generation' AND active=1
       AND (name_mismatch=1 OR blocked_reason IS NOT NULL) ORDER BY member_id;"
}
