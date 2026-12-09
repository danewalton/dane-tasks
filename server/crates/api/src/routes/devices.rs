use axum::Router;
use axum::extract::State;
use axum::http::StatusCode;
use axum::routing::{delete, post};

use dane_tasks_shared::RegisterDeviceRequest;

use crate::AppState;
use crate::error::ApiError;
use crate::extract::{Json, Path};
use crate::store;

pub(super) fn routes() -> Router<AppState> {
    Router::new()
        .route("/api/devices", post(register))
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
