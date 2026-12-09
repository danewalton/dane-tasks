//! Text output for items, lists, and the `today` view.
//!
//! Every function writes to a `Write` so tests can check the exact text.

use std::io::{self, Write};

use chrono::{DateTime, Datelike as _, NaiveDate, TimeDelta, Utc};
use chrono_tz::Tz;

use dane_tasks_shared::{Item, List, Priority, Section, StateResponse, Timestamp};

use crate::short_id::ShortId;

/// Whether an item line ends with its list and section.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub(crate) enum Place {
    Show,
    Hide,
}

/// Renders items from one state snapshot in the configured time zone.
pub(crate) struct View<'a> {
    state: &'a StateResponse,
    timezone: Tz,
    today: NaiveDate,
}

impl<'a> View<'a> {
    /// `now` decides what "today" means; it is passed in so tests are repeatable.
    pub(crate) fn new(state: &'a StateResponse, timezone: Tz, now: DateTime<Utc>) -> Self {
        Self {
            state,
            timezone,
            today: now.with_timezone(&timezone).date_naive(),
        }
    }

    /// Writes one item line after `prefix`, for example:
    ///
    /// ```text
    /// 7xwb4n  !! Call dentist  [Personal / Calls]  due tomorrow 14:00  remind tomorrow 13:45
    /// ```
    pub(crate) fn write_item(
        &self,
        out: &mut impl Write,
        prefix: &str,
        item: &Item,
        place: Place,
    ) -> io::Result<()> {
        write!(out, "{prefix}{}  ", ShortId::new(item.id.as_str()))?;
        if item.priority > Priority::NONE {
            let marks = u8::from(item.priority).into();
            write!(out, "{} ", "!".repeat(marks))?;
        }
        write!(out, "{}", item.title)?;

        if place == Place::Show
            && let Some(list) = self.list(item)
        {
            write!(out, "  [{}", list.name)?;
            if let Some(section) = self.section(item) {
                write!(out, " / {}", section.name)?;
            }
            write!(out, "]")?;
        }
        if let Some(due_at) = item.due_at {
            write!(out, "  due {}", self.local_time(due_at))?;
        }
        if let Some(remind_at) = item.remind_at {
            write!(out, "  remind {}", self.local_time(remind_at))?;
        }
        writeln!(out)
    }

    /// Writes open items that are overdue or due today, earliest first.
    ///
    /// An item's time is its `due_at`, or its `remind_at` when it has no due time, so
    /// "remind me at 3pm" items show up too. Overdue means due on an earlier local day.
    pub(crate) fn write_today(&self, out: &mut impl Write) -> io::Result<()> {
        let mut overdue = Vec::new();
        let mut today = Vec::new();
        for item in self.open_items() {
            let Some(when) = item.due_at.or(item.remind_at) else {
                continue;
            };
            let day = self.local(when).date_naive();
            if day < self.today {
                overdue.push((when, item));
            } else if day == self.today {
                today.push((when, item));
            }
        }

        if overdue.is_empty() && today.is_empty() {
            return writeln!(out, "Nothing due today.");
        }

        for (heading, mut group) in [("Overdue", overdue), ("Today", today)] {
            if group.is_empty() {
                continue;
            }
            group.sort_by_key(|(when, item)| (*when, item.sort_order));
            writeln!(out, "{heading}")?;
            for (_, item) in group {
                self.write_item(out, "  ", item, Place::Show)?;
            }
        }
        Ok(())
    }

    /// Writes every list with its number of open items.
    pub(crate) fn write_lists(&self, out: &mut impl Write) -> io::Result<()> {
        let width = self
            .state
            .lists
            .iter()
            .map(|list| list.name.chars().count())
            .max()
            .unwrap_or(0);

        for list in self.sorted_lists() {
            let open = self
                .open_items()
                .filter(|item| item.list_id == list.id)
                .count();
            writeln!(out, "{:<width$}  {open}", list.name)?;
        }
        Ok(())
    }

    /// Writes the open items of one list: items without a section first, then each section.
    pub(crate) fn write_list(&self, out: &mut impl Write, list: &List) -> io::Result<()> {
        let items_in = |section: Option<&Section>| {
            let mut items: Vec<&Item> = self
                .open_items()
                .filter(|item| {
                    item.list_id == list.id
                        && item.section_id.as_ref() == section.map(|section| &section.id)
                })
                .collect();
            items.sort_by_key(|item| (item.sort_order, item.created_at));
            items
        };

        let loose = items_in(None);
        let open = loose.len()
            + self
                .open_items()
                .filter(|item| item.list_id == list.id && item.section_id.is_some())
                .count();
        writeln!(out, "{} ({open} open)", list.name)?;
        for item in loose {
            self.write_item(out, "  ", item, Place::Hide)?;
        }

        let mut sections: Vec<&Section> = self
            .state
            .sections
            .iter()
            .filter(|section| section.list_id == list.id)
            .collect();
        sections.sort_by_key(|section| (section.sort_order, section.created_at));
        for section in sections {
            writeln!(out, "  {}", section.name)?;
            for item in items_in(Some(section)) {
                self.write_item(out, "    ", item, Place::Hide)?;
            }
        }
        Ok(())
    }

    /// Finds a list by name, ignoring case.
    pub(crate) fn find_list(&self, name: &str) -> Option<&'a List> {
        let name = name.trim().to_lowercase();
        self.state
            .lists
            .iter()
            .find(|list| list.name.to_lowercase() == name)
    }

    /// List names in display order, for "no such list" errors.
    pub(crate) fn list_names(&self) -> Vec<&'a str> {
        self.sorted_lists().map(|list| list.name.as_str()).collect()
    }

    fn sorted_lists(&self) -> impl Iterator<Item = &'a List> {
        let mut lists: Vec<&List> = self.state.lists.iter().collect();
        lists.sort_by_key(|list| (list.sort_order, list.created_at));
        lists.into_iter()
    }

    fn open_items(&self) -> impl Iterator<Item = &'a Item> {
        self.state
            .items
            .iter()
            .filter(|item| item.completed_at.is_none())
    }

    fn list(&self, item: &Item) -> Option<&'a List> {
        self.state.lists.iter().find(|list| list.id == item.list_id)
    }

    fn section(&self, item: &Item) -> Option<&'a Section> {
        let id = item.section_id.as_ref()?;
        self.state.sections.iter().find(|section| &section.id == id)
    }

    fn local(&self, time: Timestamp) -> DateTime<Tz> {
        DateTime::<Utc>::from(time).with_timezone(&self.timezone)
    }

    /// Formats a time as "today 14:00", "tomorrow 09:00", "yesterday 18:30",
    /// "Thu Dec 10 14:00", or "Thu Jan 7 2027 14:00" for another year.
    fn local_time(&self, time: Timestamp) -> String {
        let local = self.local(time);
        let day = local.date_naive();
        let clock = local.format("%H:%M");

        if day == self.today {
            format!("today {clock}")
        } else if day == self.today + TimeDelta::days(1) {
            format!("tomorrow {clock}")
        } else if day == self.today - TimeDelta::days(1) {
            format!("yesterday {clock}")
        } else if day.year() == self.today.year() {
            format!("{} {clock}", local.format("%a %b %-d"))
        } else {
            format!("{} {clock}", local.format("%a %b %-d %Y"))
        }
    }
}

#[cfg(test)]
mod tests {
    use chrono::{DateTime, Utc};

    use dane_tasks_shared::{Item, List, ListId, Priority, Section, StateResponse, Timestamp};

    use super::{Place, View};
    use crate::short_id::tests::item;

    // 2026-12-10 10:00 in Los Angeles, which is already 18:00 UTC.
    const NOW: &str = "2026-12-10T18:00:00Z";

    fn at(text: &str) -> Timestamp {
        text.parse().expect("valid timestamp")
    }

    fn list(id: &str, name: &str, sort_order: i64) -> List {
        List {
            id: ListId::from(id.to_owned()),
            name: name.to_owned(),
            color: None,
            icon: None,
            sort_order,
            created_at: at(NOW),
        }
    }

    fn state() -> StateResponse {
        let due = |id: &str, title: &str, due_at: Option<&str>, remind_at: Option<&str>| Item {
            due_at: due_at.map(at),
            remind_at: remind_at.map(at),
            ..item(id, title)
        };

        let mut groceries = due("01JF3Q8Z9KMILK0000000000AA", "Milk", None, None);
        groceries.list_id = ListId::from("groceries".to_owned());
        groceries.section_id = Some("dairy".to_owned().into());

        let mut done = due(
            "01JF3Q8Z9KDONE0000000000AA",
            "Done",
            Some("2026-12-10T19:00:00Z"),
            None,
        );
        done.completed_at = Some(at(NOW));

        let mut urgent = due(
            "01JF3Q8Z9KTAX00000000000AA",
            "Taxes",
            Some("2026-12-09T17:00:00Z"),
            None,
        );
        urgent.priority = Priority::HIGH;

        StateResponse {
            lists: vec![list("groceries", "Groceries", 1), list("inbox", "Inbox", 0)],
            sections: vec![Section {
                id: "dairy".to_owned().into(),
                list_id: ListId::from("groceries".to_owned()),
                name: "Dairy".to_owned(),
                sort_order: 0,
                created_at: at(NOW),
            }],
            items: vec![
                groceries,
                done,
                urgent,
                // 23:30 local today is already tomorrow in UTC, but still due today.
                due(
                    "01JF3Q8Z9KLATE0000000000AA",
                    "Late call",
                    Some("2026-12-11T07:30:00Z"),
                    None,
                ),
                due(
                    "01JF3Q8Z9KREMIND000000000A",
                    "Dentist",
                    None,
                    Some("2026-12-10T22:00:00Z"),
                ),
                // 00:30 local tomorrow.
                due(
                    "01JF3Q8Z9KNEXT0000000000AA",
                    "Tomorrow",
                    Some("2026-12-11T08:30:00Z"),
                    None,
                ),
            ],
            server_time: at(NOW),
        }
    }

    fn render(write: impl FnOnce(&View<'_>, &mut Vec<u8>) -> std::io::Result<()>) -> String {
        let state = state();
        let now: DateTime<Utc> = NOW.parse().expect("valid time");
        let view = View::new(&state, chrono_tz::America::Los_Angeles, now);
        let mut out = Vec::new();
        write(&view, &mut out).expect("write to memory");
        String::from_utf8(out).expect("output is UTF-8")
    }

    #[test]
    fn today_groups_by_local_day_and_skips_completed() {
        let text = render(|view, out| view.write_today(out));
        assert_eq!(
            text,
            "Overdue\n\
             \x20 tax000  !!! Taxes  [Inbox]  due yesterday 09:00\n\
             Today\n\
             \x20 remind  Dentist  [Inbox]  remind today 14:00\n\
             \x20 late00  Late call  [Inbox]  due today 23:30\n"
        );
    }

    #[test]
    fn today_says_when_nothing_is_due() {
        let text = render(|view, out| {
            let empty = StateResponse {
                items: Vec::new(),
                ..view.state.clone()
            };
            View::new(&empty, view.timezone, NOW.parse().expect("valid time")).write_today(out)
        });
        assert_eq!(text, "Nothing due today.\n");
    }

    #[test]
    fn lists_show_open_counts_in_order() {
        let text = render(|view, out| view.write_lists(out));
        assert_eq!(text, "Inbox      4\nGroceries  1\n");
    }

    #[test]
    fn list_shows_sections_and_place_is_optional() {
        let text = render(|view, out| {
            let groceries = view.find_list("GROCERIES").expect("found ignoring case");
            view.write_list(out, groceries)
        });
        assert_eq!(text, "Groceries (1 open)\n  Dairy\n    milk00  Milk\n");

        let text = render(|view, out| {
            let milk = &view.state.items[0];
            view.write_item(out, "", milk, Place::Show)
        });
        assert_eq!(text, "milk00  Milk  [Groceries / Dairy]\n");
    }

    #[test]
    fn far_dates_show_the_weekday_and_year() {
        let text = render(|view, out| {
            let item = Item {
                due_at: Some(at("2027-01-07T22:00:00Z")),
                remind_at: Some(at("2026-12-15T17:00:00Z")),
                ..item("x", "Far")
            };
            view.write_item(out, "", &item, Place::Hide)
        });
        assert_eq!(
            text,
            "x  Far  due Thu Jan 7 2027 14:00  remind Tue Dec 15 09:00\n"
        );
    }
}
