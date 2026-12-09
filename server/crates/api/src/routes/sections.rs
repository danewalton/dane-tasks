use axum::Router;
use axum::extract::State;
use axum::http::StatusCode;
use axum::routing::{patch, post};

use dane_tasks_shared::{CreateSectionRequest, Section, SectionId, UpdateSectionRequest};

use crate::AppState;
use crate::error::ApiError;
use crate::extract::{Json, Path};
use crate::store;

pub(super) fn routes() -> Router<AppState> {
    Router::new()
        .route("/api/sections", post(create))
        .route("/api/sections/{id}", patch(update).delete(delete))
}

async fn create(
    State(state): State<AppState>,
    Json(request): Json<CreateSectionRequest>,
) -> Result<(StatusCode, Json<Section>), ApiError> {
    let section = store::sections::create(&state.db, request).await?;
    Ok((StatusCode::CREATED, Json(section)))
}

async fn update(
    State(state): State<AppState>,
    Path(id): Path<SectionId>,
    Json(request): Json<UpdateSectionRequest>,
) -> Result<Json<Section>, ApiError> {
    Ok(Json(
        store::sections::update(&state.db, &id, request).await?,
    ))
}

async fn delete(
    State(state): State<AppState>,
    Path(id): Path<SectionId>,
) -> Result<StatusCode, ApiError> {
    store::sections::delete(&state.db, &id).await?;
    Ok(StatusCode::NO_CONTENT)
}
