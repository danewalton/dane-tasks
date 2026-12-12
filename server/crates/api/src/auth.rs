//! Bearer token check for the protected `/api/*` routes.

use axum::extract::{Request, State};
use axum::http::{Method, header};
use axum::middleware::Next;
use axum::response::Response;

use crate::AppState;
use crate::error::ApiError;

/// The main token can access any protected route; the capture token can only add tasks.
///
/// The header is never logged.
pub(crate) async fn require_bearer(
    State(state): State<AppState>,
    request: Request,
    next: Next,
) -> Result<Response, ApiError> {
    let authorized = request
        .headers()
        .get(header::AUTHORIZATION)
        .and_then(|value| value.to_str().ok())
        .and_then(bearer_token)
        .is_some_and(|token| {
            state.config.api_token.matches(token)
                || (request.method() == Method::POST
                    && request.uri().path() == "/api/capture"
                    && state
                        .config
                        .capture_token
                        .as_ref()
                        .is_some_and(|s| s.matches(token)))
        });

    if !authorized {
        return Err(ApiError::unauthorized());
    }
    Ok(next.run(request).await)
}

/// Returns the token from a `Bearer <token>` header value. The scheme is case-insensitive.
fn bearer_token(value: &str) -> Option<&str> {
    let (scheme, token) = value.split_once(' ')?;
    scheme
        .eq_ignore_ascii_case("bearer")
        .then_some(token.trim())
}

#[cfg(test)]
mod tests {
    use super::bearer_token;

    #[test]
    fn bearer_token_reads_only_the_bearer_scheme() {
        let cases = [
            ("Bearer abc", Some("abc")),
            ("bearer  abc ", Some("abc")),
            ("Basic abc", None),
            ("Bearer", None),
            ("abc", None),
        ];

        for (value, expected) in cases {
            assert_eq!(bearer_token(value), expected, "header {value:?}");
        }
    }
}
