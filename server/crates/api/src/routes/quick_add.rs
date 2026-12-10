//! `GET /quick-add`: a static page for capturing text from a browser.
//!
//! The page asks for the API token once, keeps it in the browser, and sends text to
//! `POST /api/capture` only when you press Enter. Loading the page changes nothing, so a
//! browser that prefetches the URL cannot create duplicate items. The page itself holds no
//! secrets, so it needs no token; put it behind Cloudflare Access to hide it.

use axum::Router;
use axum::http::header;
use axum::response::{Html, IntoResponse};
use axum::routing::get;

use crate::AppState;

const PAGE: &str = include_str!("quick_add.html");

/// Lets the page run its own inline script and call only this server, and stops other
/// sites from framing it. `/app` uses the same policy.
pub(super) const CONTENT_SECURITY_POLICY: &str = "default-src 'none'; script-src 'unsafe-inline'; \
     style-src 'unsafe-inline'; connect-src 'self'; frame-ancestors 'none'; form-action 'none'";

pub(super) fn routes() -> Router<AppState> {
    Router::new().route("/quick-add", get(page))
}

async fn page() -> impl IntoResponse {
    (
        [(header::CONTENT_SECURITY_POLICY, CONTENT_SECURITY_POLICY)],
        Html(PAGE),
    )
}
