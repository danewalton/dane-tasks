mod common;

use axum::http::{Method, StatusCode};
use serde_json::json;

use common::{TestApp, request};
use dane_tasks_shared::{ErrorCode, Subtask};

async fn add(app: &TestApp, path: &str, title: &str) -> Subtask {
    app.post(path, json!({ "title": title }))
        .await
        .expect_status(StatusCode::CREATED)
        .json()
}

#[tokio::test]
async fn subtasks_keep_order_and_state_independently_until_parent_is_deleted() {
    let app = TestApp::new().await;
    let parent = app
        .create_item(json!({ "title":"Trip", "list_id":app.inbox().await.id }))
        .await;
    let item = format!("/api/items/{}", parent.id);
    let path = format!("{item}/subtasks");
    assert_eq!(
        app.get(&path).await.expect_status(StatusCode::OK).body,
        json!([])
    );

    let first = add(&app, &path, "  Pack  ").await;
    assert_eq!(first.title, "Pack");
    assert!(!first.completed);
    let second = add(&app, &path, "Book room").await;
    let child = format!("{path}/{}", first.id);
    let check = app
        .patch(&child, json!({"completed":true}))
        .await
        .expect_status(StatusCode::OK);
    assert_eq!(
        check.body,
        json!({ "id":first.id, "title":"Pack", "completed":true })
    );
    let renamed = app
        .patch(&child, json!({"title":"  Pack bags  "}))
        .await
        .expect_status(StatusCode::OK);
    assert_eq!(
        renamed.body,
        json!({ "id":first.id, "title":"Pack bags", "completed":true })
    );
    assert!(app.state().await.items[0].completed_at.is_none());

    app.call(Method::POST, &format!("{item}/complete"), None)
        .await
        .expect_status(StatusCode::OK);
    assert_eq!(
        app.get(&path).await.expect_status(StatusCode::OK).body,
        json!([renamed.body, second])
    );
    app.patch(&item, json!({"completed_at":null}))
        .await
        .expect_status(StatusCode::OK);
    app.patch(&child, json!({"completed":false}))
        .await
        .expect_status(StatusCode::OK);
    app.delete(&format!("{path}/{}", second.id))
        .await
        .expect_status(StatusCode::NO_CONTENT);
    assert_eq!(
        app.get(&path).await.expect_status(StatusCode::OK).body,
        json!([{ "id":first.id, "title":"Pack bags", "completed":false }])
    );

    app.delete(&item)
        .await
        .expect_status(StatusCode::NO_CONTENT);
    app.get(&path)
        .await
        .expect_error(StatusCode::NOT_FOUND, ErrorCode::NotFound);
    let rows: i64 = sqlx::query_scalar("SELECT COUNT(*) FROM subtasks WHERE item_id = ?")
        .bind(&parent.id)
        .fetch_one(app.db())
        .await
        .expect("count remaining subtask rows");
    assert_eq!(rows, 0);
}

#[tokio::test]
async fn subtask_routes_reject_invalid_unauthorized_and_cross_parent_writes() {
    let app = TestApp::new().await;
    let inbox = app.inbox().await;
    let parent = app
        .create_item(json!({"title":"One", "list_id":inbox.id}))
        .await;
    let other = app
        .create_item(json!({"title":"Two", "list_id":inbox.id}))
        .await;
    let path = format!("/api/items/{}/subtasks", parent.id);
    let first = add(&app, &path, "Child").await;
    let child = format!("{path}/{}", first.id);
    let wrong = format!("/api/items/{}/subtasks/{}", other.id, first.id);
    let missing = "/api/items/missing/subtasks";

    for (method, url, body) in [
        (Method::GET, &path, None),
        (Method::POST, &path, Some(json!({"title":"X"}))),
        (Method::PATCH, &child, Some(json!({"completed":true}))),
        (Method::DELETE, &child, None),
    ] {
        app.send(request(method, url, None, body))
            .await
            .expect_error(StatusCode::UNAUTHORIZED, ErrorCode::Unauthorized);
    }
    for body in [json!({"title":"  "}), json!({}), json!({"title":42})] {
        app.post(&path, body)
            .await
            .expect_error(StatusCode::BAD_REQUEST, ErrorCode::InvalidRequest);
    }
    for body in [
        json!({}),
        json!({"title":"\t", "completed":true}),
        json!({"title":"New", "completed":null}),
        json!({"completed":"false"}),
        json!({"item_id":other.id}),
    ] {
        app.patch(&child, body)
            .await
            .expect_error(StatusCode::BAD_REQUEST, ErrorCode::InvalidRequest);
    }
    app.get(missing)
        .await
        .expect_error(StatusCode::NOT_FOUND, ErrorCode::NotFound);
    app.post(missing, json!({"title":"Missing parent"}))
        .await
        .expect_error(StatusCode::NOT_FOUND, ErrorCode::NotFound);
    app.patch(&wrong, json!({"completed":true}))
        .await
        .expect_error(StatusCode::NOT_FOUND, ErrorCode::NotFound);
    app.delete(&wrong)
        .await
        .expect_error(StatusCode::NOT_FOUND, ErrorCode::NotFound);
    assert_eq!(
        app.get(&path).await.expect_status(StatusCode::OK).body,
        json!([first])
    );
}
