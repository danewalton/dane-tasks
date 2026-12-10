mod common;

use axum::http::{Method, StatusCode, header};
use tower::ServiceExt as _;

use common::{API_TOKEN, TestApp, request};
use dane_tasks_shared::ErrorCode;

#[tokio::test]
async fn quick_add_page_is_public_html_without_secrets() {
    let app = TestApp::new().await;

    let response = app
        .router
        .clone()
        .oneshot(request(Method::GET, "/quick-add?q=buy+milk", None, None))
        .await
        .expect("the router never fails");

    assert_eq!(response.status(), StatusCode::OK);
    let content_type = response.headers().get(header::CONTENT_TYPE);
    assert!(
        content_type.is_some_and(|value| value.as_bytes().starts_with(b"text/html")),
        "content type {content_type:?}"
    );
    assert!(
        response
            .headers()
            .contains_key(header::CONTENT_SECURITY_POLICY)
    );

    let body = axum::body::to_bytes(response.into_body(), usize::MAX)
        .await
        .expect("read body");
    let page = String::from_utf8(body.to_vec()).expect("page is UTF-8");
    assert!(
        page.contains("/api/capture"),
        "page does not post to capture"
    );
    assert!(!page.contains(API_TOKEN), "page leaks the API token");

    // Loading the page must not create anything.
    assert!(app.state().await.items.is_empty());
}

#[tokio::test]
async fn quick_add_page_only_answers_get() {
    let app = TestApp::new().await;

    app.send(request(Method::POST, "/quick-add", None, None))
        .await
        .expect_error(StatusCode::METHOD_NOT_ALLOWED, ErrorCode::InvalidRequest);
}

#[tokio::test]
async fn app_page_is_public_html_without_secrets() {
    let app = TestApp::new().await;

    let response = app
        .router
        .clone()
        .oneshot(request(Method::GET, "/app", None, None))
        .await
        .expect("the router never fails");

    assert_eq!(response.status(), StatusCode::OK);
    assert!(
        response
            .headers()
            .contains_key(header::CONTENT_SECURITY_POLICY)
    );
    let body = axum::body::to_bytes(response.into_body(), usize::MAX)
        .await
        .expect("read body");
    let page = String::from_utf8(body.to_vec()).expect("page is UTF-8");
    assert!(page.contains("/api/state"), "page does not load state");
    assert!(!page.contains(API_TOKEN), "page leaks the API token");
}
