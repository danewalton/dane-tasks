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

## Where to start

1. Read [docs/architecture.md](./docs/architecture.md) for the shared schema and API contract.
2. Read [plan/README.md](./plan/README.md) for the component build order and worker guidelines, then delegate each `plan/0X-*.md` file to a sub-worker.
