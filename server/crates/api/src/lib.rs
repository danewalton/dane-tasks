//! The dane-tasks HTTP server: settings, database, and the REST API from
//! `docs/architecture.md`.

pub use app::{AppState, router};
pub use config::Config;

pub mod apns;
pub mod capture;
pub mod config;
pub mod db;
pub mod scheduler;
pub mod shutdown;

mod app;
mod auth;
mod dates;
mod error;
mod extract;
mod recurrence;
mod routes;
mod store;
mod webhooks;
