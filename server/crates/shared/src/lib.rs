//! Request and response types for the dane-tasks HTTP API.
//!
//! The server, the CLI, and tests all use these types, so every side agrees on the JSON
//! format described in `docs/architecture.md`. The server enables the `sqlx` feature so it
//! can read and write the same types in SQLite.

pub use capture::{CaptureRequest, CaptureResponse};
pub use device::{Environment, RegisterDeviceRequest, TestPushResponse};
pub use error::{ErrorBody, ErrorCode, ErrorDetail};
pub use health::HealthResponse;
pub use id::{ItemId, ListId, SectionId};
pub use item::{
    CreateItemRequest, InvalidPriority, Item, Priority, SearchItemsQuery, SearchItemsResponse,
    SnoozeRequest, UpdateItemRequest,
};
pub use list::{CreateListRequest, INBOX_LIST_NAME, List, UpdateListRequest};
pub use patch::Patch;
pub use section::{CreateSectionRequest, Section, UpdateSectionRequest};
pub use state::{StateQuery, StateResponse};
pub use timestamp::{Timestamp, TimestampError};

mod capture;
mod device;
mod error;
mod health;
mod id;
mod item;
mod list;
mod patch;
mod section;
mod state;
mod timestamp;
