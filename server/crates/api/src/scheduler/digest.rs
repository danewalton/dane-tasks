//! One optional daily summary per Telegram chat and APNs device, independent of reminders.

use std::collections::HashSet;
use std::time::Duration;

use chrono::{DateTime, NaiveTime, Utc};
use dane_tasks_shared::{ItemId, Timestamp};
use sqlx::SqlitePool;
use tokio::task::JoinHandle;
use tokio::time::{self, MissedTickBehavior};
use tokio_util::sync::CancellationToken;

use crate::AppState;
use crate::apns::{self, Notification};
use crate::dates::{start_of_day, start_of_tomorrow};
use crate::error::ErrorChain;
use crate::store::devices;

#[cfg(test)]
mod tests;

/// iOS supports at most four notification actions; Telegram can show more.
pub(crate) const PUSH_LIMIT: usize = 4;
const TELEGRAM_LIMIT: i64 = 20;

#[derive(sqlx::FromRow)]
pub(crate) struct Entry {
    pub(crate) id: ItemId,
    pub(crate) title: String,
    overdue: bool,
    group_count: u32,
}

pub(crate) struct Digest {
    pub(crate) entries: Vec<Entry>,
    today: u32,
    overdue: u32,
}

impl Digest {
    async fn load(db: &SqlitePool, start: Timestamp, end: Timestamp) -> Result<Self, sqlx::Error> {
        // Alternate between groups so a long overdue backlog cannot hide today's tasks.
        // Only fetch the titles and IDs that can actually appear in the message.
        let entries: Vec<Entry> = sqlx::query_as(
            "WITH due AS (
                SELECT id, title, due_at, due_at < ? AS overdue FROM items
                WHERE completed_at IS NULL AND due_at < ?
             ), ranked AS (
                SELECT id, title, overdue, COUNT(*) OVER (PARTITION BY overdue) AS group_count,
                       ROW_NUMBER() OVER (PARTITION BY overdue ORDER BY due_at, id) AS position
                FROM due
             )
             SELECT id, title, overdue, group_count FROM ranked
             ORDER BY position, overdue DESC LIMIT ?",
        )
        .bind(start)
        .bind(end)
        .bind(TELEGRAM_LIMIT)
        .fetch_all(db)
        .await?;
        let count = |overdue| {
            entries
                .iter()
                .find(|e| e.overdue == overdue)
                .map_or(0, |e| e.group_count)
        };
        Ok(Self {
            today: count(false),
            overdue: count(true),
            entries,
        })
    }

    pub(crate) fn total(&self) -> u32 {
        self.overdue + self.today
    }

    pub(crate) fn heading(&self) -> String {
        format!(
            "Morning digest · {} overdue · {} today",
            self.overdue, self.today
        )
    }

    pub(crate) fn body(&self, limit: usize) -> String {
        if self.entries.is_empty() {
            return "Nothing is overdue or due today.".to_owned();
        }
        let mut lines: Vec<String> = self
            .entries
            .iter()
            .take(limit)
            .enumerate()
            .map(|(i, entry)| {
                let group = if entry.overdue { "Overdue" } else { "Today" };
                let title = crate::capture::truncate(&entry.title, 64);
                // Keep one task per numbered line, even with pasted multiline titles.
                let title = title.replace(char::is_control, " ");
                format!("{}. {group}: {title}", i + 1)
            })
            .collect();
        let more = self.total() as usize - lines.len();
        if more > 0 {
            lines.push(format!("…and {more} more."));
        }
        lines.join("\n")
    }
}

/// Starts the opt-in digest worker. Telegram delivery does not require APNs.
pub fn spawn(state: &AppState, cancel: CancellationToken) -> Option<JoinHandle<()>> {
    let at = state.config.daily_digest_time?;
    if state.push.is_none() && state.telegram.is_none() {
        tracing::warn!("daily digest has no configured delivery channels");
        return None;
    }
    let state = state.clone();
    Some(tokio::spawn(async move {
        let mut interval = time::interval(Duration::from_secs(60));
        interval.set_missed_tick_behavior(MissedTickBehavior::Skip);
        while cancel.run_until_cancelled(interval.tick()).await.is_some() {
            match cancel
                .run_until_cancelled(tick(&state, at, Utc::now()))
                .await
            {
                None => break,
                Some(Ok(())) => {}
                Some(Err(error)) => {
                    tracing::error!(error = %ErrorChain(&error), "daily digest tick failed")
                }
            }
        }
    }))
}

async fn tick(state: &AppState, at: NaiveTime, now: DateTime<Utc>) -> Result<(), sqlx::Error> {
    let zone = state.config.default_timezone;
    let local = now.with_timezone(&zone);
    if local.time() < at {
        return Ok(());
    }
    let date = local.date_naive();
    let day = date.to_string();
    let marked: HashSet<String> =
        sqlx::query_scalar("SELECT recipient FROM daily_digest_markers WHERE local_date >= ?")
            .bind(&day)
            .fetch_all(&state.db)
            .await?
            .into_iter()
            .collect();
    let telegram = state
        .telegram
        .as_deref()
        .zip(state.config.telegram.as_ref())
        .map(|(bot, config)| {
            (
                bot,
                config.allowed_chat_id,
                format!("telegram:{}", config.allowed_chat_id),
            )
        })
        .filter(|(_, _, key)| !marked.contains(key));
    let pending_devices = if state.push.is_some() {
        devices::all(&state.db)
            .await?
            .into_iter()
            .map(|device| (format!("apns:{}", device.token), device))
            .filter(|(key, _)| !marked.contains(key))
            .collect::<Vec<_>>()
    } else {
        Vec::new()
    };
    if telegram.is_none() && pending_devices.is_empty() {
        return Ok(());
    }

    let Some(start) = start_of_day(date, zone) else {
        return Ok(());
    };
    let digest = Digest::load(&state.db, start, start_of_tomorrow(now, zone)).await?;
    if let Some((bot, chat, key)) = telegram
        && claim(&state.db, &key, &day).await?
        && let Err(error) = bot.send_digest(chat, &digest).await
    {
        tracing::warn!(error = %ErrorChain(&error), "cannot send Telegram daily digest");
        if error.definitely_failed() {
            release(&state.db, &key, &day).await?;
        }
    }
    if let Some(sender) = state.push.as_deref() {
        let notification = Notification::digest(&digest);
        for (key, device) in pending_devices {
            if claim(&state.db, &key, &day).await? {
                let summary =
                    apns::send_to_devices(&state.db, sender, &mut vec![device], &notification)
                        .await;
                if summary.failed > 0 && summary.unknown == 0 {
                    release(&state.db, &key, &day).await?;
                }
            }
        }
    }
    Ok(())
}

/// Commit the claim *before* handing the message to a provider. If the process dies in
/// flight we prefer one missed digest over a duplicate. Only a known failure releases it.
async fn claim(db: &SqlitePool, key: &str, day: &str) -> Result<bool, sqlx::Error> {
    let result = sqlx::query(
        "INSERT INTO daily_digest_markers (recipient, local_date) VALUES (?, ?)
         ON CONFLICT(recipient) DO UPDATE SET local_date = excluded.local_date
         WHERE daily_digest_markers.local_date < excluded.local_date",
    )
    .bind(key)
    .bind(day)
    .execute(db)
    .await?;
    Ok(result.rows_affected() == 1)
}

async fn release(db: &SqlitePool, key: &str, day: &str) -> Result<(), sqlx::Error> {
    sqlx::query("DELETE FROM daily_digest_markers WHERE recipient = ? AND local_date = ?")
        .bind(key)
        .bind(day)
        .execute(db)
        .await?;
    Ok(())
}
