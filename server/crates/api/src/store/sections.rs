use sqlx::{SqliteConnection, SqlitePool};

use dane_tasks_shared::{
    CreateSectionRequest, INBOX_LIST_NAME, Section, SectionId, Timestamp, UpdateSectionRequest,
};

use super::{Entity, StoreError, conflict_if_duplicate, new_id, required_text};

const EMPTY_NAME: &str = "name must not be empty";
const DUPLICATE_NAME: &str = "this list already has a section with this name";

pub(crate) async fn all(conn: &mut SqliteConnection) -> Result<Vec<Section>, sqlx::Error> {
    sqlx::query_as("SELECT * FROM sections ORDER BY list_id, sort_order, created_at, id")
        .fetch_all(conn)
        .await
}

pub(crate) async fn create(
    pool: &SqlitePool,
    request: CreateSectionRequest,
) -> Result<Section, StoreError> {
    let name = required_text(&request.name, EMPTY_NAME)?;

    // The Inbox is one flat queue.
    let list_name: Option<String> = sqlx::query_scalar("SELECT name FROM lists WHERE id = ?")
        .bind(&request.list_id)
        .fetch_optional(pool)
        .await?;
    match list_name {
        None => return Err(StoreError::NotFound(Entity::List)),
        Some(list_name) if list_name == INBOX_LIST_NAME => {
            return Err(StoreError::Invalid("the Inbox list cannot have sections"));
        }
        Some(_) => {}
    }

    sqlx::query_as(
        "INSERT INTO sections (id, list_id, name, sort_order, created_at)
         VALUES (?, ?, ?, ?, ?)
         RETURNING *",
    )
    .bind(new_id::<SectionId>())
    .bind(&request.list_id)
    .bind(name)
    .bind(request.sort_order.unwrap_or(0))
    .bind(Timestamp::now())
    .fetch_one(pool)
    .await
    .map_err(|error| match error.as_database_error() {
        // The only foreign key is `list_id`, so this means the list does not exist.
        Some(database_error) if database_error.is_foreign_key_violation() => {
            StoreError::NotFound(Entity::List)
        }
        _ => conflict_if_duplicate(error, DUPLICATE_NAME),
    })
}

pub(crate) async fn update(
    pool: &SqlitePool,
    id: &SectionId,
    request: UpdateSectionRequest,
) -> Result<Section, StoreError> {
    let name = request
        .name
        .map(|name| required_text(&name, EMPTY_NAME))
        .transpose()?;

    sqlx::query_as(
        "UPDATE sections SET name = COALESCE(?, name), sort_order = COALESCE(?, sort_order)
         WHERE id = ?
         RETURNING *",
    )
    .bind(name)
    .bind(request.sort_order)
    .bind(id)
    .fetch_optional(pool)
    .await
    .map_err(|error| conflict_if_duplicate(error, DUPLICATE_NAME))?
    .ok_or(StoreError::NotFound(Entity::Section))
}

/// Deletes the section. SQLite sets `section_id` to NULL on its items, which stay in the list.
pub(crate) async fn delete(pool: &SqlitePool, id: &SectionId) -> Result<(), StoreError> {
    let result = sqlx::query("DELETE FROM sections WHERE id = ?")
        .bind(id)
        .execute(pool)
        .await?;

    if result.rows_affected() == 0 {
        return Err(StoreError::NotFound(Entity::Section));
    }
    Ok(())
}
