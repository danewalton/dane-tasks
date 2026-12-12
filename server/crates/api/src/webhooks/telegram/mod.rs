//! `POST /api/webhooks/telegram`: capture and quick actions from one Telegram chat.
//!
//! Telegram posts every update for the bot here. The request must carry the webhook secret
//! in `X-Telegram-Bot-Api-Secret-Token`, or it gets `401`. Updates from any chat other than
//! `TELEGRAM_ALLOWED_CHAT_ID` are ignored with `200`, so Telegram does not retry them.
//!
//! - Plain text is captured, and the bot replies with what it saved and an Undo button.
//! - `/today` lists open items due today or overdue. `/inbox` lists open Inbox items.
//!   Both add a Done button for each listed item.
//! - `/find <text>` searches titles and notes, including recently completed items.
//!
//! Buttons send back `callback_data`, which Telegram limits to 64 bytes:
//!
//! - `done:<item_id>` marks the item done.
//! - `undo:<first_id>` or `undo:<first_id>-<last_id>` deletes what one capture created.
//!   Two 26-character ULIDs fit in 64 bytes but three do not, so the button sends the
//!   smallest and largest id and the server deletes the items in that range that share the
//!   capture's `raw_input`. This needs no extra table and works after a restart.

use axum::Router;
use axum::body::Bytes;
use axum::extract::State;
use axum::http::{HeaderMap, StatusCode};
use axum::routing::post;
use chrono::{DateTime, Utc};
use chrono_tz::Tz;
use serde::Deserialize;

use dane_tasks_shared::{CaptureRequest, ErrorCode, Item, ItemId, List, Section, Timestamp};

use crate::AppState;
use crate::capture::{self, CaptureError};
use crate::dates::start_of_tomorrow;
use crate::error::{ApiError, ErrorChain};
use crate::store::{self, StoreError};

pub(crate) use bot::Bot;
use bot::{Button, Reply};

mod bot;

const SECRET_HEADER: &str = "x-telegram-bot-api-secret-token";

/// Most items a list reply shows.
const MAX_LISTED: usize = 20;

/// Together with the item count limit, keeps replies below 4,096 UTF-16 code units,
/// including due dates, completion labels, and truncation notices.
const LIST_TITLE_UNITS: usize = 120;

/// Longest item title shown on a Done button.
const BUTTON_TITLE_CHARS: usize = 40;

impl Bot {
    pub(crate) async fn send_digest(
        &self,
        chat_id: i64,
        digest: &crate::scheduler::digest::Digest,
    ) -> Result<(), bot::BotError> {
        let reply = Reply {
            text: format!(
                "{}\n{}",
                digest.heading(),
                digest.body(digest.entries.len())
            ),
            buttons: digest
                .entries
                .iter()
                .enumerate()
                .map(|(i, entry)| Button {
                    label: format!(
                        "Done #{} · {}",
                        i + 1,
                        capture::truncate(&entry.title, BUTTON_TITLE_CHARS)
                    ),
                    data: Callback::Done(entry.id.clone()).to_data(),
                })
                .collect(),
        };
        self.send_message(chat_id, &reply).await
    }
}

const HELP: &str = "Send any text to save it as tasks.\n\
Try 'water plants every Monday' for a repeating task.\n\
/today shows what is due today or overdue.\n\
/inbox shows open Inbox items.\n\
/find <text> searches titles and notes (open and last 30 days completed).";

const FIND_USAGE: &str = "Usage: /find <text>\nSearch task titles and notes across all lists.";

pub(super) fn routes() -> Router<AppState> {
    Router::new().route("/api/webhooks/telegram", post(webhook))
}

/// The parts of a Telegram `Update` this bot uses. Other update kinds are ignored.
#[derive(Debug, Deserialize)]
struct Update {
    message: Option<Message>,
    callback_query: Option<CallbackQuery>,
}

#[derive(Debug, Deserialize)]
struct Message {
    chat: Chat,
    text: Option<String>,
}

#[derive(Debug, Deserialize)]
struct Chat {
    id: i64,
}

#[derive(Debug, Deserialize)]
struct CallbackQuery {
    id: String,

    /// The bot message that had the button. Used to check the chat.
    message: Option<Message>,

    data: Option<String>,
}

async fn webhook(
    State(state): State<AppState>,
    headers: HeaderMap,
    body: Bytes,
) -> Result<StatusCode, ApiError> {
    let (Some(config), Some(bot)) = (state.config.telegram.as_ref(), state.telegram.as_deref())
    else {
        return Err(ApiError::new(
            StatusCode::NOT_FOUND,
            ErrorCode::NotFound,
            "Telegram is not configured",
        ));
    };

    let secret = headers
        .get(SECRET_HEADER)
        .and_then(|value| value.to_str().ok())
        .unwrap_or_default();
    if !config.webhook_secret.matches(secret) {
        return Err(ApiError::new(
            StatusCode::UNAUTHORIZED,
            ErrorCode::Unauthorized,
            "missing or invalid Telegram webhook secret",
        ));
    }

    let update: Update = serde_json::from_slice(&body)
        .map_err(|error| ApiError::invalid_request(format!("invalid Telegram update: {error}")))?;

    if let Some(message) = update.message {
        if message.chat.id != config.allowed_chat_id {
            tracing::warn!(
                chat_id = message.chat.id,
                "ignoring Telegram message from another chat"
            );
            return Ok(StatusCode::OK);
        }
        if let Some(text) = message.text {
            let reply = reply_to_text(&state, &text).await?;
            if let Err(error) = bot.send_message(message.chat.id, &reply).await {
                tracing::warn!(error = %ErrorChain(&error), "cannot send Telegram reply");
            }
        }
    } else if let Some(query) = update.callback_query {
        let chat_id = query.message.as_ref().map(|message| message.chat.id);
        if chat_id != Some(config.allowed_chat_id) {
            tracing::warn!(?chat_id, "ignoring Telegram button tap from another chat");
            return Ok(StatusCode::OK);
        }
        let notice = run_callback(&state, query.data.as_deref()).await?;
        if let Err(error) = bot.answer_callback(&query.id, &notice).await {
            tracing::warn!(error = %ErrorChain(&error), "cannot answer Telegram button tap");
        }
    }

    Ok(StatusCode::OK)
}

/// Runs a command, or captures the text when it is not a command.
async fn reply_to_text(state: &AppState, text: &str) -> Result<Reply, ApiError> {
    let timezone = state.config.default_timezone;
    let Some((command, arguments)) = command(text) else {
        return capture(state, text, timezone).await;
    };

    match command.as_str() {
        "today" => {
            let end = start_of_tomorrow(Utc::now(), timezone);
            let items = store::items::open_due_before(&state.db, end).await?;
            Ok(item_list(
                "Due today or overdue",
                &items,
                timezone,
                "Nothing is due today.",
            ))
        }
        "inbox" => {
            let inbox = store::lists::inbox(&mut *state.db.acquire().await?).await?;
            let items = store::items::open_in_list(&state.db, &inbox.id).await?;
            Ok(item_list("Inbox", &items, timezone, "The Inbox is empty."))
        }
        "find" => {
            if arguments.is_empty() {
                return Ok(Reply::text(FIND_USAGE));
            }
            let items = store::items::search(&state.db, arguments, Timestamp::now()).await?;
            Ok(item_list(
                "Search results",
                &items,
                timezone,
                "No matching tasks found.",
            ))
        }
        _ => Ok(Reply::text(HELP)),
    }
}

/// The lowercase command name and trimmed arguments, including bot-addressed commands.
fn command(text: &str) -> Option<(String, &str)> {
    let text = text.trim().strip_prefix('/')?;
    let (word, arguments) = text.split_once(char::is_whitespace).unwrap_or((text, ""));
    let name = word.split('@').next().unwrap_or(word);
    Some((name.to_ascii_lowercase(), arguments.trim()))
}

async fn capture(state: &AppState, text: &str, timezone: Tz) -> Result<Reply, ApiError> {
    let request = CaptureRequest {
        text: text.to_owned(),
        timezone: None,
        source: Some("telegram".to_owned()),
        preview_items: None,
    };
    let response = match capture::run(&state.db, state.capture.as_ref(), timezone, request).await {
        Ok(response) => response,
        Err(CaptureError::EmptyText) => return Ok(Reply::text(HELP)),
        Err(error) => return Err(error.into()),
    };

    let mut tx = state.db.begin().await?;
    let lists = store::lists::all(&mut tx).await?;
    let sections = store::sections::all(&mut tx).await?;
    tx.commit().await?;

    let count = response.items.len();
    let mut text = format!(
        "Saved {count} {}:",
        if count == 1 { "item" } else { "items" }
    );
    for item in &response.items {
        text.push_str("\n• ");
        text.push_str(&describe(item, &lists, &sections, timezone));
    }
    if let Some(warning) = &response.warning {
        text.push_str("\n\n⚠️ ");
        text.push_str(warning);
    }

    let buttons = Callback::undo(&response.items)
        .map(|undo| Button {
            label: "Undo".to_owned(),
            data: undo.to_data(),
        })
        .into_iter()
        .collect();
    Ok(Reply { text, buttons })
}

/// Lists up to [`MAX_LISTED`] items with Done buttons only for open items.
fn item_list(heading: &str, items: &[Item], timezone: Tz, empty: &str) -> Reply {
    if items.is_empty() {
        return Reply::text(empty);
    }

    let mut text = format!("{heading} ({}):", items.len());
    let mut buttons = Vec::new();
    let mut shortened = false;
    for item in items.iter().take(MAX_LISTED) {
        text.push_str("\n• ");
        let title = listed_title(&item.title);
        shortened |= title != item.title;
        text.push_str(&title);
        if let Some(rule) = item.recurrence {
            text.push_str(&format!(" (repeats {rule})"));
        }
        if item.completed_at.is_some() {
            text.push_str(" (completed)");
        }
        if let Some(due_at) = item.due_at {
            text.push_str(&format!(" (due {})", local_time(due_at, timezone)));
        }
        if item.completed_at.is_none() {
            buttons.push(Button {
                label: format!("✓ {}", capture::truncate(&item.title, BUTTON_TITLE_CHARS)),
                data: Callback::Done(item.id.clone()).to_data(),
            });
        }
    }
    if items.len() > MAX_LISTED {
        text.push_str(&format!(
            "\n…and {} more (showing first {MAX_LISTED} results).",
            items.len() - MAX_LISTED
        ));
    }
    if shortened {
        text.push_str("\nLong titles shortened.");
    }
    Reply { text, buttons }
}

fn listed_title(title: &str) -> String {
    if title.encode_utf16().count() <= LIST_TITLE_UNITS {
        return title.to_owned();
    }
    let mut units = 0;
    let mut result: String = title
        .chars()
        .take_while(|character| {
            units += character.len_utf16();
            units < LIST_TITLE_UNITS
        })
        .collect();
    result.push('…');
    result
}

/// One line about a captured item, such as `Milk (Groceries › Dairy)`.
fn describe(item: &Item, lists: &[List], sections: &[Section], timezone: Tz) -> String {
    let mut details = Vec::new();
    if let Some(list) = lists.iter().find(|list| list.id == item.list_id) {
        let section = item
            .section_id
            .as_ref()
            .and_then(|id| sections.iter().find(|section| section.id == *id));
        details.push(match section {
            Some(section) => format!("{} › {}", list.name, section.name),
            None => list.name.clone(),
        });
    }
    if let Some(due_at) = item.due_at {
        details.push(format!("due {}", local_time(due_at, timezone)));
    }
    if let Some(remind_at) = item.remind_at {
        details.push(format!("remind {}", local_time(remind_at, timezone)));
    }
    if let Some(rule) = item.recurrence {
        details.push(format!("repeats {rule}"));
    }

    if details.is_empty() {
        item.title.clone()
    } else {
        format!("{} ({})", item.title, details.join(", "))
    }
}

fn local_time(time: Timestamp, timezone: Tz) -> String {
    DateTime::<Utc>::from(time)
        .with_timezone(&timezone)
        .format("%a %b %-d %H:%M")
        .to_string()
}

/// What a tapped button asks for. See the module docs for the text form.
#[derive(Debug, PartialEq, Eq)]
enum Callback {
    Done(ItemId),
    Undo { first: ItemId, last: ItemId },
}

impl Callback {
    /// The Undo action for the items of one capture, or `None` when there are none.
    fn undo(items: &[Item]) -> Option<Self> {
        let ids = || items.iter().map(|item| &item.id);
        let first = ids().min_by(|a, b| a.as_str().cmp(b.as_str()))?;
        let last = ids().max_by(|a, b| a.as_str().cmp(b.as_str()))?;
        Some(Self::Undo {
            first: first.clone(),
            last: last.clone(),
        })
    }

    fn to_data(&self) -> String {
        match self {
            Self::Done(id) => format!("done:{id}"),
            Self::Undo { first, last } if first == last => format!("undo:{first}"),
            Self::Undo { first, last } => format!("undo:{first}-{last}"),
        }
    }

    /// Reads button data. Ids must be ULIDs, so other text is rejected early.
    fn parse(data: &str) -> Option<Self> {
        if let Some(id) = data.strip_prefix("done:") {
            return item_id(id).map(Self::Done);
        }

        let ids = data.strip_prefix("undo:")?;
        let (first, last) = ids.split_once('-').unwrap_or((ids, ids));
        Some(Self::Undo {
            first: item_id(first)?,
            last: item_id(last)?,
        })
    }
}

/// Parses a ULID and returns it in the uppercase form the server stores.
fn item_id(text: &str) -> Option<ItemId> {
    ulid::Ulid::from_string(text)
        .ok()
        .map(|id| ItemId::from(id.to_string()))
}

/// Runs the action of a tapped button and returns the notice to show.
async fn run_callback(state: &AppState, data: Option<&str>) -> Result<String, ApiError> {
    let Some(callback) = data.and_then(Callback::parse) else {
        return Ok("This button is not supported.".to_owned());
    };

    match callback {
        Callback::Done(id) => match store::items::complete(&state.db, &id).await {
            Ok(item) => Ok(format!("Done: {}", item.title)),
            Err(StoreError::NotFound(_)) => Ok("That item no longer exists.".to_owned()),
            Err(error) => Err(error.into()),
        },
        Callback::Undo { first, last } => {
            match store::items::delete_capture(&state.db, &first, &last).await? {
                0 => Ok("Nothing to undo.".to_owned()),
                1 => Ok("Removed 1 item.".to_owned()),
                count => Ok(format!("Removed {count} items.")),
            }
        }
    }
}

#[cfg(test)]
mod tests {
    use chrono::{TimeZone as _, Utc};

    use dane_tasks_shared::ItemId;

    use super::{Callback, command, start_of_tomorrow};

    const FIRST: &str = "01KCA0000000000000000000AA";
    const LAST: &str = "01KCA0000000000000000000ZZ";

    fn id(text: &str) -> ItemId {
        ItemId::from(text.to_owned())
    }

    #[test]
    fn callback_data_round_trips_within_telegram_limit() {
        let cases = [
            Callback::Done(id(FIRST)),
            Callback::Undo {
                first: id(FIRST),
                last: id(FIRST),
            },
            Callback::Undo {
                first: id(FIRST),
                last: id(LAST),
            },
        ];

        for callback in cases {
            let data = callback.to_data();
            assert!(data.len() <= 64, "{data} is {} bytes", data.len());
            assert_eq!(Callback::parse(&data).as_ref(), Some(&callback), "{data}");
        }
    }

    #[test]
    fn bad_callback_data_is_rejected() {
        for data in [
            "",
            "done:",
            "done:not-an-id",
            "undo:x-y",
            "delete:01KCA0000000000000000000AA",
        ] {
            assert_eq!(Callback::parse(data), None, "{data}");
        }
        // Lowercase ids become the stored uppercase form.
        assert_eq!(
            Callback::parse(&format!("done:{}", FIRST.to_lowercase())),
            Some(Callback::Done(id(FIRST)))
        );
    }

    #[test]
    fn commands_are_recognized() {
        let cases = [
            ("/today", Some(("today", ""))),
            (" /Inbox@my_bot extra", Some(("inbox", "extra"))),
            (" /FIND@my_bot  café + %_ \n", Some(("find", "café + %_"))),
            (
                "/find\n  notes with spaces",
                Some(("find", "notes with spaces")),
            ),
            ("/find@my_bot \t", Some(("find", ""))),
            ("buy milk /today", None),
            ("/", Some(("", ""))),
            ("/ \n", Some(("", ""))),
        ];

        for (text, expected) in cases {
            let command = command(text);
            assert_eq!(
                command.as_ref().map(|(name, args)| (name.as_str(), *args)),
                expected,
                "{text:?}"
            );
        }
    }

    #[test]
    fn tomorrow_starts_at_local_midnight() {
        let now = Utc
            .with_ymd_and_hms(2026, 12, 10, 7, 0, 0)
            .single()
            .expect("valid time");

        // 23:00 on Dec 9 in Los Angeles, so tomorrow is Dec 10 at 08:00 UTC.
        let start = start_of_tomorrow(now, chrono_tz::America::Los_Angeles);

        assert_eq!(start.to_string(), "2026-12-10T08:00:00Z");
    }
}
