//! Text output for items, lists, and the `today` view.
//!
//! Every function writes to a `Write` so tests can check the exact text.

use std::io::{self, Write};

use chrono::{DateTime, Datelike as _, NaiveDate, TimeDelta, Utc};
use chrono_tz::Tz;
use comfy_table::{ColumnConstraint, ContentArrangement, Table, Width, presets::ASCII_FULL};

use dane_tasks_shared::{Item, List, Priority, Section, StateResponse, Timestamp};

use crate::short_id::ShortId;

/// Whether item tables include a list and section column.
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

    /// Writes an action heading and the returned item.
    pub(crate) fn write_item(
        &self,
        out: &mut impl Write,
        heading: &str,
        item: &Item,
        place: Place,
    ) -> io::Result<()> {
        writeln!(out, "{heading}")?;
        self.write_items(out, [item], place)
    }

    /// Writes all items in one table, including an explicit value for missing times.
    pub(crate) fn write_items<'b>(
        &self,
        out: &mut impl Write,
        items: impl IntoIterator<Item = &'b Item>,
        place: Place,
    ) -> io::Result<()> {
        writeln!(out, "{}", self.item_table(items, place, false))
    }

    /// Preserves the server's search ordering and shows completion only in this view.
    pub(crate) fn write_search(&self, out: &mut impl Write, items: &[Item]) -> io::Result<()> {
        writeln!(out, "{}", self.item_table(items, Place::Show, true))
    }

    fn item_table<'b>(
        &self,
        items: impl IntoIterator<Item = &'b Item>,
        place: Place,
        show_status: bool,
    ) -> Table {
        let mut headers = vec!["ID", "Title", "Due", "Reminder"];
        if place == Place::Show {
            headers.push("List / Section");
        }
        if show_status {
            headers.push("Status");
        }
        let mut table = table(&headers);
        // Keep the displayed ID on one line so it can be copied into another command.
        if let Some(column) = table.column_mut(0) {
            column.set_constraint(ColumnConstraint::LowerBoundary(Width::Fixed(8)));
        }
        for item in items {
            let mut title = if item.priority > Priority::NONE {
                format!(
                    "{} {}",
                    "!".repeat(usize::from(u8::from(item.priority))),
                    item.title
                )
            } else {
                item.title.clone()
            };
            if let Some(rule) = item.recurrence {
                title.push_str(&format!(" (repeats {rule})"));
            }
            let mut cells = vec![
                ShortId::new(item.id.as_str()).to_string(),
                title,
                item.due_at
                    .map_or_else(|| "-".to_owned(), |at| self.local_time(at)),
                item.remind_at
                    .map_or_else(|| "-".to_owned(), |at| self.local_time(at)),
            ];
            if place == Place::Show {
                let mut name = self
                    .list(item)
                    .map_or_else(|| "-".to_owned(), |list| list.name.clone());
                if let Some(section) = self.section(item) {
                    name.push_str(" / ");
                    name.push_str(&section.name);
                }
                cells.push(name);
            }
            if show_status {
                cells.push(if item.completed_at.is_some() {
                    "Completed".to_owned()
                } else {
                    "Open".to_owned()
                });
            }
            table.add_row(cells);
        }
        table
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
            self.write_items(out, group.into_iter().map(|(_, item)| item), Place::Show)?;
        }
        Ok(())
    }

    /// Writes every list with its number of open items.
    pub(crate) fn write_lists(&self, out: &mut impl Write) -> io::Result<()> {
        let mut table = table(&["List", "Open"]);
        for list in self.sorted_lists() {
            let open = self
                .open_items()
                .filter(|item| item.list_id == list.id)
                .count();
            table.add_row([list.name.clone(), open.to_string()]);
        }
        writeln!(out, "{table}")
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
        if !loose.is_empty() {
            self.write_items(out, loose, Place::Hide)?;
        }

        let mut sections: Vec<&Section> = self
            .state
            .sections
            .iter()
            .filter(|section| section.list_id == list.id)
            .collect();
        sections.sort_by_key(|section| (section.sort_order, section.created_at));
        for section in sections {
            writeln!(out, "{}", section.name)?;
            let items = items_in(Some(section));
            if !items.is_empty() {
                self.write_items(out, items, Place::Hide)?;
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

    /// Lists in sidebar order, without folder names: each folder's lists appear, in their
    /// own order, where the folder sits among the top-level lists.
    fn sorted_lists(&self) -> impl Iterator<Item = &'a List> {
        let state = self.state;
        let in_folder = |list: &'a List| -> Option<&'a dane_tasks_shared::FolderId> {
            list.folder_id
                .as_ref()
                .filter(|id| state.folders.iter().any(|folder| folder.id == **id))
        };

        // (rank, created, id, folder) for each top-level entry; `folder` is None for a list.
        let mut top: Vec<_> = state
            .folders
            .iter()
            .map(|folder| {
                (
                    folder.sort_order,
                    folder.created_at,
                    folder.id.as_str(),
                    Some(&folder.id),
                )
            })
            .chain(
                state
                    .lists
                    .iter()
                    .filter(|list| in_folder(list).is_none())
                    .map(|list| (list.sort_order, list.created_at, list.id.as_str(), None)),
            )
            .collect();
        top.sort_by_key(|(rank, created, id, _)| (*rank, *created, *id));

        let mut lists: Vec<&'a List> = Vec::with_capacity(state.lists.len());
        for (_, _, id, folder) in top {
            match folder {
                None => lists.extend(state.lists.iter().filter(|list| list.id.as_str() == id)),
                Some(folder_id) => {
                    let mut members: Vec<&'a List> = state
                        .lists
                        .iter()
                        .filter(|list| in_folder(list) == Some(folder_id))
                        .collect();
                    members
                        .sort_by_key(|list| (list.sort_order, list.created_at, list.id.as_str()));
                    lists.extend(members);
                }
            }
        }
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

fn table(headers: &[&str]) -> Table {
    let mut table = Table::new();
    table
        .load_preset(ASCII_FULL)
        .set_content_arrangement(ContentArrangement::Dynamic)
        .set_header(headers);
    table
}

#[cfg(test)]
mod tests {
    use chrono::{DateTime, Utc};

    use dane_tasks_shared::{
        Folder, FolderId, Item, List, ListId, Priority, Section, StateResponse, Timestamp,
    };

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
            folder_id: None,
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
            folders: Vec::new(),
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

    fn rows(text: &str) -> Vec<Vec<&str>> {
        text.lines()
            .filter(|line| line.starts_with("| "))
            .map(|line| line.trim_matches('|').split('|').map(str::trim).collect())
            .collect()
    }

    #[test]
    fn today_groups_by_local_day_and_skips_completed() {
        let text = render(|view, out| view.write_today(out));
        assert_eq!(
            rows(&text),
            [
                ["ID", "Title", "Due", "Reminder", "List / Section"],
                ["tax000", "!!! Taxes", "yesterday 09:00", "-", "Inbox"],
                ["ID", "Title", "Due", "Reminder", "List / Section"],
                ["remind", "Dentist", "-", "today 14:00", "Inbox"],
                ["late00", "Late call", "today 23:30", "-", "Inbox"],
            ]
        );
        assert!(text.starts_with("Overdue\n"), "{text}");
        assert!(text.contains("\nToday\n"), "{text}");
    }

    #[test]
    fn search_shows_status_without_filtering_or_reordering_results() {
        let text = render(|view, out| view.write_search(out, &view.state.items[..2]));
        assert_eq!(
            rows(&text),
            [
                ["ID", "Title", "Due", "Reminder", "List / Section", "Status"],
                ["milk00", "Milk", "-", "-", "Groceries / Dairy", "Open"],
                ["done00", "Done", "today 11:00", "-", "Inbox", "Completed"],
            ]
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
        assert_eq!(
            text,
            "+-----------+------+\n\
             | List      | Open |\n\
             +==================+\n\
             | Inbox     | 4    |\n\
             |-----------+------|\n\
             | Groceries | 1    |\n\
             +-----------+------+\n"
        );
    }

    #[test]
    fn lists_stay_flat_with_folder_lists_at_the_folder_position() {
        let folder_id = FolderId::from("home".to_owned());
        let mut state = state();
        state.folders = vec![Folder {
            id: folder_id.clone(),
            name: "Home".to_owned(),
            sort_order: 1,
            created_at: at(NOW),
        }];
        let in_folder = |id: &str, name: &str, sort_order| List {
            folder_id: Some(folder_id.clone()),
            ..list(id, name, sort_order)
        };
        state.lists.extend([
            in_folder("b", "Chores", 5),
            in_folder("a", "Bills", -9),
            list("z", "Zeta", 2),
        ]);
        let now: DateTime<Utc> = NOW.parse().expect("valid time");
        let view = View::new(&state, chrono_tz::America::Los_Angeles, now);
        assert_eq!(
            view.list_names(),
            ["Inbox", "Groceries", "Bills", "Chores", "Zeta"]
        );
    }

    #[test]
    fn list_shows_sections_and_place_is_optional() {
        let text = render(|view, out| {
            let groceries = view.find_list("GROCERIES").expect("found ignoring case");
            view.write_list(out, groceries)
        });
        assert!(text.starts_with("Groceries (1 open)\nDairy\n"), "{text}");
        assert_eq!(
            rows(&text),
            [
                ["ID", "Title", "Due", "Reminder"],
                ["milk00", "Milk", "-", "-"]
            ]
        );

        let text = render(|view, out| {
            let milk = &view.state.items[0];
            view.write_item(out, "Added", milk, Place::Show)
        });
        assert!(text.starts_with("Added\n"), "{text}");
        assert_eq!(
            rows(&text),
            [
                ["ID", "Title", "Due", "Reminder", "List / Section"],
                ["milk00", "Milk", "-", "-", "Groceries / Dairy"]
            ]
        );
    }

    #[test]
    fn far_dates_show_the_weekday_and_year() {
        let text = render(|view, out| {
            let item = Item {
                due_at: Some(at("2027-01-07T22:00:00Z")),
                remind_at: Some(at("2026-12-15T17:00:00Z")),
                ..item("x", "Far")
            };
            view.write_item(out, "Added", &item, Place::Hide)
        });
        assert_eq!(
            rows(&text),
            [
                ["ID", "Title", "Due", "Reminder"],
                ["x", "Far", "Thu Jan 7 2027 14:00", "Tue Dec 15 09:00"]
            ]
        );
    }

    #[test]
    fn narrow_tables_wrap_titles_without_losing_items_or_times() {
        let state = state();
        let view = View::new(
            &state,
            chrono_tz::America::Los_Angeles,
            NOW.parse().expect("valid time"),
        );
        let title = "Averylongunbrokentitlethatmustwrapwithouttruncation";
        let item = Item {
            due_at: Some(at("2026-12-10T22:00:00Z")),
            ..item("01JF3Q8Z9KLONG0000000000AA", title)
        };
        for width in [40, 60, 100] {
            let mut table = view.item_table([&item], Place::Show, false);
            table.set_width(width);
            let text = table.to_string();
            assert!(
                text.lines().all(|line| line.len() <= usize::from(width)),
                "{text}"
            );
            let rows = rows(&text);
            let item_start = rows
                .iter()
                .position(|row| row[0] == "long00")
                .expect("ID fits on one line");
            let wrapped_title: String = rows.iter().skip(item_start).map(|row| row[1]).collect();
            assert_eq!(wrapped_title, title, "{text}");
            let due: String = rows.iter().skip(item_start).map(|row| row[2]).collect();
            assert_eq!(due.replace(' ', ""), "today14:00", "{text}");
        }
    }

    #[test]
    fn table_keeps_unicode_and_multiline_titles_in_the_title_column() {
        let text = render(|view, out| {
            let item = item("x", "Buy 牛奶 🥛\nand bread");
            view.write_items(out, [&item], Place::Show)
        });
        let rows = rows(&text);
        assert_eq!(rows[1], ["x", "Buy 牛奶 🥛", "-", "-", "Inbox"]);
        assert_eq!(rows[2], ["", "and bread", "", "", ""]);
    }
}
