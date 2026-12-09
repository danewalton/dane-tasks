//! Queries for the reminder scheduler.

use sqlx::SqlitePool;

use dane_tasks_shared::{ItemId, Priority, Timestamp};

/// An open item whose reminder time has passed and that has not been pushed yet.
#[derive(Clone, Debug, PartialEq, Eq, sqlx::FromRow)]
pub(crate) struct DueReminder {
    pub(crate) id: ItemId,
    pub(crate) title: String,
    pub(crate) notes: String,
    pub(crate) priority: Priority,

    /// The reminder time that is being sent. See [`mark_notified`].
    pub(crate) remind_at: Timestamp,

    /// Shown as the notification subtitle.
    pub(crate) list_name: String,
}

/// Returns up to `limit` due reminders at `now`, oldest reminder first.
///
/// The text comparison `remind_at <= ?` gives time order because every stored timestamp has
/// the same fixed-width UTC form.
pub(crate) async fn due(
    pool: &SqlitePool,
    now: Timestamp,
    limit: u32,
) -> Result<Vec<DueReminder>, sqlx::Error> {
    sqlx::query_as(
        "SELECT items.id, items.title, items.notes, items.priority, items.remind_at,
                lists.name AS list_name
         FROM items
         JOIN lists ON lists.id = items.list_id
         WHERE items.completed_at IS NULL
           AND items.notified_at IS NULL
           AND items.remind_at IS NOT NULL
           AND items.remind_at <= ?
         ORDER BY items.remind_at, items.id
         LIMIT ?",
    )
    .bind(now)
    .bind(limit)
    .fetch_all(pool)
    .await
}

/// Records that the reminder for `id` at `remind_at` was pushed.
///
/// Does nothing if the item changed while the push was being sent. For example, if the
/// user snoozed it from 09:00 to 10:00, `remind_at` no longer matches, so the 10:00
/// reminder is still sent. `updated_at` is left alone because the user did not change
/// the item.
///
/// Returns whether the item was marked.
pub(crate) async fn mark_notified(
    pool: &SqlitePool,
    id: &ItemId,
    remind_at: Timestamp,
    now: Timestamp,
) -> Result<bool, sqlx::Error> {
    let result = sqlx::query(
        "UPDATE items SET notified_at = ?
         WHERE id = ? AND notified_at IS NULL AND remind_at = ?",
    )
    .bind(now)
    .bind(id)
    .bind(remind_at)
    .execute(pool)
    .await?;

    Ok(result.rows_affected() > 0)
}
