use serde::{Deserialize, Serialize};

use crate::{Folder, Item, List, Section, Timestamp};

/// Query string of `GET /api/state`.
#[derive(Debug, Default, Serialize, Deserialize)]
pub struct StateQuery {
    /// Also return items completed at or after this time. The server uses the last 24
    /// hours when this is left out.
    #[serde(skip_serializing_if = "Option::is_none")]
    pub include_completed_since: Option<Timestamp>,
}

/// Body of the `GET /api/state` response.
///
/// Holds every folder, list, and section, every open item, and items completed since the requested
/// time.
#[derive(Clone, Debug, PartialEq, Eq, Serialize, Deserialize)]
pub struct StateResponse {
    /// Older servers leave this out.
    #[serde(default)]
    pub folders: Vec<Folder>,
    pub lists: Vec<List>,
    pub sections: Vec<Section>,
    pub items: Vec<Item>,
    pub server_time: Timestamp,
}
