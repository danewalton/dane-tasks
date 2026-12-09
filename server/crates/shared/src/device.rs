use serde::{Deserialize, Serialize};

/// Which Apple push service a device token belongs to.
#[derive(Clone, Copy, Debug, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "lowercase")]
#[cfg_attr(feature = "sqlx", derive(sqlx::Type), sqlx(rename_all = "lowercase"))]
pub enum Environment {
    /// Debug and development builds.
    Sandbox,

    /// TestFlight and App Store builds.
    Production,
}

/// Body of `POST /api/devices`.
#[derive(Debug, Serialize, Deserialize)]
pub struct RegisterDeviceRequest {
    /// APNs device token as a hex string.
    pub token: String,

    pub environment: Environment,
}

/// Body of the `POST /api/devices/test-push` response.
#[derive(Clone, Copy, Debug, PartialEq, Eq, Serialize, Deserialize)]
pub struct TestPushResponse {
    pub sent: u32,
    pub failed: u32,

    /// Tokens Apple rejected as no longer valid. The server deletes them.
    pub removed: u32,
}
