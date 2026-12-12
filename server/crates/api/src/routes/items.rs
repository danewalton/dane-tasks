use axum::Router;
use axum::extract::State;
use axum::http::StatusCode;
use axum::routing::{patch, post};

use dane_tasks_shared::{
    CreateItemRequest, Item, ItemId, SearchItemsQuery, SearchItemsResponse, SnoozeRequest,
    Timestamp, UpdateItemRequest,
};

use crate::AppState;
use crate::error::ApiError;
use crate::extract::{Json, Path, Query};
use crate::store;

pub(super) fn routes() -> Router<AppState> {
    Router::new()
        .route("/api/items", post(create).get(search))
        .route("/api/items/{id}", patch(update).delete(delete))
        .route("/api/items/{id}/complete", post(complete))
        .route("/api/items/{id}/snooze", post(snooze))
}

async fn search(
    State(state): State<AppState>,
    Query(query): Query<SearchItemsQuery>,
) -> Result<Json<SearchItemsResponse>, ApiError> {
    let items = store::items::search(&state.db, &query.q, Timestamp::now()).await?;
    Ok(Json(SearchItemsResponse { items }))
}

async fn create(
    State(state): State<AppState>,
    Json(request): Json<CreateItemRequest>,
) -> Result<(StatusCode, Json<Item>), ApiError> {
    let new = store::items::NewItem::from_request(request, state.config.default_timezone);
    let item = store::items::create(&state.db, new).await?;
    Ok((StatusCode::CREATED, Json(item)))
}

async fn update(
    State(state): State<AppState>,
    Path(id): Path<ItemId>,
    Json(request): Json<UpdateItemRequest>,
) -> Result<Json<Item>, ApiError> {
    Ok(Json(
        store::items::update(&state.db, &id, request, state.config.default_timezone).await?,
    ))
}

async fn complete(
    State(state): State<AppState>,
    Path(id): Path<ItemId>,
) -> Result<Json<Item>, ApiError> {
    Ok(Json(store::items::complete(&state.db, &id).await?))
}

async fn snooze(
    State(state): State<AppState>,
    Path(id): Path<ItemId>,
    Json(request): Json<SnoozeRequest>,
) -> Result<Json<Item>, ApiError> {
    Ok(Json(store::items::snooze(&state.db, &id, request).await?))
}

async fn delete(
    State(state): State<AppState>,
    Path(id): Path<ItemId>,
) -> Result<StatusCode, ApiError> {
    store::items::delete(&state.db, &id).await?;
    Ok(StatusCode::NO_CONTENT)
}
