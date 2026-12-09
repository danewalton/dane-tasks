//! Turns Ctrl+C and `docker stop` into a cancellation token.

use std::io;

use tokio::signal::unix::{SignalKind, signal};
use tokio_util::sync::CancellationToken;

/// Returns a token that is cancelled when the process gets SIGINT (Ctrl+C) or SIGTERM
/// (`docker stop`).
///
/// This starts a small background task that waits for either signal. When the token is
/// cancelled, the HTTP server stops accepting connections and finishes the requests in
/// progress. Background tasks should watch `child_token()` and stop as well.
///
/// Must be called inside the Tokio runtime.
///
/// # Errors
///
/// Returns an error if a signal handler cannot be installed.
pub fn cancel_on_signal() -> io::Result<CancellationToken> {
    // Install both handlers now, so a failure is reported at startup instead of later
    // looking like a shutdown request.
    let mut interrupt = signal(SignalKind::interrupt())?;
    let mut terminate = signal(SignalKind::terminate())?;

    let token = CancellationToken::new();
    let cancel = token.clone();
    tokio::spawn(async move {
        let name = tokio::select! {
            _ = interrupt.recv() => "SIGINT",
            _ = terminate.recv() => "SIGTERM",
        };
        tracing::info!(signal = name, "shutting down");
        cancel.cancel();
    });

    Ok(token)
}
