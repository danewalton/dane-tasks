//! Natural-language capture: free text in, one or more saved items out.
//!
//! The flow for one capture:
//!
//! ```text
//! text ──► read lists/sections ──► CaptureParser (LLM, outside any transaction)
//!                                        │
//!          Ok(parsed items) ◄────────────┴────────────► Err(timeout, bad reply, ...)
//!                │                                             │
//!   check and place each item                       one Inbox item with the raw text
//!                └──────────────► insert all in one write transaction ◄──┘
//! ```
//!
//! The LLM reply is untrusted. It can only choose among existing lists and sections by name,
//! and every value is checked before it is saved. When anything goes wrong with the LLM, the
//! text is still saved, so a thought is never lost.

use std::fmt;
use std::future::Future;
use std::pin::Pin;

use chrono::{DateTime, Utc};
use chrono_tz::Tz;
use serde::Deserialize;
use sqlx::SqlitePool;

use dane_tasks_shared::{CapturePreviewResponse, CaptureRequest, CaptureResponse, Recurrence};

use crate::error::{ApiError, ErrorChain};
use crate::store::{self, StoreError};

pub(crate) use openai::OpenAiParser;
pub(crate) use place::truncate;

mod cadence;
mod openai;
mod place;

/// A boxed future, so [`CaptureParser`] can be used as `dyn CaptureParser`.
pub type BoxFuture<'a, T> = Pin<Box<dyn Future<Output = T> + Send + 'a>>;

/// Turns captured text into rough items.
///
/// The server uses an OpenAI-compatible LLM. Tests use a fixed parser instead. The result is
/// treated as untrusted: the capture pipeline checks and cleans every field before saving.
pub trait CaptureParser: fmt::Debug + Send + Sync {
    /// Parses `input.text`.
    ///
    /// # Errors
    ///
    /// Returns an error if the parser cannot produce items. The caller then saves the text as
    /// one Inbox item.
    fn parse<'a>(
        &'a self,
        input: &'a ParseInput,
    ) -> BoxFuture<'a, Result<Vec<ParsedItem>, ParseError>>;
}

/// What the parser gets to work with.
#[derive(Clone, Debug)]
pub struct ParseInput {
    /// The captured text, trimmed.
    pub text: String,

    /// The current time in the user's time zone, used for words such as "tomorrow".
    pub now: DateTime<Tz>,

    /// Existing lists and their sections, so the parser can pick one by name.
    pub lists: Vec<ListContext>,
}

/// A list name and the names of its sections.
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct ListContext {
    pub name: String,
    pub sections: Vec<String>,
}

/// One item as the parser returned it, before any checks.
#[derive(Clone, Debug, Default, Deserialize)]
pub struct ParsedItem {
    pub title: String,

    #[serde(default)]
    pub notes: String,

    /// Name of an existing list. Unknown names go to the Inbox.
    #[serde(default)]
    pub list: Option<String>,

    /// Name of an existing section in `list`. Unknown names mean no section.
    #[serde(default)]
    pub section: Option<String>,

    /// ISO-8601 time, ideally with an offset. A time without an offset is read in the
    /// capture's time zone.
    #[serde(default)]
    pub due_at: Option<String>,

    #[serde(default)]
    pub remind_at: Option<String>,

    #[serde(default)]
    pub recurrence: Option<Recurrence>,

    /// Should be 0 to 3. Other values become 0.
    #[serde(default)]
    pub priority: i64,
}

/// Why the parser produced no items.
#[derive(Debug, thiserror::Error)]
pub enum ParseError {
    #[error("LLM request timed out")]
    Timeout,

    #[error("LLM request failed")]
    Request(#[source] reqwest::Error),

    #[error("LLM returned HTTP {0}")]
    Status(reqwest::StatusCode),

    #[error("LLM refused to parse the text")]
    Refused,

    #[error("LLM reply has no content")]
    NoContent,

    #[error("LLM reply is not valid capture JSON")]
    InvalidOutput(#[source] serde_json::Error),
}

/// A capture that could not be saved.
#[derive(Debug, thiserror::Error)]
pub(crate) enum CaptureError {
    #[error("text must not be empty")]
    EmptyText,

    #[error("{0}")]
    InvalidPreview(&'static str),

    #[error(transparent)]
    Store(#[from] StoreError),
}

impl From<sqlx::Error> for CaptureError {
    fn from(error: sqlx::Error) -> Self {
        Self::Store(error.into())
    }
}

impl From<CaptureError> for ApiError {
    fn from(error: CaptureError) -> Self {
        match error {
            CaptureError::EmptyText => Self::invalid_request("text must not be empty"),
            CaptureError::InvalidPreview(message) => Self::invalid_request(message),
            CaptureError::Store(error) => error.into(),
        }
    }
}

const NO_ITEMS_WARNING: &str = "LLM found no items; saved the text to Inbox as one item";

/// Parses `request.text` and saves the items in one transaction.
///
/// The text is kept in `raw_input` of every item. If the parser fails or returns nothing
/// usable, the text is saved as one Inbox item and the response has a `warning`.
///
/// # Errors
///
/// Returns [`CaptureError::EmptyText`] for blank text, or a store error if saving fails.
pub(crate) async fn run(
    db: &SqlitePool,
    parser: &dyn CaptureParser,
    default_timezone: Tz,
    request: CaptureRequest,
) -> Result<CaptureResponse, CaptureError> {
    let text = request.text.trim();
    if text.is_empty() {
        return Err(CaptureError::EmptyText);
    }
    let timezone = timezone(request.timezone.as_deref(), default_timezone);
    let source = request.source.as_deref().unwrap_or("unknown");
    let preview_items = request.preview_items;
    let raw_input = request.text.as_str();

    // The LLM call can take seconds, so it runs before the write transaction starts.
    let now = Utc::now().with_timezone(&timezone);
    let parsed = if preview_items.is_none() {
        let input = ParseInput {
            text: text.to_owned(),
            now,
            lists: list_context(db).await?,
        };
        Some(parser.parse(&input).await)
    } else {
        None
    };

    // Lists are read again inside the transaction, so an item can never point to a list or
    // section that was deleted while the LLM was working.
    let mut tx = store::begin_write(db).await?;
    let inbox = store::lists::inbox(&mut tx).await?;
    let lists = store::lists::all(&mut tx).await?;
    let sections = store::sections::all(&mut tx).await?;
    let places = place::Places::new(&inbox.id, &lists, &sections);
    let (new_items, warning) = if let Some(preview_items) = preview_items {
        (
            places
                .items_from_preview(preview_items, timezone, raw_input)
                .map_err(CaptureError::InvalidPreview)?,
            None,
        )
    } else {
        parsed_items(
            parsed.expect("capture parsing runs unless preview items were supplied"),
            &places,
            now,
            raw_input,
            source,
            false,
        )
    };

    let mut items = Vec::with_capacity(new_items.len());
    for item in new_items {
        items.push(store::items::insert(&mut tx, item).await?);
    }
    tx.commit().await?;

    tracing::info!(
        source,
        items = items.len(),
        fallback = warning.is_some(),
        "captured"
    );
    Ok(CaptureResponse { items, warning })
}

/// Parses and places items without saving them, for the optional iOS review flow.
pub(crate) async fn preview(
    db: &SqlitePool,
    parser: &dyn CaptureParser,
    default_timezone: Tz,
    request: CaptureRequest,
) -> Result<CapturePreviewResponse, CaptureError> {
    let text = request.text.trim();
    if text.is_empty() {
        return Err(CaptureError::EmptyText);
    }
    let timezone = timezone(request.timezone.as_deref(), default_timezone);
    let source = request.source.as_deref().unwrap_or("unknown");
    let now = Utc::now().with_timezone(&timezone);
    let input = ParseInput {
        text: text.to_owned(),
        now,
        lists: list_context(db).await?,
    };
    let parsed = parser.parse(&input).await;

    let mut tx = db.begin().await?;
    let inbox = store::lists::inbox(&mut tx).await?;
    let lists = store::lists::all(&mut tx).await?;
    let sections = store::sections::all(&mut tx).await?;
    let places = place::Places::new(&inbox.id, &lists, &sections);
    let (items, warning) = parsed_items(parsed, &places, now, &request.text, source, true);
    tx.commit().await?;

    Ok(CapturePreviewResponse {
        items: place::preview_items(items),
        warning,
    })
}

fn parsed_items(
    parsed: Result<Vec<ParsedItem>, ParseError>,
    places: &place::Places<'_>,
    now: DateTime<Tz>,
    raw_input: &str,
    source: &str,
    is_preview: bool,
) -> (Vec<store::items::NewItem>, Option<String>) {
    match parsed {
        Ok(parsed) => {
            let items = place::new_items(parsed, places, now, raw_input);
            if items.is_empty() {
                tracing::warn!(source, "LLM found no items; saving the text to Inbox");
                (
                    vec![place::fallback(raw_input, places.inbox_id(), now)],
                    Some(if is_preview {
                        "LLM found no items; saving will keep the text as one Inbox item".to_owned()
                    } else {
                        NO_ITEMS_WARNING.to_owned()
                    }),
                )
            } else {
                (items, None)
            }
        }
        Err(error) => {
            tracing::warn!(
                source,
                error = %ErrorChain(&error),
                "capture parsing failed; saving the text to Inbox"
            );
            let item = place::fallback(raw_input, places.inbox_id(), now);
            let warning = if is_preview {
                format!("{error}; saving will keep the text as one Inbox item")
            } else {
                format!("{error}; saved the text to Inbox as one item")
            };
            (vec![item], Some(warning))
        }
    }
}

/// Uses the request's time zone, or `default` when it is missing or not a valid IANA name.
/// A bad name should not cost the user their capture.
fn timezone(name: Option<&str>, default: Tz) -> Tz {
    let Some(name) = name.map(str::trim).filter(|name| !name.is_empty()) else {
        return default;
    };
    name.parse().unwrap_or_else(|_| {
        tracing::warn!(
            timezone = name,
            "unknown time zone in capture; using the default"
        );
        default
    })
}

async fn list_context(db: &SqlitePool) -> Result<Vec<ListContext>, sqlx::Error> {
    let mut tx = db.begin().await?;
    let lists = store::lists::all(&mut tx).await?;
    let sections = store::sections::all(&mut tx).await?;
    tx.commit().await?;

    Ok(lists
        .into_iter()
        .map(|list| ListContext {
            sections: sections
                .iter()
                .filter(|section| section.list_id == list.id)
                .map(|section| section.name.clone())
                .collect(),
            name: list.name,
        })
        .collect())
}

#[cfg(test)]
mod tests {
    use std::fmt;
    use std::time::Duration;

    use chrono::Offset as _;
    use chrono_tz::Tz;
    use sqlx::SqlitePool;
    use tempfile::TempDir;
    use wiremock::matchers::method;
    use wiremock::{Mock, MockServer, ResponseTemplate};

    use dane_tasks_shared::{
        CaptureRequest, CreateListRequest, CreateSectionRequest, Item, List, Priority,
    };

    use super::{
        BoxFuture, CaptureError, CaptureParser, OpenAiParser, ParseError, ParseInput, ParsedItem,
        run,
    };
    use crate::config::LlmConfig;
    use crate::{db, store};

    const LA: Tz = chrono_tz::America::Los_Angeles;

    type ParseFn = dyn Fn(&ParseInput) -> Result<Vec<ParsedItem>, ParseError> + Send + Sync;

    /// Answers every parse with a fixed function, which may also check the input.
    struct FnParser(Box<ParseFn>);

    impl fmt::Debug for FnParser {
        fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
            f.write_str("FnParser")
        }
    }

    impl CaptureParser for FnParser {
        fn parse<'a>(
            &'a self,
            input: &'a ParseInput,
        ) -> BoxFuture<'a, Result<Vec<ParsedItem>, ParseError>> {
            Box::pin(async move { (self.0)(input) })
        }
    }

    fn parser(
        parse: impl Fn(&ParseInput) -> Result<Vec<ParsedItem>, ParseError> + Send + Sync + 'static,
    ) -> FnParser {
        FnParser(Box::new(parse))
    }

    async fn database() -> (SqlitePool, TempDir) {
        let dir = tempfile::tempdir().expect("create temporary directory");
        let url = format!(
            "sqlite://{}?mode=rwc",
            dir.path().join("tasks.db").display()
        );
        let pool = db::connect(&url).await.expect("open test database");
        (pool, dir)
    }

    async fn inbox(db: &SqlitePool) -> List {
        let mut conn = db.acquire().await.expect("open connection");
        store::lists::inbox(&mut conn).await.expect("Inbox exists")
    }

    fn request(text: &str, timezone: Option<&str>) -> CaptureRequest {
        CaptureRequest {
            text: text.to_owned(),
            timezone: timezone.map(str::to_owned),
            source: Some("test".to_owned()),
            preview_items: None,
        }
    }

    fn due_at(item: &Item) -> Option<String> {
        item.due_at.map(|time| time.to_string())
    }

    #[tokio::test]
    async fn splits_items_and_places_them_by_name() {
        let (db, _dir) = database().await;
        let list_request = CreateListRequest {
            name: "Groceries".to_owned(),
            color: None,
            icon: None,
            folder_id: None,
            sort_order: None,
        };
        let groceries = store::lists::create(&db, list_request)
            .await
            .expect("create list");
        let section_request = CreateSectionRequest {
            list_id: groceries.id.clone(),
            name: "Dairy".to_owned(),
            sort_order: None,
        };
        let dairy = store::sections::create(&db, section_request)
            .await
            .expect("create section");

        let text = "groceries: milk, eggs; also remind me thu 2pm to call dentist";
        let parser = parser(|input| {
            let groceries = input.lists.iter().find(|list| list.name == "Groceries");
            assert_eq!(
                groceries.map(|list| list.sections.as_slice()),
                Some(["Dairy".to_owned()].as_slice()),
                "lists in the prompt: {:?}",
                input.lists
            );
            Ok(vec![
                ParsedItem {
                    title: "Milk".to_owned(),
                    list: Some("groceries".to_owned()),
                    section: Some(" dairy ".to_owned()),
                    ..ParsedItem::default()
                },
                ParsedItem {
                    title: "Eggs".to_owned(),
                    list: Some("Groceries".to_owned()),
                    section: Some("Bakery".to_owned()),
                    ..ParsedItem::default()
                },
                ParsedItem {
                    title: "Call dentist".to_owned(),
                    list: Some("Errands".to_owned()),
                    section: Some("Dairy".to_owned()),
                    remind_at: Some("2026-12-10T14:00:00-08:00".to_owned()),
                    priority: 2,
                    ..ParsedItem::default()
                },
            ])
        });

        let response = run(&db, &parser, LA, request(text, None))
            .await
            .expect("capture succeeds");

        assert_eq!(response.warning, None);
        let inbox = inbox(&db).await;
        let placed: Vec<_> = response
            .items
            .iter()
            .map(|item| (item.title.as_str(), &item.list_id, item.section_id.as_ref()))
            .collect();
        assert_eq!(
            placed,
            [
                ("Milk", &groceries.id, Some(&dairy.id)),
                // Known list, unknown section: keep the list, no section.
                ("Eggs", &groceries.id, None),
                // Unknown list: Inbox, and a section name from another list is ignored.
                ("Call dentist", &inbox.id, None),
            ]
        );
        assert!(
            response
                .items
                .iter()
                .all(|item| item.raw_input.as_deref() == Some(text)),
            "{:?}",
            response.items
        );
        let dentist = &response.items[2];
        assert_eq!(
            dentist.remind_at.map(|time| time.to_string()).as_deref(),
            Some("2026-12-10T22:00:00Z")
        );
        assert_eq!(dentist.priority, Priority::MEDIUM);
    }

    #[tokio::test]
    async fn parser_timeout_saves_raw_text_to_inbox_with_warning() {
        let (db, _dir) = database().await;
        let parser = parser(|_| Err(ParseError::Timeout));
        let text = "  call mom about the trip\nand ask about dates  ";

        let response = run(&db, &parser, LA, request(text, None))
            .await
            .expect("capture succeeds");

        let [item] = response.items.as_slice() else {
            panic!("expected one item, got {:?}", response.items);
        };
        assert_eq!(item.list_id, inbox(&db).await.id);
        assert_eq!(item.section_id, None);
        assert_eq!(item.title, "call mom about the trip");
        assert_eq!(item.notes, "call mom about the trip\nand ask about dates");
        assert_eq!(item.raw_input.as_deref(), Some(text));
        assert_eq!(item.due_at, None);
        let warning = response.warning.expect("fallback sets a warning");
        assert!(warning.contains("timed out"), "{warning}");
    }

    #[tokio::test]
    async fn slow_llm_times_out_and_falls_back() {
        let (db, _dir) = database().await;
        let server = MockServer::start().await;
        Mock::given(method("POST"))
            .respond_with(ResponseTemplate::new(200).set_delay(Duration::from_secs(30)))
            .mount(&server)
            .await;
        let config = LlmConfig {
            api_base: server.uri(),
            api_key: "test-key".to_owned().into(),
            model: "test-model".to_owned(),
        };
        let parser = OpenAiParser::new(reqwest::Client::new(), &config)
            .with_timeout(Duration::from_millis(100));

        let capture = run(&db, &parser, LA, request("water the plants", None));
        let response = tokio::time::timeout(Duration::from_secs(5), capture)
            .await
            .expect("the LLM timeout fires first")
            .expect("capture succeeds");

        assert_eq!(response.items.len(), 1);
        assert_eq!(response.items[0].title, "water the plants");
        let warning = response.warning.expect("fallback sets a warning");
        assert!(warning.contains("timed out"), "{warning}");
    }

    #[tokio::test]
    async fn no_usable_items_falls_back_to_inbox() {
        let (db, _dir) = database().await;
        let parser = parser(|_| {
            Ok(vec![ParsedItem {
                title: "   ".to_owned(),
                ..ParsedItem::default()
            }])
        });

        let response = run(&db, &parser, LA, request("buy stamps", None))
            .await
            .expect("capture succeeds");

        assert_eq!(response.items.len(), 1);
        assert_eq!(response.items[0].title, "buy stamps");
        assert!(response.warning.is_some());
    }

    #[tokio::test]
    async fn uses_request_timezone_and_falls_back_for_bad_names() {
        let (db, _dir) = database().await;
        // December, so Los Angeles is on standard time (UTC-8).
        let cases = [
            (
                "valid",
                Some("Asia/Tokyo"),
                9 * 3600,
                "2026-12-10T00:00:00Z",
            ),
            (
                "invalid",
                Some("Mars/Olympus_Mons"),
                -8 * 3600,
                "2026-12-10T17:00:00Z",
            ),
            ("missing", None, -8 * 3600, "2026-12-10T17:00:00Z"),
        ];

        for (name, timezone, offset, expected) in cases {
            let parser = parser(move |input| {
                let actual = input.now.offset().fix().local_minus_utc();
                assert_eq!(actual, offset, "case {name}: {:?}", input.now);
                Ok(vec![ParsedItem {
                    title: "Pay rent".to_owned(),
                    // No offset, so it is read in the capture's time zone.
                    due_at: Some("2026-12-10T09:00:00".to_owned()),
                    ..ParsedItem::default()
                }])
            });

            let response = run(&db, &parser, LA, request("pay rent tomorrow 9am", timezone))
                .await
                .expect("capture succeeds");

            assert_eq!(
                due_at(&response.items[0]).as_deref(),
                Some(expected),
                "case {name}"
            );
        }
    }

    #[tokio::test]
    async fn blank_text_is_rejected() {
        let (db, _dir) = database().await;
        let parser = parser(|_| panic!("blank text must not reach the parser"));

        let result = run(&db, &parser, LA, request(" \n ", None)).await;

        assert!(matches!(result, Err(CaptureError::EmptyText)), "{result:?}");
    }
}
