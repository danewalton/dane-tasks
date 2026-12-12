//! Shared request state and the full HTTP router.

use std::sync::Arc;

use axum::Router;
use axum::extract::{MatchedPath, Request};
use axum::http::{HeaderName, StatusCode, header};
use axum::middleware;
use sqlx::SqlitePool;
use tower_http::sensitive_headers::SetSensitiveRequestHeadersLayer;
use tower_http::trace::{DefaultOnResponse, TraceLayer};
use tracing::Level;

use dane_tasks_shared::ErrorCode;

use crate::apns::PushSender;
use crate::capture::{CaptureParser, OpenAiParser};
use crate::config::Config;
use crate::error::ApiError;
use crate::webhooks::TelegramBot;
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

    /// Turns captured text into items. Tests replace it with [`AppState::with_capture_parser`].
    pub capture: Arc<dyn CaptureParser>,

    /// Sends Telegram replies. `None` when Telegram is not configured.
    pub(crate) telegram: Option<Arc<TelegramBot>>,
}

impl AppState {
    /// Wraps an open pool (see [`crate::db::connect`]) and the loaded settings.
    ///
    /// Push is off. Use [`AppState::with_push`] to turn it on.
    pub fn new(db: SqlitePool, config: Config) -> Self {
        // One HTTP client shares its connection pool between the LLM and Telegram calls.
        let http = reqwest::Client::new();
        Self {
            capture: Arc::new(OpenAiParser::new(http.clone(), &config.llm)),
            telegram: config
                .telegram
                .as_ref()
                .map(|telegram| Arc::new(TelegramBot::new(http, telegram))),
            db,
            config: Arc::new(config),
            push: None,
        }
    }

    /// Uses `parser` for capture instead of the LLM, for example a fixed parser in tests.
    #[must_use]
    pub fn with_capture_parser(self, parser: Arc<dyn CaptureParser>) -> Self {
        Self {
            capture: parser,
            ..self
        }
    }

    /// Uses `push` to send notifications. `None` keeps push off.
    #[must_use]
    pub fn with_push(self, push: Option<Arc<dyn PushSender>>) -> Self {
        Self { push, ..self }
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
                // Log the route pattern, never a private calendar URL or search text.
                .make_span_with(|request: &Request| {
                    let route = request
                        .extensions()
                        .get::<MatchedPath>()
                        .map(MatchedPath::as_str);
                    tracing::info_span!("request", method = %request.method(), route)
                })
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
