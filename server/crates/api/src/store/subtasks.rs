use sqlx::{SqliteConnection, SqlitePool};

use dane_tasks_shared::{CreateSubtaskRequest, ItemId, Subtask, SubtaskId, UpdateSubtaskRequest};

use super::{Entity, StoreError, new_id, required_text};

const EMPTY_TITLE: &str = "subtask title must not be empty";

pub(crate) async fn list(pool: &SqlitePool, item: &ItemId) -> Result<Vec<Subtask>, StoreError> {
    // Both reads use one snapshot: a deleted task must not look like an empty checklist.
    let mut tx = pool.begin().await?;
    let exists: bool = sqlx::query_scalar("SELECT EXISTS(SELECT 1 FROM items WHERE id = ?)")
        .bind(item)
        .fetch_one(&mut *tx)
        .await?;
    if !exists {
        return Err(StoreError::NotFound(Entity::Item));
    }
    let subtasks = sqlx::query_as(
        "SELECT id, title, completed FROM subtasks WHERE item_id = ? ORDER BY sort_order",
    )
    .bind(item)
    .fetch_all(&mut *tx)
    .await?;
    tx.commit().await?;
    Ok(subtasks)
}

pub(crate) async fn create(
    pool: &SqlitePool,
    item: &ItemId,
    request: CreateSubtaskRequest,
) -> Result<Subtask, StoreError> {
    let title = required_text(&request.title, EMPTY_TITLE)?;
    // A single write statement reserves the next position, even for simultaneous appends.
    sqlx::query_as(
        "INSERT INTO subtasks (id, item_id, title, sort_order)
         SELECT ?, items.id, ?,
                (SELECT COALESCE(MAX(sort_order) + 1, 0) FROM subtasks WHERE item_id = items.id)
         FROM items WHERE items.id = ?
         RETURNING id, title, completed",
    )
    .bind(new_id::<SubtaskId>())
    .bind(title)
    .bind(item)
    .fetch_optional(pool)
    .await?
    .ok_or(StoreError::NotFound(Entity::Item))
}

pub(crate) async fn update(
    pool: &SqlitePool,
    item: &ItemId,
    id: &SubtaskId,
    request: UpdateSubtaskRequest,
) -> Result<Subtask, StoreError> {
    if request.title.is_none() && request.completed.is_none() {
        return Err(StoreError::Invalid(
            "send a subtask title or completed flag",
        ));
    }
    let title = request
        .title
        .as_deref()
        .map(|t| required_text(t, EMPTY_TITLE))
        .transpose()?;
    sqlx::query_as(
        "UPDATE subtasks SET title = COALESCE(?, title), completed = COALESCE(?, completed)
         WHERE item_id = ? AND id = ? RETURNING id, title, completed",
    )
    .bind(title)
    .bind(request.completed)
    .bind(item)
    .bind(id)
    .fetch_optional(pool)
    .await?
    .ok_or(StoreError::NotFound(Entity::Subtask))
}

pub(crate) async fn delete(
    pool: &SqlitePool,
    item: &ItemId,
    id: &SubtaskId,
) -> Result<(), StoreError> {
    let result = sqlx::query("DELETE FROM subtasks WHERE item_id = ? AND id = ?")
        .bind(item)
        .bind(id)
        .execute(pool)
        .await?;
    if result.rows_affected() == 0 {
        return Err(StoreError::NotFound(Entity::Subtask));
    }
    Ok(())
}

/// Copies the checklist inside the transaction that creates a recurring task's next occurrence.
pub(crate) async fn copy_for_occurrence(
    conn: &mut SqliteConnection,
    from: &ItemId,
    to: &ItemId,
) -> Result<(), sqlx::Error> {
    let rows: Vec<(String, i64)> = sqlx::query_as(
        "SELECT title, sort_order FROM subtasks WHERE item_id = ? ORDER BY sort_order",
    )
    .bind(from)
    .fetch_all(&mut *conn)
    .await?;
    for (title, position) in rows {
        sqlx::query("INSERT INTO subtasks (id, item_id, title, sort_order) VALUES (?, ?, ?, ?)")
            .bind(new_id::<SubtaskId>())
            .bind(to)
            .bind(title)
            .bind(position)
            .execute(&mut *conn)
            .await?;
    }
    Ok(())
}
