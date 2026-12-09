use std::fmt;
use std::str::FromStr;

use chrono::{DateTime, Datelike, SubsecRound, TimeDelta, Utc};
use serde::de::{self, Visitor};
use serde::{Deserialize, Deserializer, Serialize, Serializer};

/// The only form the server writes, for example `2026-12-10T17:00:00Z`.
///
/// Every timestamp in SQLite uses this fixed-width UTC form, so comparing two of them as text
/// in SQL (for example `remind_at <= ?`) gives the same answer as comparing the times.
const FORMAT: &str = "%Y-%m-%dT%H:%M:%SZ";

/// A UTC point in time, rounded down to the whole second.
///
/// It always prints as `YYYY-MM-DDTHH:MM:SSZ`. It parses any RFC 3339 timestamp, such as
/// `2026-12-10T09:00:00-08:00`, and converts it to UTC. The UTC year must be between 0 and
/// 9999 so the printed form keeps its fixed width.
#[derive(Clone, Copy, Debug, PartialEq, Eq, PartialOrd, Ord, Hash)]
pub struct Timestamp(DateTime<Utc>);

impl Timestamp {
    /// Returns the current time, rounded down to the whole second.
    pub fn now() -> Self {
        Self(Utc::now().trunc_subsecs(0))
    }

    /// Returns `self + delta`, or `None` if the result falls outside years 0 to 9999.
    pub fn checked_add(self, delta: TimeDelta) -> Option<Self> {
        self.0
            .checked_add_signed(delta)
            .and_then(|time| Self::try_from(time).ok())
    }

    /// Returns `self - delta`, or `None` if the result falls outside years 0 to 9999.
    pub fn checked_sub(self, delta: TimeDelta) -> Option<Self> {
        self.0
            .checked_sub_signed(delta)
            .and_then(|time| Self::try_from(time).ok())
    }
}

impl TryFrom<DateTime<Utc>> for Timestamp {
    type Error = TimestampError;

    /// Drops fractions of a second.
    ///
    /// # Errors
    ///
    /// Returns [`TimestampError::OutOfRange`] if the year is not between 0 and 9999.
    fn try_from(time: DateTime<Utc>) -> Result<Self, Self::Error> {
        if (0..=9999).contains(&time.year()) {
            Ok(Self(time.trunc_subsecs(0)))
        } else {
            Err(TimestampError::OutOfRange)
        }
    }
}

impl From<Timestamp> for DateTime<Utc> {
    fn from(timestamp: Timestamp) -> Self {
        timestamp.0
    }
}

impl FromStr for Timestamp {
    type Err = TimestampError;

    fn from_str(text: &str) -> Result<Self, Self::Err> {
        let time = DateTime::parse_from_rfc3339(text).map_err(TimestampError::Parse)?;
        Self::try_from(time.with_timezone(&Utc))
    }
}

impl fmt::Display for Timestamp {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        self.0.format(FORMAT).fmt(f)
    }
}

impl Serialize for Timestamp {
    fn serialize<S: Serializer>(&self, serializer: S) -> Result<S::Ok, S::Error> {
        serializer.collect_str(self)
    }
}

impl<'de> Deserialize<'de> for Timestamp {
    fn deserialize<D: Deserializer<'de>>(deserializer: D) -> Result<Self, D::Error> {
        // A visitor accepts both borrowed and owned strings. Query strings with escapes such
        // as `%2B08:00` only give owned strings, so borrowing `&str` would fail for them.
        struct TimestampVisitor;

        impl Visitor<'_> for TimestampVisitor {
            type Value = Timestamp;

            fn expecting(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
                f.write_str("an RFC 3339 timestamp")
            }

            fn visit_str<E: de::Error>(self, text: &str) -> Result<Timestamp, E> {
                text.parse().map_err(E::custom)
            }
        }

        deserializer.deserialize_str(TimestampVisitor)
    }
}

/// A string or time that cannot become a [`Timestamp`].
#[derive(Debug, thiserror::Error)]
pub enum TimestampError {
    #[error("invalid RFC 3339 timestamp: {0}")]
    Parse(chrono::ParseError),

    #[error("timestamp must be between years 0000 and 9999 in UTC")]
    OutOfRange,
}

#[cfg(feature = "sqlx")]
mod sqlx_impls {
    use sqlx::encode::IsNull;
    use sqlx::error::BoxDynError;
    use sqlx::{Database, Decode, Encode, Type};

    use super::Timestamp;

    // Stored as TEXT in the fixed `YYYY-MM-DDTHH:MM:SSZ` form.
    impl<DB: Database> Type<DB> for Timestamp
    where
        String: Type<DB>,
    {
        fn type_info() -> DB::TypeInfo {
            <String as Type<DB>>::type_info()
        }

        fn compatible(ty: &DB::TypeInfo) -> bool {
            <String as Type<DB>>::compatible(ty)
        }
    }

    impl<'q, DB: Database> Encode<'q, DB> for Timestamp
    where
        String: Encode<'q, DB>,
    {
        fn encode_by_ref(
            &self,
            buf: &mut <DB as Database>::ArgumentBuffer,
        ) -> Result<IsNull, BoxDynError> {
            <String as Encode<'q, DB>>::encode(self.to_string(), buf)
        }
    }

    impl<'r, DB: Database> Decode<'r, DB> for Timestamp
    where
        &'r str: Decode<'r, DB>,
    {
        fn decode(value: <DB as Database>::ValueRef<'r>) -> Result<Self, BoxDynError> {
            Ok(<&str as Decode<'r, DB>>::decode(value)?.parse()?)
        }
    }
}

#[cfg(test)]
mod tests {
    use chrono::TimeDelta;

    use super::{Timestamp, TimestampError};

    fn parse(text: &str) -> Timestamp {
        text.parse()
            .unwrap_or_else(|error| panic!("{text:?} should parse: {error}"))
    }

    #[test]
    fn parses_any_offset_and_prints_utc_seconds() {
        let cases = [
            ("utc", "2026-12-10T17:00:00Z", "2026-12-10T17:00:00Z"),
            (
                "negative offset",
                "2026-12-10T09:00:00-08:00",
                "2026-12-10T17:00:00Z",
            ),
            (
                "positive offset",
                "2026-12-11T02:00:00+09:00",
                "2026-12-10T17:00:00Z",
            ),
            (
                "fraction dropped",
                "2026-12-10T17:00:00.999Z",
                "2026-12-10T17:00:00Z",
            ),
            ("lowercase", "2026-12-10t17:00:00z", "2026-12-10T17:00:00Z"),
        ];

        for (name, input, expected) in cases {
            assert_eq!(parse(input).to_string(), expected, "case {name}: {input}");
        }
    }

    #[test]
    fn rejects_bad_text_and_years_outside_four_digits() {
        let cases = [
            ("no offset", "2026-12-10T17:00:00"),
            ("date only", "2026-12-10"),
            ("utc year 10000", "9999-12-31T23:00:00-05:00"),
            ("utc year -1", "0000-01-01T00:00:00+01:00"),
        ];

        for (name, input) in cases {
            let result = input.parse::<Timestamp>();
            assert!(result.is_err(), "case {name}: {input} parsed as {result:?}");
        }

        assert!(matches!(
            "9999-12-31T23:00:00-05:00".parse::<Timestamp>(),
            Err(TimestampError::OutOfRange)
        ));
    }

    #[test]
    fn checked_math_keeps_fixed_width_years() {
        let late = parse("9999-12-31T23:00:00Z");

        assert_eq!(late.checked_add(TimeDelta::hours(2)), None);
        assert_eq!(
            late.checked_sub(TimeDelta::hours(23)),
            Some(parse("9999-12-31T00:00:00Z"))
        );
    }

    #[test]
    fn json_round_trip_uses_canonical_form() {
        let timestamp: Timestamp =
            serde_json::from_str("\"2026-12-10T09:00:00-08:00\"").expect("valid JSON timestamp");

        assert_eq!(
            serde_json::to_string(&timestamp).expect("timestamp serializes"),
            "\"2026-12-10T17:00:00Z\""
        );
    }
}
