-- Unions read_frontiers and read_exact into read_ranges (see 014). Like every
-- migration this runs on every server start, so reads an older server image
-- wrote to the old tables while it ran on this database (a rollback) are there
-- again when the newer image returns. The union keeps every fact, even when a
-- member ends up above the range limit. An exact read whose message and
-- tombstone are both gone cannot be placed and stays in read_exact.
--
-- Idempotent: a second run unions the same facts again.
DO $$
BEGIN
  IF EXISTS (SELECT 1 FROM read_frontiers) OR EXISTS (SELECT 1 FROM read_exact) THEN
    -- Another server process may already serve this database (a rolling
    -- start). Hold its range writes until the union commits, so neither side
    -- overwrites the other.
    LOCK TABLE read_ranges IN SHARE ROW EXCLUSIVE MODE;
    CREATE TEMP TABLE read_ranges_union ON COMMIT DROP AS
    WITH src AS (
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
  END IF;
END
$$;
