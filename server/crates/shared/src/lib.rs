//! Request and response types for the dane-tasks HTTP API.
//!
//! The server, the CLI, and tests all use these types, so every side agrees on the JSON
//! format described in `docs/architecture.md`. The server enables the `sqlx` feature so it
//! can read and write the same types in SQLite.

pub use capture::{CapturePreviewItem, CapturePreviewResponse, CaptureRequest, CaptureResponse};
pub use device::{Environment, RegisterDeviceRequest, TestPushResponse};
pub use error::{ErrorBody, ErrorCode, ErrorDetail};
pub use folder::{CreateFolderRequest, Folder, UpdateFolderRequest};
pub use health::{HealthResponse, VersionResponse};
pub use id::{FolderId, ItemId, ListId, SectionId, SubtaskId};
pub use import::{
    ImportRemindersRequest, ImportRemindersResponse, ImportedReminder, MAX_REMINDERS_PER_IMPORT,
};
pub use item::{
    CreateItemRequest, InvalidPriority, Item, Priority, Recurrence, SearchItemsQuery,
    SearchItemsResponse, SnoozeRequest, UpdateItemRequest,
};
pub use list::{CreateListRequest, INBOX_LIST_NAME, List, UpdateListRequest};
pub use patch::Patch;
pub use section::{CreateSectionRequest, Section, UpdateSectionRequest};
pub use state::{StateQuery, StateResponse};
pub use subtask::{CreateSubtaskRequest, Subtask, UpdateSubtaskRequest};
pub use timestamp::{Timestamp, TimestampError};

mod capture;
mod device;
mod error;
mod folder;
mod health;
mod id;
mod import;
mod item;
mod list;
mod patch;
mod section;
mod state;
mod subtask;
mod timestamp;
