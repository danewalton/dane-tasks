//! Apple Push Notification service (APNs).
//!
//! [`PushSender`] sends one alert to one device. [`ApnsClient`] is the real sender; tests use
//! fakes. [`send_to_devices`] sends one alert to every device and deletes tokens Apple
//! says are no longer valid. Both the reminder scheduler and `POST /api/devices/test-push`
//! use it.

use std::fmt;
use std::future::Future;
use std::pin::Pin;
use std::sync::Arc;

use sqlx::SqlitePool;

use dane_tasks_shared::{Environment, TestPushResponse};

use crate::config::ApnsConfig;
use crate::error::ErrorChain;
use crate::store;

pub use client::{ApnsClient, LoadError};
pub use payload::Notification;

mod client;
mod payload;
mod token;

/// A boxed future, so [`PushSender`] can be used as `dyn PushSender`.
pub type BoxFuture<'a, T> = Pin<Box<dyn Future<Output = T> + Send + 'a>>;

/// Sends one notification to one device.
pub trait PushSender: fmt::Debug + Send + Sync {
    /// Sends `notification` to `device` and reports what happened. Never fails: every
    /// problem is described by the returned [`Delivery`].
    fn send<'a>(
        &'a self,
        device: &'a Device,
        notification: &'a Notification,
    ) -> BoxFuture<'a, Delivery>;
}

/// A registered device, as saved in `device_tokens`.
#[derive(Clone, Debug, PartialEq, Eq, sqlx::FromRow)]
pub struct Device {
    /// Lowercase hex APNs token.
    pub token: String,

    pub environment: Environment,
}

/// What happened to one push.
#[derive(Clone, Debug, PartialEq, Eq)]
pub enum Delivery {
    /// Apple accepted the push.
    Sent,

    /// Apple says the token is no longer valid for this app, for example because the app was
    /// deleted. The token should be removed.
    Stale { reason: String },

    /// Connection failed, Apple rate limited the request (`429`), or returned `5xx`.
    Transient { reason: String },

    /// No response after a request may have been sent. Apple might already have accepted it.
    Unknown { reason: String },

    /// Any other rejection, such as a bad key or bundle id. Trying again will not help until
    /// the settings are fixed.
    Rejected { status: u16, reason: String },
}

/// Loads the APNs client when `APNS_KEY_PATH` is set.
///
/// Returns `None`, and logs that push is off, when APNs is not configured.
///
/// # Errors
///
/// Returns an error if the key file cannot be read or parsed. The server should not start
/// with a broken push setup, because reminders would then fail silently.
pub async fn sender_from_config(
    config: Option<&ApnsConfig>,
) -> Result<Option<Arc<dyn PushSender>>, LoadError> {
    let Some(config) = config else {
        tracing::info!(
            "APNs is disabled because APNS_KEY_PATH is not set; reminders will not be pushed"
        );
        return Ok(None);
    };

    let client = ApnsClient::load(config).await?;
    tracing::info!(
        key_id = %config.key_id,
        bundle_id = %config.bundle_id,
        "APNs is enabled"
    );
    Ok(Some(Arc::new(client)))
}

/// Counts from sending one notification to every device.
#[derive(Clone, Copy, Debug, Default, PartialEq, Eq)]
pub(crate) struct Summary {
    pub(crate) sent: u32,
    pub(crate) failed: u32,
    /// Subset of failures that might nevertheless have delivered an alert.
    pub(crate) unknown: u32,

    /// Stale tokens that were deleted.
    pub(crate) removed: u32,
}

impl From<Summary> for TestPushResponse {
    fn from(summary: Summary) -> Self {
        Self {
            sent: summary.sent,
            failed: summary.failed,
            removed: summary.removed,
        }
    }
}

/// Sends `notification` to each device, one at a time.
///
/// Stale tokens are deleted from the database and dropped from `devices`, so later
/// notifications in the same scheduler tick skip them. If the delete fails, the token counts
/// as failed and is tried again (and deleted) next time.
pub(crate) async fn send_to_devices(
    db: &SqlitePool,
    sender: &dyn PushSender,
    devices: &mut Vec<Device>,
    notification: &Notification,
) -> Summary {
    let mut summary = Summary::default();
    let mut index = 0;

    while let Some(device) = devices.get(index) {
        match sender.send(device, notification).await {
            Delivery::Sent => summary.sent += 1,

            Delivery::Stale { reason } => {
                tracing::info!(%reason, environment = ?device.environment, "removing a device token Apple no longer accepts");
                match store::devices::delete(db, &device.token).await {
                    Ok(()) => summary.removed += 1,
                    Err(error) => {
                        tracing::error!(error = %ErrorChain(&error), "cannot remove a stale device token");
                        summary.failed += 1;
                    }
                }
                devices.remove(index);
                continue;
            }

            Delivery::Transient { reason } => {
                tracing::warn!(%reason, environment = ?device.environment, "push failed; it will be retried");
                summary.failed += 1;
            }

            Delivery::Unknown { reason } => {
                tracing::warn!(%reason, environment = ?device.environment, "push delivery outcome unknown");
                summary.failed += 1;
                summary.unknown += 1;
            }

            Delivery::Rejected { status, reason } => {
                tracing::error!(status, %reason, environment = ?device.environment, "Apple rejected the push; check the APNs settings");
                summary.failed += 1;
            }
        }
        index += 1;
    }

    summary
}

/// A [`PushSender`] for unit tests that records each push and answers as told.
#[cfg(test)]
pub(crate) mod fake {
    use std::collections::HashMap;
    use std::future;

    use parking_lot::Mutex;
    use tokio::sync::Notify;

    use dane_tasks_shared::ItemId;

    use super::{BoxFuture, Delivery, Device, Notification, PushSender};

    /// How the fake answers pushes to one token.
    #[derive(Clone, Debug)]
    pub(crate) enum Answer {
        Reply(Delivery),

        /// Never finishes, like a request stuck on the network.
        Hang,
    }

    #[derive(Debug, Default)]
    pub(crate) struct FakeSender {
        answers: Mutex<HashMap<String, Answer>>,
        pushes: Mutex<Vec<(String, Option<ItemId>)>>,
        badges: Mutex<Vec<serde_json::Value>>,

        /// Notified after each push is recorded.
        pub(crate) pushed: Notify,
    }

    impl FakeSender {
        /// Sets the answer for `token`. Tokens without an answer get [`Delivery::Sent`].
        pub(crate) fn answer(&self, token: &str, answer: Answer) {
            self.answers.lock().insert(token.to_owned(), answer);
        }

        /// Returns and clears the `(token, item id)` pairs pushed so far.
        pub(crate) fn take_pushes(&self) -> Vec<(String, Option<ItemId>)> {
            std::mem::take(&mut *self.pushes.lock())
        }

        pub(crate) fn take_badges(&self) -> Vec<serde_json::Value> {
            std::mem::take(&mut *self.badges.lock())
        }
    }

    impl PushSender for FakeSender {
        fn send<'a>(
            &'a self,
            device: &'a Device,
            notification: &'a Notification,
        ) -> BoxFuture<'a, Delivery> {
            self.pushes
                .lock()
                .push((device.token.clone(), notification.item_id().cloned()));
            self.badges.lock().push(
                serde_json::to_value(notification).expect("notification serializes")["aps"]["badge"].clone()
            );
            self.pushed.notify_one();

            let answer = self.answers.lock().get(&device.token).cloned();
            match answer {
                None => Box::pin(future::ready(Delivery::Sent)),
                Some(Answer::Reply(delivery)) => Box::pin(future::ready(delivery)),
                Some(Answer::Hang) => Box::pin(future::pending()),
            }
        }
    }
}
