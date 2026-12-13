# DaneTasks iOS app

Native SwiftUI app (iOS 17+) for the dane-tasks server. It follows the API and APNs contract in [docs/architecture.md](../docs/architecture.md).

## Layout

```text
ios/
├── project.yml              # XcodeGen spec (the .xcodeproj is generated, not committed)
├── Config/Signing.xcconfig  # bundle ID + team placeholders
├── DaneTasksKit/            # Swift package: all logic that does not need UIKit
│   ├── Sources/DaneTasksKit/
│   │   ├── Models.swift         # folders, lists, sections, items, AppState (JSON = DB column names)
│   │   ├── Requests.swift       # request/response bodies (capture, snooze, devices, PATCH)
│   │   ├── RFC3339.swift        # UTC "Z" timestamps in and out
│   │   ├── APIClient.swift      # async/await client, injectable HTTPTransport
│   │   ├── LocalCache.swift     # JSON disk cache + persisted outbox
│   │   ├── TaskStore.swift      # @Observable store: optimistic updates, outbox replay
│   │   ├── ItemSearch.swift     # isolated server search with stale-result guards
│   │   ├── BadgeUpdater.swift   # serialized absolute icon badge writes
│   │   ├── NotificationPolicy.swift # permission prompt / registration policy
│   │   ├── StateQueries.swift   # Inbox, Today, sidebar order, destinations, open counts
│   │   ├── DropPlacement.swift  # where a drag will land: gaps and highlighted names
│   │   ├── ReminderConversion.swift # Apple Reminders fields and dates -> import request
│   │   ├── Notifications.swift  # REMINDER_ACTIONS ids, item_id, "tomorrow 09:00"
│   │   └── SampleData.swift     # preview data
│   └── Tests/DaneTasksKitTests/ # fixtures copied from docs/architecture.md
├── DaneTasksWidgets/        # Home Screen and Lock Screen widgets
├── DaneTasksShare/          # Share sheet for text and web links
├── ShareShared/             # Keychain connection for app + share sheet, never widgets
├── WidgetShared/            # widget snapshot file and check-off action
└── DaneTasks/               # iOS app target
    ├── App/                 # @main app, AppDelegate + notification handling
    ├── Services/            # Keychain, settings, push registration, network monitor
    ├── Views/               # Inbox triage, Today, Lists, List Detail, editor, Quick Capture, Settings, Reminders import
    └── Resources/           # Info.plist, entitlements, asset catalog
```

How it works:

- On launch the app shows the cached state from disk at once, then calls `GET /api/state` in the background. It refreshes again whenever the app comes to the foreground and when the network comes back.
- Checking off and capturing change the screen at once. If the server rejects the change, it is undone and an alert explains why.
- **Lists tab:** Inbox and Today sit on top as two large tiles, then **My Lists** shows your folders and lists in your order. Tap **View Options** to switch between **List** (rows) and **Blocks** (a grid of tiles, with each folder as a card). The choice is remembered on this iPhone. At accessibility text sizes, the tiles stack and Blocks uses one column so names have more room. Tap a folder to open or close it (also remembered). Sections in a list have a little extra space and a fine divider between them. Use **+** for a new list or folder. Tap a **…** button to move, rename, or delete it. Deleting a folder keeps its lists: they move to where the folder was, with all their sections and tasks.
- **Dragging:** touch and hold a task, list, or folder, then move it. The native iOS drag session handles lifting, dropping, cancellation, and scrolling near the screen edges. There are no permanent "Drop here" rows.
  - Drag **onto a name** to add to the end of it; the name lights up first. A list goes into a folder (even an empty or closed one). A task goes to the end of a section, or, from **Other Lists**, to the end of another list with no section. Folder names in Other Lists are only headings. Hold over a closed folder or section for a moment and it opens by itself, so you can drop inside it.
  - Drag **between rows** to place it exactly. Rows slide aside and a gap takes the lifted row's place, rather than pushing the destination farther away. A light tap marks a new drop position. An indented gap means inside the folder or section; a gap lined up with the outer rows means outside it. Below the last list of a folder, move your finger right to stay inside or left to land after the folder. To take a task out of a section, drop it above the first section, or move left below the section's last task: the gap appears at the actual landing position above the sections.
  - In **Blocks**, the gap is an empty tile. Hold on the left half of a tile to land before it and the right half to land after it. Move below a folder's last tile to land after the folder.
  - Hold near the top or bottom edge to scroll while dragging. Moving a folder carries its lists with it.
  - Lift your finger somewhere that isn't a target, or drag off the list, to cancel. Nothing is saved until you drop.
  - A drop lands at once and saves in the background. If saving fails, the move is undone, an alert explains the error, and the screen shows the confirmed server state.
  - Without dragging, tap **…** for **Move Up/Down**, **Move to Folder** (lists), and **Move To** (tasks). These buttons are accessible with VoiceOver. This keeps the long-press menu from competing with the drag gesture. Swipe actions still work. Today keeps its long-press menu, stays sorted by date, and can't be reordered.
- **Inbox triage:** Inbox is one queue with no sections, and is the same screen in the Inbox tab and the Lists tab. Tap a task's **title** to rename it. Tap the **rest of the row** to choose a list, grouped by folder; if the list has sections, choose one or **No Section**. To move several tasks together, choose **Select Tasks**, select the rows, then choose **Move** and a destination. Each move saves separately; if one fails, the sheet reports how many moved and lets you retry the remaining tasks. The checkbox and swipe actions still complete and delete. Other lists and Today keep the full editor.
- **Adding tasks:** Choose **Add Item** from the screen's **More** menu to open a bar above the keyboard. Type a task and press Return to add it; keep typing to add several. The floating **+** hides while the bar is open and returns when you finish.
- Organization changes show on screen at once and are saved as sequential `PATCH` requests in the background, using the same negative ranks as the web app. Open and completed tasks are ordered independently; placeholders cannot be dragged. Other edits wait for an in-flight organization save, and several quick drops are saved in order. If a save fails, the unsaved steps are undone, an alert explains the error, and the app reloads the server state; if that reload fails, refresh successfully before organizing again. Moves/reordering are not queued offline, and pending offline changes must sync first.
- If the server can't be reached, `complete`, `snooze`, and `capture` wait in a small outbox saved to disk. They are sent in order on the next refresh. Replay stops at the first network or server error and tries again later. Entries the server rejects for good (for example `404` for a deleted item) are dropped so the queue can't get stuck.
- The server URL is stored in `UserDefaults`. The API token is stored only in the Keychain (this device only, readable after first unlock so Lock Screen buttons work).
- **Search** queries `GET /api/items?q=…` across every list, preserving server order (open first, then completed in the last 30 days). It matches one literal substring in titles or notes, ASCII case-insensitively. Tap a result to open its details and edit it; search results still do not replace the full cached snapshot. Clearing the field exits search; failures are shown with Retry.
- In **Quick Capture**, **Add** keeps the quick save flow. Choose **Preview before adding** to review the parsed list and dates, change a due date or reminder, then tap **Save** to save those reviewed values.
- The icon badge is an absolute count of open tasks due before tomorrow (overdue + due today), ignoring reminders and completed/undated tasks. A full refresh establishes the count; cached launch data never overwrites it. Local changes and queued offline actions update that count, including clearing it at zero. Foreground pushes refresh full state without applying their potentially stale badge. The app uses the device's local day; **keep its timezone aligned with server `DEFAULT_TIMEZONE`** for matching day boundaries. Badge-write errors appear as alerts.

## Home Screen and Lock Screen widgets

Open Tasks and let it sync once. Then touch and hold the Home Screen, choose **Edit → Add Widget** (or **+**), and search for **Tasks**. On the Lock Screen, touch and hold, choose **Customize → Lock Screen**, and tap a widget area.

- **Today** shows open tasks with a due date or reminder before tomorrow, earliest first. A red exclamation mark means the due time has passed; a bell marks a reminder.
- **Inbox** shows open tasks in the order you arranged them. Both widgets show the full count even when there isn't space for every title.
- **Quick Capture** opens a blank task with the keyboard ready. It works on either screen and doesn't show any task titles.
- On the **Home Screen**, use the small widget for the first task, or medium and large for a list. Tap the circle to check off a task without opening the app. Offline check-offs wait in the app's usual queue. Tap elsewhere to open the matching tab.
- On the **Lock Screen**, choose an inline or circular count, or a rectangle with the first task's title. Tap to open the list. Task information is marked private so iOS can hide it when the phone is locked.

The widgets use the app's last sync; they don't contact your server or store your token. Today rolls over at local midnight. Open Tasks to fetch changes made on another device. Removing the token or switching connections clears the widget data.

## Share to Inbox

Open Tasks and let Inbox refresh once. In Safari or another app, tap **Share → Add to Tasks** (under **More** if it isn't pinned yet). Share one web link or selected text, edit the suggested title and notes, then **Save**. A link stays in the notes even if you rename the task. Long or multi-line text is preserved in the notes. **Cancel** sends nothing.

The share sheet creates one literal Inbox task, without running the capture parser. It waits for the server to confirm; it does not append to the app’s offline queue. If the connection drops during saving, check Inbox before retrying. Open Tasks to refresh the app and widgets. A missing token, a connection change, or an Inbox that hasn’t synced yet won’t silently save to another server.

## Siri, Shortcuts and Action Button

In **Shortcuts → Apps → Tasks**, choose:

- **Add Task**: type, dictate or pass text, such as “Buy milk tomorrow at 9.” It uses the same server parser as Quick Capture and reports what was added.
- **Show Today**: opens the Today tab, or Settings if Tasks hasn’t been set up.
- **Complete Task**: search open tasks by title and pick one, or use **Ask Each Time**. The list, section and due date help distinguish matching titles. A saved choice won’t switch to a different server’s task if you reconnect.

Try “Add a task in Tasks,” “Show today in Tasks,” or “Complete a task in Tasks” with Siri. On an iPhone with an Action Button, save a shortcut containing one of these actions and select it under **Settings → Action Button → Shortcut**. No URL, token or Authorization header belongs in the shortcut. Add and Complete need a live server; Show Today can display the app’s cached list. iOS requires authentication for these actions.

## Import from Apple Reminders

**Settings → Import from Apple Reminders…** copies the open reminders from one Apple Reminders list into Inbox, once.

- The app asks for Reminders access only when you start an import. Then you choose a list. If two lists have the same name, the account name is shown under each.
- Before anything is copied, the screen explains what will happen. Copied: title, notes, due date, and priority. A due time is kept; a reminder with a date but no time is due at 9 AM in its own timezone (or the iPhone's timezone if it has none). Untitled reminders become "Untitled Reminder".
- Not copied: completed reminders, repeats, subtask nesting (subtasks may arrive as separate tasks), attachments, location alerts, and alerts. Tasks doesn't set notifications for imported tasks and never changes anything in Apple Reminders.
- It needs a live connection to the server; nothing is queued offline. It sends up to 100 reminders at a time and shows progress, then how many were added and skipped. If something fails, it stops, says what happened and what was already saved, and offers **Try Again**, which is safe to use.
- Running it again skips reminders this iPhone already copied, even if you later moved, completed, or deleted the task. The server remembers each reminder by this app install's ID and the reminder's ID from Apple. Those IDs can change after an iCloud resync, after reinstalling the app, or on another device; then the same reminder can be copied again.
- The messages tell apart: no access to Reminders (with a link to iOS Settings), a list with nothing to import, a problem reading reminders, and a server or connection problem.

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
4. **DaneTasks**, **DaneTasksWidgets** (`<app bundle ID>.widgets`) and **DaneTasksShare** (`<app bundle ID>.share`) need the same **App Groups** capability: `group.<app bundle ID>`. This contains the small widget snapshot and Inbox ID, not credentials, drafts, or the offline queue.
5. Enable **Keychain Sharing** for the app and share extension only, using `$(AppIdentifierPrefix)<app bundle ID>.share-connection`. The app also keeps its original default Keychain group first so existing installations can migrate their token on launch. Migration writes the new device-only Keychain record before deleting the private legacy entry. It binds the URL, token and connection identifier together. **Do not add this Keychain group to the widget.** If automatic signing fails, register the extension IDs, assign the capabilities, and refresh the respective profiles.
6. Build and run on a physical iPhone. The Simulator can't get real APNs tokens.

`aps-environment` is `development` in the file. When you archive for TestFlight or the App Store, Xcode switches it to `production`. Debug builds register their token with `"environment": "sandbox"`. Release builds, including TestFlight, use `"production"`.

## Upload to TestFlight

One command tests, archives, and uploads a Release build. Commit your changes first; the script builds what is committed.

```sh
# On the Mac
ios/scripts/testflight.sh

# From Linux: sends the committed HEAD to the Mac (SSH host "mac") and runs it there
ios/scripts/testflight-remote.sh
```

You need Xcode signed in to your Apple account (Xcode → Settings → Accounts) and `Signing.local.xcconfig` set up as above. Over SSH, the Mac's login keychain is locked, so the script asks for your Mac password to unlock it for code signing. To skip that prompt, for example so an AI agent can upload, set up [unattended uploads](#unattended-uploads) once. The build number defaults to the current UTC time (`YYYYMMDDHHMM`), so each upload is higher than the last. Use `--build N` to choose one, `--no-upload` for a dry run, and `--help` for all options. Archives and logs go to `~/Builds/DaneTasks/<build>/` on the Mac. The build shows in TestFlight after Apple processes it, usually 5–15 minutes. To ship a new version number, change `MARKETING_VERSION` in `project.yml`.

### Unattended uploads

After this one-time setup, the upload never asks for your Mac password. It works over SSH even when nobody is logged in to the Mac. Your signing certificates go in a separate keychain with its own random password, and an App Store Connect API key takes the place of Xcode's saved login.

1. **Export your signing certificates.** On the Mac, open Keychain Access, choose the **login** keychain and the **My Certificates** tab. Select your **Apple Development** and **Apple Distribution** certificates for your team (each needs the private key shown under it). Choose **File → Export Items…**, save as `signing.p12`, and pick a password for the file. If you don't have an Apple Distribution certificate, create one in Xcode → Settings → Accounts → Manage Certificates.
2. **Create an API key.** In App Store Connect, open **Users and Access → Integrations → Team Keys** and choose **Generate API Key** (or **+**). Give it the **App Manager** role (or **Admin** if you skipped the Distribution certificate). Download the `AuthKey_XXXXXXXXXX.p8` file; you can only download it once. Note the **Key ID** and the **Issuer ID** at the top of the page.
3. **Run the setup on the Mac,** in a terminal there. It asks for the `.p12` password:

   ```sh
   ios/scripts/testflight-signing-setup.sh --p12 ~/Downloads/signing.p12 \
     --api-key ~/Downloads/AuthKey_XXXXXXXXXX.p8 --key-id XXXXXXXXXX \
     --issuer-id 01234567-89ab-cdef-0123-456789abcdef
   ```

   It saves the key and settings in `~/.config/dane-tasks` (only your user can read them) and lists the certificates it imported.
4. **Delete the downloads:** `signing.p12` and the `.p8` file. The setup has its own copies.
5. **Try it from Linux** with `ios/scripts/testflight-remote.sh --no-upload`. It should print `Signing with … API key …` and finish without asking for a password.

The scripts never put these files in the repository. Anyone who can log in to your Mac account can use them to sign and upload, so keep that account secure. To undo the setup, run `security delete-keychain ~/Library/Keychains/dane-tasks-signing.keychain-db`, delete `~/.config/dane-tasks`, and revoke the key in App Store Connect.

#### Use your own App Store profiles

If export says the store profiles don't include your Apple Distribution certificate, [create App Store Connect profiles](https://developer.apple.com/help/account/provisioning-profiles/create-an-app-store-provisioning-profile/) for the app, `.share`, and `.widgets` bundle IDs. Select the same distribution certificate you imported during setup for all three. Install them on the Mac through **Xcode → Settings → Accounts → Download Manual Profiles**.

Add the three profile names to `ios/Config/Signing.local.xcconfig` in the Mac build checkout, for example:

```text
APP_STORE_APP_PROFILE = DaneTasks App Store
APP_STORE_SHARE_PROFILE = DaneTasks Share App Store
APP_STORE_WIDGET_PROFILE = DaneTasks Widget App Store
```

The archive still uses automatic signing. Only export uses these profiles. Leave all three unset to keep automatic export signing.

## First run

1. Open **Settings**, enter the server address (for example `https://tasks.example.com`) and the `API_TOKEN`, then tap **Save**. You can leave the token blank to keep it for the same server. Enter a token explicitly when changing to another address.
2. Notifications are not requested on first launch. After saving both server URL and token, allow notifications when asked, or use **Register for Notifications** explicitly. Already-authorized installations register with APNs on later launches without prompting. The app sends its device token to `POST /api/devices`.
3. Tap **Send Test Push**. The app shows `sent / failed / removed`, or a note that push is turned off on the server (`apns_disabled`).

Notification buttons (`Complete`, `Snooze 1 Hour`, `Tomorrow 9 AM`) run in the background without opening the app. If the phone is offline, the action waits in the outbox.

## Tests

The tests cover the `DaneTasksKit` package: JSON fixtures, API/query encoding and errors, search cancellation and stale responses, notification permission policy, badge date boundaries and serialized writes, optimistic/offline badge updates and refresh races, outbox replay, and "tomorrow 09:00" date math. Organization tests cover saved task/list order, cross-list and section moves, completed-task grouping, overlapping edits, and recovery after partial saves.

They also cover folders (old caches without folders, mixed order, moves into/out of/between folders, folder delete), where drops land (`DropPlacement.swift`), Inbox triage (title-only edits, moves that wait for the server, stale destinations, failed saves), editing search results outside the cache, reviewed capture request encoding, and Reminders import (date and field conversion, batches, repeat imports, retry after a failure).

The **DaneTasksDragTests** scheme also runs iOS Simulator interaction tests against a separate fake server. It covers Inbox ordering and bulk moves, search-result editing, reviewing a capture date before saving, folders, empty/closed sections, moving out of groups, cross-list moves, cancellation, failed saves (the move is undone), edge scrolling, pinned titles during pull-down and scrolling, the Blocks layout (moving into and out of folder cards, cancelling), switching between List and Blocks, the non-drag actions menu, and adding several tasks from the keyboard bar. Screenshot tests cover both layouts, the composer, and other main screens. No real tasks or Reminders are used.

Run the fake server on the Mac in one terminal:

```sh
node ios/tests/drag-server.cjs
```

In another terminal, regenerate the project and run the gesture tests:

```sh
cd ios
xcodegen generate
xcodebuild -project DaneTasks.xcodeproj -scheme DaneTasksDragTests \
  -destination 'platform=iOS Simulator,name=iPhone 17 Pro' \
  -parallel-testing-enabled NO test
```

Use a separate simulator for these tests: they configure its app to use `http://127.0.0.1:18092` with a test token and reset the fake server between tests. Leave simulator ad-hoc signing enabled so the app can use its test Keychain. Stop the fake server with Ctrl-C afterwards.

Before release, also check touch feel and haptics on an iPhone, Inbox triage, and the Reminders permission prompt and repeat import using a test list. Simulator tests do not verify those device-only checks.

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

`TaskEntryTests` cover shared text/link conversion, old or mismatching Inbox snapshots, capture encoding, and selecting between duplicate task titles across connections. Before shipping a signed build, test upgrading with an existing token, sharing a Safari link and Notes text, cancellation, offline/rejected saves, removing the token while the sheet is open, and completing a task from Shortcuts with Tasks not running. Verify Siri discovery, Show Today navigation, Action Button invocation and widget isolation on an iPhone.

## Task details: repeats and subtasks

Choose **Repeat** in the **Add Item** bar, or open a task’s **Details** (in Inbox: **… → Edit Details**). Choose **Daily**, **Weekdays**, **Weekly**, or **Monthly**; choose **Never** and tap **Save** to stop repeating. Task rows show the saved rule. Checking off a repeating task completes that occurrence. The server creates the next one; offline, the check-off waits in the outbox and the next occurrence appears after sync.

In **Details → Subtasks**, enter a title and tap **Add**. Tap a subtask to check or uncheck it, or use its **…** menu to rename or delete it. Subtasks save immediately, independently of **Save** or **Cancel** for the parent task. They need a server connection. If a save fails, pull down to refresh or tap **Reload Subtasks** to see what reached the server before editing again. The app never resends a failed addition automatically. On a capture waiting to sync, subtasks become available once the server creates the task.
