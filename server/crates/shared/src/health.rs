use serde::{Deserialize, Serialize};

/// Body of the `GET /healthz` response.
#[derive(Clone, Debug, PartialEq, Eq, Serialize, Deserialize)]
pub struct HealthResponse {
    /// Always `"ok"` when the server answers.
    pub status: String,
}

/// Body of the `GET /version` response: which build is running and how far its database
/// has been migrated.
#[derive(Clone, Debug, PartialEq, Eq, Serialize, Deserialize)]
pub struct VersionResponse {
    /// The server crate version, such as `"0.1.0"`.
    pub version: String,
    /// The git commit the binary was built from, or `"unknown"` when the build did not set
    /// `DANE_TASKS_COMMIT`.
    pub commit: String,
    /// The newest database migration that has run, such as `20261211130000`. `None` before
    /// any migration has run.
    pub schema_version: Option<i64>,
}
