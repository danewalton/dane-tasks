//! `rem init`: asks for settings, checks them against the server, and saves them.

use std::io::{self, BufRead, Write};

use anyhow::Context as _;

use crate::client::Client;
use crate::config::{self, Config, FileConfig, Paths, Token};

/// Runs the interactive setup. Nothing is saved unless the server accepts the settings.
///
/// # Errors
///
/// Fails if input ends early, the settings are invalid, the server cannot be reached or
/// rejects the token, or the file cannot be written.
pub(crate) async fn run(
    paths: &Paths,
    input: &mut impl BufRead,
    out: &mut impl Write,
) -> anyhow::Result<()> {
    let path = &paths.config_file;
    let current = FileConfig::load_from_disk(path)?;
    let default_timezone = match &current.timezone {
        Some(name) => name.clone(),
        None => config::system_default_timezone(config::detect_system_timezone())
            .name()
            .to_owned(),
    };

    let answers = prompt_settings(input, out, &current, &default_timezone)
        .context("cannot read the answers")?;
    // Environment variables are ignored here so the file gets exactly what was typed.
    let config = Config::resolve(answers, |_| None, None, path)?;

    let client = Client::new(&config)?;
    client
        .health()
        .await
        .with_context(|| format!("{} did not answer /healthz", config.url))?;
    client
        .state()
        .await
        .context("the server did not accept the token")?;

    let saved = FileConfig {
        url: Some(config.url.clone()),
        token: Some(config.token.clone()),
        timezone: Some(config.timezone.name().to_owned()),
    };
    saved.save_to_disk(path)?;
    writeln!(
        out,
        "Connected to {}. Saved {}. Try `rem today`.",
        config.url,
        path.display()
    )?;
    Ok(())
}

/// Asks for each setting. An empty answer keeps the current value.
fn prompt_settings(
    input: &mut impl BufRead,
    out: &mut impl Write,
    current: &FileConfig,
    default_timezone: &str,
) -> io::Result<FileConfig> {
    let url = match &current.url {
        Some(url) => {
            ask(input, out, &format!("Server URL [{url}]: "))?.or_else(|| Some(url.clone()))
        }
        None => Some(ask_until_answered(
            input,
            out,
            "Server URL (https://...): ",
        )?),
    };

    let token = match &current.token {
        Some(token) => ask(input, out, "API token [keep current]: ")?
            .map(Token::from)
            .or_else(|| Some(token.clone())),
        None => Some(Token::from(ask_until_answered(input, out, "API token: ")?)),
    };

    let timezone = ask(input, out, &format!("Time zone [{default_timezone}]: "))?
        .unwrap_or_else(|| default_timezone.to_owned());

    Ok(FileConfig {
        url,
        token,
        timezone: Some(timezone),
    })
}

/// Prints `question` and returns the trimmed answer, or `None` for an empty line.
fn ask(
    input: &mut impl BufRead,
    out: &mut impl Write,
    question: &str,
) -> io::Result<Option<String>> {
    write!(out, "{question}")?;
    out.flush()?;

    let mut line = String::new();
    if input.read_line(&mut line)? == 0 {
        return Err(io::Error::new(
            io::ErrorKind::UnexpectedEof,
            "input ended before setup finished",
        ));
    }
    let answer = line.trim();
    Ok((!answer.is_empty()).then(|| answer.to_owned()))
}

fn ask_until_answered(
    input: &mut impl BufRead,
    out: &mut impl Write,
    question: &str,
) -> io::Result<String> {
    loop {
        if let Some(answer) = ask(input, out, question)? {
            return Ok(answer);
        }
    }
}

#[cfg(test)]
mod tests {
    use std::io::{Cursor, ErrorKind};

    use super::prompt_settings;
    use crate::config::{FileConfig, Token};

    #[test]
    fn empty_answers_keep_current_values() {
        let current = FileConfig {
            url: Some("https://old.example.com".to_owned()),
            token: Some(Token::from("old-token".to_owned())),
            timezone: Some("Europe/Berlin".to_owned()),
        };
        let mut out = Vec::new();

        let answers = prompt_settings(
            &mut Cursor::new("\n\n\n"),
            &mut out,
            &current,
            "Europe/Berlin",
        )
        .expect("answers read");

        assert_eq!(answers, current);
        let prompts = String::from_utf8(out).expect("UTF-8");
        assert!(
            !prompts.contains("old-token"),
            "token was printed: {prompts}"
        );
    }

    #[test]
    fn required_values_are_asked_again() {
        let answers = prompt_settings(
            &mut Cursor::new("\nhttps://new.example.com\n\nnew-token\nAsia/Tokyo\n"),
            &mut Vec::new(),
            &FileConfig::default(),
            "America/Los_Angeles",
        )
        .expect("answers read");

        assert_eq!(
            answers,
            FileConfig {
                url: Some("https://new.example.com".to_owned()),
                token: Some(Token::from("new-token".to_owned())),
                timezone: Some("Asia/Tokyo".to_owned()),
            }
        );
    }

    #[test]
    fn early_end_of_input_is_an_error() {
        let result = prompt_settings(
            &mut Cursor::new("https://new.example.com\n"),
            &mut Vec::new(),
            &FileConfig::default(),
            "America/Los_Angeles",
        );
        let error = result.expect_err("token is missing");
        assert_eq!(error.kind(), ErrorKind::UnexpectedEof);
    }
}
