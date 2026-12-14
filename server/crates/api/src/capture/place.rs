//! Checks parsed items and turns them into rows to insert.
//!
//! Everything here treats the parser output as untrusted: names must match existing lists
//! and sections, text is trimmed and cut to a safe length, and bad times or priorities are
//! dropped instead of failing the whole capture.

use chrono::{DateTime, NaiveDate, NaiveDateTime, NaiveTime, TimeZone as _, Utc};
use chrono_tz::Tz;

use dane_tasks_shared::{
    CapturePreviewItem, List, ListId, Priority, Section, SectionId, Timestamp,
};

use super::ParsedItem;
use super::cadence::Phrase;
use crate::store::items::NewItem;

/// Most items one capture can create. A runaway reply cannot flood the lists.
const MAX_ITEMS: usize = 20;

const MAX_TITLE_CHARS: usize = 120;
const MAX_NOTES_CHARS: usize = 2_000;

/// Time used when the parser gives only a date, such as "2026-12-10".
const DATE_ONLY_TIME: NaiveTime = NaiveTime::from_hms_opt(9, 0, 0).expect("09:00 is a valid time");

/// Existing lists and sections that parsed names can point to.
pub(super) struct Places<'a> {
    inbox: &'a ListId,
    lists: &'a [List],
    sections: &'a [Section],
}

impl<'a> Places<'a> {
    pub(super) fn new(inbox: &'a ListId, lists: &'a [List], sections: &'a [Section]) -> Self {
        Self {
            inbox,
            lists,
            sections,
        }
    }

    pub(super) fn inbox_id(&self) -> ListId {
        self.inbox.clone()
    }

    /// Finds the list and section by name, ignoring case.
    ///
    /// An unknown or missing list means the Inbox with no section. A section is used only
    /// when it belongs to the chosen list.
    fn find(&self, list: Option<&str>, section: Option<&str>) -> (ListId, Option<SectionId>) {
        let Some(list) =
            list.and_then(|name| self.lists.iter().find(|list| same_name(&list.name, name)))
        else {
            return (self.inbox.clone(), None);
        };

        let section = section.and_then(|name| {
            self.sections
                .iter()
                .find(|section| section.list_id == list.id && same_name(&section.name, name))
        });
        (list.id.clone(), section.map(|section| section.id.clone()))
    }

    /// Validates reviewed item destinations against the current database snapshot.
    pub(super) fn items_from_preview(
        &self,
        items: Vec<CapturePreviewItem>,
        timezone: Tz,
        raw_input: &str,
    ) -> Result<Vec<NewItem>, &'static str> {
        if items.is_empty() || items.len() > MAX_ITEMS {
            return Err("preview must contain between 1 and 20 items");
        }

        items
            .into_iter()
            .map(|item| {
                let Some(list) = self.lists.iter().find(|list| list.id == item.list_id) else {
                    return Err("preview refers to an unknown list");
                };
                if let Some(section_id) = &item.section_id
                    && !self
                        .sections
                        .iter()
                        .any(|section| section.id == *section_id && section.list_id == list.id)
                {
                    return Err("preview section does not belong to its list");
                }
                let Some(title) = clean_title(&item.title) else {
                    return Err("preview item title must not be empty");
                };
                Ok(NewItem {
                    list_id: list.id.clone(),
                    section_id: item.section_id,
                    title,
                    notes: truncate(item.notes.trim(), MAX_NOTES_CHARS).to_owned(),
                    raw_input: Some(raw_input.to_owned()),
                    due_at: item.due_at,
                    remind_at: item.remind_at,
                    recurrence: item.recurrence.map(|rule| (rule, timezone)),
                    priority: item.priority,
                })
            })
            .collect()
    }
}

/// Turns parsed items into rows. Items without a usable title are skipped, and at most
/// [`MAX_ITEMS`] are kept.
pub(super) fn new_items(
    parsed: Vec<ParsedItem>,
    places: &Places<'_>,
    now: DateTime<Tz>,
    raw_input: &str,
) -> Vec<NewItem> {
    let timezone = now.timezone();
    // Don't apply a cadence in the raw text to every item of a split capture.
    let single = (parsed.len() == 1)
        .then(|| Phrase::find(raw_input))
        .flatten();
    parsed
        .into_iter()
        .filter_map(|item| {
            let title_phrase = Phrase::find(&item.title);
            let title = title_phrase
                .as_ref()
                .and_then(|phrase| clean_title(&phrase.without(&item.title)))
                .or_else(|| clean_title(&item.title))?;
            let phrase = single.as_ref().or(title_phrase.as_ref());
            let parsed_due = item
                .due_at
                .as_deref()
                .and_then(|text| to_utc(text, timezone));
            let parsed_reminder = item
                .remind_at
                .as_deref()
                .and_then(|text| to_utc(text, timezone));
            let (due_at, remind_at) = phrase.map_or((parsed_due, parsed_reminder), |p| {
                p.times(parsed_due, parsed_reminder, now)
            });
            let rule = phrase.map(|p| p.rule).or(item.recurrence);
            let (list_id, section_id) = places.find(item.list.as_deref(), item.section.as_deref());
            Some(NewItem {
                list_id,
                section_id,
                title,
                notes: truncate(item.notes.trim(), MAX_NOTES_CHARS).to_owned(),
                raw_input: Some(raw_input.to_owned()),
                recurrence: rule.map(|rule| (rule, timezone)),
                due_at,
                remind_at,
                priority: priority(item.priority),
            })
        })
        .take(MAX_ITEMS)
        .collect()
}

/// One Inbox item that keeps the whole text, used when parsing fails.
///
/// The title is the first line, cut to a short length. When that loses anything, the full
/// text also goes in `notes` so it shows in every client.
pub(super) fn fallback(raw_input: &str, inbox: ListId, now: DateTime<Tz>) -> NewItem {
    let text = raw_input.trim();
    let title = text
        .lines()
        .find_map(clean_title)
        .unwrap_or_else(|| truncate(text, MAX_TITLE_CHARS).to_owned());
    let notes = if title == text {
        String::new()
    } else {
        text.to_owned()
    };

    let phrase = Phrase::find(text);
    let (due_at, remind_at) = phrase
        .as_ref()
        .map_or((None, None), |p| p.times(None, None, now));
    let title = Phrase::find(&title)
        .and_then(|p| clean_title(&p.without(&title)))
        .unwrap_or(title);
    NewItem {
        list_id: inbox,
        section_id: None,
        title,
        notes,
        raw_input: Some(raw_input.to_owned()),
        due_at,
        remind_at,
        recurrence: phrase.map(|p| (p.rule, now.timezone())),
        priority: Priority::NONE,
    }
}

pub(super) fn preview_items(items: Vec<NewItem>) -> Vec<CapturePreviewItem> {
    items
        .into_iter()
        .map(|item| CapturePreviewItem {
            list_id: item.list_id,
            section_id: item.section_id,
            title: item.title,
            notes: item.notes,
            due_at: item.due_at,
            remind_at: item.remind_at,
            recurrence: item.recurrence.map(|(rule, _)| rule),
            priority: item.priority,
        })
        .collect()
}

/// Joins whitespace (including line breaks) into single spaces and cuts the length.
/// Returns `None` when nothing is left.
fn clean_title(title: &str) -> Option<String> {
    let title = title.split_whitespace().collect::<Vec<_>>().join(" ");
    if title.is_empty() {
        return None;
    }
    Some(truncate(&title, MAX_TITLE_CHARS).trim_end().to_owned())
}

/// Returns at most `max_chars` characters of `text`, cut on a character boundary.
pub(crate) fn truncate(text: &str, max_chars: usize) -> &str {
    match text.char_indices().nth(max_chars) {
        Some((end, _)) => &text[..end],
        None => text,
    }
}

fn same_name(stored: &str, parsed: &str) -> bool {
    stored.trim().to_lowercase() == parsed.trim().to_lowercase()
}

fn priority(value: i64) -> Priority {
    u8::try_from(value)
        .ok()
        .and_then(|value| Priority::try_from(value).ok())
        .unwrap_or(Priority::NONE)
}

/// Converts a parsed time to UTC.
///
/// Accepts RFC 3339 (`2026-12-10T14:00:00-08:00`), a local time without an offset
/// (`2026-12-10T14:00`), or a date alone, which becomes 09:00 local time. Local times are
/// read in `timezone`. Anything else, or a local time that does not exist because of a
/// daylight-saving jump, is dropped.
fn to_utc(text: &str, timezone: Tz) -> Option<Timestamp> {
    let text = text.trim();
    if text.is_empty() {
        return None;
    }
    if let Ok(timestamp) = text.parse() {
        return Some(timestamp);
    }

    let local = [
        "%Y-%m-%dT%H:%M:%S",
        "%Y-%m-%dT%H:%M",
        "%Y-%m-%d %H:%M:%S",
        "%Y-%m-%d %H:%M",
    ]
    .iter()
    .find_map(|format| NaiveDateTime::parse_from_str(text, format).ok())
    .or_else(|| {
        NaiveDate::parse_from_str(text, "%Y-%m-%d")
            .ok()
            .map(|date| date.and_time(DATE_ONLY_TIME))
    });
    let Some(local) = local else {
        tracing::warn!(
            value = text,
            "dropping a time the LLM returned in an unknown form"
        );
        return None;
    };

    let time = timezone.from_local_datetime(&local).earliest()?;
    Timestamp::try_from(time.with_timezone(&Utc)).ok()
}

#[cfg(test)]
mod tests {
    use chrono_tz::Tz;

    use dane_tasks_shared::{List, ListId, Priority, Section, SectionId, Timestamp};

    use super::{MAX_ITEMS, MAX_TITLE_CHARS, Places, new_items, to_utc, truncate};
    use crate::capture::ParsedItem;

    const LA: Tz = chrono_tz::America::Los_Angeles;

    fn timestamp(text: &str) -> Timestamp {
        text.parse().expect("valid timestamp")
    }

    #[test]
    fn times_convert_to_utc() {
        let cases = [
            (
                "offset",
                "2026-12-10T14:00:00-08:00",
                Some("2026-12-10T22:00:00Z"),
            ),
            ("utc", "2026-12-10T22:00:00Z", Some("2026-12-10T22:00:00Z")),
            (
                "local seconds",
                "2026-12-10T14:00:00",
                Some("2026-12-10T22:00:00Z"),
            ),
            (
                "local minutes",
                "2026-12-10T14:00",
                Some("2026-12-10T22:00:00Z"),
            ),
            (
                "local summer",
                "2026-07-01 08:30",
                Some("2026-07-01T15:30:00Z"),
            ),
            ("date only", "2026-12-10", Some("2026-12-10T17:00:00Z")),
            // 02:30 does not exist in Los Angeles on this day (clocks jump from 02:00 to 03:00).
            ("dst gap", "2026-03-08T02:30:00", None),
            ("words", "next thursday", None),
            ("blank", "  ", None),
        ];

        for (name, input, expected) in cases {
            let actual = to_utc(input, LA).map(|time| time.to_string());
            assert_eq!(actual.as_deref(), expected, "case {name}: {input}");
        }
    }

    #[test]
    fn untrusted_fields_are_cleaned() {
        let inbox = ListId::from("inbox".to_owned());
        let places = Places::new(&inbox, &[], &[]);
        let long_title = "x".repeat(500);
        let parsed = vec![
            ParsedItem {
                title: "  Call\n  dentist ".to_owned(),
                notes: "  bring card  ".to_owned(),
                priority: 7,
                due_at: Some("soon".to_owned()),
                ..ParsedItem::default()
            },
            ParsedItem {
                title: long_title,
                priority: -1,
                ..ParsedItem::default()
            },
            ParsedItem {
                title: "\n".to_owned(),
                ..ParsedItem::default()
            },
            ParsedItem {
                title: "High".to_owned(),
                priority: 3,
                ..ParsedItem::default()
            },
        ];

        let items = new_items(
            parsed,
            &places,
            chrono::Utc::now().with_timezone(&LA),
            "raw",
        );

        let summary: Vec<_> = items
            .iter()
            .map(|item| (item.title.chars().count(), item.priority))
            .collect();
        assert_eq!(
            summary,
            [
                (12, Priority::NONE),
                (MAX_TITLE_CHARS, Priority::NONE),
                (4, Priority::HIGH)
            ]
        );
        assert_eq!(items[0].title, "Call dentist");
        assert_eq!(items[0].notes, "bring card");
        assert_eq!(items[0].due_at, None);
        assert!(
            items
                .iter()
                .all(|item| item.raw_input.as_deref() == Some("raw"))
        );
    }

    #[test]
    fn item_count_is_capped() {
        let inbox = ListId::from("inbox".to_owned());
        let places = Places::new(&inbox, &[], &[]);
        let parsed = (0..50)
            .map(|index| ParsedItem {
                title: format!("Item {index}"),
                ..ParsedItem::default()
            })
            .collect();

        assert_eq!(
            new_items(
                parsed,
                &places,
                chrono::Utc::now().with_timezone(&LA),
                "raw"
            )
            .len(),
            MAX_ITEMS
        );
    }

    #[test]
    fn names_match_only_existing_places() {
        let inbox = ListId::from("inbox".to_owned());
        let work = ListId::from("work".to_owned());
        let home = ListId::from("home".to_owned());
        let created_at = timestamp("2026-12-01T00:00:00Z");
        let list = |id: &ListId, name: &str| List {
            id: id.clone(),
            name: name.to_owned(),
            color: None,
            icon: None,
            folder_id: None,
            sort_order: 0,
            created_at,
        };
        let lists = [
            list(&inbox, "Inbox"),
            list(&work, "Work"),
            list(&home, "Home"),
        ];
        let calls = SectionId::from("calls".to_owned());
        let sections = [Section {
            id: calls.clone(),
            list_id: work.clone(),
            name: "Calls".to_owned(),
            sort_order: 0,
            created_at,
        }];
        let places = Places::new(&inbox, &lists, &sections);

        let cases = [
            (
                "list and section",
                Some("work"),
                Some("CALLS"),
                &work,
                Some(&calls),
            ),
            ("unknown section", Some("Work"), Some("Email"), &work, None),
            (
                "section of another list",
                Some("Home"),
                Some("Calls"),
                &home,
                None,
            ),
            ("unknown list", Some("Garden"), Some("Calls"), &inbox, None),
            ("no list", None, Some("Calls"), &inbox, None),
        ];

        for (name, list, section, expected_list, expected_section) in cases {
            let (list_id, section_id) = places.find(list, section);
            assert_eq!(
                (&list_id, section_id.as_ref()),
                (expected_list, expected_section),
                "case {name}"
            );
        }
    }

    #[test]
    fn truncate_keeps_whole_characters() {
        assert_eq!(truncate("héllo wörld", 4), "héll");
        assert_eq!(truncate("🙂🙂🙂", 2), "🙂🙂");
        assert_eq!(truncate("short", 10), "short");
    }
}
