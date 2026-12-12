//! The JSON body Apple delivers to the phone. See "APNs Notification Payload" in
//! `docs/architecture.md`.

use serde::Serialize;

use dane_tasks_shared::{ItemId, Priority, Timestamp};

use crate::scheduler::digest::{Digest, PUSH_LIMIT};
use crate::store::reminders::DueReminder;

/// The iOS app registers its Complete and Snooze buttons under this category.
const CATEGORY: &str = "REMINDER_ACTIONS";

// Apple rejects payloads over 4 KB. These limits keep the text under about 2.2 KB even when
// every character takes 4 bytes in UTF-8.
const TITLE_CHARS: usize = 150;
const SUBTITLE_CHARS: usize = 80;
const BODY_CHARS: usize = 300;

/// One alert to show on every device.
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct Notification {
    title: String,
    subtitle: Option<String>,
    body: Option<String>,

    /// Set for item reminders, so the action buttons know which item to change.
    item_id: Option<ItemId>,

    /// Ordered IDs for numbered Done buttons. `Some([])` is the empty daily digest.
    digest_item_ids: Option<Vec<ItemId>>,

    time_sensitive: bool,
    badge: Option<u32>,
}

impl Notification {
    /// The alert for a due reminder: the item title, its list name, and a preview of its
    /// notes.
    pub(crate) fn reminder(reminder: &DueReminder, badge: u32) -> Self {
        Self {
            title: preview(&reminder.title, TITLE_CHARS).unwrap_or_else(|| "Reminder".into()),
            subtitle: preview(&reminder.list_name, SUBTITLE_CHARS),
            body: preview(&reminder.notes, BODY_CHARS),
            item_id: Some(reminder.id.clone()),
            digest_item_ids: None,
            time_sensitive: is_time_sensitive(reminder.priority, Some(reminder.remind_at)),
            badge: Some(badge),
        }
    }

    pub(crate) fn digest(digest: &Digest) -> Self {
        Self {
            title: digest.heading(),
            body: Some(digest.body(PUSH_LIMIT)),
            subtitle: None,
            item_id: None,
            digest_item_ids: Some(
                digest
                    .entries
                    .iter()
                    .take(PUSH_LIMIT)
                    .map(|e| e.id.clone())
                    .collect(),
            ),
            time_sensitive: false,
            badge: Some(digest.total()),
        }
    }

    /// The alert sent by `POST /api/devices/test-push`. It has no item, so it has no action
    /// buttons.
    pub(crate) fn test() -> Self {
        Self {
            title: "Test notification".into(),
            subtitle: None,
            body: Some("Push notifications from dane-tasks are working.".into()),
            item_id: None,
            digest_item_ids: None,
            time_sensitive: false,
            badge: None,
        }
    }

    /// The item this alert is about, if any.
    pub fn item_id(&self) -> Option<&ItemId> {
        self.item_id.as_ref()
    }
}

impl Serialize for Notification {
    fn serialize<S: serde::Serializer>(&self, serializer: S) -> Result<S::Ok, S::Error> {
        #[derive(Serialize)]
        struct Payload<'a> {
            aps: Aps<'a>,

            #[serde(skip_serializing_if = "Option::is_none")]
            item_id: Option<&'a ItemId>,
            #[serde(skip_serializing_if = "Option::is_none")]
            digest_item_ids: Option<&'a [ItemId]>,
        }

        #[derive(Serialize)]
        struct Aps<'a> {
            alert: Alert<'a>,
            sound: &'static str,

            #[serde(skip_serializing_if = "Option::is_none")]
            badge: Option<u32>,

            #[serde(skip_serializing_if = "Option::is_none")]
            category: Option<&'a str>,

            #[serde(rename = "interruption-level", skip_serializing_if = "Option::is_none")]
            interruption_level: Option<&'static str>,
        }

        #[derive(Serialize)]
        struct Alert<'a> {
            title: &'a str,

            #[serde(skip_serializing_if = "Option::is_none")]
            subtitle: Option<&'a str>,

            #[serde(skip_serializing_if = "Option::is_none")]
            body: Option<&'a str>,
        }

        let digest_category = self
            .digest_item_ids
            .as_ref()
            .map(|ids| format!("DAILY_DIGEST_{}", ids.len()));
        Payload {
            aps: Aps {
                alert: Alert {
                    title: &self.title,
                    subtitle: self.subtitle.as_deref(),
                    body: self.body.as_deref(),
                },
                sound: "default",
                badge: self.badge,
                category: digest_category
                    .as_deref()
                    .or(self.item_id.as_ref().map(|_| CATEGORY)),
                interruption_level: self.time_sensitive.then_some("time-sensitive"),
            },
            item_id: self.item_id.as_ref(),
            digest_item_ids: self.digest_item_ids.as_deref(),
        }
        .serialize(serializer)
    }
}

/// Time-sensitive alerts break through Focus modes, so only use them for medium or high
/// priority items and for items with an explicit reminder time.
fn is_time_sensitive(priority: Priority, remind_at: Option<Timestamp>) -> bool {
    priority >= Priority::MEDIUM || remind_at.is_some()
}

/// Trims `text` and shortens it to at most `max_chars` characters, ending with `…` when cut.
/// Returns `None` when nothing is left, so empty fields are left out of the payload.
fn preview(text: &str, max_chars: usize) -> Option<String> {
    let text = text.trim();
    if text.is_empty() {
        return None;
    }

    // Cutting at a char index (not a byte index) never splits a multi-byte character.
    match text.char_indices().nth(max_chars) {
        None => Some(text.to_owned()),
        Some(_) => {
            let keep: String = text.chars().take(max_chars.saturating_sub(1)).collect();
            Some(format!("{}…", keep.trim_end()))
        }
    }
}

#[cfg(test)]
mod tests {
    use serde_json::json;

    use dane_tasks_shared::{ItemId, Priority, Timestamp};

    use super::{Notification, is_time_sensitive, preview};
    use crate::store::reminders::DueReminder;

    fn due(notes: &str, priority: Priority) -> DueReminder {
        DueReminder {
            id: ItemId::from("01JTEST00000000000000000AA".to_owned()),
            title: "Call dentist".into(),
            notes: notes.into(),
            list_name: "Personal".into(),
            priority,
            remind_at: "2026-12-10T17:00:00Z".parse().expect("valid timestamp"),
        }
    }

    #[test]
    fn reminder_payload_matches_the_contract() {
        let notification =
            Notification::reminder(&due("  Ask about cleaning  ", Priority::NONE), 3);

        assert_eq!(
            serde_json::to_value(&notification).expect("payload serializes"),
            json!({
                "aps": {
                    "alert": {
                        "title": "Call dentist",
                        "subtitle": "Personal",
                        "body": "Ask about cleaning"
                    },
                    "sound": "default",
                    "badge": 3,
                    "category": "REMINDER_ACTIONS",
                    "interruption-level": "time-sensitive"
                },
                "item_id": "01JTEST00000000000000000AA"
            })
        );
    }

    #[test]
    fn empty_notes_leave_out_the_body() {
        let notification = Notification::reminder(&due(" \n ", Priority::HIGH), 0);

        let value = serde_json::to_value(&notification).expect("payload serializes");
        assert_eq!(value["aps"]["badge"], 0);
        assert_eq!(
            value["aps"]["alert"],
            json!({ "title": "Call dentist", "subtitle": "Personal" })
        );
    }

    #[test]
    fn test_push_has_no_item_or_actions() {
        let value = serde_json::to_value(Notification::test()).expect("payload serializes");

        assert_eq!(
            value,
            json!({
                "aps": {
                    "alert": {
                        "title": "Test notification",
                        "body": "Push notifications from dane-tasks are working."
                    },
                    "sound": "default"
                }
            })
        );
    }

    #[test]
    fn time_sensitive_for_medium_priority_or_reminder_time() {
        let at: Option<Timestamp> = "2026-12-10T17:00:00Z".parse().ok();
        let cases = [
            ("no priority, no reminder", Priority::NONE, None, false),
            ("low priority", Priority::LOW, None, false),
            ("medium priority", Priority::MEDIUM, None, true),
            ("high priority", Priority::HIGH, None, true),
            ("reminder time", Priority::NONE, at, true),
        ];

        for (name, priority, remind_at, expected) in cases {
            assert_eq!(
                is_time_sensitive(priority, remind_at),
                expected,
                "case {name}"
            );
        }
    }

    #[test]
    fn preview_cuts_on_character_boundaries() {
        let cases = [
            ("short", "hello", 5, Some("hello")),
            ("trimmed", "  hi  ", 5, Some("hi")),
            ("empty", "   ", 5, None),
            ("cut", "hello world", 7, Some("hello…")),
            ("multi-byte", "ééééé", 3, Some("éé…")),
            ("emoji", "🙂🙂🙂🙂", 4, Some("🙂🙂🙂🙂")),
            ("emoji cut", "🙂🙂🙂🙂", 3, Some("🙂🙂…")),
        ];

        for (name, text, max, expected) in cases {
            assert_eq!(
                preview(text, max).as_deref(),
                expected,
                "case {name}: {text:?}"
            );
        }
    }
}
