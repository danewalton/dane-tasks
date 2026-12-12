use chrono::{DateTime, TimeDelta, Utc};
use chrono_tz::Tz;
use sqlx::{SqliteConnection, SqlitePool};

use dane_tasks_shared::{
    CreateItemRequest, Item, ItemId, ListId, Patch, Priority, Recurrence, SectionId, SnoozeRequest,
    Timestamp, UpdateItemRequest,
};

use super::{Entity, StoreError, begin_write, new_id, required_text};
use crate::recurrence::{MORNING, first_due, next_due};

const EMPTY_TITLE: &str = "title must not be empty";
const OUT_OF_RANGE: StoreError =
    StoreError::Invalid("recurrence is outside the supported date range");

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
    pub(crate) recurrence: Option<(Recurrence, Tz)>,
    pub(crate) remind_at: Option<Timestamp>,
    pub(crate) priority: Priority,
}

impl NewItem {
    pub(crate) fn from_request(request: CreateItemRequest, timezone: Tz) -> Self {
        Self {
            list_id: request.list_id,
            section_id: request.section_id,
            title: request.title,
            notes: request.notes.unwrap_or_default(),
            raw_input: None,
            due_at: request.due_at,
            recurrence: request.recurrence.map(|rule| (rule, timezone)),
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
    let schedule = Schedule::new(item.recurrence, item.due_at, item.remind_at, now)?;
    let due_at = item.due_at.or(schedule.anchor);

    let item = sqlx::query_as(
        "INSERT INTO items (
             id, list_id, section_id, title, notes, raw_input, due_at, remind_at, priority,
             created_at, updated_at, recurrence, recurrence_timezone, recurrence_anchor, recurrence_reminder_offset
         )
         VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
         RETURNING *",
    )
    .bind(new_id::<ItemId>())
    .bind(item.list_id)
    .bind(item.section_id)
    .bind(title)
    .bind(item.notes)
    .bind(item.raw_input)
    .bind(due_at)
    .bind(item.remind_at)
    .bind(item.priority)
    .bind(now)
    .bind(now)
    .bind(item.recurrence.map(|(rule, _)| rule))
    .bind(schedule.timezone)
    .bind(schedule.anchor)
    .bind(schedule.reminder_offset)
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
    default_timezone: Tz,
) -> Result<Item, StoreError> {
    let title = request
        .title
        .map(|title| required_text(&title, EMPTY_TITLE))
        .transpose()?;

    let mut tx = begin_write(pool).await?;
    let StoredItem {
        item: current,
        mut schedule,
    } = find(&mut tx, id).await?;
    let now = Timestamp::now();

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

    let reminder_edited = !request.remind_at.is_unchanged();
    let remind_at = request.remind_at.apply(current.remind_at);
    let rule = request.recurrence.apply(current.recurrence);
    let mut due_at = request.due_at.apply(current.due_at);
    if rule != current.recurrence || due_at != current.due_at {
        let timezone = schedule.zone()?.unwrap_or(default_timezone);
        let new_schedule =
            Schedule::new(rule.map(|rule| (rule, timezone)), due_at, remind_at, now)?;
        schedule.timezone = new_schedule.timezone;
        schedule.anchor = new_schedule.anchor;
        due_at = due_at.or(schedule.anchor);
        if rule.is_none() || current.recurrence.is_none() || reminder_edited {
            schedule.reminder_offset = new_schedule.reminder_offset;
        }
    } else if rule.is_some() && reminder_edited {
        schedule.reminder_offset = reminder_offset(due_at, remind_at);
    }
    let notified_at = if remind_at == current.remind_at {
        current.notified_at
    } else {
        None
    };

    let item = sqlx::query_as(
        "UPDATE items SET
             list_id = ?, section_id = ?, title = ?, notes = ?, due_at = ?, remind_at = ?,
             priority = ?, sort_order = ?, completed_at = ?, notified_at = ?, updated_at = ?,
             recurrence = ?, recurrence_timezone = ?, recurrence_anchor = ?, recurrence_reminder_offset = ?
         WHERE id = ?
         RETURNING *",
    )
    .bind(list_id)
    .bind(section_id)
    .bind(title.unwrap_or(current.title))
    .bind(request.notes.unwrap_or(current.notes))
    .bind(due_at)
    .bind(remind_at)
    .bind(request.priority.unwrap_or(current.priority))
    .bind(request.sort_order.unwrap_or(current.sort_order))
    .bind(request.completed_at.apply(current.completed_at))
    .bind(notified_at)
    .bind(now)
    .bind(rule)
    .bind(&schedule.timezone)
    .bind(schedule.anchor)
    .bind(schedule.reminder_offset)
    .bind(id)
    .fetch_one(&mut *tx)
    .await?;

    if current.completed_at.is_none() {
        advance(&mut tx, &item, &schedule, now).await?;
    }
    tx.commit().await?;
    Ok(item)
}

/// Marks the item done now.
pub(crate) async fn complete(pool: &SqlitePool, id: &ItemId) -> Result<Item, StoreError> {
    let mut tx = begin_write(pool).await?;
    let stored = find(&mut tx, id).await?;
    if stored.item.completed_at.is_some() {
        tx.commit().await?;
        return Ok(stored.item);
    }
    let now = Timestamp::now();
    let item = sqlx::query_as(
        "UPDATE items SET completed_at = ?, updated_at = ? WHERE id = ? RETURNING *",
    )
    .bind(now)
    .bind(now)
    .bind(id)
    .fetch_one(&mut *tx)
    .await?;
    advance(&mut tx, &item, &stored.schedule, now).await?;
    tx.commit().await?;
    Ok(item)
}

#[derive(sqlx::FromRow)]
struct StoredItem {
    #[sqlx(flatten)]
    item: Item,
    #[sqlx(flatten)]
    schedule: Schedule,
}

#[derive(Default, sqlx::FromRow)]
struct Schedule {
    #[sqlx(rename = "recurrence_timezone")]
    timezone: Option<String>,
    #[sqlx(rename = "recurrence_anchor")]
    anchor: Option<Timestamp>,
    #[sqlx(rename = "recurrence_reminder_offset")]
    reminder_offset: Option<i64>,
    #[sqlx(rename = "recurrence_advanced")]
    advanced: bool,
}

impl Schedule {
    fn new(
        recurrence: Option<(Recurrence, Tz)>,
        due: Option<Timestamp>,
        reminder: Option<Timestamp>,
        now: Timestamp,
    ) -> Result<Self, StoreError> {
        let Some((rule, timezone)) = recurrence else {
            return Ok(Self::default());
        };
        let anchor = due
            .or(reminder)
            .or_else(|| {
                first_due(
                    rule,
                    None,
                    MORNING,
                    DateTime::<Utc>::from(now).with_timezone(&timezone),
                )
            })
            .ok_or(OUT_OF_RANGE)?;
        Ok(Self {
            timezone: Some(timezone.name().to_owned()),
            anchor: Some(anchor),
            reminder_offset: reminder_offset(Some(anchor), reminder),
            advanced: false,
        })
    }

    fn zone(&self) -> Result<Option<Tz>, sqlx::Error> {
        self.timezone
            .as_deref()
            .map(str::parse::<Tz>)
            .transpose()
            .map_err(|error| sqlx::Error::Decode(Box::new(error)))
    }
}

fn reminder_offset(due: Option<Timestamp>, reminder: Option<Timestamp>) -> Option<i64> {
    Some((DateTime::<Utc>::from(reminder?) - DateTime::<Utc>::from(due?)).num_seconds())
}

/// Caller holds the write lock. The completion, successor and its checklist commit together.
async fn advance(
    conn: &mut SqliteConnection,
    item: &Item,
    schedule: &Schedule,
    now: Timestamp,
) -> Result<(), StoreError> {
    let (Some(rule), Some(completed_at)) = (item.recurrence, item.completed_at) else {
        return Ok(());
    };
    if schedule.advanced {
        return Ok(());
    }
    let (Some(anchor), Some(timezone), Some(due)) =
        (schedule.anchor, schedule.zone()?, item.due_at)
    else {
        return Err(StoreError::Invalid(
            "recurring item is missing its schedule",
        ));
    };
    let next =
        next_due(rule, timezone, anchor, due.max(now).max(completed_at)).ok_or(OUT_OF_RANGE)?;
    let reminder = schedule
        .reminder_offset
        .map(|seconds| {
            TimeDelta::try_seconds(seconds)
                .and_then(|offset| next.checked_add(offset))
                .ok_or(OUT_OF_RANGE)
        })
        .transpose()?;
    let id = new_id::<ItemId>();
    sqlx::query(
        "INSERT INTO items
             (id, list_id, section_id, title, notes, raw_input, due_at, remind_at, priority, sort_order,
              recurrence, recurrence_timezone, recurrence_anchor, recurrence_reminder_offset, created_at, updated_at)
         SELECT ?, list_id, section_id, title, notes, raw_input, ?, ?, priority, sort_order,
                recurrence, recurrence_timezone, recurrence_anchor, recurrence_reminder_offset, ?, ?
         FROM items WHERE id = ?",
    )
    .bind(&id)
    .bind(next)
    .bind(reminder)
    .bind(now)
    .bind(now)
    .bind(&item.id)
    .execute(&mut *conn)
    .await?;
    super::subtasks::copy_for_occurrence(conn, &item.id, &id).await?;
    sqlx::query("UPDATE items SET recurrence_advanced = 1 WHERE id = ?")
        .bind(&item.id)
        .execute(conn)
        .await?;
    Ok(())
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

async fn find(conn: &mut SqliteConnection, id: &ItemId) -> Result<StoredItem, StoreError> {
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
                recurrence: None,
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
