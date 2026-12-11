use axum::Router;
use axum::extract::State;
use axum::routing::post;

use dane_tasks_shared::{ImportRemindersRequest, ImportRemindersResponse};

use crate::AppState;
use crate::error::ApiError;
use crate::extract::Json;
use crate::store;

pub(super) fn routes() -> Router<AppState> {
    Router::new().route("/api/imports/reminders", post(import_reminders))
}

async fn import_reminders(
    State(state): State<AppState>,
    Json(request): Json<ImportRemindersRequest>,
) -> Result<Json<ImportRemindersResponse>, ApiError> {
    Ok(Json(
        store::imports::import_reminders(&state.db, request).await?,
    ))
}
