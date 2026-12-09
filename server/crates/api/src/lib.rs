//! The dane-tasks HTTP server: settings, database, and the REST API from
//! `docs/architecture.md`.

pub use app::{AppState, router};
pub use config::Config;

pub mod capture;
pub mod config;
pub mod db;
pub mod shutdown;

mod app;
mod auth;
mod error;
mod extract;
mod routes;
mod store;
mod webhooks;
