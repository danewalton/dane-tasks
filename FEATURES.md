# Feature ideas

Ideas for making dane-tasks nicer to use. They come from a review of the first TestFlight build, and from looking at Todoist, TickTick, Things 3, Apple Reminders, OmniFocus, and Microsoft To Do.

How to read the tables:

- **Help:** how much it improves day-to-day use — High, Medium, or Low.
- **Effort:** Easy (no database change, under a day per platform), Medium, or Hard.
- **Platforms:** where the work happens — `server`, `web`, `ios`, `cli`, `telegram`, `email`, `docs`.
- **Seen in:** apps that already do something like it.

## Implemented

Reconciled against the current code and docs on December 10, 2026. These are implemented in the repository; this does not confirm they are deployed or in the latest TestFlight build. Original IDs are kept for reference.

- [x] **Q1. Ask for notification permission after setup** (`ios`)
  The app asks once a server and token are saved, or when you tap **Register for Notifications**, not on first launch.
- [x] **Q2. Search** (`server`, `web`, `ios`, `cli`, `telegram`)
  Find a literal substring in titles or notes, including tasks completed in the last 30 days. Server: `GET /api/items?q=`. Web: a search box and `/` to focus it. iOS: a read-only search screen. CLI: `rem find <text>`. Telegram: `/find <text>`.
- [x] **Q3. App icon badge** (`server`, `ios`)
  Shows the number of overdue and due-today tasks on the app icon. The app updates it after a full refresh and local changes; reminder pushes include the current count. Keep the device timezone aligned with server `DEFAULT_TIMEZONE`.
- [x] **Q4. Keyboard shortcuts in the browser app** (`web`)
  `n` focuses the capture box, `/` focuses search, `g i` / `g t` go to Inbox / Today, `?` shows the list of shortcuts. Shortcuts are ignored while typing in a text box.
- [x] **Q5. Capture from Siri and the Action Button with a Shortcut** (`docs`)
  The [README](README.md#capture-with-an-apple-shortcut) has a step-by-step recipe that sends text to `POST /api/capture`, including token safety guidance. The proper in-app version is still F8.
- [x] **F1. Pull to refresh in Inbox** (`ios`)
  Inbox uses the same refreshable list view as List Detail.
- [x] **F2. Show and reopen completed tasks** (`ios`)
  Inbox and List Detail have **Show Completed** in their menu. Tap a completed task's checkbox or swipe to mark it not done.
- [x] **F3. Reorder tasks and lists** (`web`, `ios`)
  Drag tasks within a list or between sections; custom lists can also be dragged into order. Both clients now show insertion gaps and name highlights instead of drop rows (see List folders below), plus Move Up/Down menus. Ordering uses the existing `PATCH` `sort_order` calls; Inbox stays pinned and Today stays date ordered. Organization requires a server connection; existing offline complete/snooze/capture behavior is unchanged. Simulator gesture checks covered the earlier drop-row design; the new gap design still needs a check on a device.
- [x] **F5. Today, Inbox, and Quick Capture widgets** (`ios`)
  See the next task or a short list on the Home Screen, check off tasks, or put a count or next task on the Lock Screen. See [widget setup](ios/README.md#home-screen-and-lock-screen-widgets).
- [x] **F9. One-command TestFlight upload** (`ios`)
  `ios/scripts/testflight.sh` tests, sets a build number, archives, and uploads. `ios/scripts/testflight-remote.sh` runs it on the Mac from Linux. See the [iOS README](ios/README.md#upload-to-testflight).
- [x] **List folders** (`server`, `web`, `ios`, `cli`)
  One level of folders for custom lists, mixed in any order with standalone lists. Create, rename, reorder, open/close, and delete them on the browser and iOS. Deleting a folder keeps its lists. Drag shows a gap where the item will land, or highlights the name it will go into; there are no "Drop here" rows. The CLI list stays flat.
- [x] **Flat Inbox and iOS triage** (`server`, `web`, `ios`)
  Inbox has no sections. On iOS, tap a task's title to rename it, or the rest of the row to pick a list (grouped by folder) and then a section. The task leaves Inbox only after the server saves the move.
- [x] **Import from Apple Reminders** (`server`, `ios`)
  A one-time copy of one Apple Reminders list into Inbox, from iOS Settings. See the [iOS README](ios/README.md#import-from-apple-reminders) for what is copied and its limits.

## Remaining ideas

### iOS app

| # | Idea | Help | Effort | Seen in | Notes |
|---|------|------|--------|---------|-------|
| F4 | Notification button tweaks | Medium | Easy | — | Option to require unlocking for **Complete**; add "Snooze 15 min". |
| F6 | Share Extension | High | Medium | Things, Todoist, TickTick | Share a link or text from any app; it becomes a task with the link in the notes. |
| F7 | Background refresh | Medium | Medium | — | Fresher data on open, and queued offline changes go out sooner. |
| F8 | Siri, Action Button, and Shortcuts actions (App Intents) | High | Medium | Things, Todoist, TickTick | "Add task", "Show Today", "Complete task". Uses the Keychain token, so no token is pasted into a Shortcut. |

### Works across the apps

| # | Idea | Help | Effort | Platforms | Seen in | Notes |
|---|------|------|--------|-----------|---------|-------|
| F10 | Daily digest | High | Medium | server, telegram, ios | Todoist, Microsoft To Do | A morning message with today's and overdue tasks, with Done buttons. Needs a "last sent" marker so a restart doesn't send it twice. |
| F11 | Next 7 days view | Medium | Easy | web, ios, cli, telegram | Todoist (Upcoming), TickTick | Tasks grouped by day. `rem week`, `/week`. |
| F12 | Move all overdue to today | Medium | Easy | web, ios, cli | Todoist, Reminders | One tap to clear yesterday's leftovers. |
| F13 | Smart views | Medium | Easy | web, ios, cli | Reminders (Smart Lists), Todoist (Filters) | Built-in "No date", "High priority", and "Scheduled" views. |
| F14 | Date preview when capturing | Medium | Easy | web, ios | Things | Show what the date was understood as, so you can fix it before saving. |
| F15 | Checklists in notes | Medium | Easy | web, ios | Things, Reminders | `- [ ]` lines in the notes show as tappable checkboxes. No database change. |
| F16 | Duplicate a task | Low | Easy | web, ios, cli | Todoist, TickTick | |
| F17 | "This Evening" part of Today | Medium | Easy | web, ios, cli | Things | Tasks due after 6 PM today show in their own group. |
| F18 | Someday | Medium | Easy | server, web, ios, cli | Things | A built-in list for tasks you don't want in Inbox or Today. |
| F19 | Repeating tasks | High | Hard | server, web, ios, cli, telegram | All of them | Needs a new database field. Completing a task creates the next one. Capture would understand "every Monday". |
| F20 | Subtasks | High | Medium | server, web, ios, cli | Todoist, TickTick, Reminders | Needs a new database field. F15 covers most of the need first. |
| F21 | Tags | Medium | Medium | server, web, ios, cli | Todoist, Things, TickTick | `#errand`, `#waiting`, across lists. Needs a new table. |
| F22 | More than one reminder per task | Medium | Medium | server, web, ios | Todoist, Reminders | For example, a heads-up the day before a bill is due. Needs a new table. |
| F23 | Location reminders | Low | Hard | ios, server | Todoist, TickTick | |
| F24 | Focus timer | Low | Medium | ios, web | TickTick | Probably not worth it. |

### Ways to add tasks

| # | Idea | Help | Effort | Platforms | Seen in | Notes |
|---|------|------|--------|-----------|---------|-------|
| C1 | Pipe text into the CLI | Medium | Easy | cli | todo.txt, Taskwarrior | `pbpaste \| rem`, `git log -1 --format=%s \| rem`. |
| C2 | Write in your editor | Medium | Easy | cli | git, jrnl | `rem -e` opens `$EDITOR` for long brain dumps. |
| C3 | Shell completions | Medium | Easy | cli | Taskwarrior | `rem completions zsh`. |
| C4 | Pick a task from a list | Medium | Easy | cli | — | `rem done` with no ID shows a picker. |
| C5 | Bookmarklet | Medium | Easy | web, docs | Todoist web clipper | `/quick-add?q=` already prefills text and keeps the token in the browser. Still needs the bookmarklet and setup instructions to send the page title and link. |
| C6 | Raycast / Alfred command | Medium | Easy | docs | Todoist, Things | Hotkey, type, done. Can read the `rem` settings file. |
| C7 | Email: pick the list from the subject | Low | Easy | email, server | Todoist (address per project) | For example, `[Shopping]` in the subject. |
| C8 | General webhook for automations | Medium | Medium | server | Todoist, Any.do (Zapier, IFTTT) | One endpoint for IFTTT, n8n, Home Assistant, and Slack. Should use its own limited token (see below). |
| C9 | Browser extension | Medium | Medium | new | Todoist, TickTick | Right-click a page or selection to add it. C5 covers most of this. |
| C10 | Code TODO scanner | Medium | Medium | cli | leasot, Todo Tree | `rem scan` sends new `TODO:` comments from a git diff. Sends only the comment, never code. |
| C11 | SMS / WhatsApp | Low | Medium | server | — | Through Twilio. Costs money per message. |
| C12 | Slack / Discord | Low | Medium | new | Todoist, Any.do | Only useful if you live in chat. C8 covers it. |

### Ways to see tasks elsewhere

| # | Idea | Help | Effort | Platforms | Seen in | Notes |
|---|------|------|--------|-----------|---------|-------|
| O1 | Calendar feed | High | Medium | server | Todoist, TickTick | Due tasks show in Apple Calendar and on the Watch. Calendar apps can't send the API token, so the link holds its own long secret that you can replace. |
| O2 | Read-only "today" text | Low | Easy | server, cli | — | For a tmux status bar or a Home Assistant screen. |

## A note on tokens

Today there is one `API_TOKEN` that can do everything. Shortcuts, bookmarks, webhooks, and calendar links would all need to hold a token. Before adding C8 or O1, add limited tokens: one that can only add tasks, and one that can only read. Q5 and C6 use the main token on your own devices, which is fine for now, but keep it out of shared Shortcuts.

## Notes

- Ideas that are already done were left out: swipe to complete, delete, or snooze on iOS, and Snooze / Tomorrow 9 AM in the iOS task actions menu.
- The comparisons with other apps come from their help pages and from memory. Check the details before copying a feature closely.
