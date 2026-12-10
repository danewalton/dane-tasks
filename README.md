# dane-tasks

Personal task and reminder system with a Rust backend on a Synology NAS, multi-channel natural-language capture (CLI, iPhone, Telegram, Email), and a native SwiftUI iOS app with APNs push notifications.

## Why this exists

- Capture tasks quickly from any device (work PC, personal PC, iPhone) using plain English.
- Keep real lists and collapsible **sections** everywhere without fighting Apple Reminders sync limits or iCloud.com.
- Keep the iPhone as the main viewer and notification device using a native SwiftUI app and Apple Push Notifications (APNs).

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
| `rem add today call mom` | Capture text that starts with a command name, such as `today`. |
| `rem today` | Show overdue tasks and tasks due today, earliest first. |
| `rem inbox` | Show open tasks in Inbox. |
| `rem ls` | Show lists and their open-task counts. |
| `rem ls Shopping` | Show one list's open tasks, grouped by section. List names ignore case. |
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

The browser has a warm sidebar, red accents, and simple task rows, with light and dark themes that follow your device. Inbox and Today stay at the top; your other lists appear under **My lists**.

- Drag a task's handle to change its position, move it between sections, or drop it onto a sidebar list. A sidebar drop moves it to that list without a section. Empty sections and **No section** also accept tasks.
- Drag a custom list's handle to reorder **My lists**. Inbox and Today stay pinned.
- Without dragging, open a task or list's **options** (`...`) and use **Move up** / **Move down**. Use **Move to list / section** for another destination. These controls also work with a keyboard or touch.
- Order is saved on the server and survives a reload. New tasks follow manually arranged tasks. Completed tasks stay after open tasks; moving a task does not change whether it is done. Today stays sorted by date.
- Task options also include edit, snooze, and delete. Use the checkbox to complete or reopen a task, and **Show completed** to see tasks completed in the last 30 days.

Ordering saves one change at a time. If a save fails, the page reports it and reloads the saved state; some earlier changes may already have been saved. If reloading also fails, use **Refresh** before editing again.

Browser ordering tests run with `node --test server/crates/api/tests/app-ui.test.cjs` from the repository root; no Node packages are required.

## Where to start

1. Read [docs/architecture.md](./docs/architecture.md) for the shared schema and API contract.
2. Read [plan/README.md](./plan/README.md) for the component build order and worker guidelines, then delegate each `plan/0X-*.md` file to a sub-worker.
