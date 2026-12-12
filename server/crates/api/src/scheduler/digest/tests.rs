use std::sync::Arc;

use axum::body::Body;
use axum::http::{Request, StatusCode};
use serde_json::{Value, json};
use tower::ServiceExt as _;
use wiremock::matchers::{method, path};
use wiremock::{Mock, MockServer, ResponseTemplate};

use super::*;
use crate::apns::Delivery;
use crate::apns::fake::{Answer, FakeSender};
use crate::{Config, db, router};

fn config(telegram_url: Option<&str>) -> Config {
    Config::from_lookup(|name| {
        Some(
            match name {
                "DATABASE_URL" => "sqlite::memory:",
                "API_TOKEN" => "api",
                "LLM_API_BASE" => "http://127.0.0.1:9",
                "LLM_API_KEY" => "key",
                "DAILY_DIGEST_TIME" => "01:30",
                "DEFAULT_TIMEZONE" => "America/Los_Angeles",
                "TELEGRAM_API_BASE" => telegram_url?,
                "TELEGRAM_BOT_TOKEN" if telegram_url.is_some() => "bot",
                "TELEGRAM_WEBHOOK_SECRET" if telegram_url.is_some() => "hook",
                "TELEGRAM_ALLOWED_CHAT_ID" if telegram_url.is_some() => "42",
                _ => return None,
            }
            .to_owned(),
        )
    })
    .expect("config")
}

async fn run(state: &AppState, now: &str) {
    tick(
        state,
        state.config.daily_digest_time.expect("digest enabled"),
        now.parse().expect("instant"),
    )
    .await
    .expect("digest tick");
}

async fn item(db: &SqlitePool, id: &str, title: &str, due: Option<&str>, done: Option<&str>) {
    sqlx::query(
        "INSERT INTO items (list_id, id, title, created_at, updated_at, due_at, completed_at)
                 SELECT id, ?, ?, '2026-03-01T10:00:00Z', '2026-03-01T10:00:00Z', ?, ?
                 FROM lists WHERE name = 'Inbox'",
    )
    .bind(id)
    .bind(title)
    .bind(due)
    .bind(done)
    .execute(db)
    .await
    .expect("seed item");
}

async fn device(db: &SqlitePool, token: &str) {
    sqlx::query("INSERT INTO device_tokens VALUES (?, 'sandbox', '2026-03-01T10:00:00Z')")
        .bind(token)
        .execute(db)
        .await
        .expect("seed registration");
}

#[tokio::test]
async fn telegram_digest_retries_rejections_and_its_buttons_complete_the_selected_task() {
    let server = MockServer::start().await;
    let db = db::connect("sqlite::memory:").await.expect("database");
    let state = AppState::new(db.clone(), config(Some(&server.uri())));
    let overdue = "01JF0B2C3D4E5F6G7H8J9K0M1N";
    let today = "01JF0B2C3D4E5F6G7H8J9K0M1P";
    let start = "2026-03-08T08:00:00Z";
    let end = "2026-03-09T07:00:00Z"; // 23-hour local day.
    item(
        &db,
        overdue,
        "Call dentist",
        Some("2026-03-08T07:59:59Z"),
        None,
    )
    .await;
    item(&db, today, "Buy milk", Some(start), None).await;
    item(&db, "future", "Tomorrow", Some(end), None).await;
    item(&db, "done", "Completed", Some(start), Some(start)).await;
    item(&db, "undated", "Whenever", None, None).await;

    let digest = Digest::load(
        &db,
        start.parse().expect("start"),
        end.parse().expect("end"),
    )
    .await
    .expect("load");
    let payload: Value = serde_json::from_str(include_str!(
        "../../../../../../ios/DaneTasksKit/Tests/DaneTasksKitTests/Fixtures/apns_digest_payload.json"
    )).expect("iOS fixture");
    assert_eq!(
        serde_json::to_value(Notification::digest(&digest)).expect("payload"),
        payload
    );

    let send = || Mock::given(method("POST")).and(path("/botbot/sendMessage"));
    let reject = send()
        .respond_with(ResponseTemplate::new(200).set_body_json(json!({"ok":false})))
        .mount_as_scoped(&server)
        .await;
    // A configured 02:30 does not exist on this date; catch up at 03:00.
    let at = NaiveTime::from_hms_opt(2, 30, 0).expect("clock time");
    tick(&state, at, "2026-03-08T09:59:59Z".parse().expect("instant"))
        .await
        .expect("not due");
    assert!(
        server
            .received_requests()
            .await
            .expect("requests")
            .is_empty()
    );
    tick(&state, at, "2026-03-08T10:00:00Z".parse().expect("instant"))
        .await
        .expect("known rejection");
    drop(reject);
    Mock::given(method("POST"))
        .respond_with(ResponseTemplate::new(200).set_body_json(json!({"ok":true})))
        .mount(&server)
        .await;
    run(&state, "2026-03-08T10:01:00Z").await;
    run(&state, "2026-03-08T10:02:00Z").await;
    let requests = server.received_requests().await.expect("requests");
    assert_eq!(requests.len(), 2);
    let msg = requests[1].body_json::<Value>().expect("message");
    assert_eq!(msg["chat_id"], 42);
    assert_eq!(
        msg["text"],
        "Morning digest · 1 overdue · 1 today\n1. Overdue: Call dentist\n2. Today: Buy milk"
    );
    let data = &msg["reply_markup"]["inline_keyboard"][1][0]["callback_data"];
    assert_eq!(data, &format!("done:{today}"));
    let update = json!({
        "callback_query": { "id": "query", "data": data, "message": { "chat": { "id": 42 } } }
    });
    let response = router(state)
        .oneshot(
            Request::post("/api/webhooks/telegram")
                .header("x-telegram-bot-api-secret-token", "hook")
                .body(Body::from(update.to_string()))
                .expect("request"),
        )
        .await
        .expect("response");
    assert_eq!(response.status(), StatusCode::OK);
    let completed: Option<String> =
        sqlx::query_scalar("SELECT completed_at FROM items WHERE id = ?")
            .bind(today)
            .fetch_one(&db)
            .await
            .expect("read item");
    assert!(completed.is_some());
}

#[tokio::test]
async fn digest_restart_retries_only_known_failed_destinations_even_on_repeated_local_hour() {
    let dir = tempfile::tempdir().expect("test directory");
    let url = format!(
        "sqlite://{}?mode=rwc",
        dir.path().join("tasks.db").display()
    );
    let db = db::connect(&url).await.expect("database");
    let sender = Arc::new(FakeSender::default());
    for token in ["aa", "bb", "cc", "dd"] {
        device(&db, token).await;
    }
    sender.answer(
        "bb",
        Answer::Reply(Delivery::Transient {
            reason: "Busy".into(),
        }),
    );
    sender.answer(
        "cc",
        Answer::Reply(Delivery::Unknown {
            reason: "Timeout".into(),
        }),
    );
    sender.answer(
        "dd",
        Answer::Reply(Delivery::Stale {
            reason: "Unregistered".into(),
        }),
    );
    let state = AppState::new(db, config(None)).with_push(Some(sender.clone()));
    run(&state, "2026-11-01T08:29:59Z").await;
    assert!(sender.take_pushes().is_empty());
    run(&state, "2026-11-01T08:30:00Z").await;
    assert_eq!(sender.take_pushes().len(), 4);
    state.db.close().await;

    let db = db::connect(&url).await.expect("reopen after restart");
    let state = AppState::new(db, config(None)).with_push(Some(sender.clone()));
    sender.answer("bb", Answer::Reply(Delivery::Sent));
    // Even two schedulers during the repeated 01:30 cannot double-send.
    tokio::join!(
        run(&state, "2026-11-01T09:30:00Z"),
        run(&state, "2026-11-01T09:30:00Z")
    );
    assert_eq!(sender.take_pushes(), [("bb".into(), None)]);
    run(&state, "2026-11-02T09:30:00Z").await;
    assert_eq!(sender.take_pushes().len(), 3); // stale token was removed.
}

#[tokio::test]
async fn digest_shutdown_during_handoff_does_not_send_twice() {
    let db = db::connect("sqlite::memory:").await.expect("db");
    device(&db, "aa").await;
    let sender = Arc::new(FakeSender::default());
    sender.answer("aa", Answer::Hang);
    let mut config = config(None);
    config.daily_digest_time = Some(NaiveTime::MIN);
    let state = AppState::new(db, config).with_push(Some(sender.clone()));
    let cancel = CancellationToken::new();
    let task = spawn(&state, cancel.clone()).expect("digest enabled");
    let wait = Duration::from_secs(10);
    time::timeout(wait, sender.pushed.notified())
        .await
        .expect("send started");
    cancel.cancel();
    time::timeout(wait, task)
        .await
        .expect("cancelled promptly")
        .expect("task stopped");
    sender.answer("aa", Answer::Reply(Delivery::Sent));
    tick(&state, NaiveTime::MIN, Utc::now())
        .await
        .expect("restarted worker");
    assert_eq!(sender.take_pushes(), [("aa".into(), None)]);
}

#[tokio::test]
async fn long_digest_lists_both_groups_and_stays_within_transport_limits() {
    let db = db::connect("sqlite::memory:").await.expect("db");
    let start = "2026-03-08T08:00:00Z";
    let end = "2026-03-09T07:00:00Z";
    let title = "🙂\n".repeat(90);
    for i in 0..22 {
        item(
            &db,
            &format!("old{i}"),
            &title,
            Some("2026-03-08T07:59:59Z"),
            None,
        )
        .await;
    }
    item(&db, "today", "Due today", Some(start), None).await;
    let digest = Digest::load(
        &db,
        start.parse().expect("start"),
        end.parse().expect("end"),
    )
    .await
    .expect("digest");
    assert_eq!(digest.entries.len(), 20);
    let body = digest.body(20);
    assert_eq!(body.lines().count(), 21);
    assert!(body.contains("2. Today: Due today") && body.ends_with("…and 3 more."));
    assert!(
        format!("{}\n{body}", digest.heading())
            .encode_utf16()
            .count()
            < 4096
    );
    let payload = serde_json::to_value(Notification::digest(&digest)).expect("payload");
    assert!(payload.to_string().len() < 4096);
    assert_eq!(payload["aps"]["category"], "DAILY_DIGEST_4");
    assert_eq!(payload["digest_item_ids"][1], "today");
    assert_eq!(payload["aps"]["badge"], 23);
}
