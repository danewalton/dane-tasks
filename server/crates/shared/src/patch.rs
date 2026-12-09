use serde::ser::Error as _;
use serde::{Deserialize, Deserializer, Serialize, Serializer};

/// A change to a nullable field in a partial update (`PATCH`) request.
///
/// `Option` cannot tell "leave this field alone" apart from "set this field to null", but
/// JSON can:
///
/// | JSON                 | Value              |
/// | :------------------- | :----------------- |
/// | field left out       | `Patch::Unchanged` |
/// | `"field": null`      | `Patch::Clear`     |
/// | `"field": <value>`   | `Patch::Set(value)`|
///
/// Struct fields of this type need
/// `#[serde(default, skip_serializing_if = "Patch::is_unchanged")]`. Serializing
/// `Unchanged` without that skip fails instead of sending `null`, because `null` would
/// clear the field on the server.
#[derive(Clone, Debug, Default, PartialEq, Eq)]
pub enum Patch<T> {
    #[default]
    Unchanged,
    Clear,
    Set(T),
}

impl<T> Patch<T> {
    pub fn is_unchanged(&self) -> bool {
        matches!(self, Self::Unchanged)
    }

    /// Returns the field value after this change is applied to `current`.
    pub fn apply(self, current: Option<T>) -> Option<T> {
        match self {
            Self::Unchanged => current,
            Self::Clear => None,
            Self::Set(value) => Some(value),
        }
    }
}

impl<T> From<Option<T>> for Patch<T> {
    /// `None` clears the field and `Some` sets it.
    fn from(value: Option<T>) -> Self {
        value.map_or(Self::Clear, Self::Set)
    }
}

impl<T: Serialize> Serialize for Patch<T> {
    fn serialize<S: Serializer>(&self, serializer: S) -> Result<S::Ok, S::Error> {
        match self {
            Self::Unchanged => Err(S::Error::custom(
                "Patch::Unchanged must be skipped with `skip_serializing_if`",
            )),
            Self::Clear => serializer.serialize_none(),
            Self::Set(value) => serializer.serialize_some(value),
        }
    }
}

impl<'de, T: Deserialize<'de>> Deserialize<'de> for Patch<T> {
    /// Only runs when the field is present; `#[serde(default)]` covers a missing field.
    fn deserialize<D: Deserializer<'de>>(deserializer: D) -> Result<Self, D::Error> {
        Option::<T>::deserialize(deserializer).map(Self::from)
    }
}

#[cfg(test)]
mod tests {
    use serde::{Deserialize, Serialize};

    use super::Patch;

    #[derive(Debug, Default, PartialEq, Serialize, Deserialize)]
    struct Request {
        #[serde(default, skip_serializing_if = "Patch::is_unchanged")]
        note: Patch<String>,
    }

    #[test]
    fn json_distinguishes_missing_null_and_value() {
        let cases = [
            ("missing", "{}", Patch::Unchanged),
            ("null", r#"{"note":null}"#, Patch::Clear),
            ("value", r#"{"note":"hi"}"#, Patch::Set("hi".to_owned())),
        ];

        for (name, json, expected) in cases {
            let request: Request = serde_json::from_str(json).expect("valid request JSON");
            assert_eq!(request.note, expected, "case {name}: {json}");
            assert_eq!(
                serde_json::to_string(&request).expect("request serializes"),
                json,
                "case {name} should serialize back the same way"
            );
        }
    }

    #[test]
    fn serializing_unchanged_without_skip_fails() {
        #[derive(Serialize)]
        struct MissingSkip {
            note: Patch<String>,
        }

        let result = serde_json::to_string(&MissingSkip {
            note: Patch::Unchanged,
        });

        assert!(result.is_err(), "expected an error, got {result:?}");
    }
}
