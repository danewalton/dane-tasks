use chrono::{DateTime, NaiveDate, NaiveTime, TimeZone as _, Utc};
use chrono_tz::Tz;

use dane_tasks_shared::Timestamp;

/// The first moment of tomorrow in `timezone`, including daylight-saving changes.
pub(crate) fn start_of_tomorrow(now: DateTime<Utc>, timezone: Tz) -> Timestamp {
    now.with_timezone(&timezone)
        .date_naive()
        .succ_opt()
        .and_then(|date| start_of_day(date, timezone))
        .unwrap_or_else(Timestamp::now)
}

/// Midnight, or the first available local minute when the clocks skip midnight.
pub(crate) fn start_of_day(date: NaiveDate, timezone: Tz) -> Option<Timestamp> {
    let midnight = date.and_time(NaiveTime::MIN);
    (0..=24 * 60).find_map(|minutes| {
        let local = midnight.checked_add_signed(chrono::TimeDelta::minutes(minutes))?;
        let start = timezone.from_local_datetime(&local).earliest()?;
        Timestamp::try_from(start.with_timezone(&Utc)).ok()
    })
}
