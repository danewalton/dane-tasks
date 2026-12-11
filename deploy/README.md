# Deploy dane-tasks on a Synology NAS

This folder runs the dane-tasks server on a Synology NAS with Container Manager and makes it reachable from anywhere through a Cloudflare Tunnel. No router ports are opened.

| File | What it is |
| :--- | :--- |
| `Dockerfile` | Builds the server image. The build context is the repository root. |
| `docker-compose.yml` | Runs `app` (the server) and `cloudflared` (the tunnel). |
| `.env.example` | Template for every setting. Copy it to `.env`. |

How it fits together:

```text
iPhone / CLI / browser ──HTTPS──► Cloudflare ──tunnel──► cloudflared ──► http://app:8080
                                                                       (private Compose network)
```

## About the image

- Small runtime (about 31 MB): `gcr.io/distroless/cc-debian12:nonroot` with glibc, CA certificates (for the LLM API and Apple push), and time zone data. There is no shell.
- Runs as user and group **65532** (`nonroot`), not root.
- Stores everything in `/data`: `tasks.db`, its `tasks.db-wal` and `tasks.db-shm` files, and `AuthKey.p8`.
- Listens on port 8080. The defaults are `BIND_ADDR=0.0.0.0:8080` and `DATABASE_URL=sqlite:///data/tasks.db?mode=rwc` (`mode=rwc` creates the database on first start).
- Health check: a 1.2 MB static busybox `wget` calls `http://127.0.0.1:8080/healthz` every 30 seconds. Distroless has no curl or wget, and this avoids adding a health-check mode to the server. A `debian:bookworm-slim` image with curl would be about 3 times larger.

## 1. Prepare the NAS

1. Install **Container Manager** from Package Center.
2. Turn on SSH (Control Panel > Terminal & SNMP) and sign in as an admin user.
3. Put the repository on the NAS, for example in `/volume1/docker/dane-tasks/repo`:

   ```sh
   cd /volume1/docker/dane-tasks
   git clone <repo-url> repo
   ```

   If `git` is not installed, download the repository as a zip and unpack it there with File Station.

4. Create the data folder and give it to the container user. Do this **before** the first start; otherwise Docker creates the folder as `root` and the server cannot create `tasks.db`.

   ```sh
   sudo mkdir -p /volume1/docker/dane-tasks/data
   sudo chown 65532:65532 /volume1/docker/dane-tasks/data
   sudo chmod 700 /volume1/docker/dane-tasks/data
   ```

## 2. Fill in `.env`

```sh
cd /volume1/docker/dane-tasks/repo/deploy
cp .env.example .env
chmod 600 .env
```

Edit `.env`:

- `API_TOKEN`: create it with `openssl rand -hex 32`. Every `/api/*` call sends it as `Authorization: Bearer <API_TOKEN>`.
- `LLM_API_BASE`, `LLM_API_KEY`, and optionally `LLM_MODEL`: your OpenAI-compatible API.
- `DEFAULT_TIMEZONE`: your IANA time zone, for example `America/Los_Angeles`.
- `CLOUDFLARE_TUNNEL_TOKEN`: see step 4.
- Leave Telegram and email blank unless you use them. Each group must be fully set or fully blank, or the server stops at startup and names the missing setting.

Compose reads `$` in a value as a variable, so put single quotes around a value that contains `$`.

## 3. Apple push key (optional)

1. In the Apple Developer portal, go to Certificates, Identifiers & Profiles > Keys, create a key with **Apple Push Notifications service (APNs)**, and download `AuthKey_<KEYID>.p8`. Apple lets you download it only once.
2. Copy it to the NAS as `AuthKey.p8` in the data folder and lock it down:

   ```sh
   sudo cp AuthKey_ABC123DEFG.p8 /volume1/docker/dane-tasks/data/AuthKey.p8
   sudo chown 65532:65532 /volume1/docker/dane-tasks/data/AuthKey.p8
   sudo chmod 600 /volume1/docker/dane-tasks/data/AuthKey.p8
   ```

3. In `.env`, set:

   ```sh
   APNS_KEY_PATH=/data/AuthKey.p8
   APNS_KEY_ID=ABC123DEFG      # the Key ID shown next to the key
   APNS_TEAM_ID=TEAM123456     # your Team ID
   APNS_BUNDLE_ID=com.example.danetasks
   ```

With `APNS_KEY_PATH` blank, push is off and `POST /api/devices/test-push` returns `503 apns_disabled`.

## 4. Cloudflare Tunnel

1. In Cloudflare Zero Trust, go to Networks > Tunnels > **Create a tunnel**, choose **Cloudflared**, and name it `dane-tasks`.
2. On the install page, copy the token (the long value after `--token`) into `CLOUDFLARE_TUNNEL_TOKEN` in `.env`. You do not need to run the install command.
3. Add a **public hostname**:
   - Subdomain/domain: `tasks.yourdomain.com`
   - Service: `HTTP`, URL: `app:8080`

   `app` is the Compose service name. `cloudflared` reaches it over the private Compose network, so the app needs no published port.

### Cloudflare Access for the browser pages (optional)

Cloudflare Access puts a login page in front of a path. Use it only for the browser pages, `/quick-add` and `/app`:

1. Zero Trust > Access > Applications > **Add an application** > Self-hosted.
2. Domain `tasks.yourdomain.com`, path `quick-add`. Add a second destination with path `app`.
3. Add a policy that allows only your email address.

Do **not** put Access in front of `/api/*`, `/api/webhooks/*`, or `/healthz`. The iOS app and the CLI use the bearer token, and Telegram and the email worker cannot sign in to Access. Those routes check their own token or secret.

## 5. Start it

In Container Manager: **Project** > **Create**, name `dane-tasks`, path `/volume1/docker/dane-tasks/repo/deploy`, and choose "Use existing docker-compose.yml". Container Manager builds the image and starts both containers.

Or over SSH:

```sh
cd /volume1/docker/dane-tasks/repo/deploy
sudo docker compose up -d --build
sudo docker compose ps          # app should show "healthy"
sudo docker compose logs -f app
```

`cloudflared` waits until `app` is healthy. Building on the NAS compiles Rust and can take 10 to 30 minutes on a small NAS. To skip that, build on another computer (step 8) and set `APP_IMAGE` in `.env`.

## 6. Smoke test

Run these from any computer. Set your hostname and token first:

```sh
export BASE=https://tasks.yourdomain.com
export TOKEN=<your API_TOKEN>

# Health (no token needed) -> {"status":"ok"}
curl -sS "$BASE/healthz"

# What's running (no token needed) -> version, git commit, newest database migration
curl -sS "$BASE/version"

# Full state -> lists (with Inbox), sections, items, server_time
curl -sS -H "Authorization: Bearer $TOKEN" "$BASE/api/state"

# Natural-language capture -> 201 with the created items
curl -sS -X POST "$BASE/api/capture" \
  -H "Authorization: Bearer $TOKEN" -H "Content-Type: application/json" \
  -d '{"text":"remind me tomorrow 9am to test dane-tasks","timezone":"America/Los_Angeles","source":"cli"}'

# Test push to every registered iPhone -> {"sent":1,"failed":0,"removed":0}
# Returns 503 apns_disabled if APNs is not set up.
curl -sS -X POST "$BASE/api/devices/test-push" -H "Authorization: Bearer $TOKEN"
```

A request without the token must return `401`. To test on the NAS without the tunnel, uncomment the `127.0.0.1:8080:8080` port in `docker-compose.yml`, run `sudo docker compose up -d`, and use `BASE=http://127.0.0.1:8080` over SSH.

## 7. Backups

SQLite in WAL mode keeps recent changes in `tasks.db-wal`. Copying `tasks.db` alone while the server runs can give a backup that is missing changes or is damaged. Make a consistent copy with SQLite's `.backup` command, then back up that copy.

Daily task: Control Panel > Task Scheduler > Create > Scheduled Task > User-defined script, user `root`, daily. Script:

```sh
export PATH="$PATH:/usr/local/bin"   # where DSM installs docker
DATA=/volume1/docker/dane-tasks/data
DEST=/volume1/backups/dane-tasks
mkdir -p "$DEST"
docker run --rm -v "$DATA":/data -v "$DEST":/backup alpine:3 sh -c \
  'apk add --no-cache sqlite >/dev/null && sqlite3 /data/tasks.db ".backup /backup/tasks-$(date +%F).db"'
# Opening the database as root can create root-owned -wal/-shm files if the app is stopped.
chown 65532:65532 "$DATA"/tasks.db*
# Keep 30 days.
find "$DEST" -name 'tasks-*.db' -mtime +30 -delete
```

`.backup` is safe while the server is running. Then point **Hyper Backup** at `/volume1/backups/dane-tasks` (and at `data/AuthKey.p8` and `deploy/.env`, which hold your keys) to copy them off the NAS. Do not rely on Hyper Backup of the live `tasks.db` alone.

To restore: stop the app (`sudo docker compose stop app`), copy a backup over `data/tasks.db`, delete `data/tasks.db-wal` and `data/tasks.db-shm`, run `sudo chown 65532:65532 data/tasks.db`, and start the app.

## 8. Upgrade

### Automatic updates from GHCR

The [publish workflow](../.github/workflows/publish-server.yml) runs the Rust and browser checks, then publishes `linux/amd64` and `linux/arm64` images on pushes to `main`. It gives each build a `sha-<commit>` tag and moves `stable` to the tested build if it is still the tip of `main`. The NAS pulls `stable` over HTTPS; GitHub does not need to reach your NAS.

1. **Publish the first image.** Merge the workflow to `main`, or run **Publish server image** on `main` from the Actions tab. Confirm that `ghcr.io/danewalton/dane-tasks:stable` exists. Keep the package private unless you intend to distribute the image publicly. If an existing package rejects the workflow's built-in token, grant the repository write access in the package's **Manage Actions access** settings.
2. **Set up the NAS once.** Update the NAS checkout to include `deploy/scripts/auto-update.sh`, and keep the current Compose project running and healthy. Set `APP_IMAGE=ghcr.io/danewalton/dane-tasks:stable` in its existing `.env` so manual Compose commands use the same release channel. Don't change the data directory, app secrets, or tunnel configuration. For a private package, run `docker login ghcr.io` as the account that will run the scheduled task, using a GitHub PAT (classic) with only `read:packages` and access to the package. Protect that account's Docker credential store; don't put the credential in `.env`, the task, or Git. Public packages don't need a registry login.
3. **Run it once manually on the NAS**, as the same account that will run it on a schedule:

   ```sh
   /bin/sh /volume1/docker/dane-tasks/repo/deploy/scripts/auto-update.sh https://tasks.yourdomain.com
   ```

4. **Schedule that same command** in DSM under **Control Panel → Task Scheduler → Create → Scheduled Task → User-defined script**. Run it every five minutes (or the shortest interval you prefer) as a user that can run Docker and write the backup directory. If you choose `root`, the registry login must also be set up for `root`. Enable DSM's run results or failure notifications so you can see if an update fails while you're away.

The updater compares the pulled image with the running one and skips replacements when they match. On a change, it first makes and checks a SQLite backup (including changes in the WAL), tags the old image `dane-tasks:previous`, then replaces only `app`. It checks both the container and the tunnel's public `/healthz`. `cloudflared` is not restarted, but requests may briefly fail while the app restarts.

Backups go to `/volume1/backups/dane-tasks` by default, alongside the daily backups in step 7. Point Hyper Backup at that directory and keep it private. Set `NAS_BACKUP_DIR` to use a different absolute directory, or set `APP_IMAGE` in the task's environment to deploy from a different registry or channel (the script defaults to this repo's `stable`). Keep one scheduled task per project using the same backup directory. If an interrupted run leaves `.auto-update.lock` behind, remove that empty directory **only after checking that no update is still running**.

**If an update fails:** Pause the DSM task and check its output and `docker compose logs app`. The updater never restores the database or rolls back automatically. If you've verified the previous app can read the updated schema, use the retained image from the Compose directory:

```sh
APP_IMAGE=dane-tasks:previous docker compose up -d --no-deps --no-build --pull never app
```

Keep the task paused until a fixed release is available. If a database restore is necessary, save the live database first and follow step 7: restoring a pre-update copy can discard changes made after that backup.

### Upgrading to the folders release

This release changes the database: it adds list folders and the Apple Reminders import history, and it removes Inbox sections. Tasks in those sections, including old completed ones, stay in Inbox in the same order; only the section headings go away. This can't be undone without a backup.

1. **Back up first.** Run the backup script from step 7 and check that the new file is there. The automatic updater also makes a backup, but keep your own copy of `tasks.db` from before this upgrade.
2. **Upgrade the server before the apps.** Update the server, then open `/app` in the browser, then install the new iOS build. Older iOS builds keep working against the new server, but they don't show folders and still show Inbox section names they have cached until they refresh. The new iOS build needs the new server for folders, triage, and import. To check that the new server is running, open `/version`: `schema_version` should be `20261211130000` or later. A server older than this release has no `/version` page and returns 404.
3. If the upgraded server won't start, check `docker compose logs app`. To go back, restore the backup from step 1 **and** the previous image together: the old app can't use the upgraded database.

### Manual upgrade

```sh
cd /volume1/docker/dane-tasks/repo
# Run the backup script from step 7 first.
git pull
cd deploy
sudo GIT_COMMIT=$(git rev-parse HEAD) docker compose up -d --build
sudo docker compose ps
```

The server applies database migrations at startup. Also compare `.env` with `.env.example` for new settings. To update `cloudflared`, run `sudo docker compose pull cloudflared && sudo docker compose up -d`.

### Build on another computer (multi-arch)

The Dockerfile cross-compiles, so one amd64 or arm64 computer can build both Intel/AMD (`linux/amd64`) and ARM (`linux/arm64`) Synology images without emulation. Run from the repository root:

```sh
docker buildx create --name dane-tasks --use   # once; the default driver cannot push multi-arch
docker buildx build -f deploy/Dockerfile \
  --build-arg GIT_COMMIT=$(git rev-parse HEAD) \
  --platform linux/amd64,linux/arm64 \
  -t ghcr.io/<you>/dane-tasks:latest --push .
```

Then set `APP_IMAGE=ghcr.io/<you>/dane-tasks:latest` in `.env` and run `sudo docker compose pull app && sudo docker compose up -d` on the NAS. Without a registry, build one platform and copy it over:

```sh
docker buildx build -f deploy/Dockerfile --build-arg GIT_COMMIT=$(git rev-parse HEAD) \
  --platform linux/amd64 -t dane-tasks:latest --load .
docker save dane-tasks:latest | gzip > dane-tasks.tar.gz
# On the NAS:
sudo docker load < dane-tasks.tar.gz && sudo docker compose up -d --no-build
```

`GIT_COMMIT` only labels the build, so `/version` can show which commit is running. Without it, `/version` shows `"commit": "unknown"`. Images from the GitHub workflow set it automatically.

Check your NAS CPU with `uname -m`: `x86_64` means `linux/amd64`, `aarch64` means `linux/arm64`.

## Troubleshooting

- **`unable to open database file`**: the data folder is not owned by 65532. Run the `chown` from step 1.
- **App keeps restarting**: `sudo docker compose logs app` names the missing or invalid setting.
- **Tunnel shows 502**: the public hostname service must be `http://app:8080`, and `app` must be healthy.
- **Rust version**: the builder image tag (`RUST_VERSION` in the Dockerfile) should match `server/rust-toolchain.toml`. If they differ, the build downloads the pinned version.
