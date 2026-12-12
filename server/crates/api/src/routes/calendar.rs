use axum::Router;
use axum::extract::State;
use axum::http::{StatusCode, header};
use axum::response::{IntoResponse, Response};
use axum::routing::get;
use chrono::{DateTime, Utc};
use dane_tasks_shared::{ItemId, Timestamp};

use crate::{AppState, error::ApiError, extract::Path};

pub(super) fn routes() -> Router<AppState> {
    Router::new().route("/calendar/{file}", get(subscription))
}

async fn subscription(
    State(state): State<AppState>,
    Path(file): Path<String>,
) -> Result<Response, ApiError> {
    if !state
        .config
        .calendar_feed_token
        .as_ref()
        .zip(file.strip_suffix(".ics"))
        .is_some_and(|(secret, candidate)| secret.matches(candidate))
    {
        return Ok(StatusCode::NOT_FOUND.into_response());
    }

    let events: Vec<(ItemId, String, Timestamp, Timestamp)> = sqlx::query_as(
        "SELECT id, title, due_at, updated_at FROM items WHERE completed_at IS NULL
         AND due_at IS NOT NULL ORDER BY due_at, id",
    )
    .fetch_all(&state.db)
    .await?;
    let mut body = String::from(
        "BEGIN:VCALENDAR\r\nVERSION:2.0\r\nPRODID:-//Dane Tasks//Tasks//EN\r\nCALSCALE:GREGORIAN\r\nX-WR-CALNAME:Dane Tasks\r\n",
    );
    for (id, title, due, updated) in events {
        body.push_str("BEGIN:VEVENT\r\n");
        line(&mut body, &format!("UID:{id}@dane-tasks"));
        let date = |time| {
            DateTime::<Utc>::from(time)
                .format("%Y%m%dT%H%M%SZ")
                .to_string()
        };
        line(&mut body, &format!("DTSTAMP:{}", date(updated)));
        line(&mut body, &format!("DTSTART:{}", date(due)));
        line(&mut body, &format!("SUMMARY:{}", escape_text(&title)));
        body.push_str("TRANSP:TRANSPARENT\r\nEND:VEVENT\r\n");
    }
    body.push_str("END:VCALENDAR\r\n");
    Ok((
        [
            (header::CONTENT_TYPE, "text/calendar; charset=utf-8"),
            (header::CACHE_CONTROL, "private, no-store"),
            (header::REFERRER_POLICY, "no-referrer"),
        ],
        body,
    )
        .into_response())
}

fn escape_text(value: &str) -> String {
    let mut text = String::new();
    for c in value.replace("\r\n", "\n").chars() {
        match c {
            '\\' => text.push_str("\\\\"),
            ';' => text.push_str("\\;"),
            ',' => text.push_str("\\,"),
            '\r' | '\n' => text.push_str("\\n"),
            '\t' => text.push(c),
            c if !c.is_control() => text.push(c),
            _ => (),
        }
    }
    text
}

// RFC 5545 folds at 75 octets, including the continuation space, between UTF-8 characters.
fn line(output: &mut String, text: &str) {
    let mut width = 0;
    for c in text.chars() {
        if width + c.len_utf8() > 75 {
            output.push_str("\r\n ");
            width = 1;
        }
        output.push(c);
        width += c.len_utf8();
    }
    output.push_str("\r\n");
}
