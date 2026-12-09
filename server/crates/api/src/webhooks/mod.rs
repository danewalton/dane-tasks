//! Webhook channels that feed text into capture: Telegram and email.
//!
//! These routes skip the bearer token check. Each one checks its own secret header and
//! answers `404` when its settings are not configured.

use axum::Router;

use crate::AppState;

pub(crate) use telegram::Bot as TelegramBot;

mod email;
mod telegram;

pub(crate) fn routes() -> Router<AppState> {
    Router::new()
        .merge(telegram::routes())
        .merge(email::routes())
}
