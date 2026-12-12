# Daily morning digest

Set `DAILY_DIGEST_TIME=08:00` in the server environment to receive one daily summary in the existing `DEFAULT_TIMEZONE` (for example `America/Los_Angeles`). Use 24-hour `HH:MM`. Blank or unset disables the digest, without disabling ordinary reminders. Restart the server after changing either setting.

The digest goes to the configured Telegram chat and each registered iOS device with APNs enabled; either channel works alone. Configure the [Telegram or APNs credentials](../deploy/README.md) first. On iOS, allow notifications and use an app build that registers the digest buttons.

- **Contents:** Open tasks due before the next local midnight, including overdue tasks from earlier days. Undated, future and completed tasks are excluded. Both groups are counted and shown, even when there is a large backlog. An empty day gets a short “nothing due” message.
- **Telegram:** Up to 20 numbered tasks with individual Done buttons. `/today` also works independently of the digest.
- **iOS:** Expand the notification to see up to four numbered tasks and their **Done #** actions. The numbers refer to the displayed tasks, even if the list has changed since delivery. Tap the alert itself to open Today. Offline completion uses the app’s normal outbox.
- **Timing:** The scheduler checks once a minute. If the server was down at the configured time, it sends on the first eligible tick that local day, not one digest per missed day. A skipped clock time runs after the daylight-saving jump; a repeated clock hour does not send twice.
- **Delivery:** SQLite records the local date per chat/device before contacting the provider, so restarting or running two schedulers cannot duplicate an in-flight send. Explicit failures retry on a subsequent tick without re-sending to successful destinations. Stale APNs tokens are removed. A crash during handoff or a lost provider acknowledgement can mean a missed digest for that destination: an uncertain send is deliberately **not** retried. Keep the existing database volume across restarts.
