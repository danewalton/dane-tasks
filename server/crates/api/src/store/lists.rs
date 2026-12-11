use sqlx::{SqliteConnection, SqlitePool};

use dane_tasks_shared::{
    CreateListRequest, FolderId, INBOX_LIST_NAME, List, ListId, Timestamp, UpdateListRequest,
};

use super::{Entity, StoreError, begin_write, conflict_if_duplicate, new_id, required_text};

const EMPTY_NAME: &str = "name must not be empty";
const DUPLICATE_NAME: &str = "a list with this name already exists";

pub(crate) async fn all(conn: &mut SqliteConnection) -> Result<Vec<List>, sqlx::Error> {
    sqlx::query_as("SELECT * FROM lists ORDER BY sort_order, created_at, id")
        .fetch_all(conn)
        .await
}

/// The Inbox list, found by name. Capture puts items here when no other list matches.
pub(crate) async fn inbox(conn: &mut SqliteConnection) -> Result<List, StoreError> {
    sqlx::query_as("SELECT * FROM lists WHERE name = ?")
        .bind(INBOX_LIST_NAME)
        .fetch_optional(conn)
        .await?
        .ok_or(StoreError::NotFound(Entity::List))
}

pub(crate) async fn create(
    pool: &SqlitePool,
    request: CreateListRequest,
) -> Result<List, StoreError> {
    let name = required_text(&request.name, EMPTY_NAME)?;

    let mut tx = begin_write(pool).await?;
    if let Some(folder_id) = &request.folder_id {
        check_folder(&mut tx, folder_id).await?;
    }

    let list = sqlx::query_as(
        "INSERT INTO lists (id, name, color, icon, folder_id, sort_order, created_at)
         VALUES (?, ?, ?, ?, ?, ?, ?)
         RETURNING *",
    )
    .bind(new_id::<ListId>())
    .bind(name)
    .bind(request.color)
    .bind(request.icon)
    .bind(request.folder_id)
    .bind(request.sort_order.unwrap_or(0))
    .bind(Timestamp::now())
    .fetch_one(&mut *tx)
    .await
    .map_err(|error| conflict_if_duplicate(error, DUPLICATE_NAME))?;

    tx.commit().await?;
    Ok(list)
}

/// Applies the fields set in `request`.
///
/// Capture files items into the Inbox by name, so the Inbox cannot be renamed. The Inbox is
/// pinned in every client, so it cannot be put in a folder.
pub(crate) async fn update(
    pool: &SqlitePool,
    id: &ListId,
    request: UpdateListRequest,
) -> Result<List, StoreError> {
    let new_name = request
        .name
        .map(|name| required_text(&name, EMPTY_NAME))
        .transpose()?;

    let mut tx = begin_write(pool).await?;
    let current = find(&mut tx, id).await?;

    let is_inbox = current.name == INBOX_LIST_NAME;
    let name = match new_name {
        Some(name) if is_inbox && name != current.name => {
            return Err(StoreError::Invalid("the Inbox list cannot be renamed"));
        }
        Some(name) => name,
        None => current.name,
    };

    let folder_id = request.folder_id.apply(current.folder_id);
    if let Some(folder_id) = &folder_id {
        if is_inbox {
            return Err(StoreError::Invalid(
                "the Inbox list cannot be put in a folder",
            ));
        }
        check_folder(&mut tx, folder_id).await?;
    }

    let list = sqlx::query_as(
        "UPDATE lists SET name = ?, color = ?, icon = ?, folder_id = ?, sort_order = ?
         WHERE id = ?
         RETURNING *",
    )
    .bind(name)
    .bind(request.color.apply(current.color))
    .bind(request.icon.apply(current.icon))
    .bind(folder_id)
    .bind(request.sort_order.unwrap_or(current.sort_order))
    .bind(id)
    .fetch_one(&mut *tx)
    .await
    .map_err(|error| conflict_if_duplicate(error, DUPLICATE_NAME))?;

    tx.commit().await?;
    Ok(list)
}

/// Deletes the list. Its sections and items are deleted with it.
pub(crate) async fn delete(pool: &SqlitePool, id: &ListId) -> Result<(), StoreError> {
    let mut tx = begin_write(pool).await?;

    if find(&mut tx, id).await?.name == INBOX_LIST_NAME {
        return Err(StoreError::Invalid("the Inbox list cannot be deleted"));
    }

    sqlx::query("DELETE FROM lists WHERE id = ?")
        .bind(id)
        .execute(&mut *tx)
        .await?;

    tx.commit().await?;
    Ok(())
}

/// Adds the Inbox list unless it already exists. Runs at every startup.
pub(crate) async fn seed_inbox(pool: &SqlitePool) -> Result<(), sqlx::Error> {
    sqlx::query(
        "INSERT INTO lists (id, name, sort_order, created_at)
         VALUES (?, ?, 0, ?)
         ON CONFLICT (name) DO NOTHING",
    )
    .bind(new_id::<ListId>())
    .bind(INBOX_LIST_NAME)
    .bind(Timestamp::now())
    .execute(pool)
    .await?;

    Ok(())
}

async fn find(conn: &mut SqliteConnection, id: &ListId) -> Result<List, StoreError> {
    sqlx::query_as("SELECT * FROM lists WHERE id = ?")
        .bind(id)
        .fetch_optional(conn)
        .await?
        .ok_or(StoreError::NotFound(Entity::List))
}

async fn check_folder(conn: &mut SqliteConnection, id: &FolderId) -> Result<(), StoreError> {
    super::folders::exists(conn, id)
        .await?
        .ok_or(StoreError::NotFound(Entity::Folder))
}
