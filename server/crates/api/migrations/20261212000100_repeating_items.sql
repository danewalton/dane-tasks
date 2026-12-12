ALTER TABLE items ADD COLUMN recurrence TEXT
  CHECK (recurrence IN ('daily', 'weekdays', 'weekly', 'monthly'));
ALTER TABLE items ADD COLUMN recurrence_timezone TEXT;
-- Preserve the original calendar day and clock even across a short month or DST gap.
ALTER TABLE items ADD COLUMN recurrence_anchor TEXT;
-- Seconds from due to reminder. Snooze changes only the current occurrence.
ALTER TABLE items ADD COLUMN recurrence_reminder_offset INTEGER;
-- Stays set across reopen, including if the successor is later edited or deleted.
ALTER TABLE items ADD COLUMN recurrence_advanced INTEGER NOT NULL DEFAULT 0;
