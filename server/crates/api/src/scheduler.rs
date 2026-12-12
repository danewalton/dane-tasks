//! Background task that pushes due reminders to every registered device.
//!
//! Every 30 seconds it:
//!
//! 1. Finds open items whose `remind_at` has passed and whose `notified_at` is still empty.
//! 2. Sends each one to every device in `device_tokens`, deleting tokens Apple rejects as
//!    stale.
//! 3. Sets `notified_at` only when at least one device accepted the push.
//!
//! An item that no device accepted (for example, because the network was down) keeps
//! `notified_at` empty, so the next tick tries again. Snoozing clears `notified_at`, so the
//! item is sent again at its new `remind_at`.

use std::sync::Arc;
use std::time::Duration;

use chrono_tz::Tz;
use sqlx::SqlitePool;
use tokio::task::JoinHandle;
use tokio::time::{self, MissedTickBehavior};
use tokio_util::sync::CancellationToken;

use dane_tasks_shared::Timestamp;

use crate::AppState;
use crate::apns::{self, Notification, PushSender};
use crate::dates::start_of_tomorrow;
use crate::error::ErrorChain;
use crate::store;
use crate::store::reminders;

pub(crate) mod digest;
pub use digest::spawn as spawn_digest;

const PERIOD: Duration = Duration::from_secs(30);

/// The most reminders sent in one tick. After a long outage the backlog is sent a batch per
/// tick instead of all at once.
const BATCH: u32 = 50;

/// Starts the scheduler as a background task, or returns `None` when APNs is disabled.
///
/// The task stops soon after `cancel` is cancelled, even in the middle of sending. Await
/// the handle before closing the database.
pub fn spawn(state: &AppState, cancel: CancellationToken) -> Option<JoinHandle<()>> {
    let sender = state.push.clone()?;
    Some(tokio::spawn(run(
        state.db.clone(),
        sender,
        state.config.default_timezone,
        cancel,
    )))
}

async fn run(db: SqlitePool, sender: Arc<dyn PushSender>, timezone: Tz, cancel: CancellationToken) {
    // If a tick runs long, skip the missed ticks instead of running them back to back.
    let mut interval = time::interval(PERIOD);
    interval.set_missed_tick_behavior(MissedTickBehavior::Skip);

    // Logs "no devices" once until a device shows up, not every 30 seconds.
    let mut waiting_for_device = false;

    tracing::info!("reminder scheduler started");
    loop {
        tokio::select! {
            () = cancel.cancelled() => break,
            _ = interval.tick() => {}
        }

        // Dropping a tick part way is safe: items not yet marked are sent again on the next
        // start. A push that Apple accepted just before shutdown may be sent twice.
        let Some(result) = cancel
            .run_until_cancelled(tick(&db, sender.as_ref(), Timestamp::now(), timezone))
            .await
        else {
            break;
        };

        match result {
            Ok(Tick::Idle) => {}
            Ok(Tick::NoDevices { due }) => {
                if !waiting_for_device {
                    tracing::info!(
                        due,
                        "reminders are due but no device is registered; they will be sent once one registers"
                    );
                    waiting_for_device = true;
                }
            }
            Ok(Tick::Pushed { due, notified }) => {
                waiting_for_device = false;
                tracing::info!(due, notified, "sent due reminders");
            }
            Err(error) => {
                tracing::error!(error = %ErrorChain(&error), "reminder scheduler tick failed");
            }
        }
    }
    tracing::info!("reminder scheduler stopped");
}

/// What one tick did.
#[derive(Debug, PartialEq, Eq)]
enum Tick {
    /// Nothing was due.
    Idle,

    /// `due` reminders are waiting because no device is registered.
    NoDevices { due: usize },

    /// `due` reminders were sent, and `notified` of them reached at least one device.
    Pushed { due: usize, notified: usize },
}

async fn tick(
    db: &SqlitePool,
    sender: &dyn PushSender,
    now: Timestamp,
    timezone: Tz,
) -> Result<Tick, sqlx::Error> {
    let due = reminders::due(db, now, BATCH).await?;
    if due.is_empty() {
        return Ok(Tick::Idle);
    }

    let mut devices = store::devices::all(db).await?;
    if devices.is_empty() {
        return Ok(Tick::NoDevices { due: due.len() });
    }

    let mut notified = 0;
    for reminder in &due {
        // Every token turned out to be stale. The rest wait until a device registers.
        if devices.is_empty() {
            break;
        }

        let badge = store::items::due_count(db, start_of_tomorrow(now.into(), timezone)).await?;
        let notification = Notification::reminder(reminder, badge);
        let summary = apns::send_to_devices(db, sender, &mut devices, &notification).await;
        if summary.sent > 0
            && reminders::mark_notified(db, &reminder.id, reminder.remind_at, now).await?
        {
            notified += 1;
        }
    }

    Ok(Tick::Pushed {
        due: due.len(),
        notified,
    })
}

#[cfg(test)]
mod tests {
    use std::sync::Arc;
    use std::time::Duration;

    use chrono::TimeDelta;
    use sqlx::SqlitePool;
    use tempfile::TempDir;
    use tokio::time::timeout;
    use tokio_util::sync::CancellationToken;

    use dane_tasks_shared::{
        Environment, ItemId, ListId, Priority, RegisterDeviceRequest, SnoozeRequest, Timestamp,
    };

    use super::{Tick, run, tick};
    use crate::apns::Delivery;
    use crate::apns::fake::{Answer, FakeSender};
    use crate::db;
    use crate::store;
    use crate::store::items::NewItem;
    use crate::store::reminders;

    const WAIT: Duration = Duration::from_secs(10);

    struct Fixture {
        db: SqlitePool,
        sender: FakeSender,
        now: Timestamp,
        _dir: TempDir,
    }

    impl Fixture {
        async fn new() -> Self {
            let dir = tempfile::tempdir().expect("temporary directory");
            let url = format!(
                "sqlite://{}?mode=rwc",
                dir.path().join("tasks.db").display()
            );
            let db = db::connect(&url).await.expect("open test database");

            Self {
                db,
                sender: FakeSender::default(),
                now: Timestamp::now(),
                _dir: dir,
            }
        }

        fn at(&self, minutes: i64) -> Timestamp {
            self.now
                .checked_add(TimeDelta::minutes(minutes))
                .expect("test time is in range")
        }

        async fn add_device(&self, token: &str) {
            store::devices::upsert(
                &self.db,
                RegisterDeviceRequest {
                    token: token.into(),
                    environment: Environment::Sandbox,
                },
            )
            .await
            .expect("register device");
        }

        async fn device_tokens(&self) -> Vec<String> {
            store::devices::all(&self.db)
                .await
                .expect("read devices")
                .into_iter()
                .map(|device| device.token)
                .collect()
        }

        /// Adds an Inbox item with a reminder `minutes` from `now`.
        async fn add_item(&self, title: &str, minutes: i64) -> ItemId {
            let (inbox,): (ListId,) = sqlx::query_as("SELECT id FROM lists WHERE name = 'Inbox'")
                .fetch_one(&self.db)
                .await
                .expect("the Inbox exists");
            let item = store::items::create(
                &self.db,
                NewItem {
                    list_id: inbox,
                    section_id: None,
                    title: title.into(),
                    notes: String::new(),
                    raw_input: None,
                    due_at: None,
                    recurrence: None,
                    remind_at: Some(self.at(minutes)),
                    priority: Priority::NONE,
                },
            )
            .await
            .expect("create item");
            item.id
        }

        async fn notified_at(&self, id: &ItemId) -> Option<Timestamp> {
            let (notified_at,): (Option<Timestamp>,) =
                sqlx::query_as("SELECT notified_at FROM items WHERE id = ?")
                    .bind(id)
                    .fetch_one(&self.db)
                    .await
                    .expect("read item");
            notified_at
        }

        async fn tick_at(&self, now: Timestamp) -> Tick {
            timeout(WAIT, tick(&self.db, &self.sender, now, chrono_tz::UTC))
                .await
                .expect("tick finishes")
                .expect("tick succeeds")
        }
    }

    #[tokio::test]
    async fn badges_are_absolute_due_counts_not_reminder_or_device_counts() {
        let fx = Fixture::new().await;
        fx.add_device("aa").await;
        fx.add_device("bb").await;
        let overdue = fx.add_item("Overdue", -2).await;
        let today = fx.add_item("Today", -1).await;
        let tomorrow = fx.add_item("Tomorrow", -1).await;
        let completed = fx.add_item("Completed", -1).await;
        fx.add_item("Reminder without due date", -1).await;
        let end = crate::dates::start_of_tomorrow(fx.now.into(), chrono_tz::UTC);
        for (id, due_at) in [
            (&overdue, fx.at(-2_880)),
            (
                &today,
                end.checked_sub(chrono::TimeDelta::seconds(1))
                    .expect("in range"),
            ),
            (&tomorrow, end),
            (&completed, fx.at(-60)),
        ] {
            sqlx::query("UPDATE items SET due_at = ? WHERE id = ?")
                .bind(due_at)
                .bind(id)
                .execute(&fx.db)
                .await
                .expect("set due time");
        }
        store::items::complete(&fx.db, &completed)
            .await
            .expect("complete");

        assert_eq!(
            fx.tick_at(fx.now).await,
            Tick::Pushed {
                due: 4,
                notified: 4
            }
        );
        assert_eq!(fx.sender.take_badges(), vec![serde_json::json!(2); 8]);

        store::items::complete(&fx.db, &overdue)
            .await
            .expect("complete overdue");
        store::items::snooze(
            &fx.db,
            &today,
            SnoozeRequest {
                minutes: None,
                until: Some(fx.at(-1)),
            },
        )
        .await
        .expect("reschedule reminder");
        fx.tick_at(fx.now).await;
        assert_eq!(fx.sender.take_badges(), vec![serde_json::json!(1); 2]);

        store::items::complete(&fx.db, &today)
            .await
            .expect("complete today");
        let undated = fx.add_item("Another reminder", -1).await;
        fx.tick_at(fx.now).await;
        assert_eq!(fx.sender.take_badges(), vec![serde_json::json!(0); 2]);
        assert_eq!(fx.notified_at(&undated).await, Some(fx.now));
    }

    #[tokio::test]
    async fn due_item_is_sent_once_and_marked() {
        let fx = Fixture::new().await;
        fx.add_device("aa").await;
        fx.add_device("bb").await;
        let due = fx.add_item("Call dentist", -1).await;
        let later = fx.add_item("Later", 60).await;
        let done = fx.add_item("Done already", -1).await;
        store::items::complete(&fx.db, &done)
            .await
            .expect("complete item");

        assert_eq!(
            fx.tick_at(fx.now).await,
            Tick::Pushed {
                due: 1,
                notified: 1
            }
        );
        assert_eq!(
            fx.sender.take_pushes(),
            [
                ("aa".to_owned(), Some(due.clone())),
                ("bb".to_owned(), Some(due.clone()))
            ]
        );
        assert_eq!(fx.notified_at(&due).await, Some(fx.now));
        assert_eq!(fx.notified_at(&later).await, None);

        assert_eq!(fx.tick_at(fx.now).await, Tick::Idle);
        assert!(fx.sender.take_pushes().is_empty());
    }

    #[tokio::test]
    async fn transient_failure_is_retried_on_the_next_tick() {
        let fx = Fixture::new().await;
        fx.add_device("aa").await;
        let id = fx.add_item("Call dentist", -1).await;
        fx.sender.answer(
            "aa",
            Answer::Reply(Delivery::Transient {
                reason: "ServiceUnavailable".into(),
            }),
        );

        assert_eq!(
            fx.tick_at(fx.now).await,
            Tick::Pushed {
                due: 1,
                notified: 0
            }
        );
        assert_eq!(fx.notified_at(&id).await, None);
        assert_eq!(fx.device_tokens().await, ["aa"]);

        fx.sender.answer("aa", Answer::Reply(Delivery::Sent));
        let next = fx.at(1);
        assert_eq!(
            fx.tick_at(next).await,
            Tick::Pushed {
                due: 1,
                notified: 1
            }
        );
        assert_eq!(fx.notified_at(&id).await, Some(next));
        assert_eq!(fx.sender.take_pushes().len(), 2);
    }

    #[tokio::test]
    async fn stale_token_is_removed_and_other_devices_still_count() {
        let fx = Fixture::new().await;
        fx.add_device("aa").await;
        fx.add_device("bb").await;
        let first = fx.add_item("First", -2).await;
        let second = fx.add_item("Second", -1).await;
        fx.sender.answer(
            "aa",
            Answer::Reply(Delivery::Stale {
                reason: "Unregistered".into(),
            }),
        );

        assert_eq!(
            fx.tick_at(fx.now).await,
            Tick::Pushed {
                due: 2,
                notified: 2
            }
        );
        assert_eq!(fx.device_tokens().await, ["bb"]);
        assert_eq!(fx.notified_at(&first).await, Some(fx.now));
        assert_eq!(fx.notified_at(&second).await, Some(fx.now));

        // The stale token was skipped for the second item in the same tick.
        assert_eq!(
            fx.sender.take_pushes(),
            [
                ("aa".to_owned(), Some(first.clone())),
                ("bb".to_owned(), Some(first)),
                ("bb".to_owned(), Some(second)),
            ]
        );
    }

    #[tokio::test]
    async fn only_stale_tokens_leave_the_item_unmarked() {
        let fx = Fixture::new().await;
        fx.add_device("aa").await;
        let id = fx.add_item("Call dentist", -1).await;
        fx.sender.answer(
            "aa",
            Answer::Reply(Delivery::Stale {
                reason: "BadDeviceToken".into(),
            }),
        );

        assert_eq!(
            fx.tick_at(fx.now).await,
            Tick::Pushed {
                due: 1,
                notified: 0
            }
        );
        assert!(fx.device_tokens().await.is_empty());
        assert_eq!(fx.notified_at(&id).await, None);

        assert_eq!(fx.tick_at(fx.now).await, Tick::NoDevices { due: 1 });
    }

    #[tokio::test]
    async fn waits_for_a_device_without_marking() {
        let fx = Fixture::new().await;
        let id = fx.add_item("Call dentist", -1).await;

        assert_eq!(fx.tick_at(fx.now).await, Tick::NoDevices { due: 1 });
        assert_eq!(fx.notified_at(&id).await, None);

        fx.add_device("aa").await;
        assert_eq!(
            fx.tick_at(fx.now).await,
            Tick::Pushed {
                due: 1,
                notified: 1
            }
        );
        assert_eq!(fx.notified_at(&id).await, Some(fx.now));
    }

    #[tokio::test]
    async fn snoozed_item_fires_again_at_the_new_time() {
        let fx = Fixture::new().await;
        fx.add_device("aa").await;
        let id = fx.add_item("Call dentist", -1).await;
        let first_remind_at = fx.at(-1);

        assert_eq!(
            fx.tick_at(fx.now).await,
            Tick::Pushed {
                due: 1,
                notified: 1
            }
        );
        fx.sender.take_pushes();

        let snoozed_until = fx.at(60);
        store::items::snooze(
            &fx.db,
            &id,
            SnoozeRequest {
                minutes: None,
                until: Some(snoozed_until),
            },
        )
        .await
        .expect("snooze item");
        assert_eq!(fx.notified_at(&id).await, None);

        // A push for the old time that finishes after the snooze must not mark the item,
        // or the new reminder would never be sent.
        let marked = reminders::mark_notified(&fx.db, &id, first_remind_at, fx.now)
            .await
            .expect("mark item");
        assert!(!marked);
        assert_eq!(fx.notified_at(&id).await, None);

        assert_eq!(fx.tick_at(fx.at(59)).await, Tick::Idle);
        assert!(fx.sender.take_pushes().is_empty());

        assert_eq!(
            fx.tick_at(snoozed_until).await,
            Tick::Pushed {
                due: 1,
                notified: 1
            }
        );
        assert_eq!(
            fx.sender.take_pushes(),
            [("aa".to_owned(), Some(id.clone()))]
        );
        assert_eq!(fx.notified_at(&id).await, Some(snoozed_until));
    }

    #[tokio::test]
    async fn cancellation_stops_the_loop_during_a_send() {
        let fx = Fixture::new().await;
        fx.add_device("aa").await;
        let id = fx.add_item("Call dentist", -1).await;

        let sender = Arc::new(FakeSender::default());
        sender.answer("aa", Answer::Hang);
        let cancel = CancellationToken::new();
        let task = tokio::spawn(run(
            fx.db.clone(),
            sender.clone(),
            chrono_tz::UTC,
            cancel.clone(),
        ));

        // The first tick starts at once; wait until it is stuck sending.
        timeout(WAIT, sender.pushed.notified())
            .await
            .expect("the scheduler sends the due item");

        cancel.cancel();
        timeout(WAIT, task)
            .await
            .expect("the scheduler stops after cancellation")
            .expect("the scheduler task does not panic");
        assert_eq!(fx.notified_at(&id).await, None);
    }

    #[tokio::test]
    async fn cancellation_stops_an_idle_loop() {
        let fx = Fixture::new().await;
        let cancel = CancellationToken::new();
        let task = tokio::spawn(run(
            fx.db.clone(),
            Arc::new(FakeSender::default()),
            chrono_tz::UTC,
            cancel.clone(),
        ));

        cancel.cancel();
        timeout(WAIT, task)
            .await
            .expect("the scheduler stops after cancellation")
            .expect("the scheduler task does not panic");
    }
}
