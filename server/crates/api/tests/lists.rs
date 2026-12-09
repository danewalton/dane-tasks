mod common;

use axum::http::StatusCode;
use serde_json::json;

use common::TestApp;
use dane_tasks_api::db;
use dane_tasks_shared::{ErrorCode, INBOX_LIST_NAME, List};

#[tokio::test]
async fn inbox_is_seeded_once() {
    let app = TestApp::new().await;

    let lists = app.state().await.lists;
    assert_eq!(lists.len(), 1);
    assert_eq!(lists[0].name, INBOX_LIST_NAME);
    assert_eq!(lists[0].sort_order, 0);

    // Opening the same file again runs startup again and must not add a second Inbox.
    let reopened = db::connect(&app.state.config.database_url)
        .await
        .expect("reopen database");
    let count: i64 = sqlx::query_scalar("SELECT COUNT(*) FROM lists WHERE name = ?")
        .bind(INBOX_LIST_NAME)
        .fetch_one(&reopened)
        .await
        .expect("count Inbox lists");
    assert_eq!(count, 1);
}

#[tokio::test]
async fn create_list_returns_the_full_list() {
    let app = TestApp::new().await;

    let list: List = app
        .post(
            "/api/lists",
            json!({ "name": "  Groceries ", "color": "#00ff00", "sort_order": 3 }),
        )
        .await
        .expect_status(StatusCode::CREATED)
        .json();

    assert_eq!(list.name, "Groceries");
    assert_eq!(list.color.as_deref(), Some("#00ff00"));
    assert_eq!(list.icon, None);
    assert_eq!(list.sort_order, 3);
    assert_eq!(app.state().await.lists.len(), 2);
}

#[tokio::test]
async fn create_list_rejects_bad_input() {
    let app = TestApp::new().await;
    app.create_list("Groceries").await;

    app.post("/api/lists", json!({ "name": "   " }))
        .await
        .expect_error(StatusCode::BAD_REQUEST, ErrorCode::InvalidRequest);
    app.post("/api/lists", json!({}))
        .await
        .expect_error(StatusCode::BAD_REQUEST, ErrorCode::InvalidRequest);
    app.post("/api/lists", json!({ "name": "Groceries" }))
        .await
        .expect_error(StatusCode::CONFLICT, ErrorCode::Conflict);
    app.post("/api/lists", json!({ "name": INBOX_LIST_NAME }))
        .await
        .expect_error(StatusCode::CONFLICT, ErrorCode::Conflict);
}

#[tokio::test]
async fn patch_list_changes_only_sent_fields() {
    let app = TestApp::new().await;
    let created: List = app
        .post(
            "/api/lists",
            json!({ "name": "Work", "color": "#ff0000", "icon": "briefcase" }),
        )
        .await
        .expect_status(StatusCode::CREATED)
        .json();
    let uri = format!("/api/lists/{}", created.id);

    let renamed: List = app
        .patch(&uri, json!({ "name": "Job", "sort_order": 5 }))
        .await
        .expect_status(StatusCode::OK)
        .json();
    assert_eq!(renamed.name, "Job");
    assert_eq!(renamed.sort_order, 5);
    assert_eq!(renamed.color.as_deref(), Some("#ff0000"));
    assert_eq!(renamed.icon.as_deref(), Some("briefcase"));

    let cleared: List = app
        .patch(&uri, json!({ "color": null }))
        .await
        .expect_status(StatusCode::OK)
        .json();
    assert_eq!(cleared.name, "Job");
    assert_eq!(cleared.color, None);
    assert_eq!(cleared.icon.as_deref(), Some("briefcase"));
    assert_eq!(cleared.created_at, created.created_at);
}

#[tokio::test]
async fn patch_list_rejects_bad_changes() {
    let app = TestApp::new().await;
    let work = app.create_list("Work").await;
    app.create_list("Home").await;
    let uri = format!("/api/lists/{}", work.id);

    app.patch(&uri, json!({ "name": "Home" }))
        .await
        .expect_error(StatusCode::CONFLICT, ErrorCode::Conflict);
    app.patch(&uri, json!({ "name": "" }))
        .await
        .expect_error(StatusCode::BAD_REQUEST, ErrorCode::InvalidRequest);
    app.patch("/api/lists/missing", json!({ "name": "Other" }))
        .await
        .expect_error(StatusCode::NOT_FOUND, ErrorCode::NotFound);
}

#[tokio::test]
async fn inbox_cannot_be_renamed_or_deleted() {
    let app = TestApp::new().await;
    let inbox = app.inbox().await;
    let uri = format!("/api/lists/{}", inbox.id);

    app.patch(&uri, json!({ "name": "Unsorted" }))
        .await
        .expect_error(StatusCode::BAD_REQUEST, ErrorCode::InvalidRequest);
    app.delete(&uri)
        .await
        .expect_error(StatusCode::BAD_REQUEST, ErrorCode::InvalidRequest);

    // Other fields can still change.
    let updated: List = app
        .patch(&uri, json!({ "name": INBOX_LIST_NAME, "icon": "tray" }))
        .await
        .expect_status(StatusCode::OK)
        .json();
    assert_eq!(updated.name, INBOX_LIST_NAME);
    assert_eq!(updated.icon.as_deref(), Some("tray"));
    assert_eq!(app.inbox().await.id, inbox.id);
}

#[tokio::test]
async fn delete_list_removes_its_sections_and_items() {
    let app = TestApp::new().await;
    let list = app.create_list("Groceries").await;
    let section = app.create_section(&list, "Dairy").await;
    app.create_item(json!({ "list_id": list.id, "section_id": section.id, "title": "Milk" }))
        .await;
    let uri = format!("/api/lists/{}", list.id);

    app.delete(&uri).await.expect_status(StatusCode::NO_CONTENT);

    let state = app.state().await;
    assert_eq!(state.lists.len(), 1);
    assert!(state.sections.is_empty());
    assert!(state.items.is_empty());

    app.delete(&uri)
        .await
        .expect_error(StatusCode::NOT_FOUND, ErrorCode::NotFound);
}
