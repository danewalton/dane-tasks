use serde::{Deserialize, Serialize};

/// Body of every error response: `{ "error": { "code": "...", "message": "..." } }`.
#[derive(Clone, Debug, PartialEq, Eq, Serialize, Deserialize)]
pub struct ErrorBody {
    pub error: ErrorDetail,
}

#[derive(Clone, Debug, PartialEq, Eq, Serialize, Deserialize)]
pub struct ErrorDetail {
    pub code: ErrorCode,

    /// Short description for people. Clients should match on `code`, not this text.
    pub message: String,
}

/// Machine-readable error kind. See `docs/architecture.md` for the HTTP status of each.
#[derive(Clone, Copy, Debug, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum ErrorCode {
    /// The body, query, or path is malformed or breaks a rule. HTTP 400.
    InvalidRequest,

    /// The bearer token or webhook secret is missing or wrong. HTTP 401.
    Unauthorized,

    /// The route or a referenced list, section, or item does not exist. HTTP 404.
    NotFound,

    /// A list or section with the same name already exists. HTTP 409.
    Conflict,

    /// The server failed unexpectedly. HTTP 500.
    Internal,

    /// Push notifications are not configured on the server. HTTP 503.
    ApnsDisabled,

    /// A code this client version does not know yet.
    #[serde(other)]
    Unknown,
}
