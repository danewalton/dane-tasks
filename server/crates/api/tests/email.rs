mod common;

use axum::body::Body;
use axum::http::{Request, StatusCode, header};
use serde_json::{Value, json};

use common::{TestApp, TestResponse, parsed, parser, test_config};
use dane_tasks_shared::{CaptureResponse, ErrorCode};

const SECRET: &str = "email-secret";
const WEBHOOK: &str = "/api/webhooks/email";

async fn email_app() -> TestApp {
    let config = test_config(&[
        ("EMAIL_WEBHOOK_SECRET", SECRET),
        ("EMAIL_ALLOWED_SENDERS", "me@example.com, other@example.com"),
    ]);
    // The parser echoes the whole text as one item title, so tests can see what it got.
    TestApp::with_parser(config, parser(|input| Ok(vec![parsed(&input.text)]))).await
}

async fn send_email(app: &TestApp, secret: Option<&str>, email: Value) -> TestResponse {
    let mut builder = Request::post(WEBHOOK).header(header::CONTENT_TYPE, "application/json");
    if let Some(secret) = secret {
        builder = builder.header("X-Webhook-Secret", secret);
    }
    app.send(
        builder
            .body(Body::from(email.to_string()))
            .expect("valid request"),
    )
    .await
}

#[tokio::test]
async fn bad_secret_or_unknown_sender_is_rejected() {
    let app = email_app().await;
    let email = json!({ "from": "me@example.com", "subject": "buy milk" });

    for secret in [None, Some("wrong")] {
        send_email(&app, secret, email.clone())
            .await
            .expect_error(StatusCode::UNAUTHORIZED, ErrorCode::Unauthorized);
    }
    send_email(
        &app,
        Some(SECRET),
        json!({ "from": "Mallory <mallory@example.net>", "subject": "buy milk" }),
    )
    .await
    .expect_error(StatusCode::UNAUTHORIZED, ErrorCode::Unauthorized);

    assert!(app.state().await.items.is_empty());
}

#[tokio::test]
async fn allowed_sender_is_captured_with_a_cut_body() {
    let app = email_app().await;
    let body = "x".repeat(3_000);

    let response: CaptureResponse = send_email(
        &app,
        Some(SECRET),
        json!({ "from": "Dane <ME@Example.com>", "subject": "Notes", "body": body }),
    )
    .await
    .expect_status(StatusCode::CREATED)
    .json();

    let [item] = response.items.as_slice() else {
        panic!("expected one item: {response:?}");
    };
    let raw = item.raw_input.as_deref().expect("raw text is saved");
    assert_eq!(raw, format!("Notes\n\n{}", "x".repeat(2_000)));
}

#[tokio::test]
async fn email_is_not_found_when_not_configured() {
    let app = TestApp::new().await;

    send_email(&app, Some(SECRET), json!({ "from": "me@example.com" }))
        .await
        .expect_error(StatusCode::NOT_FOUND, ErrorCode::NotFound);
}
