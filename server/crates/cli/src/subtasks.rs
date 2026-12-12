use std::io::Write;

use anyhow::Context as _;
use dane_tasks_shared::{ItemId, Subtask, UpdateSubtaskRequest};

use crate::cli::SubtaskAction;
use crate::client::Client;
use crate::short_id::{self, ShortId};

pub(crate) async fn run(
    client: &Client,
    task: &str,
    action: Option<SubtaskAction>,
    out: &mut impl Write,
) -> anyhow::Result<()> {
    let task = task.trim();
    // A full ID also addresses older completed parents absent from /api/state.
    let parent: ItemId = if task.len() == 26 && task.bytes().all(|b| b.is_ascii_alphanumeric()) {
        task.to_ascii_uppercase().into()
    } else {
        let state = client.state().await?;
        short_id::find(&state.items, task)
            .context("cannot find parent task")?
            .id
            .clone()
    };
    let (id, update) = match action.unwrap_or(SubtaskAction::List) {
        SubtaskAction::List => {
            let children = client.subtasks(&parent).await?;
            if children.is_empty() {
                writeln!(out, "No subtasks.")?;
            }
            for child in &children {
                write_subtask(out, child)?;
            }
            return Ok(());
        }
        SubtaskAction::Add { title } => {
            let child = client.add_subtask(&parent, title.join(" ")).await?;
            write_subtask(out, &child)?;
            return Ok(());
        }
        SubtaskAction::Rename { id, title } => (
            id,
            Some(UpdateSubtaskRequest {
                title: Some(title.join(" ")),
                completed: None,
            }),
        ),
        SubtaskAction::Check { id } => (
            id,
            Some(UpdateSubtaskRequest {
                completed: Some(true),
                title: None,
            }),
        ),
        SubtaskAction::Uncheck { id } => (
            id,
            Some(UpdateSubtaskRequest {
                completed: Some(false),
                title: None,
            }),
        ),
        SubtaskAction::Delete { id } => (id, None),
    };
    let children = client.subtasks(&parent).await?;
    let child = short_id::find_by(
        &children,
        &id,
        "run `rem subtask <task>` to see its checklist IDs",
        |c| (c.id.as_str(), c.title.as_str()),
    )?;
    if let Some(update) = update {
        let updated = client.update_subtask(&parent, &child.id, &update).await?;
        write_subtask(out, &updated)?;
    } else {
        client.delete_subtask(&parent, &child.id).await?;
        writeln!(out, "Deleted {}", child.title)?;
    }
    Ok(())
}

fn write_subtask(out: &mut impl Write, child: &Subtask) -> std::io::Result<()> {
    writeln!(
        out,
        "[{}] {}  {}",
        if child.completed { 'x' } else { ' ' },
        ShortId::new(child.id.as_str()),
        child.title
    )
}
