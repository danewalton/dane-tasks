use serde::{Deserialize, Serialize};

use crate::{Item, ListId, Priority, Recurrence, SectionId, Timestamp};

/// Body of `POST /api/capture`.
#[derive(Debug, Serialize, Deserialize)]
pub struct CaptureRequest {
    /// Free-form text that may describe one or more items.
    pub text: String,

    /// IANA time zone used to read relative dates such as "thu 2pm". The server uses
    /// `DEFAULT_TIMEZONE` when this is left out.
    #[serde(skip_serializing_if = "Option::is_none")]
    pub timezone: Option<String>,

    /// Where the text came from, such as `"cli"`. Used only for logs.
    #[serde(skip_serializing_if = "Option::is_none")]
    pub source: Option<String>,

    /// Validated items returned by `/api/capture/preview`, after the user has reviewed them.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub preview_items: Option<Vec<CapturePreviewItem>>,
}

/// One parsed capture item that can be reviewed and then saved.
#[derive(Clone, Debug, PartialEq, Eq, Serialize, Deserialize)]
pub struct CapturePreviewItem {
    pub list_id: ListId,
    pub section_id: Option<SectionId>,
    pub title: String,
    pub notes: String,
    pub due_at: Option<Timestamp>,
    pub remind_at: Option<Timestamp>,
    pub recurrence: Option<Recurrence>,
    pub priority: Priority,
}

/// Body of `POST /api/capture/preview`.
#[derive(Clone, Debug, PartialEq, Eq, Serialize, Deserialize)]
pub struct CapturePreviewResponse {
    pub items: Vec<CapturePreviewItem>,

    /// Set when parsing failed and a fallback Inbox item was prepared.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub warning: Option<String>,
}

/// Body of the `POST /api/capture` response.
#[derive(Clone, Debug, PartialEq, Eq, Serialize, Deserialize)]
pub struct CaptureResponse {
    pub items: Vec<Item>,

    /// Set when parsing failed and the text was saved as one `Inbox` item instead.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub warning: Option<String>,
}
