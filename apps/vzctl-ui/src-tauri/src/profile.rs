use serde::{Deserialize, Serialize};
use std::fs::{self, OpenOptions};
use std::io::{self, Write};
use std::os::unix::fs::{OpenOptionsExt, PermissionsExt};
use std::path::Path;
use std::sync::atomic::{AtomicU64, Ordering};
use tauri::Window;
use tauri_plugin_dialog::DialogExt;

const MAX_FILE_BYTES: usize = 4 * 1024 * 1024;
const SIZE_ERROR: &str = "The exported profile exceeds 4 MiB.";

// The webview supplies only the profile, never a destination. Serializing these
// types also drops unrelated fields if a caller sends its entire settings store.
#[derive(Deserialize, Serialize)]
pub(crate) struct Profile {
    version: u64,
    projects: Vec<Project>,
    settings: Settings,
}

#[derive(Deserialize, Serialize)]
#[serde(rename_all = "camelCase")]
struct Project {
    path: String,
    name: String,
    opened_at: u64,
}

#[derive(Deserialize, Serialize)]
struct Settings {
    #[serde(skip_serializing_if = "Option::is_none")]
    locale: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    theme: Option<String>,
}

fn encode(profile: &Profile) -> Result<Vec<u8>, String> {
    if profile.version != 1 {
        return Err("Unsupported profile version. Expected version 1.".into());
    }
    if !matches!(
        profile.settings.locale.as_deref(),
        None | Some("deDE" | "enUS")
    ) {
        return Err("Unsupported profile language. Expected deDE or enUS.".into());
    }
    if !matches!(
        profile.settings.theme.as_deref(),
        None | Some("light" | "dark" | "crt" | "hot-pink" | "business-gray")
    ) {
        return Err("Unsupported profile theme.".into());
    }
    for (index, project) in profile.projects.iter().enumerate() {
        let row = index + 1;
        if !Path::new(&project.path).is_absolute() || project.path.contains('\0') {
            return Err(format!(
                "Project {row} requires an absolute path without NUL."
            ));
        }
        // Match String.trim() in the webview, including its Unicode definition.
        let blank_name = project
            .name
            .chars()
            .all(|c| (c.is_whitespace() && c != '\u{0085}') || c == '\u{feff}');
        if blank_name || project.name.contains('\0') {
            return Err(format!(
                "Project {row} requires a non-empty name without NUL."
            ));
        }
        if project.opened_at > (1_u64 << 53) - 1 {
            return Err(format!(
                "Project {row} openedAt exceeds the safe integer range for epoch milliseconds."
            ));
        }
    }

    // A fixed-size writer stops serialization at the shared file limit, even
    // when JSON escaping substantially expands names or paths.
    let mut bytes = vec![0; MAX_FILE_BYTES];
    let mut writer = &mut bytes[..];
    serde_json::to_writer(&mut writer, profile).map_err(|_| SIZE_ERROR)?;
    writer.write_all(b"\n").map_err(|_| SIZE_ERROR)?;
    let len = MAX_FILE_BYTES - writer.len();
    bytes.truncate(len);
    Ok(bytes)
}

/// Publish only a fully written file, within the destination's filesystem.
fn write_atomic(
    path: &Path,
    write: impl FnOnce(&mut fs::File) -> io::Result<()>,
) -> io::Result<()> {
    static NEXT: AtomicU64 = AtomicU64::new(0);
    let dir = path
        .parent()
        .ok_or_else(|| io::Error::other("Missing destination directory"))?;
    for _ in 0..64 {
        let counter = NEXT.fetch_add(1, Ordering::Relaxed);
        let temp = dir.join(format!(
            ".vzctl-export-{}-{counter}.tmp",
            std::process::id()
        ));
        if temp == path {
            continue;
        }
        let mut file = match OpenOptions::new()
            .write(true)
            .create_new(true)
            .mode(0o600)
            .open(&temp)
        {
            Err(error) if error.kind() == io::ErrorKind::AlreadyExists => continue,
            other => other?,
        };
        let result = file
            .set_permissions(fs::Permissions::from_mode(0o600))
            .and_then(|_| write(&mut file))
            .and_then(|_| file.sync_all())
            .and_then(|_| fs::rename(&temp, path));
        if result.is_err() {
            let _ = fs::remove_file(temp);
        }
        return result;
    }
    Err(io::Error::new(
        io::ErrorKind::AlreadyExists,
        "Could not create a temporary export file",
    ))
}

#[tauri::command]
pub(crate) async fn export_ui_profile(window: Window, profile: Profile) -> Result<bool, String> {
    let bytes = encode(&profile)?;
    tauri::async_runtime::spawn_blocking(move || {
        let selected = window
            .dialog()
            .file()
            .set_parent(&window)
            .set_file_name("vzctl-ui-profile.json")
            .add_filter("JSON", &["json"])
            .blocking_save_file();
        let Some(file) = selected else {
            return Ok(false);
        };
        let path = file
            .into_path()
            .map_err(|_| "Select a local file for the profile.")?;
        write_atomic(&path, |file| file.write_all(&bytes))
            .map_err(|error| format!("Could not save the profile: {error}"))?;
        Ok(true)
    })
    .await
    .map_err(|error| format!("Profile export interrupted: {error}"))?
}

#[cfg(test)]
mod tests {
    use super::*;
    use serde_json::{json, Value};

    fn profile() -> Value {
        json!({
            "version": 1,
            "projects": [{"name": " Bühne ", "path": "/Volumes/Externe SSD/../Bühne\n", "openedAt": 0}],
            "settings": {"locale": "deDE", "theme": "business-gray"}
        })
    }

    fn bytes(input: Value) -> Result<Vec<u8>, String> {
        let value = serde_json::from_value(input).map_err(|error| error.to_string())?;
        encode(&value)
    }

    #[test]
    fn exports_only_allowlisted_fields_in_original_order() {
        let mut input = profile();
        let row = input["projects"][0].clone();
        input["projects"].as_array_mut().unwrap().extend([
            json!({"path": "/tmp/other", "name": "Other", "openedAt": 99}),
            row,
        ]);
        let expected = input.clone();
        input["token"] = json!("sensitive");
        input["projects"][0]["id"] = json!("internal");
        input["settings"]["sessions"] = json!({"nested": "secret"});
        let output = bytes(input).unwrap();
        assert_eq!(output.last(), Some(&b'\n'));
        assert_eq!(serde_json::from_slice::<Value>(&output).unwrap(), expected);
        let empty = json!({"version":1,"projects":[],"settings":{}});
        assert_eq!(
            serde_json::from_slice::<Value>(&bytes(empty.clone()).unwrap()).unwrap(),
            empty
        );
    }

    #[test]
    fn invalid_version_settings_paths_and_timestamps_are_rejected() {
        for (pointer, value) in [
            ("/version", json!(2)),
            ("/settings/theme", json!("auto")),
            ("/settings/locale", json!("de")),
            ("/projects/0/path", json!("relative")),
            ("/projects/0/path", json!("/a\0b")),
            ("/projects/0/name", json!("  ")),
            ("/projects/0/name", json!("\u{feff}")),
            ("/projects/0/name", json!("n\0")),
            ("/projects/0/openedAt", json!(-1)),
            ("/projects/0/openedAt", json!(42.5)),
            ("/projects/0/openedAt", json!(1_u64 << 53)),
        ] {
            let mut input = profile();
            *input.pointer_mut(pointer).unwrap() = value;
            assert!(bytes(input).is_err(), "{pointer}");
        }
    }

    #[test]
    fn file_limit_includes_utf8_escaping_and_final_newline() {
        let mut input = profile();
        let original_len = bytes(input.clone()).unwrap().len();
        let name = input["projects"][0]["name"].as_str().unwrap().to_owned();
        input["projects"][0]["name"] = json!(name + &"a".repeat(MAX_FILE_BYTES - original_len));
        assert_eq!(bytes(input.clone()).unwrap().len(), MAX_FILE_BYTES);
        let name = input["projects"][0]["name"].as_str().unwrap().to_owned();
        input["projects"][0]["name"] = json!(name + "\n");
        assert_eq!(bytes(input).unwrap_err(), SIZE_ERROR);
    }

    #[test]
    fn publishes_owner_only_and_retains_previous_file_after_interrupted_write() {
        let dir = std::env::temp_dir().join(format!("vzctl-profile-test-{}", std::process::id()));
        fs::create_dir(&dir).unwrap();
        let path = dir.join("profile.json");
        fs::write(&path, "original").unwrap();
        fs::set_permissions(&path, fs::Permissions::from_mode(0o644)).unwrap();
        let interrupted = write_atomic(&path, |file| {
            file.write_all(b"partial")?;
            Err(io::Error::other("simulated write failure"))
        });
        assert!(interrupted.is_err());
        assert_eq!(fs::read(&path).unwrap(), b"original");
        assert_eq!(fs::read_dir(&dir).unwrap().count(), 1);
        write_atomic(&path, |file| file.write_all(b"complete")).unwrap();
        assert_eq!(fs::read(&path).unwrap(), b"complete");
        assert_eq!(
            fs::metadata(&path).unwrap().permissions().mode() & 0o777,
            0o600
        );
        assert_eq!(fs::read_dir(&dir).unwrap().count(), 1);
        fs::remove_dir_all(dir).unwrap();
    }
}
