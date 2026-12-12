//! Server settings read from environment variables.
//!
//! See the table in `docs/architecture.md` for every variable. Values are trimmed, and an
//! empty value counts as unset.

use std::fmt;
use std::net::{AddrParseError, SocketAddr};
use std::num::ParseIntError;
use std::path::PathBuf;

use chrono::NaiveTime;
use chrono_tz::Tz;
use subtle::ConstantTimeEq;

const DEFAULT_BIND_ADDR: &str = "0.0.0.0:8080";
const DEFAULT_LLM_MODEL: &str = "gpt-4o-mini";
const DEFAULT_TIMEZONE: &str = "America/Los_Angeles";
const DEFAULT_TELEGRAM_API_BASE: &str = "https://api.telegram.org";

/// All server settings. Optional features are `None` when their variables are not set.
#[derive(Debug)]
pub struct Config {
    pub bind_addr: SocketAddr,
    pub database_url: String,
    pub api_token: Secret,
    pub capture_token: Option<Secret>,
    pub calendar_feed_token: Option<Secret>,

    /// Used when a capture request does not name a time zone.
    pub default_timezone: Tz,
    /// Optional daily digest, at this wall-clock time in `default_timezone`.
    pub daily_digest_time: Option<NaiveTime>,

    pub llm: LlmConfig,
    pub apns: Option<ApnsConfig>,
    pub telegram: Option<TelegramConfig>,
    pub email: Option<EmailConfig>,
}

/// OpenAI-compatible API used to parse captured text.
#[derive(Debug)]
pub struct LlmConfig {
    pub api_base: String,
    pub api_key: Secret,
    pub model: String,
}

/// Apple Push Notification service settings. Set when `APNS_KEY_PATH` is set.
#[derive(Debug)]
pub struct ApnsConfig {
    /// Path to the Apple `.p8` auth key.
    pub key_path: PathBuf,

    pub key_id: String,
    pub team_id: String,
    pub bundle_id: String,
}

/// Telegram bot webhook settings. Set when all three Telegram variables are set.
#[derive(Debug)]
pub struct TelegramConfig {
    pub bot_token: Secret,
    pub webhook_secret: Secret,

    /// The only chat the bot answers.
    pub allowed_chat_id: i64,

    /// Bot API server, without the `/bot<token>` part. Tests point this at a local server.
    pub api_base: String,
}

/// Email webhook settings. Set when both email variables are set.
#[derive(Debug)]
pub struct EmailConfig {
    pub webhook_secret: Secret,

    /// Lowercase sender addresses. Compare them with a lowercased `from` address.
    pub allowed_senders: Vec<String>,
}

impl Config {
    /// Reads settings from the process environment.
    ///
    /// # Errors
    ///
    /// Returns an error if a required variable is missing, a value is invalid, or an
    /// optional feature is only partly configured.
    pub fn from_env() -> Result<Self, ConfigError> {
        Self::from_lookup(|name| std::env::var(name).ok())
    }

    /// Reads settings through `lookup`, which returns the value of a variable by name.
    ///
    /// Tests use this to load settings without changing the process environment.
    ///
    /// # Errors
    ///
    /// Same as [`Config::from_env`].
    pub fn from_lookup(lookup: impl Fn(&str) -> Option<String>) -> Result<Self, ConfigError> {
        let env = Env(lookup);

        let bind_addr = env
            .optional("BIND_ADDR")
            .unwrap_or_else(|| DEFAULT_BIND_ADDR.to_owned());
        let bind_addr = bind_addr.parse().map_err(|source| ConfigError::BindAddr {
            value: bind_addr,
            source,
        })?;

        let default_timezone = env
            .optional("DEFAULT_TIMEZONE")
            .unwrap_or_else(|| DEFAULT_TIMEZONE.to_owned());
        let default_timezone =
            default_timezone
                .parse()
                .map_err(|source| ConfigError::Timezone {
                    value: default_timezone,
                    source,
                })?;

        let api_token: Secret = env.required("API_TOKEN")?.into();
        let capture_token = scoped_token(&env, "CAPTURE_TOKEN", &api_token)?;
        let calendar_feed_token = scoped_token(&env, "CALENDAR_FEED_TOKEN", &api_token)?;
        if capture_token
            .as_ref()
            .zip(calendar_feed_token.as_ref())
            .is_some_and(|(capture, feed)| capture.matches(feed.expose()))
        {
            return Err(ConfigError::TokenReuse);
        }

        Ok(Self {
            bind_addr,
            database_url: env.required("DATABASE_URL")?,
            api_token,
            capture_token,
            calendar_feed_token,
            default_timezone,
            daily_digest_time: env
                .optional("DAILY_DIGEST_TIME")
                .map(|time| {
                    if !matches!(
                        time.as_bytes(),
                        [b'0'..=b'9', b'0'..=b'9', b':', b'0'..=b'9', b'0'..=b'9']
                    ) {
                        return Err(ConfigError::DigestTime);
                    }
                    NaiveTime::parse_from_str(&time, "%H:%M").map_err(|_| ConfigError::DigestTime)
                })
                .transpose()?,
            llm: LlmConfig {
                api_base: env.required("LLM_API_BASE")?,
                api_key: env.required("LLM_API_KEY")?.into(),
                model: env
                    .optional("LLM_MODEL")
                    .unwrap_or_else(|| DEFAULT_LLM_MODEL.to_owned()),
            },
            apns: apns(&env)?,
            telegram: telegram(&env)?,
            email: email(&env)?,
        })
    }
}

fn scoped_token(
    env: &Env<impl Fn(&str) -> Option<String>>,
    name: &'static str,
    api_token: &Secret,
) -> Result<Option<Secret>, ConfigError> {
    let Some(value) = env.optional(name) else {
        return Ok(None);
    };
    if api_token.matches(&value) {
        return Err(ConfigError::TokenReuse);
    }
    if value.len() != 64 || !value.bytes().all(|b| b.is_ascii_hexdigit()) {
        return Err(ConfigError::ScopedToken { name });
    }
    Ok(Some(value.into()))
}

fn apns(env: &Env<impl Fn(&str) -> Option<String>>) -> Result<Option<ApnsConfig>, ConfigError> {
    let Some(key_path) = env.optional("APNS_KEY_PATH") else {
        return Ok(None);
    };

    Ok(Some(ApnsConfig {
        key_path: key_path.into(),
        key_id: env.required("APNS_KEY_ID")?,
        team_id: env.required("APNS_TEAM_ID")?,
        bundle_id: env.required("APNS_BUNDLE_ID")?,
    }))
}

fn telegram(
    env: &Env<impl Fn(&str) -> Option<String>>,
) -> Result<Option<TelegramConfig>, ConfigError> {
    let bot_token = env.optional("TELEGRAM_BOT_TOKEN");
    let webhook_secret = env.optional("TELEGRAM_WEBHOOK_SECRET");
    let allowed_chat_id = env.optional("TELEGRAM_ALLOWED_CHAT_ID");

    match (bot_token, webhook_secret, allowed_chat_id) {
        (None, None, None) => Ok(None),
        (Some(bot_token), Some(webhook_secret), Some(allowed_chat_id)) => {
            Ok(Some(TelegramConfig {
                bot_token: bot_token.into(),
                webhook_secret: webhook_secret.into(),
                allowed_chat_id: allowed_chat_id
                    .parse()
                    .map_err(ConfigError::TelegramChatId)?,
                api_base: env
                    .optional("TELEGRAM_API_BASE")
                    .unwrap_or_else(|| DEFAULT_TELEGRAM_API_BASE.to_owned()),
            }))
        }
        _ => Err(ConfigError::Incomplete {
            feature: "Telegram",
            names: "TELEGRAM_BOT_TOKEN, TELEGRAM_WEBHOOK_SECRET, and TELEGRAM_ALLOWED_CHAT_ID",
        }),
    }
}

fn email(env: &Env<impl Fn(&str) -> Option<String>>) -> Result<Option<EmailConfig>, ConfigError> {
    let webhook_secret = env.optional("EMAIL_WEBHOOK_SECRET");
    let allowed_senders = env.optional("EMAIL_ALLOWED_SENDERS");

    match (webhook_secret, allowed_senders) {
        (None, None) => Ok(None),
        (Some(webhook_secret), Some(allowed_senders)) => {
            let allowed_senders: Vec<String> = allowed_senders
                .split(',')
                .map(str::trim)
                .filter(|sender| !sender.is_empty())
                .map(str::to_lowercase)
                .collect();

            if allowed_senders.is_empty() {
                return Err(ConfigError::NoEmailSenders);
            }

            Ok(Some(EmailConfig {
                webhook_secret: webhook_secret.into(),
                allowed_senders,
            }))
        }
        _ => Err(ConfigError::Incomplete {
            feature: "Email",
            names: "EMAIL_WEBHOOK_SECRET and EMAIL_ALLOWED_SENDERS",
        }),
    }
}

/// Looks up variables and treats blank values as unset, because `.env` files often hold
/// lines such as `APNS_KEY_PATH=` for features that are turned off.
struct Env<F>(F);

impl<F: Fn(&str) -> Option<String>> Env<F> {
    fn optional(&self, name: &str) -> Option<String> {
        (self.0)(name)
            .map(|value| value.trim().to_owned())
            .filter(|value| !value.is_empty())
    }

    fn required(&self, name: &'static str) -> Result<String, ConfigError> {
        self.optional(name).ok_or(ConfigError::Missing { name })
    }
}

/// A setting that must stay out of logs. `Debug` prints `[redacted]`.
pub struct Secret(String);

impl Secret {
    /// Returns the secret value, for example to put it in an outgoing request header.
    pub fn expose(&self) -> &str {
        &self.0
    }

    /// Checks whether `candidate` equals the secret.
    ///
    /// The check does not stop at the first different byte, so response times do not show
    /// an attacker how much of a guess was right. A guess of the wrong length fails at once,
    /// which shows only the length.
    pub fn matches(&self, candidate: &str) -> bool {
        self.0.as_bytes().ct_eq(candidate.as_bytes()).into()
    }
}

impl From<String> for Secret {
    fn from(value: String) -> Self {
        Self(value)
    }
}

impl fmt::Debug for Secret {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        f.write_str("[redacted]")
    }
}

/// A setting that is missing or invalid.
#[derive(Debug, thiserror::Error)]
pub enum ConfigError {
    #[error(
        "{name} must be a separate 64-character hex token; generate it with openssl rand -hex 32"
    )]
    ScopedToken { name: &'static str },

    #[error("API_TOKEN, CAPTURE_TOKEN, and CALENDAR_FEED_TOKEN must be different")]
    TokenReuse,

    #[error("required environment variable {name} is not set")]
    Missing { name: &'static str },

    #[error("BIND_ADDR {value:?} is not a socket address such as 0.0.0.0:8080")]
    BindAddr {
        value: String,
        #[source]
        source: AddrParseError,
    },

    #[error("DEFAULT_TIMEZONE {value:?} is not an IANA time zone such as America/Los_Angeles")]
    Timezone {
        value: String,
        #[source]
        source: chrono_tz::ParseError,
    },

    #[error("TELEGRAM_ALLOWED_CHAT_ID is not a whole number")]
    TelegramChatId(#[source] ParseIntError),

    #[error("DAILY_DIGEST_TIME must be a local 24-hour time such as 08:00")]
    DigestTime,

    #[error("EMAIL_ALLOWED_SENDERS does not list any email address")]
    NoEmailSenders,

    #[error("{feature} settings are incomplete: set all of {names}, or none of them")]
    Incomplete {
        feature: &'static str,
        names: &'static str,
    },
}

#[cfg(test)]
mod tests {
    use std::collections::HashMap;

    use super::{Config, ConfigError};

    const REQUIRED: [(&str, &str); 4] = [
        ("DATABASE_URL", "sqlite://tasks.db"),
        ("API_TOKEN", "api-token-value"),
        ("LLM_API_BASE", "https://llm.example.com/v1"),
        ("LLM_API_KEY", "llm-key-value"),
    ];

    fn load(extra: &[(&str, &str)]) -> Result<Config, ConfigError> {
        let vars: HashMap<&str, &str> = REQUIRED.iter().chain(extra).copied().collect();
        Config::from_lookup(|name| vars.get(name).map(|value| (*value).to_owned()))
    }

    #[test]
    fn required_only_uses_defaults_and_disables_optional_features() {
        let config = load(&[]).expect("required variables are enough");

        assert_eq!(config.bind_addr.to_string(), "0.0.0.0:8080");
        assert_eq!(config.llm.model, "gpt-4o-mini");
        assert_eq!(config.default_timezone, chrono_tz::America::Los_Angeles);
        assert!(config.api_token.matches("api-token-value"));
        assert!(!config.api_token.matches("api-token-valu"));
        assert!(config.apns.is_none());
        assert!(config.telegram.is_none());
        assert!(config.email.is_none());
    }

    #[test]
    fn missing_required_variable_is_named() {
        for (name, _) in REQUIRED {
            let vars: HashMap<&str, &str> = REQUIRED
                .iter()
                .copied()
                .filter(|(other, _)| *other != name)
                .collect();

            let result = Config::from_lookup(|key| vars.get(key).map(|value| (*value).to_owned()));

            assert!(
                matches!(result, Err(ConfigError::Missing { name: missing }) if missing == name),
                "without {name}: {result:?}"
            );
        }
    }

    #[test]
    fn digest_is_opt_in_and_requires_a_wall_clock_time() {
        for value in ["", "  "] {
            assert!(
                load(&[("DAILY_DIGEST_TIME", value)])
                    .expect("disabled")
                    .daily_digest_time
                    .is_none()
            );
        }
        assert_eq!(
            load(&[("DAILY_DIGEST_TIME", "08:05")])
                .expect("enabled")
                .daily_digest_time,
            chrono::NaiveTime::from_hms_opt(8, 5, 0)
        );
        for value in ["24:00", "8:00", "8: 01", "08:60", "8 AM"] {
            assert!(matches!(
                load(&[("DAILY_DIGEST_TIME", value)]),
                Err(ConfigError::DigestTime)
            ));
        }
    }

    #[test]
    fn scoped_tokens_require_distinct_secrets_and_never_report_the_value() {
        let key = "a".repeat(64);
        for extra in [
            vec![("CALENDAR_FEED_TOKEN", "too-short")],
            vec![("CAPTURE_TOKEN", &key), ("API_TOKEN", &key)],
            vec![("CAPTURE_TOKEN", &key), ("CALENDAR_FEED_TOKEN", &key)],
        ] {
            let error = load(&extra).expect_err("unsafe scoped credential");
            assert!(!error.to_string().contains(&key));
        }
    }

    #[test]
    fn blank_values_count_as_unset() {
        let config = load(&[("APNS_KEY_PATH", "  "), ("LLM_MODEL", "")])
            .expect("blank optional values are ignored");

        assert!(config.apns.is_none());
        assert_eq!(config.llm.model, "gpt-4o-mini");
    }

    #[test]
    fn invalid_values_are_rejected() {
        type Case = (
            &'static str,
            &'static [(&'static str, &'static str)],
            fn(&ConfigError) -> bool,
        );
        let cases: [Case; 3] = [
            ("bind addr", &[("BIND_ADDR", "localhost")], |error| {
                matches!(error, ConfigError::BindAddr { .. })
            }),
            (
                "timezone",
                &[("DEFAULT_TIMEZONE", "Mars/Olympus_Mons")],
                |error| matches!(error, ConfigError::Timezone { .. }),
            ),
            (
                "chat id",
                &[
                    ("TELEGRAM_BOT_TOKEN", "bot"),
                    ("TELEGRAM_WEBHOOK_SECRET", "secret"),
                    ("TELEGRAM_ALLOWED_CHAT_ID", "me"),
                ],
                |error| matches!(error, ConfigError::TelegramChatId(_)),
            ),
        ];

        for (name, extra, is_expected) in cases {
            match load(extra) {
                Err(error) if is_expected(&error) => {}
                other => panic!("case {name}: unexpected result {other:?}"),
            }
        }
    }

    #[test]
    fn apns_needs_all_settings_once_key_path_is_set() {
        let result = load(&[("APNS_KEY_PATH", "/keys/AuthKey.p8")]);
        assert!(
            matches!(
                result,
                Err(ConfigError::Missing {
                    name: "APNS_KEY_ID"
                })
            ),
            "{result:?}"
        );

        let config = load(&[
            ("APNS_KEY_PATH", "/keys/AuthKey.p8"),
            ("APNS_KEY_ID", "ABC123DEFG"),
            ("APNS_TEAM_ID", "TEAM123456"),
            ("APNS_BUNDLE_ID", "com.example.tasks"),
        ])
        .expect("complete APNs settings");
        let apns = config.apns.expect("APNs is enabled");
        assert_eq!(apns.key_path.to_str(), Some("/keys/AuthKey.p8"));
        assert_eq!(apns.bundle_id, "com.example.tasks");
    }

    #[test]
    fn partial_webhook_settings_are_rejected() {
        let cases: [(&str, &[(&str, &str)]); 2] = [
            ("telegram", &[("TELEGRAM_BOT_TOKEN", "bot")]),
            ("email", &[("EMAIL_WEBHOOK_SECRET", "secret")]),
        ];

        for (name, extra) in cases {
            let result = load(extra);
            assert!(
                matches!(result, Err(ConfigError::Incomplete { .. })),
                "case {name}: {result:?}"
            );
        }
    }

    #[test]
    fn webhook_settings_are_parsed() {
        let config = load(&[
            ("TELEGRAM_BOT_TOKEN", "bot"),
            ("TELEGRAM_WEBHOOK_SECRET", "telegram-secret"),
            ("TELEGRAM_ALLOWED_CHAT_ID", "-1001234"),
            ("EMAIL_WEBHOOK_SECRET", "email-secret"),
            (
                "EMAIL_ALLOWED_SENDERS",
                " Me@Example.com, ,other@example.com ",
            ),
        ])
        .expect("complete webhook settings");

        let telegram = config.telegram.expect("Telegram is enabled");
        assert_eq!(telegram.allowed_chat_id, -1_001_234);
        assert_eq!(telegram.api_base, "https://api.telegram.org");
        assert!(telegram.webhook_secret.matches("telegram-secret"));

        let email = config.email.expect("email is enabled");
        assert_eq!(
            email.allowed_senders,
            ["me@example.com", "other@example.com"]
        );

        assert!(matches!(
            load(&[
                ("EMAIL_WEBHOOK_SECRET", "email-secret"),
                ("EMAIL_ALLOWED_SENDERS", " , "),
            ]),
            Err(ConfigError::NoEmailSenders)
        ));
    }

    #[test]
    fn debug_output_hides_secrets() {
        let config = load(&[
            ("TELEGRAM_BOT_TOKEN", "bot-token-value"),
            ("TELEGRAM_WEBHOOK_SECRET", "telegram-secret-value"),
            ("TELEGRAM_ALLOWED_CHAT_ID", "42"),
            ("EMAIL_WEBHOOK_SECRET", "email-secret-value"),
            ("EMAIL_ALLOWED_SENDERS", "me@example.com"),
        ])
        .expect("valid settings");

        let output = format!("{config:?}");

        for secret in [
            "api-token-value",
            "llm-key-value",
            "bot-token-value",
            "telegram-secret-value",
            "email-secret-value",
        ] {
            assert!(!output.contains(secret), "{secret} leaked into {output}");
        }
        assert!(output.contains("[redacted]"), "{output}");
    }
}
