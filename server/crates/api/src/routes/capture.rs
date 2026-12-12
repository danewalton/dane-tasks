use axum::Router;
use axum::extract::State;
use axum::http::StatusCode;
use axum::routing::post;

use dane_tasks_shared::{CapturePreviewResponse, CaptureRequest, CaptureResponse};

use crate::AppState;
use crate::capture;
use crate::error::ApiError;
use crate::extract::Json;

pub(super) fn routes() -> Router<AppState> {
    Router::new()
        .route("/api/capture", post(create))
        .route("/api/capture/preview", post(preview))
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

/// Parses and places free text without saving it.
async fn preview(
    State(state): State<AppState>,
    Json(request): Json<CaptureRequest>,
) -> Result<Json<CapturePreviewResponse>, ApiError> {
    let response = capture::preview(
        &state.db,
        state.capture.as_ref(),
        state.config.default_timezone,
        request,
    )
    .await?;
    Ok(Json(response))
}
