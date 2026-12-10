use chrono::TimeDelta;
use sqlx::{SqliteConnection, SqlitePool};

use dane_tasks_shared::{
    CreateItemRequest, Item, ItemId, ListId, Patch, Priority, SectionId, SnoozeRequest, Timestamp,
    UpdateItemRequest,
};

use super::{Entity, StoreError, begin_write, new_id, required_text};

const EMPTY_TITLE: &str = "title must not be empty";

/// Literal substring search, with the same completed window for every client.
pub(crate) async fn search(
    pool: &SqlitePool,
    query: &str,
    now: Timestamp,
) -> Result<Vec<Item>, StoreError> {
    let query = required_text(query, "q must not be empty")?;
    let since = now.checked_sub(TimeDelta::days(30)).unwrap_or(now);
    Ok(sqlx::query_as(
        "SELECT * FROM items
         WHERE (completed_at IS NULL OR completed_at >= ?)
           AND (instr(lower(title), lower(?)) > 0 OR instr(lower(notes), lower(?)) > 0)
         ORDER BY completed_at IS NOT NULL, list_id, sort_order, created_at, id",
    )
    .bind(since)
    .bind(&query)
    .bind(&query)
    .fetch_all(pool)
    .await?)
}

/// Counts each open task once, based only on its due time (not its reminder).
pub(crate) async fn due_count(pool: &SqlitePool, before: Timestamp) -> Result<u32, sqlx::Error> {
    sqlx::query_scalar(
        "SELECT COUNT(*) FROM items
         WHERE completed_at IS NULL AND due_at IS NOT NULL AND due_at < ?",
    )
    .bind(before)
    .fetch_one(pool)
    .await
}

/// A new item before it gets an id and timestamps.
///
/// Capture builds these from the LLM output and sets `raw_input` to the captured text.
#[derive(Debug)]
pub(crate) struct NewItem {
    pub(crate) list_id: ListId,
    pub(crate) section_id: Option<SectionId>,
    pub(crate) title: String,
    pub(crate) notes: String,
    pub(crate) raw_input: Option<String>,
    pub(crate) due_at: Option<Timestamp>,
    pub(crate) remind_at: Option<Timestamp>,
    pub(crate) priority: Priority,
}

impl From<CreateItemRequest> for NewItem {
    fn from(request: CreateItemRequest) -> Self {
        Self {
            list_id: request.list_id,
            section_id: request.section_id,
            title: request.title,
            notes: request.notes.unwrap_or_default(),
            raw_input: None,
            due_at: request.due_at,
            remind_at: request.remind_at,
            priority: request.priority.unwrap_or_default(),
        }
    }
}

/// Items that are still open, plus items completed at or after `completed_since`.
pub(crate) async fn open_and_completed_since(
    conn: &mut SqliteConnection,
    completed_since: Timestamp,
) -> Result<Vec<Item>, sqlx::Error> {
    sqlx::query_as(
        "SELECT * FROM items
         WHERE completed_at IS NULL OR completed_at >= ?
         ORDER BY list_id, sort_order, created_at, id",
    )
    .bind(completed_since)
    .fetch_all(conn)
    .await
}

/// Open items due before `before`, soonest first. Used for "due today or overdue".
pub(crate) async fn open_due_before(
    pool: &SqlitePool,
    before: Timestamp,
) -> Result<Vec<Item>, sqlx::Error> {
    sqlx::query_as(
        "SELECT * FROM items
         WHERE completed_at IS NULL AND due_at IS NOT NULL AND due_at < ?
         ORDER BY due_at, id",
    )
    .bind(before)
    .fetch_all(pool)
    .await
}

/// Open items in one list, oldest first.
pub(crate) async fn open_in_list(
    pool: &SqlitePool,
    list_id: &ListId,
) -> Result<Vec<Item>, sqlx::Error> {
    sqlx::query_as(
        "SELECT * FROM items
         WHERE completed_at IS NULL AND list_id = ?
         ORDER BY sort_order, created_at, id",
    )
    .bind(list_id)
    .fetch_all(pool)
    .await
}

pub(crate) async fn create(pool: &SqlitePool, item: NewItem) -> Result<Item, StoreError> {
    let mut tx = begin_write(pool).await?;
    let item = insert(&mut tx, item).await?;
    tx.commit().await?;
    Ok(item)
}

/// Inserts `item` using `conn`, which may be inside a transaction that adds several items.
pub(crate) async fn insert(conn: &mut SqliteConnection, item: NewItem) -> Result<Item, StoreError> {
    let title = required_text(&item.title, EMPTY_TITLE)?;
    check_placement(conn, &item.list_id, item.section_id.as_ref()).await?;
    let now = Timestamp::now();

    let item = sqlx::query_as(
        "INSERT INTO items (
             id, list_id, section_id, title, notes, raw_input, due_at, remind_at, priority,
             created_at, updated_at
         )
         VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
         RETURNING *",
    )
    .bind(new_id::<ItemId>())
    .bind(item.list_id)
    .bind(item.section_id)
    .bind(title)
    .bind(item.notes)
    .bind(item.raw_input)
    .bind(item.due_at)
    .bind(item.remind_at)
    .bind(item.priority)
    .bind(now)
    .bind(now)
    .fetch_one(conn)
    .await?;

    Ok(item)
}

/// Applies the fields set in `request`.
///
/// - Moving the item to another list without naming a section puts it in no section, because
///   its old section belongs to the old list.
/// - A new `remind_at` clears `notified_at`, so the scheduler sends the new reminder.
pub(crate) async fn update(
    pool: &SqlitePool,
    id: &ItemId,
    request: UpdateItemRequest,
) -> Result<Item, StoreError> {
    let title = request
        .title
        .map(|title| required_text(&title, EMPTY_TITLE))
        .transpose()?;

    let mut tx = begin_write(pool).await?;
    let current = find(&mut tx, id).await?;

    let placement_changed = request.list_id.is_some() || !request.section_id.is_unchanged();
    let list_changed = request
        .list_id
        .as_ref()
        .is_some_and(|list_id| *list_id != current.list_id);
    let section_id = match request.section_id {
        Patch::Unchanged if list_changed => None,
        patch => patch.apply(current.section_id),
    };
    let list_id = request.list_id.unwrap_or(current.list_id);
    if placement_changed {
        check_placement(&mut tx, &list_id, section_id.as_ref()).await?;
    }

    let remind_at = request.remind_at.apply(current.remind_at);
    let notified_at = if remind_at == current.remind_at {
        current.notified_at
    } else {
        None
    };

    let item = sqlx::query_as(
        "UPDATE items SET
             list_id = ?, section_id = ?, title = ?, notes = ?, due_at = ?, remind_at = ?,
             priority = ?, sort_order = ?, completed_at = ?, notified_at = ?, updated_at = ?
         WHERE id = ?
         RETURNING *",
    )
    .bind(list_id)
    .bind(section_id)
    .bind(title.unwrap_or(current.title))
    .bind(request.notes.unwrap_or(current.notes))
    .bind(request.due_at.apply(current.due_at))
    .bind(remind_at)
    .bind(request.priority.unwrap_or(current.priority))
    .bind(request.sort_order.unwrap_or(current.sort_order))
    .bind(request.completed_at.apply(current.completed_at))
    .bind(notified_at)
    .bind(Timestamp::now())
    .bind(id)
    .fetch_one(&mut *tx)
    .await?;

    tx.commit().await?;
    Ok(item)
}

/// Marks the item done now.
pub(crate) async fn complete(pool: &SqlitePool, id: &ItemId) -> Result<Item, StoreError> {
    let now = Timestamp::now();

    sqlx::query_as("UPDATE items SET completed_at = ?, updated_at = ? WHERE id = ? RETURNING *")
        .bind(now)
        .bind(now)
        .bind(id)
        .fetch_optional(pool)
        .await?
        .ok_or(StoreError::NotFound(Entity::Item))
}

/// Moves the reminder to a new time and clears `notified_at` so it fires again.
pub(crate) async fn snooze(
    pool: &SqlitePool,
    id: &ItemId,
    request: SnoozeRequest,
) -> Result<Item, StoreError> {
    let now = Timestamp::now();
    let remind_at = match (request.minutes, request.until) {
        (Some(0), None) => return Err(StoreError::Invalid("minutes must be greater than 0")),
        (Some(minutes), None) => TimeDelta::try_minutes(minutes.into())
            .and_then(|delta| now.checked_add(delta))
            .ok_or(StoreError::Invalid("minutes is too large"))?,
        (None, Some(until)) => until,
        _ => return Err(StoreError::Invalid("send exactly one of minutes or until")),
    };

    sqlx::query_as(
        "UPDATE items SET remind_at = ?, notified_at = NULL, updated_at = ?
         WHERE id = ?
         RETURNING *",
    )
    .bind(remind_at)
    .bind(now)
    .bind(id)
    .fetch_optional(pool)
    .await?
    .ok_or(StoreError::NotFound(Entity::Item))
}

pub(crate) async fn delete(pool: &SqlitePool, id: &ItemId) -> Result<(), StoreError> {
    let result = sqlx::query("DELETE FROM items WHERE id = ?")
        .bind(id)
        .execute(pool)
        .await?;

    if result.rows_affected() == 0 {
        return Err(StoreError::NotFound(Entity::Item));
    }
    Ok(())
}

/// Deletes the items that one capture created and returns how many were deleted.
///
/// `first` and `last` are the smallest and largest ids of that capture. ULIDs sort by time,
/// so the capture's items all fall in that range. To skip an item from another capture
/// that was created in the same few milliseconds, only items with the same `raw_input` as
/// `first` (or `last`, if `first` is gone) are deleted.
pub(crate) async fn delete_capture(
    pool: &SqlitePool,
    first: &ItemId,
    last: &ItemId,
) -> Result<u64, sqlx::Error> {
    let result = sqlx::query(
        "DELETE FROM items
         WHERE id BETWEEN ?1 AND ?2
           AND raw_input = (
               SELECT raw_input FROM items WHERE id IN (?1, ?2) AND raw_input IS NOT NULL
               LIMIT 1
           )",
    )
    .bind(first)
    .bind(last)
    .execute(pool)
    .await?;

    Ok(result.rows_affected())
}

async fn find(conn: &mut SqliteConnection, id: &ItemId) -> Result<Item, StoreError> {
    sqlx::query_as("SELECT * FROM items WHERE id = ?")
        .bind(id)
        .fetch_optional(conn)
        .await?
        .ok_or(StoreError::NotFound(Entity::Item))
}

/// Checks that the list exists and that the section, if any, belongs to it.
async fn check_placement(
    conn: &mut SqliteConnection,
    list_id: &ListId,
    section_id: Option<&SectionId>,
) -> Result<(), StoreError> {
    let list: Option<i64> = sqlx::query_scalar("SELECT 1 FROM lists WHERE id = ?")
        .bind(list_id)
        .fetch_optional(&mut *conn)
        .await?;
    if list.is_none() {
        return Err(StoreError::NotFound(Entity::List));
    }

    let Some(section_id) = section_id else {
        return Ok(());
    };
    let section_list: Option<ListId> =
        sqlx::query_scalar("SELECT list_id FROM sections WHERE id = ?")
            .bind(section_id)
            .fetch_optional(&mut *conn)
            .await?;

    match section_list {
        None => Err(StoreError::NotFound(Entity::Section)),
        Some(section_list) if section_list != *list_id => Err(StoreError::Invalid(
            "section_id belongs to a different list",
        )),
        Some(_) => Ok(()),
    }
}

#[cfg(test)]
mod tests {
    use super::{NewItem, create, search};
    use dane_tasks_shared::{ListId, Priority, Timestamp};

    #[tokio::test]
    async fn search_includes_exactly_the_completed_window_and_ignores_raw_input() {
        let directory = tempfile::tempdir().expect("temporary database directory");
        let db = crate::db::connect(&format!(
            "sqlite://{}?mode=rwc",
            directory.path().join("tasks.db").display()
        ))
        .await
        .expect("database");
        let list_id: ListId = sqlx::query_scalar("SELECT id FROM lists WHERE name = 'Inbox'")
            .fetch_one(&db)
            .await
            .expect("Inbox");
        let item = create(
            &db,
            NewItem {
                list_id,
                section_id: None,
                title: "Needle".into(),
                notes: String::new(),
                raw_input: Some("Only original input".into()),
                due_at: None,
                remind_at: None,
                priority: Priority::NONE,
            },
        )
        .await
        .expect("create item");
        let now: Timestamp = "2026-12-10T20:00:00Z".parse().expect("valid time");
        for (completed_at, expected) in [("2026-11-10T20:00:00Z", 1), ("2026-11-10T19:59:59Z", 0)] {
            sqlx::query("UPDATE items SET completed_at = ? WHERE id = ?")
                .bind(completed_at)
                .bind(&item.id)
                .execute(&db)
                .await
                .expect("set completion");
            assert_eq!(
                search(&db, "needle", now).await.expect("search").len(),
                expected
            );
        }
        sqlx::query("UPDATE items SET completed_at = NULL WHERE id = ?")
            .bind(&item.id)
            .execute(&db)
            .await
            .expect("reopen");
        assert!(
            search(&db, "original", now)
                .await
                .expect("search")
                .is_empty()
        );
    }
}
