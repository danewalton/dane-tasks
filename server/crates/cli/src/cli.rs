//! Command-line arguments.

use clap::{Parser, Subcommand};

use crate::snooze::Snooze;

const AFTER_HELP: &str = "\
Examples:
  rem buy milk tomorrow                 Capture text (same as `rem add ...`)
  rem water plants every Monday         Capture a weekly task; Done creates the next one
  rem add today call mom                Use `add` when the text starts with a command name
  rem today                             Overdue items and items due today
  rem find buy milk                     Search titles and notes across all lists
  rem done 7xwb4n                       Complete an item by its short ID
  rem snooze 7xwb 2h                    Snooze for 30m, 2h, 1d, or until tomorrow 09:00

Short IDs are the first 6 characters of the random part of an item's ID (its ULID). Any
start of that part, or the full ID, works; if it matches more than one open item, `rem`
lists them so you can type more characters.

Settings come from ~/.config/dane-tasks/config.toml (written by `rem init`) and can be
overridden with DANE_TASKS_URL, DANE_TASKS_TOKEN, and DANE_TASKS_TZ.";

/// Capture and manage dane-tasks reminders from the terminal.
#[derive(Debug, Parser)]
#[command(
    name = "rem",
    version,
    after_help = AFTER_HELP,
    args_conflicts_with_subcommands = true,
    arg_required_else_help = true,
    // Frees `help` so `rem help mom move` captures text. `rem --help` still works.
    disable_help_subcommand = true
)]
pub(crate) struct Cli {
    #[command(subcommand)]
    pub(crate) command: Option<Command>,

    /// Text to capture, when the first word is not a command.
    #[arg(
        value_name = "TEXT",
        trailing_var_arg = true,
        allow_hyphen_values = true
    )]
    pub(crate) text: Vec<String>,
}

#[derive(Debug, Subcommand)]
pub(crate) enum Command {
    /// Capture text as one or more items. Use this when the text starts with a command name.
    Add {
        #[arg(
            value_name = "TEXT",
            required = true,
            trailing_var_arg = true,
            allow_hyphen_values = true
        )]
        text: Vec<String>,
    },

    /// Delete the items created by the last capture.
    Undo,

    /// Show overdue items and items due today.
    Today,

    /// Search titles and notes in all lists, including tasks completed in the last 30 days.
    Find {
        /// Literal text to find. Several words are joined with spaces.
        #[arg(
            value_name = "TEXT",
            required = true,
            trailing_var_arg = true,
            allow_hyphen_values = true
        )]
        text: Vec<String>,
    },

    /// Show open items in the Inbox.
    Inbox,

    /// Show all lists, or the sections and open items of one list.
    Ls {
        /// List name, ignoring case. Several words are joined with spaces.
        #[arg(value_name = "LIST")]
        list: Vec<String>,
    },

    /// Mark an item as done.
    Done {
        /// Short ID shown by `rem today` or `rem ls`, or the full ID.
        id: String,
    },

    /// Remind again later.
    Snooze {
        /// Short ID shown by `rem today` or `rem ls`, or the full ID.
        id: String,

        /// 30m, 2h, 1d, or `tomorrow` (09:00 in your time zone).
        duration: Snooze,
    },

    /// Show or change a task's ordered checklist.
    Subtask {
        /// Parent task's short or full ID.
        task: String,

        #[command(subcommand)]
        action: Option<SubtaskAction>,
    },

    /// Ask for the server URL, token, and time zone, check them, and save them.
    Init,
}

#[derive(Debug, Subcommand)]
pub(crate) enum SubtaskAction {
    /// Show all subtasks in creation order (the default).
    List,
    /// Append an unchecked subtask.
    Add {
        #[arg(required = true, trailing_var_arg = true, allow_hyphen_values = true)]
        title: Vec<String>,
    },
    /// Rename a subtask, retaining its checked state.
    Rename {
        id: String,
        #[arg(required = true, trailing_var_arg = true, allow_hyphen_values = true)]
        title: Vec<String>,
    },
    /// Check a subtask without completing its parent.
    Check { id: String },
    /// Uncheck a subtask.
    Uncheck { id: String },
    /// Remove one subtask.
    Delete { id: String },
}

#[cfg(test)]
mod tests {
    use clap::{CommandFactory as _, Parser as _};

    use super::{Cli, Command};
    use crate::snooze::Snooze;

    fn parse(args: &[&str]) -> Cli {
        Cli::try_parse_from(std::iter::once("rem").chain(args.iter().copied()))
            .unwrap_or_else(|error| panic!("{args:?} should parse: {error}"))
    }

    #[test]
    fn definition_is_valid() {
        Cli::command().debug_assert();
    }

    #[test]
    fn free_text_and_add_capture_even_command_words() {
        let cli = parse(&["buy", "milk", "--fast", "-2"]);
        assert!(cli.command.is_none());
        assert_eq!(cli.text, ["buy", "milk", "--fast", "-2"]);

        let cli = parse(&["help", "mom", "move"]);
        assert_eq!(cli.text, ["help", "mom", "move"]);

        let cli = parse(&["add", "today", "buy", "milk"]);
        match cli.command {
            Some(Command::Add { text }) => assert_eq!(text, ["today", "buy", "milk"]),
            other => panic!("expected add, got {other:?}"),
        }
    }

    #[test]
    fn commands_parse() {
        assert!(matches!(parse(&["today"]).command, Some(Command::Today)));

        match parse(&["snooze", "7xwb", "tomorrow"]).command {
            Some(Command::Snooze { id, duration }) => {
                assert_eq!(id, "7xwb");
                assert_eq!(duration, Snooze::TomorrowMorning);
            }
            other => panic!("expected snooze, got {other:?}"),
        }

        let result = Cli::try_parse_from(["rem", "snooze", "7xwb", "soon"]);
        assert!(result.is_err(), "{result:?}");
    }

    #[test]
    fn find_accepts_multiword_and_literal_text_but_requires_an_argument() {
        for words in [
            vec!["buy", "milk", "--today"],
            vec!["buy milk --today"],
            vec!["50%_+&?#\\\"牛奶"],
        ] {
            let args: Vec<&str> = std::iter::once("find")
                .chain(words.iter().copied())
                .collect();
            match parse(&args).command {
                Some(Command::Find { text }) => assert_eq!(text, words),
                other => panic!("expected find, got {other:?}"),
            }
        }
        assert!(Cli::try_parse_from(["rem", "find"]).is_err());
        match parse(&["add", "find", "milk"]).command {
            Some(Command::Add { text }) => assert_eq!(text, ["find", "milk"]),
            other => panic!("expected add, got {other:?}"),
        }
    }
}
