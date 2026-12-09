mod common;

use axum::http::StatusCode;
use chrono::TimeDelta;
use serde_json::json;

use common::TestApp;
use dane_tasks_shared::{ErrorCode, ItemId, StateResponse, Timestamp};

async fn set_completed_at(app: &TestApp, id: &ItemId, completed_at: Timestamp) {
    sqlx::query("UPDATE items SET completed_at = ? WHERE id = ?")
        .bind(completed_at)
        .bind(id)
        .execute(app.db())
        .await
        .expect("set completed_at");
}

fn ids(state: &StateResponse) -> Vec<&str> {
    let mut ids: Vec<&str> = state.items.iter().map(|item| item.id.as_str()).collect();
    ids.sort_unstable();
    ids
}

#[tokio::test]
async fn state_returns_everything_with_recent_completions() {
    let app = TestApp::new().await;
    let list = app.create_list("Groceries").await;
    let section = app.create_section(&list, "Dairy").await;
    let open = app
        .create_item(json!({ "list_id": list.id, "section_id": section.id, "title": "Milk" }))
        .await;
    let recent = app
        .create_item(json!({ "list_id": list.id, "title": "Eggs" }))
        .await;
    let old = app
        .create_item(json!({ "list_id": list.id, "title": "Bread" }))
        .await;
    let now = Timestamp::now();
    let hours_ago = |hours| now.checked_sub(TimeDelta::hours(hours)).expect("in range");
    set_completed_at(&app, &recent.id, hours_ago(23)).await;
    set_completed_at(&app, &old.id, hours_ago(25)).await;

    let response = app.get("/api/state").await.expect_status(StatusCode::OK);
    let server_time = response.body["server_time"]
        .as_str()
        .expect("server_time is a string");
    assert_eq!(server_time.len(), "2026-12-09T20:00:00Z".len());
    assert!(server_time.ends_with('Z'));

    let state: StateResponse = response.json();
    assert!(state.server_time >= now && state.server_time <= Timestamp::now());
    assert_eq!(state.lists.len(), 2);
    assert_eq!(state.sections, [section]);
    let mut expected = vec![open.id.as_str(), recent.id.as_str()];
    expected.sort_unstable();
    assert_eq!(ids(&state), expected);
}

#[tokio::test]
async fn state_can_include_older_completions() {
    let app = TestApp::new().await;
    let inbox = app.inbox().await;
    let old = app
        .create_item(json!({ "list_id": inbox.id, "title": "Bread" }))
        .await;
    set_completed_at(
        &app,
        &old.id,
        "2026-12-01T10:00:00Z".parse().expect("valid"),
    )
    .await;

    let included: StateResponse = app
        .get("/api/state?include_completed_since=2026-12-01T10:00:00Z")
        .await
        .expect_status(StatusCode::OK)
        .json();
    assert_eq!(ids(&included), [old.id.as_str()]);

    // An encoded offset works too: 02:00:01-08:00 is 10:00:01Z, after the completion.
    let excluded: StateResponse = app
        .get("/api/state?include_completed_since=2026-12-01T02:00:01-08:00")
        .await
        .expect_status(StatusCode::OK)
        .json();
    assert!(excluded.items.is_empty());

    app.get("/api/state?include_completed_since=yesterday")
        .await
        .expect_error(StatusCode::BAD_REQUEST, ErrorCode::InvalidRequest);
}
