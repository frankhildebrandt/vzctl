//! Lossless, durable writer for `hypernetwork.config.yaml`.
//!
//! Mutations (`vzctl stack … add|remove`, `stack init`) must never drop fields
//! (#87 F49) and must never leave a torn or half-written file behind (#87 F50).
//!
//! * **Lossless:** the new document is the *original* YAML with only the
//!   subtrees changed that differ between the loaded and the mutated
//!   [`Environment`] (both compared in their full serde form). Every field the
//!   CLI does not touch — including ones this writer has never heard of, as long
//!   as `Environment` deserializes them — stays byte-for-byte equal in value,
//!   key order, and shorthand. Newly inserted subtrees are minimized so they do
//!   not spell out serde defaults. A final equivalence check falls back to a
//!   full serde serialization if the merge ever disagrees with the target.
//!   Existing v1 VMs keep their `dataDisk` spelling when the size is edited.
//!   New VMs use the canonical `disk` key.
//! * **Comments / formatting:** best effort without a comment-aware YAML
//!   library. The output is spliced from the original text: every block-mapping
//!   entry whose value did not change is copied verbatim (comments, flow style,
//!   quoting), only changed entries are re-rendered. If the splice does not
//!   parse back to the exact merged document, the merged document is emitted
//!   plainly (keeping just the leading comment header).
//! * **Durable:** writes go to a unique temp file in the same directory, which
//!   is fsynced, renamed over the config, and followed by an fsync of the
//!   directory. `load → mutate → write` runs under an exclusive `flock` on a
//!   sibling lock file (`.hypernetwork.config.yaml.lock`).

use super::{unsupported_settings, validate_source_with_base, Environment, ValidationIssue};
use serde_json::Value as JsonValue;
use serde_yaml::{Mapping, Value as YamlValue};
use std::fs::{self, File, OpenOptions};
use std::io::Write;
use std::os::unix::fs::{OpenOptionsExt, PermissionsExt};
use std::os::unix::io::AsRawFd;
use std::path::{Path, PathBuf};
use std::time::{Duration, Instant};
use tempfile::{NamedTempFile, TempPath};

/// How long a writer waits for a concurrent `stack …` mutation to finish.
const LOCK_TIMEOUT: Duration = Duration::from_secs(10);

/// Full serde serialization of `environment`, minimized so serde defaults are
/// not spelled out. Used for fresh files (`stack init`) and as the lossless
/// fallback of [`render_updated_yaml`].
pub(crate) fn serialize_environment_yaml(environment: &Environment) -> String {
    let target = environment_json(environment);
    let mut document = environment_yaml(environment);
    minimize(&mut document, &mut Vec::new(), &target, true);
    serde_yaml::to_string(&document).expect("hypernetwork environment always serializes to YAML")
}

/// Render `updated` on top of `source` (the raw YAML `original` was loaded
/// from), touching only what changed.
pub(crate) fn render_updated_yaml(
    source: &str,
    original: &Environment,
    updated: &Environment,
) -> String {
    let Ok(original_document) = serde_yaml::from_str::<YamlValue>(source) else {
        return serialize_environment_yaml(updated);
    };
    let mut document = original_document.clone();
    let old = environment_json(original);
    let new = environment_json(updated);
    let new_yaml = environment_yaml(updated);
    let mut touched = Touched::default();
    merge(
        &mut document,
        &old,
        &new,
        &new_yaml,
        &mut Vec::new(),
        &mut touched,
    );
    for path in &touched.inserted {
        minimize(&mut document, &mut path.clone(), &new, true);
    }
    // Deepest first, so an emptied child can go before its parent is tried.
    touched
        .shrunk
        .sort_by_key(|path| std::cmp::Reverse(path.len()));
    for path in &touched.shrunk {
        minimize(&mut document, &mut path.clone(), &new, false);
    }
    if !equivalent(&document, &new) {
        return serialize_environment_yaml(updated);
    }
    if document == original_document {
        return source.to_string();
    }
    splice_sections(source, &original_document, &document).unwrap_or_else(|| {
        let body = serde_yaml::to_string(&document)
            .expect("hypernetwork environment always serializes to YAML");
        format!("{}{body}", leading_comments(source))
    })
}

/// Write a brand-new environment. Without `force`, return `None` if a directory
/// entry already exists, even if it appeared while this writer was waiting.
pub(crate) fn write_environment_atomic(
    path: &Path,
    environment: &Environment,
    force: bool,
) -> Result<Option<Environment>, Vec<ValidationIssue>> {
    let target = if force {
        resolve_target(path)
    } else {
        path.to_owned()
    };
    let _lock = ConfigLock::acquire(&target).map_err(io_issue)?;
    if !force && fs::symlink_metadata(&target).is_ok() {
        return Ok(None);
    }
    let yaml = serialize_environment_yaml(environment);
    let validated = validate_for_write(&target, &yaml, None)?;
    if force {
        write_durable(&target, yaml.as_bytes()).map_err(io_issue)?;
        return Ok(Some(validated));
    }
    // The lock serializes vzctl writers. Publish without replacing a file
    // created by another program, which may not take that lock.
    let staged = stage_durable(&target, yaml.as_bytes()).map_err(io_issue)?;
    match staged.persist_noclobber(&target) {
        Ok(()) => {
            sync_parent(&target);
            Ok(Some(validated))
        }
        Err(error) if error.error.kind() == std::io::ErrorKind::AlreadyExists => Ok(None),
        Err(error) => Err(io_issue(format!(
            "cannot create {}: {error}",
            target.display()
        ))),
    }
}

/// `load → mutate → write` under an exclusive lock. Only fields that `mutate`
/// changes are rewritten; everything else in the file is preserved.
pub(crate) fn update_environment_file<F>(
    path: &Path,
    mutate: F,
) -> Result<Environment, Vec<ValidationIssue>>
where
    F: FnOnce(&mut Environment) -> Result<(), Vec<ValidationIssue>>,
{
    let target = resolve_target(path);
    let _lock = ConfigLock::acquire(&target).map_err(io_issue)?;
    let source = fs::read_to_string(&target)
        .map_err(|error| io_issue(format!("cannot read {}: {error}", target.display())))?;
    let original = validate_source_with_base(&source, target.parent())?;
    let mut updated = original.clone();
    mutate(&mut updated)?;
    let yaml = render_updated_yaml(&source, &original, &updated);
    let validated = validate_for_write(&target, &yaml, Some(&original))?;
    write_durable(&target, yaml.as_bytes()).map_err(io_issue)?;
    Ok(validated)
}

/// `read → change → write` of any small host file under the same exclusive
/// lock and durable rename as the stack config. `change` gets the current
/// content (`None` when the file is missing) and returns the new content; an
/// error leaves the file untouched.
pub(crate) fn update_file_locked<T, E: From<String>>(
    path: &Path,
    change: impl FnOnce(Option<String>) -> Result<(String, T), E>,
) -> Result<T, E> {
    let _lock = ConfigLock::acquire(path)?;
    let current = match fs::read_to_string(path) {
        Ok(text) => Some(text),
        Err(error) if error.kind() == std::io::ErrorKind::NotFound => None,
        Err(error) => return Err(format!("cannot read {}: {error}", path.display()).into()),
    };
    let (contents, result) = change(current)?;
    write_durable(path, contents.as_bytes())?;
    Ok(result)
}

/// Allow incremental repairs of legacy settings but never introduce a new one.
fn validate_for_write(
    target: &Path,
    yaml: &str,
    original: Option<&Environment>,
) -> Result<Environment, Vec<ValidationIssue>> {
    let validated = validate_source_with_base(yaml, target.parent())?;
    let mut issues = unsupported_settings(&validated);
    if let Some(original) = original.filter(|_| !issues.is_empty()) {
        let existing = unsupported_settings(original);
        issues.retain(|issue| !existing.contains(issue));
    }
    if issues.is_empty() {
        Ok(validated)
    } else {
        Err(issues)
    }
}

fn io_issue(message: String) -> Vec<ValidationIssue> {
    vec![ValidationIssue::new("$", message, "io")]
}

/// Write through a symlinked config instead of replacing the link.
fn resolve_target(path: &Path) -> PathBuf {
    fs::canonicalize(path).unwrap_or_else(|_| path.to_path_buf())
}

fn sibling(path: &Path, prefix: &str, suffix: &str) -> PathBuf {
    let name = path
        .file_name()
        .map(|name| name.to_string_lossy().into_owned())
        .unwrap_or_else(|| "hypernetwork.config.yaml".to_string());
    path.with_file_name(format!("{prefix}{name}{suffix}"))
}

pub(crate) fn lock_path(path: &Path) -> PathBuf {
    sibling(path, ".", ".lock")
}

/// Exclusive advisory lock on a sibling lock file; released on drop.
pub(crate) struct ConfigLock {
    _file: File,
}

impl ConfigLock {
    pub(crate) fn acquire(config: &Path) -> Result<Self, String> {
        let path = lock_path(config);
        let file = OpenOptions::new()
            .create(true)
            .truncate(false)
            .read(true)
            .write(true)
            .mode(0o644)
            .custom_flags(libc::O_NOFOLLOW)
            .open(&path)
            .map_err(|error| format!("cannot open lock {}: {error}", path.display()))?;
        let started = Instant::now();
        loop {
            // SAFETY: flock only takes an integer descriptor; `file` keeps it
            // open for the duration of the call (and of the lock).
            let rc = unsafe { libc::flock(file.as_raw_fd(), libc::LOCK_EX | libc::LOCK_NB) };
            if rc == 0 {
                return Ok(Self { _file: file });
            }
            let error = std::io::Error::last_os_error();
            if error.raw_os_error() != Some(libc::EWOULDBLOCK) {
                return Err(format!("cannot lock {}: {error}", path.display()));
            }
            if started.elapsed() >= LOCK_TIMEOUT {
                return Err(format!(
                    "config {} is locked by another writer (waited {}s)",
                    config.display(),
                    LOCK_TIMEOUT.as_secs()
                ));
            }
            std::thread::sleep(Duration::from_millis(50));
        }
    }
}

/// Unique temp file → write → fsync → rename → fsync(dir).
pub(crate) fn write_durable(target: &Path, contents: &[u8]) -> Result<(), String> {
    let staged = stage_durable(target, contents)?;
    staged.persist(target).map_err(|error| {
        format!(
            "cannot rename {} to {}: {error}",
            error.path.display(),
            target.display()
        )
    })?;
    sync_parent(target);
    Ok(())
}

fn parent_dir(target: &Path) -> &Path {
    target
        .parent()
        .filter(|dir| !dir.as_os_str().is_empty())
        .unwrap_or_else(|| Path::new("."))
}

/// Prepare the same complete, fsynced file for creation and replacement.
fn stage_durable(target: &Path, contents: &[u8]) -> Result<TempPath, String> {
    let mut file = NamedTempFile::new_in(parent_dir(target)).map_err(|error| {
        format!(
            "cannot create temporary file for {}: {error}",
            target.display()
        )
    })?;
    let mode = fs::metadata(target)
        .map(|metadata| metadata.permissions().mode() & 0o7777)
        .unwrap_or(0o644);
    file.write_all(contents)
        .map_err(|error| format!("cannot write {}: {error}", file.path().display()))?;
    file.as_file()
        .set_permissions(fs::Permissions::from_mode(mode))
        .map_err(|error| format!("cannot chmod {}: {error}", file.path().display()))?;
    file.as_file()
        .sync_all()
        .map_err(|error| format!("cannot fsync {}: {error}", file.path().display()))?;
    Ok(file.into_temp_path())
}

fn sync_parent(target: &Path) {
    // The new content is already durable and in place; a directory fsync
    // failure (e.g. unsupported on network filesystems) must not report the
    // write as failed.
    if let Ok(dir) = File::open(parent_dir(target)) {
        let _ = dir.sync_all();
    }
}

/// One `key:` block of the source text (key line through the line before the
/// next sibling key), copied verbatim when its value is unchanged.
struct Section<'a> {
    key: String,
    lines: &'a [&'a str],
}

fn indentation(line: &str) -> usize {
    line.len() - line.trim_start_matches(' ').len()
}

/// Key of a block-mapping entry line at exactly `indent`, if it is one.
fn entry_key(line: &str, indent: usize) -> Option<String> {
    if indentation(line) != indent {
        return None;
    }
    let rest = &line[indent..];
    if rest.is_empty() || rest.starts_with(['#', '-', ' ', '\t', '{', '[', '?']) {
        return None;
    }
    let (key, _) = rest.split_once(':')?;
    let key = key.trim();
    let key = key
        .strip_prefix('"')
        .and_then(|key| key.strip_suffix('"'))
        .or_else(|| {
            key.strip_prefix('\'')
                .and_then(|key| key.strip_suffix('\''))
        })
        .unwrap_or(key);
    Some(key.to_string())
}

/// Split `lines` into sibling sections at `indent`; returns the prelude
/// (lines before the first entry) and the sections.
fn split_sections<'a>(lines: &'a [&'a str], indent: usize) -> (&'a [&'a str], Vec<Section<'a>>) {
    let starts: Vec<(usize, String)> = lines
        .iter()
        .enumerate()
        .filter_map(|(index, line)| entry_key(line, indent).map(|key| (index, key)))
        .collect();
    let prelude_end = starts
        .first()
        .map(|(index, _)| *index)
        .unwrap_or(lines.len());
    let sections = starts
        .iter()
        .enumerate()
        .map(|(position, (start, key))| {
            let end = starts
                .get(position + 1)
                .map(|(index, _)| *index)
                .unwrap_or(lines.len());
            Section {
                key: key.clone(),
                lines: &lines[*start..end],
            }
        })
        .collect();
    (&lines[..prelude_end], sections)
}

fn render_entry(key: &YamlValue, value: &YamlValue, indent: usize) -> Option<String> {
    let mut entry = Mapping::new();
    entry.insert(key.clone(), value.clone());
    let rendered = serde_yaml::to_string(&YamlValue::Mapping(entry)).ok()?;
    let pad = " ".repeat(indent);
    Some(
        rendered
            .lines()
            .map(|line| {
                if line.is_empty() {
                    "\n".to_string()
                } else {
                    format!("{pad}{line}\n")
                }
            })
            .collect(),
    )
}

/// `true` if a block-mapping entry line opens a nested block (`key:` with
/// nothing but an optional comment after the colon).
fn opens_block(line: &str) -> bool {
    line.split_once(':')
        .map(|(_, rest)| {
            let rest = rest.trim();
            rest.is_empty() || rest.starts_with('#')
        })
        .unwrap_or(false)
}

fn push_lines(out: &mut String, lines: &[&str]) {
    for line in lines {
        out.push_str(line);
        out.push('\n');
    }
}

// Keep quoting and comments around a simple inline disk size when resizing a VM.
fn resized_disk_line(line: &str, old: &str, new: &str) -> Option<String> {
    let (_, value) = line.split_once(':')?;
    let size = value.trim_start().trim_start_matches(['\'', '"']);
    let suffix = size.strip_prefix(old)?;
    let prefix = &line[..line.len() - size.len()];
    Some(format!("{prefix}{new}{suffix}\n"))
}

/// Emit `entries` in order: unchanged ones as their original source text,
/// changed nested mappings recursively, everything else freshly rendered.
fn splice_mapping(
    out: &mut String,
    sections: &[Section<'_>],
    original: &Mapping,
    entries: &Mapping,
    indent: usize,
) -> Option<()> {
    for (key, value) in entries {
        let name = key.as_str()?;
        let section = sections.iter().find(|section| section.key == name);
        let original_value = original.get(name);
        match (section, original_value, value) {
            (Some(section), Some(original_value), _) if original_value == value => {
                push_lines(out, section.lines);
            }
            (Some(section), Some(YamlValue::String(old)), YamlValue::String(new))
                if matches!(name, "disk" | "dataDisk") =>
            {
                if let Some(line) = resized_disk_line(section.lines[0], old, new) {
                    out.push_str(&line);
                    push_lines(out, &section.lines[1..]);
                } else {
                    out.push_str(&render_entry(key, value, indent)?);
                }
            }
            (
                Some(section),
                Some(YamlValue::Mapping(original_child)),
                YamlValue::Mapping(child),
            ) if opens_block(section.lines[0]) => {
                let body = &section.lines[1..];
                let child_indent = body
                    .iter()
                    .find(|line| {
                        let trimmed = line.trim_start();
                        !trimmed.is_empty() && !trimmed.starts_with('#')
                    })
                    .map(|line| indentation(line))
                    .filter(|child_indent| *child_indent > indent);
                match child_indent {
                    Some(child_indent) => {
                        let (prelude, child_sections) = split_sections(body, child_indent);
                        push_lines(out, &section.lines[..1]);
                        push_lines(out, prelude);
                        splice_mapping(out, &child_sections, original_child, child, child_indent)?;
                    }
                    None => out.push_str(&render_entry(key, value, indent)?),
                }
            }
            _ => out.push_str(&render_entry(key, value, indent)?),
        }
    }
    Some(())
}

/// Best-effort comment/format preservation: rebuild the document from the
/// original text, re-rendering only the block-mapping entries that changed
/// (at any depth). Returns `None` (caller falls back to plain serialization)
/// unless the result parses back to exactly `document`.
fn splice_sections(source: &str, original: &YamlValue, document: &YamlValue) -> Option<String> {
    let (YamlValue::Mapping(original_root), YamlValue::Mapping(root)) = (original, document) else {
        return None;
    };
    let lines: Vec<&str> = source.lines().collect();
    let (prelude, sections) = split_sections(&lines, 0);
    let mut out = String::new();
    push_lines(&mut out, prelude);
    splice_mapping(&mut out, &sections, original_root, root, 0)?;
    let reparsed: YamlValue = serde_yaml::from_str(&out).ok()?;
    (&reparsed == document).then_some(out)
}

/// Leading `#` comment / blank lines of the original file (best effort).
fn leading_comments(source: &str) -> String {
    let mut header = String::new();
    for line in source.lines() {
        let trimmed = line.trim_start();
        if trimmed.starts_with('#') || (trimmed.is_empty() && !header.is_empty()) {
            header.push_str(line);
            header.push('\n');
        } else if trimmed.is_empty() || trimmed == "---" {
            continue;
        } else {
            break;
        }
    }
    let trimmed = header.trim_end();
    if trimmed.is_empty() {
        String::new()
    } else {
        format!("{trimmed}\n")
    }
}

fn environment_json(environment: &Environment) -> JsonValue {
    serde_json::to_value(environment).expect("hypernetwork environment always serializes")
}

fn environment_yaml(environment: &Environment) -> YamlValue {
    serde_yaml::to_value(environment).expect("hypernetwork environment always serializes")
}

/// Same pipeline as load (`yaml → json → Environment`), compared in full serde form.
fn equivalent(document: &YamlValue, target: &JsonValue) -> bool {
    serde_json::to_value(document)
        .ok()
        .and_then(|value| serde_json::from_value::<Environment>(value).ok())
        .map(|environment| &environment_json(&environment) == target)
        .unwrap_or(false)
}

#[derive(Clone, Debug)]
enum Segment {
    Key(String),
    Index(usize),
}

fn yaml_key(key: &str) -> YamlValue {
    YamlValue::String(key.to_string())
}

/// Insert `key` right after the closest preceding key of `order` that exists in `map`.
fn insert_ordered(map: &mut Mapping, order: &Mapping, key: &str, value: YamlValue) {
    let mut predecessor = None;
    for order_key in order.keys() {
        let Some(order_key) = order_key.as_str() else {
            continue;
        };
        if order_key == key {
            break;
        }
        if map.contains_key(order_key) {
            predecessor = Some(order_key.to_string());
        }
    }
    let Some(predecessor) = predecessor else {
        if map.is_empty() || order.keys().next().and_then(YamlValue::as_str) != Some(key) {
            map.insert(yaml_key(key), value);
            return;
        }
        let entries = std::mem::take(map);
        map.insert(yaml_key(key), value);
        map.extend(entries);
        return;
    };
    let entries = std::mem::take(map);
    let mut value = Some(value);
    for (entry_key, entry_value) in entries {
        let matches = entry_key.as_str() == Some(predecessor.as_str());
        map.insert(entry_key, entry_value);
        if matches {
            if let Some(value) = value.take() {
                map.insert(yaml_key(key), value);
            }
        }
    }
}

/// Paths the merge touched; minimized afterwards.
#[derive(Default)]
struct Touched {
    /// Replaced or inserted subtrees (minimized deeply).
    inserted: Vec<Vec<Segment>>,
    /// Mappings that lost keys (dropped if they now only spell out a default).
    shrunk: Vec<Vec<Segment>>,
}

/// Apply the `old → new` diff onto `raw`, recording touched paths.
fn merge(
    raw: &mut YamlValue,
    old: &JsonValue,
    new: &JsonValue,
    new_yaml: &YamlValue,
    path: &mut Vec<Segment>,
    touched: &mut Touched,
) {
    if old == new {
        return;
    }
    match (raw, old, new, new_yaml) {
        (
            YamlValue::Mapping(raw_map),
            JsonValue::Object(old_map),
            JsonValue::Object(new_map),
            YamlValue::Mapping(new_yaml_map),
        ) => {
            let before = raw_map.len();
            for key in old_map.keys() {
                if !new_map.contains_key(key) {
                    raw_map.shift_remove(key.as_str());
                }
            }
            if raw_map.len() < before {
                touched.shrunk.push(path.clone());
            }
            for (key, new_child_yaml) in new_yaml_map {
                let Some(key) = key.as_str() else {
                    continue;
                };
                let Some(new_child) = new_map.get(key) else {
                    continue;
                };
                let old_child = old_map.get(key);
                if old_child == Some(new_child) {
                    continue;
                }
                // Serde writes `disk`; keep the spelling in an existing v1 VM.
                let raw_key = match path.as_slice() {
                    [Segment::Key(spec), Segment::Key(vms), Segment::Key(_)]
                        if spec == "spec"
                            && vms == "vms"
                            && key == "disk"
                            && raw_map.contains_key("dataDisk") =>
                    {
                        "dataDisk"
                    }
                    _ => key,
                };
                path.push(Segment::Key(raw_key.to_string()));
                match (raw_map.get_mut(raw_key), old_child) {
                    (Some(raw_child), Some(old_child)) => {
                        merge(
                            raw_child,
                            old_child,
                            new_child,
                            new_child_yaml,
                            path,
                            touched,
                        );
                    }
                    (Some(raw_child), None) => {
                        *raw_child = new_child_yaml.clone();
                        touched.inserted.push(path.clone());
                    }
                    (None, _) if new_child.is_null() => {}
                    (None, _) => {
                        insert_ordered(raw_map, new_yaml_map, key, new_child_yaml.clone());
                        touched.inserted.push(path.clone());
                    }
                }
                path.pop();
            }
        }
        (
            YamlValue::Sequence(raw_seq),
            JsonValue::Array(old_items),
            JsonValue::Array(new_items),
            YamlValue::Sequence(new_yaml_items),
        ) if raw_seq.len() == old_items.len()
            && old_items.len() == new_items.len()
            && new_items.len() == new_yaml_items.len() =>
        {
            for (index, raw_item) in raw_seq.iter_mut().enumerate() {
                path.push(Segment::Index(index));
                merge(
                    raw_item,
                    &old_items[index],
                    &new_items[index],
                    &new_yaml_items[index],
                    path,
                    touched,
                );
                path.pop();
            }
        }
        (raw, _, _, _) => {
            *raw = new_yaml.clone();
            touched.inserted.push(path.clone());
        }
    }
}

fn node_mut<'a>(document: &'a mut YamlValue, path: &[Segment]) -> Option<&'a mut YamlValue> {
    let mut node = document;
    for segment in path {
        node = match (segment, node) {
            (Segment::Key(key), YamlValue::Mapping(map)) => map.get_mut(key.as_str())?,
            (Segment::Index(index), YamlValue::Sequence(items)) => items.get_mut(*index)?,
            _ => return None,
        };
    }
    Some(node)
}

/// Drop the mapping key at `path` (and, if `deep`, every key below it) whose
/// removal does not change the deserialized environment, i.e. that only
/// spells out a serde default.
fn minimize(document: &mut YamlValue, path: &mut Vec<Segment>, target: &JsonValue, deep: bool) {
    if let Some((Segment::Key(key), parent_path)) = path.split_last() {
        let key = key.clone();
        let removed = match node_mut(document, parent_path) {
            Some(YamlValue::Mapping(map)) => map
                .keys()
                .position(|entry| entry.as_str() == Some(key.as_str()))
                .zip(map.shift_remove(key.as_str())),
            _ => None,
        };
        if let Some((index, value)) = removed {
            if equivalent(document, target) {
                return;
            }
            if let Some(YamlValue::Mapping(map)) = node_mut(document, parent_path) {
                let entries = std::mem::take(map);
                let mut value = Some(value);
                for (position, (entry_key, entry_value)) in entries.into_iter().enumerate() {
                    if position == index {
                        if let Some(value) = value.take() {
                            map.insert(yaml_key(&key), value);
                        }
                    }
                    map.insert(entry_key, entry_value);
                }
                if let Some(value) = value.take() {
                    map.insert(yaml_key(&key), value);
                }
            }
        }
    }
    if !deep {
        return;
    }
    let children: Vec<Segment> = match node_mut(document, path) {
        Some(YamlValue::Mapping(map)) => map
            .keys()
            .filter_map(|key| key.as_str().map(|key| Segment::Key(key.to_string())))
            .collect(),
        Some(YamlValue::Sequence(items)) => (0..items.len()).map(Segment::Index).collect(),
        _ => Vec::new(),
    };
    for child in children {
        path.push(child);
        minimize(document, path, target, true);
        path.pop();
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::config::{
        add_network, add_volume, remove_network, remove_volume, scaffold_environment,
        AddNetworkOptions, NetworkBackend, NetworkMode,
    };
    use std::collections::BTreeSet;
    use std::time::{SystemTime, UNIX_EPOCH};

    fn manifest_dir() -> PathBuf {
        PathBuf::from(env!("CARGO_MANIFEST_DIR"))
    }

    /// Every `examples/*/hypernetwork.config.yaml` plus all valid validate fixtures.
    fn golden_configs() -> Vec<PathBuf> {
        let mut configs = Vec::new();
        let examples = manifest_dir().join("../../examples");
        for entry in fs::read_dir(&examples).unwrap() {
            let config = entry.unwrap().path().join("hypernetwork.config.yaml");
            if config.is_file() {
                configs.push(config);
            }
        }
        let fixtures = manifest_dir().join("tests/fixtures/validate");
        for entry in fs::read_dir(&fixtures).unwrap() {
            let path = entry.unwrap().path();
            let name = path.file_name().unwrap().to_string_lossy().into_owned();
            if name.starts_with("valid-") && name.ends_with(".yaml") {
                configs.push(path);
            }
        }
        configs.sort();
        assert!(
            configs
                .iter()
                .any(|path| path.ends_with("k3s/hypernetwork.config.yaml")),
            "golden set must include examples/k3s"
        );
        configs
    }

    fn load(path: &Path) -> (String, Environment) {
        let source = fs::read_to_string(path).unwrap();
        let environment = validate_source_with_base(&source, path.parent())
            .unwrap_or_else(|issues| panic!("{} invalid: {issues:?}", path.display()));
        (source, environment)
    }

    fn reload(yaml: &str, path: &Path) -> Environment {
        validate_source_with_base(yaml, path.parent()).unwrap_or_else(|issues| {
            panic!(
                "{}: rewritten YAML invalid: {issues:?}\n{yaml}",
                path.display()
            )
        })
    }

    fn key_paths(value: &JsonValue, prefix: String, out: &mut BTreeSet<String>) {
        match value {
            JsonValue::Object(map) => {
                for (key, child) in map {
                    let path = format!("{prefix}.{key}");
                    out.insert(path.clone());
                    key_paths(child, path, out);
                }
            }
            JsonValue::Array(items) => {
                for (index, child) in items.iter().enumerate() {
                    key_paths(child, format!("{prefix}[{index}]"), out);
                }
            }
            _ => {}
        }
    }

    fn raw_key_paths(yaml: &str) -> BTreeSet<String> {
        let value: JsonValue = serde_yaml::from_str(yaml).unwrap();
        let mut out = BTreeSet::new();
        key_paths(&value, "$".to_string(), &mut out);
        out
    }

    fn add_golden_entries(environment: &mut Environment) {
        add_volume(environment, "dd-golden", ".").unwrap();
        add_network(
            environment,
            "ddgolden",
            &AddNetworkOptions {
                cidr: "10.251.250.0/24".to_string(),
                mode: NetworkMode::Shared,
                backend: NetworkBackend::Vmnet,
                nat_egress: true,
            },
        )
        .unwrap();
    }

    #[test]
    fn golden_full_serialization_is_lossless() {
        for path in golden_configs() {
            let (_, environment) = load(&path);
            let yaml = serialize_environment_yaml(&environment);
            let reloaded = reload(&yaml, &path);
            assert_eq!(
                environment_json(&reloaded),
                environment_json(&environment),
                "{}: full serialization lost data",
                path.display()
            );
        }
    }

    #[test]
    fn golden_unchanged_update_keeps_document() {
        for path in golden_configs() {
            let (source, environment) = load(&path);
            let yaml = render_updated_yaml(&source, &environment, &environment);
            let before: YamlValue = serde_yaml::from_str(&source).unwrap();
            let after: YamlValue = serde_yaml::from_str(&yaml).unwrap();
            assert_eq!(
                after,
                before,
                "{}: no-op update changed document",
                path.display()
            );
        }
    }

    #[test]
    fn editing_a_legacy_vm_preserves_disk_spelling_and_comments() {
        let path = manifest_dir().join("../../examples/virtiofs-mount/hypernetwork.config.yaml");
        let (source, _) = load(&path);
        let source = source.replace(
            "      disk: 8G",
            "      dataDisk: '8G'  # capacity\n      # resource limits\n      cpus: 2",
        );
        let original = reload(&source, &path);

        let mut updated = original.clone();
        updated.spec.vms.get_mut("web").unwrap().disk = "16G".into();
        let yaml = render_updated_yaml(&source, &original, &updated);
        assert_eq!(yaml, source.replace("'8G'", "'16G'"));
        assert_eq!(reload(&yaml, &path).spec.vms["web"].disk, "16G");

        let mut updated = original.clone();
        updated.spec.vms.get_mut("web").unwrap().cpus = Some(3);
        let yaml = render_updated_yaml(&source, &original, &updated);
        assert_eq!(yaml, source.replace("cpus: 2", "cpus: 3"));
        assert_eq!(reload(&yaml, &path).spec.vms["web"].cpus, Some(3));
    }

    #[test]
    fn golden_mutation_keeps_every_key() {
        for path in golden_configs() {
            let (source, original) = load(&path);
            let mut updated = original.clone();
            add_golden_entries(&mut updated);
            let yaml = render_updated_yaml(&source, &original, &updated);
            let reloaded = reload(&yaml, &path);
            assert_eq!(
                environment_json(&reloaded),
                environment_json(&updated),
                "{}: load → mutate → load differs",
                path.display()
            );
            let lost: Vec<_> = raw_key_paths(&source)
                .difference(&raw_key_paths(&yaml))
                .cloned()
                .collect();
            assert!(lost.is_empty(), "{}: lost keys {lost:?}", path.display());

            // Undoing the mutation must restore the exact original document.
            let mut restored = reloaded.clone();
            remove_volume(&mut restored, "dd-golden").unwrap();
            remove_network(&mut restored, "ddgolden").unwrap();
            let yaml_back = render_updated_yaml(&yaml, &reloaded, &restored);
            let before: YamlValue = serde_yaml::from_str(&source).unwrap();
            let after: YamlValue = serde_yaml::from_str(&yaml_back).unwrap();
            assert_eq!(
                after,
                before,
                "{}: add+remove not idempotent",
                path.display()
            );
            // Block-style files (all examples) even round-trip byte for byte;
            // flow-style mappings that had to change are re-rendered as blocks.
            if path.to_string_lossy().contains("/examples/") {
                assert_eq!(
                    yaml_back,
                    source,
                    "{}: add+remove is not byte-identical",
                    path.display()
                );
            }
        }
    }

    #[test]
    fn f49_k3s_volume_add_keeps_kubernetes_and_services() {
        let path = manifest_dir().join("../../examples/k3s/hypernetwork.config.yaml");
        let (source, original) = load(&path);
        assert!(source.contains("kubernetes:"));
        let mut updated = original.clone();
        add_volume(&mut updated, "data", "data").unwrap();
        let yaml = render_updated_yaml(&source, &original, &updated);
        let document: JsonValue = serde_yaml::from_str(&yaml).unwrap();
        let original_document: JsonValue = serde_yaml::from_str(&source).unwrap();
        for key in ["kubernetes", "serviceProviders", "serviceClaims"] {
            assert_eq!(
                document["spec"][key], original_document["spec"][key],
                "spec.{key} changed"
            );
        }
        assert_eq!(document["spec"]["volumes"]["data"], "data");
        // Untouched sections keep comments and flow style (best effort).
        assert!(yaml.contains("# Official sha256sum-arm64.txt"), "{yaml}");
        assert!(yaml.contains("- {name: lan, ip: 10.120.0.10}"), "{yaml}");
    }

    #[test]
    fn inserted_subtrees_do_not_spell_out_defaults() {
        let path = manifest_dir().join("../../examples/virtiofs-mount/hypernetwork.config.yaml");
        let (source, original) = load(&path);
        let mut updated = original.clone();
        add_golden_entries(&mut updated);
        let yaml = render_updated_yaml(&source, &original, &updated);
        let document: JsonValue = serde_yaml::from_str(&yaml).unwrap();
        let network = &document["spec"]["networks"]["ddgolden"];
        assert_eq!(network["cidr"], "10.251.250.0/24");
        assert!(
            network.get("backend").is_none(),
            "default backend spelled out: {network}"
        );
    }

    #[test]
    fn leading_comment_header_is_preserved() {
        let environment = scaffold_environment("comments", "10.80.0.0/24").unwrap();
        let source = format!(
            "# Stack header\n# second line\n\n{}",
            serialize_environment_yaml(&environment)
        );
        let original = validate_source_with_base(&source, None).unwrap();
        let mut updated = original.clone();
        add_volume(&mut updated, "data", ".").unwrap();
        let yaml = render_updated_yaml(&source, &original, &updated);
        assert!(
            yaml.starts_with("# Stack header\n# second line\n"),
            "{yaml}"
        );
        validate_source_with_base(&yaml, None).unwrap();
    }

    fn temp_stack(label: &str) -> PathBuf {
        let dir = std::env::temp_dir().join(format!(
            "vzctl-writer-{label}-{}-{}",
            std::process::id(),
            SystemTime::now()
                .duration_since(UNIX_EPOCH)
                .unwrap()
                .as_nanos()
        ));
        fs::create_dir_all(&dir).unwrap();
        dir
    }

    #[test]
    fn update_file_is_atomic_locked_and_keeps_mode() {
        let dir = temp_stack("update");
        let path = dir.join("hypernetwork.config.yaml");
        let environment = scaffold_environment("durable", "10.80.0.0/24").unwrap();
        write_environment_atomic(&path, &environment, false)
            .unwrap()
            .unwrap();
        fs::set_permissions(&path, fs::Permissions::from_mode(0o600)).unwrap();

        update_environment_file(&path, |environment| add_volume(environment, "data", ".")).unwrap();

        let mode = fs::metadata(&path).unwrap().permissions().mode() & 0o777;
        assert_eq!(mode, 0o600);
        assert!(lock_path(&path).is_file());
        let leftovers: Vec<_> = fs::read_dir(&dir)
            .unwrap()
            .map(|entry| entry.unwrap().file_name().to_string_lossy().into_owned())
            .filter(|name| name.contains(".tmp"))
            .collect();
        assert!(leftovers.is_empty(), "temp files left: {leftovers:?}");

        // Failed mutation leaves the file untouched.
        let before = fs::read_to_string(&path).unwrap();
        let error =
            update_environment_file(&path, |environment| add_volume(environment, "data", "."))
                .unwrap_err();
        assert!(error[0].message.contains("already exists"));
        assert_eq!(fs::read_to_string(&path).unwrap(), before);
        fs::remove_dir_all(&dir).unwrap();
    }

    #[test]
    fn concurrent_updates_do_not_lose_writes() {
        let dir = temp_stack("concurrent");
        let path = dir.join("hypernetwork.config.yaml");
        let environment = scaffold_environment("race", "10.80.0.0/24").unwrap();
        write_environment_atomic(&path, &environment, false)
            .unwrap()
            .unwrap();
        let workers: Vec<_> = (0..8)
            .map(|index| {
                let path = path.clone();
                std::thread::spawn(move || {
                    update_environment_file(&path, |environment| {
                        add_volume(environment, &format!("vol{index}"), ".")
                    })
                    .unwrap();
                })
            })
            .collect();
        for worker in workers {
            worker.join().unwrap();
        }
        let source = fs::read_to_string(&path).unwrap();
        let environment = validate_source_with_base(&source, Some(&dir)).unwrap();
        assert_eq!(environment.spec.volumes.len(), 8);
        fs::remove_dir_all(&dir).unwrap();
    }

    #[test]
    fn writes_through_symlinked_config() {
        let dir = temp_stack("symlink");
        let real = dir.join("real.yaml");
        let link = dir.join("hypernetwork.config.yaml");
        let environment = scaffold_environment("link", "10.80.0.0/24").unwrap();
        write_environment_atomic(&real, &environment, false)
            .unwrap()
            .unwrap();
        std::os::unix::fs::symlink(&real, &link).unwrap();
        update_environment_file(&link, |environment| add_volume(environment, "data", ".")).unwrap();
        assert!(fs::symlink_metadata(&link)
            .unwrap()
            .file_type()
            .is_symlink());
        assert!(fs::read_to_string(&real).unwrap().contains("data"));
        fs::remove_dir_all(&dir).unwrap();
    }
}
