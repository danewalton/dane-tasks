use sqlx::SqlitePool;

use dane_tasks_shared::{
    ImportRemindersRequest, ImportRemindersResponse, MAX_REMINDERS_PER_IMPORT, Timestamp,
};

use super::items::{self, NewItem};
use super::{StoreError, begin_write, lists};

/// Longest `installation_id` or `external_id` accepted, in bytes.
const MAX_ID_BYTES: usize = 512;

/// Copies reminders into the Inbox, skipping any already in the import history.
///
/// Everything runs in one write transaction, so history rows and tasks are saved together or
/// not at all, and two imports at once cannot both import the same reminder.
pub(crate) async fn import_reminders(
    pool: &SqlitePool,
    request: ImportRemindersRequest,
) -> Result<ImportRemindersResponse, StoreError> {
    validate(&request)?;

    let mut tx = begin_write(pool).await?;
    let inbox = lists::inbox(&mut tx).await?;
    let mut response = ImportRemindersResponse {
        imported: 0,
        skipped: 0,
        items: Vec::new(),
    };

    for reminder in request.reminders {
        // The write lock is held from BEGIN IMMEDIATE, so nothing can add this row between
        // the check and the insert below.
        let seen: bool = sqlx::query_scalar(
            "SELECT EXISTS (
                 SELECT 1 FROM reminder_imports WHERE installation_id = ? AND external_id = ?
             )",
        )
        .bind(&request.installation_id)
        .bind(&reminder.external_id)
        .fetch_one(&mut *tx)
        .await?;
        if seen {
            response.skipped += 1;
            continue;
        }

        let item = items::insert(
            &mut tx,
            NewItem {
                list_id: inbox.id.clone(),
                section_id: None,
                title: reminder.title,
                notes: reminder.notes.unwrap_or_default(),
                raw_input: None,
                due_at: reminder.due_at,
                recurrence: None,
                remind_at: None,
                priority: reminder.priority.unwrap_or_default(),
            },
        )
        .await?;

        sqlx::query(
            "INSERT INTO reminder_imports (installation_id, external_id, item_id, imported_at)
             VALUES (?, ?, ?, ?)",
        )
        .bind(&request.installation_id)
        .bind(&reminder.external_id)
        .bind(&item.id)
        .bind(Timestamp::now())
        .execute(&mut *tx)
        .await?;

        response.imported += 1;
        response.items.push(item);
    }

    tx.commit().await?;
    Ok(response)
}

/// Rejects the whole request if any field is invalid, before anything is saved.
fn validate(request: &ImportRemindersRequest) -> Result<(), StoreError> {
    if request.reminders.len() > MAX_REMINDERS_PER_IMPORT {
        return Err(StoreError::Invalid(
            "at most 100 reminders can be imported at once",
        ));
    }
    if !valid_id(&request.installation_id) {
        return Err(StoreError::Invalid(
            "installation_id must not be blank or longer than 512 bytes",
        ));
    }
    for reminder in &request.reminders {
        if !valid_id(&reminder.external_id) {
            return Err(StoreError::Invalid(
                "external_id must not be blank or longer than 512 bytes",
            ));
        }
        if reminder.title.trim().is_empty() {
            return Err(StoreError::Invalid("title must not be empty"));
        }
    }
    Ok(())
}

/// IDs are compared exactly, so they are checked but never trimmed.
fn valid_id(id: &str) -> bool {
    !id.trim().is_empty() && id.len() <= MAX_ID_BYTES
}
