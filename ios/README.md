# DaneTasks iOS app

Native SwiftUI app (iOS 17+) for the dane-tasks server. It follows the API and APNs contract in [docs/architecture.md](../docs/architecture.md).

## Layout

```text
ios/
├── project.yml              # XcodeGen spec (the .xcodeproj is generated, not committed)
├── Config/Signing.xcconfig  # bundle ID + team placeholders
├── DaneTasksKit/            # Swift package: all logic that does not need UIKit
│   ├── Sources/DaneTasksKit/
│   │   ├── Models.swift         # lists, sections, items, AppState (JSON = DB column names)
│   │   ├── Requests.swift       # request/response bodies (capture, snooze, devices, PATCH)
│   │   ├── RFC3339.swift        # UTC "Z" timestamps in and out
│   │   ├── APIClient.swift      # async/await client, injectable HTTPTransport
│   │   ├── LocalCache.swift     # JSON disk cache + persisted outbox
│   │   ├── TaskStore.swift      # @Observable store: optimistic updates, outbox replay
│   │   ├── ItemSearch.swift     # isolated server search with stale-result guards
│   │   ├── BadgeUpdater.swift   # serialized absolute icon badge writes
│   │   ├── NotificationPolicy.swift # permission prompt / registration policy
│   │   ├── StateQueries.swift   # Inbox, Today, sections, open counts
│   │   ├── Notifications.swift  # REMINDER_ACTIONS ids, item_id, "tomorrow 09:00"
│   │   └── SampleData.swift     # preview data
│   └── Tests/DaneTasksKitTests/ # fixtures copied from docs/architecture.md
└── DaneTasks/               # iOS app target
    ├── App/                 # @main app, AppDelegate + notification handling
    ├── Services/            # Keychain, settings, push registration, network monitor
    ├── Views/               # Inbox, Today, Lists, List Detail, editor, Quick Capture, Settings
    └── Resources/           # Info.plist, entitlements, asset catalog
```

How it works:

- On launch the app shows the cached state from disk at once, then calls `GET /api/state` in the background. It refreshes again whenever the app comes to the foreground and when the network comes back.
- Checking off and capturing change the screen at once. If the server rejects the change, it is undone and an alert explains why.
- **Organize tasks and lists:** long-press and drag a task between rows to reorder it, or onto **Drop here** to append to a section or **No Section**. Empty and collapsed sections keep a drop target. Expand **Move to Another List** before dragging to expose other-list targets (moves there are unsectioned). Drag custom lists into order, including below the last list to move one to the end; **Edit** also shows their reorder handles. Context menus offer **Move Up/Down** and tasks retain **Move To** as a non-drag alternative. Inbox stays pinned; Today remains date ordered and does not accept manual reordering.
- Organization saves sequential `PATCH` requests, using the same negative ranks as the web app, and displays confirmed writes. Open and completed tasks are ordered independently; placeholders cannot be dragged. Other edits wait for an in-flight organization save. On partial failure an alert explains the error and the app reloads the server state; if that reload fails, refresh successfully before organizing again. Moves/reordering are not queued offline, and pending offline changes must sync first.
- If the server can't be reached, `complete`, `snooze`, and `capture` wait in a small outbox saved to disk. They are sent in order on the next refresh. Replay stops at the first network or server error and tries again later. Entries the server rejects for good (for example `404` for a deleted item) are dropped so the queue can't get stuck.
- The server URL is stored in `UserDefaults`. The API token is stored only in the Keychain (this device only, readable after first unlock so Lock Screen buttons work).
- **Search** queries `GET /api/items?q=…` across every list, preserving server order (open first, then completed in the last 30 days). It matches one literal substring in titles or notes, ASCII case-insensitively. Results show notes and completion status; they are read-only and never replace the full cached snapshot. Clearing the field exits search; failures are shown with Retry.
- The icon badge is an absolute count of open tasks due before tomorrow (overdue + due today), ignoring reminders and completed/undated tasks. A full refresh establishes the count; cached launch data never overwrites it. Local changes and queued offline actions update that count, including clearing it at zero. Foreground pushes refresh full state without applying their potentially stale badge. The app uses the device's local day; **keep its timezone aligned with server `DEFAULT_TIMEZONE`** for matching day boundaries. Badge-write errors appear as alerts.

## Generate the Xcode project

You need Xcode 16 or newer and [XcodeGen](https://github.com/yonaskolb/XcodeGen).

```sh
brew install xcodegen
cd ios
xcodegen generate
open DaneTasks.xcodeproj
```

Run `xcodegen generate` again after adding or removing files.

## Bundle ID, team, and capabilities

1. Create `ios/Config/Signing.local.xcconfig` (it is git-ignored):

   ```text
   PRODUCT_BUNDLE_IDENTIFIER = com.yourname.danetasks
   DEVELOPMENT_TEAM = ABCDE12345
   ```

   Use your 10-character Team ID from the Apple Developer portal. The bundle ID must match `APNS_BUNDLE_ID` on the server.
2. Regenerate the project (`xcodegen generate`).
3. The entitlements file already turns on **Push Notifications** (`aps-environment`) and **Time Sensitive Notifications** (the server sends `interruption-level: time-sensitive`). With automatic signing, Xcode adds both capabilities to the App ID the first time you build for a device. If it doesn't, enable them for the App ID under Certificates, Identifiers & Profiles, or in Xcode under **Signing & Capabilities**.
4. Build and run on a physical iPhone. The Simulator can't get real APNs tokens.

`aps-environment` is `development` in the file. When you archive for TestFlight or the App Store, Xcode switches it to `production`. Debug builds register their token with `"environment": "sandbox"`. Release builds, including TestFlight, use `"production"`.

## Upload to TestFlight

One command tests, archives, and uploads a Release build. Commit your changes first; the script builds what is committed.

```sh
# On the Mac
ios/scripts/testflight.sh

# From Linux: sends the committed HEAD to the Mac (SSH host "mac") and runs it there
ios/scripts/testflight-remote.sh
```

You need Xcode signed in to your Apple account (Xcode → Settings → Accounts) and `Signing.local.xcconfig` set up as above. Over SSH, the Mac's login keychain is locked, so the script asks for your Mac password to unlock it for code signing. The build number defaults to the current UTC time (`YYYYMMDDHHMM`), so each upload is higher than the last. Use `--build N` to choose one, `--no-upload` for a dry run, and `--help` for all options. Archives and logs go to `~/Builds/DaneTasks/<build>/` on the Mac. The build shows in TestFlight after Apple processes it, usually 5–15 minutes. To ship a new version number, change `MARKETING_VERSION` in `project.yml`.

## First run

1. Open **Settings**, enter the server address (for example `https://tasks.example.com`) and the `API_TOKEN`, then tap **Save**.
2. Notifications are not requested on first launch. After saving both server URL and token, allow notifications when asked, or use **Register for Notifications** explicitly. Already-authorized installations register with APNs on later launches without prompting. The app sends its device token to `POST /api/devices`.
3. Tap **Send Test Push**. The app shows `sent / failed / removed`, or a note that push is turned off on the server (`apns_disabled`).

Notification buttons (`Complete`, `Snooze 1 Hour`, `Tomorrow 9 AM`) run in the background without opening the app. If the phone is offline, the action waits in the outbox.

## Tests

The tests cover the `DaneTasksKit` package: JSON fixtures, API/query encoding and errors, search cancellation and stale responses, notification permission policy, badge date boundaries and serialized writes, optimistic/offline badge updates and refresh races, outbox replay, and "tomorrow 09:00" date math. Organization tests cover saved task/list order, cross-list and section moves, completed-task grouping, overlapping edits, and recovery after partial saves.

These package tests exercise ordering logic, not native drag gestures. Before release, check task/list dragging and drops into empty/collapsed sections and other lists on a device.

In Xcode, select the **DaneTasks** scheme and press ⌘U (it runs the package tests). Or open `ios/DaneTasksKit/Package.swift` on its own and press ⌘U.

On a Mac without Xcode, or on Linux with Docker:

```sh
cd ios/DaneTasksKit
swift test

# Linux, no Swift install needed. The source is mounted read-only and
# build output stays inside the container.
docker run --rm -v "$PWD":/pkg:ro -w /pkg swift:6.1 swift test --scratch-path /tmp/build
```

The app target (SwiftUI, UserNotifications, Keychain) only builds in Xcode.

## Later (v2)

App Intents (`CaptureTaskIntent`), a Today widget, and a Share Extension can each link `DaneTasksKit` and reuse `APIClient`, `TaskStore`, and `LocalCache`. To share the cache and outbox with them, move the token to a shared Keychain access group and point `LocalCache(directory:)` at an App Group container instead of `LocalCache.defaultDirectory()`.
