//! `rem`: capture and manage dane-tasks reminders from the terminal.

use std::process::ExitCode;

use clap::Parser as _;

use crate::cli::Cli;

mod cli;
mod client;
mod commands;
mod config;
mod init;
mod render;
mod short_id;
mod snooze;
mod subtasks;
mod undo;

#[tokio::main(flavor = "current_thread")]
async fn main() -> ExitCode {
    let cli = Cli::parse();
    match commands::run(cli).await {
        Ok(()) => ExitCode::SUCCESS,
        Err(error) => {
            eprintln!("error: {error:#}");
            ExitCode::FAILURE
        }
    }
}
