-- Initial schema from docs/architecture.md.
--
-- The connection settings in src/db.rs turn on WAL and foreign keys. They are not set here
-- because each migration runs inside a transaction, and SQLite cannot switch to WAL there.
--
-- Every timestamp column holds UTC text in the form YYYY-MM-DDTHH:MM:SSZ, so text order
-- is time order.

CREATE TABLE lists (
  id          TEXT PRIMARY KEY,
  name        TEXT NOT NULL UNIQUE,
  color       TEXT,
  icon        TEXT,
  sort_order  INTEGER NOT NULL DEFAULT 0,
  created_at  TEXT NOT NULL
);

CREATE TABLE sections (
  id          TEXT PRIMARY KEY,
  list_id     TEXT NOT NULL REFERENCES lists(id) ON DELETE CASCADE,
  name        TEXT NOT NULL,
  sort_order  INTEGER NOT NULL DEFAULT 0,
  created_at  TEXT NOT NULL,
  UNIQUE(list_id, name)
);

CREATE TABLE items (
  id           TEXT PRIMARY KEY,
  list_id      TEXT NOT NULL REFERENCES lists(id) ON DELETE CASCADE,
  section_id   TEXT REFERENCES sections(id) ON DELETE SET NULL,
  title        TEXT NOT NULL,
  notes        TEXT NOT NULL DEFAULT '',
  raw_input    TEXT,
  due_at       TEXT,
  remind_at    TEXT,
  priority     INTEGER NOT NULL DEFAULT 0,
  sort_order   INTEGER NOT NULL DEFAULT 0,
  completed_at TEXT,
  notified_at  TEXT,
  created_at   TEXT NOT NULL,
  updated_at   TEXT NOT NULL
);

CREATE TABLE device_tokens (
  token        TEXT PRIMARY KEY,
  environment  TEXT NOT NULL CHECK (environment IN ('sandbox', 'production')),
  updated_at   TEXT NOT NULL
);

CREATE INDEX idx_items_list_section ON items(list_id, section_id, sort_order);
CREATE INDEX idx_items_due_notify ON items(remind_at)
  WHERE completed_at IS NULL AND notified_at IS NULL AND remind_at IS NOT NULL;
