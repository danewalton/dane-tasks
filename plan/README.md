# Build Plan

Each component has a self-contained plan below so it can be handed directly to a sub-worker.

## Dependency Order

```text
  01 Server Core & DB (Rust)
    ├──► 02 LLM Capture & Channels (Rust)
    ├──► 03 Scheduler & APNs Push (Rust)
    ├──► 04 CLI & Quick Capture (Rust)
    ├──► 05 iOS SwiftUI App (Swift)
    └──► 06 Synology Deployment (Docker / Cloudflare)
```

- **Start with `01`** so the Cargo workspace, shared types, SQLite migrations, and core API exist first.
- **`02`, `03`, `04`, `05`, and `06` can run in parallel** once `01` is merged (or `05` can start immediately against [docs/architecture.md](../docs/architecture.md) using mock data and connect to the live server once `01` lands).

## Components

| # | Plan | Target Path | Tech | Depends On |
| :- | :--- | :--- | :--- | :--- |
| 01 | [Server Core & DB](./01-server-core-and-db.md) | `server/` | Rust (`axum`, `sqlx`, SQLite) | None |
| 02 | [LLM Capture & Channels](./02-llm-capture-and-channels.md) | `server/` | Rust (`reqwest`, Telegram/Email) | 01 |
| 03 | [Scheduler & APNs Push](./03-scheduler-and-apns.md) | `server/` | Rust (`tokio`, HTTP/2, ES256 JWT) | 01 |
| 04 | [CLI & Quick Capture](./04-cli-and-quick-capture.md) | `server/crates/cli/` | Rust (`clap`, `reqwest`) | 01 (and 02 for live capture) |
| 05 | [iOS SwiftUI App](./05-ios-swiftui-app.md) | `ios/` | Swift / SwiftUI / UserNotifications | Contract in `docs/architecture.md` |
| 06 | [Synology Deployment](./06-synology-deployment.md) | `deploy/` | Docker, Compose, `cloudflared` | 01 (final image after 02 & 03) |

## Shared Rules for All Sub-Workers

1. **Follow the shared contract:** Implement against [docs/architecture.md](../docs/architecture.md). If a component needs a schema or API change, update `docs/architecture.md` in the same PR/commit and call it out clearly.
2. **Rust guidelines:** Before writing or modifying any Rust code, read `/home/dawalton/.copilot/references/rust-guidelines.md` in full and check changed Rust code against it before finishing.
3. **Cargo build directory:** Always place Cargo build artifacts and temp files under `/workspace`:
   ```sh
   REPOSITORY_NAME="$(basename -s .git "$(git remote get-url origin 2>/dev/null || git rev-parse --show-toplevel)")"
   CHECKOUT_NAME="$(basename "$(git rev-parse --show-toplevel)")"
   export CARGO_BUILD_ROOT="/workspace/build/cargo/$REPOSITORY_NAME/$CHECKOUT_NAME"
   export CARGO_TARGET_DIR="$CARGO_BUILD_ROOT/target"
   export TMPDIR="$CARGO_BUILD_ROOT/tmp"
   mkdir -p "$CARGO_TARGET_DIR" "$TMPDIR"
   ```
4. **Git commits & branches:**
   - Prefix branches with `users/dane/`.
   - Never add `Co-authored-by: Copilot` or `Copilot-Session:` trailers to commit messages.
5. **Validation:** Run targeted unit/integration tests and `cargo clippy` (for Rust) before handing off.
