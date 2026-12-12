//! Recognize a small, explicit schedule without depending on the LLM.

use std::ops::Range;
use std::sync::LazyLock;

use chrono::{DateTime, Datelike as _, NaiveTime, Utc, Weekday};
use chrono_tz::Tz;
use dane_tasks_shared::{Recurrence, Timestamp};
use regex::Regex;

use crate::recurrence::{MORNING, first_due};

static PHRASE: LazyLock<Regex> = LazyLock::new(|| {
    Regex::new(concat!(
        r"(?ix)\b(?:every\s+(?<unit>day|weekday|week|month|monday|tuesday|wednesday|thursday|friday|saturday|sunday)\b",
        r"|(?<adverb>daily|weekdays|weekly|monthly)\b(?:\s+at\b|[.!?]?\s*$))",
    )).expect("valid cadence expression")
});
static CLOCK: LazyLock<Regex> = LazyLock::new(|| {
    Regex::new(
        r"(?ix)^\s+at\s+(?<hour>[0-9]{1,2})(?::(?<minute>[0-9]{2}))?(?:\s*(?<half>am|pm))?\b",
    )
    .expect("valid clock expression")
});

pub(super) struct Phrase {
    range: Range<usize>,
    pub(super) rule: Recurrence,
    weekday: Option<Weekday>,
    time: Option<NaiveTime>,
}

impl Phrase {
    pub(super) fn find(text: &str) -> Option<Self> {
        let capture = PHRASE.captures(text.trim_end())?;
        let unit = capture.name("unit").or(capture.name("adverb"))?;
        let (rule, weekday) = match unit.as_str().to_ascii_lowercase().as_str() {
            "day" | "daily" => (Recurrence::Daily, None),
            "weekday" | "weekdays" => (Recurrence::Weekdays, None),
            "week" | "weekly" => (Recurrence::Weekly, None),
            "month" | "monthly" => (Recurrence::Monthly, None),
            day => (Recurrence::Weekly, Some(day.parse().ok()?)),
        };
        let mut range = capture.get(0)?.start()..unit.end();
        let mut time = None;
        if let Some(clock) = CLOCK.captures(&text[range.end..]) {
            let hour: u32 = clock.name("hour")?.as_str().parse().ok()?;
            let minute = clock
                .name("minute")
                .map_or(Some(0), |m| m.as_str().parse().ok())?;
            let hour = match clock.name("half") {
                None => hour,
                Some(half) if (1..=12).contains(&hour) => {
                    hour % 12
                        + if half.as_str().eq_ignore_ascii_case("pm") {
                            12
                        } else {
                            0
                        }
                }
                Some(_) => return None,
            };
            time = Some(NaiveTime::from_hms_opt(hour, minute, 0)?);
            range.end += clock.get(0)?.end();
        }
        Some(Self {
            range,
            rule,
            weekday,
            time,
        })
    }

    pub(super) fn without(&self, text: &str) -> String {
        let trim = |c: char| c.is_whitespace() || matches!(c, ',' | ';' | ':' | '-' | '.');
        format!(
            "{} {}",
            text[..self.range.start].trim_matches(trim),
            text[self.range.end..].trim_matches(trim)
        )
    }

    pub(super) fn due(&self, parsed: Option<Timestamp>, now: DateTime<Tz>) -> Option<Timestamp> {
        let local = parsed.map(|at| DateTime::<Utc>::from(at).with_timezone(&now.timezone()));
        if let Some(local) = local
            && local >= now
            && self.weekday.is_none_or(|day| day == local.weekday())
            && self.time.is_none_or(|time| time == local.time())
            && (self.rule != Recurrence::Weekdays || local.weekday().number_from_monday() <= 5)
        {
            return parsed;
        }
        first_due(
            self.rule,
            self.weekday,
            self.time.or(local.map(|at| at.time())).unwrap_or(MORNING),
            now,
        )
    }

    pub(super) fn times(
        &self,
        due: Option<Timestamp>,
        reminder: Option<Timestamp>,
        now: DateTime<Tz>,
    ) -> (Option<Timestamp>, Option<Timestamp>) {
        let scheduled = self.due(due.or(reminder), now);
        let reminder = match (due, reminder) {
            (Some(old), Some(reminder)) => scheduled.and_then(|at| {
                at.checked_add(DateTime::<Utc>::from(reminder) - DateTime::<Utc>::from(old))
            }),
            (_, Some(_)) => scheduled,
            (_, None) if self.time.is_some() => scheduled,
            _ => None,
        };
        (scheduled, reminder)
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    #[test]
    fn explicit_phrases_use_local_time_and_whole_words() {
        let now = "2026-03-06T18:00:00Z"
            .parse::<DateTime<Utc>>()
            .expect("Friday")
            .with_timezone(&chrono_tz::America::Los_Angeles);
        for (text, rule, due) in [
            (
                "Water EVERY Monday.",
                Recurrence::Weekly,
                "2026-03-09T16:00:00Z",
            ),
            (
                "Every Saturday at 4:30 pm, shop",
                Recurrence::Weekly,
                "2026-03-08T00:30:00Z",
            ),
            (
                "Call weekdays at 8am",
                Recurrence::Weekdays,
                "2026-03-09T15:00:00Z",
            ),
            ("Water daily.", Recurrence::Daily, "2026-03-07T17:00:00Z"),
        ] {
            let phrase = Phrase::find(text).expect("known cadence");
            assert_eq!(phrase.rule, rule, "{text}");
            assert_eq!(
                phrase.due(None, now),
                Some(due.parse().expect("valid time")),
                "{text}"
            );
        }
        for text in [
            "review Daily Mail",
            "biweekly",
            "everyday shopping",
            "every other Monday",
            "every monthlong trip",
        ] {
            assert!(Phrase::find(text).is_none(), "{text}");
        }
    }
}
