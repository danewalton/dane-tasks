mod common;

use axum::http::StatusCode;
use serde_json::json;

use common::TestApp;
use dane_tasks_shared::{ErrorCode, Item, Section};

#[tokio::test]
async fn create_section_returns_the_full_section() {
    let app = TestApp::new().await;
    let list = app.create_list("Groceries").await;

    let section: Section = app
        .post(
            "/api/sections",
            json!({ "list_id": list.id, "name": "Dairy", "sort_order": 2 }),
        )
        .await
        .expect_status(StatusCode::CREATED)
        .json();

    assert_eq!(section.list_id, list.id);
    assert_eq!(section.name, "Dairy");
    assert_eq!(section.sort_order, 2);
    assert_eq!(app.state().await.sections, [section]);
}

#[tokio::test]
async fn section_names_are_unique_per_list() {
    let app = TestApp::new().await;
    let groceries = app.create_list("Groceries").await;
    let hardware = app.create_list("Hardware").await;
    app.create_section(&groceries, "Aisle 1").await;

    app.post(
        "/api/sections",
        json!({ "list_id": groceries.id, "name": "Aisle 1" }),
    )
    .await
    .expect_error(StatusCode::CONFLICT, ErrorCode::Conflict);

    app.create_section(&hardware, "Aisle 1").await;
}

#[tokio::test]
async fn create_section_rejects_bad_input() {
    let app = TestApp::new().await;
    let list = app.create_list("Groceries").await;

    app.post("/api/sections", json!({ "list_id": list.id, "name": " " }))
        .await
        .expect_error(StatusCode::BAD_REQUEST, ErrorCode::InvalidRequest);
    app.post(
        "/api/sections",
        json!({ "list_id": "missing", "name": "Dairy" }),
    )
    .await
    .expect_error(StatusCode::NOT_FOUND, ErrorCode::NotFound);
}

#[tokio::test]
async fn patch_section_changes_only_sent_fields() {
    let app = TestApp::new().await;
    let list = app.create_list("Groceries").await;
    let dairy = app.create_section(&list, "Dairy").await;
    app.create_section(&list, "Produce").await;
    let uri = format!("/api/sections/{}", dairy.id);

    let moved: Section = app
        .patch(&uri, json!({ "sort_order": 7 }))
        .await
        .expect_status(StatusCode::OK)
        .json();
    assert_eq!(moved.name, "Dairy");
    assert_eq!(moved.sort_order, 7);

    let renamed: Section = app
        .patch(&uri, json!({ "name": "Milk & Cheese" }))
        .await
        .expect_status(StatusCode::OK)
        .json();
    assert_eq!(renamed.name, "Milk & Cheese");
    assert_eq!(renamed.sort_order, 7);

    app.patch(&uri, json!({ "name": "Produce" }))
        .await
        .expect_error(StatusCode::CONFLICT, ErrorCode::Conflict);
    app.patch(&uri, json!({ "name": "" }))
        .await
        .expect_error(StatusCode::BAD_REQUEST, ErrorCode::InvalidRequest);
    app.patch("/api/sections/missing", json!({ "sort_order": 1 }))
        .await
        .expect_error(StatusCode::NOT_FOUND, ErrorCode::NotFound);
}

#[tokio::test]
async fn delete_section_keeps_its_items_in_the_list() {
    let app = TestApp::new().await;
    let list = app.create_list("Groceries").await;
    let section = app.create_section(&list, "Dairy").await;
    let item = app
        .create_item(json!({ "list_id": list.id, "section_id": section.id, "title": "Milk" }))
        .await;
    let uri = format!("/api/sections/{}", section.id);

    app.delete(&uri).await.expect_status(StatusCode::NO_CONTENT);

    let state = app.state().await;
    assert!(state.sections.is_empty());
    let items: Vec<&Item> = state
        .items
        .iter()
        .filter(|other| other.id == item.id)
        .collect();
    assert_eq!(items.len(), 1);
    assert_eq!(items[0].list_id, list.id);
    assert_eq!(items[0].section_id, None);

    app.delete(&uri)
        .await
        .expect_error(StatusCode::NOT_FOUND, ErrorCode::NotFound);
}
