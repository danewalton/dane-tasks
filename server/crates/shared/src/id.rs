use std::fmt;

use serde::{Deserialize, Serialize};

/// Defines a string ID type so list, section, and item IDs cannot be mixed up.
macro_rules! id_type {
    ($(#[$meta:meta])* $name:ident) => {
        $(#[$meta])*
        #[derive(Clone, Debug, PartialEq, Eq, Hash, Serialize, Deserialize)]
        #[serde(transparent)]
        #[cfg_attr(feature = "sqlx", derive(sqlx::Type), sqlx(transparent))]
        pub struct $name(String);

        impl $name {
            pub fn as_str(&self) -> &str {
                &self.0
            }
        }

        impl From<String> for $name {
            fn from(id: String) -> Self {
                Self(id)
            }
        }

        impl fmt::Display for $name {
            fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
                f.write_str(&self.0)
            }
        }
    };
}

id_type!(
    /// ID of a list. The server creates these as ULID strings.
    ListId
);

id_type!(
    /// ID of a section. The server creates these as ULID strings.
    SectionId
);

id_type!(
    /// ID of an item. The server creates these as ULID strings.
    ItemId
);

id_type!(
    /// ID of a list folder. The server creates these as ULID strings.
    FolderId
);

id_type!(
    /// ID of a subtask. The server creates these as ULID strings.
    SubtaskId
);
