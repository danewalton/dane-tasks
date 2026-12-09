# Plan 04: CLI & Quick-Capture Helpers

## Goal

Build a fast, zero-friction command-line client (`rem`) for work and personal computers that talks to the Synology server, plus a lightweight browser quick-add option that avoids leaking tokens in `GET` URLs.

## Prerequisites

- Depends on [Plan 01](./01-server-core-and-db.md) (`crates/shared` types and REST API).
- Full natural-language capture requires [Plan 02](./02-llm-capture-and-channels.md).
- Read `/home/dawalton/.copilot/references/rust-guidelines.md` in full before writing Rust code.

## Scope

### 1. Rust CLI (`server/crates/cli/`)

- Binary name: `rem` (published inside the same Cargo workspace in `server/crates/cli`).
- Config loaded from `~/.config/dane-tasks/config.toml` (with env var overrides `DANE_TASKS_URL`, `DANE_TASKS_TOKEN`, `DANE_TASKS_TZ`):
  ```toml
  url = "https://tasks.yourdomain.com"
  token = "..."
  timezone = "America/Los_Angeles"
  ```
- **Commands:**
  - `rem <freehand text...>` (default shorthand, or `rem add <text>`) → calls `POST /api/capture`, prints a clean 1-line confirmation per created item with its short ID prefix, list/section, and due/remind time, and saves the last-captured IDs locally for `rem undo`.
  - `rem undo` → deletes the item IDs from the most recent `rem` capture.
  - `rem today` → fetches `GET /api/state`, prints overdue + due-today items grouped cleanly.
  - `rem inbox` → prints open items in `Inbox`.
  - `rem ls [list]` → prints all lists (with open counts) or all sections + items in a specific list.
  - `rem done <id-prefix>` → resolves unique prefix from current state and calls `POST /api/items/:id/complete`.
  - `rem snooze <id-prefix> <duration>` (e.g., `1h`, `30m`, `tomorrow`) → calls `POST /api/items/:id/snooze`.
  - `rem init` → interactive setup writing `~/.config/dane-tasks/config.toml` with `0600` permissions and verifying `/healthz` + `/api/state`.

### 2. Optional Tiny Browser Quick-Add Page (Served by `crates/api` or documented in `docs/`)

- If you want browser address-bar capture on a work PC without installing anything:
  - Serve a minimal static HTML page at `/quick-add` (behind Cloudflare Access, no token in URL).
  - Accepts `?q=...` to prefill the input box, then submits via `POST /api/capture` on Enter (never mutates state on `GET`, preventing browser prefetch duplicates).

## Acceptance Criteria

- [ ] `rem` builds cleanly and shares DTOs from `crates/shared`.
- [ ] Unit tests for config loading, duration parsing (`30m`, `2h`, `tomorrow`), ID prefix matching (exact, unique prefix, ambiguous prefix error), and output formatting.
- [ ] `cargo test` and `cargo clippy --all-targets -- -D warnings` pass cleanly.
