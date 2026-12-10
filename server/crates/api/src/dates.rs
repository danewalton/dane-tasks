use chrono::{DateTime, Days, NaiveTime, TimeZone as _, Utc};
use chrono_tz::Tz;

use dane_tasks_shared::Timestamp;

/// The first moment of tomorrow in `timezone`, including daylight-saving changes.
pub(crate) fn start_of_tomorrow(now: DateTime<Utc>, timezone: Tz) -> Timestamp {
    let tomorrow = now
        .with_timezone(&timezone)
        .date_naive()
        .checked_add_days(Days::new(1))
        .map(|date| date.and_time(NaiveTime::MIN));
    // Some zones skip midnight, so use the next hour when necessary.
    let start = tomorrow.and_then(|midnight| {
        timezone
            .from_local_datetime(&midnight)
            .earliest()
            .or_else(|| {
                timezone
                    .from_local_datetime(&(midnight + chrono::TimeDelta::hours(1)))
                    .earliest()
            })
    });

    start
        .and_then(|start| Timestamp::try_from(start.with_timezone(&Utc)).ok())
        .unwrap_or_else(Timestamp::now)
}
