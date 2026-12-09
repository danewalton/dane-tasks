use axum::Router;
use axum::extract::State;
use axum::http::StatusCode;
use axum::routing::post;

use dane_tasks_shared::{CaptureRequest, CaptureResponse};

use crate::AppState;
use crate::capture;
use crate::error::ApiError;
use crate::extract::Json;

pub(super) fn routes() -> Router<AppState> {
    Router::new().route("/api/capture", post(create))
}

/// Parses free text into items and saves them. See [`capture::run`].
async fn create(
    State(state): State<AppState>,
    Json(request): Json<CaptureRequest>,
) -> Result<(StatusCode, Json<CaptureResponse>), ApiError> {
    let response = capture::run(
        &state.db,
        state.capture.as_ref(),
        state.config.default_timezone,
        request,
    )
    .await?;
    Ok((StatusCode::CREATED, Json(response)))
}
