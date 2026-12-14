mod common;

use axum::http::{Method, StatusCode};
use serde_json::json;

use common::{TestApp, parsed, parser, request, test_config};
use dane_tasks_api::capture::{ParseError, ParsedItem};
use dane_tasks_shared::{CapturePreviewResponse, CaptureResponse, ErrorCode, Timestamp};

#[tokio::test]
async fn capture_saves_parsed_items_with_the_raw_text() {
    let app = TestApp::with_parser(
        test_config(&[]),
        parser(|input| {
            assert_eq!(input.text, "buy milk, call mom tomorrow 3pm");
            assert_eq!(input.now.timezone().name(), "Asia/Tokyo");
            assert!(input.lists.iter().any(|list| list.name == "Work"));
            Ok(vec![
                ParsedItem {
                    list: Some("work".to_owned()),
                    ..parsed("Buy milk")
                },
                ParsedItem {
                    due_at: Some("2026-03-02T15:00:00".to_owned()),
                    priority: 2,
                    ..parsed("Call mom")
                },
            ])
        }),
    )
    .await;
    let work = app.create_list("Work").await;
    let inbox = app.inbox().await;

    let response: CaptureResponse = app
        .post(
            "/api/capture",
            json!({
                "text": "  buy milk, call mom tomorrow 3pm ",
                "timezone": "Asia/Tokyo",
                "source": "cli",
            }),
        )
        .await
        .expect_status(StatusCode::CREATED)
        .json();

    assert_eq!(response.warning, None);
    let [milk, mom] = response.items.as_slice() else {
        panic!("expected two items: {response:?}");
    };
    assert_eq!(milk.title, "Buy milk");
    assert_eq!(milk.list_id, work.id);
    assert_eq!(mom.list_id, inbox.id);
    assert_eq!(
        mom.due_at.map(|due| due.to_string()).as_deref(),
        Some("2026-03-02T06:00:00Z")
    );
    for item in &response.items {
        assert_eq!(
            item.raw_input.as_deref(),
            Some("  buy milk, call mom tomorrow 3pm ")
        );
    }
    assert_eq!(app.state().await.items.len(), 2);
}

#[tokio::test]
async fn capture_keeps_the_text_when_the_parser_fails() {
    let app = TestApp::with_parser(test_config(&[]), parser(|_| Err(ParseError::Timeout))).await;
    let inbox = app.inbox().await;

    let response: CaptureResponse = app
        .post("/api/capture", json!({ "text": "remember the thing" }))
        .await
        .expect_status(StatusCode::CREATED)
        .json();

    let [item] = response.items.as_slice() else {
        panic!("expected one item: {response:?}");
    };
    assert_eq!(item.title, "remember the thing");
    assert_eq!(item.list_id, inbox.id);
    assert_eq!(item.section_id, None);
    assert!(
        response
            .warning
            .as_deref()
            .is_some_and(|warning| warning.contains("timed out")),
        "{response:?}"
    );
}

#[tokio::test]
async fn capture_preview_does_not_save_and_commit_uses_reviewed_fields() {
    let app = TestApp::with_parser(
        test_config(&[]),
        parser(|_| {
            Ok(vec![ParsedItem {
                list: Some("Work".to_owned()),
                section: Some("Planning".to_owned()),
                due_at: Some("2026-03-02T15:00:00Z".to_owned()),
                priority: 2,
                ..parsed("Review plan")
            }])
        }),
    )
    .await;
    let work = app.create_list("Work").await;
    let section = app.create_section(&work, "Planning").await;
    let request = json!({
        "text": "Review plan tomorrow",
        "timezone": "America/Los_Angeles",
        "source": "ios",
    });

    let preview: CapturePreviewResponse = app
        .post("/api/capture/preview", request.clone())
        .await
        .expect_status(StatusCode::OK)
        .json();

    assert_eq!(preview.items.len(), 1);
    assert_eq!(preview.items[0].list_id, work.id);
    assert_eq!(preview.items[0].section_id, Some(section.id.clone()));
    assert_eq!(
        preview.items[0]
            .due_at
            .expect("preview has a due date")
            .to_string(),
        "2026-03-02T15:00:00Z"
    );
    assert!(app.state().await.items.is_empty());

    let mut reviewed = preview.items;
    reviewed[0].due_at = Some(
        "2026-03-03T18:30:00Z"
            .parse::<Timestamp>()
            .expect("valid timestamp"),
    );
    let response: CaptureResponse = app
        .post(
            "/api/capture",
            json!({
                "text": "Review plan tomorrow",
                "timezone": "America/Los_Angeles",
                "source": "ios",
                "preview_items": reviewed,
            }),
        )
        .await
        .expect_status(StatusCode::CREATED)
        .json();

    assert_eq!(response.items.len(), 1);
    assert_eq!(response.items[0].title, "Review plan");
    assert_eq!(response.items[0].list_id, work.id);
    assert_eq!(response.items[0].section_id, Some(section.id));
    assert_eq!(
        response.items[0]
            .due_at
            .expect("saved item has a due date")
            .to_string(),
        "2026-03-03T18:30:00Z"
    );
    assert_eq!(
        response.items[0].raw_input.as_deref(),
        Some("Review plan tomorrow")
    );
}

#[tokio::test]
async fn capture_rejects_blank_text_and_missing_token() {
    let app = TestApp::with_parser(
        test_config(&[]),
        parser(|_| panic!("the parser must not run")),
    )
    .await;

    app.post("/api/capture", json!({ "text": "  \n " }))
        .await
        .expect_error(StatusCode::BAD_REQUEST, ErrorCode::InvalidRequest);
    app.send(request(
        Method::POST,
        "/api/capture",
        None,
        Some(json!({ "text": "hi" })),
    ))
    .await
    .expect_error(StatusCode::UNAUTHORIZED, ErrorCode::Unauthorized);

    assert!(app.state().await.items.is_empty());
}
