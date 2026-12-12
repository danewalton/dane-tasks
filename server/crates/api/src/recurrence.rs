use chrono::{
    DateTime, Datelike as _, Days, Months, NaiveDate, NaiveDateTime, NaiveTime, TimeDelta,
    TimeZone as _, Utc, Weekday,
};
use chrono_tz::Tz;
use dane_tasks_shared::{Recurrence, Timestamp};

pub(crate) const MORNING: NaiveTime = NaiveTime::from_hms_opt(9, 0, 0).expect("09:00");

/// Pick an initial due date for a rule with no explicit start date.
pub(crate) fn first_due(
    rule: Recurrence,
    weekday: Option<Weekday>,
    time: NaiveTime,
    now: DateTime<Tz>,
) -> Option<Timestamp> {
    let mut date = now.date_naive();
    loop {
        let matches = weekday.is_none_or(|day| day == date.weekday())
            && (rule != Recurrence::Weekdays || date.weekday().number_from_monday() <= 5);
        if matches {
            let at = resolve(date.and_time(time), now.timezone())?;
            if DateTime::<Utc>::from(at) >= now.to_utc() {
                return Some(at);
            }
        }
        date = date.succ_opt()?;
    }
}

/// Jump straight to the cutoff date, rather than replaying missed occurrences.
pub(crate) fn next_due(
    rule: Recurrence,
    timezone: Tz,
    anchor: Timestamp,
    after: Timestamp,
) -> Option<Timestamp> {
    let anchor = DateTime::<Utc>::from(anchor).with_timezone(&timezone);
    let mut date = DateTime::<Utc>::from(after)
        .with_timezone(&timezone)
        .date_naive();
    loop {
        let candidate = match rule {
            Recurrence::Daily => date,
            Recurrence::Weekdays => date.checked_add_days(Days::new(match date.weekday() {
                Weekday::Sat => 2,
                Weekday::Sun => 1,
                _ => 0,
            }))?,
            Recurrence::Weekly => {
                let days = (7 + anchor.weekday().num_days_from_monday()
                    - date.weekday().num_days_from_monday())
                    % 7;
                date.checked_add_days(Days::new(days.into()))?
            }
            Recurrence::Monthly => {
                let first = date.with_day(1)?;
                let this_month = month_day(first, anchor.day())?;
                if this_month >= date {
                    this_month
                } else {
                    month_day(first.checked_add_months(Months::new(1))?, anchor.day())?
                }
            }
        };
        let at = resolve(candidate.and_time(anchor.time()), timezone)?;
        if at > after {
            return Some(at);
        }
        date = candidate.succ_opt()?;
    }
}

fn month_day(first: NaiveDate, day: u32) -> Option<NaiveDate> {
    first
        .with_day(day)
        .or_else(|| first.checked_add_months(Months::new(1))?.pred_opt())
}

/// On a fold take the first instant. On a gap use the next valid local minute.
fn resolve(mut local: NaiveDateTime, timezone: Tz) -> Option<Timestamp> {
    loop {
        if let Some(at) = timezone.from_local_datetime(&local).earliest() {
            return at.to_utc().try_into().ok();
        }
        local = local.checked_add_signed(TimeDelta::minutes(1))?;
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    #[test]
    fn next_slot_preserves_local_cadence_skips_missed_slots_and_clamps_only_short_months() {
        use Recurrence::{Daily, Monthly, Weekdays, Weekly};
        for (rule, anchor, after, expected) in [
            // 02:30 doesn't exist on March 8. March 9 returns to the original clock.
            (
                Daily,
                "2026-03-07T10:30:00Z",
                "2026-03-07T10:30:00Z",
                "2026-03-08T10:00:00Z",
            ),
            (
                Daily,
                "2026-03-07T10:30:00Z",
                "2026-03-08T10:00:00Z",
                "2026-03-09T09:30:00Z",
            ),
            // At the fold, don't create both versions of 01:30.
            (
                Daily,
                "2026-10-31T08:30:00Z",
                "2026-10-31T08:30:00Z",
                "2026-11-01T08:30:00Z",
            ),
            (
                Daily,
                "2026-10-31T08:30:00Z",
                "2026-11-01T08:30:00Z",
                "2026-11-02T09:30:00Z",
            ),
            (
                Weekdays,
                "2026-03-06T17:00:00Z",
                "2026-03-06T17:00:00Z",
                "2026-03-09T16:00:00Z",
            ),
            (
                Weekly,
                "2020-03-02T17:00:00Z",
                "2026-03-15T21:30:00Z",
                "2026-03-16T16:00:00Z",
            ),
            (
                Monthly,
                "2024-01-31T17:00:00Z",
                "2024-01-31T17:00:00Z",
                "2024-02-29T17:00:00Z",
            ),
            (
                Monthly,
                "2024-01-31T17:00:00Z",
                "2024-02-29T17:00:00Z",
                "2024-03-31T16:00:00Z",
            ),
            (
                Monthly,
                "2024-01-31T17:00:00Z",
                "2027-02-14T01:00:00Z",
                "2027-02-28T17:00:00Z",
            ),
        ] {
            let at = |s: &str| s.parse().expect("valid timestamp");
            assert_eq!(
                next_due(rule, chrono_tz::America::Los_Angeles, at(anchor), at(after)),
                Some(at(expected)),
                "{rule} after {after}"
            );
        }
    }
}
