# Architecture & Shared Contract

All components build against the schema, HTTP API, and APNs payloads defined here. Keep changes to this contract in sync across server, CLI, and iOS.

## 1. Core Design Decisions

- **Single source of truth:** SQLite (WAL mode) on the Synology NAS.
- **No Apple Reminders sync:** The iOS app talks directly to this server and caches the latest state locally for fast launch.
- **Separate `due_at` and `remind_at`:** `due_at` is when a task is due; `remind_at` is when APNs should ping you. Both are stored as UTC ISO-8601 (`YYYY-MM-DDTHH:MM:SSZ`).
- **Keep `raw_input`:** Every LLM-parsed item stores the original text so a bad parse never loses what you typed.
- **Single-user auth:** One full-access bearer token over HTTPS. Optional separate secrets can add tasks or read the calendar feed, but cannot manage existing tasks.

## 2. SQLite Schema

```sql
PRAGMA journal_mode = WAL;
PRAGMA foreign_keys = ON;

CREATE TABLE folders (
  id          TEXT PRIMARY KEY,              -- ULID
  name        TEXT NOT NULL UNIQUE,
  sort_order  INTEGER NOT NULL DEFAULT 0,    -- shared with top-level lists
  created_at  TEXT NOT NULL
);

CREATE TABLE lists (
  id          TEXT PRIMARY KEY,              -- ULID
  name        TEXT NOT NULL UNIQUE,
  color       TEXT,                          -- optional hex or semantic name
  icon        TEXT,                          -- optional SF Symbol name
  sort_order  INTEGER NOT NULL DEFAULT 0,    -- top-level rank, or rank inside its folder
  created_at  TEXT NOT NULL,
  folder_id   TEXT REFERENCES folders(id) ON DELETE SET NULL  -- NULL = top level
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
  recurrence   TEXT CHECK (recurrence IN ('daily','weekdays','weekly','monthly')),
  recurrence_timezone TEXT,                  -- internal scheduling fields, not part of Item JSON
  recurrence_anchor TEXT,
  recurrence_reminder_offset INTEGER,
  recurrence_advanced INTEGER NOT NULL DEFAULT 0,
  sort_order   INTEGER NOT NULL DEFAULT 0,
  completed_at TEXT,                         -- NULL when open
  notified_at  TEXT,                         -- set when APNs push succeeds
  created_at   TEXT NOT NULL,
  updated_at   TEXT NOT NULL
);

CREATE TABLE reminder_imports (
  installation_id TEXT NOT NULL,             -- iOS app installation that read the reminder
  external_id     TEXT NOT NULL,             -- Apple Reminders item ID
  item_id         TEXT NOT NULL,             -- task created; not a foreign key, so the record outlives it
  imported_at     TEXT NOT NULL,
  PRIMARY KEY (installation_id, external_id)
);

CREATE TABLE subtasks (
  id         TEXT PRIMARY KEY NOT NULL,
  item_id    TEXT NOT NULL REFERENCES items(id) ON DELETE CASCADE,
  title      TEXT NOT NULL,
  completed  INTEGER NOT NULL DEFAULT 0 CHECK (completed IN (0, 1)),
  sort_order INTEGER NOT NULL,
  UNIQUE(item_id, sort_order)
);

CREATE TABLE device_tokens (
  token        TEXT PRIMARY KEY,
  environment  TEXT NOT NULL CHECK (environment IN ('sandbox', 'production')),
  updated_at   TEXT NOT NULL
);

CREATE TABLE daily_digest_markers (
  recipient  TEXT PRIMARY KEY NOT NULL,
  local_date TEXT NOT NULL
);

CREATE INDEX idx_lists_folder ON lists(folder_id, sort_order);
CREATE INDEX idx_items_list_section ON items(list_id, section_id, sort_order);
CREATE INDEX idx_items_due_notify ON items(remind_at)
  WHERE completed_at IS NULL AND notified_at IS NULL AND remind_at IS NOT NULL;
```

Default seeded list on first boot: `Inbox` (`sort_order = 0`).

Folders are one level deep: a folder holds lists, never other folders. Folders and lists with `folder_id = NULL` share one top-level `sort_order` sequence, so they can be mixed in any order. Lists in a folder have their own sequence. Equal ranks are ordered by `created_at`, then `id`. The `Inbox` is pinned first in every client, is never in a folder, and has no sections: it is one flat queue.

Migrations are the `.sql` files in `server/crates/api/migrations`, applied in file-name order at startup. `20261211120000_folders_and_flat_inbox.sql` adds folders and removes every `Inbox` section; the Inbox tasks in those sections, open or completed, stay in the Inbox with `section_id = NULL` and their `sort_order` unchanged. `20261211130000_reminder_imports.sql` adds the import history.

The server sets `journal_mode = WAL`, `foreign_keys = ON`, `synchronous = NORMAL`, and `busy_timeout = 5000` on every connection, so the migration files leave out the `PRAGMA` lines. Every timestamp column holds UTC text in exactly the form `YYYY-MM-DDTHH:MM:SSZ`, so comparing two timestamps as text in SQL (for example `remind_at <= ?`) gives time order.

## 3. HTTP API Contract

All `/api/*` routes require `Authorization: Bearer <API_TOKEN>` except webhook routes, which verify their own secret, and `POST /api/capture`, which also accepts a `CAPTURE_TOKEN` bearer. The capture preview endpoint requires the full API token. `/healthz`, `/version`, `/quick-add`, and `/app` are unauthenticated. `GET /calendar/<CALENDAR_FEED_TOKEN>.ics` returns a read-only iCalendar subscription of open tasks with due dates. Unset or incorrect feed secrets return 404. See [calendar setup and rotation](../README.md#subscribe-in-apple-calendar).

### JSON Conventions

- Folder, list, section, and item objects use the same `snake_case` field names as their table columns in section 2. Nullable columns are sent as `null`, not left out. Clients should treat a missing `folder_id` or `folders` (from a server older than folders) as `null` or empty.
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
- `GET /version` → `200 { "version": "0.1.0", "commit": "<git sha or unknown>", "schema_version": 20261211130000 }`. `commit` comes from the `GIT_COMMIT` image build argument. `schema_version` is the newest database migration that has run (`null` if none has).

### Quick-Add Page

- `GET /quick-add` → `200` static HTML page (optional `?q=<text>` prefills the box). It is unauthenticated and holds no secrets; it is meant to sit behind Cloudflare Access. The page asks for the API token once, keeps it in the browser's `localStorage`, and only sends `POST /api/capture` with `source: "web"` when you press Enter, so loading or prefetching it never changes data.

### Browser App

- `GET /app` → `200` static HTML page for viewing and managing tasks: capture, Inbox/Today/list views, complete, snooze, edit, move, and delete items, and create, rename, and delete lists and sections. Like `/quick-add`, it is unauthenticated, holds no secrets, uses the same `localStorage` token, and only calls the `/api/*` routes above. Loading it never changes data.
- List views use saved `sort_order` within each section, with open tasks before completed tasks. Today stays sorted by due time (or reminder time when no due time is set). Equal ranks use creation time, then id. Reordering assigns negative ranks so newly created tasks, whose default rank is zero, follow manually arranged tasks.
- Browser drag-and-drop and non-drag move controls use the existing item, list, and folder PATCH endpoints. Neither moving nor reordering changes completion, due times, or reminders. Inbox and Today stay pinned at the top of the sidebar. Below them, folders and lists share one order, and a folder's lists are shown indented under it. Folders can be collapsed (remembered in this browser only). There are no additional workflow statuses or board columns.
- Dragging works the same way on the browser and iOS. There are no "Drop here" rows:
  - **Onto a name:** the name is highlighted. A task dropped on a list name goes to the end of that list, outside any section. A task dropped on a section name goes to the end of that section. A list dropped on a folder name goes to the end of that folder, even when the folder is empty or collapsed. Tasks can't be dropped on folders or Today, and folders can't go inside folders.
  - **Between rows:** the rows move apart to show exactly where the item will land. An indented gap means inside the section or folder; a gap lined up with the outer rows means outside it. Below the last task of a section or the last list of a folder, moving the pointer (or finger) left or right switches between the two.
  - Letting go somewhere else, pressing Escape, or cancelling the drag clears the preview and saves nothing. Only a drop saves.
  - Inbox is one flat queue, so its tasks only show gaps between rows.
- Without dragging, the options menus offer Move up/down, Move to folder, and Move to list/section. These work with a keyboard, touch, and screen readers.
- Multi-object order saves send changed fields in sequential PATCH requests, not one transaction. The browser prevents overlapping edits while saving and reloads state after success or failure. A failure can leave earlier PATCH requests saved; the page reports this rather than claiming rollback. If state cannot be reloaded, writes stay blocked until a successful refresh.

### Full State Snapshot (iOS Launch / Refresh)

- `GET /api/state`
  - Optional query: `?include_completed_since=<ISO-8601>` (defaults to last 24h of completed items plus all open items).
  - Response `200`:
    ```json
    {
      "folders": [],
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
- `POST /api/capture/preview` takes the same text, timezone, and source fields, and returns the parsed item fields and any warning without saving anything. The full API token is required.
- To save a reviewed preview, send its `items` as `preview_items` in `POST /api/capture`, along with the original text, timezone, and source. The server validates current list and section IDs and saves those exact titles, dates, recurrence, and priority instead of parsing again. Existing capture clients can omit `preview_items`.

### Folders, Lists & Sections

- `POST /api/folders` — `{ name, sort_order? }` → `201`
- `PATCH /api/folders/:id` — partial update of `name`, `sort_order` → `200`
- `DELETE /api/folders/:id` → `204`. The folder's lists are kept, with all their sections and tasks. In one transaction they move to the top level, in their order inside the folder, at the folder's former position. Every top-level folder and list (except `Inbox`) is then ranked `index - count`.
- Folder names are unique. A duplicate returns `409`.
- Whether a folder is expanded or collapsed is saved on each device, not on the server.
- `POST /api/lists` — `{ name, color?, icon?, folder_id?, sort_order? }` → `201`
- `PATCH /api/lists/:id` — partial update of `name`, `color`, `icon`, `folder_id`, `sort_order` → `200`. Renaming `Inbox` returns `400`, because capture finds it by name. `folder_id: null` moves a list to the top level. Putting `Inbox` in a folder returns `400`. An unknown `folder_id` returns `404`.
- `DELETE /api/lists/:id` — deletes list (cannot delete `Inbox`, returns `400`) → `204`
- `POST /api/sections` — `{ list_id, name, sort_order? }` → `201`. Adding a section to `Inbox` returns `400`.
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
- `POST /api/items` — direct create `{ list_id, section_id?, title, notes?, due_at?, remind_at?, recurrence?, priority? }` → `201`
- `PATCH /api/items/:id` — partial update for title, notes, `list_id`, `section_id`, `due_at`, `remind_at`, `recurrence`, `priority`, `sort_order`, `completed_at`.
  - **Rule:** If `remind_at` is updated to a new timestamp, the server clears `notified_at = NULL` so the snoozed/rescheduled reminder fires again.
  - `completed_at: null` reopens a completed item.
  - If `list_id` changes and `section_id` is left out, `section_id` becomes `null`, because the old section belongs to the old list.
- On create and update, `section_id` must belong to the item's list, or the server returns `400`.
- `POST /api/items/:id/complete` — sets `completed_at = now` → `200`
- `POST /api/items/:id/snooze` — `{ "minutes": 60 }` or `{ "until": "<ISO-8601>" }` → updates `remind_at` and clears `notified_at` → `200`. Send exactly one of the two; `minutes` must be greater than `0`. Otherwise `400`.
- `DELETE /api/items/:id` → `204`

### Repeating tasks

- `recurrence` is `null` (one-off), `"daily"`, `"weekdays"` (Monday–Friday), `"weekly"`, or `"monthly"`. Omit it on PATCH to leave it alone; set it to `null` to stop repeating. To change the series, edit its open occurrence, not a completed predecessor.
- Capture understands “water plants every Monday” even when the LLM is unavailable: the first due date is the next Monday at 09:00 in the capture's IANA time zone (today if the slot has not passed). “Every Monday at 2pm” sets both due and reminder. The fallback keeps its usual warning. CLI free text and Telegram use this same pipeline. Direct creates and newly enabled rules use `DEFAULT_TIMEZONE`. The zone stays with the series.
- A repeating task uses its due time as the schedule anchor. Without one it uses its reminder or the next local 09:00 (skipping weekends for `weekdays`). Editing the due time or cadence resets the anchor. Monthly tasks clamp to the last day of shorter months, then return to the original day. Local times in a DST gap move to the next valid minute; a repeated clock time uses the earlier instant.
- `POST /api/items/:id/complete` and a PATCH that changes an open task to completed return the completed **original**. In the same transaction, the server creates one open successor strictly after the previous due time, completion time, and server time. Missed slots aren't replayed. The successor copies title, notes, source text, placement, priority, sort order, and reminder offset from due; it has a new ID, a fresh unchecked checklist, and no completion or notification history.
- Snoozing changes only this occurrence. PATCH `remind_at` to change the reminder offset for future occurrences.
- Duplicate/concurrent completions never create extra tasks. Reopening historical work does **not** remove its successor or undo its edits; completing it again does not regenerate the successor, even if it was manually deleted.

### Subtasks

These authenticated routes manage a task's checklist separately from the item and `/api/state`.

- `GET /api/items/:id/subtasks` → `200` with a plain array in creation order, e.g. `[{"id":"…","title":"Pack charger","completed":false}]`. An empty checklist is `[]`.
- `POST /api/items/:id/subtasks` — `{ "title": "Pack charger" }` appends an unchecked subtask → `201` with the new subtask.
- `PATCH /api/items/:id/subtasks/:subtask_id` — `{ title?, completed? }` updates one or both fields → `200` with the updated subtask.
- `DELETE /api/items/:id/subtasks/:subtask_id` → `204`.

Titles are trimmed and cannot be blank. Empty patches, nulls, and incorrect field types return `400`; missing parents or children (including children belonging to a different task) return `404`. Completing or reopening a parent does not toggle its checkboxes, and checking all children does not complete the parent. Deleting the parent deletes its checklist. Clients refetch the checklist when opening the task's detail view.

### Apple Reminders Import

- `POST /api/imports/reminders` — copies reminders from the iOS app into `Inbox` without the LLM → `200`.
  - Request (at most 100 reminders):
    ```json
    {
      "installation_id": "6F1C...",
      "reminders": [
        {
          "external_id": "x-apple-reminder://...",
          "title": "Renew passport",
          "notes": "Photos first",
          "due_at": "2026-12-12T17:00:00Z",
          "priority": 2
        }
      ]
    }
    ```
  - Response:
    ```json
    { "imported": 1, "skipped": 0, "items": [ { "id": "...", "title": "Renew passport" } ] }
    ```
    `items` holds the full new item objects, in request order.
  - `installation_id` and each `external_id` must not be blank and are at most 512 bytes; they are compared exactly, not trimmed. `title` is trimmed and must not be empty. `notes` defaults to `""`; `due_at` and `priority` are optional. More than 100 reminders, or any invalid field, returns `400` and saves nothing.
  - Each new task goes in `Inbox` with no section, `raw_input = null`, and `remind_at = null`, so dane-tasks sends no notification for it.
  - The server keeps an import history keyed by `(installation_id, external_id)`. A reminder already in the history is counted in `skipped` and nothing about its task changes, even if the task was later moved, edited, completed, or deleted. A repeated `external_id` inside one request is skipped after the first.
  - The request runs in one write transaction: history rows and tasks are saved together or not at all. Sending the same request again after a lost response, or two imports at once, cannot create duplicates for the same IDs.
  - The IDs come from iOS. An iCloud resync, reinstalling the app, or importing on another device can change them, and then the same reminder can be imported again.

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

The [daily digest](daily-digest.md) is a separate, optional alert. Its `digest_item_ids` array matches the numbered tasks shown in the message, and its category is `DAILY_DIGEST_0` through `DAILY_DIGEST_4`, depending on the number of buttons. A `DIGEST_DONE_n` action completes the nth displayed task, not the nth task currently in Today.

## 5. Server Environment Variables

| Variable | Required | Purpose |
| :--- | :--- | :--- |
| `BIND_ADDR` | No (`0.0.0.0:8080`) | HTTP listen address |
| `DATABASE_URL` | Yes | SQLite path, e.g. `sqlite:///data/tasks.db?mode=rwc` |
| `API_TOKEN` | Yes | Bearer token for `/api/*` |
| `CAPTURE_TOKEN` | No | Add-only bearer for `POST /api/capture`. Generate with `openssl rand -hex 32`. |
| `CALENDAR_FEED_TOKEN` | No | Calendar subscription URL secret. Generate separately with `openssl rand -hex 32`. |
| `LLM_API_BASE` | Yes | OpenAI-compatible API base URL |
| `LLM_API_KEY` | Yes | API key for capture parsing |
| `LLM_MODEL` | No (`gpt-4o-mini`) | Fast structured-output model |
| `DEFAULT_TIMEZONE` | No (`America/Los_Angeles`) | Fallback IANA timezone |
| `DAILY_DIGEST_TIME` | No (off) | Time for the daily digest in `DEFAULT_TIMEZONE`, e.g. `08:00` |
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
