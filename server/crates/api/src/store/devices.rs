use sqlx::SqlitePool;

use dane_tasks_shared::{RegisterDeviceRequest, Timestamp};

use super::StoreError;
use crate::apns::Device;

/// Saves the device token, or updates its environment if it is already saved.
pub(crate) async fn upsert(
    pool: &SqlitePool,
    request: RegisterDeviceRequest,
) -> Result<(), StoreError> {
    let token = normalize_token(&request.token)?;

    sqlx::query(
        "INSERT INTO device_tokens (token, environment, updated_at)
         VALUES (?, ?, ?)
         ON CONFLICT (token) DO UPDATE
         SET environment = excluded.environment, updated_at = excluded.updated_at",
    )
    .bind(token)
    .bind(request.environment)
    .bind(Timestamp::now())
    .execute(pool)
    .await?;

    Ok(())
}

/// Returns every registered device.
pub(crate) async fn all(pool: &SqlitePool) -> Result<Vec<Device>, sqlx::Error> {
    sqlx::query_as("SELECT token, environment FROM device_tokens ORDER BY token")
        .fetch_all(pool)
        .await
}

/// Removes the device token. Removing a token that is not saved is not an error, so an app
/// can safely retry.
pub(crate) async fn delete(pool: &SqlitePool, token: &str) -> Result<(), StoreError> {
    let token = normalize_token(token)?;

    sqlx::query("DELETE FROM device_tokens WHERE token = ?")
        .bind(token)
        .execute(pool)
        .await?;

    Ok(())
}

/// APNs device tokens are hex strings. Lowercase them so the same device is saved only once.
fn normalize_token(token: &str) -> Result<String, StoreError> {
    let token = token.trim();
    if token.is_empty() || !token.bytes().all(|byte| byte.is_ascii_hexdigit()) {
        return Err(StoreError::Invalid("token must be a non-empty hex string"));
    }
    Ok(token.to_ascii_lowercase())
}
