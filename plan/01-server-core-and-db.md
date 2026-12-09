# Plan 01: Server Core & SQLite Database

## Goal

Scaffold the Rust workspace under `server/`, implement the SQLite storage layer with migrations, bearer-token authentication, and the core REST API defined in [docs/architecture.md](../docs/architecture.md).

## Prerequisites

- Read `/home/dawalton/.copilot/references/rust-guidelines.md` in full before writing Rust code.
- Use the `/workspace/build/cargo/...` target/tmp env setup from [plan/README.md](./README.md).

## Proposed Layout

```text
server/
├── Cargo.toml                  # Workspace: crates/shared, crates/api, crates/cli (placeholder or added in 04)
└── crates/
    ├── shared/                 # Request/response DTOs, error shapes, domain types
    └── api/
        ├── migrations/         # sqlx SQLite migrations
        └── src/
            ├── main.rs         # Config, DB init, graceful shutdown
            ├── config.rs       # Env var loading + validation
            ├── auth.rs         # Constant-time Bearer token middleware
            ├── db.rs           # Pool setup (WAL, foreign_keys, busy_timeout) + Inbox seed
            ├── error.rs        # Uniform JSON error mapping
            └── routes/
                ├── health.rs
                ├── state.rs
                ├── lists.rs
                ├── sections.rs
                ├── items.rs
                └── devices.rs
```

## Requirements

1. **Workspace & Crates:**
   - Use `axum`, `tokio`, `sqlx` (SQLite, runtime migrations via `sqlx::migrate!`), `serde`, `ulid`, `chrono`, `tracing`, `tracing-subscriber`, `tower-http`.
   - Put API request/response structs in `crates/shared` so `crates/cli` (Plan 04) can reuse them directly.
2. **SQLite Initialization:**
   - Enable `journal_mode = WAL`, `foreign_keys = ON`, `synchronous = NORMAL`, and `busy_timeout = 5000`.
   - Run migrations automatically on startup.
   - Seed a default `Inbox` list (`sort_order = 0`) if no `Inbox` list exists.
3. **Auth Middleware:**
   - Protect `/api/*` with `Authorization: Bearer <API_TOKEN>` using constant-time comparison.
   - Leave `/healthz` unauthenticated.
   - Leave room for webhook routes (`/api/webhooks/*`) to use their own secret verification in Plan 02.
4. **Endpoints (match `docs/architecture.md`):**
   - `GET /healthz`
   - `GET /api/state` (all lists, sections, open items + completed items since `include_completed_since` or last 24h, plus `server_time`).
   - `POST /api/lists`, `PATCH /api/lists/:id`, `DELETE /api/lists/:id` (reject deleting `Inbox` with `400`).
   - `POST /api/sections`, `PATCH /api/sections/:id`, `DELETE /api/sections/:id`.
   - `POST /api/items`, `PATCH /api/items/:id`, `DELETE /api/items/:id`.
   - `POST /api/items/:id/complete` and `POST /api/items/:id/snooze`.
   - `POST /api/devices` (upsert token + environment + `updated_at`) and `DELETE /api/devices/:token`.
5. **Important Edge Cases:**
   - On `PATCH /api/items/:id`, distinguish "field omitted" vs. "explicit `null`" (for clearing `section_id`, `due_at`, `remind_at`, `completed_at`).
   - When `remind_at` changes via `PATCH` or `/snooze`, clear `notified_at = NULL`.
   - Validate that `section_id`, when provided, belongs to the item's `list_id`; return `400` if mismatched.
   - Support graceful shutdown on `SIGINT`/`SIGTERM`.

## Out of Scope

- LLM capture endpoint (`POST /api/capture`) and webhooks (Plan 02).
- Background APNs scheduler (Plan 03).
- CLI binary (Plan 04).

## Acceptance Criteria

- [ ] `cargo test` passes with integration tests covering auth rejection, `Inbox` seed & delete protection, list/section/item CRUD, section-list mismatch validation, `remind_at` clearing `notified_at`, `/complete`, `/snooze`, `/api/state`, and device token upsert/delete.
- [ ] `cargo clippy --all-targets -- -D warnings` passes cleanly.
- [ ] Server starts against a fresh SQLite file, runs migrations, and responds to `GET /healthz`.
