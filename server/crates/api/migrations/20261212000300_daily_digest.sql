-- One high-water mark per destination. Claim before network I/O so an ambiguous send
-- cannot be duplicated by another scheduler or by restarting the server.
CREATE TABLE daily_digest_markers (
  recipient  TEXT PRIMARY KEY NOT NULL,
  local_date TEXT NOT NULL
);
