use axum::Router;
use axum::extract::State;
use axum::routing::get;

use dane_tasks_shared::{HealthResponse, VersionResponse};

use crate::AppState;
use crate::error::ApiError;
use crate::extract::Json;

/// The commit set by the image build (`--build-arg GIT_COMMIT=...`).
const COMMIT: Option<&str> = option_env!("DANE_TASKS_COMMIT");

pub(super) fn routes() -> Router<AppState> {
    Router::new()
        .route("/healthz", get(health))
        .route("/version", get(version))
}

async fn health() -> Json<HealthResponse> {
    Json(HealthResponse {
        status: "ok".to_owned(),
    })
}

/// Reports the running build and the newest migration applied to its database.
async fn version(State(state): State<AppState>) -> Result<Json<VersionResponse>, ApiError> {
    let schema_version: Option<i64> =
        sqlx::query_scalar("SELECT MAX(version) FROM _sqlx_migrations WHERE success = 1")
            .fetch_one(&state.db)
            .await?;
    let commit = COMMIT
        .map(str::trim)
        .filter(|commit| !commit.is_empty())
        .unwrap_or("unknown");
    Ok(Json(VersionResponse {
        version: env!("CARGO_PKG_VERSION").to_owned(),
        commit: commit.to_owned(),
        schema_version,
    }))
}
