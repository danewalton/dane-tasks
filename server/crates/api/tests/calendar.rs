mod common;

use axum::body::to_bytes;
use axum::http::{Method, StatusCode, header};
use common::{API_TOKEN, TestApp, parsed, parser, request, test_config};
use serde_json::json;
use tower::ServiceExt;

const FEED: &str = "0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef";
const CAPTURE: &str = "abcdef0123456789abcdef0123456789abcdef0123456789abcdef0123456789";

#[tokio::test]
async fn calendar_only_exposes_open_due_titles_and_preserves_icalendar_boundaries() {
    let app = TestApp::with_config(test_config(&[("CALENDAR_FEED_TOKEN", FEED)])).await;
    let inbox = app.inbox().await;
    let title = format!("{}\\,\r\nEND:VEVENT;test", "🍀".repeat(25));
    let due = "2026-12-10T09:30:12-08:00";
    let scheduled = app
        .create_item(json!({"title":title,"notes":"private notes","due_at":due,"list_id":inbox.id}))
        .await;
    app.create_item(json!({"title":"Unscheduled","list_id":inbox.id}))
        .await;
    let done = app
        .create_item(json!({"title":"Finished","due_at":due,"list_id":inbox.id}))
        .await;
    app.post(&format!("/api/items/{}/complete", done.id), json!({}))
        .await
        .expect_status(StatusCode::OK);
    let res = app
        .router
        .oneshot(request(
            Method::GET,
            &format!("/calendar/{FEED}.ics"),
            None,
            None,
        ))
        .await
        .expect("feed");
    assert_eq!(res.status(), StatusCode::OK);
    assert_eq!(
        res.headers()[header::CONTENT_TYPE],
        "text/calendar; charset=utf-8"
    );
    let body = String::from_utf8(
        to_bytes(res.into_body(), 8192)
            .await
            .expect("body")
            .to_vec(),
    )
    .expect("UTF-8");
    assert!(body.split("\r\n").all(|line| line.len() <= 75));
    assert!(body.contains(&format!("UID:{}@dane-tasks\r\n", scheduled.id)));
    assert!(body.contains("DTSTART:20261210T173012Z\r\n"));
    let unfolded = body.replace("\r\n ", "");
    assert!(unfolded.contains(&format!(
        r"SUMMARY:{}\\\,\nEND:VEVENT\;test",
        "🍀".repeat(25)
    )));
    assert_eq!(body.matches("\r\nEND:VEVENT\r\n").count(), 1);
    for hidden in ["private notes", "Unscheduled", "Finished", FEED] {
        assert!(!body.contains(hidden));
    }
}

#[tokio::test]
async fn scoped_credentials_are_not_interchangeable() {
    let app = TestApp::with_parser(
        test_config(&[("CALENDAR_FEED_TOKEN", FEED), ("CAPTURE_TOKEN", CAPTURE)]),
        parser(|_| Ok(vec![parsed("Test")])),
    )
    .await;
    for credential in [API_TOKEN, CAPTURE, "wrong"] {
        let response = app
            .router
            .clone()
            .oneshot(request(
                Method::GET,
                &format!("/calendar/{credential}.ics"),
                Some(API_TOKEN),
                None,
            ))
            .await
            .expect("response");
        assert_eq!(response.status(), StatusCode::NOT_FOUND);
    }
    let body = json!({"text":"Test","timezone":"UTC","source":"shortcut"});
    app.send(request(
        Method::POST,
        "/api/capture",
        Some(CAPTURE),
        Some(body.clone()),
    ))
    .await
    .expect_status(StatusCode::CREATED);
    app.send(request(
        Method::POST,
        "/api/capture",
        Some(FEED),
        Some(body),
    ))
    .await
    .expect_status(StatusCode::UNAUTHORIZED);
    for credential in [CAPTURE, FEED] {
        app.send(request(Method::GET, "/api/state", Some(credential), None))
            .await
            .expect_status(StatusCode::UNAUTHORIZED);
        app.send(request(
            Method::POST,
            "/api/lists",
            Some(credential),
            Some(json!({"name":"Other"})),
        ))
        .await
        .expect_status(StatusCode::UNAUTHORIZED);
    }
    let disabled = TestApp::new().await;
    assert_eq!(
        disabled
            .router
            .oneshot(request(
                Method::GET,
                &format!("/calendar/{FEED}.ics"),
                None,
                None
            ))
            .await
            .expect("response")
            .status(),
        StatusCode::NOT_FOUND
    );
}
