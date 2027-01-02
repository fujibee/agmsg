// Who a message is for. One definition for every reader that decides whether a
// decrypted message belongs to a member.
//
// The stored copy answers this in SQL (scripts/drivers/storage/sqlite.sh,
// storage_list_unread: team = X AND to_agent = Y). A reader that opens a
// sealed message in node has no row to ask. A decrypted projection carries no
// local team name (the team is the one whose server was asked), so the team
// half of the SQL test is the caller's request and the agent half is here.
// tests/test_message_address.bats keeps this and the SQL answering the same.
//
// Exact string equality, as in SQL: no case folding, no trimming, no
// broadcast name. A missing or non-string field is for nobody.

export function isForMember(projection, agent) {
  if (projection === null || typeof projection !== "object") return false;
  const toAgent = projection.to_agent;
  if (typeof toAgent !== "string" || typeof agent !== "string") return false;
  return toAgent === agent;
}
