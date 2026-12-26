//! A fork references files already prepared in the destination checkout.
//! Never traverse/copy a source tree or open a referenced credential.
use super::{invalid, Checked};
use crate::config::{checked_volume_path, Spec};
use crate::storage::{Location, Storage};
use serde_json::Value;
use std::collections::{BTreeMap, BTreeSet};
use std::fs;
use std::io::ErrorKind;
use std::os::unix::fs::MetadataExt;
use std::path::{Component, Path, PathBuf};

/// Check decoded scalars so comments disappear and quoted / escaped PEM
/// headers cannot pass through a free-form field such as a custom claim.
pub(super) fn check_inline_credentials(source: &str) -> Checked<()> {
    fn check(value: &Value, path: &str) -> Checked<()> {
        match value {
            Value::String(raw)
                if raw.contains("PRIVATE KEY-----") || raw.contains("BEGIN PGP PRIVATE KEY") =>
            {
                return Err(invalid(
                    path,
                    "remove the inline private key before forking",
                ));
            }
            Value::Array(values) => {
                for (i, value) in values.iter().enumerate() {
                    check(value, &format!("{path}[{i}]"))?;
                }
            }
            Value::Object(fields) => {
                for (key, value) in fields {
                    if key.contains("PRIVATE KEY") {
                        return Err(invalid(
                            path,
                            "remove the inline private key before forking",
                        ));
                    }
                    check(value, &format!("{path}.{key}"))?;
                }
            }
            _ => {}
        }
        Ok(())
    }
    let doc: Value =
        serde_yaml::from_str(source).map_err(|_| invalid("$", "source: invalid YAML"))?;
    if doc.pointer("/spec/oidc/uplink/clientSecret").is_some() {
        return Err(invalid(
            "$.spec.oidc.uplink.clientSecret",
            "use a clientSecretFile reference instead of an inline credential",
        ));
    }
    check(&doc, "$")
}

pub(super) fn exists(path: &Path) -> Checked<bool> {
    match fs::symlink_metadata(path) {
        Ok(_) => Ok(true),
        Err(error) if error.kind() == ErrorKind::NotFound => Ok(false),
        Err(_) => Err(invalid("$", "cannot inspect a required path")),
    }
}

// Never let an existing link in a prepared checkout redirect the writer's
// read/write lock into the original checkout or the host's runtime state.
pub(super) fn check_writer_lock(path: &Path) -> Checked<()> {
    match fs::symlink_metadata(path) {
        Err(error) if error.kind() == ErrorKind::NotFound => Ok(()),
        Ok(meta) if meta.is_file() && meta.nlink() == 1 => Ok(()),
        _ => Err(invalid(
            "--output",
            "expected an independent regular file for the target configuration lock",
        )),
    }
}

/// Resolve existing ancestors, including symlinks, without a speculative mkdir.
fn resolve(path: &Path) -> Checked<PathBuf> {
    let bad = || invalid("--output", "cannot resolve directory or a parent symlink");
    let absolute = std::path::absolute(path).map_err(|_| bad())?;
    let mut existing = absolute.as_path();
    while !exists(existing)? {
        existing = existing.parent().ok_or_else(bad)?;
    }
    let base = existing.canonicalize().map_err(|_| bad())?;
    let suffix = absolute.strip_prefix(existing).map_err(|_| bad())?;
    if !base.is_dir() || suffix.components().any(|c| c == Component::ParentDir) {
        return Err(bad());
    }
    Ok(base.join(suffix))
}

pub(super) fn output_dir(path: &Path) -> Checked<PathBuf> {
    let output = resolve(path)?;
    if output.starts_with(resolve(&crate::state_dir())?) {
        return Err(invalid(
            "--output",
            "choose a checkout outside the vzctl state directory",
        ));
    }
    if let Ok(relative) = output.strip_prefix("/Volumes") {
        if relative
            .iter()
            .next()
            .is_none_or(|name| !Path::new("/Volumes").join(name).is_dir())
        {
            return Err(invalid("--output", "target volume is not mounted"));
        }
    }
    Ok(output)
}

pub(super) fn placement(project: &str, notes: &mut Vec<String>) -> Checked<()> {
    let state = crate::state_dir();
    let (configured, default) = Storage::fork_placement(&state, project).map_err(|_| {
        invalid(
            "$.spec.project",
            "cannot verify storage settings on this Mac",
        )
    })?;
    if configured {
        return Err(invalid(
            "$.spec.project",
            "project already has a storage assignment; choose another --name",
        ));
    }
    if let Location::Volume(id) = default {
        if !state.join("volumes").join(id).is_dir() {
            return Err(invalid(
                "$.spec.project",
                "default external storage is not available on this Mac",
            ));
        }
        notes.push(
            "New VM disks will use the host's default external storage on a later apply.".into(),
        );
    }
    Ok(())
}

pub(super) fn prepare(
    spec: &mut Spec,
    source: &Path,
    output: &Path,
    protected: &BTreeSet<PathBuf>,
    overrides: &BTreeMap<String, String>,
    notes: &mut Vec<String>,
) -> Checked<()> {
    if protected.iter().any(|dir| output.starts_with(dir)) {
        return Err(invalid(
            "--output",
            "use a directory outside existing stacks and their shared directories",
        ));
    }
    prepare_volumes(spec, output, protected, overrides, notes)?;
    check_sources(spec, source, output)?;
    check_workloads(spec, source, output, protected)?;
    check_credentials(spec, source, output, notes)
}

fn shared(target: &Path, protected: &BTreeSet<PathBuf>) -> bool {
    protected
        .iter()
        .any(|old| old.starts_with(target) || target.starts_with(old))
}

fn prepare_volumes(
    spec: &mut Spec,
    output: &Path,
    protected: &BTreeSet<PathBuf>,
    overrides: &BTreeMap<String, String>,
    notes: &mut Vec<String>,
) -> Checked<()> {
    let writable: BTreeSet<_> = spec
        .vms
        .values()
        .flat_map(|vm| &vm.mounts)
        .filter(|m| !m.read_only)
        .map(|m| &m.source)
        .collect();
    for (name, raw) in overrides {
        let volume = spec
            .volumes
            .get_mut(name)
            .ok_or_else(|| invalid("$.spec.volumes", "--volume must name a declared volume"))?;
        volume.clone_from(raw);
    }
    for (name, raw) in &spec.volumes {
        let path = format!("$.spec.volumes.{name}");
        let target = checked_volume_path(raw, output).map_err(|_| {
            invalid(
                &path,
                "prepare an allowed target directory or point --volume NAME=PATH at one",
            )
        })?;
        if shared(&target, protected) {
            if writable.contains(name) {
                return Err(invalid(&path, "shared writable directory; use --volume NAME=PATH with an independent directory"));
            }
            notes.push(format!("{path}: shared read-only volume"));
        } else if overrides.contains_key(name) {
            notes.push(format!(
                "{path}: using the explicitly selected target directory"
            ));
        }
    }
    Ok(())
}

fn check_sources(spec: &Spec, source: &Path, output: &Path) -> Checked<()> {
    for (name, image) in &spec.images {
        if !safe_image(&image.from) {
            return Err(invalid(
                format!("$.spec.images.{name}.from"),
                "use a local image alias without credentials",
            ));
        }
    }
    for (name, checkout) in &spec.sources {
        let base = format!("$.spec.sources.{name}");
        if !checkout.hooks.is_empty() {
            return Err(opaque(format!("{base}.hooks")));
        }
        if let Some(raw) = &checkout.path {
            local_dir(raw, source, output, &format!("{base}.path"))?;
        }
        if checkout
            .url
            .as_ref()
            .is_some_and(|url| url.contains(['?', '#']) || url.starts_with("file://"))
        {
            return Err(invalid(
                format!("{base}.url"),
                "use a remote URL without credentials or query parameters",
            ));
        }
    }
    Ok(())
}

fn check_workloads(
    spec: &Spec,
    source: &Path,
    output: &Path,
    protected: &BTreeSet<PathBuf>,
) -> Checked<()> {
    let file = |raw: &str, path: String| local_file(raw, source, output, &path);
    for (name, vm) in &spec.vms {
        let base = format!("$.spec.vms.{name}");
        if let Some(raw) = &vm.cloud_init {
            file(raw, format!("{base}.cloudInit"))?;
        }
        for (i, compose) in vm.compose_files.iter().enumerate() {
            let at = format!("{base}.composeFiles[{i}]");
            file(compose.file(), at.clone())?;
            for (j, raw) in compose.env_files().iter().enumerate() {
                file(raw, format!("{at}.envFiles[{j}]"))?;
            }
        }
        for (key, container) in &vm.containers {
            let at = format!("{base}.containers.{key}");
            if container
                .image
                .as_deref()
                .is_some_and(|image| !safe_image(image))
            {
                return Err(invalid(
                    format!("{at}.image"),
                    "use an image name or digest without registry credentials",
                ));
            }
            if !container.env.is_empty() {
                return Err(opaque(format!("{at}.env")));
            }
            if !container.command.is_empty() {
                return Err(opaque(format!("{at}.command")));
            }
            if let Some(build) = &container.build {
                if !build.args.is_empty() {
                    return Err(opaque(format!("{at}.build.args")));
                }
                let context = local_dir(
                    &build.context,
                    source,
                    output,
                    &format!("{at}.build.context"),
                )?;
                local_file(
                    build.dockerfile(),
                    &source.join(&build.context),
                    &context,
                    &format!("{at}.build.dockerfile"),
                )?;
            }
            for (i, bind) in container.volumes.iter().enumerate() {
                let path = format!("{at}.volumes[{i}]");
                let raw = bind.split(':').next().unwrap();
                let target = checked_volume_path(raw, output).map_err(|_| {
                    invalid(
                        &path,
                        "prepare a separate, allowed container bind directory in the target",
                    )
                })?;
                if !bind.ends_with(":ro") && shared(&target, protected) {
                    return Err(invalid(
                        &path,
                        "shared writable container bind; prepare a separate target directory",
                    ));
                }
            }
        }
    }
    for (name, cluster) in &spec.kubernetes.clusters {
        for (i, raw) in cluster.manifests.iter().enumerate() {
            file(
                raw,
                format!("$.spec.kubernetes.clusters.{name}.manifests[{i}]"),
            )?;
        }
    }
    Ok(())
}

// An '@' in an image reference is reserved for a digest, never user info.
fn safe_image(image: &str) -> bool {
    if image.contains("://") || image.contains(['?', '#']) || image.chars().any(char::is_whitespace)
    {
        return false;
    }
    let Some((_, digest)) = image.split_once('@') else {
        return true;
    };
    digest.split_once(':').is_some_and(|(algorithm, value)| {
        !algorithm.is_empty()
            && algorithm.bytes().all(|c| c.is_ascii_alphanumeric())
            && value.len() >= 32
            && value.bytes().all(|c| c.is_ascii_hexdigit())
    })
}

fn check_credentials(
    spec: &Spec,
    source: &Path,
    output: &Path,
    notes: &mut Vec<String>,
) -> Checked<()> {
    let file = |raw: &str, path: String| local_file(raw, source, output, &path);
    if let Some(oidc) = &spec.oidc {
        if let Some(raw) = &oidc.password_file {
            file(raw, "$.spec.oidc.passwordFile".into())?;
        }
        if let Some(raw) = oidc
            .uplink
            .as_ref()
            .and_then(|u| u.client_secret_file.as_deref())
        {
            if raw != "host" {
                if !relative(raw) {
                    return Err(invalid(
                        "$.spec.oidc.uplink.clientSecretFile",
                        "use host or a project-relative secret reference",
                    ));
                }
                notes.push("$.spec.oidc.uplink.clientSecretFile: provide the new project's secret separately before apply".into());
            }
        }
        for (i, user) in oidc.users.iter().enumerate() {
            if user
                .claims
                .iter()
                .any(|(key, value)| key != "role" || !value.is_string())
            {
                return Err(opaque(format!("$.spec.oidc.users[{i}]")));
            }
        }
    }
    for (name, provider) in &spec.service_providers {
        for (key, raw) in [
            ("passwordFile", &provider.password_file),
            ("accessKeyFile", &provider.access_key_file),
            ("secretKeyFile", &provider.secret_key_file),
        ] {
            if let Some(raw) = raw {
                file(raw, format!("$.spec.serviceProviders.{name}.{key}"))?;
            }
        }
    }
    let sources = &spec.observability.data_sources;
    for (kind, db) in [("postgres", &sources.postgres), ("mysql", &sources.mysql)] {
        if let Some(db) = db {
            for (name, entry) in &db.entries {
                if let Some(raw) = &entry.password_file {
                    file(
                        raw,
                        format!(
                            "$.spec.observability.dataSources.{kind}.entries.{name}.passwordFile"
                        ),
                    )?;
                }
            }
        }
    }
    if let Some(nats) = &sources.nats {
        for (name, entry) in &nats.entries {
            for (key, raw) in [
                ("passwordFile", &entry.password_file),
                ("tokenFile", &entry.token_file),
                ("credsFile", &entry.creds_file),
            ] {
                if let Some(raw) = raw {
                    file(
                        raw,
                        format!("$.spec.observability.dataSources.nats.entries.{name}.{key}"),
                    )?;
                }
            }
        }
    }
    Ok(())
}

fn opaque(path: String) -> super::Error {
    invalid(path, "opaque inline values may contain secrets; remove them and configure them separately in the fork")
}

fn relative(raw: &str) -> bool {
    !raw.is_empty()
        && Path::new(raw)
            .components()
            .all(|c| matches!(c, Component::Normal(_) | Component::CurDir))
}

fn local_dir(raw: &str, source: &Path, output: &Path, path: &str) -> Checked<PathBuf> {
    let bad = || {
        invalid(
            path,
            "prepare a separate target checkout directory at the same relative path",
        )
    };
    if !relative(raw) {
        return Err(bad());
    }
    let target = output.join(raw).canonicalize().map_err(|_| bad())?;
    if !target.is_dir() || !target.starts_with(output) || target.starts_with(source) {
        return Err(bad());
    }
    Ok(target)
}

fn local_file(raw: &str, source: &Path, output: &Path, path: &str) -> Checked<()> {
    let bad = || {
        invalid(
            path,
            "prepare an independent file at the same relative path inside the target checkout",
        )
    };
    if !relative(raw) {
        return Err(bad());
    }
    let target = output.join(raw).canonicalize().map_err(|_| bad())?;
    if !target.starts_with(output) || target.starts_with(source) || !target.is_file() {
        return Err(bad());
    }
    let new = fs::metadata(target).map_err(|_| bad())?;
    if let Ok(old) = fs::metadata(source.join(raw)) {
        if old.dev() == new.dev() && old.ino() == new.ino() {
            return Err(bad());
        }
    }
    Ok(())
}
