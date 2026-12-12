//! Short item IDs that people can read and type.
//!
//! Item IDs are ULIDs: 10 characters of creation time, then 16 random characters. Items
//! captured together share most of the time part, so `rem` shows and matches the start of
//! the random part instead:
//!
//! ```text
//! 01JF3Q8Z9K  7XWB4N2MPQRSTVWXYZ
//! time part   random part -> shown as "7xwb4n"
//! ```
//!
//! What you type is matched case-insensitively against the start of the random part, so
//! the shown ID, a longer piece of the random part, or the full 26-character ID all work.

use std::fmt;

use dane_tasks_shared::Item;

/// Characters shown. 6 random characters give about a billion values, so two open items
/// rarely share one; when they do, `rem` asks for more characters.
const SHOWN_LEN: usize = 6;

const ULID_LEN: usize = 26;
const ULID_TIME_LEN: usize = 10;

/// Shows the short form of an ID in lowercase.
pub(crate) struct ShortId<'a>(&'a str);

impl<'a> ShortId<'a> {
    pub(crate) fn new(id: &'a str) -> Self {
        Self(id)
    }
}

impl fmt::Display for ShortId<'_> {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        for c in random_part(self.0).chars().take(SHOWN_LEN) {
            fmt::Write::write_char(f, c.to_ascii_lowercase())?;
        }
        Ok(())
    }
}

/// The part of an ID that is shown and matched. IDs that are not ULIDs are used whole.
fn random_part(id: &str) -> &str {
    if id.len() == ULID_LEN {
        id.get(ULID_TIME_LEN..).unwrap_or(id)
    } else {
        id
    }
}

/// Finds the one item whose ID matches `input`.
///
/// # Errors
///
/// Returns [`MatchError::NotFound`] when no item matches and [`MatchError::Ambiguous`] when
/// more than one does.
pub(crate) fn find<'a>(
    items: impl IntoIterator<Item = &'a Item>,
    input: &str,
) -> Result<&'a Item, MatchError> {
    find_by(
        items,
        input,
        "run `rem today` or `rem ls <list>` to see IDs",
        |item| (item.id.as_str(), item.title.as_str()),
    )
}

pub(crate) fn find_by<'a, T: 'a>(
    items: impl IntoIterator<Item = &'a T>,
    input: &str,
    hint: &'static str,
    fields: impl Fn(&'a T) -> (&'a str, &'a str),
) -> Result<&'a T, MatchError> {
    let input = input.trim();
    if input.is_empty() {
        return Err(MatchError::NotFound {
            input: input.to_owned(),
            hint,
        });
    }

    let starts_with = |text: &str| {
        text.as_bytes()
            .get(..input.len())
            .is_some_and(|start| start.eq_ignore_ascii_case(input.as_bytes()))
    };

    let mut matches = Vec::new();
    for item in items {
        let (id, _) = fields(item);
        if id.eq_ignore_ascii_case(input) {
            return Ok(item);
        }
        if starts_with(random_part(id)) {
            matches.push(item);
        }
    }

    match matches.as_slice() {
        [] => Err(MatchError::NotFound {
            input: input.to_owned(),
            hint,
        }),
        [item] => Ok(item),
        many => Err(MatchError::Ambiguous {
            input: input.to_owned(),
            candidates: many
                .iter()
                .map(|item| {
                    let (id, title) = fields(item);
                    format!("{} {title}", random_part(id).to_ascii_lowercase())
                })
                .collect(),
        }),
    }
}

#[derive(Debug, thiserror::Error)]
pub(crate) enum MatchError {
    #[error("no matching ID {input:?}; {hint}")]
    NotFound { input: String, hint: &'static str },

    #[error(
        "ID {input:?} matches {} items; type more characters:\n  {}",
        candidates.len(),
        candidates.join("\n  ")
    )]
    Ambiguous {
        input: String,
        candidates: Vec<String>,
    },
}

#[cfg(test)]
pub(crate) mod tests {
    use dane_tasks_shared::{Item, ItemId, Priority, Timestamp};

    use super::{MatchError, ShortId, find};

    /// An open Inbox item with this ID and title, for tests in this crate.
    pub(crate) fn item(id: &str, title: &str) -> Item {
        let created_at: Timestamp = "2026-12-09T20:00:00Z".parse().expect("valid timestamp");
        Item {
            id: ItemId::from(id.to_owned()),
            list_id: "inbox".to_owned().into(),
            section_id: None,
            title: title.to_owned(),
            notes: String::new(),
            raw_input: None,
            recurrence: None,
            due_at: None,
            remind_at: None,
            priority: Priority::NONE,
            sort_order: 0,
            completed_at: None,
            notified_at: None,
            created_at,
            updated_at: created_at,
        }
    }

    // Same time part, different random parts, as when one capture creates several items.
    const MILK: &str = "01JF3Q8Z9K7XWB4N2MPQRSTVWX";
    const EGGS: &str = "01JF3Q8Z9K7XWC0000000000AA";
    const BREAD: &str = "01JF3Q8Z9KABCDEF0000000000";

    fn items() -> Vec<Item> {
        vec![item(MILK, "Milk"), item(EGGS, "Eggs"), item(BREAD, "Bread")]
    }

    #[test]
    fn short_id_skips_the_shared_time_part() {
        assert_eq!(ShortId::new(MILK).to_string(), "7xwb4n");
        assert_eq!(ShortId::new(BREAD).to_string(), "abcdef");
        assert_eq!(ShortId::new("short").to_string(), "short");
    }

    #[test]
    fn shown_id_full_id_and_unique_prefix_match() {
        let items = items();
        for (input, title) in [
            ("7xwb4n", "Milk"),
            ("7XWB", "Milk"),
            ("7xwb4n2mpqrstvwx", "Milk"),
            (MILK, "Milk"),
            (&MILK.to_ascii_lowercase(), "Milk"),
            ("a", "Bread"),
            ("7xwc", "Eggs"),
        ] {
            let found = find(&items, input)
                .unwrap_or_else(|error| panic!("{input:?} should match: {error}"));
            assert_eq!(found.title, title, "input {input:?}");
        }
    }

    #[test]
    fn shared_prefix_is_ambiguous() {
        let items = items();
        let result = find(&items, "7xw");
        match result {
            Err(MatchError::Ambiguous { candidates, .. }) => assert_eq!(candidates.len(), 2),
            other => panic!("expected ambiguous, got {other:?}"),
        }
    }

    #[test]
    fn unknown_or_time_part_ids_do_not_match() {
        let items = items();
        // "01JF" is the shared time part, which is never matched.
        for input in ["zzz", "01JF", "", "7xwb4n2mpqrstvwxyz-too-long"] {
            let result = find(&items, input);
            assert!(
                matches!(result, Err(MatchError::NotFound { .. })),
                "{input:?} gave {result:?}"
            );
        }
    }
}
