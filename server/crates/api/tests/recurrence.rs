mod common;

use axum::http::StatusCode;
use chrono::{DateTime, Datelike as _, Timelike as _, Utc, Weekday};
use dane_tasks_shared::{CaptureResponse, ErrorCode, Item, Recurrence, Subtask, Timestamp};
use serde_json::json;

use common::{TestApp, parser, test_config};

fn at(s: &str) -> Timestamp {
    s.parse().expect("valid timestamp")
}

#[tokio::test]
async fn parser_timeout_still_creates_monday_in_the_requested_zone() {
    let app = TestApp::with_parser(
        test_config(&[]),
        parser(|_| Err(dane_tasks_api::capture::ParseError::Timeout)),
    )
    .await;
    let text = "Water plants every Monday at 2pm";
    let response: CaptureResponse = app
        .post(
            "/api/capture",
            json!({
                "text": text, "timezone": "Pacific/Auckland"
            }),
        )
        .await
        .expect_status(StatusCode::CREATED)
        .json();
    assert!(
        response
            .warning
            .as_deref()
            .is_some_and(|warning| warning.contains("timed out"))
    );
    let item = &response.items[0];
    assert_eq!(item.title, "Water plants");
    assert_eq!(item.raw_input.as_deref(), Some(text));
    assert_eq!(item.recurrence, Some(Recurrence::Weekly));
    assert_eq!(item.remind_at, item.due_at);
    let due_local = |item: &Item| {
        DateTime::<Utc>::from(item.due_at.expect("due date"))
            .with_timezone(&chrono_tz::Pacific::Auckland)
    };
    let first = due_local(item);
    assert_eq!((first.weekday(), first.hour()), (Weekday::Mon, 14));
    app.post(&format!("/api/items/{}/complete", item.id), json!({}))
        .await
        .expect_status(StatusCode::OK);
    let next = app
        .state()
        .await
        .items
        .into_iter()
        .find(|row| row.completed_at.is_none())
        .expect("open successor");
    let later = due_local(&next);
    assert_eq!(
        later.date_naive() - first.date_naive(),
        chrono::TimeDelta::days(7)
    );
    assert_eq!(later.hour(), 14);
    assert_eq!(next.raw_input, item.raw_input);
}

#[tokio::test]
async fn concurrent_completion_creates_one_copy_and_recompletion_never_branches() {
    let app = TestApp::new().await;
    let list = app.create_list("Work").await;
    let section = app.create_section(&list, "Bills").await;
    let item = app.create_item(json!({
        "title":"Close books", "notes":"Full ledger", "priority":3, "list_id":list.id, "section_id":section.id,
        "due_at":"2099-01-31T17:00:00Z", "remind_at":"2099-01-31T16:30:00Z", "recurrence":"monthly"
    })).await;
    let uri = format!("/api/items/{}", item.id);
    let checklist = format!("{uri}/subtasks");
    let child: Subtask = app
        .post(&checklist, json!({"title":"Export ledger"}))
        .await
        .expect_status(StatusCode::CREATED)
        .json();
    app.patch(
        &format!("{checklist}/{}", child.id),
        json!({"completed":true}),
    )
    .await
    .expect_status(StatusCode::OK);
    app.patch(&uri, json!({"sort_order": 17}))
        .await
        .expect_status(StatusCode::OK);
    app.post(&format!("{uri}/snooze"), json!({"minutes":20}))
        .await
        .expect_status(StatusCode::OK);
    sqlx::query("UPDATE items SET notified_at = ? WHERE id = ?")
        .bind(item.remind_at)
        .bind(&item.id)
        .execute(app.db())
        .await
        .expect("mark notified");
    let action = format!("{uri}/complete");
    let (a, b) = tokio::join!(app.post(&action, json!({})), app.post(&action, json!({})));
    let first: Item = a.expect_status(StatusCode::OK).json();
    let retry: Item = b.expect_status(StatusCode::OK).json();
    assert_eq!(first, retry);
    assert_eq!(first.id, item.id);
    let rows = app.state().await.items;
    assert_eq!(rows.len(), 2);
    let next = rows
        .iter()
        .find(|row| row.completed_at.is_none())
        .expect("open successor");
    assert_ne!(next.id, item.id);
    assert_eq!(
        (&next.title, &next.notes, next.priority, next.sort_order),
        (&item.title, &item.notes, item.priority, 17)
    );
    assert_eq!(
        (&next.list_id, &next.section_id),
        (&item.list_id, &item.section_id)
    );
    assert_eq!(next.recurrence, item.recurrence);
    assert_eq!(next.due_at, Some(at("2099-02-28T17:00:00Z")));
    assert_eq!(next.remind_at, Some(at("2099-02-28T16:30:00Z")));
    assert!(next.notified_at.is_none());
    let copied: Vec<Subtask> = app
        .get(&format!("/api/items/{}/subtasks", next.id))
        .await
        .expect_status(StatusCode::OK)
        .json();
    assert_eq!(copied.len(), 1);
    assert_eq!(copied[0].title, child.title);
    assert_ne!(copied[0].id, child.id);
    assert!(!copied[0].completed);

    app.delete(&format!("/api/items/{}", next.id))
        .await
        .expect_status(StatusCode::NO_CONTENT);
    app.patch(&uri, json!({"completed_at":null}))
        .await
        .expect_status(StatusCode::OK);
    app.patch(&uri, json!({"completed_at":Timestamp::now()}))
        .await
        .expect_status(StatusCode::OK);
    assert_eq!(app.state().await.items.len(), 1);
}

#[tokio::test]
async fn patch_sets_and_clears_cadence_and_rolls_back_unschedulable_completion() {
    let app = TestApp::new().await;
    let inbox = app.inbox().await;
    let item = app
        .create_item(json!({"list_id":inbox.id,"title":"Review"}))
        .await;
    let uri = format!("/api/items/{}", item.id);
    app.patch(&uri, json!({"recurrence":"sometimes"}))
        .await
        .expect_error(StatusCode::BAD_REQUEST, ErrorCode::InvalidRequest);
    app.patch(
        &uri,
        json!({"recurrence":"daily","due_at":"9999-12-31T23:59:59Z"}),
    )
    .await
    .expect_status(StatusCode::OK);
    app.post(&format!("{uri}/complete"), json!({}))
        .await
        .expect_error(StatusCode::BAD_REQUEST, ErrorCode::InvalidRequest);
    let rows = app.state().await.items;
    assert_eq!(rows.len(), 1);
    assert!(rows[0].completed_at.is_none(), "completion must roll back");

    app.patch(&uri, json!({"completed_at":Timestamp::now(),"due_at":"2099-01-31T17:00:00Z","recurrence":"monthly"})).await.expect_status(StatusCode::OK);
    let next = app
        .state()
        .await
        .items
        .into_iter()
        .find(|row| row.completed_at.is_none())
        .expect("successor via PATCH");
    assert_eq!(next.due_at, Some(at("2099-02-28T17:00:00Z")));
    let next_uri = format!("/api/items/{}", next.id);
    let cleared: Item = app
        .patch(&next_uri, json!({"recurrence":null}))
        .await
        .expect_status(StatusCode::OK)
        .json();
    assert_eq!(cleared.recurrence, None);
    assert_eq!(cleared.due_at, next.due_at);
    app.post(&format!("{next_uri}/complete"), json!({}))
        .await
        .expect_status(StatusCode::OK);
    assert!(
        app.state()
            .await
            .items
            .iter()
            .all(|row| row.completed_at.is_some())
    );
}
