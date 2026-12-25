//! `config/storage.json`: the default location and per-stack choices. They are
//! host settings, because a volume only exists on this Mac.
use super::{Location, Storage};
use crate::exit::{EXIT_INVALID_INPUT, EXIT_STORAGE};
use crate::failure::Failure;
use serde::{Deserialize, Serialize};
use std::collections::BTreeMap;
use std::fs;
use std::io::ErrorKind;
use std::path::PathBuf;

#[derive(Debug, Default, Eq, PartialEq, Serialize, Deserialize)]
#[serde(default, deny_unknown_fields)]
pub(super) struct Settings {
    pub(super) default: Location,
    /// Stacks (or standalone VMs) that do not follow the default.
    pub(super) stacks: BTreeMap<String, Location>,
}

impl Settings {
    /// Where new disks of `stack` go.
    pub(super) fn location(&self, stack: &str) -> &Location {
        self.stacks.get(stack).unwrap_or(&self.default)
    }

    fn parse(text: &str) -> Result<Self, String> {
        serde_json::from_str(text).map_err(|error| format!("invalid config/storage.json: {error}"))
    }
}

/// Stack of a runtime ID: `{project}/{vm}`, or the standalone VM itself.
pub(super) fn stack_of(vm_id: &str) -> &str {
    vm_id.split('/').next().unwrap_or(vm_id)
}

impl Storage {
    fn settings_path(&self) -> PathBuf {
        self.state_dir.join("config").join("storage.json")
    }

    pub(super) fn settings(&self) -> Result<Settings, Failure> {
        let path = self.settings_path();
        match fs::read_to_string(&path) {
            Ok(text) => {
                Settings::parse(&text).map_err(|message| Failure::new(EXIT_INVALID_INPUT, message))
            }
            Err(error) if error.kind() == ErrorKind::NotFound => Ok(Settings::default()),
            Err(error) => Err(super::storage_failure("read", &path, &error)),
        }
    }

    pub(super) fn update_settings(
        &self,
        change: impl FnOnce(&mut Settings),
    ) -> Result<(), Failure> {
        let path = self.settings_path();
        let directory = self.state_dir.join("config");
        fs::create_dir_all(&directory)
            .map_err(|error| super::storage_failure("create", &directory, &error))?;
        crate::config::update_file_locked(&path, |current| {
            let mut settings = current
                .as_deref()
                .map(Settings::parse)
                .transpose()?
                .unwrap_or_default();
            change(&mut settings);
            let text =
                serde_json::to_string_pretty(&settings).map_err(|error| error.to_string())?;
            Ok::<_, String>((format!("{text}\n"), ()))
        })
        .map_err(|message| Failure::new(EXIT_STORAGE, message))
    }
}
