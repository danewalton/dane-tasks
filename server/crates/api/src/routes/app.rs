//! `GET /app`: a static browser page for viewing and managing tasks.
//!
//! Like `/quick-add`, the page holds no secrets. It asks for the API token once, keeps it in
//! the browser, and calls the normal `/api/*` routes with it. Loading the page changes
//! nothing. Put it behind Cloudflare Access to hide it.

use axum::Router;
use axum::http::header;
use axum::response::{Html, IntoResponse};
use axum::routing::get;

use super::quick_add::CONTENT_SECURITY_POLICY;
use crate::AppState;

const PAGE: &str = include_str!("app.html");

pub(super) fn routes() -> Router<AppState> {
    Router::new().route("/app", get(page))
}

async fn page() -> impl IntoResponse {
    (
        [(header::CONTENT_SECURITY_POLICY, CONTENT_SECURITY_POLICY)],
        Html(PAGE),
    )
}
