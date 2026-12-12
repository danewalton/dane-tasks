//! HTTP calls to the dane-tasks server.

use std::time::Duration;

use reqwest::{Method, RequestBuilder, Response, StatusCode};
use serde::Serialize;
use serde::de::DeserializeOwned;

use dane_tasks_shared::{
    CaptureRequest, CaptureResponse, CreateSubtaskRequest, ErrorBody, ErrorCode, HealthResponse,
    Item, ItemId, SearchItemsQuery, SearchItemsResponse, SnoozeRequest, StateResponse, Subtask,
    SubtaskId, UpdateSubtaskRequest,
};

use crate::config::{Config, Token};

/// Stops `rem` from hanging when the server or tunnel is unreachable.
const CONNECT_TIMEOUT: Duration = Duration::from_secs(10);

/// Capture waits for the LLM, so allow more than a plain API call needs.
const REQUEST_TIMEOUT: Duration = Duration::from_secs(60);

/// Longest part of a non-JSON error body to show, such as a proxy's HTML error page.
const MAX_BODY_IN_ERROR: usize = 200;

pub(crate) struct Client {
    http: reqwest::Client,
    url: String,
    token: Token,
}

impl Client {
    /// # Errors
    ///
    /// Returns [`ClientError::Build`] if the HTTP client cannot start, for example when TLS
    /// cannot load the system certificates.
    pub(crate) fn new(config: &Config) -> Result<Self, ClientError> {
        let http = reqwest::Client::builder()
            .connect_timeout(CONNECT_TIMEOUT)
            .timeout(REQUEST_TIMEOUT)
            .user_agent(concat!("rem/", env!("CARGO_PKG_VERSION")))
            .build()
            .map_err(ClientError::Build)?;

        Ok(Self {
            http,
            url: config.url.clone(),
            token: config.token.clone(),
        })
    }

    /// `GET /healthz`, which needs no token.
    pub(crate) async fn health(&self) -> Result<HealthResponse, ClientError> {
        let request = self.http.get(format!("{}/healthz", self.url));
        read_json(send(request, "/healthz").await?, "/healthz").await
    }

    pub(crate) async fn state(&self) -> Result<StateResponse, ClientError> {
        self.call(Method::GET, "/api/state".to_owned(), None::<&()>)
            .await
    }

    pub(crate) async fn search_items(
        &self,
        query: &SearchItemsQuery,
    ) -> Result<SearchItemsResponse, ClientError> {
        let path = "/api/items";
        let request = self.authorized_request(Method::GET, path).query(query);
        read_json(send(request, path).await?, path).await
    }

    pub(crate) async fn capture(
        &self,
        request: &CaptureRequest,
    ) -> Result<CaptureResponse, ClientError> {
        self.call(Method::POST, "/api/capture".to_owned(), Some(request))
            .await
    }

    pub(crate) async fn complete_item(&self, id: &ItemId) -> Result<Item, ClientError> {
        self.call(
            Method::POST,
            format!("/api/items/{id}/complete"),
            None::<&()>,
        )
        .await
    }

    pub(crate) async fn snooze_item(
        &self,
        id: &ItemId,
        request: &SnoozeRequest,
    ) -> Result<Item, ClientError> {
        self.call(
            Method::POST,
            format!("/api/items/{id}/snooze"),
            Some(request),
        )
        .await
    }

    pub(crate) async fn delete_item(&self, id: &ItemId) -> Result<(), ClientError> {
        let path = format!("/api/items/{id}");
        self.send_authorized(Method::DELETE, &path, None::<&()>)
            .await
            .map(drop)
    }

    pub(crate) async fn subtasks(&self, item: &ItemId) -> Result<Vec<Subtask>, ClientError> {
        self.call(
            Method::GET,
            format!("/api/items/{item}/subtasks"),
            None::<&()>,
        )
        .await
    }

    pub(crate) async fn add_subtask(
        &self,
        item: &ItemId,
        title: String,
    ) -> Result<Subtask, ClientError> {
        self.call(
            Method::POST,
            format!("/api/items/{item}/subtasks"),
            Some(&CreateSubtaskRequest { title }),
        )
        .await
    }

    pub(crate) async fn update_subtask(
        &self,
        item: &ItemId,
        id: &SubtaskId,
        request: &UpdateSubtaskRequest,
    ) -> Result<Subtask, ClientError> {
        self.call(
            Method::PATCH,
            format!("/api/items/{item}/subtasks/{id}"),
            Some(request),
        )
        .await
    }

    pub(crate) async fn delete_subtask(
        &self,
        item: &ItemId,
        id: &SubtaskId,
    ) -> Result<(), ClientError> {
        self.send_authorized(
            Method::DELETE,
            &format!("/api/items/{item}/subtasks/{id}"),
            None::<&()>,
        )
        .await
        .map(drop)
    }

    async fn call<T: DeserializeOwned>(
        &self,
        method: Method,
        path: String,
        body: Option<&impl Serialize>,
    ) -> Result<T, ClientError> {
        let response = self.send_authorized(method, &path, body).await?;
        read_json(response, &path).await
    }

    async fn send_authorized(
        &self,
        method: Method,
        path: &str,
        body: Option<&impl Serialize>,
    ) -> Result<Response, ClientError> {
        let mut request = self.authorized_request(method, path);
        if let Some(body) = body {
            request = request.json(body);
        }
        send(request, path).await
    }

    fn authorized_request(&self, method: Method, path: &str) -> RequestBuilder {
        self.http
            .request(method, format!("{}{path}", self.url))
            .bearer_auth(self.token.expose())
    }
}

/// Sends a request and turns any non-success status into a [`ClientError`].
async fn send(request: RequestBuilder, path: &str) -> Result<Response, ClientError> {
    let response = request.send().await.map_err(|source| ClientError::Send {
        path: path.to_owned(),
        source,
    })?;

    let status = response.status();
    if status.is_success() {
        return Ok(response);
    }

    // A proxy such as Cloudflare can answer with HTML instead of the server's JSON error.
    let text = response.text().await.unwrap_or_default();
    Err(match serde_json::from_str::<ErrorBody>(&text) {
        Ok(body) => ClientError::Api {
            path: path.to_owned(),
            status,
            code: body.error.code,
            message: body.error.message,
        },
        Err(_) => ClientError::Status {
            path: path.to_owned(),
            status,
            body: text.chars().take(MAX_BODY_IN_ERROR).collect(),
        },
    })
}

async fn read_json<T: DeserializeOwned>(response: Response, path: &str) -> Result<T, ClientError> {
    response.json().await.map_err(|source| ClientError::Decode {
        path: path.to_owned(),
        source,
    })
}

#[derive(Debug, thiserror::Error)]
pub(crate) enum ClientError {
    #[error("cannot start the HTTP client")]
    Build(#[source] reqwest::Error),

    #[error("cannot reach the server for {path}")]
    Send {
        path: String,
        #[source]
        source: reqwest::Error,
    },

    #[error("{path} failed with {status}: {message}")]
    Api {
        path: String,
        status: StatusCode,
        code: ErrorCode,
        message: String,
    },

    #[error("{path} failed with {status}: {body}")]
    Status {
        path: String,
        status: StatusCode,
        body: String,
    },

    #[error("cannot read the server's answer to {path}")]
    Decode {
        path: String,
        #[source]
        source: reqwest::Error,
    },
}

impl ClientError {
    /// True when the server says the target does not exist (HTTP 404 with `not_found`).
    pub(crate) fn is_not_found(&self) -> bool {
        matches!(
            self,
            Self::Api {
                code: ErrorCode::NotFound,
                ..
            }
        )
    }
}
