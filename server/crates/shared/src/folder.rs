use serde::{Deserialize, Serialize};

use crate::{FolderId, Timestamp};

/// A row of the `folders` table.
///
/// Folders group custom lists one level deep. A folder and the lists outside folders share
/// one top-level `sort_order` sequence; lists inside a folder use their own sequence.
#[derive(Clone, Debug, PartialEq, Eq, Serialize, Deserialize)]
#[cfg_attr(feature = "sqlx", derive(sqlx::FromRow))]
pub struct Folder {
    pub id: FolderId,
    pub name: String,
    pub sort_order: i64,
    pub created_at: Timestamp,
}

/// Body of `POST /api/folders`.
#[derive(Debug, Serialize, Deserialize)]
pub struct CreateFolderRequest {
    pub name: String,

    #[serde(skip_serializing_if = "Option::is_none")]
    pub sort_order: Option<i64>,
}

/// Body of `PATCH /api/folders/:id`. Fields left out stay the same.
#[derive(Debug, Default, Serialize, Deserialize)]
pub struct UpdateFolderRequest {
    #[serde(skip_serializing_if = "Option::is_none")]
    pub name: Option<String>,

    #[serde(skip_serializing_if = "Option::is_none")]
    pub sort_order: Option<i64>,
}
