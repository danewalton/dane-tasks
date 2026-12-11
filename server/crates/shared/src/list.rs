use serde::{Deserialize, Serialize};

use crate::{FolderId, ListId, Patch, Timestamp};

/// Name of the list the server creates on first start.
///
/// Capture falls back to this list, so the server refuses to delete or rename it.
pub const INBOX_LIST_NAME: &str = "Inbox";

/// A row of the `lists` table.
#[derive(Clone, Debug, PartialEq, Eq, Serialize, Deserialize)]
#[cfg_attr(feature = "sqlx", derive(sqlx::FromRow))]
pub struct List {
    pub id: ListId,
    pub name: String,
    pub color: Option<String>,
    pub icon: Option<String>,

    /// The folder holding this list, or `None` at the top level. Always `None` for the Inbox.
    /// Older servers leave the field out.
    #[serde(default)]
    pub folder_id: Option<FolderId>,

    /// Rank among top-level lists and folders, or among the lists of its folder.
    pub sort_order: i64,
    pub created_at: Timestamp,
}

/// Body of `POST /api/lists`.
#[derive(Debug, Serialize, Deserialize)]
pub struct CreateListRequest {
    pub name: String,

    #[serde(skip_serializing_if = "Option::is_none")]
    pub color: Option<String>,

    #[serde(skip_serializing_if = "Option::is_none")]
    pub icon: Option<String>,

    #[serde(skip_serializing_if = "Option::is_none")]
    pub folder_id: Option<FolderId>,

    #[serde(skip_serializing_if = "Option::is_none")]
    pub sort_order: Option<i64>,
}

/// Body of `PATCH /api/lists/:id`. Fields left out stay the same.
#[derive(Debug, Default, Serialize, Deserialize)]
pub struct UpdateListRequest {
    #[serde(skip_serializing_if = "Option::is_none")]
    pub name: Option<String>,

    #[serde(default, skip_serializing_if = "Patch::is_unchanged")]
    pub color: Patch<String>,

    #[serde(default, skip_serializing_if = "Patch::is_unchanged")]
    pub icon: Patch<String>,

    /// `null` moves the list to the top level.
    #[serde(default, skip_serializing_if = "Patch::is_unchanged")]
    pub folder_id: Patch<FolderId>,

    #[serde(skip_serializing_if = "Option::is_none")]
    pub sort_order: Option<i64>,
}
