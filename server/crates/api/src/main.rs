use anyhow::Context as _;
use tokio::net::TcpListener;
use tracing_subscriber::EnvFilter;

use dane_tasks_api::{AppState, Config, apns, db, router, scheduler, shutdown};

#[tokio::main]
async fn main() -> anyhow::Result<()> {
    tracing_subscriber::fmt()
        .with_env_filter(
            EnvFilter::try_from_default_env().unwrap_or_else(|_| EnvFilter::new("info")),
        )
        .init();

    let config = Config::from_env().context("invalid configuration")?;
    let pool = db::connect(&config.database_url)
        .await
        .context("cannot prepare the database")?;
    let push = apns::sender_from_config(config.apns.as_ref())
        .await
        .context("cannot set up APNs push notifications")?;
    let shutdown = shutdown::cancel_on_signal().context("cannot listen for shutdown signals")?;

    let listener = TcpListener::bind(config.bind_addr)
        .await
        .with_context(|| format!("cannot listen on {}", config.bind_addr))?;
    tracing::info!(addr = %listener.local_addr()?, "listening");

    let state = AppState::new(pool, config).with_push(push);

    // Start background tasks here. Give each one `state.clone()` and `shutdown.child_token()`,
    // and wait for them to finish before closing the database below.
    let scheduler = scheduler::spawn(&state, shutdown.child_token());
    let digest = scheduler::spawn_digest(&state, shutdown.child_token());

    let served = axum::serve(listener, router(state.clone()))
        .with_graceful_shutdown(shutdown.clone().cancelled_owned())
        .await
        .context("HTTP server failed");

    // Also stops background tasks when the server failed instead of getting a signal.
    shutdown.cancel();
    if let Some(scheduler) = scheduler
        && let Err(error) = scheduler.await
    {
        tracing::error!(%error, "reminder scheduler task failed");
    }
    if let Some(digest) = digest
        && let Err(error) = digest.await
    {
        tracing::error!(%error, "daily digest task failed");
    }

    state.db.close().await;
    served
}
