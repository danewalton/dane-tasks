use axum::Router;
use axum::extract::State;
use axum::http::StatusCode;
use axum::routing::{patch, post};

use dane_tasks_shared::{CreateFolderRequest, Folder, FolderId, UpdateFolderRequest};

use crate::AppState;
use crate::error::ApiError;
use crate::extract::{Json, Path};
use crate::store;

pub(super) fn routes() -> Router<AppState> {
    Router::new()
        .route("/api/folders", post(create))
        .route("/api/folders/{id}", patch(update).delete(delete))
}

async fn create(
    State(state): State<AppState>,
    Json(request): Json<CreateFolderRequest>,
) -> Result<(StatusCode, Json<Folder>), ApiError> {
    let folder = store::folders::create(&state.db, request).await?;
    Ok((StatusCode::CREATED, Json(folder)))
}

async fn update(
    State(state): State<AppState>,
    Path(id): Path<FolderId>,
    Json(request): Json<UpdateFolderRequest>,
) -> Result<Json<Folder>, ApiError> {
    Ok(Json(store::folders::update(&state.db, &id, request).await?))
}

async fn delete(
    State(state): State<AppState>,
    Path(id): Path<FolderId>,
) -> Result<StatusCode, ApiError> {
    store::folders::delete(&state.db, &id).await?;
    Ok(StatusCode::NO_CONTENT)
}
