//! Runs each `rem` command against the server and prints the result.

use std::io::{self, Write};
use std::path::PathBuf;

use anyhow::{Context as _, bail};
use chrono::{DateTime, Utc};

use dane_tasks_shared::{
    CaptureRequest, INBOX_LIST_NAME, Item, SearchItemsQuery, StateResponse, Timestamp,
};

use crate::cli::{Cli, Command};
use crate::client::Client;
use crate::config::{self, Config, FileConfig, Paths};
use crate::render::{Place, View};
use crate::short_id::{self, MatchError, ShortId};
use crate::snooze::Snooze;
use crate::{init, undo};

/// Sent as `source` with every capture, for server logs.
const CAPTURE_SOURCE: &str = "cli";

/// What a command needs besides its arguments.
pub(crate) struct Context {
    pub(crate) client: Client,
    pub(crate) config: Config,

    /// File that remembers the last capture for `rem undo`.
    pub(crate) last_capture: PathBuf,

    /// Decides "today" and "tomorrow". Passed in so tests are repeatable.
    pub(crate) now: DateTime<Utc>,
}

/// Runs the parsed command line using the real environment, terminal, and clock.
///
/// # Errors
///
/// Returns any failure so `main` can print it and exit non-zero.
pub(crate) async fn run(cli: Cli) -> anyhow::Result<()> {
    let paths = Paths::from_lookup(|name| std::env::var(name).ok())?;
    let mut out = io::stdout().lock();

    let command = match cli.command {
        Some(Command::Init) => return init::run(&paths, &mut io::stdin().lock(), &mut out).await,
        Some(command) => command,
        None => Command::Add { text: cli.text },
    };

    let file = FileConfig::load_from_disk(&paths.config_file)?;
    let config = Config::resolve(
        file,
        |name| std::env::var(name).ok(),
        config::detect_system_timezone(),
        &paths.config_file,
    )?;
    let context = Context {
        client: Client::new(&config)?,
        config,
        last_capture: paths.last_capture,
        now: Utc::now(),
    };

    execute(command, &context, &mut out).await
}

/// Runs one command. `Init` is handled by [`run`] because it needs no saved settings.
async fn execute(command: Command, context: &Context, out: &mut impl Write) -> anyhow::Result<()> {
    match command {
        Command::Add { text } => capture(context, &text.join(" "), out).await,
        Command::Undo => undo(context, out).await,
        Command::Find { text } => search(context, &text.join(" "), out).await,
        Command::Today => {
            let state = context.client.state().await?;
            view(context, &state).write_today(out)?;
            Ok(())
        }
        Command::Inbox => show_list(context, INBOX_LIST_NAME, out).await,
        Command::Ls { list } if list.is_empty() => {
            let state = context.client.state().await?;
            view(context, &state).write_lists(out)?;
            Ok(())
        }
        Command::Ls { list } => show_list(context, &list.join(" "), out).await,
        Command::Done { id } => done(context, &id, out).await,
        Command::Snooze { id, duration } => snooze(context, &id, duration, out).await,
        Command::Subtask { task, action } => {
            crate::subtasks::run(&context.client, &task, action, out).await
        }
        Command::Init => bail!("`rem init` cannot run here"),
    }
}

fn view<'a>(context: &Context, state: &'a StateResponse) -> View<'a> {
    View::new(state, context.config.timezone, context.now)
}

async fn search(context: &Context, text: &str, out: &mut impl Write) -> anyhow::Result<()> {
    let text = text.trim();
    if text.is_empty() {
        bail!("nothing to find: type some text after `rem find`");
    }
    let response = context
        .client
        .search_items(&SearchItemsQuery { q: text.to_owned() })
        .await?;
    if response.items.is_empty() {
        writeln!(out, "No matching tasks.")?;
        return Ok(());
    }
    let state = context.client.state().await?;
    view(context, &state).write_search(out, &response.items)?;
    Ok(())
}

async fn capture(context: &Context, text: &str, out: &mut impl Write) -> anyhow::Result<()> {
    let text = text.trim();
    if text.is_empty() {
        bail!("nothing to capture: type some text after `rem`");
    }

    let response = context
        .client
        .capture(&CaptureRequest {
            text: text.to_owned(),
            timezone: Some(context.config.timezone.name().to_owned()),
            source: Some(CAPTURE_SOURCE.to_owned()),
            preview_items: None,
        })
        .await?;

    // Save first: the items exist now, so `rem undo` must work even if printing fails.
    let captured: Vec<undo::Captured> = response.items.iter().map(undo::Captured::from).collect();
    undo::save_to_disk(&context.last_capture, &captured)?;

    // The state is needed only for list and section names. If it fails, the capture still
    // worked, so print the items without names instead of failing.
    let state = match context.client.state().await {
        Ok(state) => state,
        Err(_) => StateResponse {
            folders: Vec::new(),
            lists: Vec::new(),
            sections: Vec::new(),
            items: Vec::new(),
            server_time: Timestamp::try_from(context.now).unwrap_or_else(|_| Timestamp::now()),
        },
    };
    let view = view(context, &state);
    writeln!(out, "Added")?;
    view.write_items(out, &response.items, Place::Show)?;
    if let Some(warning) = &response.warning {
        writeln!(out, "Warning: {warning}")?;
    }
    Ok(())
}

async fn undo(context: &Context, out: &mut impl Write) -> anyhow::Result<()> {
    let captured = undo::load_from_disk(&context.last_capture)?;
    if captured.is_empty() {
        bail!("nothing to undo");
    }

    // If a delete fails, the file stays so `rem undo` can be run again. Items that are
    // already gone are skipped, so a retry does not fail on them.
    for item in &captured {
        let short = ShortId::new(item.id.as_str());
        match context.client.delete_item(&item.id).await {
            Ok(()) => writeln!(out, "Deleted {short}  {}", item.title)?,
            Err(error) if error.is_not_found() => {
                writeln!(out, "Already gone {short}  {}", item.title)?;
            }
            Err(error) => return Err(error.into()),
        }
    }
    undo::clear_on_disk(&context.last_capture)?;
    Ok(())
}

async fn show_list(context: &Context, name: &str, out: &mut impl Write) -> anyhow::Result<()> {
    let state = context.client.state().await?;
    let view = view(context, &state);
    let Some(list) = view.find_list(name) else {
        bail!(
            "no list named {name:?}; lists: {}",
            view.list_names().join(", ")
        );
    };
    view.write_list(out, list)?;
    Ok(())
}

/// Finds the open item whose ID matches `input`. Completed items are skipped so an old
/// item cannot make a short ID ambiguous.
fn find_open<'a>(state: &'a StateResponse, input: &str) -> Result<&'a Item, MatchError> {
    let open = state
        .items
        .iter()
        .filter(|item| item.completed_at.is_none());
    short_id::find(open, input)
}

async fn done(context: &Context, input: &str, out: &mut impl Write) -> anyhow::Result<()> {
    let state = context.client.state().await?;
    let item = find_open(&state, input)?;
    let item = context.client.complete_item(&item.id).await?;
    view(context, &state).write_item(out, "Done", &item, Place::Show)?;
    Ok(())
}

async fn snooze(
    context: &Context,
    input: &str,
    duration: Snooze,
    out: &mut impl Write,
) -> anyhow::Result<()> {
    let state = context.client.state().await?;
    let item = find_open(&state, input)?;
    let request = duration
        .to_request(context.now, context.config.timezone)
        .context("cannot work out the snooze time")?;
    let item = context.client.snooze_item(&item.id, &request).await?;
    view(context, &state).write_item(out, "Snoozed", &item, Place::Show)?;
    Ok(())
}

#[cfg(test)]
mod tests {
    use std::io::Cursor;
    use std::sync::Arc;

    use axum::extract::State;
    use axum::http::StatusCode;
    use axum::routing::{get, post};
    use serde::Serialize;
    use serde::de::DeserializeOwned;
    use tempfile::TempDir;
    use tokio::net::TcpListener;

    use dane_tasks_api::capture::{BoxFuture, CaptureParser, ParseError, ParseInput, ParsedItem};
    use dane_tasks_api::{AppState, db, router};
    use dane_tasks_shared::{
        CaptureRequest, CaptureResponse, CreateItemRequest, CreateListRequest,
        CreateSectionRequest, INBOX_LIST_NAME, Item, List, Section, StateResponse,
    };

    use super::{Context, execute};
    use crate::cli::Command;
    use crate::client::{Client, ClientError};
    use crate::config::{Config, FileConfig, Paths, Token};
    use crate::short_id::{MatchError, ShortId};
    use crate::snooze::Snooze;
    use crate::{init, undo};

    const TOKEN: &str = "cli-test-token";

    // 10:00 in Los Angeles.
    const NOW: &str = "2026-12-10T18:00:00Z";

    fn item_row<'a>(text: &'a str, id: &str) -> Vec<&'a str> {
        text.lines()
            .filter(|line| line.starts_with("| "))
            .map(|line| {
                line.trim_matches('|')
                    .split('|')
                    .map(str::trim)
                    .collect::<Vec<_>>()
            })
            .find(|cells| cells.first() == Some(&id))
            .unwrap_or_else(|| panic!("no row for {id} in:\n{text}"))
    }

    /// The real API server on a random local port, plus a stand-in for `POST /api/capture`.
    ///
    /// The stand-in saves the text as one Inbox item through `POST /api/items` and always
    /// returns a warning, like the server does when the LLM fails. It sits in front of the
    /// real router, so it keeps working after the real capture endpoint exists.
    struct TestServer {
        remote: Remote,

        // Deletes the database when the test ends.
        _dir: TempDir,
    }

    #[derive(Debug)]
    struct TimedOutParser;

    impl CaptureParser for TimedOutParser {
        fn parse<'a>(
            &'a self,
            _: &'a ParseInput,
        ) -> BoxFuture<'a, Result<Vec<ParsedItem>, ParseError>> {
            Box::pin(async { Err(ParseError::Timeout) })
        }
    }

    impl TestServer {
        async fn start() -> Self {
            Self::with_real_capture(false).await
        }

        async fn with_real_capture(real: bool) -> Self {
            let dir = tempfile::tempdir().expect("create temporary directory");
            let database_url = format!(
                "sqlite://{}?mode=rwc",
                dir.path().join("tasks.db").display()
            );
            let config = dane_tasks_api::Config::from_lookup(|name| {
                let value = match name {
                    "DATABASE_URL" => database_url.as_str(),
                    "API_TOKEN" => TOKEN,
                    "LLM_API_BASE" => "http://127.0.0.1:9/v1",
                    "LLM_API_KEY" => "unused",
                    _ => return None,
                };
                Some(value.to_owned())
            })
            .expect("valid server settings");
            let pool = db::connect(&database_url).await.expect("open database");
            let api =
                router(AppState::new(pool, config).with_capture_parser(Arc::new(TimedOutParser)));

            let listener = TcpListener::bind("127.0.0.1:0").await.expect("bind a port");
            let remote = Remote {
                url: format!("http://{}", listener.local_addr().expect("bound address")),
                http: reqwest::Client::new(),
            };
            let app = if real {
                api
            } else {
                axum::Router::new()
                    .route("/api/capture", post(fake_capture))
                    .fallback_service(api)
                    .with_state(Arc::new(remote.clone()))
            };
            tokio::spawn(async move { axum::serve(listener, app).await });

            Self { remote, _dir: dir }
        }

        fn context(&self, last_capture: &TempDir) -> Context {
            let config = Config {
                url: self.remote.url.clone(),
                token: Token::from(TOKEN.to_owned()),
                timezone: chrono_tz::America::Los_Angeles,
            };
            Context {
                client: Client::new(&config).expect("client starts"),
                config,
                last_capture: last_capture.path().join("last-capture.json"),
                now: NOW.parse().expect("valid time"),
            }
        }
    }

    /// Calls the test server directly, without `rem`, to set up and check data.
    #[derive(Clone)]
    struct Remote {
        url: String,
        http: reqwest::Client,
    }

    impl Remote {
        async fn post<T: DeserializeOwned>(&self, path: &str, body: &impl Serialize) -> T {
            self.http
                .post(format!("{}{path}", self.url))
                .bearer_auth(TOKEN)
                .json(body)
                .send()
                .await
                .and_then(reqwest::Response::error_for_status)
                .expect("request succeeds")
                .json()
                .await
                .expect("response is JSON")
        }

        async fn state(&self) -> StateResponse {
            self.http
                .get(format!("{}/api/state", self.url))
                .bearer_auth(TOKEN)
                .send()
                .await
                .expect("request succeeds")
                .json()
                .await
                .expect("response is JSON")
        }

        async fn create_item(
            &self,
            list: &List,
            section: Option<&Section>,
            title: &str,
            due_at: Option<&str>,
        ) -> Item {
            let request = CreateItemRequest {
                list_id: list.id.clone(),
                section_id: section.map(|section| section.id.clone()),
                title: title.to_owned(),
                notes: None,
                due_at: due_at.map(|due_at| due_at.parse().expect("valid timestamp")),
                recurrence: None,
                remind_at: None,
                priority: None,
            };
            self.post("/api/items", &request).await
        }
    }

    async fn fake_capture(
        State(remote): State<Arc<Remote>>,
        axum::Json(request): axum::Json<CaptureRequest>,
    ) -> (StatusCode, axum::Json<CaptureResponse>) {
        assert_eq!(request.source.as_deref(), Some("cli"));
        assert_eq!(request.timezone.as_deref(), Some("America/Los_Angeles"));

        let inbox = remote
            .state()
            .await
            .lists
            .into_iter()
            .find(|list| list.name == INBOX_LIST_NAME)
            .expect("the Inbox exists");
        let item = remote.create_item(&inbox, None, &request.text, None).await;

        (
            StatusCode::CREATED,
            axum::Json(CaptureResponse {
                items: vec![item],
                warning: Some("LLM unavailable".to_owned()),
            }),
        )
    }

    async fn run(context: &Context, command: Command) -> anyhow::Result<String> {
        let mut out = Vec::new();
        execute(command, context, &mut out).await?;
        Ok(String::from_utf8(out).expect("output is UTF-8"))
    }

    async fn run_ok(context: &Context, command: Command) -> String {
        let shown = format!("{command:?}");
        run(context, command)
            .await
            .unwrap_or_else(|error| panic!("{shown} failed: {error:#}"))
    }

    fn short(item: &Item) -> String {
        ShortId::new(item.id.as_str()).to_string()
    }

    #[tokio::test]
    async fn subtask_commands_edit_the_shared_checklist() {
        use crate::cli::Cli;
        use clap::Parser as _;

        let server = TestServer::start().await;
        let dir = tempfile::tempdir().expect("create temporary directory");
        let context = server.context(&dir);
        let inbox = server.remote.state().await.lists.remove(0);
        let task = server
            .remote
            .create_item(&inbox, None, "Camping", None)
            .await;
        let parent = short(&task);
        let command = |args: &[&str]| {
            Cli::try_parse_from(
                ["rem", "subtask", parent.as_str()]
                    .into_iter()
                    .chain(args.iter().copied()),
            )
            .expect("valid checklist command")
            .command
            .expect("parsed subcommand")
        };
        assert_eq!(run_ok(&context, command(&[])).await, "No subtasks.\n");
        run_ok(&context, command(&["add", "Pack", "tent"])).await;
        let children = context
            .client
            .subtasks(&task.id)
            .await
            .expect("read server checklist");
        assert_eq!(children.len(), 1);
        let id = ShortId::new(children[0].id.as_str()).to_string();
        let external: dane_tasks_shared::Subtask = server
            .remote
            .post(
                &format!("/api/items/{}/subtasks", task.id),
                &serde_json::json!({"title":"Buy snacks"}),
            )
            .await;
        let listing = run_ok(&context, command(&["list"])).await;
        assert_eq!(
            listing,
            format!(
                "[ ] {id}  Pack tent\n[ ] {}  Buy snacks\n",
                ShortId::new(external.id.as_str())
            )
        );
        assert_eq!(
            run_ok(&context, command(&["check", &id])).await,
            format!("[x] {id}  Pack tent\n")
        );
        assert_eq!(
            run_ok(&context, command(&["rename", &id, "Dry", "tent"])).await,
            format!("[x] {id}  Dry tent\n")
        );
        assert_eq!(
            run_ok(&context, command(&["uncheck", &id])).await,
            format!("[ ] {id}  Dry tent\n")
        );
        run_ok(&context, command(&["delete", &id])).await;
        assert_eq!(
            context
                .client
                .subtasks(&task.id)
                .await
                .expect("read remaining children"),
            [external]
        );
        assert!(run(&context, command(&["check", &id])).await.is_err());
    }

    #[tokio::test]
    async fn repeating_capture_and_done_work_without_a_model() {
        let server = TestServer::with_real_capture(true).await;
        let dir = tempfile::tempdir().expect("directory");
        let context = server.context(&dir);
        let output = run_ok(
            &context,
            Command::Add {
                text: vec!["Water plants every Monday".to_owned()],
            },
        )
        .await;
        assert!(output.contains("repeats weekly"), "{output}");
        assert!(
            output.contains("Warning: LLM request timed out"),
            "{output}"
        );
        let saved = server.remote.state().await.items.remove(0);
        run_ok(&context, Command::Done { id: short(&saved) }).await;
        let rows = server.remote.state().await.items;
        assert_eq!(rows.len(), 2);
        let open = rows
            .iter()
            .find(|row| row.completed_at.is_none())
            .expect("open successor");
        assert_ne!(saved.id, open.id);
        assert_eq!(open.title, "Water plants");
        assert!(open.due_at > saved.due_at);
    }

    #[tokio::test]
    async fn find_searches_literal_text_across_lists_and_preserves_completed_results() {
        let server = TestServer::start().await;
        let dir = tempfile::tempdir().expect("create temporary directory");
        let context = server.context(&dir);
        let inbox = server.remote.state().await.lists.remove(0);
        let work: List = server
            .remote
            .post(
                "/api/lists",
                &CreateListRequest {
                    name: "Work".to_owned(),
                    color: None,
                    icon: None,
                    folder_id: None,
                    sort_order: None,
                },
            )
            .await;
        let literal = "buy 50%_+&?#\\\" 牛奶 milk";
        let title_match = server
            .remote
            .create_item(&inbox, None, &literal.to_uppercase(), None)
            .await;
        let notes_match: Item = server
            .remote
            .post(
                "/api/items",
                &CreateItemRequest {
                    list_id: work.id.clone(),
                    section_id: None,
                    title: "Notes match".to_owned(),
                    notes: Some(format!("before {literal} after")),
                    recurrence: None,
                    due_at: None,
                    remind_at: None,
                    priority: None,
                },
            )
            .await;
        let completed = server
            .remote
            .create_item(&inbox, None, &format!("Completed {literal}"), None)
            .await;
        // Outside the default state snapshot's 24-hour completed window.
        server
            .remote
            .http
            .patch(format!("{}/api/items/{}", server.remote.url, completed.id))
            .bearer_auth(TOKEN)
            .json(&serde_json::json!({
                "completed_at": (chrono::Utc::now() - chrono::TimeDelta::days(2))
                    .to_rfc3339()
            }))
            .send()
            .await
            .and_then(reqwest::Response::error_for_status)
            .expect("complete an older task");
        let unrelated = server
            .remote
            .create_item(&inbox, None, "buy 50xx 牛奶 milk", None)
            .await;

        let text = run_ok(
            &context,
            Command::Find {
                text: vec![
                    "  buy".to_owned(),
                    "50%_+&?#\\\" 牛奶".to_owned(),
                    "milk  ".to_owned(),
                ],
            },
        )
        .await;
        assert_eq!(item_row(&text, &short(&title_match))[5], "Open");
        assert_eq!(
            item_row(&text, &short(&notes_match)),
            [
                short(&notes_match).as_str(),
                "Notes match",
                "-",
                "-",
                "Work",
                "Open"
            ]
        );
        assert_eq!(item_row(&text, &short(&completed))[5], "Completed");
        assert!(!text.contains(&short(&unrelated)), "{text}");
        for open in [&title_match, &notes_match] {
            assert!(
                text.find(&short(open)) < text.find(&short(&completed)),
                "{text}"
            );
        }

        let text = run_ok(
            &context,
            Command::Find {
                text: vec!["no matching text".to_owned()],
            },
        )
        .await;
        assert_eq!(text, "No matching tasks.\n");
    }

    #[tokio::test]
    async fn find_rejects_blank_text_and_reports_authentication_errors() {
        let server = TestServer::start().await;
        let dir = tempfile::tempdir().expect("create temporary directory");
        let mut context = server.context(&dir);
        context.config.token = Token::from("wrong".to_owned());
        context.client = Client::new(&context.config).expect("client starts");

        for text in [
            vec![],
            vec![" \t\n".to_owned()],
            vec![" ".to_owned(), " ".to_owned()],
        ] {
            let error = run(&context, Command::Find { text })
                .await
                .expect_err("blank query");
            assert!(
                error
                    .to_string()
                    .contains("type some text after `rem find`"),
                "{error:#}"
            );
        }
        let mut out = Vec::new();
        let error = execute(
            Command::Find {
                text: vec!["milk".to_owned()],
            },
            &context,
            &mut out,
        )
        .await
        .expect_err("wrong token");
        assert!(
            matches!(error.downcast_ref::<ClientError>(), Some(ClientError::Api { status, .. }) if *status == StatusCode::UNAUTHORIZED),
            "{error:#}"
        );
        assert!(out.is_empty());
    }

    #[tokio::test]
    async fn find_never_turns_failed_or_malformed_responses_into_empty_results() {
        let dir = tempfile::tempdir().expect("create temporary directory");
        for (status, body) in [
            (
                StatusCode::INTERNAL_SERVER_ERROR,
                r#"{"error":{"code":"internal","message":"Search failed"}}"#,
            ),
            (StatusCode::BAD_GATEWAY, "<html>proxy failure</html>"),
            (StatusCode::OK, "not JSON"),
            (StatusCode::OK, "{}"),
        ] {
            let listener = TcpListener::bind("127.0.0.1:0").await.expect("bind a port");
            let config = Config {
                url: format!("http://{}", listener.local_addr().expect("bound address")),
                token: Token::from(TOKEN.to_owned()),
                timezone: chrono_tz::America::Los_Angeles,
            };
            let context = Context {
                client: Client::new(&config).expect("client starts"),
                config,
                last_capture: dir.path().join("last-capture.json"),
                now: NOW.parse().expect("valid time"),
            };
            let app =
                axum::Router::new().route("/api/items", get(move || async move { (status, body) }));
            let task = tokio::spawn(async move { axum::serve(listener, app).await });
            let mut out = Vec::new();
            let result = execute(
                Command::Find {
                    text: vec!["milk".to_owned()],
                },
                &context,
                &mut out,
            )
            .await;
            task.abort();
            assert!(result.is_err(), "{status} {body}");
            assert!(out.is_empty(), "{out:?}");
        }
    }

    #[tokio::test]
    async fn read_and_change_commands_use_the_server() {
        let server = TestServer::start().await;
        let dir = tempfile::tempdir().expect("create temporary directory");
        let context = server.context(&dir);

        let groceries: List = server
            .remote
            .post(
                "/api/lists",
                &CreateListRequest {
                    name: "Groceries".to_owned(),
                    color: None,
                    icon: None,
                    folder_id: None,
                    sort_order: Some(1),
                },
            )
            .await;
        let dairy: Section = server
            .remote
            .post(
                "/api/sections",
                &CreateSectionRequest {
                    list_id: groceries.id.clone(),
                    name: "Dairy".to_owned(),
                    sort_order: None,
                },
            )
            .await;
        let inbox = server
            .remote
            .state()
            .await
            .lists
            .into_iter()
            .find(|list| list.name == INBOX_LIST_NAME)
            .expect("the Inbox exists");

        let milk = server
            .remote
            .create_item(
                &groceries,
                Some(&dairy),
                "Milk",
                Some("2026-12-10T22:00:00Z"),
            )
            .await;
        let rent = server
            .remote
            .create_item(&inbox, None, "Pay rent", Some("2026-12-09T17:00:00Z"))
            .await;
        let later = server
            .remote
            .create_item(&inbox, None, "Someday", None)
            .await;

        let text = run_ok(&context, Command::Ls { list: Vec::new() }).await;
        assert!(text.contains("| List"), "{text}");
        assert!(text.contains("| Inbox     | 2"), "{text}");
        assert!(text.contains("| Groceries | 1"), "{text}");

        let text = run_ok(
            &context,
            Command::Ls {
                list: vec!["groceries".to_owned()],
            },
        )
        .await;
        assert!(text.starts_with("Groceries (1 open)\nDairy\n"), "{text}");
        assert_eq!(
            item_row(&text, &short(&milk)),
            [short(&milk).as_str(), "Milk", "today 14:00", "-"]
        );

        let text = run_ok(&context, Command::Inbox).await;
        assert!(text.starts_with("Inbox (2 open)\n"), "{text}");
        assert_eq!(
            item_row(&text, &short(&rent)),
            [short(&rent).as_str(), "Pay rent", "yesterday 09:00", "-"]
        );
        assert_eq!(
            item_row(&text, &short(&later)),
            [short(&later).as_str(), "Someday", "-", "-"]
        );

        let text = run_ok(&context, Command::Today).await;
        assert!(text.starts_with("Overdue\n"), "{text}");
        assert!(text.contains("\nToday\n"), "{text}");
        assert_eq!(
            item_row(&text, &short(&rent)),
            [
                short(&rent).as_str(),
                "Pay rent",
                "yesterday 09:00",
                "-",
                "Inbox"
            ]
        );
        assert_eq!(
            item_row(&text, &short(&milk)),
            [
                short(&milk).as_str(),
                "Milk",
                "today 14:00",
                "-",
                "Groceries / Dairy"
            ]
        );

        let error = run(
            &context,
            Command::Ls {
                list: vec!["Nope".to_owned()],
            },
        )
        .await
        .expect_err("unknown list");
        assert!(error.to_string().contains("Groceries"), "{error:#}");

        // Snooze by the shown short ID, upper case works too.
        let text = run_ok(
            &context,
            Command::Snooze {
                id: short(&milk).to_uppercase(),
                duration: Snooze::TomorrowMorning,
            },
        )
        .await;
        assert!(text.starts_with("Snoozed\n"), "{text}");
        assert_eq!(
            item_row(&text, &short(&milk)),
            [
                short(&milk).as_str(),
                "Milk",
                "today 14:00",
                "tomorrow 09:00",
                "Groceries / Dairy"
            ]
        );
        let snoozed = server
            .remote
            .state()
            .await
            .items
            .into_iter()
            .find(|item| item.id == milk.id)
            .expect("milk exists");
        assert_eq!(
            snoozed.remind_at.map(|at| at.to_string()).as_deref(),
            Some("2026-12-11T17:00:00Z")
        );

        run_ok(
            &context,
            Command::Snooze {
                id: milk.id.to_string(),
                duration: Snooze::Minutes(30),
            },
        )
        .await;

        let text = run_ok(&context, Command::Done { id: short(&rent) }).await;
        assert!(text.starts_with("Done\n"), "{text}");
        assert_eq!(item_row(&text, &short(&rent))[1], "Pay rent");
        let state = server.remote.state().await;
        let rent_now = state
            .items
            .iter()
            .find(|item| item.id == rent.id)
            .expect("still listed");
        assert!(rent_now.completed_at.is_some());

        // Completed items no longer match, so finishing it twice reports an unknown ID.
        let error = run(&context, Command::Done { id: short(&rent) })
            .await
            .expect_err("already done");
        assert!(
            matches!(
                error.downcast_ref::<MatchError>(),
                Some(MatchError::NotFound { .. })
            ),
            "{error:#}"
        );
    }

    #[tokio::test]
    async fn capture_saves_ids_for_undo() {
        let server = TestServer::start().await;
        let dir = tempfile::tempdir().expect("create temporary directory");
        let context = server.context(&dir);

        let words = ["today", "buy", "milk"].map(str::to_owned).to_vec();
        let text = run_ok(&context, Command::Add { text: words }).await;
        let item = server
            .remote
            .state()
            .await
            .items
            .into_iter()
            .next()
            .expect("one item captured");
        assert_eq!(item.title, "today buy milk");
        assert!(text.starts_with("Added\n"), "{text}");
        assert_eq!(
            item_row(&text, &short(&item)),
            [short(&item).as_str(), "today buy milk", "-", "-", "Inbox"]
        );
        assert!(text.ends_with("Warning: LLM unavailable\n"), "{text}");

        let text = run_ok(&context, Command::Undo).await;
        assert_eq!(text, format!("Deleted {}  today buy milk\n", short(&item)));
        assert!(server.remote.state().await.items.is_empty());

        let error = run(&context, Command::Undo)
            .await
            .expect_err("nothing left to undo");
        assert!(error.to_string().contains("nothing to undo"), "{error:#}");

        // An item deleted elsewhere does not block undo.
        undo::save_to_disk(&context.last_capture, &[undo::Captured::from(&item)]).expect("save");
        let text = run_ok(&context, Command::Undo).await;
        assert!(text.starts_with("Already gone"), "{text}");
    }

    #[tokio::test]
    async fn server_errors_use_the_error_body() {
        let server = TestServer::start().await;
        let dir = tempfile::tempdir().expect("create temporary directory");
        let mut context = server.context(&dir);
        context.config.token = Token::from("wrong".to_owned());
        context.client = Client::new(&context.config).expect("client starts");

        let error = run(&context, Command::Today)
            .await
            .expect_err("wrong token");
        assert!(
            matches!(error.downcast_ref::<ClientError>(), Some(ClientError::Api { status, .. }) if *status == StatusCode::UNAUTHORIZED),
            "{error:#}"
        );
    }

    #[tokio::test]
    async fn init_checks_the_server_before_saving() {
        let server = TestServer::start().await;
        let dir = tempfile::tempdir().expect("create temporary directory");
        let paths = Paths {
            config_file: dir.path().join("dane-tasks").join("config.toml"),
            last_capture: dir.path().join("last-capture.json"),
        };

        let answers = format!("{}/\nwrong\nAsia/Tokyo\n", server.remote.url);
        let result = init::run(&paths, &mut Cursor::new(answers), &mut Vec::new()).await;
        assert!(result.is_err(), "a wrong token must fail");
        assert!(
            !paths.config_file.exists(),
            "nothing is saved after a failure"
        );

        let answers = format!("{}/\n{TOKEN}\nAsia/Tokyo\n", server.remote.url);
        init::run(&paths, &mut Cursor::new(answers), &mut Vec::new())
            .await
            .expect("setup succeeds");

        let saved = FileConfig::load_from_disk(&paths.config_file).expect("config saved");
        assert_eq!(
            saved,
            FileConfig {
                url: Some(server.remote.url.clone()),
                token: Some(Token::from(TOKEN.to_owned())),
                timezone: Some("Asia/Tokyo".to_owned()),
            }
        );
    }
}
