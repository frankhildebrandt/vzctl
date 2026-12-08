//! `config/default-docker.yaml` under the state dir: load, and validated
//! edits that are written atomically or not at all. The file only holds the
//! keys the user set; everything else stays at its default.
use super::parse;
use super::settings::Settings;
use serde_yaml::{Mapping, Value};
use std::fs;
use std::path::{Path, PathBuf};

const HEADER: &str =
    "# Default Docker VM settings (vzctl docker default config). Missing keys use defaults.\n";

#[derive(Debug, PartialEq, Eq)]
pub(crate) enum StoreError {
    /// The settings would be invalid; the file is unchanged.
    Invalid(Vec<String>),
    Io(String),
}

impl From<String> for StoreError {
    fn from(message: String) -> Self {
        Self::Io(message)
    }
}

pub(crate) fn path(state_dir: &Path) -> PathBuf {
    state_dir.join("config").join("default-docker.yaml")
}

/// Effective settings and whether the file exists.
pub(crate) fn load(state_dir: &Path) -> Result<(Settings, bool), StoreError> {
    let path = path(state_dir);
    match fs::read_to_string(&path) {
        Ok(text) => Ok((
            parse::settings(&document(&text)?).map_err(StoreError::Invalid)?,
            true,
        )),
        Err(error) if error.kind() == std::io::ErrorKind::NotFound => {
            Ok((Settings::default(), false))
        }
        Err(error) => Err(StoreError::Io(format!(
            "cannot read {}: {error}",
            path.display()
        ))),
    }
}

/// The keys the user set in the file, as JSON; `{}` without a file.
pub(crate) fn overrides(state_dir: &Path) -> Result<serde_json::Value, StoreError> {
    let text = match fs::read_to_string(path(state_dir)) {
        Ok(text) => text,
        Err(error) if error.kind() == std::io::ErrorKind::NotFound => String::new(),
        Err(error) => return Err(StoreError::Io(format!("cannot read settings: {error}"))),
    };
    match document(&text)? {
        Value::Null => Ok(serde_json::json!({})),
        value => serde_json::to_value(value).map_err(|error| StoreError::Io(error.to_string())),
    }
}

/// Sets the dotted `key` (e.g. `autosize.memory`) to `value`, read as YAML
/// (`auto`, `4`, `[2GiB, 12GiB]`).
pub(crate) fn set(state_dir: &Path, key: &str, value: &str) -> Result<Settings, StoreError> {
    let value = document(value)?;
    edit(state_dir, |root| {
        let (parents, leaf) = split_key(key)?;
        let mut map = root;
        for parent in parents {
            let child = map
                .entry(parent.into())
                .or_insert_with(|| Value::Mapping(Mapping::new()));
            map = child.as_mapping_mut().ok_or_else(|| {
                StoreError::Invalid(vec![format!("{parent}: expected a mapping")])
            })?;
        }
        map.insert(leaf.into(), value);
        Ok(())
    })
}

/// Removes the dotted `key`, so its default applies again.
pub(crate) fn unset(state_dir: &Path, key: &str) -> Result<Settings, StoreError> {
    edit(state_dir, |root| {
        let (parents, leaf) = split_key(key)?;
        remove(root, &parents, leaf);
        Ok(())
    })
}

/// Replaces the whole file with `source` (YAML or JSON).
pub(crate) fn replace(state_dir: &Path, source: &str) -> Result<Settings, StoreError> {
    let replacement = match document(source)? {
        Value::Null => Mapping::new(),
        Value::Mapping(map) => map,
        _ => return Err(StoreError::Invalid(vec!["$: expected a mapping".into()])),
    };
    edit(state_dir, |root| {
        *root = replacement;
        Ok(())
    })
}

/// Load → change → validate → write, under the file lock.
fn edit(
    state_dir: &Path,
    change: impl FnOnce(&mut Mapping) -> Result<(), StoreError>,
) -> Result<Settings, StoreError> {
    let path = path(state_dir);
    let dir = path.parent().expect("settings path has a parent");
    fs::create_dir_all(dir).map_err(|error| format!("cannot create {}: {error}", dir.display()))?;
    crate::config::update_file_locked(&path, |current| {
        let mut root = match document(current.as_deref().unwrap_or(""))? {
            Value::Null => Mapping::new(),
            Value::Mapping(map) => map,
            _ => {
                return Err(StoreError::Invalid(vec![
                    "$: existing file is not a mapping".into(),
                ]))
            }
        };
        change(&mut root)?;
        let root = Value::Mapping(root);
        let settings = parse::settings(&root).map_err(StoreError::Invalid)?;
        let yaml = serde_yaml::to_string(&root).map_err(|error| error.to_string())?;
        Ok((format!("{HEADER}{yaml}"), settings))
    })
}

fn document(text: &str) -> Result<Value, StoreError> {
    serde_yaml::from_str(text)
        .map_err(|error| StoreError::Invalid(vec![format!("invalid YAML: {error}")]))
}

fn split_key(key: &str) -> Result<(Vec<&str>, &str), StoreError> {
    let mut parts = key.split('.').collect::<Vec<_>>();
    if parts.iter().any(|part| part.is_empty()) {
        return Err(StoreError::Invalid(vec![format!("{key}: invalid key")]));
    }
    let leaf = parts.pop().expect("split yields at least one part");
    Ok((parts, leaf))
}

/// Removes `parents.leaf` and every mapping the removal leaves empty.
fn remove(map: &mut Mapping, parents: &[&str], leaf: &str) {
    match parents.split_first() {
        None => {
            map.remove(leaf);
        }
        Some((parent, rest)) => {
            if let Some(child) = map.get_mut(*parent).and_then(Value::as_mapping_mut) {
                remove(child, rest, leaf);
                if child.is_empty() {
                    map.remove(*parent);
                }
            }
        }
    }
}
