-- List folders, and a single flat Inbox queue.
--
-- Back up the database before deploying this migration (see deploy/README.md).

-- One level of folders for custom lists. Folders and lists outside folders share one
-- top-level sort_order sequence. Lists inside a folder use their own sequence.
CREATE TABLE folders (
  id          TEXT PRIMARY KEY,
  name        TEXT NOT NULL UNIQUE,
  sort_order  INTEGER NOT NULL DEFAULT 0,
  created_at  TEXT NOT NULL
);

-- NULL means top level. The server removes lists from a folder before deleting it, so
-- ON DELETE SET NULL is only a safety net.
ALTER TABLE lists ADD COLUMN folder_id TEXT REFERENCES folders(id) ON DELETE SET NULL;

CREATE INDEX idx_lists_folder ON lists(folder_id, sort_order);

-- The Inbox becomes one queue with no sections. Every Inbox task, open or completed, stays
-- in the Inbox with its sort_order. Nothing happens on a new database, where the Inbox is
-- created after migrations run.
UPDATE items SET section_id = NULL
WHERE section_id IS NOT NULL
  AND list_id IN (SELECT id FROM lists WHERE name = 'Inbox');

DELETE FROM sections WHERE list_id IN (SELECT id FROM lists WHERE name = 'Inbox');
