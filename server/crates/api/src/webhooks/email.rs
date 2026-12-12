//! `POST /api/webhooks/email`: capture from forwarded email, for example sent by a
//! Cloudflare Email Worker.
//!
//! The request must carry the webhook secret in `X-Webhook-Secret`, and `from` must be one of
//! `EMAIL_ALLOWED_SENDERS`. The sender check limits who can put text in front of the LLM if
//! the receiving address leaks.

use axum::Router;
use axum::body::Bytes;
use axum::extract::State;
use axum::http::{HeaderMap, StatusCode};
use axum::routing::post;
use serde::Deserialize;

use dane_tasks_shared::{CaptureRequest, CaptureResponse, ErrorCode};

use crate::AppState;
use crate::capture;
use crate::error::ApiError;
use crate::extract::Json;

const SECRET_HEADER: &str = "x-webhook-secret";

/// Only the start of the body is used. Long emails are mostly signatures, quotes, and
/// footers, and a cap keeps the LLM request small.
const MAX_BODY_CHARS: usize = 2_000;

pub(super) fn routes() -> Router<AppState> {
    Router::new().route("/api/webhooks/email", post(webhook))
}

/// Body of `POST /api/webhooks/email`.
#[derive(Debug, Deserialize)]
struct EmailRequest {
    /// The sender, either `me@example.com` or `Name <me@example.com>`.
    from: String,

    #[serde(default)]
    subject: String,

    #[serde(default)]
    body: String,
}

async fn webhook(
    State(state): State<AppState>,
    headers: HeaderMap,
    body: Bytes,
) -> Result<(StatusCode, Json<CaptureResponse>), ApiError> {
    let Some(config) = state.config.email.as_ref() else {
        return Err(ApiError::new(
            StatusCode::NOT_FOUND,
            ErrorCode::NotFound,
            "email capture is not configured",
        ));
    };

    let secret = headers
        .get(SECRET_HEADER)
        .and_then(|value| value.to_str().ok())
        .unwrap_or_default();
    if !config.webhook_secret.matches(secret) {
        return Err(unauthorized("missing or invalid email webhook secret"));
    }

    let email: EmailRequest = serde_json::from_slice(&body)
        .map_err(|error| ApiError::invalid_request(format!("invalid email request: {error}")))?;

    let sender = sender_address(&email.from);
    if !config.allowed_senders.contains(&sender) {
        tracing::warn!(sender, "ignoring email from a sender that is not allowed");
        return Err(unauthorized("sender is not allowed"));
    }

    let request = CaptureRequest {
        text: email_text(&email.subject, &email.body),
        timezone: None,
        source: Some("email".to_owned()),
        preview_items: None,
    };
    let response = capture::run(
        &state.db,
        state.capture.as_ref(),
        state.config.default_timezone,
        request,
    )
    .await?;
    Ok((StatusCode::CREATED, Json(response)))
}

fn unauthorized(message: &'static str) -> ApiError {
    ApiError::new(StatusCode::UNAUTHORIZED, ErrorCode::Unauthorized, message)
}

/// The bare address in lowercase, from either `addr` or `Name <addr>`.
fn sender_address(from: &str) -> String {
    let address = from
        .rsplit_once('<')
        .and_then(|(_, rest)| rest.split_once('>'))
        .map_or(from, |(address, _)| address);
    address.trim().to_lowercase()
}

/// The subject, a blank line, and the start of the body. Either part may be empty.
fn email_text(subject: &str, body: &str) -> String {
    let subject = subject.trim();
    let body = capture::truncate(body.trim(), MAX_BODY_CHARS).trim_end();
    match (subject.is_empty(), body.is_empty()) {
        (_, true) => subject.to_owned(),
        (true, false) => body.to_owned(),
        (false, false) => format!("{subject}\n\n{body}"),
    }
}

#[cfg(test)]
mod tests {
    use super::{MAX_BODY_CHARS, email_text, sender_address};

    #[test]
    fn sender_address_handles_display_names() {
        let cases = [
            ("me@example.com", "me@example.com"),
            ("  Me@Example.COM ", "me@example.com"),
            ("Dane W <Me@Example.com>", "me@example.com"),
            (
                "\"Evil <me@example.com>\" <attacker@example.net>",
                "attacker@example.net",
            ),
        ];

        for (from, expected) in cases {
            assert_eq!(sender_address(from), expected, "{from:?}");
        }
    }

    #[test]
    fn email_text_joins_subject_and_cut_body() {
        assert_eq!(email_text(" Call mom ", ""), "Call mom");
        assert_eq!(email_text("", " body only "), "body only");
        assert_eq!(email_text("Subject", "Body"), "Subject\n\nBody");

        let long_body = "é".repeat(MAX_BODY_CHARS + 50);
        let text = email_text("S", &long_body);
        assert_eq!(text.chars().count(), "S\n\n".len() + MAX_BODY_CHARS);
    }
}
