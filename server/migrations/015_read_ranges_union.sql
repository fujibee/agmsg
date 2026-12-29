-- Unions read_frontiers and read_exact into read_ranges (see 014). Like every
-- migration this runs on every server start, so reads an older server image
-- wrote to the old tables while it ran on this database (a rollback) are there
-- again when the newer image returns. The union keeps every fact, even when a
-- member ends up above the range limit. An exact read whose message and
-- tombstone are both gone cannot be placed and stays in read_exact.
--
-- Each member's ranges also take in the team's current floor, which an older
-- image may have raised by retention without touching read_ranges.
--
-- The server also runs this file again a few minutes after it starts, to pick
-- up what an older process still serving the same database wrote while it
-- drained (db.ts, reunionReadRanges).
--
-- Idempotent: a second run unions the same facts again and writes nothing.
DO $$
DECLARE
  members_rewritten bigint := 0;
  ranges_written bigint := 0;
  started timestamptz := clock_timestamp();
BEGIN
  -- A server that never had old read rows (a new install) takes no lock here.
  -- A floor raised since the ranges were written is folded in by the answer.
  IF EXISTS (SELECT 1 FROM read_frontiers) OR EXISTS (SELECT 1 FROM read_exact) THEN
    -- Another server process may already serve this database (a rolling
    -- start, or the later runs in db.ts). Its writers take the team row FOR
    -- UPDATE and then read a member's ranges FOR UPDATE before they rewrite
    -- them (storage.ts). These locks conflict with both, in the same order
    -- (teams, then read_ranges), so a writer that has already read finishes
    -- first, one that has not waits and then reads the union, and two unions
    -- run one after the other. On the start path 001's ALTER TABLE teams in
    -- the same transaction already holds teams; this states the order on its
    -- own. Reads an older process writes to the old tables after this commits
    -- come in at the next run: the later runs, or the next start.
    LOCK TABLE teams IN EXCLUSIVE MODE;
    LOCK TABLE read_ranges IN EXCLUSIVE MODE;
    CREATE TEMP TABLE read_ranges_union ON COMMIT DROP AS
    WITH facts AS (
      SELECT team_id, member_id, lo, hi FROM read_ranges
      UNION ALL
      SELECT team_id, member_id, 0, server_seq FROM read_frontiers
      UNION ALL
      SELECT e.team_id, e.member_id, s.seq, s.seq
        FROM read_exact e
        JOIN LATERAL (
          SELECT m.team_seq AS seq FROM messages m
           WHERE m.team_id = e.team_id AND m.id = e.wire_id
          UNION ALL
          SELECT t.original_team_seq FROM message_tombstones t
           WHERE t.team_id = e.team_id AND t.id = e.wire_id
          LIMIT 1
        ) s ON TRUE
    ), src AS (
      SELECT team_id, member_id, lo, hi FROM facts
      UNION ALL
      SELECT f.team_id, f.member_id, 0, COALESCE(t.min_available_seq, 0)
        FROM (SELECT DISTINCT team_id, member_id FROM facts) f
        LEFT JOIN teams t ON t.team_id = f.team_id
    ), ordered AS (
      SELECT team_id, member_id, lo, hi,
             MAX(hi) OVER (PARTITION BY team_id, member_id ORDER BY lo, hi
                           ROWS BETWEEN UNBOUNDED PRECEDING AND 1 PRECEDING) AS prev_hi
        FROM src
    ), grouped AS (
      SELECT team_id, member_id, lo, hi,
             SUM(CASE WHEN prev_hi IS NULL OR lo > prev_hi + 1 THEN 1 ELSE 0 END)
               OVER (PARTITION BY team_id, member_id ORDER BY lo, hi) AS grp
        FROM ordered
    )
    SELECT team_id, member_id, MIN(lo) AS lo, MAX(hi) AS hi
      FROM grouped GROUP BY team_id, member_id, grp;
    -- Only members whose ranges change are rewritten, so a start with
    -- nothing new from an older image writes nothing.
    CREATE TEMP TABLE read_ranges_changed ON COMMIT DROP AS
    SELECT DISTINCT team_id, member_id FROM (
      (SELECT team_id, member_id, lo, hi FROM read_ranges_union
       EXCEPT SELECT team_id, member_id, lo, hi FROM read_ranges)
      UNION ALL
      (SELECT team_id, member_id, lo, hi FROM read_ranges
       EXCEPT SELECT team_id, member_id, lo, hi FROM read_ranges_union)
    ) d;
    DELETE FROM read_ranges r USING read_ranges_changed c
     WHERE r.team_id = c.team_id AND r.member_id = c.member_id;
    INSERT INTO read_ranges(team_id, member_id, lo, hi)
      SELECT u.team_id, u.member_id, u.lo, u.hi
        FROM read_ranges_union u JOIN read_ranges_changed c
          ON c.team_id = u.team_id AND c.member_id = u.member_id;
    GET DIAGNOSTICS ranges_written = ROW_COUNT;
    SELECT count(*) INTO members_rewritten FROM read_ranges_changed;
  END IF;
  -- One line per run, counts only, read by db.ts and logged.
  RAISE NOTICE 'agmsg-read-ranges-union members_rewritten=% ranges_written=% duration_ms=%',
    members_rewritten, ranges_written,
    floor(extract(epoch FROM clock_timestamp() - started) * 1000)::bigint;
END
$$;
