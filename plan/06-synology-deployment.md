# Plan 06: Synology NAS Deployment & Cloudflare Tunnel

## Goal

Package the Rust server into a small, secure multi-stage Docker image and provide a ready-to-run Synology Container Manager (`docker-compose.yml`) setup with Cloudflare Tunnel so it works from anywhere (including locked-down work computers) with zero open router ports.

## Prerequisites

- Builds the Rust server from [Plan 01](./01-server-core-and-db.md) (and includes [Plan 02](./02-llm-capture-and-channels.md) and [Plan 03](./03-scheduler-and-apns.md) once merged).
- Follow env vars in [docs/architecture.md](../docs/architecture.md).

## Proposed Layout

```text
deploy/
├── Dockerfile              # Multi-stage build (rust builder → distroless/debian-slim runtime)
├── docker-compose.yml      # `app` + `cloudflared` services
├── .env.example            # Documented template for all env vars
└── README.md               # Step-by-step Synology + Cloudflare + APNs setup guide
```

## Requirements

1. **Multi-Stage `Dockerfile`:**
   - Support both `linux/amd64` (Intel/AMD Synology models) and `linux/arm64` (ARM Synology models) via `docker buildx`.
   - Runtime image includes CA certificates (required for HTTPS calls to LLM API and Apple APNs) and runs as a non-root user.
   - Include a Docker `HEALTHCHECK` hitting `http://127.0.0.1:8080/healthz`.
2. **`docker-compose.yml`:**
   - **`app` service:**
     - Mounts `${DATA_DIR:-/volume1/docker/dane-tasks/data}:/data` for SQLite DB (`tasks.db`, WAL/SHM files) and the Apple `.p8` key (`/data/AuthKey.p8`, read-only permissions).
     - `restart: unless-stopped`.
     - Does **not** expose public ports by default (only reachable on the internal Compose network by `cloudflared`, with optional `127.0.0.1:8080:8080` for local NAS debugging).
   - **`cloudflared` service:**
     - Uses `cloudflare/cloudflared:latest` with `tunnel --no-autoupdate run --token ${CLOUDFLARE_TUNNEL_TOKEN}`.
     - Routes `tasks.yourdomain.com` → `http://app:8080`.
3. **`.env.example` & `deploy/README.md`:**
   - Clear checklist for:
     - Generating `API_TOKEN` (`openssl rand -hex 32`).
     - Creating the Apple APNs `.p8` key and placing it at `/volume1/docker/dane-tasks/data/AuthKey.p8` with `chmod 600`.
     - Setting up the Cloudflare Tunnel route and (optionally) Cloudflare Access policy for `/quick-add` while allowing `/api/*` with bearer auth.
     - Setting up Synology Hyper Backup or a daily SQLite `.backup` cron task so WAL backups are consistent.
     - Smoke-test `curl` commands for `/healthz`, `/api/state`, `/api/capture`, and `/api/devices/test-push`.

## Acceptance Criteria

- [ ] `docker build` succeeds cleanly and produces a minimal image.
- [ ] `docker compose config` validates with `.env.example`.
- [ ] Container starts locally, creates `/data/tasks.db`, passes healthcheck, and survives restart without losing data.
