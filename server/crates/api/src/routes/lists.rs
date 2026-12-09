use axum::Router;
use axum::extract::State;
use axum::http::StatusCode;
use axum::routing::{patch, post};

use dane_tasks_shared::{CreateListRequest, List, ListId, UpdateListRequest};

use crate::AppState;
use crate::error::ApiError;
use crate::extract::{Json, Path};
use crate::store;

pub(super) fn routes() -> Router<AppState> {
    Router::new()
        .route("/api/lists", post(create))
        .route("/api/lists/{id}", patch(update).delete(delete))
}

async fn create(
    State(state): State<AppState>,
    Json(request): Json<CreateListRequest>,
) -> Result<(StatusCode, Json<List>), ApiError> {
    let list = store::lists::create(&state.db, request).await?;
    Ok((StatusCode::CREATED, Json(list)))
}

async fn update(
    State(state): State<AppState>,
    Path(id): Path<ListId>,
    Json(request): Json<UpdateListRequest>,
) -> Result<Json<List>, ApiError> {
    Ok(Json(store::lists::update(&state.db, &id, request).await?))
}

async fn delete(
    State(state): State<AppState>,
    Path(id): Path<ListId>,
) -> Result<StatusCode, ApiError> {
    store::lists::delete(&state.db, &id).await?;
    Ok(StatusCode::NO_CONTENT)
}
