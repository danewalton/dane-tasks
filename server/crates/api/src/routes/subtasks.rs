use axum::Router;
use axum::extract::State;
use axum::http::StatusCode;
use axum::routing::{get, patch};

use dane_tasks_shared::{CreateSubtaskRequest, ItemId, Subtask, SubtaskId, UpdateSubtaskRequest};

use crate::AppState;
use crate::error::ApiError;
use crate::extract::{Json, Path};
use crate::store::subtasks;

pub(super) fn routes() -> Router<AppState> {
    Router::new()
        .route("/api/items/{id}/subtasks", get(list).post(create))
        .route(
            "/api/items/{id}/subtasks/{subtask_id}",
            patch(update).delete(delete),
        )
}

async fn list(
    State(state): State<AppState>,
    Path(id): Path<ItemId>,
) -> Result<Json<Vec<Subtask>>, ApiError> {
    Ok(Json(subtasks::list(&state.db, &id).await?))
}

async fn create(
    State(state): State<AppState>,
    Path(id): Path<ItemId>,
    Json(request): Json<CreateSubtaskRequest>,
) -> Result<(StatusCode, Json<Subtask>), ApiError> {
    let subtask = subtasks::create(&state.db, &id, request).await?;
    Ok((StatusCode::CREATED, Json(subtask)))
}

async fn update(
    State(state): State<AppState>,
    Path((id, child)): Path<(ItemId, SubtaskId)>,
    Json(request): Json<UpdateSubtaskRequest>,
) -> Result<Json<Subtask>, ApiError> {
    Ok(Json(
        subtasks::update(&state.db, &id, &child, request).await?,
    ))
}

async fn delete(
    State(state): State<AppState>,
    Path((id, child)): Path<(ItemId, SubtaskId)>,
) -> Result<StatusCode, ApiError> {
    subtasks::delete(&state.db, &id, &child).await?;
    Ok(StatusCode::NO_CONTENT)
}
