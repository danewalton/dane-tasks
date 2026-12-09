mod common;

use axum::body::Body;
use axum::http::{Request, StatusCode, header};
use serde_json::{Value, json};
use wiremock::matchers::method;
use wiremock::{Mock, MockServer, ResponseTemplate};

use common::{TestApp, TestResponse, parsed, parser, test_config};
use dane_tasks_shared::ErrorCode;

const CHAT_ID: i64 = 4242;
const SECRET: &str = "telegram-secret";
const BOT_TOKEN: &str = "123:bot-token";
const WEBHOOK: &str = "/api/webhooks/telegram";

/// The app with Telegram enabled, sending bot calls to a local mock server.
async fn telegram_app() -> (TestApp, MockServer) {
    let server = MockServer::start().await;
    Mock::given(method("POST"))
        .respond_with(ResponseTemplate::new(200).set_body_json(json!({ "ok": true })))
        .mount(&server)
        .await;

    let chat_id = CHAT_ID.to_string();
    let config = test_config(&[
        ("TELEGRAM_BOT_TOKEN", BOT_TOKEN),
        ("TELEGRAM_WEBHOOK_SECRET", SECRET),
        ("TELEGRAM_ALLOWED_CHAT_ID", &chat_id),
        ("TELEGRAM_API_BASE", &server.uri()),
    ]);
    let app = TestApp::with_parser(
        config,
        parser(|input| {
            Ok(input
                .text
                .split(',')
                .map(|part| parsed(part.trim()))
                .collect())
        }),
    )
    .await;
    (app, server)
}

async fn send_update(app: &TestApp, secret: Option<&str>, update: Value) -> TestResponse {
    let mut builder = Request::post(WEBHOOK).header(header::CONTENT_TYPE, "application/json");
    if let Some(secret) = secret {
        builder = builder.header("X-Telegram-Bot-Api-Secret-Token", secret);
    }
    app.send(
        builder
            .body(Body::from(update.to_string()))
            .expect("valid request"),
    )
    .await
}

fn text_update(chat_id: i64, text: &str) -> Value {
    json!({
        "update_id": 1,
        "message": { "message_id": 7, "chat": { "id": chat_id }, "text": text },
    })
}

fn button_update(chat_id: i64, data: &str) -> Value {
    json!({
        "update_id": 2,
        "callback_query": {
            "id": "query-1",
            "data": data,
            "message": { "message_id": 8, "chat": { "id": chat_id } },
        },
    })
}

/// Bodies of the bot calls made to `method`, in order.
async fn bot_calls(server: &MockServer, method: &str) -> Vec<Value> {
    let path = format!("/bot{BOT_TOKEN}/{method}");
    server
        .received_requests()
        .await
        .expect("request recording is on")
        .into_iter()
        .filter(|request| request.url.path() == path)
        .map(|request| request.body_json().expect("bot call body is JSON"))
        .collect()
}

#[tokio::test]
async fn bad_or_missing_secret_is_rejected() {
    let (app, server) = telegram_app().await;

    for secret in [None, Some("wrong"), Some("")] {
        send_update(&app, secret, text_update(CHAT_ID, "buy milk"))
            .await
            .expect_error(StatusCode::UNAUTHORIZED, ErrorCode::Unauthorized);
    }

    assert!(app.state().await.items.is_empty());
    assert!(
        server
            .received_requests()
            .await
            .unwrap_or_default()
            .is_empty()
    );
}

#[tokio::test]
async fn other_chats_are_ignored() {
    let (app, server) = telegram_app().await;

    send_update(&app, Some(SECRET), text_update(CHAT_ID + 1, "buy milk"))
        .await
        .expect_status(StatusCode::OK);
    send_update(&app, Some(SECRET), button_update(CHAT_ID + 1, "undo:x"))
        .await
        .expect_status(StatusCode::OK);

    assert!(app.state().await.items.is_empty());
    assert!(
        server
            .received_requests()
            .await
            .unwrap_or_default()
            .is_empty()
    );
}

#[tokio::test]
async fn text_is_captured_and_undo_removes_it() {
    let (app, server) = telegram_app().await;
    let inbox = app.inbox().await;
    let kept = app
        .create_item(json!({ "list_id": inbox.id, "title": "keep me" }))
        .await;

    send_update(
        &app,
        Some(SECRET),
        text_update(CHAT_ID, "buy milk, call mom"),
    )
    .await
    .expect_status(StatusCode::OK);

    let items = app.state().await.items;
    assert_eq!(items.len(), 3);
    assert!(
        items.iter().any(|item| item.title == "buy milk"
            && item.raw_input.as_deref() == Some("buy milk, call mom"))
    );

    let sent = bot_calls(&server, "sendMessage").await;
    let [reply] = sent.as_slice() else {
        panic!("expected one reply: {sent:?}");
    };
    assert_eq!(reply["chat_id"], CHAT_ID);
    let text = reply["text"].as_str().expect("reply text");
    assert!(
        text.contains("buy milk") && text.contains("call mom"),
        "{text}"
    );
    let undo = reply["reply_markup"]["inline_keyboard"][0][0]["callback_data"]
        .as_str()
        .expect("undo button");
    assert!(undo.starts_with("undo:") && undo.len() <= 64, "{undo}");

    send_update(&app, Some(SECRET), button_update(CHAT_ID, undo))
        .await
        .expect_status(StatusCode::OK);

    let items = app.state().await.items;
    let ids: Vec<_> = items.iter().map(|item| &item.id).collect();
    assert_eq!(ids, [&kept.id]);
    let answers = bot_calls(&server, "answerCallbackQuery").await;
    assert_eq!(answers.len(), 1);
    assert_eq!(answers[0]["callback_query_id"], "query-1");
    assert_eq!(answers[0]["text"], "Removed 2 items.");
}

#[tokio::test]
async fn inbox_command_lists_items_and_done_completes_one() {
    let (app, server) = telegram_app().await;
    let inbox = app.inbox().await;
    let item = app
        .create_item(json!({ "list_id": inbox.id, "title": "water plants" }))
        .await;

    send_update(&app, Some(SECRET), text_update(CHAT_ID, "/inbox"))
        .await
        .expect_status(StatusCode::OK);

    let sent = bot_calls(&server, "sendMessage").await;
    let [reply] = sent.as_slice() else {
        panic!("expected one reply: {sent:?}");
    };
    assert!(
        reply["text"]
            .as_str()
            .is_some_and(|text| text.contains("water plants"))
    );
    let done = format!("done:{}", item.id.as_str());
    assert_eq!(
        reply["reply_markup"]["inline_keyboard"][0][0]["callback_data"],
        done.as_str()
    );

    send_update(&app, Some(SECRET), button_update(CHAT_ID, &done))
        .await
        .expect_status(StatusCode::OK);

    let items = app.state().await.items;
    assert!(items[0].completed_at.is_some());
    // Commands are not captured as items.
    assert_eq!(items.len(), 1);
}

#[tokio::test]
async fn telegram_is_not_found_when_not_configured() {
    let app = TestApp::new().await;

    send_update(&app, Some(SECRET), text_update(CHAT_ID, "buy milk"))
        .await
        .expect_error(StatusCode::NOT_FOUND, ErrorCode::NotFound);
}
