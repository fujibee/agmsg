#!/usr/bin/env python3
"""Fill a team store with a synchronised history of a chosen shape, for measuring the read-state step.

The tables are the ones a real pull and a real run of the read marks leave behind (events,
sync_messages, the recent part of sync_quarantine, sync_bindings, sync_read_members, read_cursors),
written directly so a 60,000-message store takes seconds and not an hour. The schema comes from the
driver itself, so a column that changes there changes here.

  gen_read_state_store.py --skill-dir DIR --store DIR --messages 60000 --members 60 --silent 20 \
      --body-bytes 4000 --recent-quarantine 500 --out context.json

--silent K members never read anything (the shape of a team with idle bots: their first unread
message pins the frontier near the start). The others have read everything. Prints the team name and
writes the read context the engine would hand the driver to --out.
"""
import argparse, json, os, sqlite3, subprocess, sys, uuid

SERVER = "018f3f7e-0000-7000-8000-000000000000"
REMOTE = "018f3f7e-0000-7000-8000-000000000001"


def member_uuid(i):
    return "018f3f7e-0000-7000-8000-%012d" % (1000 + i)


def wire_uuid(seq):
    return "550e8400-e29b-41d4-a716-%012d" % seq


def main():
    a = argparse.ArgumentParser()
    a.add_argument("--skill-dir", required=True)
    a.add_argument("--store", required=True)
    a.add_argument("--team", default="big")
    a.add_argument("--messages", type=int, default=1000)
    a.add_argument("--members", type=int, default=60)
    a.add_argument("--silent", type=int, default=20)
    a.add_argument("--body-bytes", type=int, default=2000)
    a.add_argument("--recent-quarantine", type=int, default=500)
    a.add_argument("--roster-every", type=int, default=100)
    a.add_argument("--out", required=True)
    o = a.parse_args()

    env = dict(os.environ, AGMSG_STORAGE_PATH=o.store, AGMSG_STORAGE_DRIVER="sqlite",
               SKILL_DIR=o.skill_dir)
    subprocess.run(["bash", "-c",
        'source "$SKILL_DIR/scripts/lib/storage.sh"; agmsg_storage_load; '
        'source "$SKILL_DIR/scripts/drivers/storage/sqlite-sync.sh"; '
        'storage_init "%s" >/dev/null; _sqlite_sync_schema "%s" && '
        '_sqlite_sync_ensure_binding "%s" %s %s 1 "$(_sqlite_sync_generation "%s")"' %
        (o.team, o.team, o.team, SERVER, REMOTE, o.team)], env=env, check=True)
    db = os.path.join(o.store, "messages.db")
    c = sqlite3.connect(db)
    c.execute("PRAGMA journal_mode=WAL")
    gen = c.execute("SELECT generation FROM sync_store_metadata WHERE singleton=1").fetchone()[0]
    members = ["m%02d" % i for i in range(o.members)]
    silent = set(members[:o.silent])           # the first K never read
    body = ("x" * o.body_bytes)
    blob = ("e" * o.body_bytes)
    roster_seqs, msg_seqs = [], []
    seq = 0
    n = 0
    while n < o.messages:
        seq += 1
        if o.roster_every and seq % o.roster_every == 1:
            roster_seqs.append(seq)
            continue
        msg_seqs.append(seq)
        n += 1
    tip = seq
    team = o.team
    cur = c.cursor()
    cur.execute("BEGIN")
    ev = []
    sm = []
    for i, s in enumerate(msg_seqs):
        to = members[i % o.members]
        lid = "evt-%d" % s
        ev.append((i + 1, "message_sent", lid, team, "alice", to, body, None, None, "2026-07-21T06:00:00Z", None))
        sm.append((team, SERVER, REMOTE, 1, gen, i + 1, lid, wire_uuid(s), 1, "none", None, blob, str(s), "pull"))
    cur.executemany("INSERT INTO events VALUES(?,?,?,?,?,?,?,?,?,?,?)", ev)
    cur.executemany("INSERT INTO sync_messages VALUES(?,?,?,?,?,?,?,?,?,?,?,?,?,?)", sm)
    top_event = len(msg_seqs)
    # reads: every member that is not silent has read all its mail
    rd = []
    nread = top_event
    for i, s in enumerate(msg_seqs):
        to = members[i % o.members]
        if to in silent:
            continue
        nread += 1
        rd.append((nread, "message_read", "rd-%d" % s, team, None, None, None, "evt-%d" % s, to, "2026-07-21T06:01:00Z", None))
    cur.executemany("INSERT INTO events VALUES(?,?,?,?,?,?,?,?,?,?,?)", rd)
    cur.executemany("INSERT INTO read_cursors(team,agent,local_position) VALUES(?,?,?)",
                    [(team, m, 0 if m in silent else nread) for m in members])
    # the recent part of the quarantine; older rows were swept, their sequences are held by the mapping
    for s in msg_seqs[-o.recent_quarantine:]:
        cur.execute("INSERT INTO sync_quarantine VALUES(?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?)",
                    (team, SERVER, REMOTE, 1, gen, str(s), wire_uuid(s), "2026-07-21T06:00:00.000000Z",
                     1, "none", None, blob, "imported", "0", "0", None))
    cur.execute("UPDATE sync_bindings SET transport_cursor=? WHERE local_team=?", (str(tip), team))
    # the bases the server confirmed: the readers are at the tip, a silent member stops before its first mail
    first_mail = {}
    for i, s in enumerate(msg_seqs):
        first_mail.setdefault(members[i % o.members], s)
    for i, m in enumerate(members):
        base = (first_mail[m] - 1) if m in silent else tip
        cur.execute("INSERT INTO sync_read_members(local_team,server_instance_id,remote_team_id,protocol_version,"
                    "driver_generation,member_id,agent,remote_agent,active,name_mismatch,remote_server_seq,min_available_seq)"
                    " VALUES(?,?,?,?,?,?,?,?,1,0,?,?)",
                    (team, SERVER, REMOTE, 1, gen, member_uuid(i), m, m, str(base), "0"))
    cur.execute("COMMIT")
    c.execute("ANALYZE")
    c.close()
    ctx = {"type": "sync_read_context", "min_available_seq": "0", "current_seq": str(tip),
           "local_agents": members,
           "members": [{"member_id": member_uuid(i), "name": m} for i, m in enumerate(members)],
           "roster_seqs": [str(x) for x in roster_seqs]}
    with open(o.out, "w") as f:
        json.dump(ctx, f, separators=(",", ":"))
    print(json.dumps({"team": team, "tip": tip, "messages": len(msg_seqs), "db": db,
                      "bytes": os.path.getsize(db)}))


if __name__ == "__main__":
    sys.exit(main())
