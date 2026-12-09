//! Shared request state and the full HTTP router.

use std::sync::Arc;

use axum::Router;
use axum::http::{HeaderName, StatusCode, header};
use axum::middleware;
use sqlx::SqlitePool;
use tower_http::sensitive_headers::SetSensitiveRequestHeadersLayer;
use tower_http::trace::{DefaultMakeSpan, DefaultOnResponse, TraceLayer};
use tracing::Level;

use dane_tasks_shared::ErrorCode;

use crate::apns::PushSender;
use crate::config::Config;
use crate::error::ApiError;
use crate::{auth, routes};

/// Headers that hold secrets. Request logging shows them as `Sensitive`.
const SECRET_HEADERS: [HeaderName; 3] = [
    header::AUTHORIZATION,
    HeaderName::from_static("x-telegram-bot-api-secret-token"),
    HeaderName::from_static("x-webhook-secret"),
];

/// Everything request handlers and background tasks share. Cloning is cheap.
#[derive(Clone, Debug)]
pub struct AppState {
    pub db: SqlitePool,
    pub config: Arc<Config>,

    /// Sends push notifications. `None` when APNs is not configured.
    pub push: Option<Arc<dyn PushSender>>,
}

impl AppState {
    /// Wraps an open pool (see [`crate::db::connect`]) and the loaded settings.
    ///
    /// Push is off. Set [`AppState::push`] to turn it on.
    pub fn new(db: SqlitePool, config: Config) -> Self {
        Self {
            db,
            config: Arc::new(config),
            push: None,
        }
    }
}

/// Builds the router for every endpoint in `docs/architecture.md`.
pub fn router(state: AppState) -> Router {
    let protected = routes::protected().route_layer(middleware::from_fn_with_state(
        state.clone(),
        auth::require_bearer,
    ));

    Router::new()
        .merge(routes::public())
        .merge(routes::webhooks())
        .merge(protected)
        .fallback(route_not_found)
        .method_not_allowed_fallback(method_not_allowed)
        .layer(
            TraceLayer::new_for_http()
                .make_span_with(DefaultMakeSpan::new().level(Level::INFO))
                .on_response(DefaultOnResponse::new().level(Level::INFO)),
        )
        // Added last so it runs first and hides the headers before anything can log them.
        .layer(SetSensitiveRequestHeadersLayer::new(SECRET_HEADERS))
        .with_state(state)
}

async fn route_not_found() -> ApiError {
    ApiError::new(
        StatusCode::NOT_FOUND,
        ErrorCode::NotFound,
        "no route matches this path",
    )
}

async fn method_not_allowed() -> ApiError {
    ApiError::new(
        StatusCode::METHOD_NOT_ALLOWED,
        ErrorCode::InvalidRequest,
        "this path does not support this method",
    )
}
