mod common;

use std::collections::HashMap;
use std::future;
use std::sync::Arc;

use axum::http::StatusCode;
use serde_json::json;

use common::{TestApp, test_config};
use dane_tasks_api::AppState;
use dane_tasks_api::apns::{BoxFuture, Delivery, Device, Notification, PushSender};
use dane_tasks_shared::{Environment, ErrorCode, TestPushResponse, Timestamp};

/// Answers each push from a fixed table. Tokens not in the table are sent.
#[derive(Debug)]
struct TablePush(HashMap<&'static str, Delivery>);

impl PushSender for TablePush {
    fn send<'a>(&'a self, device: &'a Device, _: &'a Notification) -> BoxFuture<'a, Delivery> {
        let delivery = self
            .0
            .get(device.token.as_str())
            .cloned()
            .unwrap_or(Delivery::Sent);
        Box::pin(future::ready(delivery))
    }
}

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

#[tokio::test]
async fn test_push_needs_apns() {
    let app = TestApp::new().await;

    app.post("/api/devices/test-push", json!({}))
        .await
        .expect_error(StatusCode::SERVICE_UNAVAILABLE, ErrorCode::ApnsDisabled);
}

#[tokio::test]
async fn test_push_counts_results_and_removes_stale_tokens() {
    let sender = TablePush(HashMap::from([
        (
            "bb",
            Delivery::Transient {
                reason: "ServiceUnavailable".into(),
            },
        ),
        (
            "cc",
            Delivery::Stale {
                reason: "Unregistered".into(),
            },
        ),
    ]));
    let app = TestApp::with_state(test_config(&[]), |pool, config| AppState {
        push: Some(Arc::new(sender)),
        ..AppState::new(pool, config)
    })
    .await;
    for token in ["aa", "bb", "cc"] {
        app.post(
            "/api/devices",
            json!({ "token": token, "environment": "sandbox" }),
        )
        .await
        .expect_status(StatusCode::NO_CONTENT);
    }

    let response: TestPushResponse = app
        .post("/api/devices/test-push", json!({}))
        .await
        .expect_status(StatusCode::OK)
        .json();

    assert_eq!(
        response,
        TestPushResponse {
            sent: 1,
            failed: 1,
            removed: 1
        }
    );
    let remaining: Vec<String> = devices(&app)
        .await
        .into_iter()
        .map(|(token, _, _)| token)
        .collect();
    assert_eq!(remaining, ["aa", "bb"]);
}
