//! Opens the SQLite database and brings its schema up to date.

use std::str::FromStr;
use std::time::Duration;

use sqlx::SqlitePool;
use sqlx::migrate::MigrateError;
use sqlx::sqlite::{SqliteConnectOptions, SqliteJournalMode, SqlitePoolOptions, SqliteSynchronous};

use crate::store;

/// How long a connection waits for another writer to finish before it gives up.
const BUSY_TIMEOUT: Duration = Duration::from_secs(5);

/// Opens a connection pool for `url`, runs pending migrations, and adds the Inbox list if it
/// is missing.
///
/// `url` is a `sqlite://` URL. Add `?mode=rwc` to create the file when it does not exist.
///
/// # Errors
///
/// Returns an error if the URL is invalid, the file cannot be opened, a migration fails, or
/// the Inbox cannot be added.
pub async fn connect(url: &str) -> Result<SqlitePool, DbError> {
    let options = SqliteConnectOptions::from_str(url)
        .map_err(DbError::InvalidUrl)?
        .journal_mode(SqliteJournalMode::Wal)
        .foreign_keys(true)
        .synchronous(SqliteSynchronous::Normal)
        .busy_timeout(BUSY_TIMEOUT);

    let pool = SqlitePoolOptions::new()
        .connect_with(options)
        .await
        .map_err(DbError::Connect)?;

    sqlx::migrate!().run(&pool).await?;
    store::lists::seed_inbox(&pool)
        .await
        .map_err(DbError::Seed)?;

    Ok(pool)
}

/// A failure while opening or preparing the database.
#[derive(Debug, thiserror::Error)]
pub enum DbError {
    #[error("DATABASE_URL is not a valid SQLite URL")]
    InvalidUrl(#[source] sqlx::Error),

    #[error("cannot open the SQLite database")]
    Connect(#[source] sqlx::Error),

    #[error("cannot apply database migrations")]
    Migrate(#[from] MigrateError),

    #[error("cannot create the Inbox list")]
    Seed(#[source] sqlx::Error),
}
