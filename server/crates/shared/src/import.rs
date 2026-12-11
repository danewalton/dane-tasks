use serde::{Deserialize, Serialize};

use crate::{Item, Priority, Timestamp};

/// Most reminders accepted in one `POST /api/imports/reminders` request.
pub const MAX_REMINDERS_PER_IMPORT: usize = 100;

/// Body of `POST /api/imports/reminders`.
///
/// Every reminder becomes an open Inbox task unless the server has already recorded the same
/// `(installation_id, external_id)` pair, in which case it is skipped.
#[derive(Debug, Serialize, Deserialize)]
pub struct ImportRemindersRequest {
    /// Identifies the app installation that read the reminders.
    pub installation_id: String,

    /// At most [`MAX_REMINDERS_PER_IMPORT`] entries.
    pub reminders: Vec<ImportedReminder>,
}

/// One Apple reminder, already converted to dane-tasks fields by the client.
#[derive(Debug, Serialize, Deserialize)]
pub struct ImportedReminder {
    /// The Apple item ID (`calendarItemIdentifier` on iOS).
    pub external_id: String,

    pub title: String,

    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub notes: Option<String>,

    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub due_at: Option<Timestamp>,

    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub priority: Option<Priority>,
}

/// Body of the `POST /api/imports/reminders` response.
#[derive(Clone, Debug, PartialEq, Eq, Serialize, Deserialize)]
pub struct ImportRemindersResponse {
    /// Reminders that became new tasks in this request.
    pub imported: u32,

    /// Reminders already in the import history (or repeated earlier in this request).
    pub skipped: u32,

    /// The new tasks, in request order.
    pub items: Vec<Item>,
}
