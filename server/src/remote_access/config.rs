//! `ATERMIUS_REMOTE_ACCESS_*` parsing (design §17). A malformed value turns
//! the whole feature off and logs a startup warning; it never widens anything.

use std::ffi::OsString;

use crate::remote_contracts::RemoteAccessConfig;

pub(crate) const ENV_ENABLED: &str = "ATERMIUS_REMOTE_ACCESS_ENABLED";
pub(crate) const ENV_SERVER_DESKTOP: &str = "ATERMIUS_REMOTE_ACCESS_SERVER_DESKTOP";
pub(crate) const ENV_MAX_LINKS_PER_USER: &str = "ATERMIUS_REMOTE_ACCESS_MAX_LINKS_PER_USER";
const MAX_LINKS_PER_USER_MIN: usize = 1;
const MAX_LINKS_PER_USER_MAX: usize = 64;

impl RemoteAccessConfig {
    /// Reads the process environment. See [`RemoteAccessConfig::from_lookup`].
    pub fn from_env() -> Self {
        Self::from_lookup(|name| std::env::var_os(name))
    }

    /// Parses the variables through `lookup`. Any malformed value yields the
    /// disabled default and a warning that names only the variable.
    pub(crate) fn from_lookup(lookup: impl Fn(&str) -> Option<OsString>) -> Self {
        match parse(&lookup) {
            Ok(config) => config,
            Err(variable) => {
                tracing::warn!(
                    variable,
                    "remote access is disabled because a remote access setting is malformed"
                );
                Self::default()
            }
        }
    }
}

fn parse(lookup: &impl Fn(&str) -> Option<OsString>) -> Result<RemoteAccessConfig, &'static str> {
    let defaults = RemoteAccessConfig::default();
    Ok(RemoteAccessConfig {
        enabled: flag(lookup(ENV_ENABLED), ENV_ENABLED)?,
        server_desktop: flag(lookup(ENV_SERVER_DESKTOP), ENV_SERVER_DESKTOP)?,
        max_links_per_user: match text(lookup(ENV_MAX_LINKS_PER_USER), ENV_MAX_LINKS_PER_USER)? {
            None => defaults.max_links_per_user,
            Some(value) => {
                if !value.bytes().all(|byte| byte.is_ascii_digit())
                    || value.len() > 2
                    || value.starts_with('0')
                {
                    return Err(ENV_MAX_LINKS_PER_USER);
                }
                let count: usize = value.parse().map_err(|_| ENV_MAX_LINKS_PER_USER)?;
                if !(MAX_LINKS_PER_USER_MIN..=MAX_LINKS_PER_USER_MAX).contains(&count) {
                    return Err(ENV_MAX_LINKS_PER_USER);
                }
                count
            }
        },
    })
}

/// `None` for unset or empty; the value otherwise. Non-UTF-8 is malformed.
fn text(value: Option<OsString>, variable: &'static str) -> Result<Option<String>, &'static str> {
    match value {
        None => Ok(None),
        Some(value) => {
            let value = value.into_string().map_err(|_| variable)?;
            Ok((!value.is_empty()).then_some(value))
        }
    }
}

fn flag(value: Option<OsString>, variable: &'static str) -> Result<bool, &'static str> {
    match text(value, variable)?.as_deref() {
        None | Some("false") => Ok(false),
        Some("true") => Ok(true),
        Some(_) => Err(variable),
    }
}

#[cfg(test)]
mod tests {
    use std::collections::HashMap;

    use super::*;

    fn config(values: &[(&str, &str)]) -> RemoteAccessConfig {
        let values: HashMap<String, OsString> = values
            .iter()
            .map(|(name, value)| ((*name).to_owned(), OsString::from(*value)))
            .collect();
        RemoteAccessConfig::from_lookup(|name| values.get(name).cloned())
    }

    #[test]
    fn remote_access_config_defaults_to_disabled() {
        assert_eq!(config(&[]), RemoteAccessConfig::default());
        assert!(!config(&[]).enabled);
        assert_eq!(config(&[]).max_links_per_user, 16);
        assert_eq!(config(&[(ENV_ENABLED, "")]), RemoteAccessConfig::default());
    }

    #[test]
    fn remote_access_config_reads_valid_values() {
        let parsed = config(&[
            (ENV_ENABLED, "true"),
            (ENV_SERVER_DESKTOP, "true"),
            (ENV_MAX_LINKS_PER_USER, "64"),
        ]);
        assert_eq!(
            parsed,
            RemoteAccessConfig {
                enabled: true,
                server_desktop: true,
                max_links_per_user: 64
            }
        );
        assert_eq!(
            config(&[(ENV_MAX_LINKS_PER_USER, "1"), (ENV_ENABLED, "true")]).max_links_per_user,
            1
        );
        assert!(!config(&[(ENV_ENABLED, "false")]).enabled);
    }

    #[test]
    fn remote_access_config_malformed_values_disable_everything() {
        for values in [
            vec![(ENV_ENABLED, "TRUE")],
            vec![(ENV_ENABLED, "1")],
            vec![(ENV_ENABLED, "yes")],
            vec![(ENV_ENABLED, " true")],
            vec![(ENV_ENABLED, "true"), (ENV_SERVER_DESKTOP, "on")],
            vec![(ENV_ENABLED, "true"), (ENV_MAX_LINKS_PER_USER, "0")],
            vec![(ENV_ENABLED, "true"), (ENV_MAX_LINKS_PER_USER, "65")],
            vec![(ENV_ENABLED, "true"), (ENV_MAX_LINKS_PER_USER, "-1")],
            vec![(ENV_ENABLED, "true"), (ENV_MAX_LINKS_PER_USER, "+8")],
            vec![(ENV_ENABLED, "true"), (ENV_MAX_LINKS_PER_USER, "016")],
            vec![(ENV_ENABLED, "true"), (ENV_MAX_LINKS_PER_USER, "08")],
            vec![(ENV_ENABLED, "true"), (ENV_MAX_LINKS_PER_USER, "sixteen")],
        ] {
            assert_eq!(
                config(&values),
                RemoteAccessConfig::default(),
                "{values:?} must fail closed"
            );
        }
    }
}
