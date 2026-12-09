//! Shared helpers for the integration tests.
//!
//! [`TestApp`] runs the full router against a fresh SQLite file in a temporary directory.
//! Requests go straight to the router with `tower::ServiceExt::oneshot`, so no port is opened.

#![allow(
    dead_code,
    reason = "each test file uses a different subset of these helpers"
)]

use std::collections::HashMap;
use std::fmt;
use std::sync::Arc;

use axum::Router;
use axum::body::Body;
use axum::http::{HeaderMap, Method, Request, StatusCode, header};
use serde::de::DeserializeOwned;
use serde_json::{Value, json};
use sqlx::SqlitePool;
use tempfile::TempDir;
use tower::ServiceExt as _;

use dane_tasks_api::capture::{BoxFuture, CaptureParser, ParseError, ParseInput, ParsedItem};
use dane_tasks_api::{AppState, Config, db, router};
use dane_tasks_shared::{
    ErrorBody, ErrorCode, INBOX_LIST_NAME, Item, List, Section, StateResponse,
};

pub(crate) const API_TOKEN: &str = "test-api-token";

/// Settings with only the required variables set, plus `extra`.
///
/// `DATABASE_URL` is replaced by [`TestApp`] with its own temporary file.
pub(crate) fn test_config(extra: &[(&str, &str)]) -> Config {
    let required = [
        ("DATABASE_URL", "sqlite::memory:"),
        ("API_TOKEN", API_TOKEN),
        ("LLM_API_BASE", "http://127.0.0.1:9/v1"),
        ("LLM_API_KEY", "test-llm-key"),
    ];
    let vars: HashMap<&str, &str> = required.iter().chain(extra).copied().collect();

    Config::from_lookup(|name| vars.get(name).map(|value| (*value).to_owned()))
        .expect("test settings are valid")
}

/// The app, its state, and the temporary directory that holds its database.
pub(crate) struct TestApp {
    pub(crate) router: Router,
    pub(crate) state: AppState,

    // Deletes the database when the test ends.
    _dir: TempDir,
}

impl TestApp {
    pub(crate) async fn new() -> Self {
        Self::with_config(test_config(&[])).await
    }

    pub(crate) async fn with_config(config: Config) -> Self {
        Self::with_state(config, AppState::new).await
    }

    /// Uses `parser` for capture instead of the real LLM.
    pub(crate) async fn with_parser(config: Config, parser: Arc<dyn CaptureParser>) -> Self {
        Self::with_state(config, |pool, config| {
            AppState::new(pool, config).with_capture_parser(parser)
        })
        .await
    }

    /// Opens a fresh database and lets `build` create the state, for tests that need to
    /// change it before the router is built.
    pub(crate) async fn with_state(
        config: Config,
        build: impl FnOnce(SqlitePool, Config) -> AppState,
    ) -> Self {
        let dir = tempfile::tempdir().expect("create temporary directory");
        let database_url = format!(
            "sqlite://{}?mode=rwc",
            dir.path().join("tasks.db").display()
        );
        let pool = db::connect(&database_url)
            .await
            .expect("open test database");

        let state = build(
            pool,
            Config {
                database_url,
                ..config
            },
        );

        Self {
            router: router(state.clone()),
            state,
            _dir: dir,
        }
    }

    pub(crate) fn db(&self) -> &SqlitePool {
        &self.state.db
    }

    /// Sends any request, for example one without a token or with extra headers.
    pub(crate) async fn send(&self, request: Request<Body>) -> TestResponse {
        let response = self
            .router
            .clone()
            .oneshot(request)
            .await
            .expect("the router never fails");

        let status = response.status();
        let headers = response.headers().clone();
        let bytes = axum::body::to_bytes(response.into_body(), usize::MAX)
            .await
            .expect("read response body");
        let body = if bytes.is_empty() {
            Value::Null
        } else {
            serde_json::from_slice(&bytes).expect("response body is JSON")
        };

        TestResponse {
            status,
            headers,
            body,
        }
    }

    /// Sends a request with the API token.
    pub(crate) async fn call(
        &self,
        method: Method,
        uri: &str,
        body: Option<Value>,
    ) -> TestResponse {
        self.send(request(method, uri, Some(API_TOKEN), body)).await
    }

    pub(crate) async fn get(&self, uri: &str) -> TestResponse {
        self.call(Method::GET, uri, None).await
    }

    pub(crate) async fn post(&self, uri: &str, body: Value) -> TestResponse {
        self.call(Method::POST, uri, Some(body)).await
    }

    pub(crate) async fn patch(&self, uri: &str, body: Value) -> TestResponse {
        self.call(Method::PATCH, uri, Some(body)).await
    }

    pub(crate) async fn delete(&self, uri: &str) -> TestResponse {
        self.call(Method::DELETE, uri, None).await
    }

    pub(crate) async fn state(&self) -> StateResponse {
        self.get("/api/state")
            .await
            .expect_status(StatusCode::OK)
            .json()
    }

    pub(crate) async fn inbox(&self) -> List {
        self.state()
            .await
            .lists
            .into_iter()
            .find(|list| list.name == INBOX_LIST_NAME)
            .expect("the Inbox exists")
    }

    pub(crate) async fn create_list(&self, name: &str) -> List {
        self.post("/api/lists", json!({ "name": name }))
            .await
            .expect_status(StatusCode::CREATED)
            .json()
    }

    pub(crate) async fn create_section(&self, list: &List, name: &str) -> Section {
        self.post("/api/sections", json!({ "list_id": list.id, "name": name }))
            .await
            .expect_status(StatusCode::CREATED)
            .json()
    }

    /// Creates an item from a full request body.
    pub(crate) async fn create_item(&self, body: Value) -> Item {
        self.post("/api/items", body)
            .await
            .expect_status(StatusCode::CREATED)
            .json()
    }
}

type ParseFn = dyn Fn(&ParseInput) -> Result<Vec<ParsedItem>, ParseError> + Send + Sync;

/// A capture parser that runs a closure instead of calling an LLM.
pub(crate) fn parser(
    parse: impl Fn(&ParseInput) -> Result<Vec<ParsedItem>, ParseError> + Send + Sync + 'static,
) -> Arc<dyn CaptureParser> {
    Arc::new(FnParser(Box::new(parse)))
}

/// A parsed item with only a title.
pub(crate) fn parsed(title: &str) -> ParsedItem {
    ParsedItem {
        title: title.to_owned(),
        ..ParsedItem::default()
    }
}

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

/// Builds a request with an optional bearer token and JSON body.
pub(crate) fn request(
    method: Method,
    uri: &str,
    token: Option<&str>,
    body: Option<Value>,
) -> Request<Body> {
    let mut builder = Request::builder().method(method).uri(uri);
    if let Some(token) = token {
        builder = builder.header(header::AUTHORIZATION, format!("Bearer {token}"));
    }

    let body = match body {
        Some(body) => {
            builder = builder.header(header::CONTENT_TYPE, "application/json");
            Body::from(body.to_string())
        }
        None => Body::empty(),
    };

    builder.body(body).expect("valid request")
}

/// A response with its body parsed as JSON (`null` when the body is empty).
#[derive(Debug)]
pub(crate) struct TestResponse {
    pub(crate) status: StatusCode,
    pub(crate) headers: HeaderMap,
    pub(crate) body: Value,
}

impl TestResponse {
    /// Panics with the body if the status is not `expected`.
    #[track_caller]
    pub(crate) fn expect_status(self, expected: StatusCode) -> Self {
        assert_eq!(
            self.status, expected,
            "unexpected status, body: {}",
            self.body
        );
        self
    }

    /// Panics unless the response is the contract error body with this status and code.
    #[track_caller]
    pub(crate) fn expect_error(self, status: StatusCode, code: ErrorCode) -> Self {
        let response = self.expect_status(status);
        let error: ErrorBody = response.json();
        assert_eq!(
            error.error.code, code,
            "unexpected error: {}",
            response.body
        );
        response
    }

    #[track_caller]
    pub(crate) fn json<T: DeserializeOwned>(&self) -> T {
        serde_json::from_value(self.body.clone())
            .unwrap_or_else(|error| panic!("cannot parse {}: {error}", self.body))
    }
}
