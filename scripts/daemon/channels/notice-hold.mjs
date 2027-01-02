export function validNoticeAck({ team, agent, nonce }) {
  return typeof team === "string" && !!team && typeof agent === "string" && !!agent &&
    typeof nonce === "string" && /^[A-Za-z0-9-]{1,80}$/.test(nonce);
}

export const NATIVE_NOTICE_SCHEMA = `
CREATE TABLE IF NOT EXISTS beta_native_notice (
  channel TEXT NOT NULL,
  seat TEXT NOT NULL,
  destination TEXT NOT NULL,
  nonce TEXT NOT NULL,
  expires_at INTEGER NOT NULL,
  PRIMARY KEY (channel, seat)
);
`;

// The caller reserves inside the same transaction as its transport attempt.
// Finishing only updates the matching hold, so an early acknowledgement
// cannot be undone by a later transport result.
export function createNoticeHolds(db, channel) {
  return {
    reserve(seat, destination, nonce, startedAt, attemptMs) {
      const current = db.prepare(`
        SELECT 1 FROM beta_native_notice
        WHERE channel = ? AND seat = ? AND destination = ? AND expires_at > ?
      `).get(channel, seat, destination, startedAt);
      if (current) return false;
      db.prepare(`
        INSERT INTO beta_native_notice (channel, seat, destination, nonce, expires_at) VALUES (?, ?, ?, ?, ?)
        ON CONFLICT(channel, seat) DO UPDATE SET destination = excluded.destination,
          nonce = excluded.nonce, expires_at = excluded.expires_at
      `).run(channel, seat, destination, nonce, startedAt + attemptMs);
      return true;
    },
    finish(seat, nonce, expiresAt) {
      if (expiresAt === null) {
        db.prepare("DELETE FROM beta_native_notice WHERE channel = ? AND seat = ? AND nonce = ?")
          .run(channel, seat, nonce);
      } else {
        db.prepare("UPDATE beta_native_notice SET expires_at = ? WHERE channel = ? AND seat = ? AND nonce = ?")
          .run(expiresAt, channel, seat, nonce);
      }
    },
    acknowledge(seat, destination, nonce) {
      return db.prepare(`
        DELETE FROM beta_native_notice WHERE channel = ? AND seat = ? AND destination = ? AND nonce = ?
      `).run(channel, seat, destination, nonce).changes === 1;
    },
  };
}
