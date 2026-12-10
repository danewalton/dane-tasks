#!/bin/sh
set -eu
umask 077

die() { printf 'error: %s\n' "$*" >&2; exit 1; }
log() { printf '%s %s\n' "$(date -u '+%Y-%m-%dT%H:%M:%SZ')" "$*"; }

[ "$#" -eq 1 ] || die "usage: $0 https://tasks.yourdomain.com"
base_url=${1%/}
case "$base_url" in
    https://?*) ;;
    *) die "provide the public HTTPS URL for the Cloudflare tunnel" ;;
esac

PATH="$PATH:/usr/local/bin:/var/packages/ContainerManager/target/usr/bin"
export PATH
cd "$(dirname "$0")/.."
export APP_IMAGE="${APP_IMAGE:-ghcr.io/danewalton/dane-tasks:stable}"
backup_dir=${NAS_BACKUP_DIR:-/volume1/backups/dane-tasks}
previous_image=dane-tasks:previous

mkdir -p "$backup_dir"
lock="$backup_dir/.auto-update.lock"
mkdir "$lock" || die "cannot acquire $lock (another update may be running)"
partial=
cleanup() {
    if [ -n "$partial" ]; then rm -f "$partial"; fi
    rmdir "$lock"
}
trap cleanup EXIT
trap 'exit 1' HUP INT TERM

compose() { docker compose "$@"; }
health() { docker inspect --format '{{if .State.Health}}{{.State.Health.Status}}{{else}}none{{end}}' "$1"; }
public_health() {
    response=$(curl -fsS --max-time 10 "$base_url/healthz") &&
        [ "$response" = '{"status":"ok"}' ]
}
diagnostics() {
    compose ps app >&2 || true
    compose logs --tail 40 app >&2 || true
}

compose config --quiet
container=$(compose ps -q app)
[ -n "$container" ] || die "no running app; start the Compose project before enabling updates"
[ "$(health "$container")" = healthy ] || die "the current app is not healthy; investigate before updating"
current=$(docker inspect --format '{{.Image}}' "$container")

log "Checking $APP_IMAGE"
compose pull app
candidate=$(docker image inspect --format '{{.Id}}' "$APP_IMAGE")
if [ "$current" = "$candidate" ]; then
    public_health || die "app is healthy locally, but the public /healthz check failed"
    log "Already running $candidate"
    exit 0
fi

# Use SQLite's online backup API so committed data in the WAL is included.
docker pull python:3.13-alpine
partial=$(mktemp "$backup_dir/.tasks-update.XXXXXX")
if ! docker run --rm --network none --log-driver none --user 65532:65532 --volumes-from "$container" \
    python:3.13-alpine python -c '
import shutil
import sqlite3
import sys
from contextlib import closing

path = "/tmp/tasks-backup.db"
with closing(sqlite3.connect("file:/data/tasks.db?mode=ro", uri=True)) as source, \
     closing(sqlite3.connect(path)) as backup:
    source.backup(backup)
    if backup.execute("PRAGMA quick_check").fetchall() != [("ok",)]:
        sys.exit("SQLite backup failed quick_check")
with open(path, "rb") as snapshot:
    shutil.copyfileobj(snapshot, sys.stdout.buffer)
' > "$partial"; then
    die "could not back up SQLite; app was not replaced"
fi
[ -s "$partial" ] || die "SQLite backup was empty"
name=${partial##*.}
backup="$backup_dir/tasks-before-update-$(date -u +%Y%m%dT%H%M%SZ)-$name.db"
mv "$partial" "$backup"
partial=
log "Saved SQLite backup to $backup"

docker image tag "$current" "$previous_image"
log "Replacing app with $candidate (kept previous image as $previous_image)"
if ! compose up -d --no-deps --no-build --pull never app; then
    diagnostics
    die "could not replace app; previous image and backup retained"
fi
container=$(compose ps -q app)
if [ -z "$container" ] || [ "$(docker inspect --format '{{.Image}}' "$container")" != "$candidate" ]; then
    diagnostics
    die "app is not running the expected image"
fi

attempt=0
while [ "$attempt" -lt 36 ]; do
    if [ "$(health "$container")" = healthy ] && public_health; then
        revision=$(docker image inspect --format '{{index .Config.Labels "org.opencontainers.image.revision"}}' "$candidate")
        log "Deployed ${revision:-$candidate}; container and public endpoint are healthy"
        exit 0
    fi
    attempt=$((attempt + 1))
    sleep 5
done
diagnostics
die "new app did not pass health checks; inspect it before rolling back (backup: $backup)"
