mod common;

use axum::http::StatusCode;
use serde_json::json;

use common::TestApp;
use dane_tasks_shared::{Environment, ErrorCode, Timestamp};

async fn devices(app: &TestApp) -> Vec<(String, Environment, Timestamp)> {
    sqlx::query_as("SELECT token, environment, updated_at FROM device_tokens ORDER BY token")
        .fetch_all(app.db())
        .await
        .expect("read device tokens")
}

#[tokio::test]
async fn register_device_upserts_the_token() {
    let app = TestApp::new().await;

    app.post(
        "/api/devices",
        json!({ "token": "ABCDEF0123", "environment": "sandbox" }),
    )
    .await
    .expect_status(StatusCode::NO_CONTENT);
    app.post(
        "/api/devices",
        json!({ "token": "abcdef0123", "environment": "production" }),
    )
    .await
    .expect_status(StatusCode::NO_CONTENT);
    app.post(
        "/api/devices",
        json!({ "token": "99", "environment": "sandbox" }),
    )
    .await
    .expect_status(StatusCode::NO_CONTENT);

    let saved = devices(&app).await;
    let tokens: Vec<(&str, Environment)> = saved
        .iter()
        .map(|(token, environment, _)| (token.as_str(), *environment))
        .collect();
    assert_eq!(
        tokens,
        [
            ("99", Environment::Sandbox),
            ("abcdef0123", Environment::Production)
        ]
    );
}

#[tokio::test]
async fn register_device_rejects_bad_input() {
    let app = TestApp::new().await;

    for body in [
        json!({ "token": "", "environment": "sandbox" }),
        json!({ "token": "not/hex", "environment": "sandbox" }),
        json!({ "token": "abcd", "environment": "staging" }),
        json!({ "token": "abcd" }),
    ] {
        let response = app.post("/api/devices", body.clone()).await;
        assert_eq!(
            response.status,
            StatusCode::BAD_REQUEST,
            "body {body}: {}",
            response.body
        );
    }

    assert!(devices(&app).await.is_empty());
}

#[tokio::test]
async fn delete_device_removes_the_token() {
    let app = TestApp::new().await;
    for token in ["aa11", "bb22"] {
        app.post(
            "/api/devices",
            json!({ "token": token, "environment": "sandbox" }),
        )
        .await
        .expect_status(StatusCode::NO_CONTENT);
    }

    app.delete("/api/devices/AA11")
        .await
        .expect_status(StatusCode::NO_CONTENT);
    let remaining: Vec<String> = devices(&app)
        .await
        .into_iter()
        .map(|(token, _, _)| token)
        .collect();
    assert_eq!(remaining, ["bb22"]);

    // Deleting again is safe for clients that retry.
    app.delete("/api/devices/aa11")
        .await
        .expect_status(StatusCode::NO_CONTENT);
    app.delete("/api/devices/not-hex")
        .await
        .expect_error(StatusCode::BAD_REQUEST, ErrorCode::InvalidRequest);
}
