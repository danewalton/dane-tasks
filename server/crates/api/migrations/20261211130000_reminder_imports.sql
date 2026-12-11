-- Import history for Apple Reminders.
--
-- One row per reminder imported from an app installation. item_id is not a foreign key, so
-- the row stays after its task is deleted and the reminder is not imported again.
CREATE TABLE reminder_imports (
  installation_id TEXT NOT NULL,
  external_id     TEXT NOT NULL,
  item_id         TEXT NOT NULL,
  imported_at     TEXT NOT NULL,
  PRIMARY KEY (installation_id, external_id)
);
