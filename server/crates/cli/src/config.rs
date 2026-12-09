//! Where `rem` keeps its files, and how it loads the server URL, token, and time zone.
//!
//! Each setting comes from the first place that has it: the environment variable, then the
//! config file, then a default (time zone only). Loading takes a variable lookup function and
//! a file path so tests never read the real environment or home directory.

use std::fmt;
use std::fs;
use std::io;
use std::path::{Path, PathBuf};

use chrono_tz::Tz;
use serde::{Deserialize, Serialize};

const URL_VAR: &str = "DANE_TASKS_URL";
const TOKEN_VAR: &str = "DANE_TASKS_TOKEN";
const TIMEZONE_VAR: &str = "DANE_TASKS_TZ";

/// Used when neither the settings nor the system name a valid time zone.
const DEFAULT_TIMEZONE: Tz = chrono_tz::America::Los_Angeles;

const APP_DIR: &str = "dane-tasks";

/// Files `rem` reads and writes.
#[derive(Debug)]
pub(crate) struct Paths {
    /// `config.toml` with the server URL, token, and time zone.
    pub(crate) config_file: PathBuf,

    /// IDs saved by the last capture so `rem undo` can delete them.
    pub(crate) last_capture: PathBuf,
}

impl Paths {
    /// Follows the XDG base directory rules, falling back to `$HOME` (or `%USERPROFILE%` on
    /// Windows): `~/.config/dane-tasks/config.toml` and
    /// `~/.local/state/dane-tasks/last-capture.json`.
    ///
    /// # Errors
    ///
    /// Returns [`ConfigError::NoHome`] when no home directory variable is set.
    pub(crate) fn from_lookup(
        lookup: impl Fn(&str) -> Option<String>,
    ) -> Result<Self, ConfigError> {
        let var = |name: &str| non_empty(lookup(name)).map(PathBuf::from);
        let home = var("HOME").or_else(|| var("USERPROFILE"));
        let base = |xdg_var: &str, fallback: &[&str]| {
            var(xdg_var)
                .filter(|path| path.is_absolute())
                .or_else(|| {
                    home.as_ref().map(|home| {
                        fallback
                            .iter()
                            .fold(home.clone(), |path, part| path.join(part))
                    })
                })
                .ok_or(ConfigError::NoHome)
        };

        Ok(Self {
            config_file: base("XDG_CONFIG_HOME", &[".config"])?
                .join(APP_DIR)
                .join("config.toml"),
            last_capture: base("XDG_STATE_HOME", &[".local", "state"])?
                .join(APP_DIR)
                .join("last-capture.json"),
        })
    }
}

/// The bearer token for `/api/*`. `Debug` hides it so it never ends up in logs or errors.
#[derive(Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(transparent)]
pub(crate) struct Token(String);

impl Token {
    pub(crate) fn expose(&self) -> &str {
        &self.0
    }
}

impl From<String> for Token {
    fn from(token: String) -> Self {
        Self(token)
    }
}

impl fmt::Debug for Token {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        f.write_str("Token(<redacted>)")
    }
}

/// The config file as `rem init` writes it. Every field is optional because environment
/// variables can supply any of them.
#[derive(Debug, Default, PartialEq, Eq, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub(crate) struct FileConfig {
    #[serde(skip_serializing_if = "Option::is_none")]
    pub(crate) url: Option<String>,

    #[serde(skip_serializing_if = "Option::is_none")]
    pub(crate) token: Option<Token>,

    #[serde(skip_serializing_if = "Option::is_none")]
    pub(crate) timezone: Option<String>,
}

impl FileConfig {
    /// Reads the config file. A missing file gives empty settings, so environment variables
    /// alone are enough.
    ///
    /// # Errors
    ///
    /// Returns [`ConfigError::Read`] or [`ConfigError::Parse`] with the file path.
    pub(crate) fn load_from_disk(path: &Path) -> Result<Self, ConfigError> {
        match fs::read_to_string(path) {
            Ok(text) => toml::from_str(&text).map_err(|source| ConfigError::Parse {
                path: path.to_owned(),
                source,
            }),
            Err(error) if error.kind() == io::ErrorKind::NotFound => Ok(Self::default()),
            Err(source) => Err(ConfigError::Read {
                path: path.to_owned(),
                source,
            }),
        }
    }

    /// Writes the file with owner-only access (`0600`, directory `0700`) because it holds the
    /// token.
    ///
    /// # Errors
    ///
    /// Returns [`ConfigError::Write`] if the directory or file cannot be written.
    pub(crate) fn save_to_disk(&self, path: &Path) -> Result<(), ConfigError> {
        let text = toml::to_string(self).map_err(ConfigError::Serialize)?;
        write_private(path, text.as_bytes()).map_err(|source| ConfigError::Write {
            path: path.to_owned(),
            source,
        })
    }
}

#[cfg(unix)]
fn write_private(path: &Path, contents: &[u8]) -> io::Result<()> {
    use std::io::Write as _;
    use std::os::unix::fs::{DirBuilderExt as _, OpenOptionsExt as _, PermissionsExt as _};

    if let Some(dir) = path.parent() {
        fs::DirBuilder::new()
            .recursive(true)
            .mode(0o700)
            .create(dir)?;
        fs::set_permissions(dir, fs::Permissions::from_mode(0o700))?;
    }

    let mut file = fs::OpenOptions::new()
        .write(true)
        .create(true)
        .truncate(true)
        .mode(0o600)
        .open(path)?;
    // `mode` applies only to new files. Tighten an older file before the token is written.
    file.set_permissions(fs::Permissions::from_mode(0o600))?;
    file.write_all(contents)
}

#[cfg(not(unix))]
fn write_private(path: &Path, contents: &[u8]) -> io::Result<()> {
    if let Some(dir) = path.parent() {
        fs::create_dir_all(dir)?;
    }
    fs::write(path, contents)
}

/// Settings `rem` needs to talk to the server.
#[derive(Debug)]
pub(crate) struct Config {
    /// Server base URL without a trailing `/`, for example `https://tasks.example.com`.
    pub(crate) url: String,

    pub(crate) token: Token,

    /// Used to show times and to read relative dates in captured text.
    pub(crate) timezone: Tz,
}

impl Config {
    /// Combines environment variables (`lookup`) with the config file.
    ///
    /// `system_timezone` is the computer's time zone name, if known. `path` is used only in
    /// error messages.
    ///
    /// # Errors
    ///
    /// Returns an error when the URL or token is missing, the URL is not `http(s)://`, or a
    /// configured time zone is unknown.
    pub(crate) fn resolve(
        file: FileConfig,
        lookup: impl Fn(&str) -> Option<String>,
        system_timezone: Option<String>,
        path: &Path,
    ) -> Result<Self, ConfigError> {
        let url = non_empty(lookup(URL_VAR))
            .or_else(|| non_empty(file.url))
            .ok_or_else(|| ConfigError::MissingUrl {
                path: path.to_owned(),
            })?;
        let url = url.trim_end_matches('/');
        if !(url.starts_with("https://") || url.starts_with("http://")) {
            return Err(ConfigError::InvalidUrl {
                url: url.to_owned(),
            });
        }

        let token = non_empty(lookup(TOKEN_VAR))
            .or_else(|| non_empty(file.token.map(|token| token.0)))
            .ok_or_else(|| ConfigError::MissingToken {
                path: path.to_owned(),
            })?;

        let timezone = match non_empty(lookup(TIMEZONE_VAR)).or_else(|| non_empty(file.timezone)) {
            Some(name) => name
                .parse()
                .map_err(|_| ConfigError::InvalidTimezone { name })?,
            None => system_default_timezone(system_timezone),
        };

        Ok(Self {
            url: url.to_owned(),
            token: Token(token),
            timezone,
        })
    }
}

/// The computer's time zone, or America/Los_Angeles if it is unknown or not an IANA name.
pub(crate) fn system_default_timezone(system_timezone: Option<String>) -> Tz {
    system_timezone
        .and_then(|name| name.parse().ok())
        .unwrap_or(DEFAULT_TIMEZONE)
}

/// Asks the operating system for its IANA time zone name.
pub(crate) fn detect_system_timezone() -> Option<String> {
    iana_time_zone::get_timezone().ok()
}

/// Trims a value and treats an empty one as unset, like the server does.
fn non_empty(value: Option<String>) -> Option<String> {
    value
        .map(|value| value.trim().to_owned())
        .filter(|value| !value.is_empty())
}

#[derive(Debug, thiserror::Error)]
pub(crate) enum ConfigError {
    #[error("cannot find the home directory: set HOME or XDG_CONFIG_HOME")]
    NoHome,

    #[error("cannot read {}", path.display())]
    Read {
        path: PathBuf,
        #[source]
        source: io::Error,
    },

    #[error("cannot parse {}", path.display())]
    Parse {
        path: PathBuf,
        #[source]
        source: toml::de::Error,
    },

    #[error("cannot encode the settings as TOML")]
    Serialize(#[source] toml::ser::Error),

    #[error("cannot write {}", path.display())]
    Write {
        path: PathBuf,
        #[source]
        source: io::Error,
    },

    #[error(
        "no server URL: run `rem init`, set `url` in {}, or set {URL_VAR}",
        path.display()
    )]
    MissingUrl { path: PathBuf },

    #[error(
        "no API token: run `rem init`, set `token` in {}, or set {TOKEN_VAR}",
        path.display()
    )]
    MissingToken { path: PathBuf },

    #[error("server URL {url:?} must start with https:// or http://")]
    InvalidUrl { url: String },

    #[error("time zone {name:?} is not an IANA name such as America/Los_Angeles")]
    InvalidTimezone { name: String },
}

#[cfg(test)]
mod tests {
    use std::collections::HashMap;
    use std::path::{Path, PathBuf};

    use super::{Config, ConfigError, FileConfig, Paths, Token};

    const PATH: &str = "/home/me/.config/dane-tasks/config.toml";

    fn resolve(
        file: FileConfig,
        env: &[(&str, &str)],
        system_timezone: Option<&str>,
    ) -> Result<Config, ConfigError> {
        let env: HashMap<&str, &str> = env.iter().copied().collect();
        Config::resolve(
            file,
            |name| env.get(name).map(|value| (*value).to_owned()),
            system_timezone.map(str::to_owned),
            Path::new(PATH),
        )
    }

    fn file(url: &str, token: &str, timezone: Option<&str>) -> FileConfig {
        FileConfig {
            url: Some(url.to_owned()),
            token: Some(Token(token.to_owned())),
            timezone: timezone.map(str::to_owned),
        }
    }

    #[test]
    fn file_settings_are_used_and_written_back_privately() {
        let dir = tempfile::tempdir().expect("create temporary directory");
        let path = dir.path().join("dane-tasks").join("config.toml");
        let written = file(
            "https://tasks.example.com/",
            "secret",
            Some("Europe/Berlin"),
        );

        written.save_to_disk(&path).expect("write config");
        let loaded = FileConfig::load_from_disk(&path).expect("read config");
        assert_eq!(loaded, written);

        let config = resolve(loaded, &[], Some("Asia/Tokyo")).expect("valid settings");
        assert_eq!(config.url, "https://tasks.example.com");
        assert_eq!(config.token.expose(), "secret");
        assert_eq!(config.timezone, chrono_tz::Europe::Berlin);

        #[cfg(unix)]
        {
            use std::os::unix::fs::PermissionsExt as _;

            let mode = |path: &Path| {
                std::fs::metadata(path)
                    .expect("read metadata")
                    .permissions()
                    .mode()
                    & 0o777
            };
            assert_eq!(mode(&path), 0o600);
            assert_eq!(mode(path.parent().expect("has parent")), 0o700);
        }
    }

    #[test]
    fn missing_file_gives_empty_settings() {
        let dir = tempfile::tempdir().expect("create temporary directory");
        let loaded = FileConfig::load_from_disk(&dir.path().join("config.toml"))
            .expect("missing file is fine");
        assert_eq!(loaded, FileConfig::default());
    }

    #[test]
    fn bad_file_is_a_parse_error() {
        let dir = tempfile::tempdir().expect("create temporary directory");
        let path = dir.path().join("config.toml");
        std::fs::write(&path, "url = ").expect("write file");

        let result = FileConfig::load_from_disk(&path);
        assert!(
            matches!(result, Err(ConfigError::Parse { .. })),
            "{result:?}"
        );
    }

    #[test]
    fn environment_overrides_the_file() {
        let config = resolve(
            file(
                "https://file.example.com",
                "file-token",
                Some("Europe/Berlin"),
            ),
            &[
                ("DANE_TASKS_URL", "http://localhost:8080"),
                ("DANE_TASKS_TOKEN", "env-token"),
                ("DANE_TASKS_TZ", "Asia/Tokyo"),
            ],
            None,
        )
        .expect("valid settings");

        assert_eq!(config.url, "http://localhost:8080");
        assert_eq!(config.token.expose(), "env-token");
        assert_eq!(config.timezone, chrono_tz::Asia::Tokyo);
    }

    #[test]
    fn blank_environment_values_count_as_unset() {
        let config = resolve(
            file("https://file.example.com", "file-token", None),
            &[("DANE_TASKS_URL", " "), ("DANE_TASKS_TOKEN", "")],
            None,
        )
        .expect("valid settings");

        assert_eq!(config.url, "https://file.example.com");
        assert_eq!(config.token.expose(), "file-token");
    }

    #[test]
    fn timezone_falls_back_to_system_then_los_angeles() {
        let settings = || file("https://tasks.example.com", "token", None);

        let config = resolve(settings(), &[], Some("Asia/Tokyo")).expect("valid settings");
        assert_eq!(config.timezone, chrono_tz::Asia::Tokyo);

        for system in [None, Some("Not/AZone")] {
            let config = resolve(settings(), &[], system).expect("valid settings");
            assert_eq!(
                config.timezone,
                chrono_tz::America::Los_Angeles,
                "system {system:?}"
            );
        }
    }

    #[test]
    fn missing_or_invalid_values_are_rejected() {
        let result = resolve(FileConfig::default(), &[("DANE_TASKS_TOKEN", "t")], None);
        assert!(
            matches!(result, Err(ConfigError::MissingUrl { .. })),
            "{result:?}"
        );

        let result = resolve(
            FileConfig::default(),
            &[("DANE_TASKS_URL", "https://x")],
            None,
        );
        assert!(
            matches!(result, Err(ConfigError::MissingToken { .. })),
            "{result:?}"
        );

        let result = resolve(file("tasks.example.com", "t", None), &[], None);
        assert!(
            matches!(result, Err(ConfigError::InvalidUrl { .. })),
            "{result:?}"
        );

        let result = resolve(file("https://x", "t", Some("Mars/Base")), &[], None);
        assert!(
            matches!(result, Err(ConfigError::InvalidTimezone { .. })),
            "{result:?}"
        );
    }

    #[test]
    fn debug_output_hides_the_token() {
        let config =
            resolve(file("https://x", "super-secret", None), &[], None).expect("valid settings");

        let debug = format!("{config:?}");
        assert!(!debug.contains("super-secret"), "{debug}");
    }

    #[test]
    fn paths_follow_xdg_then_home() {
        let lookup = |vars: &'static [(&'static str, &'static str)]| {
            move |name: &str| {
                vars.iter()
                    .find(|(key, _)| *key == name)
                    .map(|(_, value)| (*value).to_owned())
            }
        };

        let paths = Paths::from_lookup(lookup(&[("HOME", "/home/me")])).expect("home is set");
        assert_eq!(paths.config_file, PathBuf::from(PATH));
        assert_eq!(
            paths.last_capture,
            PathBuf::from("/home/me/.local/state/dane-tasks/last-capture.json")
        );

        let paths = Paths::from_lookup(lookup(&[
            ("HOME", "/home/me"),
            ("XDG_CONFIG_HOME", "/cfg"),
            ("XDG_STATE_HOME", "relative/is/ignored"),
        ]))
        .expect("home is set");
        assert_eq!(
            paths.config_file,
            PathBuf::from("/cfg/dane-tasks/config.toml")
        );
        assert_eq!(
            paths.last_capture,
            PathBuf::from("/home/me/.local/state/dane-tasks/last-capture.json")
        );

        let result = Paths::from_lookup(lookup(&[]));
        assert!(matches!(result, Err(ConfigError::NoHome)), "{result:?}");
    }
}
