use axum::Router;
use axum::routing::get;

use dane_tasks_shared::HealthResponse;

use crate::AppState;
use crate::extract::Json;

pub(super) fn routes() -> Router<AppState> {
    Router::new().route("/healthz", get(health))
}

async fn health() -> Json<HealthResponse> {
    Json(HealthResponse {
        status: "ok".to_owned(),
    })
}
