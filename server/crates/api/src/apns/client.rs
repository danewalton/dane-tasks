//! Sends notifications to Apple over HTTP/2.

use std::path::PathBuf;
use std::time::Duration;

use axum::http::StatusCode;
use chrono::Utc;
use serde::Deserialize;

use dane_tasks_shared::Environment;

use super::token::TokenSigner;
use super::{BoxFuture, Delivery, Device, Notification, PushSender};
use crate::config::ApnsConfig;
use crate::error::ErrorChain;

const SANDBOX_URL: &str = "https://api.sandbox.push.apple.com";
const PRODUCTION_URL: &str = "https://api.push.apple.com";

/// Limits one push, so a stuck connection cannot hold up the scheduler for long. The next
/// tick retries a push that timed out.
const REQUEST_TIMEOUT: Duration = Duration::from_secs(15);
const CONNECT_TIMEOUT: Duration = Duration::from_secs(10);

/// The real [`PushSender`], which talks to Apple's push service.
#[derive(Debug)]
pub struct ApnsClient {
    http: reqwest::Client,
    signer: TokenSigner,
    topic: String,
    sandbox_url: String,
    production_url: String,
}

/// Base URLs of the two Apple push services. Tests point them at a local server.
#[derive(Debug)]
pub(crate) struct BaseUrls {
    pub(crate) sandbox: String,
    pub(crate) production: String,
}

impl Default for BaseUrls {
    fn default() -> Self {
        Self {
            sandbox: SANDBOX_URL.into(),
            production: PRODUCTION_URL.into(),
        }
    }
}

impl ApnsClient {
    /// Reads the `.p8` key named in `config` and prepares the HTTP client.
    ///
    /// # Errors
    ///
    /// Returns an error if the key file cannot be read or is not an Apple P-256 key, or if
    /// the HTTP client cannot be built.
    pub async fn load(config: &ApnsConfig) -> Result<Self, LoadError> {
        Self::load_with_urls(config, BaseUrls::default()).await
    }

    pub(crate) async fn load_with_urls(
        config: &ApnsConfig,
        urls: BaseUrls,
    ) -> Result<Self, LoadError> {
        let pem = tokio::fs::read_to_string(&config.key_path)
            .await
            .map_err(|source| LoadError::ReadKey {
                path: config.key_path.clone(),
                source,
            })?;

        // The parse error only says what is wrong with the format, never the key itself.
        let signer = TokenSigner::from_pem(&pem, config.key_id.clone(), config.team_id.clone())
            .map_err(|source| LoadError::ParseKey {
                path: config.key_path.clone(),
                source,
            })?;

        let http = reqwest::Client::builder()
            .timeout(REQUEST_TIMEOUT)
            .connect_timeout(CONNECT_TIMEOUT)
            .build()
            .map_err(LoadError::Http)?;

        Ok(Self {
            http,
            signer,
            topic: config.bundle_id.clone(),
            sandbox_url: urls.sandbox,
            production_url: urls.production,
        })
    }

    async fn send_to_apple(&self, device: &Device, notification: &Notification) -> Delivery {
        let base = match device.environment {
            Environment::Sandbox => &self.sandbox_url,
            Environment::Production => &self.production_url,
        };
        let url = format!("{base}/3/device/{}", device.token);
        let token = self.signer.token_at(Utc::now().timestamp());

        let response = self
            .http
            .post(url)
            .bearer_auth(&*token)
            .header("apns-topic", &self.topic)
            .header("apns-push-type", "alert")
            .header("apns-priority", "10")
            .json(notification)
            .send()
            .await;

        let response = match response {
            Ok(response) => response,
            // Strip the URL: it holds the device token, which is a private identifier.
            Err(error) => {
                let connect = error.is_connect();
                let reason = ErrorChain(&error.without_url()).to_string();
                return if connect {
                    Delivery::Transient { reason }
                } else {
                    Delivery::Unknown { reason }
                };
            }
        };

        let status = response.status();
        if status.is_success() {
            return Delivery::Sent;
        }

        // Apple explains a failure with `{ "reason": "BadDeviceToken" }`. A body that cannot
        // be read still leaves the status to decide what happened.
        let reason = response
            .json::<ErrorBody>()
            .await
            .map(|body| body.reason)
            .unwrap_or_default();
        classify(status, reason)
    }
}

impl PushSender for ApnsClient {
    fn send<'a>(
        &'a self,
        device: &'a Device,
        notification: &'a Notification,
    ) -> BoxFuture<'a, Delivery> {
        Box::pin(self.send_to_apple(device, notification))
    }
}

#[derive(Deserialize)]
struct ErrorBody {
    #[serde(default)]
    reason: String,
}

/// Decides what an Apple error response means for the device token and for retries.
///
/// See Apple's "Handling notification responses from APNs" for the status and reason list.
fn classify(status: StatusCode, reason: String) -> Delivery {
    match (status, reason.as_str()) {
        (StatusCode::GONE, _)
        | (StatusCode::BAD_REQUEST, "BadDeviceToken" | "DeviceTokenNotForTopic" | "Unregistered") => {
            Delivery::Stale { reason }
        }
        (StatusCode::TOO_MANY_REQUESTS, _) => Delivery::Transient { reason },
        (status, _) if status.is_server_error() => Delivery::Transient { reason },
        (status, _) => Delivery::Rejected {
            status: status.as_u16(),
            reason,
        },
    }
}

/// The APNs client could not be set up at startup.
#[derive(Debug, thiserror::Error)]
pub enum LoadError {
    #[error("cannot read the APNs key file {path}")]
    ReadKey {
        path: PathBuf,
        #[source]
        source: std::io::Error,
    },

    #[error("APNs key file {path} is not an Apple .p8 (PKCS#8 P-256) private key")]
    ParseKey {
        path: PathBuf,
        #[source]
        source: p256::pkcs8::Error,
    },

    #[error("cannot build the HTTP client for APNs")]
    Http(#[source] reqwest::Error),
}

#[cfg(test)]
mod tests {
    use std::path::Path;
    use std::time::Duration;

    use axum::Router;
    use axum::body::Bytes;
    use axum::extract::State;
    use axum::http::{HeaderMap, StatusCode, Uri};
    use axum::routing::post;
    use serde_json::Value;
    use tokio::net::TcpListener;
    use tokio::sync::mpsc;
    use tokio::time::timeout;

    use dane_tasks_shared::Environment;

    use super::{ApnsClient, BaseUrls, LoadError, classify};
    use crate::apns::token::test_key;
    use crate::apns::{Delivery, Device, Notification, PushSender as _};
    use crate::config::ApnsConfig;

    const WAIT: Duration = Duration::from_secs(10);

    #[test]
    fn classify_error_responses() {
        let stale = |reason: &str| Delivery::Stale {
            reason: reason.into(),
        };
        let transient = |reason: &str| Delivery::Transient {
            reason: reason.into(),
        };
        let cases = [
            ("gone", 410, "Unregistered", stale("Unregistered")),
            ("gone without reason", 410, "", stale("")),
            ("bad token", 400, "BadDeviceToken", stale("BadDeviceToken")),
            (
                "other app",
                400,
                "DeviceTokenNotForTopic",
                stale("DeviceTokenNotForTopic"),
            ),
            ("unregistered", 400, "Unregistered", stale("Unregistered")),
            (
                "too many",
                429,
                "TooManyRequests",
                transient("TooManyRequests"),
            ),
            (
                "server",
                500,
                "InternalServerError",
                transient("InternalServerError"),
            ),
            (
                "unavailable",
                503,
                "ServiceUnavailable",
                transient("ServiceUnavailable"),
            ),
            (
                "bad payload",
                400,
                "PayloadEmpty",
                Delivery::Rejected {
                    status: 400,
                    reason: "PayloadEmpty".into(),
                },
            ),
            (
                "bad auth",
                403,
                "InvalidProviderToken",
                Delivery::Rejected {
                    status: 403,
                    reason: "InvalidProviderToken".into(),
                },
            ),
        ];

        for (name, status, reason, expected) in cases {
            let status = StatusCode::from_u16(status).expect("valid status");
            assert_eq!(classify(status, reason.into()), expected, "case {name}");
        }
    }

    /// What the mock Apple server saw.
    #[derive(Debug)]
    struct Seen {
        path: String,
        headers: HeaderMap,
        body: Value,
    }

    /// Starts a local HTTP/1 server that records each request and answers with `status` and
    /// `body`. Real Apple servers use HTTP/2 over TLS, but the request shape is the same.
    async fn mock_apple(status: StatusCode, body: &'static str) -> (String, mpsc::Receiver<Seen>) {
        let (tx, rx) = mpsc::channel(8);
        let app = Router::new()
            .route(
                "/{env}/3/device/{token}",
                post(
                    move |State(tx): State<mpsc::Sender<Seen>>,
                          uri: Uri,
                          headers: HeaderMap,
                          request: Bytes| async move {
                        let seen = Seen {
                            path: uri.path().to_owned(),
                            headers,
                            body: serde_json::from_slice(&request).expect("request is JSON"),
                        };
                        tx.send(seen).await.expect("test is listening");
                        (status, body)
                    },
                ),
            )
            .with_state(tx);

        let listener = TcpListener::bind("127.0.0.1:0")
            .await
            .expect("bind mock server");
        let addr = listener.local_addr().expect("mock server address");
        tokio::spawn(async move { axum::serve(listener, app).await });

        (format!("http://{addr}"), rx)
    }

    async fn client(dir: &Path, base: &str) -> ApnsClient {
        let key_path = dir.join("AuthKey_TEST.p8");
        std::fs::write(&key_path, test_key::pem()).expect("write test key");

        let config = ApnsConfig {
            key_path,
            key_id: "KEY1234567".into(),
            team_id: "TEAM123456".into(),
            bundle_id: "com.example.tasks".into(),
        };
        let urls = BaseUrls {
            sandbox: format!("{base}/sandbox"),
            production: format!("{base}/production"),
        };
        ApnsClient::load_with_urls(&config, urls)
            .await
            .expect("client loads")
    }

    fn device(token: &str, environment: Environment) -> Device {
        Device {
            token: token.into(),
            environment,
        }
    }

    #[tokio::test]
    async fn sends_the_contract_request_to_the_device_environment() {
        let dir = tempfile::tempdir().expect("temporary directory");
        let (base, mut seen) = mock_apple(StatusCode::OK, "").await;
        let client = client(dir.path(), &base).await;
        let notification = Notification::test();

        for (environment, expected_path) in [
            (Environment::Sandbox, "/sandbox/3/device/abc123"),
            (Environment::Production, "/production/3/device/abc123"),
        ] {
            let delivery = timeout(
                WAIT,
                client.send(&device("abc123", environment), &notification),
            )
            .await
            .expect("send finishes");
            assert_eq!(delivery, Delivery::Sent, "{environment:?}");

            let request = timeout(WAIT, seen.recv())
                .await
                .expect("request arrives")
                .expect("server is running");
            assert_eq!(request.path, expected_path);

            let header = |name: &str| {
                request
                    .headers
                    .get(name)
                    .and_then(|value| value.to_str().ok())
                    .unwrap_or_default()
                    .to_owned()
            };
            assert_eq!(header("apns-topic"), "com.example.tasks");
            assert_eq!(header("apns-push-type"), "alert");
            assert_eq!(header("apns-priority"), "10");
            assert_eq!(header("content-type"), "application/json");
            let authorization = header("authorization");
            let jwt = authorization
                .strip_prefix("bearer ")
                .or_else(|| authorization.strip_prefix("Bearer "))
                .unwrap_or_else(|| panic!("bearer token expected: {authorization:?}"));
            assert_eq!(jwt.split('.').count(), 3, "{jwt}");

            assert_eq!(
                request.body,
                serde_json::to_value(&notification).expect("payload serializes")
            );
        }
    }

    #[tokio::test]
    async fn reads_the_reason_from_apple_errors() {
        let dir = tempfile::tempdir().expect("temporary directory");
        let (base, _seen) =
            mock_apple(StatusCode::BAD_REQUEST, r#"{"reason":"BadDeviceToken"}"#).await;
        let client = client(dir.path(), &base).await;

        let delivery = timeout(
            WAIT,
            client.send(&device("abc", Environment::Sandbox), &Notification::test()),
        )
        .await
        .expect("send finishes");

        assert_eq!(
            delivery,
            Delivery::Stale {
                reason: "BadDeviceToken".into()
            }
        );
    }

    #[tokio::test]
    async fn network_failure_is_transient() {
        let dir = tempfile::tempdir().expect("temporary directory");
        // Bind and then drop a listener so the port is very likely closed.
        let listener = TcpListener::bind("127.0.0.1:0").await.expect("bind");
        let addr = listener.local_addr().expect("address");
        drop(listener);
        let client = client(dir.path(), &format!("http://{addr}")).await;

        let delivery = timeout(
            WAIT,
            client.send(&device("abc", Environment::Sandbox), &Notification::test()),
        )
        .await
        .expect("send finishes");

        assert!(
            matches!(delivery, Delivery::Transient { .. }),
            "{delivery:?}"
        );
    }

    #[tokio::test]
    async fn bad_key_file_fails_to_load() {
        let dir = tempfile::tempdir().expect("temporary directory");
        let key_path = dir.path().join("AuthKey_BAD.p8");
        std::fs::write(
            &key_path,
            "-----BEGIN PRIVATE KEY-----\nAAAA\n-----END PRIVATE KEY-----\n",
        )
        .expect("write bad key");
        let mut config = ApnsConfig {
            key_path,
            key_id: "KEY1234567".into(),
            team_id: "TEAM123456".into(),
            bundle_id: "com.example.tasks".into(),
        };

        let result = ApnsClient::load(&config).await;
        assert!(
            matches!(result, Err(LoadError::ParseKey { .. })),
            "{result:?}"
        );

        config.key_path = dir.path().join("missing.p8");
        let result = ApnsClient::load(&config).await;
        assert!(
            matches!(result, Err(LoadError::ReadKey { .. })),
            "{result:?}"
        );
    }
}
