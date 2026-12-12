mod common;

use axum::http::{Method, StatusCode, header};
use serde_json::json;

use common::{API_TOKEN, TestApp, parsed, parser, request, test_config};
use dane_tasks_shared::ErrorCode;

#[tokio::test]
async fn healthz_needs_no_token() {
    let app = TestApp::new().await;

    let response = app
        .send(request(Method::GET, "/healthz", None, None))
        .await
        .expect_status(StatusCode::OK);

    assert_eq!(response.body, json!({ "status": "ok" }));
}

#[tokio::test]
async fn version_needs_no_token_and_reports_the_latest_migration() {
    let app = TestApp::new().await;

    let response = app
        .send(request(Method::GET, "/version", None, None))
        .await
        .expect_status(StatusCode::OK);

    let latest = std::fs::read_dir(concat!(env!("CARGO_MANIFEST_DIR"), "/migrations"))
        .expect("read migrations folder")
        .filter_map(|entry| {
            let name = entry.ok()?.file_name().into_string().ok()?;
            name.split('_').next()?.parse::<i64>().ok()
        })
        .max()
        .expect("at least one migration");
    assert_eq!(response.body["version"], env!("CARGO_PKG_VERSION"));
    assert!(
        response.body["commit"]
            .as_str()
            .is_some_and(|c| !c.is_empty())
    );
    assert_eq!(response.body["schema_version"], latest);
}

#[tokio::test]
async fn api_rejects_missing_or_wrong_tokens() {
    let app = TestApp::new().await;
    let wrong_token = format!("{API_TOKEN}x");
    let cases = [
        ("no header", None),
        ("wrong token", Some(format!("Bearer {wrong_token}"))),
        ("token prefix", Some(format!("Bearer {}", &API_TOKEN[..4]))),
        ("wrong scheme", Some(format!("Basic {API_TOKEN}"))),
        ("no scheme", Some(API_TOKEN.to_owned())),
    ];

    for (name, authorization) in cases {
        let mut request = request(Method::GET, "/api/state", None, None);
        if let Some(value) = authorization {
            request.headers_mut().insert(
                header::AUTHORIZATION,
                value.parse().expect("valid header value"),
            );
        }

        let response = app.send(request).await;

        assert_eq!(response.status, StatusCode::UNAUTHORIZED, "case {name}");
        assert_eq!(
            response.json::<dane_tasks_shared::ErrorBody>().error.code,
            ErrorCode::Unauthorized,
            "case {name}"
        );
        assert_eq!(
            response.headers.get(header::WWW_AUTHENTICATE),
            Some(&"Bearer".parse().expect("valid header value")),
            "case {name}"
        );
    }
}

#[tokio::test]
async fn rejected_writes_change_nothing() {
    let app = TestApp::new().await;

    app.send(request(
        Method::POST,
        "/api/lists",
        Some("wrong"),
        Some(json!({ "name": "Groceries" })),
    ))
    .await
    .expect_error(StatusCode::UNAUTHORIZED, ErrorCode::Unauthorized);

    assert_eq!(app.state().await.lists.len(), 1, "only the Inbox exists");
}

#[tokio::test]
async fn correct_token_is_accepted_with_any_scheme_case() {
    let app = TestApp::new().await;
    let mut request = request(Method::GET, "/api/state", None, None);
    request.headers_mut().insert(
        header::AUTHORIZATION,
        format!("bearer {API_TOKEN}")
            .parse()
            .expect("valid header value"),
    );

    app.send(request).await.expect_status(StatusCode::OK);
}

#[tokio::test]
async fn capture_token_cannot_use_the_preview_endpoint() {
    let capture_token = "c".repeat(64);
    let app = TestApp::with_parser(
        test_config(&[("CAPTURE_TOKEN", &capture_token)]),
        parser(|_| Ok(vec![parsed("Task")])),
    )
    .await;

    app.send(request(
        Method::POST,
        "/api/capture/preview",
        Some(&capture_token),
        Some(json!({ "text": "Task" })),
    ))
    .await
    .expect_error(StatusCode::UNAUTHORIZED, ErrorCode::Unauthorized);

    app.send(request(
        Method::POST,
        "/api/capture",
        Some(&capture_token),
        Some(json!({ "text": "Task" })),
    ))
    .await
    .expect_status(StatusCode::CREATED);
}

#[tokio::test]
async fn unknown_routes_and_methods_return_json_errors() {
    let app = TestApp::new().await;

    app.get("/api/nothing-here")
        .await
        .expect_error(StatusCode::NOT_FOUND, ErrorCode::NotFound);
    app.call(Method::PUT, "/api/state", None)
        .await
        .expect_error(StatusCode::METHOD_NOT_ALLOWED, ErrorCode::InvalidRequest);
}
