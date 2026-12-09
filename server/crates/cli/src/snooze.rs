//! Parses `rem snooze` durations such as `30m`, `2h`, `1d`, and `tomorrow`.

use std::str::FromStr;

use chrono::{DateTime, NaiveTime, TimeDelta, TimeZone as _, Utc};
use chrono_tz::Tz;

use dane_tasks_shared::{SnoozeRequest, Timestamp};

/// Local time `tomorrow` snoozes to. Matches the iOS `SNOOZE_TOMORROW` action.
const TOMORROW_AT: NaiveTime = match NaiveTime::from_hms_opt(9, 0, 0) {
    Some(time) => time,
    None => panic!("09:00:00 is a valid time"),
};

/// How long to snooze an item.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub(crate) enum Snooze {
    /// Remind again this many minutes from now. Always greater than 0.
    Minutes(u32),

    /// Remind again tomorrow at 09:00 in the configured time zone.
    TomorrowMorning,
}

impl FromStr for Snooze {
    type Err = SnoozeError;

    fn from_str(text: &str) -> Result<Self, Self::Err> {
        let text = text.trim().to_ascii_lowercase();
        if text == "tomorrow" {
            return Ok(Self::TomorrowMorning);
        }

        let invalid = || SnoozeError::Invalid {
            input: text.clone(),
        };
        let unit_minutes = match text.chars().last() {
            Some('m') => 1,
            Some('h') => 60,
            Some('d') => 24 * 60,
            _ => return Err(invalid()),
        };
        let count: u32 = text[..text.len() - 1].parse().map_err(|_| invalid())?;
        let minutes = count.checked_mul(unit_minutes).ok_or_else(invalid)?;
        if minutes == 0 {
            return Err(invalid());
        }

        Ok(Self::Minutes(minutes))
    }
}

impl Snooze {
    /// Builds the `POST /api/items/:id/snooze` body.
    ///
    /// # Errors
    ///
    /// Returns [`SnoozeError::NoLocalTime`] if 09:00 tomorrow does not exist in `timezone`.
    pub(crate) fn to_request(
        self,
        now: DateTime<Utc>,
        timezone: Tz,
    ) -> Result<SnoozeRequest, SnoozeError> {
        match self {
            Self::Minutes(minutes) => Ok(SnoozeRequest {
                minutes: Some(minutes),
                until: None,
            }),
            Self::TomorrowMorning => {
                let tomorrow = now.with_timezone(&timezone).date_naive() + TimeDelta::days(1);
                let until = timezone
                    .from_local_datetime(&tomorrow.and_time(TOMORROW_AT))
                    .earliest()
                    .and_then(|time| Timestamp::try_from(time.with_timezone(&Utc)).ok())
                    .ok_or(SnoozeError::NoLocalTime)?;

                Ok(SnoozeRequest {
                    minutes: None,
                    until: Some(until),
                })
            }
        }
    }
}

#[derive(Debug, thiserror::Error)]
pub(crate) enum SnoozeError {
    #[error(
        "{input:?} is not a duration: use a number with m, h, or d (30m, 2h, 1d), or `tomorrow`"
    )]
    Invalid { input: String },

    #[error("09:00 tomorrow does not exist in the configured time zone")]
    NoLocalTime,
}

#[cfg(test)]
mod tests {
    use chrono::{DateTime, Utc};

    use super::{Snooze, SnoozeError};

    #[test]
    fn durations_parse_to_minutes() {
        for (input, minutes) in [("30m", 30), ("2h", 120), ("1d", 1440), (" 90M ", 90)] {
            let snooze: Snooze = input
                .parse()
                .unwrap_or_else(|error| panic!("{input:?} should parse: {error}"));
            assert_eq!(snooze, Snooze::Minutes(minutes), "input {input:?}");
        }
    }

    #[test]
    fn invalid_durations_are_rejected() {
        for input in [
            "",
            "m",
            "0m",
            "-5m",
            "1.5h",
            "2w",
            "soon",
            "99999999d",
            "h2",
        ] {
            let result = input.parse::<Snooze>();
            assert!(
                matches!(result, Err(SnoozeError::Invalid { .. })),
                "{input:?} gave {result:?}"
            );
        }
    }

    #[test]
    fn tomorrow_is_nine_am_local_time() {
        let snooze: Snooze = "Tomorrow".parse().expect("tomorrow parses");
        let at = |text: &str| text.parse::<DateTime<Utc>>().expect("valid time");

        // 23:30 in Los Angeles is already the next day in UTC; "tomorrow" must still mean
        // the next local day.
        let request = snooze
            .to_request(at("2026-12-10T07:30:00Z"), chrono_tz::America::Los_Angeles)
            .expect("09:00 exists");
        assert_eq!(request.minutes, None);
        assert_eq!(
            request.until.map(|until| until.to_string()),
            Some("2026-12-10T17:00:00Z".to_owned())
        );

        let request = snooze
            .to_request(at("2026-12-10T07:30:00Z"), chrono_tz::Asia::Tokyo)
            .expect("09:00 exists");
        assert_eq!(
            request.until.map(|until| until.to_string()),
            Some("2026-12-11T00:00:00Z".to_owned())
        );
    }
}
