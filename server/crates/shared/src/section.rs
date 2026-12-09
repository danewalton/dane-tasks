use serde::{Deserialize, Serialize};

use crate::{ListId, SectionId, Timestamp};

/// A row of the `sections` table.
#[derive(Clone, Debug, PartialEq, Eq, Serialize, Deserialize)]
#[cfg_attr(feature = "sqlx", derive(sqlx::FromRow))]
pub struct Section {
    pub id: SectionId,
    pub list_id: ListId,
    pub name: String,
    pub sort_order: i64,
    pub created_at: Timestamp,
}

/// Body of `POST /api/sections`.
#[derive(Debug, Serialize, Deserialize)]
pub struct CreateSectionRequest {
    pub list_id: ListId,
    pub name: String,

    #[serde(skip_serializing_if = "Option::is_none")]
    pub sort_order: Option<i64>,
}

/// Body of `PATCH /api/sections/:id`. Fields left out stay the same.
#[derive(Debug, Default, Serialize, Deserialize)]
pub struct UpdateSectionRequest {
    #[serde(skip_serializing_if = "Option::is_none")]
    pub name: Option<String>,

    #[serde(skip_serializing_if = "Option::is_none")]
    pub sort_order: Option<i64>,
}
