# dane-tasks

Personal task and reminder system with a Rust backend on a Synology NAS, multi-channel natural-language capture (CLI, iPhone, Telegram, Email), and a native SwiftUI iOS app with APNs push notifications.

## Why this exists

- Capture tasks quickly from any device (work PC, personal PC, iPhone) using plain English.
- Keep real lists and collapsible **sections** everywhere without fighting Apple Reminders sync limits or iCloud.com.
- Keep the iPhone as the main viewer and notification device using a native SwiftUI app and Apple Push Notifications (APNs).
- See Today or Inbox, check off a task, or open Quick Capture from an [iPhone widget](ios/README.md#home-screen-and-lock-screen-widgets).

## Architecture at a glance

```text
  [Work / Personal PC]              [iPhone (Native SwiftUI App)]
   • CLI (`rem ...`)                 • Inbox, Today, Lists + Sections
   • Browser quick-add               • Quick-add via /api/capture
   • Email / Telegram (optional)     • Local cache + offline outbox
            \                        • APNs alerts (Done / Snooze)
             ▼                                    ▼
        [Cloudflare Tunnel → Synology NAS (Docker)]
        ┌──────────────────────────────────────────┐
        │  Rust Server (axum + sqlx + SQLite WAL)  │
        │  • POST /api/capture  (LLM parser)       │
        │  • REST CRUD + GET /api/state            │
        │  • 30s Scheduler → Apple APNs HTTP/2     │
        └──────────────────────────────────────────┘
```

## Planned repository layout

```text
dane-tasks/
├── docs/
│   └── architecture.md        # Shared DB schema, HTTP API, APNs payload, env vars
├── plan/
│   ├── README.md              # Dependency graph & shared sub-worker rules
│   ├── 01-server-core-and-db.md
│   ├── 02-llm-capture-and-channels.md
│   ├── 03-scheduler-and-apns.md
│   ├── 04-cli-and-quick-capture.md
│   ├── 05-ios-swiftui-app.md
│   └── 06-synology-deployment.md
├── server/                    # Rust workspace (axum server + shared types + CLI)
├── ios/                       # SwiftUI iOS app (Xcode project)
└── deploy/                    # Dockerfile, docker-compose.yml, .env.example
```

## CLI (`rem`)

Install [Rust](https://rustup.rs/), then run from your local checkout:

```sh
cd server
cargo install --locked --path crates/cli
rem init
```

The repository pins the Rust toolchain, which rustup installs when needed. Run the same install command after pulling CLI updates. No server rebuild is needed for CLI-only changes.

Enter your server URL (for example, `https://tasks.yourdomain.com`), your server's `API_TOKEN`, and an IANA timezone such as `America/Los_Angeles`. Do not use the Azure or Cloudflare token. Setup checks the connection before saving your settings.

### Commands

| Command | What it does |
|---|---|
| `rem buy milk tomorrow` | Turn natural-language text into one or more tasks. |
| `rem "Water plants every Monday at 9am"` | Create a weekly task. Completing it schedules the next one. |
| `rem add today call mom` | Capture text that starts with a command name, such as `today`. |
| `rem today` | Show overdue tasks and tasks due today, earliest first. |
| `rem find buy milk` | Search titles and notes across all lists for one literal substring (ASCII case-insensitive). Includes open tasks and tasks completed in the last 30 days, open first. |
| `rem inbox` | Show open tasks in Inbox. |
| `rem ls` | Show lists and their open-task counts. Inbox comes first, then every list in sidebar order; folders aren't shown. |
| `rem ls Shopping` | Show one list's open tasks, grouped by section. List names ignore case. |
| `rem subtask <task>` | Show a task's ordered checklist, including checked subtasks and their short IDs. |
| `rem subtask <task> add <title>` | Append an unchecked subtask. |
| `rem subtask <task> check <id>` / `uncheck <id>` | Check or uncheck a subtask without changing its parent. |
| `rem subtask <task> rename <id> <title>` / `delete <id>` | Rename or delete one subtask. |
| `rem done <id>` | Complete a task using its displayed short ID. |
| `rem snooze <id> 30m` | Move the reminder to 30 minutes from now. Also accepts `2h`, `1d`, or `tomorrow` (9 AM local time). |
| `rem undo` | Delete tasks created by the last CLI capture. Does not undo completion or snooze. |
| `rem init` | Check and save connection settings and timezone. |
| `rem --help` | Show help. Use `rem snooze --help` for command-specific help. |

Quote text that contains shell punctuation:

```sh
rem "Call the dentist tomorrow at 9 AM. Also buy milk."
```

Task views and capture, completion, and snooze results use bordered tables with ID, Title, Due, and Reminder columns. Views spanning lists also show List / Section. Tables wrap long text to fit the terminal and support Unicode titles. Redirected output also contains plain-text tables, without terminal controls.

All times use your configured timezone, including daylight saving changes. `-` means no due time or reminder is set. Priority appears before the title as `!`, `!!`, or `!!!`. Completed tasks are hidden from list views. If capture saves the original text because the LLM is unavailable, its warning appears below the table.

Search results also show an Open / Completed status column. Search words are joined with spaces; quote shell punctuation as in `rem find "50% + milk"`. Blank searches are rejected, and request failures are reported as errors rather than empty results.

### Settings

`rem init` writes `~/.config/dane-tasks/config.toml` (or `$XDG_CONFIG_HOME/dane-tasks/config.toml`):

```toml
url = "https://tasks.yourdomain.com"
token = "your-server-api-token"
timezone = "America/Los_Angeles"
```

Keep this file private. `DANE_TASKS_URL`, `DANE_TASKS_TOKEN`, and `DANE_TASKS_TZ` override the saved values.

## Browser app

Open `https://<your-server>/app` to see and manage tasks in a browser. It asks for the API token once and keeps it in that browser. Use **Forget token** to remove it. `/quick-add` is a smaller page that only captures text.

The browser has a warm sidebar, red accents, and simple task rows, with light and dark themes that follow your device. Inbox and Today stay at the top; your other lists and folders appear under **My lists**.

- **Folders** group lists, one level deep. Folders and lists can be mixed in any order. Click a folder to open or close it. Use **New folder** to add one, and its options (`...`) to rename, move, or delete it. Deleting a folder keeps its lists: they move to where the folder was, in the same order, with all their sections and tasks.
- **Inbox** is one simple queue with no sections. Sort tasks out of it into your lists.
- **Drag onto a name** to put something at the end of it. The name lights up first. A task dropped on a list goes to the end of that list (no section). A task dropped on a section goes to the end of that section. A list dropped on a folder goes to the end of that folder. Tasks can't be dropped on folders.
- **Drag between rows** to place something exactly. The rows move apart to show where it will land. An indented gap means inside the section or folder; a gap lined up with the outer rows means outside it. At the end of a section or folder, move the pointer left or right to choose.
- Press Escape, or let go somewhere else, to cancel a drag. Nothing is saved until you drop.
- Without dragging, open a task, list, or folder's **options** (`...`) and use **Move up** / **Move down**, **Move to folder**, or **Move to list / section**. These controls also work with a keyboard, touch, or a screen reader.
- The [iOS app](ios/README.md) works the same way, and can also copy a list from Apple Reminders into Inbox. Today stays sorted by date on both.
- Order is saved on the server and survives a reload. New tasks follow manually arranged tasks. Completed tasks stay after open tasks; moving a task does not change whether it is done. Today stays sorted by date.
- Task options also include edit, snooze, and delete. Use the checkbox to complete or reopen a task, and **Show completed** to see tasks completed in the last 30 days.
- To repeat a task, open **Edit**, choose a due date and a **Repeat** schedule, and save. Checking it off creates the next occurrence. Choose **Never** on the open occurrence to stop repeating.
- Choose **Subtasks** in a task's options to break it into steps. Add a step with Return, check it off, rename it, or delete it. Each change saves immediately; checking a step doesn't complete its parent task.
- **Search all tasks** searches the server across all lists, matching one trimmed literal substring in titles or notes (ASCII case-insensitive). Results always include matching tasks completed in the last 30 days, even with **Show completed** off. Results keep server order; edit or move them through task options, or clear search/open a list to return to normal ordering controls. Request failures are shown as errors, not empty results.
- Keyboard shortcuts: `n` focuses quick add, `/` focuses search, `g` then `i` opens Inbox, `g` then `t` opens Today, and `?` shows help. Finish `g` sequences within one second. Shortcuts pause while typing, during saves, and in dialogs; modified, repeated, and IME key events are ignored (Shift+`?` opens help). **Shortcuts** also opens help without a keyboard.

Ordering saves one change at a time. If a save fails, the page reports it and reloads the saved state; some earlier changes may already have been saved. If reloading also fails, use **Refresh** before editing again.

Browser UI tests run with `node --test server/crates/api/tests/app-ui.test.cjs` from the repository root; no Node packages are required.

## Get a morning summary

Set `DAILY_DIGEST_TIME` on the server (for example `08:00`) to receive the day's due and overdue tasks in Telegram or iOS notifications. Use the Done buttons to check tasks off without opening the app. The digest is off by default. See [daily digest setup and timing](docs/daily-digest.md).

## Subscribe in Apple Calendar

See your open tasks with due dates in Calendar without giving Calendar access to the rest of the app.

1. Generate a new secret with `openssl rand -hex 32`. Set `CALENDAR_FEED_TOKEN` to it in the server environment and restart the server (with Compose, recreate the app container).
2. In Calendar, choose **Add Subscription Calendar** on iPhone or **File → New Calendar Subscription** on Mac. Enter `https://<your-server>/calendar/<CALENDAR_FEED_TOKEN>.ics`, replacing both placeholders. Subscribe rather than importing a downloaded file so it stays up to date.
3. If you want it on Apple Watch too, make sure the subscribed calendar is selected in the Watch app's Calendar settings.

Calendar chooses when to refresh. Each event shows the title and due time, not notes or reminders. Completed and deleted tasks disappear on the next refresh. For a repeating task, only the current open occurrence appears.

**Keep the link private.** Anyone who has it can read those titles and times, but cannot change your tasks. Never put your main API token in the URL. Keep calendar URLs out of proxy logs and analytics. To revoke the link, change or remove `CALENDAR_FEED_TOKEN` and restart the server; subscribe again with the new link.

## Capture with an Apple Shortcut

With the iOS app installed, use its built-in Shortcuts actions. For an HTTP shortcut without the app, first generate a separate `CAPTURE_TOKEN` with `openssl rand -hex 32`, set it on the server, and restart:

1. In **Shortcuts**, create a shortcut named **Capture task**.
2. Add **Ask for Input**, choose **Text**, and set the prompt to “What do you need to do?”
3. Add **Get Contents of URL** with `https://<your-server>/api/capture`. Use your HTTPS server address, not `/quick-add`.
4. Expand the action's options. Set **Method** to **POST**, and add these **Headers**:
   - `Authorization`: `Bearer <your-CAPTURE_TOKEN>`
   - `Content-Type`: `application/json`
5. Set **Request Body** to **JSON** and add three **Text** fields:
   - `text`: select the **Provided Input** variable from **Ask for Input** (not the words “Provided Input”).
   - `timezone`: your IANA timezone, such as `America/Los_Angeles`.
   - `source`: `shortcut`.
6. Add **Show Result** with the response from **Get Contents of URL**. Run it once and confirm the task appears in the app. A successful response contains `items`; a `warning` means the text was saved but could not be fully parsed. An `error` or connection failure needs attention, so don't assume it saved.
7. Say “Siri, Capture task” to run it. You can also use the shortcut's menu to **Add to Home Screen**, or choose it under **Settings → Action Button → Shortcut** on a supported iPhone.

**Keep it private:** `CAPTURE_TOKEN` can add tasks, not browse or change existing ones. Don't share a shortcut containing it. To revoke it, replace or remove the token and restart the server. Older shortcuts that use `API_TOKEN` still work but grant full access; switch them to the capture token.

## Where to start

1. Read [docs/architecture.md](./docs/architecture.md) for the shared schema and API contract.
2. Read [plan/README.md](./plan/README.md) for the component build order and worker guidelines, then delegate each `plan/0X-*.md` file to a sub-worker.

## Check before you push

Pushes to `main` publish a new server image only if the server checks pass. To run the same checks on your computer before a push, turn on the shared Git hook once per clone:

```sh
git config core.hooksPath .githooks
```

The hook runs the browser tests, the NAS updater tests, `cargo test`, and Clippy when a push changes `server/` or `deploy/`. It skips them for other changes, such as iOS-only pushes. Commit or stash your server changes before pushing, because the checks use the files in your folder. To skip the hook once, run `git push --no-verify`.
