use sqlx::{SqliteConnection, SqlitePool};

use dane_tasks_shared::{
    CreateFolderRequest, Folder, FolderId, INBOX_LIST_NAME, ListId, Timestamp, UpdateFolderRequest,
};

use super::{Entity, StoreError, begin_write, conflict_if_duplicate, new_id, required_text};

const EMPTY_NAME: &str = "name must not be empty";
const DUPLICATE_NAME: &str = "a folder with this name already exists";

pub(crate) async fn all(conn: &mut SqliteConnection) -> Result<Vec<Folder>, sqlx::Error> {
    sqlx::query_as("SELECT * FROM folders ORDER BY sort_order, created_at, id")
        .fetch_all(conn)
        .await
}

pub(crate) async fn create(
    pool: &SqlitePool,
    request: CreateFolderRequest,
) -> Result<Folder, StoreError> {
    let name = required_text(&request.name, EMPTY_NAME)?;

    sqlx::query_as(
        "INSERT INTO folders (id, name, sort_order, created_at)
         VALUES (?, ?, ?, ?)
         RETURNING *",
    )
    .bind(new_id::<FolderId>())
    .bind(name)
    .bind(request.sort_order.unwrap_or(0))
    .bind(Timestamp::now())
    .fetch_one(pool)
    .await
    .map_err(|error| conflict_if_duplicate(error, DUPLICATE_NAME))
}

pub(crate) async fn update(
    pool: &SqlitePool,
    id: &FolderId,
    request: UpdateFolderRequest,
) -> Result<Folder, StoreError> {
    let name = request
        .name
        .map(|name| required_text(&name, EMPTY_NAME))
        .transpose()?;

    sqlx::query_as(
        "UPDATE folders SET name = COALESCE(?, name), sort_order = COALESCE(?, sort_order)
         WHERE id = ?
         RETURNING *",
    )
    .bind(name)
    .bind(request.sort_order)
    .bind(id)
    .fetch_optional(pool)
    .await
    .map_err(|error| conflict_if_duplicate(error, DUPLICATE_NAME))?
    .ok_or(StoreError::NotFound(Entity::Folder))
}

/// One entry of the top-level order: a folder or a list outside folders.
enum TopLevel {
    Folder(FolderId),
    List(ListId),
}

/// Deletes the folder and keeps its lists.
///
/// The folder's lists take its place in the top-level order, in their order inside the
/// folder. All top-level entries are then ranked `index - count`, the same negative ranks
/// that clients use when they reorder, so the order is saved exactly.
pub(crate) async fn delete(pool: &SqlitePool, id: &FolderId) -> Result<(), StoreError> {
    let mut tx = begin_write(pool).await?;

    if exists(&mut tx, id).await?.is_none() {
        return Err(StoreError::NotFound(Entity::Folder));
    }

    let members: Vec<ListId> = sqlx::query_scalar(
        "SELECT id FROM lists WHERE folder_id = ? ORDER BY sort_order, created_at, id",
    )
    .bind(id)
    .fetch_all(&mut *tx)
    .await?;

    let rows: Vec<(String, bool, i64, Timestamp)> = sqlx::query_as(
        "SELECT id, 1 AS is_folder, sort_order, created_at FROM folders
         UNION ALL
         SELECT id, 0, sort_order, created_at FROM lists
         WHERE folder_id IS NULL AND name <> ?
         ORDER BY 3, 4, 1",
    )
    .bind(INBOX_LIST_NAME)
    .fetch_all(&mut *tx)
    .await?;

    let mut order = Vec::with_capacity(rows.len() + members.len());
    for (row_id, is_folder, _, _) in rows {
        if !is_folder {
            order.push(TopLevel::List(row_id.into()));
        } else if row_id == id.as_str() {
            order.extend(members.iter().cloned().map(TopLevel::List));
        } else {
            order.push(TopLevel::Folder(row_id.into()));
        }
    }

    let count = i64::try_from(order.len()).unwrap_or(i64::MAX);
    for (index, entry) in (0_i64..).zip(order) {
        let rank = index - count;
        match entry {
            TopLevel::Folder(folder_id) => {
                sqlx::query("UPDATE folders SET sort_order = ? WHERE id = ?")
                    .bind(rank)
                    .bind(folder_id)
                    .execute(&mut *tx)
                    .await?;
            }
            TopLevel::List(list_id) => {
                sqlx::query("UPDATE lists SET folder_id = NULL, sort_order = ? WHERE id = ?")
                    .bind(rank)
                    .bind(list_id)
                    .execute(&mut *tx)
                    .await?;
            }
        }
    }

    sqlx::query("DELETE FROM folders WHERE id = ?")
        .bind(id)
        .execute(&mut *tx)
        .await?;

    tx.commit().await?;
    Ok(())
}

/// Returns `Some(())` when the folder exists.
pub(crate) async fn exists(
    conn: &mut SqliteConnection,
    id: &FolderId,
) -> Result<Option<()>, sqlx::Error> {
    let found: Option<i64> = sqlx::query_scalar("SELECT 1 FROM folders WHERE id = ?")
        .bind(id)
        .fetch_optional(conn)
        .await?;
    Ok(found.map(|_| ()))
}
