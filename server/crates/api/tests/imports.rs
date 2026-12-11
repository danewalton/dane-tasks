mod common;

use axum::http::{Method, StatusCode};
use serde_json::{Value, json};

use common::{TestApp, request};
use dane_tasks_shared::{ErrorCode, ImportRemindersResponse, Item, Priority};

const URI: &str = "/api/imports/reminders";

fn body(installation_id: &str, reminders: Value) -> Value {
    json!({ "installation_id": installation_id, "reminders": reminders })
}

fn titled(ids: &[&str]) -> Value {
    Value::Array(
        ids.iter()
            .map(|id| json!({ "external_id": id, "title": format!("Task {id}") }))
            .collect(),
    )
}

async fn import(app: &TestApp, body: Value) -> ImportRemindersResponse {
    app.post(URI, body)
        .await
        .expect_status(StatusCode::OK)
        .json()
}

async fn item_count(app: &TestApp) -> i64 {
    sqlx::query_scalar("SELECT COUNT(*) FROM items")
        .fetch_one(app.db())
        .await
        .expect("count items")
}

async fn history_count(app: &TestApp) -> i64 {
    sqlx::query_scalar("SELECT COUNT(*) FROM reminder_imports")
        .fetch_one(app.db())
        .await
        .expect("count import history")
}

async fn all_items(app: &TestApp) -> Vec<Item> {
    sqlx::query_as("SELECT * FROM items ORDER BY id")
        .fetch_all(app.db())
        .await
        .expect("read items")
}

#[tokio::test]
async fn imports_reminders_into_the_inbox() {
    let app = TestApp::new().await;
    let inbox = app.inbox().await;

    let response = import(
        &app,
        body(
            "install-1",
            json!([
                {
                    "external_id": "r1",
                    "title": "  Renew passport  ",
                    "notes": "Photos first",
                    "due_at": "2026-12-12T09:00:00-08:00",
                    "priority": 2
                },
                { "external_id": "r2", "title": "Call mom" }
            ]),
        ),
    )
    .await;

    assert_eq!(response.imported, 2);
    assert_eq!(response.skipped, 0);
    let [first, second] = response.items.as_slice() else {
        panic!("expected two items: {response:?}");
    };

    assert_eq!(first.title, "Renew passport");
    assert_eq!(first.notes, "Photos first");
    assert_eq!(
        first.due_at.map(|due| due.to_string()).as_deref(),
        Some("2026-12-12T17:00:00Z")
    );
    assert_eq!(
        first.priority,
        Priority::try_from(2).expect("valid priority")
    );

    assert_eq!(second.title, "Call mom");
    assert_eq!(second.notes, "");
    assert_eq!(second.due_at, None);
    assert_eq!(second.priority, Priority::default());

    for item in &response.items {
        assert_eq!(item.list_id, inbox.id);
        assert_eq!(item.section_id, None);
        assert_eq!(item.remind_at, None);
        assert_eq!(item.raw_input, None);
        assert_eq!(item.completed_at, None);
    }
    // New tasks all start at sort order 0, so the stored order among them is not the
    // request order.
    let mut stored = all_items(&app).await;
    let mut returned = response.items.clone();
    stored.sort_by(|a, b| a.title.cmp(&b.title));
    returned.sort_by(|a, b| a.title.cmp(&b.title));
    assert_eq!(stored, returned);
}

#[tokio::test]
async fn repeat_import_skips_without_touching_existing_tasks() {
    let app = TestApp::new().await;
    let other = app.create_list("Errands").await;
    let request = body("install-1", titled(&["moved", "edited", "done", "deleted"]));

    let first = import(&app, request.clone()).await;
    assert_eq!(first.imported, 4);
    let [moved, edited, done, deleted] = first.items.as_slice() else {
        panic!("expected four items");
    };

    app.patch(
        &format!("/api/items/{}", moved.id),
        json!({ "list_id": other.id }),
    )
    .await
    .expect_status(StatusCode::OK);
    app.patch(
        &format!("/api/items/{}", edited.id),
        json!({ "title": "Edited", "notes": "changed" }),
    )
    .await
    .expect_status(StatusCode::OK);
    app.call(
        Method::POST,
        &format!("/api/items/{}/complete", done.id),
        None,
    )
    .await
    .expect_status(StatusCode::OK);
    app.delete(&format!("/api/items/{}", deleted.id))
        .await
        .expect_status(StatusCode::NO_CONTENT);

    let before = all_items(&app).await;
    assert_eq!(before.len(), 3);

    let again = import(&app, request).await;
    assert_eq!(again.imported, 0);
    assert_eq!(again.skipped, 4);
    assert!(again.items.is_empty());
    assert_eq!(all_items(&app).await, before);
    assert_eq!(history_count(&app).await, 4);
}

#[tokio::test]
async fn retry_after_a_lost_response_creates_no_duplicates() {
    let app = TestApp::new().await;
    let request = body("install-1", titled(&["a", "b", "c"]));

    let first = import(&app, request.clone()).await;
    let after_first = all_items(&app).await;
    let retry = import(&app, request).await;

    assert_eq!((first.imported, first.skipped), (3, 0));
    assert_eq!((retry.imported, retry.skipped), (0, 3));
    assert_eq!(all_items(&app).await, after_first);
}

#[tokio::test]
async fn repeated_id_in_one_request_is_skipped_after_the_first() {
    let app = TestApp::new().await;

    let response = import(
        &app,
        body(
            "install-1",
            json!([
                { "external_id": "same", "title": "First" },
                { "external_id": "other", "title": "Other" },
                { "external_id": "same", "title": "Second" }
            ]),
        ),
    )
    .await;

    assert_eq!((response.imported, response.skipped), (2, 1));
    let titles: Vec<_> = response.items.iter().map(|item| &item.title).collect();
    assert_eq!(titles, ["First", "Other"]);
    assert_eq!(item_count(&app).await, 2);
}

#[tokio::test]
async fn ids_are_scoped_to_the_installation_and_compared_exactly() {
    let app = TestApp::new().await;

    let first = import(&app, body("install-1", titled(&["r1"]))).await;
    let other_install = import(&app, body("install-2", titled(&["r1"]))).await;
    let padded = import(&app, body("install-1", titled(&[" r1", "R1"]))).await;

    assert_eq!(first.imported, 1);
    assert_eq!(other_install.imported, 1);
    assert_eq!(padded.imported, 2);
    assert_eq!(item_count(&app).await, 4);
}

#[tokio::test(flavor = "multi_thread", worker_threads = 4)]
async fn concurrent_imports_import_each_id_once() {
    let app = TestApp::new().await;
    let a = body("install-1", titled(&["1", "2", "3", "4", "5", "6"]));
    let b = body("install-1", titled(&["4", "5", "6", "7", "8", "9"]));
    let c = body("install-1", titled(&["1", "5", "9", "10"]));

    let (ra, rb, rc, rd) = tokio::join!(
        import(&app, a.clone()),
        import(&app, b),
        import(&app, c),
        import(&app, a),
    );

    let responses = [ra, rb, rc, rd];
    let imported: u32 = responses.iter().map(|r| r.imported).sum();
    let skipped: u32 = responses.iter().map(|r| r.skipped).sum();
    assert_eq!(imported, 10);
    assert_eq!(imported + skipped, 6 + 6 + 4 + 6);
    for response in &responses {
        assert_eq!(response.imported as usize, response.items.len());
    }

    let mut titles: Vec<String> = all_items(&app)
        .await
        .into_iter()
        .map(|item| item.title)
        .collect();
    titles.sort();
    let mut expected: Vec<String> = (1..=10).map(|n| format!("Task {n}")).collect();
    expected.sort();
    assert_eq!(titles, expected);
    assert_eq!(history_count(&app).await, 10);
}

#[tokio::test]
async fn too_many_reminders_are_rejected() {
    let app = TestApp::new().await;
    let ids: Vec<String> = (0..101).map(|n| n.to_string()).collect();
    let ids: Vec<&str> = ids.iter().map(String::as_str).collect();

    app.post(URI, body("install-1", titled(&ids)))
        .await
        .expect_error(StatusCode::BAD_REQUEST, ErrorCode::InvalidRequest);
    assert_eq!(item_count(&app).await, 0);
    assert_eq!(history_count(&app).await, 0);

    let response = import(&app, body("install-1", titled(&ids[..100]))).await;
    assert_eq!(response.imported, 100);
}

#[tokio::test]
async fn one_blank_title_rejects_the_whole_batch() {
    let app = TestApp::new().await;
    let mut reminders = titled(&["a", "b", "c"]);
    reminders[1]["title"] = json!("   ");

    app.post(URI, body("install-1", reminders))
        .await
        .expect_error(StatusCode::BAD_REQUEST, ErrorCode::InvalidRequest);
    assert_eq!(item_count(&app).await, 0);
    assert_eq!(history_count(&app).await, 0);

    let retry = import(&app, body("install-1", titled(&["a", "b", "c"]))).await;
    assert_eq!((retry.imported, retry.skipped), (3, 0));
}

#[tokio::test]
async fn blank_or_oversized_ids_are_rejected() {
    let app = TestApp::new().await;
    let long = "x".repeat(513);
    let max = "x".repeat(512);

    for request in [
        body("", titled(&["a"])),
        body(" \t", titled(&["a"])),
        body(&long, titled(&["a"])),
        body("install-1", titled(&["a", ""])),
        body("install-1", titled(&["a", "  "])),
        body("install-1", titled(&["a", &long])),
    ] {
        app.post(URI, request)
            .await
            .expect_error(StatusCode::BAD_REQUEST, ErrorCode::InvalidRequest);
    }
    assert_eq!(item_count(&app).await, 0);
    assert_eq!(history_count(&app).await, 0);

    let response = import(&app, body(&max, titled(&[&max]))).await;
    assert_eq!(response.imported, 1);
}

#[tokio::test]
async fn bad_priority_is_rejected() {
    let app = TestApp::new().await;

    app.post(
        URI,
        body(
            "install-1",
            json!([{ "external_id": "a", "title": "A", "priority": 9 }]),
        ),
    )
    .await
    .expect_error(StatusCode::BAD_REQUEST, ErrorCode::InvalidRequest);
    assert_eq!(item_count(&app).await, 0);
}

#[tokio::test]
async fn empty_import_returns_zeros() {
    let app = TestApp::new().await;

    let response = import(&app, body("install-1", json!([]))).await;
    assert_eq!(
        response,
        ImportRemindersResponse {
            imported: 0,
            skipped: 0,
            items: Vec::new(),
        }
    );
}

#[tokio::test]
async fn import_requires_the_api_token() {
    let app = TestApp::new().await;

    app.send(request(
        Method::POST,
        URI,
        None,
        Some(body("install-1", titled(&["a"]))),
    ))
    .await
    .expect_error(StatusCode::UNAUTHORIZED, ErrorCode::Unauthorized);
    assert_eq!(item_count(&app).await, 0);
}
