use axum::Router;
use axum::extract::State;
use axum::http::StatusCode;
use axum::routing::{delete, post};

use dane_tasks_shared::{ErrorCode, RegisterDeviceRequest, TestPushResponse};

use crate::AppState;
use crate::apns::{self, Notification};
use crate::error::ApiError;
use crate::extract::{Json, Path};
use crate::store;

pub(super) fn routes() -> Router<AppState> {
    Router::new()
        .route("/api/devices", post(register))
        .route("/api/devices/test-push", post(test_push))
        .route("/api/devices/{token}", delete(unregister))
}

async fn register(
    State(state): State<AppState>,
    Json(request): Json<RegisterDeviceRequest>,
) -> Result<StatusCode, ApiError> {
    store::devices::upsert(&state.db, request).await?;
    Ok(StatusCode::NO_CONTENT)
}

async fn unregister(
    State(state): State<AppState>,
    Path(token): Path<String>,
) -> Result<StatusCode, ApiError> {
    store::devices::delete(&state.db, &token).await?;
    Ok(StatusCode::NO_CONTENT)
}

/// Sends a test alert to every registered device, so push can be checked during setup.
async fn test_push(State(state): State<AppState>) -> Result<Json<TestPushResponse>, ApiError> {
    let Some(sender) = &state.push else {
        return Err(ApiError::new(
            StatusCode::SERVICE_UNAVAILABLE,
            ErrorCode::ApnsDisabled,
            "push notifications are off because APNS_KEY_PATH is not set",
        ));
    };

    let mut devices = store::devices::all(&state.db).await?;
    let summary = apns::send_to_devices(
        &state.db,
        sender.as_ref(),
        &mut devices,
        &Notification::test(),
    )
    .await;
    Ok(Json(summary.into()))
}
