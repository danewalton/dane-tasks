mod common;

use axum::http::{Method, StatusCode};
use chrono::TimeDelta;
use serde_json::json;

use common::{TestApp, request};
use dane_tasks_shared::{ErrorCode, Item, ItemId, Priority, SearchItemsResponse, Timestamp};

#[tokio::test]
async fn search_matches_titles_and_notes_in_all_lists_and_recent_completions() {
    let app = TestApp::new().await;
    let inbox = app.inbox().await;
    let other = app.create_list("Other").await;
    let title_match = app
        .create_item(json!({
            "list_id": inbox.id, "title": "Call DENTIST"
        }))
        .await;
    let notes_match = app
        .create_item(json!({
            "list_id": other.id, "title": "Appointment", "notes": "ask dentist about cleaning"
        }))
        .await;
    let recent = app
        .create_item(json!({
            "list_id": other.id, "title": "Dentist paperwork"
        }))
        .await;
    let old = app
        .create_item(json!({
            "list_id": inbox.id, "title": "Old dentist visit"
        }))
        .await;
    app.create_item(json!({ "list_id": inbox.id, "title": "Unrelated" }))
        .await;
    for (id, age) in [(&recent.id, 29), (&old.id, 31)] {
        sqlx::query("UPDATE items SET completed_at = ? WHERE id = ?")
            .bind(
                Timestamp::now()
                    .checked_sub(TimeDelta::days(age))
                    .expect("in range"),
            )
            .bind(id)
            .execute(app.db())
            .await
            .expect("set completion");
    }

    let response: SearchItemsResponse = app
        .get("/api/items?q=%20dentist%20")
        .await
        .expect_status(StatusCode::OK)
        .json();
    assert_eq!(response.items.len(), 3);
    assert!(response.items.contains(&title_match));
    assert!(response.items.contains(&notes_match));
    assert_eq!(
        response.items.last().expect("completed result").id,
        recent.id
    );
    assert!(!response.items.contains(&old));

    let empty: SearchItemsResponse = app
        .get("/api/items?q=missing")
        .await
        .expect_status(StatusCode::OK)
        .json();
    assert!(empty.items.is_empty());
}

#[tokio::test]
async fn search_uses_literal_text_and_standard_auth_and_errors() {
    let app = TestApp::new().await;
    let inbox = app.inbox().await;
    let literal = app
        .create_item(json!({
            "list_id": inbox.id, "title": "100%_ + café's \\ notes"
        }))
        .await;
    app.create_item(json!({ "list_id": inbox.id, "title": "100 percent" }))
        .await;
    let response: SearchItemsResponse = app
        .get("/api/items?q=100%25_%20%2B%20caf%C3%A9%27s%20%5C")
        .await
        .expect_status(StatusCode::OK)
        .json();
    assert_eq!(response.items, [literal]);

    for uri in [
        "/api/items",
        "/api/items?q=",
        "/api/items?q=%20%20",
        "/api/items?q=x&q=y",
    ] {
        app.get(uri)
            .await
            .expect_error(StatusCode::BAD_REQUEST, ErrorCode::InvalidRequest);
    }
    for token in [None, Some("wrong")] {
        app.send(request(Method::GET, "/api/items?q=x", token, None))
            .await
            .expect_error(StatusCode::UNAUTHORIZED, ErrorCode::Unauthorized);
    }
}

async fn set_notified_at(app: &TestApp, id: &ItemId, notified_at: &str) {
    sqlx::query("UPDATE items SET notified_at = ? WHERE id = ?")
        .bind(notified_at)
        .bind(id)
        .execute(app.db())
        .await
        .expect("set notified_at");
}

fn timestamp(value: &str) -> Timestamp {
    value.parse().expect("valid timestamp")
}

#[tokio::test]
async fn create_item_fills_defaults() {
    let app = TestApp::new().await;
    let inbox = app.inbox().await;
    let before = Timestamp::now();

    let item = app
        .create_item(json!({ "list_id": inbox.id, "title": " Buy milk " }))
        .await;

    assert_eq!(item.list_id, inbox.id);
    assert_eq!(item.title, "Buy milk");
    assert_eq!(item.notes, "");
    assert_eq!(item.section_id, None);
    assert_eq!(item.raw_input, None);
    assert_eq!(item.due_at, None);
    assert_eq!(item.remind_at, None);
    assert_eq!(item.priority, Priority::NONE);
    assert_eq!(item.sort_order, 0);
    assert_eq!(item.completed_at, None);
    assert_eq!(item.notified_at, None);
    assert!(item.created_at >= before && item.created_at <= Timestamp::now());
    assert_eq!(item.updated_at, item.created_at);
}

#[tokio::test]
async fn create_item_converts_times_to_utc() {
    let app = TestApp::new().await;
    let list = app.create_list("Errands").await;
    let section = app.create_section(&list, "Calls").await;

    let response = app
        .post(
            "/api/items",
            json!({
                "list_id": list.id,
                "section_id": section.id,
                "title": "Call dentist",
                "notes": "Ask about Friday",
                "due_at": "2026-12-11T09:00:00-08:00",
                "remind_at": "2026-12-10T14:00:00.750-08:00",
                "priority": 3,
            }),
        )
        .await
        .expect_status(StatusCode::CREATED);

    assert_eq!(response.body["due_at"], "2026-12-11T17:00:00Z");
    assert_eq!(response.body["remind_at"], "2026-12-10T22:00:00Z");
    assert_eq!(response.body["notified_at"], json!(null));
    let item: Item = response.json();
    assert_eq!(item.section_id, Some(section.id));
    assert_eq!(item.notes, "Ask about Friday");
    assert_eq!(item.priority, Priority::HIGH);
}

#[tokio::test]
async fn create_item_rejects_bad_input() {
    let app = TestApp::new().await;
    let inbox = app.inbox().await;
    let other = app.create_list("Other").await;
    let other_section = app.create_section(&other, "Elsewhere").await;

    let bad_requests = [
        ("empty title", json!({ "list_id": inbox.id, "title": "  " })),
        ("no title", json!({ "list_id": inbox.id })),
        (
            "priority too high",
            json!({ "list_id": inbox.id, "title": "x", "priority": 4 }),
        ),
        (
            "bad timestamp",
            json!({ "list_id": inbox.id, "title": "x", "due_at": "tomorrow" }),
        ),
        (
            "section in another list",
            json!({ "list_id": inbox.id, "section_id": other_section.id, "title": "x" }),
        ),
    ];
    for (name, body) in bad_requests {
        let response = app.post("/api/items", body).await;
        assert_eq!(
            response.status,
            StatusCode::BAD_REQUEST,
            "case {name}: {}",
            response.body
        );
    }

    app.post("/api/items", json!({ "list_id": "missing", "title": "x" }))
        .await
        .expect_error(StatusCode::NOT_FOUND, ErrorCode::NotFound);
    app.post(
        "/api/items",
        json!({ "list_id": inbox.id, "section_id": "missing", "title": "x" }),
    )
    .await
    .expect_error(StatusCode::NOT_FOUND, ErrorCode::NotFound);

    assert!(app.state().await.items.is_empty());
}

#[tokio::test]
async fn patch_item_changes_only_sent_fields() {
    let app = TestApp::new().await;
    let inbox = app.inbox().await;
    let item = app
        .create_item(json!({
            "list_id": inbox.id,
            "title": "Call dentist",
            "notes": "Old notes",
            "due_at": "2026-12-11T17:00:00Z",
            "priority": 1,
        }))
        .await;
    let uri = format!("/api/items/{}", item.id);

    let updated: Item = app
        .patch(
            &uri,
            json!({ "title": "Call the dentist", "due_at": null, "priority": 2, "sort_order": 4 }),
        )
        .await
        .expect_status(StatusCode::OK)
        .json();

    assert_eq!(updated.title, "Call the dentist");
    assert_eq!(updated.due_at, None);
    assert_eq!(updated.priority, Priority::MEDIUM);
    assert_eq!(updated.sort_order, 4);
    assert_eq!(updated.notes, "Old notes");
    assert_eq!(updated.created_at, item.created_at);
    assert!(updated.updated_at >= item.updated_at);

    app.patch(&uri, json!({ "title": "" }))
        .await
        .expect_error(StatusCode::BAD_REQUEST, ErrorCode::InvalidRequest);
    app.patch(&uri, json!({ "priority": 9 }))
        .await
        .expect_error(StatusCode::BAD_REQUEST, ErrorCode::InvalidRequest);
    app.patch("/api/items/missing", json!({ "title": "x" }))
        .await
        .expect_error(StatusCode::NOT_FOUND, ErrorCode::NotFound);
}

#[tokio::test]
async fn patch_item_keeps_section_in_the_items_list() {
    let app = TestApp::new().await;
    let home = app.create_list("Home").await;
    let kitchen = app.create_section(&home, "Kitchen").await;
    let work = app.create_list("Work").await;
    let desk = app.create_section(&work, "Desk").await;
    let item = app
        .create_item(json!({ "list_id": home.id, "section_id": kitchen.id, "title": "Clean" }))
        .await;
    let uri = format!("/api/items/{}", item.id);

    // A section from another list is rejected.
    app.patch(&uri, json!({ "section_id": desk.id }))
        .await
        .expect_error(StatusCode::BAD_REQUEST, ErrorCode::InvalidRequest);
    app.patch(
        &uri,
        json!({ "list_id": work.id, "section_id": kitchen.id }),
    )
    .await
    .expect_error(StatusCode::BAD_REQUEST, ErrorCode::InvalidRequest);
    app.patch(&uri, json!({ "list_id": "missing" }))
        .await
        .expect_error(StatusCode::NOT_FOUND, ErrorCode::NotFound);

    // Moving to another list without a section leaves the old section behind.
    let moved: Item = app
        .patch(&uri, json!({ "list_id": work.id }))
        .await
        .expect_status(StatusCode::OK)
        .json();
    assert_eq!(moved.list_id, work.id);
    assert_eq!(moved.section_id, None);

    let placed: Item = app
        .patch(
            &uri,
            json!({ "list_id": home.id, "section_id": kitchen.id }),
        )
        .await
        .expect_status(StatusCode::OK)
        .json();
    assert_eq!(placed.list_id, home.id);
    assert_eq!(placed.section_id, Some(kitchen.id.clone()));

    // Sending the same list keeps the section.
    let same_list: Item = app
        .patch(
            &uri,
            json!({ "list_id": home.id, "title": "Clean kitchen" }),
        )
        .await
        .expect_status(StatusCode::OK)
        .json();
    assert_eq!(same_list.section_id, Some(kitchen.id.clone()));

    let unsectioned: Item = app
        .patch(&uri, json!({ "section_id": null }))
        .await
        .expect_status(StatusCode::OK)
        .json();
    assert_eq!(unsectioned.section_id, None);
}

#[tokio::test]
async fn new_remind_at_clears_notified_at() {
    let app = TestApp::new().await;
    let inbox = app.inbox().await;
    let item = app
        .create_item(json!({
            "list_id": inbox.id,
            "title": "Call dentist",
            "remind_at": "2026-12-10T22:00:00Z",
        }))
        .await;
    let uri = format!("/api/items/{}", item.id);
    let sent = timestamp("2026-12-10T22:00:05Z");
    set_notified_at(&app, &item.id, "2026-12-10T22:00:05Z").await;

    // Other changes, including the same remind_at, keep the reminder marked as sent.
    let unchanged: Item = app
        .patch(
            &uri,
            json!({ "title": "Call the dentist", "remind_at": "2026-12-10T14:00:00-08:00" }),
        )
        .await
        .expect_status(StatusCode::OK)
        .json();
    assert_eq!(unchanged.notified_at, Some(sent));

    let rescheduled: Item = app
        .patch(&uri, json!({ "remind_at": "2026-12-11T22:00:00Z" }))
        .await
        .expect_status(StatusCode::OK)
        .json();
    assert_eq!(
        rescheduled.remind_at,
        Some(timestamp("2026-12-11T22:00:00Z"))
    );
    assert_eq!(rescheduled.notified_at, None);

    set_notified_at(&app, &item.id, "2026-12-11T22:00:05Z").await;
    let cleared: Item = app
        .patch(&uri, json!({ "remind_at": null }))
        .await
        .expect_status(StatusCode::OK)
        .json();
    assert_eq!(cleared.remind_at, None);
    assert_eq!(cleared.notified_at, None);
}

#[tokio::test]
async fn complete_and_reopen_item() {
    let app = TestApp::new().await;
    let inbox = app.inbox().await;
    let item = app
        .create_item(json!({ "list_id": inbox.id, "title": "Buy milk" }))
        .await;
    let before = Timestamp::now();

    let completed: Item = app
        .post(&format!("/api/items/{}/complete", item.id), json!({}))
        .await
        .expect_status(StatusCode::OK)
        .json();
    let completed_at = completed.completed_at.expect("completed_at is set");
    assert!(completed_at >= before && completed_at <= Timestamp::now());
    assert_eq!(completed.updated_at, completed_at);

    let reopened: Item = app
        .patch(
            &format!("/api/items/{}", item.id),
            json!({ "completed_at": null }),
        )
        .await
        .expect_status(StatusCode::OK)
        .json();
    assert_eq!(reopened.completed_at, None);

    app.post("/api/items/missing/complete", json!({}))
        .await
        .expect_error(StatusCode::NOT_FOUND, ErrorCode::NotFound);
}

#[tokio::test]
async fn snooze_moves_the_reminder_and_clears_notified_at() {
    let app = TestApp::new().await;
    let inbox = app.inbox().await;
    let item = app
        .create_item(json!({
            "list_id": inbox.id,
            "title": "Stretch",
            "remind_at": "2026-12-10T22:00:00Z",
        }))
        .await;
    let uri = format!("/api/items/{}/snooze", item.id);
    set_notified_at(&app, &item.id, "2026-12-10T22:00:05Z").await;

    let before = Timestamp::now();
    let snoozed: Item = app
        .post(&uri, json!({ "minutes": 60 }))
        .await
        .expect_status(StatusCode::OK)
        .json();
    let hour = TimeDelta::minutes(60);
    let remind_at = snoozed.remind_at.expect("remind_at is set");
    assert!(remind_at >= before.checked_add(hour).expect("in range"));
    assert!(remind_at <= Timestamp::now().checked_add(hour).expect("in range"));
    assert_eq!(snoozed.notified_at, None);

    set_notified_at(&app, &item.id, "2026-12-10T23:00:05Z").await;
    let until: Item = app
        .post(&uri, json!({ "until": "2026-12-12T08:30:00-08:00" }))
        .await
        .expect_status(StatusCode::OK)
        .json();
    assert_eq!(until.remind_at, Some(timestamp("2026-12-12T16:30:00Z")));
    assert_eq!(until.notified_at, None);
}

#[tokio::test]
async fn snooze_needs_exactly_one_valid_time() {
    let app = TestApp::new().await;
    let inbox = app.inbox().await;
    let item = app
        .create_item(json!({ "list_id": inbox.id, "title": "Stretch" }))
        .await;
    let uri = format!("/api/items/{}/snooze", item.id);

    for body in [
        json!({}),
        json!({ "minutes": 0 }),
        json!({ "minutes": -5 }),
        json!({ "minutes": 10, "until": "2026-12-12T16:30:00Z" }),
        json!({ "until": "soon" }),
    ] {
        let response = app.post(&uri, body.clone()).await;
        assert_eq!(
            response.status,
            StatusCode::BAD_REQUEST,
            "body {body}: {}",
            response.body
        );
    }

    app.post("/api/items/missing/snooze", json!({ "minutes": 5 }))
        .await
        .expect_error(StatusCode::NOT_FOUND, ErrorCode::NotFound);
}

#[tokio::test]
async fn delete_item() {
    let app = TestApp::new().await;
    let inbox = app.inbox().await;
    let item = app
        .create_item(json!({ "list_id": inbox.id, "title": "Buy milk" }))
        .await;
    let uri = format!("/api/items/{}", item.id);

    app.delete(&uri).await.expect_status(StatusCode::NO_CONTENT);
    assert!(app.state().await.items.is_empty());

    app.delete(&uri)
        .await
        .expect_error(StatusCode::NOT_FOUND, ErrorCode::NotFound);
}
