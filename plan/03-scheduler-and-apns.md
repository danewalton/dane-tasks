# Plan 03: Notification Scheduler & Apple APNs Push

## Goal

Run a background scheduler inside the Rust server that finds due reminders and sends interactive Apple Push Notifications (APNs) over HTTP/2 using your Apple `.p8` Auth Key—no Firebase or third-party push relay required.

## Prerequisites

- Depends on [Plan 01](./01-server-core-and-db.md).
- Read `/home/dawalton/.copilot/references/rust-guidelines.md` in full before writing Rust code.
- Follow the APNs payload format and env vars in [docs/architecture.md](../docs/architecture.md).

## Scope

### 1. APNs HTTP/2 Client (`crates/api/src/apns/`)

- Define a `PushSender` trait so the scheduler can be tested without hitting Apple's servers.
- Implement `ApnsClient`:
  - Loads the EC P-256 private key from `APNS_KEY_PATH` (`.p8` PEM file).
  - Generates an ES256 JWT (`alg: ES256`, `kid: APNS_KEY_ID`, `iss: APNS_TEAM_ID`, `iat: now`) and caches it for 45 minutes (Apple rejects tokens older than 60 minutes).
  - Sends HTTP/2 `POST` requests (`reqwest` with HTTP/2 enabled) to:
    - `https://api.sandbox.push.apple.com/3/device/{token}` when `environment == "sandbox"`
    - `https://api.push.apple.com/3/device/{token}` when `environment == "production"`
  - Sets headers `authorization: bearer <jwt>`, `apns-topic: <APNS_BUNDLE_ID>`, `apns-push-type: alert`, `apns-priority: 10`.
  - Builds the JSON payload from `docs/architecture.md` with `category: "REMINDER_ACTIONS"`, `interruption-level: "time-sensitive"` (when `priority >= 2` or `remind_at` is set), and `item_id`.
- **Error handling:**
  - `410 Gone` or `400 BadDeviceToken` / `Unregistered` → delete that stale token from `device_tokens`.
  - `429` / `5xx` / network errors → log and leave `notified_at = NULL` so the next tick retries cleanly.

### 2. Background Scheduler (`crates/api/src/scheduler.rs`)

- Runs as a `tokio` task started from `main.rs` and cancelled cleanly via `CancellationToken` on shutdown.
- If `APNS_KEY_PATH` is unset, log that APNs is disabled and skip starting the sender (keeps local dev frictionless).
- Every 30 seconds:
  1. Query open items where `completed_at IS NULL AND notified_at IS NULL AND remind_at IS NOT NULL AND remind_at <= now_utc` (joined with list name for the notification subtitle).
  2. Fetch registered `device_tokens`. If none exist, skip without marking `notified_at` (or log once).
  3. For each due item, send push to registered device tokens.
  4. Mark `notified_at = now_utc` **only after** at least one push succeeds (prevents lost alerts on transient network blips and prevents duplicate alerts across container restarts).
- Add a manual test endpoint `POST /api/devices/test-push` (authenticated with `API_TOKEN`) so you can verify APNs delivery immediately when setting up TestFlight.

## Acceptance Criteria

- [ ] Unit tests for JWT generation/caching window and APNs payload serialization.
- [ ] Scheduler tests (with mock `PushSender`) verifying:
  - Due items are sent once and marked `notified_at`.
  - Transient send failure leaves `notified_at = NULL` and retries on the next tick.
  - `410 Gone` removes the stale token from `device_tokens`.
  - Snoozed items (`notified_at` cleared) fire again at the new `remind_at`.
  - Graceful cancellation stops the loop cleanly.
- [ ] `cargo test` and `cargo clippy --all-targets -- -D warnings` pass cleanly.
