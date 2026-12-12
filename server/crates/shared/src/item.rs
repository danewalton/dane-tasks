use serde::{Deserialize, Serialize};

use crate::{ItemId, ListId, Patch, SectionId, Timestamp};

/// A row of the `items` table.
#[derive(Clone, Debug, PartialEq, Eq, Serialize, Deserialize)]
#[cfg_attr(feature = "sqlx", derive(sqlx::FromRow))]
pub struct Item {
    pub id: ItemId,
    pub list_id: ListId,
    pub section_id: Option<SectionId>,
    pub title: String,
    pub notes: String,

    /// The text the item was captured from, if it came through `/api/capture`.
    pub raw_input: Option<String>,

    pub due_at: Option<Timestamp>,

    pub recurrence: Option<Recurrence>,

    /// When to send a push notification.
    pub remind_at: Option<Timestamp>,

    pub priority: Priority,
    pub sort_order: i64,

    /// `None` while the item is open.
    pub completed_at: Option<Timestamp>,

    /// When the reminder push was sent. Changing `remind_at` resets this to `None`.
    pub notified_at: Option<Timestamp>,

    pub created_at: Timestamp,
    pub updated_at: Timestamp,
}

/// Calendar cadence, evaluated in the time zone where the schedule was set.
#[derive(Clone, Copy, Debug, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "lowercase")]
#[cfg_attr(feature = "sqlx", derive(sqlx::Type), sqlx(rename_all = "lowercase"))]
pub enum Recurrence {
    Daily,
    Weekdays,
    Weekly,
    Monthly,
}

impl std::fmt::Display for Recurrence {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        f.write_str(match self {
            Self::Daily => "daily",
            Self::Weekdays => "weekdays",
            Self::Weekly => "weekly",
            Self::Monthly => "monthly",
        })
    }
}

/// Query string of `GET /api/items`.
#[derive(Debug, Serialize, Deserialize)]
pub struct SearchItemsQuery {
    pub q: String,
}

/// Matching open and recently completed items.
#[derive(Debug, Serialize, Deserialize)]
pub struct SearchItemsResponse {
    pub items: Vec<Item>,
}

/// How important an item is: 0 = none, 1 = low, 2 = medium, 3 = high.
#[derive(Clone, Copy, Debug, Default, PartialEq, Eq, PartialOrd, Ord, Serialize, Deserialize)]
#[serde(try_from = "u8", into = "u8")]
#[cfg_attr(feature = "sqlx", derive(sqlx::Type), sqlx(transparent))]
pub struct Priority(u8);

impl Priority {
    pub const NONE: Self = Self(0);
    pub const LOW: Self = Self(1);
    pub const MEDIUM: Self = Self(2);
    pub const HIGH: Self = Self(3);
}

impl TryFrom<u8> for Priority {
    type Error = InvalidPriority;

    fn try_from(value: u8) -> Result<Self, Self::Error> {
        if value <= Self::HIGH.0 {
            Ok(Self(value))
        } else {
            Err(InvalidPriority(value))
        }
    }
}

impl From<Priority> for u8 {
    fn from(priority: Priority) -> Self {
        priority.0
    }
}

/// A priority number above 3.
#[derive(Debug, thiserror::Error)]
#[error("priority must be between 0 and 3, got {0}")]
pub struct InvalidPriority(u8);

/// Body of `POST /api/items`.
#[derive(Debug, Serialize, Deserialize)]
pub struct CreateItemRequest {
    pub list_id: ListId,

    /// Must be a section of `list_id`.
    #[serde(skip_serializing_if = "Option::is_none")]
    pub section_id: Option<SectionId>,

    pub title: String,

    #[serde(skip_serializing_if = "Option::is_none")]
    pub notes: Option<String>,

    #[serde(skip_serializing_if = "Option::is_none")]
    pub due_at: Option<Timestamp>,

    #[serde(skip_serializing_if = "Option::is_none")]
    pub recurrence: Option<Recurrence>,

    #[serde(skip_serializing_if = "Option::is_none")]
    pub remind_at: Option<Timestamp>,

    #[serde(skip_serializing_if = "Option::is_none")]
    pub priority: Option<Priority>,
}

/// Body of `PATCH /api/items/:id`. Fields left out stay the same.
///
/// Moving an item to another `list_id` without a `section_id` clears its section, because
/// the old section belongs to the old list. Setting `completed_at` to `Patch::Clear` reopens
/// the item.
#[derive(Debug, Default, Serialize, Deserialize)]
pub struct UpdateItemRequest {
    #[serde(skip_serializing_if = "Option::is_none")]
    pub title: Option<String>,

    #[serde(skip_serializing_if = "Option::is_none")]
    pub notes: Option<String>,

    #[serde(skip_serializing_if = "Option::is_none")]
    pub list_id: Option<ListId>,

    #[serde(default, skip_serializing_if = "Patch::is_unchanged")]
    pub section_id: Patch<SectionId>,

    #[serde(default, skip_serializing_if = "Patch::is_unchanged")]
    pub due_at: Patch<Timestamp>,

    #[serde(default, skip_serializing_if = "Patch::is_unchanged")]
    pub recurrence: Patch<Recurrence>,

    #[serde(default, skip_serializing_if = "Patch::is_unchanged")]
    pub remind_at: Patch<Timestamp>,

    #[serde(skip_serializing_if = "Option::is_none")]
    pub priority: Option<Priority>,

    #[serde(skip_serializing_if = "Option::is_none")]
    pub sort_order: Option<i64>,

    #[serde(default, skip_serializing_if = "Patch::is_unchanged")]
    pub completed_at: Patch<Timestamp>,
}

/// Body of `POST /api/items/:id/snooze`. Set exactly one field.
#[derive(Debug, Default, Serialize, Deserialize)]
pub struct SnoozeRequest {
    /// Remind again this many minutes from now. Must be greater than 0.
    #[serde(skip_serializing_if = "Option::is_none")]
    pub minutes: Option<u32>,

    /// Remind again at this time.
    #[serde(skip_serializing_if = "Option::is_none")]
    pub until: Option<Timestamp>,
}

#[cfg(test)]
mod tests {
    use serde_json::json;

    use super::{Priority, UpdateItemRequest};
    use crate::{Patch, SectionId};

    #[test]
    fn priority_accepts_only_zero_to_three() {
        for value in 0..=3 {
            let priority: Priority = serde_json::from_value(json!(value))
                .unwrap_or_else(|error| panic!("priority {value} should parse: {error}"));
            assert_eq!(u8::from(priority), value);
        }

        let result = serde_json::from_value::<Priority>(json!(4));
        assert!(result.is_err(), "priority 4 parsed as {result:?}");
    }

    #[test]
    fn update_request_sends_only_changed_fields() {
        let request = UpdateItemRequest {
            title: Some("Call dentist".to_owned()),
            section_id: Patch::Clear,
            remind_at: Patch::Set(
                "2026-12-10T09:00:00-08:00"
                    .parse()
                    .expect("valid timestamp"),
            ),
            ..UpdateItemRequest::default()
        };

        let body = serde_json::to_value(&request).expect("request serializes");

        assert_eq!(
            body,
            json!({
                "title": "Call dentist",
                "section_id": null,
                "remind_at": "2026-12-10T17:00:00Z",
            })
        );

        let parsed: UpdateItemRequest = serde_json::from_value(body).expect("request parses");
        assert_eq!(parsed.section_id, Patch::<SectionId>::Clear);
        assert!(parsed.due_at.is_unchanged());
        assert!(parsed.list_id.is_none());
    }
}
