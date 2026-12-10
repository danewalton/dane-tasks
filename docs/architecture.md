# Architecture & Shared Contract

All components build against the schema, HTTP API, and APNs payloads defined here. Keep changes to this contract in sync across server, CLI, and iOS.

## 1. Core Design Decisions

- **Single source of truth:** SQLite (WAL mode) on the Synology NAS.
- **No Apple Reminders sync:** The iOS app talks directly to this server and caches the latest state locally for fast launch.
- **Separate `due_at` and `remind_at`:** `due_at` is when a task is due; `remind_at` is when APNs should ping you. Both are stored as UTC ISO-8601 (`YYYY-MM-DDTHH:MM:SSZ`).
- **Keep `raw_input`:** Every LLM-parsed item stores the original text so a bad parse never loses what you typed.
- **Single-user auth:** One long random bearer token (`Authorization: Bearer <API_TOKEN>`) over HTTPS via Cloudflare Tunnel.

## 2. SQLite Schema

```sql
PRAGMA journal_mode = WAL;
PRAGMA foreign_keys = ON;

CREATE TABLE lists (
  id          TEXT PRIMARY KEY,              -- ULID
  name        TEXT NOT NULL UNIQUE,
  color       TEXT,                          -- optional hex or semantic name
  icon        TEXT,                          -- optional SF Symbol name
  sort_order  INTEGER NOT NULL DEFAULT 0,
  created_at  TEXT NOT NULL
);

CREATE TABLE sections (
  id          TEXT PRIMARY KEY,              -- ULID
  list_id     TEXT NOT NULL REFERENCES lists(id) ON DELETE CASCADE,
  name        TEXT NOT NULL,
  sort_order  INTEGER NOT NULL DEFAULT 0,
  created_at  TEXT NOT NULL,
  UNIQUE(list_id, name)
);

CREATE TABLE items (
  id           TEXT PRIMARY KEY,             -- ULID
  list_id      TEXT NOT NULL REFERENCES lists(id) ON DELETE CASCADE,
  section_id   TEXT REFERENCES sections(id) ON DELETE SET NULL,
  title        TEXT NOT NULL,
  notes        TEXT NOT NULL DEFAULT '',
  raw_input    TEXT,
  due_at       TEXT,                         -- UTC ISO-8601
  remind_at    TEXT,                         -- UTC ISO-8601
  priority     INTEGER NOT NULL DEFAULT 0,   -- 0=none, 1=low, 2=med, 3=high
  sort_order   INTEGER NOT NULL DEFAULT 0,
  completed_at TEXT,                         -- NULL when open
  notified_at  TEXT,                         -- set when APNs push succeeds
  created_at   TEXT NOT NULL,
  updated_at   TEXT NOT NULL
);

CREATE TABLE device_tokens (
  token        TEXT PRIMARY KEY,
  environment  TEXT NOT NULL CHECK (environment IN ('sandbox', 'production')),
  updated_at   TEXT NOT NULL
);

CREATE INDEX idx_items_list_section ON items(list_id, section_id, sort_order);
CREATE INDEX idx_items_due_notify ON items(remind_at)
  WHERE completed_at IS NULL AND notified_at IS NULL AND remind_at IS NOT NULL;
```

Default seeded list on first boot: `Inbox` (`sort_order = 0`).

The server sets `journal_mode = WAL`, `foreign_keys = ON`, `synchronous = NORMAL`, and `busy_timeout = 5000` on every connection, so the migration files leave out the `PRAGMA` lines. Every timestamp column holds UTC text in exactly the form `YYYY-MM-DDTHH:MM:SSZ`, so comparing two timestamps as text in SQL (for example `remind_at <= ?`) gives time order.

## 3. HTTP API Contract

All `/api/*` routes require `Authorization: Bearer <API_TOKEN>` (except webhook routes, which verify their own webhook secret). `/healthz`, `/quick-add`, and `/app` are unauthenticated.

### JSON Conventions

- List, section, and item objects use the same `snake_case` field names as their table columns in section 2. Nullable columns are sent as `null`, not left out.
- Timestamps in responses are UTC strings in the form `YYYY-MM-DDTHH:MM:SSZ`. Requests may send any RFC 3339 timestamp (for example `2026-12-10T09:00:00-08:00`); the server converts it to UTC before storing it.
- Create, update, `/complete`, and `/snooze` endpoints return the full object that was created or changed.
- In a `PATCH` body, a field that is left out keeps its value. For nullable fields, `null` clears the value.
- Names and titles are trimmed and must not be empty. `priority` must be `0` to `3`.
- In a query string, `+` means a space. Send timestamps in the `Z` form, or encode `+` as `%2B`.

### Error Response Format

```json
{
  "error": {
    "code": "not_found",
    "message": "Item not found"
  }
}
```

| Code | Status | When |
| :--- | :--- | :--- |
| `invalid_request` | `400` (`405` for an unsupported method) | Bad JSON, a missing or invalid field, or a broken rule such as deleting the `Inbox` |
| `unauthorized` | `401` | Missing or wrong bearer token |
| `not_found` | `404` | Unknown route, or an unknown id in the path or body |
| `conflict` | `409` | Duplicate list name, or duplicate section name in one list |
| `internal` | `500` | Server error. Details are logged, not returned |
| `apns_disabled` | `503` | `POST /api/devices/test-push` when APNs is not configured |

### Health

- `GET /healthz` → `200 { "status": "ok" }`

### Quick-Add Page

- `GET /quick-add` → `200` static HTML page (optional `?q=<text>` prefills the box). It is unauthenticated and holds no secrets; it is meant to sit behind Cloudflare Access. The page asks for the API token once, keeps it in the browser's `localStorage`, and only sends `POST /api/capture` with `source: "web"` when you press Enter, so loading or prefetching it never changes data.

### Browser App

- `GET /app` → `200` static HTML page for viewing and managing tasks: capture, Inbox/Today/list views, complete, snooze, edit, move, and delete items, and create, rename, and delete lists and sections. Like `/quick-add`, it is unauthenticated, holds no secrets, uses the same `localStorage` token, and only calls the `/api/*` routes above. Loading it never changes data.
- List views use saved `sort_order` within each section, with open tasks before completed tasks. Today stays sorted by due time (or reminder time when no due time is set). Equal ranks use creation time, then id. Reordering assigns negative ranks so newly created tasks, whose default rank is zero, follow manually arranged tasks.
- Browser drag-and-drop and non-drag move controls use the existing item/list PATCH endpoints. Tasks can move between sections or onto sidebar lists; sidebar drops explicitly clear `section_id`. Neither moving nor reordering changes completion, due times, or reminders. Custom lists can be reordered; Inbox and Today remain pinned in browser navigation. There are no additional workflow statuses or board columns.
- Multi-object order saves send changed fields in sequential PATCH requests, not one transaction. The browser prevents overlapping edits while saving and reloads state after success or failure. A failure can leave earlier PATCH requests saved; the page reports this rather than claiming rollback. If state cannot be reloaded, writes stay blocked until a successful refresh.

### Full State Snapshot (iOS Launch / Refresh)

- `GET /api/state`
  - Optional query: `?include_completed_since=<ISO-8601>` (defaults to last 24h of completed items plus all open items).
  - Response `200`:
    ```json
    {
      "lists": [],
      "sections": [],
      "items": [],
      "server_time": "2026-12-09T20:00:00Z"
    }
    ```

### Natural-Language Capture

- `POST /api/capture`
  - Request:
    ```json
    {
      "text": "groceries: milk, eggs; also remind me thu 2pm to call dentist",
      "timezone": "America/Los_Angeles",
      "source": "cli"
    }
    ```
  - Response `201`:
    ```json
    {
      "items": [
        { "id": "...", "list_id": "...", "section_id": null, "title": "Milk", "raw_input": "..." }
      ]
    }
    ```
  - Each entry in `items` is a full item object (the example above is shortened).
  - If the LLM call fails, the server still saves the text as one `Inbox` item and adds an optional `"warning": "<short reason>"` field to the response. The field is left out when parsing succeeds.
  - Blank `text` returns `400`. An unknown or missing `timezone` falls back to `DEFAULT_TIMEZONE`.
  - Every item stores the original `text` in `raw_input`. An unknown list name puts the item in `Inbox` with no section. A known list with an unknown section keeps the list with `section_id = null`.

### Lists & Sections

- `POST /api/lists` — `{ name, color?, icon?, sort_order? }` → `201`
- `PATCH /api/lists/:id` — partial update of `name`, `color`, `icon`, `sort_order` → `200`. Renaming `Inbox` returns `400`, because capture finds it by name.
- `DELETE /api/lists/:id` — deletes list (cannot delete `Inbox`, returns `400`) → `204`
- `POST /api/sections` — `{ list_id, name, sort_order? }` → `201`
- `PATCH /api/sections/:id` — partial update of `name`, `sort_order` → `200`
- `DELETE /api/sections/:id` — deletes section (items stay in list with `section_id = NULL`) → `204`
- List names are unique, and section names are unique within a list. A duplicate returns `409`.

### Items

- `GET /api/items?q=<text>` — search all lists → `200 { "items": [...] }`, with full item objects.
  - Requires the same bearer token as other item routes. Missing or blank `q` returns the standard `400 invalid_request` error.
  - Trims the query and matches it as one literal substring in either title or notes. ASCII letters ignore case; other characters match exactly. `%`, `_`, quotes, and backslashes have no special meaning. Clients URL-encode the text, not build SQL patterns.
  - Includes all matching open tasks and tasks completed in the last 30 days (inclusive, measured by server time). Old completed tasks and `raw_input` are not searched.
  - Open tasks come first, then completed tasks; within each group order is `list_id`, `sort_order`, `created_at`, `id`. There is no client-specific filtering or result limit.
  - An empty result is `{ "items": [] }`. Clients show errors, not an empty-results message, if the request fails.
- `POST /api/items` — direct create `{ list_id, section_id?, title, notes?, due_at?, remind_at?, priority? }` → `201`
- `PATCH /api/items/:id` — partial update for title, notes, `list_id`, `section_id`, `due_at`, `remind_at`, `priority`, `sort_order`, `completed_at`.
  - **Rule:** If `remind_at` is updated to a new timestamp, the server clears `notified_at = NULL` so the snoozed/rescheduled reminder fires again.
  - `completed_at: null` reopens a completed item.
  - If `list_id` changes and `section_id` is left out, `section_id` becomes `null`, because the old section belongs to the old list.
- On create and update, `section_id` must belong to the item's list, or the server returns `400`.
- `POST /api/items/:id/complete` — sets `completed_at = now` → `200`
- `POST /api/items/:id/snooze` — `{ "minutes": 60 }` or `{ "until": "<ISO-8601>" }` → updates `remind_at` and clears `notified_at` → `200`. Send exactly one of the two; `minutes` must be greater than `0`. Otherwise `400`.
- `DELETE /api/items/:id` → `204`

### Device Tokens (APNs)

- `POST /api/devices` — `{ "token": "<hex>", "environment": "sandbox" | "production" }` → `204`. Registering a saved token again updates its environment. The server stores tokens in lowercase and returns `400` for a token that is not hex.
- `DELETE /api/devices/:token` → `204`, also when the token is not saved, so clients can retry.
- `POST /api/devices/test-push` — sends a test alert to every registered device → `200 { "sent": 1, "failed": 0, "removed": 0 }` (`removed` counts stale tokens that Apple rejected and the server deleted). Returns `503` with error code `apns_disabled` when APNs is not configured.

### Optional Webhook Channels

Each route returns `404` when its settings are not configured, and `401` when the secret header is missing or wrong.

- `POST /api/webhooks/telegram` — verified via `X-Telegram-Bot-Api-Secret-Token` and allowed chat ID.
  - Updates from any other chat are ignored with `200`, so Telegram does not retry them.
  - Plain text is captured. The bot replies with the saved items and an Undo button.
  - `/today` lists open items due before tomorrow (local time), and `/inbox` lists open `Inbox` items. Each listed item gets a Done button.
  - `/find <text>` (also `/find@bot <text>`) uses the same search as `GET /api/items?q=`: trimmed literal title/notes substring, ASCII-insensitive, across all lists, open tasks plus the last 30 days completed, open first. Missing or blank text shows usage; commands are never captured. Completed results are labeled and have no Done button. List replies show at most 20 results and shorten long titles to fit Telegram limits, with explicit truncation notices. Search errors use the standard error response, never an empty-results reply.
  - Button `callback_data` (Telegram allows 64 bytes): `done:<item_id>` completes the item. `undo:<first_id>-<last_id>` (or `undo:<id>` for one item) deletes the items in that id range that share the capture's `raw_input`.
- `POST /api/webhooks/email` — verified via `X-Webhook-Secret` and allowed sender list (e.g., from a Cloudflare Email Worker).
  - Request: `{ "from": "Name <me@example.com>", "subject": "...", "body": "..." }`. `subject` and `body` are optional. `from` may be a bare address or `Name <address>`, and is matched case-insensitively.
  - A sender not in `EMAIL_ALLOWED_SENDERS` returns `401`.
  - The capture text is the subject, a blank line, and the first 2,000 characters of the body. The response is the same as `POST /api/capture` (`201`).

## 4. APNs Notification Payload

Sent over HTTP/2 to `https://api.sandbox.push.apple.com/3/device/<token>` or `https://api.push.apple.com/3/device/<token>`:

- Headers:
  - `authorization: bearer <ES256 JWT>`
  - `apns-topic: <APPLE_BUNDLE_ID>`
  - `apns-push-type: alert`
  - `apns-priority: 10`
- Body:
  ```json
  {
    "aps": {
      "alert": {
        "title": "Call dentist",
        "subtitle": "Personal",
        "body": "Notes preview if present"
      },
      "sound": "default",
      "badge": 3,
      "category": "REMINDER_ACTIONS",
      "interruption-level": "time-sensitive"
    },
    "item_id": "<ULID>"
  }
  ```

- `title` is the item title, and `subtitle` is its list name. `body` is a preview of the notes, cut to 300 characters, and is left out when the notes are empty.
- `interruption-level` is `time-sensitive` when `priority >= 2` or `remind_at` is set. Otherwise it is left out, so the alert uses the default level.
- Reminder `badge` is the absolute count of open tasks with `due_at` before tomorrow's start in `DEFAULT_TIMEZONE`: overdue plus due today. It ignores `remind_at`, excludes completed/undated tasks, and counts each task once, regardless of devices or reminders sent. It is read again for each reminder, never incremented.
- iOS replaces its badge from the full open-task snapshot after refreshing, using the device's calendar day. Keep the device timezone and `DEFAULT_TIMEZONE` aligned for matching day boundaries. Cached state at launch and a received foreground notification must not increment or overwrite the refreshed count.
- The `POST /api/devices/test-push` alert has no `item_id` and no `category`, so it shows no action buttons.

The scheduler checks every 30 seconds for open items with `remind_at <= now` and `notified_at = NULL`. It sets `notified_at` only after at least one device accepts the push, so a failed push is retried on the next check. Apple responses `410`, or `400` with reason `BadDeviceToken`, `DeviceTokenNotForTopic`, or `Unregistered`, delete that device token.

iOS registers category `REMINDER_ACTIONS` with actions:
- `COMPLETE` — calls `POST /api/items/:id/complete`
- `SNOOZE_1H` — calls `POST /api/items/:id/snooze` with `{ "minutes": 60 }`
- `SNOOZE_TOMORROW` — calls `POST /api/items/:id/snooze` with tomorrow 09:00 local time

## 5. Server Environment Variables

| Variable | Required | Purpose |
| :--- | :--- | :--- |
| `BIND_ADDR` | No (`0.0.0.0:8080`) | HTTP listen address |
| `DATABASE_URL` | Yes | SQLite path, e.g. `sqlite:///data/tasks.db?mode=rwc` |
| `API_TOKEN` | Yes | Bearer token for `/api/*` |
| `LLM_API_BASE` | Yes | OpenAI-compatible API base URL |
| `LLM_API_KEY` | Yes | API key for capture parsing |
| `LLM_MODEL` | No (`gpt-4o-mini`) | Fast structured-output model |
| `DEFAULT_TIMEZONE` | No (`America/Los_Angeles`) | Fallback IANA timezone |
| `APNS_KEY_PATH` | No (disables push if unset) | Path to Apple `.p8` Auth Key |
| `APNS_KEY_ID` | If APNs enabled | 10-char Apple Key ID |
| `APNS_TEAM_ID` | If APNs enabled | 10-char Apple Team ID |
| `APNS_BUNDLE_ID` | If APNs enabled | iOS app bundle identifier |
| `TELEGRAM_BOT_TOKEN` | No | Enables Telegram capture replies |
| `TELEGRAM_WEBHOOK_SECRET` | No | Verifies Telegram webhook requests |
| `TELEGRAM_ALLOWED_CHAT_ID` | No | Restricts bot to your chat ID |
| `TELEGRAM_API_BASE` | No | Telegram Bot API URL. Default `https://api.telegram.org`; tests point it at a mock server |
| `EMAIL_WEBHOOK_SECRET` | No | Verifies email-to-task webhook |
| `EMAIL_ALLOWED_SENDERS` | No | Comma-separated allowed sender emails |

Values are trimmed, and an empty value counts as unset. APNs is enabled when `APNS_KEY_PATH` is set; the other three `APNS_*` variables are then required. Telegram and email are each enabled only when all of their variables are set. If only some of them are set, the server stops at startup with an error that names the missing ones.
