//! Calls to the Telegram Bot API: sending replies and answering button taps.

use std::time::Duration;

use serde::{Deserialize, Serialize};
use serde_json::json;

use crate::config::{Secret, TelegramConfig};

/// How long one Bot API call may take. A slow reply must not hold the webhook for long.
const TIMEOUT: Duration = Duration::from_secs(10);

/// Sends Bot API requests for the configured bot.
#[derive(Debug)]
pub(crate) struct Bot {
    http: reqwest::Client,

    /// `<api_base>/bot<token>`. It holds the bot token, so it is kept out of logs.
    base_url: Secret,
}

/// A message to send, with optional inline buttons, one per row.
#[derive(Debug, Default)]
pub(super) struct Reply {
    pub(super) text: String,
    pub(super) buttons: Vec<Button>,
}

impl Reply {
    pub(super) fn text(text: impl Into<String>) -> Self {
        Self {
            text: text.into(),
            buttons: Vec::new(),
        }
    }
}

/// An inline button. Telegram sends `data` back in a callback query when it is tapped.
#[derive(Debug)]
pub(super) struct Button {
    pub(super) label: String,
    pub(super) data: String,
}

/// A Bot API call that failed.
#[derive(Debug, thiserror::Error)]
pub(crate) enum BotError {
    /// The request could not be sent or the reply could not be read. The URL is removed from
    /// the error because it contains the bot token.
    #[error("Telegram request failed")]
    Request(#[source] reqwest::Error),

    #[error("Telegram returned HTTP {0}")]
    Status(reqwest::StatusCode),

    #[error("Telegram did not accept the request")]
    NotAccepted,
}

impl BotError {
    /// A timeout or unreadable success response may follow a provider-accepted message.
    pub(crate) fn definitely_failed(&self) -> bool {
        match self {
            Self::Status(_) | Self::NotAccepted => true,
            Self::Request(error) => error.is_connect() || error.is_builder(),
        }
    }
}

impl Bot {
    pub(crate) fn new(http: reqwest::Client, config: &TelegramConfig) -> Self {
        let api_base = config.api_base.trim_end_matches('/');
        Self {
            http,
            base_url: format!("{api_base}/bot{}", config.bot_token.expose()).into(),
        }
    }

    /// Sends `reply` to `chat_id` as plain text.
    pub(super) async fn send_message(&self, chat_id: i64, reply: &Reply) -> Result<(), BotError> {
        let mut body = json!({ "chat_id": chat_id, "text": reply.text });
        if !reply.buttons.is_empty() {
            let rows: Vec<_> = reply
                .buttons
                .iter()
                .map(|button| [json!({ "text": button.label, "callback_data": button.data })])
                .collect();
            body["reply_markup"] = json!({ "inline_keyboard": rows });
        }
        self.call("sendMessage", &body).await
    }

    /// Shows `text` as a short notice on the user's screen after a button tap.
    pub(super) async fn answer_callback(
        &self,
        callback_id: &str,
        text: &str,
    ) -> Result<(), BotError> {
        // Telegram rejects callback notices over 200 characters, even after a successful
        // task completion. Titles in the database have no such limit.
        let body = json!({ "callback_query_id": callback_id, "text": crate::capture::truncate(text, 200) });
        self.call("answerCallbackQuery", &body).await
    }

    async fn call(&self, method: &str, body: &impl Serialize) -> Result<(), BotError> {
        #[derive(Deserialize)]
        struct Ack {
            ok: bool,
        }

        let response = self
            .http
            .post(format!("{}/{method}", self.base_url.expose()))
            .timeout(TIMEOUT)
            .json(body)
            .send()
            .await
            .map_err(|error| BotError::Request(error.without_url()))?;

        let status = response.status();
        if !status.is_success() {
            return Err(BotError::Status(status));
        }
        let ack: Ack = response
            .json()
            .await
            .map_err(|error| BotError::Request(error.without_url()))?;
        if ack.ok {
            Ok(())
        } else {
            Err(BotError::NotAccepted)
        }
    }
}
