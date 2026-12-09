# Plan 05: Native SwiftUI iOS App

## Goal

Build a clean, fast, native SwiftUI iOS app (inspired by Things 3 / Apple Reminders) that uses the Synology server as its source of truth, supports real collapsible **Sections**, caches state locally for instant open, and handles interactive APNs push notifications.

## Prerequisites

- Follows the exact API and APNs contract in [docs/architecture.md](../docs/architecture.md).
- Can be built in parallel with server work using a mock API client, then pointed at the live server.
- Requires Xcode + your Apple Developer account for TestFlight and APNs testing.

## Proposed Layout

```text
ios/
├── DaneTasks.xcodeproj (or XcodeGen project.yml)
└── DaneTasks/
    ├── App/
    │   ├── DaneTasksApp.swift
    │   └── NotificationDelegate.swift   # APNs registration + REMINDER_ACTIONS handler
    ├── Models/
    │   └── Models.swift                 # Codable DTOs matching docs/architecture.md
    ├── Services/
    │   ├── APIClient.swift              # URLSession async/await client
    │   ├── LocalCache.swift             # JSON disk cache + offline mutation outbox
    │   └── TaskStore.swift              # @Observable store driving all SwiftUI views
    └── Views/
        ├── RootTabView.swift            # Inbox, Today, Lists, Quick-Add button
        ├── InboxView.swift
        ├── TodayView.swift
        ├── ListsOverviewView.swift
        ├── ListDetailView.swift         # Collapsible Sections + unsectioned items
        ├── ItemRowView.swift            # Checkbox, due/remind badges, swipe actions
        ├── ItemEditorSheet.swift        # Edit title, notes, list, section, due, remind, priority
        ├── QuickCaptureSheet.swift      # Freehand text → POST /api/capture
        └── SettingsView.swift           # Server URL, Bearer token (Keychain), Test Push button
```

## Requirements

1. **Instant Launch & Offline Resilience:**
   - Load cached `AppState` from disk immediately on launch, then refresh `GET /api/state` in the background.
   - Apply UI changes optimistically (check off, move section, quick capture).
   - Store server URL in `UserDefaults` and `API_TOKEN` in **Keychain** (never plain `UserDefaults`).
   - Queue failed offline mutations (`complete`, `snooze`, `capture`) in a tiny persisted outbox and replay when connectivity returns.
2. **Core Views (Keep v1 Clean & Minimal):**
   - **Inbox:** Open items in `Inbox` with quick swipe-to-complete and tap-to-edit/move.
   - **Today:** Overdue + due today + reminders scheduled for today, sorted chronologically.
   - **Lists:** All lists with open item counts + button to create a new list.
   - **List Detail:** Collapsible **Section** headers (plus unsectioned items at top), button to add a section, and easy way to move an item between sections/lists.
   - **Quick Capture:** Floating `+` button (or bottom bar input) that posts freehand text + `TimeZone.current.identifier` to `POST /api/capture`, shows the created item(s), and offers one-tap **Undo**.
3. **APNs Push & Interactive Actions:**
   - Request notification permission and register for remote notifications.
   - On `didRegisterForRemoteNotificationsWithDeviceToken`, hex-encode token and `POST /api/devices` with `environment`: `"sandbox"` in `#if DEBUG`, `"production"` in release/TestFlight builds.
   - Register `UNNotificationCategory` `"REMINDER_ACTIONS"` with:
     - `COMPLETE` → background `POST /api/items/:id/complete`
     - `SNOOZE_1H` → background `POST /api/items/:id/snooze` (`{ "minutes": 60 }`)
     - `SNOOZE_TOMORROW` → background `POST /api/items/:id/snooze` (tomorrow 09:00 local)
4. **v2 Hooks (Don't block v1, keep architecture ready):**
   - App Intents (`CaptureTaskIntent`) for Siri / iPhone Action Button.
   - WidgetKit Today widget (App Group shared cache).
   - Share Extension.

## Acceptance Criteria

- [ ] App compiles cleanly for iOS 17+ in Xcode.
- [ ] Unit tests for JSON decoding/encoding against `docs/architecture.md` fixtures, `TaskStore` optimistic updates, and offline outbox replay.
- [ ] Settings screen saves token in Keychain and can trigger `POST /api/devices/test-push`.
- [ ] End-to-end verified on a physical iPhone (sandbox or TestFlight): capture from CLI → appears in app → APNs alert fires → tapping `Complete` on Lock Screen marks item done on server.
