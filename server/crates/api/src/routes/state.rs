use axum::Router;
use axum::extract::State;
use axum::routing::get;
use chrono::TimeDelta;

use dane_tasks_shared::{StateQuery, StateResponse, Timestamp};

use crate::AppState;
use crate::error::ApiError;
use crate::extract::{Json, Query};
use crate::store;

/// Completed items newer than this are included when the request does not say.
const DEFAULT_COMPLETED_WINDOW: TimeDelta = TimeDelta::hours(24);

pub(super) fn routes() -> Router<AppState> {
    Router::new().route("/api/state", get(get_state))
}

/// Returns all folders, lists, and sections, open items, and recently completed items.
async fn get_state(
    State(state): State<AppState>,
    Query(query): Query<StateQuery>,
) -> Result<Json<StateResponse>, ApiError> {
    let server_time = Timestamp::now();
    let completed_since = match query.include_completed_since {
        Some(since) => since,
        // Fails only for a clock set near year 0, where every item is recent anyway.
        None => server_time
            .checked_sub(DEFAULT_COMPLETED_WINDOW)
            .unwrap_or(server_time),
    };

    // Read everything in one transaction so an item never points to a list that was deleted
    // between two of the reads.
    let mut tx = state.db.begin().await?;
    let folders = store::folders::all(&mut tx).await?;
    let lists = store::lists::all(&mut tx).await?;
    let sections = store::sections::all(&mut tx).await?;
    let items = store::items::open_and_completed_since(&mut tx, completed_since).await?;
    tx.commit().await?;

    Ok(Json(StateResponse {
        folders,
        lists,
        sections,
        items,
        server_time,
    }))
}
