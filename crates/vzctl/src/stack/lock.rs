//! Portable pins for the inputs selected by spec.sources and spec.images.
//! Only the explicit write command publishes a file. Checking never prepares inputs.
use super::{
    emit_failure, emit_success, emit_validation_failure, next_value, parse_format_arg, Format,
};
use crate::config::{self, Environment, ImageConfig};
use crate::exit::{EXIT_INVALID_INPUT, EXIT_USAGE};
use crate::failure::Failure;
use crate::{image, sources};
use serde::{de, Deserialize, Serialize};
use serde_json::json;
use sha2::{Digest, Sha256};
use std::collections::BTreeMap;
use std::fs;
use std::os::unix::fs::MetadataExt;
use std::path::{Path, PathBuf};
use std::process::ExitCode;

const COMMAND: &str = "stack.lock";
const FILE: &str = "hypernetwork.lock.json";
const VERSION: &str = "vzctl.dev/stack-lock/v1";

// Allowlist the portable fields. Never serialize a checkout, URL, manifest,
// absolute path, marker, hook, build timestamp or the configuration itself.
#[derive(Debug, Deserialize, Eq, PartialEq, Serialize)]
#[serde(deny_unknown_fields)]
struct Lockfile {
    #[serde(rename = "apiVersion")]
    version: String,
    #[serde(deserialize_with = "unique_entries")]
    sources: BTreeMap<String, Source>,
    #[serde(deserialize_with = "unique_entries")]
    images: BTreeMap<String, Image>,
}

// A regular JSON map silently accepts the last of two conflicting pins.
fn unique_entries<'de, D, T>(input: D) -> Result<BTreeMap<String, T>, D::Error>
where
    D: de::Deserializer<'de>,
    T: Deserialize<'de>,
{
    struct Entries<T>(std::marker::PhantomData<T>);
    impl<'de, T: Deserialize<'de>> de::Visitor<'de> for Entries<T> {
        type Value = BTreeMap<String, T>;

        fn expecting(&self, out: &mut std::fmt::Formatter) -> std::fmt::Result {
            out.write_str("a map of unique stack keys")
        }

        fn visit_map<A: de::MapAccess<'de>>(self, mut map: A) -> Result<Self::Value, A::Error> {
            let mut entries = BTreeMap::new();
            while let Some((key, value)) = map.next_entry::<String, T>()? {
                if entries.insert(key, value).is_some() {
                    return Err(de::Error::custom("duplicate lock entry"));
                }
            }
            Ok(entries)
        }
    }
    input.deserialize_map(Entries(std::marker::PhantomData))
}

#[derive(Debug, Deserialize, Eq, PartialEq, Serialize)]
#[serde(deny_unknown_fields)]
struct Source {
    commit: String,
}

#[derive(Debug, Deserialize, Eq, PartialEq, Serialize)]
#[serde(deny_unknown_fields)]
struct Image {
    from: String,
    canonical_alias: String,
    #[serde(skip_serializing_if = "Option::is_none")]
    tag: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    upstream_digest: Option<String>,
    sha256: String,
    #[serde(skip_serializing_if = "Option::is_none")]
    sealed_sha256: Option<String>,
}

struct Options {
    config: PathBuf,
    check: bool,
}

fn parse(args: &[String]) -> Result<Options, Failure> {
    let mut config = PathBuf::from(".");
    let mut check = false;
    let mut index = 0;
    while let Some(arg) = args.get(index) {
        match arg.as_str() {
            "-C" | "--config" => {
                index += 1;
                let path = next_value(args, index, "-C requires a path")?;
                if path.starts_with('-') || path.is_empty() {
                    return Err(Failure::new(EXIT_USAGE, "-C requires a path"));
                }
                config = PathBuf::from(path);
            }
            "--format" => {
                index += 1;
                parse_format_arg(args.get(index))?;
            }
            "--check" => check = true,
            _ => {
                return Err(Failure::new(
                    EXIT_USAGE,
                    format!("unknown stack lock option: {arg}"),
                ))
            }
        }
        index += 1;
    }
    Ok(Options {
        config: config::config_path(&config),
        check,
    })
}

pub(super) fn command(args: &[String], format: Format) -> ExitCode {
    if crate::help::first_is_help(args) {
        crate::help::print_topic("stack");
        return ExitCode::SUCCESS;
    }
    let fail = |failure: Failure| {
        emit_failure(format, COMMAND, &failure);
        ExitCode::from(failure.code)
    };
    let options = match parse(args) {
        Ok(options) => options,
        Err(failure) => return fail(failure),
    };
    let env = match config::validate_path(&options.config) {
        Ok(env) => env,
        Err(issues) => {
            emit_validation_failure(format, COMMAND, &options.config, &issues);
            return ExitCode::from(EXIT_INVALID_INPUT);
        }
    };
    let result = if options.check {
        check(&options.config, &env).map(|verified| (verified.lock, "verified"))
    } else {
        write(&options.config, &env)
    };
    match result {
        Err(failure) => fail(failure),
        Ok((lock, change)) => {
            let message = format!(
                "{FILE} {change} ({} sources, {} images)",
                lock.sources.len(),
                lock.images.len()
            );
            emit_success(
                format,
                COMMAND,
                json!({"file": FILE, "change": change, "lock": lock}),
                message,
            );
            ExitCode::SUCCESS
        }
    }
}

fn invalid(message: impl std::fmt::Display) -> Failure {
    Failure::new(EXIT_INVALID_INPUT, format!("{FILE}: {message}"))
}

fn lock_path(config: &Path) -> Result<PathBuf, Failure> {
    let dir = config::config_dir(config).canonicalize().map_err(invalid)?;
    let path = dir.join(FILE);
    match fs::symlink_metadata(&path) {
        Ok(metadata)
            if !metadata.is_file()
                || config::config_path(config).canonicalize().ok().as_ref() == Some(&path) =>
        {
            return Err(invalid(
                "expected a regular file distinct from the stack YAML",
            ));
        }
        Err(e) if e.kind() != std::io::ErrorKind::NotFound => return Err(invalid(e)),
        _ => {}
    }
    Ok(path)
}

fn read(path: &Path) -> Result<Lockfile, Failure> {
    let bytes = fs::read(path).map_err(|error| {
        if error.kind() == std::io::ErrorKind::NotFound {
            invalid("missing lockfile, run vzctl stack lock first")
        } else {
            invalid(error)
        }
    })?;
    // Read the header independently so a future version with different fields
    // gets a version diagnostic. Never echo arbitrary contents of the file.
    #[derive(Deserialize)]
    struct Header {
        #[serde(rename = "apiVersion")]
        version: String,
    }
    let malformed = |error: serde_json::Error| {
        invalid(format!(
            "invalid lockfile at line {}, column {} (check for missing, unknown or duplicate keys)",
            error.line(),
            error.column()
        ))
    };
    if serde_json::from_slice::<Header>(&bytes)
        .map_err(malformed)?
        .version
        != VERSION
    {
        return Err(invalid(format!(
            "unsupported apiVersion, expected {VERSION}"
        )));
    }
    serde_json::from_slice(&bytes).map_err(malformed)
}

fn write(config: &Path, env: &Environment) -> Result<(Lockfile, &'static str), Failure> {
    let path = lock_path(config)?;
    // Do not downgrade a newer format or replace unrelated user data.
    let existing = || {
        path.try_exists()
            .map_err(invalid)?
            .then(|| read(&path))
            .transpose()
    };
    let previous = existing()?;
    let verified = resolve(&path, env, None, BTreeMap::new())?;
    let mut bytes = serde_json::to_vec_pretty(&verified.lock).map_err(invalid)?;
    bytes.push(b'\n');

    // Serialize only publication with stack edits. Hashing disks and asking
    // Git about a branch must not hold up the editor or another writer.
    let target = config.canonicalize().map_err(invalid)?;
    let _guard = config::ConfigLock::acquire(&target).map_err(invalid)?;
    let inputs = |env: &Environment| {
        serde_json::to_vec(&(&env.spec.project, &env.spec.sources, &env.spec.images))
            .map_err(invalid)
    };
    let current =
        config::validate_path(config).map_err(|_| invalid("stack changed while resolving"))?;
    if lock_path(config)? != path || inputs(env)? != inputs(&current)? {
        return Err(invalid(
            "stack changed while resolving, retry with the current YAML",
        ));
    }
    verified.check_files()?;
    let change = if fs::read(&path).is_ok_and(|old| old == bytes) {
        "unchanged"
    } else {
        if existing()? != previous {
            return Err(invalid(
                "lockfile changed while resolving, review it and retry",
            ));
        }
        config::write_durable(&path, &bytes).map_err(invalid)?;
        "written"
    };
    Ok((verified.lock, change))
}

/// Non-portable data lives only for the lifetime of one plan/apply.
#[derive(Debug)]
pub(crate) struct Verified {
    lock: Lockfile,
    files: BTreeMap<String, BaseFile>,
}

pub(crate) fn check(config: &Path, env: &Environment) -> Result<Verified, Failure> {
    let path = lock_path(config)?;
    let expected = read(&path)?;
    resolve(&path, env, Some(&expected), BTreeMap::new())
}

impl Verified {
    /// Re-read the same pins with the YAML snapshot used by the reconciler.
    pub(crate) fn recheck(&self, config: &Path, env: &Environment) -> Result<(), Failure> {
        let path = lock_path(config)?;
        if read(&path)? != self.lock {
            return Err(invalid("lockfile changed during this run"));
        }
        let hashed = self
            .files
            .iter()
            .map(|(key, file)| {
                (
                    file.path.clone(),
                    (file.stamp, self.lock.images[key].digest().to_owned()),
                )
            })
            .collect();
        resolve(&path, env, Some(&self.lock), hashed)?;
        // Also verify the original paths that will be sent to vm create, even
        // if the alias now references a different copy of identical content.
        self.check_files()
    }

    /// Bind the pins to the journal generation, never to the resource inventory.
    pub(crate) fn digest(&self) -> Result<String, Failure> {
        let input = serde_json::to_vec(&self.lock).map_err(invalid)?;
        Ok(hex::encode(Sha256::digest(input)))
    }

    /// Pass the exact verified file to vm create, without another alias lookup.
    pub(crate) fn base(&self, key: &str) -> Result<PathBuf, Failure> {
        let file = self
            .files
            .get(key)
            .ok_or_else(|| invalid(format!("images.{key}: missing entry")))?;
        if Stamp::read(&file.path) != Ok(file.stamp) {
            return Err(invalid(format!(
                "images.{key}: image changed after verification"
            )));
        }
        Ok(file.path.clone())
    }

    pub(crate) fn check_files(&self) -> Result<(), Failure> {
        for key in self.files.keys() {
            self.base(key)?;
        }
        Ok(())
    }
}

fn resolve(
    path: &Path,
    env: &Environment,
    expected: Option<&Lockfile>,
    mut hashed: BTreeMap<PathBuf, (Stamp, String)>,
) -> Result<Verified, Failure> {
    let mut lock = Lockfile {
        version: VERSION.to_string(),
        sources: BTreeMap::new(),
        images: BTreeMap::new(),
    };
    let mut files = BTreeMap::new();
    let mut issues = Vec::new();
    let dir = path.parent().expect("lockfile has a parent");
    for checkout in sources::checkouts(env, dir, &crate::state_dir()) {
        let name = &checkout.name;
        let old = expected.and_then(|lock| lock.sources.get(name));
        if expected.is_some() && old.is_none() {
            issues.push(format!("sources.{name}: missing entry"));
            continue;
        }
        match sources::locked_commit(&checkout, path) {
            Ok(commit) => {
                if old.is_some_and(|source| source.commit != commit) {
                    issues.push(format!("sources.{name}: commit changed (now {commit})"));
                }
                lock.sources.insert(checkout.name, Source { commit });
            }
            Err(reason) => issues.push(format!("sources.{name}: {reason}")),
        }
    }
    let images_dir = crate::image_cli::images_dir();
    for (name, image) in &env.spec.images {
        let old = expected.and_then(|lock| lock.images.get(name));
        if expected.is_some() && old.is_none() {
            issues.push(format!("images.{name}: missing entry"));
            continue;
        }
        match resolve_image(&images_dir, image, &mut hashed) {
            Ok((pin, file)) => {
                if let Some(old) = old.filter(|old| **old != pin) {
                    issues.push(format!("images.{name}: {} changed", old.changed(&pin)));
                }
                lock.images.insert(name.clone(), pin);
                files.insert(name.clone(), file);
            }
            Err(reason) => issues.push(format!("images.{name}: {reason}")),
        }
    }
    if let Some(expected) = expected {
        for name in expected
            .sources
            .keys()
            .filter(|name| !env.spec.sources.contains_key(*name))
        {
            issues.push(format!("sources.{name}: unexpected entry"));
        }
        for name in expected
            .images
            .keys()
            .filter(|name| !env.spec.images.contains_key(*name))
        {
            issues.push(format!("images.{name}: unexpected entry"));
        }
    }
    if !issues.is_empty() {
        return Err(invalid(issues.join("\n")));
    }
    Ok(Verified { lock, files })
}

impl Image {
    fn changed(&self, current: &Self) -> &'static str {
        if self.from != current.from || self.canonical_alias != current.canonical_alias {
            "alias"
        } else if self.tag != current.tag {
            "tag"
        } else if self.sealed_sha256 != current.sealed_sha256 {
            "sealed SHA-256"
        } else if self.sha256 != current.sha256 {
            "pull SHA-256"
        } else {
            "upstream digest"
        }
    }

    fn digest(&self) -> &str {
        self.sealed_sha256.as_ref().unwrap_or(&self.sha256)
    }
}

fn sha256(value: &serde_json::Value) -> Result<String, &'static str> {
    let digest = value.as_str().ok_or("missing SHA-256 in alias manifest")?;
    if digest.len() != 64 || !digest.bytes().all(|b| b.is_ascii_hexdigit()) {
        return Err("invalid SHA-256 in alias manifest");
    }
    Ok(digest.to_ascii_lowercase())
}

fn resolve_image(
    dir: &Path,
    image: &ImageConfig,
    hashed: &mut BTreeMap<PathBuf, (Stamp, String)>,
) -> Result<(Image, BaseFile), &'static str> {
    let (path, manifest) = image::stack_base(dir, &image.from, image.tag.as_deref())?;
    let upstream_digest = match manifest.get("source") {
        None => None,
        Some(source) => {
            let algorithm = source["algorithm"]
                .as_str()
                .ok_or("missing upstream algorithm")?;
            let digest = source["digest"].as_str().ok_or("missing upstream digest")?;
            let (algorithm, digest) =
                image::PullVerification::parse_expect_digest(&format!("{algorithm}:{digest}"))
                    .map_err(|_| "invalid upstream digest")?;
            Some(format!("{algorithm}:{digest}"))
        }
    };
    let pin = Image {
        from: image.from.clone(),
        canonical_alias: manifest["canonical_alias"]
            .as_str()
            .ok_or("missing canonical alias")?
            .to_owned(),
        tag: image.tag.clone(),
        upstream_digest,
        sha256: sha256(&manifest["image"]["sha256"])?,
        sealed_sha256: image
            .tag
            .as_ref()
            .map(|tag| sha256(&manifest["tags"][tag]["sealed_image"]["sha256"]))
            .transpose()?,
    };
    let stamp = Stamp::read(&path)?;
    if !hashed.contains_key(&path) {
        let digest = image::sha256_file(&path).map_err(|_| "cannot read image file")?;
        if stamp != Stamp::read(&path)? {
            return Err("image changed while hashing");
        }
        hashed.insert(path.clone(), (stamp, digest));
    }
    let (previous, digest) = &hashed[&path];
    if *previous != stamp {
        return Err("image changed after verification");
    }
    if digest != pin.digest() {
        return Err(if pin.tag.is_some() {
            "sealed file SHA-256 does not match the manifest"
        } else {
            "pull object SHA-256 does not match the manifest"
        });
    }
    Ok((pin, BaseFile { path, stamp }))
}

#[derive(Debug)]
struct BaseFile {
    path: PathBuf,
    stamp: Stamp,
}

// Detect a replacement after verification without rehashing a multi-GiB disk
// for every VM. Never use metadata as a substitute for the initial SHA-256.
#[derive(Clone, Copy, Debug, Eq, PartialEq)]
struct Stamp {
    device: u64,
    inode: u64,
    size: u64,
    modified: (i64, i64),
    changed: (i64, i64),
}

impl Stamp {
    fn read(path: &Path) -> Result<Self, &'static str> {
        let m = fs::metadata(path).map_err(|_| "cannot inspect image file")?;
        Ok(Self {
            device: m.dev(),
            inode: m.ino(),
            size: m.len(),
            modified: (m.mtime(), m.mtime_nsec()),
            changed: (m.ctime(), m.ctime_nsec()),
        })
    }
}
