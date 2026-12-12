//! Database reads and writes for folders, lists, sections, items, and device tokens.
//!
//! HTTP handlers, capture, and the reminder scheduler all go through these functions, so the
//! rules in `docs/architecture.md` (such as "the Inbox cannot be deleted") hold no matter
//! which path changes the data.

use std::fmt;

use sqlx::{Sqlite, SqlitePool, Transaction};
use ulid::Ulid;

pub(crate) mod devices;
pub(crate) mod folders;
pub(crate) mod imports;
pub(crate) mod items;
pub(crate) mod lists;
pub(crate) mod reminders;
pub(crate) mod sections;
pub(crate) mod subtasks;

/// A store call that could not complete.
#[derive(Debug, thiserror::Error)]
pub(crate) enum StoreError {
    #[error("{0} not found")]
    NotFound(Entity),

    /// The request breaks a rule, for example an empty title.
    #[error("{0}")]
    Invalid(&'static str),

    /// The request would create a duplicate, for example a second list with the same name.
    #[error("{0}")]
    Conflict(&'static str),

    #[error("database error")]
    Database(#[from] sqlx::Error),
}

/// The kind of record that was not found.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub(crate) enum Entity {
    Folder,
    List,
    Section,
    Item,
    Subtask,
}

impl fmt::Display for Entity {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        f.write_str(match self {
            Self::Folder => "Folder",
            Self::List => "List",
            Self::Section => "Section",
            Self::Item => "Item",
            Self::Subtask => "Subtask",
        })
    }
}

/// Starts a transaction that will write.
///
/// `BEGIN IMMEDIATE` takes the write lock at the start. With a plain `BEGIN`, a transaction
/// that reads first and then writes fails at once with `SQLITE_BUSY` if another connection
/// wrote in between, instead of waiting for the busy timeout.
pub(crate) async fn begin_write(
    pool: &SqlitePool,
) -> Result<Transaction<'static, Sqlite>, sqlx::Error> {
    pool.begin_with("BEGIN IMMEDIATE").await
}

/// Returns a new ULID string id. ULIDs sort by creation time.
pub(crate) fn new_id<T: From<String>>() -> T {
    Ulid::generate().to_string().into()
}

/// Trims `value` and rejects it with `message` if nothing is left.
pub(crate) fn required_text(value: &str, message: &'static str) -> Result<String, StoreError> {
    let value = value.trim();
    if value.is_empty() {
        return Err(StoreError::Invalid(message));
    }
    Ok(value.to_owned())
}

/// Turns a unique-constraint failure into [`StoreError::Conflict`] with `message`.
pub(crate) fn conflict_if_duplicate(error: sqlx::Error, message: &'static str) -> StoreError {
    match error.as_database_error() {
        Some(database_error) if database_error.is_unique_violation() => {
            StoreError::Conflict(message)
        }
        _ => StoreError::Database(error),
    }
}
