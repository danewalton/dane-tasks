mod common;

use axum::body::Body;
use axum::http::{Request, StatusCode, header};
use chrono::TimeDelta;
use serde_json::{Value, json};
use wiremock::matchers::method;
use wiremock::{Mock, MockServer, ResponseTemplate};

use common::{TestApp, TestResponse, parsed, parser, test_config};
use dane_tasks_shared::{ErrorCode, SearchItemsResponse, Timestamp};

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
        for text in ["buy milk", "/find milk"] {
            send_update(&app, secret, text_update(CHAT_ID, text))
                .await
                .expect_error(StatusCode::UNAUTHORIZED, ErrorCode::Unauthorized);
        }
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
    send_update(&app, Some(SECRET), text_update(CHAT_ID + 1, "/find milk"))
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
async fn repeating_text_and_duplicate_done_taps_schedule_one_successor() {
    let (app, server) = telegram_app().await;
    send_update(
        &app,
        Some(SECRET),
        text_update(CHAT_ID, "Water every Monday"),
    )
    .await
    .expect_status(StatusCode::OK);
    let saved = app.state().await.items.remove(0);
    assert_eq!(
        saved.recurrence,
        Some(dane_tasks_shared::Recurrence::Weekly)
    );
    let replies = bot_calls(&server, "sendMessage").await;
    assert!(
        replies[0]["text"]
            .as_str()
            .expect("text")
            .contains("repeats weekly")
    );
    for _ in 0..2 {
        send_update(
            &app,
            Some(SECRET),
            button_update(CHAT_ID, &format!("done:{}", saved.id)),
        )
        .await
        .expect_status(StatusCode::OK);
    }
    let items = app.state().await.items;
    assert_eq!(items.len(), 2);
    let next = items
        .iter()
        .find(|item| item.completed_at.is_none())
        .expect("open successor");
    assert!(next.due_at > saved.due_at);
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
async fn find_searches_titles_notes_and_recent_completed_across_lists() {
    let (app, server) = telegram_app().await;
    let inbox = app.inbox().await;
    let other = app.create_list("Other").await;
    let title_match = app
        .create_item(json!({ "list_id": inbox.id, "title": "Call DENTIST" }))
        .await;
    let notes_match = app
        .create_item(json!({
            "list_id": other.id, "title": "Appointment", "notes": "ask dentist about cleaning"
        }))
        .await;
    let recent = app
        .create_item(json!({ "list_id": other.id, "title": "Dentist paperwork" }))
        .await;
    let old = app
        .create_item(json!({ "list_id": inbox.id, "title": "Old dentist visit" }))
        .await;
    let unrelated = app
        .create_item(json!({ "list_id": inbox.id, "title": "Unrelated" }))
        .await;
    sqlx::query("UPDATE items SET raw_input = 'dentist' WHERE id = ?")
        .bind(&unrelated.id)
        .execute(app.db())
        .await
        .expect("set raw input");
    for (id, age) in [(&recent.id, 29), (&old.id, 31)] {
        sqlx::query("UPDATE items SET completed_at = ? WHERE id = ?")
            .bind(
                Timestamp::now()
                    .checked_sub(TimeDelta::days(age))
                    .expect("completion time is in range"),
            )
            .bind(id)
            .execute(app.db())
            .await
            .expect("set completion");
    }

    send_update(
        &app,
        Some(SECRET),
        text_update(CHAT_ID, "/find@my_bot  dEnTiSt \n"),
    )
    .await
    .expect_status(StatusCode::OK);

    let calls = bot_calls(&server, "sendMessage").await;
    assert_eq!(calls.len(), 1);
    let text = calls[0]["text"].as_str().expect("reply text");
    assert!(text.starts_with("Search results (3):"), "{text}");
    for item in [&title_match, &notes_match] {
        assert!(text.contains(&item.title), "{text}");
        assert!(text.find(&item.title) < text.find(&recent.title), "{text}");
    }
    assert!(text.contains("Dentist paperwork (completed)"), "{text}");
    assert!(
        !text.contains(&old.title) && !text.contains(&unrelated.title),
        "{text}"
    );
    let buttons = calls[0]["reply_markup"]["inline_keyboard"]
        .as_array()
        .expect("inline keyboard");
    let api: SearchItemsResponse = app
        .get("/api/items?q=dentist")
        .await
        .expect_status(StatusCode::OK)
        .json();
    let expected: Vec<_> = api
        .items
        .iter()
        .filter(|item| item.completed_at.is_none())
        .map(|item| format!("done:{}", item.id))
        .collect();
    let actual: Vec<_> = buttons
        .iter()
        .map(|row| row[0]["callback_data"].as_str().expect("callback data"))
        .collect();
    assert_eq!(actual, expected);
    let count: i64 = sqlx::query_scalar("SELECT COUNT(*) FROM items")
        .fetch_one(app.db())
        .await
        .expect("count items");
    assert_eq!(count, 5);
}

#[tokio::test]
async fn find_literal_query_matches_url_encoded_api_and_completed_has_no_button() {
    let (app, server) = telegram_app().await;
    let inbox = app.inbox().await;
    let literal = app
        .create_item(json!({
            "list_id": inbox.id, "title": "100%_ + café's \\ notes"
        }))
        .await;
    app.create_item(json!({ "list_id": inbox.id, "title": "100 percent" }))
        .await;
    app.post(&format!("/api/items/{}/complete", literal.id), json!({}))
        .await
        .expect_status(StatusCode::OK);
    let api: SearchItemsResponse = app
        .get("/api/items?q=100%25_%20%2B%20caf%C3%A9%27s%20%5C")
        .await
        .expect_status(StatusCode::OK)
        .json();
    assert_eq!(api.items.len(), 1);
    assert_eq!(api.items[0].id, literal.id);

    send_update(
        &app,
        Some(SECRET),
        text_update(CHAT_ID, "/find 100%_ + café's \\"),
    )
    .await
    .expect_status(StatusCode::OK);

    let calls = bot_calls(&server, "sendMessage").await;
    assert_eq!(calls.len(), 1);
    let text = calls[0]["text"].as_str().expect("reply text");
    assert_eq!(
        text,
        format!("Search results (1):\n• {} (completed)", api.items[0].title)
    );
    assert!(calls[0].get("reply_markup").is_none());
}

#[tokio::test]
async fn find_missing_query_shows_usage_and_commands_are_never_captured() {
    let (app, server) = telegram_app().await;
    for text in ["/find", "/find \t\n", "/find@my_bot", "/FIND@my_bot \n"] {
        send_update(&app, Some(SECRET), text_update(CHAT_ID, text))
            .await
            .expect_status(StatusCode::OK);
    }
    let calls = bot_calls(&server, "sendMessage").await;
    assert_eq!(calls.len(), 4);
    for call in &calls {
        assert!(
            call["text"]
                .as_str()
                .expect("reply text")
                .starts_with("Usage: /find <text>")
        );
        assert!(call.get("reply_markup").is_none());
    }
    for text in ["/unknown", "/", "/ \n", "/find absent"] {
        send_update(&app, Some(SECRET), text_update(CHAT_ID, text))
            .await
            .expect_status(StatusCode::OK);
    }
    let calls = bot_calls(&server, "sendMessage").await;
    assert_eq!(
        calls.last().expect("search reply")["text"],
        "No matching tasks found."
    );
    assert!(app.state().await.items.is_empty());
}

#[tokio::test]
async fn find_database_error_is_not_reported_as_no_results() {
    let (app, server) = telegram_app().await;
    app.db().close().await;

    send_update(&app, Some(SECRET), text_update(CHAT_ID, "/find milk"))
        .await
        .expect_error(StatusCode::INTERNAL_SERVER_ERROR, ErrorCode::Internal);

    assert!(bot_calls(&server, "sendMessage").await.is_empty());
}

#[tokio::test]
async fn find_explains_truncation_and_stays_within_telegram_limits() {
    let (app, server) = telegram_app().await;
    let inbox = app.inbox().await;
    for _ in 0..21 {
        app.create_item(json!({
            "list_id": inbox.id,
            "title": format!("needle {}", "🌱".repeat(300)),
            "due_at": "2026-12-10T09:00:00Z"
        }))
        .await;
    }
    send_update(&app, Some(SECRET), text_update(CHAT_ID, "/find needle"))
        .await
        .expect_status(StatusCode::OK);

    let calls = bot_calls(&server, "sendMessage").await;
    assert_eq!(calls.len(), 1);
    let text = calls[0]["text"].as_str().expect("reply text");
    assert!(text.encode_utf16().count() <= 4096);
    assert!(text.contains("1 more (showing first 20 results)"), "{text}");
    assert!(text.contains("Long titles shortened."), "{text}");
    assert_eq!(text.matches("\n• ").count(), 20);
    let buttons = calls[0]["reply_markup"]["inline_keyboard"]
        .as_array()
        .expect("inline keyboard");
    assert_eq!(buttons.len(), 20);
    for row in buttons {
        assert!(
            row[0]["callback_data"]
                .as_str()
                .expect("callback data")
                .len()
                <= 64
        );
    }
}

#[tokio::test]
async fn telegram_is_not_found_when_not_configured() {
    let app = TestApp::new().await;

    send_update(&app, Some(SECRET), text_update(CHAT_ID, "buy milk"))
        .await
        .expect_error(StatusCode::NOT_FOUND, ErrorCode::NotFound);
}
