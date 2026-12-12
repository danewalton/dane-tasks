//! HTTP routes, grouped by how they are authenticated.
//!
//! To add an endpoint, add a module with a `routes()` function and merge it into the right
//! group below.

use axum::Router;

use crate::AppState;

mod app;
mod calendar;
mod capture;
mod devices;
mod folders;
mod health;
mod imports;
mod items;
mod lists;
mod quick_add;
mod sections;
mod state;
mod subtasks;

/// Routes that need no authentication.
pub(crate) fn public() -> Router<AppState> {
    health::routes()
        .merge(calendar::routes())
        .merge(quick_add::routes())
        .merge(app::routes())
}

/// Webhook routes under `/api/webhooks/*`.
///
/// They skip the bearer token check because each one checks its own secret header instead.
pub(crate) fn webhooks() -> Router<AppState> {
    crate::webhooks::routes()
}

/// Routes that need `Authorization: Bearer <API_TOKEN>`.
pub(crate) fn protected() -> Router<AppState> {
    Router::new()
        .merge(state::routes())
        .merge(folders::routes())
        .merge(lists::routes())
        .merge(sections::routes())
        .merge(items::routes())
        .merge(subtasks::routes())
        .merge(imports::routes())
        .merge(devices::routes())
        .merge(capture::routes())
}
