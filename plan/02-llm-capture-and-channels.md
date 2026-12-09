# Plan 02: LLM Capture & Multi-Channel Ingestion

## Goal

Implement `POST /api/capture` to turn freehand text into one or more structured tasks using an OpenAI-compatible LLM API, plus optional webhook adapters for Telegram and Email forwarding.

## Prerequisites

- Depends on [Plan 01](./01-server-core-and-db.md).
- Read `/home/dawalton/.copilot/references/rust-guidelines.md` in full before writing Rust code.
- Follow the API contract and env vars in [docs/architecture.md](../docs/architecture.md).

## Scope

### 1. Capture Parser (`crates/api/src/capture/`)

- Define a `CaptureParser` trait so tests can swap in a deterministic mock without calling a live LLM.
- Build an OpenAI-compatible HTTP implementation (`reqwest`) using `LLM_API_BASE`, `LLM_API_KEY`, and `LLM_MODEL` with strict JSON schema / structured output.
- **Prompt context sent to LLM:**
  - Current lists and their sections (fetched from SQLite).
  - Current local date, time, and day of week computed from `request.timezone` (falling back to `DEFAULT_TIMEZONE`).
  - Instructions to:
    - Split multi-item brain dumps into separate items.
    - Pick an existing list and section when clearly matched; otherwise default to `Inbox` with `section_id = null`.
    - Set `due_at` and/or `remind_at` in ISO-8601 with timezone offset (or UTC) only when mentioned or clearly implied; never invent dates.
    - Keep titles short and clean; put extra detail in `notes`.
- **Server-side validation & fallback:**
  - Convert parsed timestamps to UTC ISO-8601.
  - Always store the original `text` in `raw_input`.
  - If the LLM returns an unknown list/section name, fall back safely to `Inbox` (`section_id = null`) rather than failing the capture.
  - If the LLM call fails or times out (e.g., 10s timeout), fall back to inserting a single `Inbox` item with the raw text (or return a clear error if configured—prefer safe `Inbox` fallback with a warning flag in the response so thoughts are never lost).
- Insert all parsed items inside a single SQLite transaction and return `201 { "items": [...] }`.

### 2. Telegram Webhook Adapter (`POST /api/webhooks/telegram`)

- Only active when `TELEGRAM_BOT_TOKEN`, `TELEGRAM_WEBHOOK_SECRET`, and `TELEGRAM_ALLOWED_CHAT_ID` are set.
- Verify `X-Telegram-Bot-Api-Secret-Token` (constant-time) and reject messages from any chat ID other than `TELEGRAM_ALLOWED_CHAT_ID`.
- Handle:
  - Plain text messages → pass through the capture pipeline → reply with a concise summary of created items + inline `Undo` button (callback query deletes those item IDs).
  - Simple commands: `/today` (items due today or overdue), `/inbox` (open Inbox items).
  - Callback query `done:<item_id>` and `undo:<item_ids>` so you can complete or undo right from Telegram.

### 3. Email-to-Task Webhook Adapter (`POST /api/webhooks/email`)

- Only active when `EMAIL_WEBHOOK_SECRET` and `EMAIL_ALLOWED_SENDERS` are set.
- Verify `X-Webhook-Secret` and check that `from` matches an allowlisted sender (protects against leaked addresses and prompt injection).
- Accept `{ "from": "...", "subject": "...", "body": "..." }` (designed to pair with a tiny Cloudflare Email Worker), combine subject + truncated body (e.g., first 2,000 chars), run through capture, and return `201`.

## Acceptance Criteria

- [ ] Unit tests for timezone conversion, unknown list/section fallback to `Inbox`, multi-item splitting, and LLM timeout fallback using a mock `CaptureParser`.
- [ ] Integration tests for `POST /api/capture`, `POST /api/webhooks/telegram` (auth rejection, wrong chat ID rejection, text capture, undo callback), and `POST /api/webhooks/email` (secret + sender allowlist).
- [ ] `cargo test` and `cargo clippy --all-targets -- -D warnings` pass cleanly.
