//! Install/uninstall of the root `vz-dns-bind` LaunchDaemon that hands port 53
//! to vz-edge (binary verification, marker, plist, launchctl).
use super::resolver::{atomic_write, read_existing};
use super::*;
use crate::exit::{EXIT_INVALID_INPUT, EXIT_RESOLVER};
use crate::failure::Failure;
use std::fs;
use std::os::unix::fs::PermissionsExt;
use std::path::{Path, PathBuf};

pub(super) fn install_bind_helper(explicit_uid: Option<u32>) -> Result<(PathBuf, Change), Failure> {
    let allow_uid = match explicit_uid {
        Some(uid) => uid,
        None => allow_uid()?,
    };
    if allow_uid == 0 {
        return Err(Failure::new(
            EXIT_INVALID_INPUT,
            "allow-uid must be a non-root user uid (pass --allow-uid or run via sudo from your account)",
        ));
    }
    let source = bind_helper_source_binary()?;
    let libexec_dir = Path::new(BIND_HELPER_LIBEXEC)
        .parent()
        .ok_or_else(|| Failure::new(EXIT_RESOLVER, "invalid bind-helper libexec path"))?;
    fs::create_dir_all(libexec_dir)
        .map_err(|error| io_failure("create directory", libexec_dir, error))?;
    fs::set_permissions(libexec_dir, fs::Permissions::from_mode(0o755))
        .map_err(|error| io_failure("set permissions on", libexec_dir, error))?;

    let binary = PathBuf::from(BIND_HELPER_LIBEXEC);
    let marker = PathBuf::from(BIND_HELPER_MARKER);
    let plist = PathBuf::from(BIND_HELPER_PLIST);
    let desired_marker = bind_helper_marker_content(allow_uid);
    let desired_plist = bind_helper_plist_content(allow_uid)?;

    let change = match read_existing(&marker)? {
        None => Change::Installed,
        Some(existing) => {
            ensure_bind_helper_owned(&marker, &existing)?;
            let binary_same = binary.is_file()
                && fs::read(&binary).ok().as_deref() == fs::read(&source).ok().as_deref();
            let plist_same = read_existing(&plist)?.as_deref() == Some(desired_plist.as_str());
            if existing == desired_marker && binary_same && plist_same {
                launchctl_kickstart_bind_helper()?;
                return Ok((plist, Change::Unchanged));
            }
            Change::Updated
        }
    };

    let digest = install_bind_helper_binary(&source, &binary, allow_uid)?;
    eprintln!(
        "vz-dns-bind installed from {} (sha256 {digest})",
        source.display()
    );
    atomic_write(&marker, desired_marker.as_bytes())
        .map_err(|error| io_failure("write", &marker, error))?;
    fs::set_permissions(&marker, fs::Permissions::from_mode(0o644))
        .map_err(|error| io_failure("set permissions on", &marker, error))?;

    let log_dir = Path::new(BIND_HELPER_LOG_DIR);
    fs::create_dir_all(log_dir).map_err(|error| io_failure("create directory", log_dir, error))?;
    atomic_write(&plist, desired_plist.as_bytes())
        .map_err(|error| io_failure("write", &plist, error))?;
    fs::set_permissions(&plist, fs::Permissions::from_mode(0o644))
        .map_err(|error| io_failure("set permissions on", &plist, error))?;

    launchctl_bootout_bind_helper();
    launchctl_bootstrap_bind_helper(&plist)?;
    launchctl_kickstart_bind_helper()?;
    Ok((plist, change))
}

pub(super) fn uninstall_bind_helper() -> Result<(PathBuf, Change), Failure> {
    let plist = PathBuf::from(BIND_HELPER_PLIST);
    let marker = PathBuf::from(BIND_HELPER_MARKER);
    let binary = PathBuf::from(BIND_HELPER_LIBEXEC);
    match read_existing(&marker)? {
        None if !plist.exists() && !binary.exists() => Ok((plist, Change::Absent)),
        None => Err(Failure::new(
            EXIT_RESOLVER,
            format!(
                "bind-helper marker missing at {}; refusing to remove unmanaged files",
                marker.display()
            ),
        )),
        Some(existing) => {
            ensure_bind_helper_owned(&marker, &existing)?;
            launchctl_bootout_bind_helper();
            let cleanup = std::process::Command::new(&binary)
                .arg("cleanup")
                .status()
                .map_err(|error| {
                    Failure::new(
                        EXIT_RESOLVER,
                        format!("bind-helper network cleanup failed: {error}"),
                    )
                })?;
            if !cleanup.success() {
                return Err(Failure::new(
                    EXIT_RESOLVER,
                    "bind-helper network cleanup failed; aliases and PF anchor were not confirmed removed",
                ));
            }
            if plist.exists() {
                fs::remove_file(&plist).map_err(|error| io_failure("remove", &plist, error))?;
            }
            if binary.exists() {
                fs::remove_file(&binary).map_err(|error| io_failure("remove", &binary, error))?;
            }
            fs::remove_file(&marker).map_err(|error| io_failure("remove", &marker, error))?;
            let _ = fs::remove_file(BIND_HELPER_SOCKET);
            Ok((plist, Change::Removed))
        }
    }
}

pub(super) fn allow_uid() -> Result<u32, Failure> {
    if let Ok(value) = std::env::var("SUDO_UID") {
        return value
            .parse::<u32>()
            .map_err(|_| Failure::new(EXIT_INVALID_INPUT, format!("invalid SUDO_UID: {value}")));
    }
    if let Ok(value) = std::env::var("VZCTL_DNS_BIND_ALLOW_UID") {
        return value.parse::<u32>().map_err(|_| {
            Failure::new(
                EXIT_INVALID_INPUT,
                format!("invalid VZCTL_DNS_BIND_ALLOW_UID: {value}"),
            )
        });
    }
    // SAFETY: getuid/geteuid take no arguments, cannot fail and touch no memory.
    let uid = unsafe { libc::getuid() };
    if uid == 0 {
        return Err(Failure::new(
            EXIT_INVALID_INPUT,
            "cannot infer allow-uid as root; pass --allow-uid <uid> or run via sudo from your user",
        ));
    }
    Ok(uid)
}

/// Expected locations of `vz-dns-bind` (F67). No CWD-relative or `$HOME`
/// candidates: this runs as root and must not pick up a binary planted by a
/// user-level process.
pub(super) fn bind_helper_source_candidates() -> Vec<PathBuf> {
    let mut candidates = Vec::new();
    if let Some(dir) = std::env::current_exe()
        .ok()
        .and_then(|exe| fs::canonicalize(exe).ok())
        .and_then(|exe| exe.parent().map(Path::to_path_buf))
    {
        // Installed next to the running vzctl (make install / pkg).
        candidates.push(dir.join("vz-dns-bind"));
    }
    candidates.push(PathBuf::from("/usr/local/bin/vz-dns-bind"));
    candidates.push(PathBuf::from("/opt/homebrew/bin/vz-dns-bind"));
    candidates
}

fn bind_helper_source_binary() -> Result<PathBuf, Failure> {
    if let Some(path) = std::env::var_os("VZCTL_DNS_BIND_BIN") {
        let path = PathBuf::from(path);
        if !path.is_absolute() {
            return Err(Failure::new(
                EXIT_INVALID_INPUT,
                format!(
                    "VZCTL_DNS_BIND_BIN must be an absolute path: {}",
                    path.display()
                ),
            ));
        }
        if path.is_file() {
            eprintln!(
                "warning: installing vz-dns-bind from VZCTL_DNS_BIND_BIN override {}",
                path.display()
            );
            return Ok(path);
        }
        return Err(Failure::new(
            EXIT_INVALID_INPUT,
            format!("VZCTL_DNS_BIND_BIN is not a file: {}", path.display()),
        ));
    }
    for path in bind_helper_source_candidates() {
        if path.is_file() {
            return Ok(path);
        }
    }
    Err(Failure::new(
        EXIT_INVALID_INPUT,
        "vz-dns-bind binary not found next to vzctl or in /usr/local/bin; run make install or set VZCTL_DNS_BIND_BIN to an absolute path",
    ))
}

/// Whether the installed root helper differs from the one shipped next to vzctl.
/// Both sides derive the Mac's network addresses, so they must match.
pub(super) fn bind_helper_outdated() -> bool {
    let shipped = bind_helper_source_candidates()
        .into_iter()
        .find(|path| path.is_file())
        .and_then(|path| fs::read(path).ok());
    match (shipped, fs::read(BIND_HELPER_LIBEXEC)) {
        (Some(shipped), Ok(installed)) => shipped != installed,
        _ => false,
    }
}

/// Ownership/permission policy for the source binary and its directory: owned
/// by root or the allowed user, not writable by group/others (F67).
pub(super) fn check_bind_helper_source_permissions(
    path: &Path,
    allow_uid: u32,
) -> Result<PathBuf, Failure> {
    use std::os::unix::fs::MetadataExt;
    let canonical = fs::canonicalize(path).map_err(|error| io_failure("resolve", path, error))?;
    let meta =
        fs::metadata(&canonical).map_err(|error| io_failure("inspect", &canonical, error))?;
    if !meta.is_file() {
        return Err(Failure::new(
            EXIT_INVALID_INPUT,
            format!(
                "vz-dns-bind source is not a regular file: {}",
                canonical.display()
            ),
        ));
    }
    let trusted_owner = |uid: u32| uid == 0 || uid == allow_uid;
    if !trusted_owner(meta.uid()) || meta.mode() & 0o022 != 0 {
        return Err(Failure::new(
            EXIT_INVALID_INPUT,
            format!(
                "refusing vz-dns-bind source {}: must be owned by root or uid {allow_uid} and not group/world-writable",
                canonical.display()
            ),
        ));
    }
    if let Some(parent) = canonical.parent() {
        let dir = fs::metadata(parent).map_err(|error| io_failure("inspect", parent, error))?;
        if !trusted_owner(dir.uid()) || dir.mode() & 0o022 != 0 {
            return Err(Failure::new(
                EXIT_INVALID_INPUT,
                format!(
                    "refusing vz-dns-bind source directory {}: must be owned by root or uid {allow_uid} and not group/world-writable",
                    parent.display()
                ),
            ));
        }
    }
    Ok(canonical)
}

pub(super) fn sha256_hex(bytes: &[u8]) -> String {
    use sha2::{Digest, Sha256};
    Sha256::digest(bytes)
        .iter()
        .map(|byte| format!("{byte:02x}"))
        .collect()
}

/// Validate the staged (root-owned) copy: Mach-O, valid code signature with
/// identifier `vz-dns-bind`, and optional pinned SHA-256.
pub(super) fn verify_bind_helper_binary(
    staged: &Path,
    bytes: &[u8],
    expected_sha256: Option<&str>,
) -> Result<String, Failure> {
    const MACHO_MAGICS: [[u8; 4]; 4] = [
        [0xcf, 0xfa, 0xed, 0xfe],
        [0xce, 0xfa, 0xed, 0xfe],
        [0xca, 0xfe, 0xba, 0xbe],
        [0xbe, 0xba, 0xfe, 0xca],
    ];
    if bytes.len() < 4 || !MACHO_MAGICS.iter().any(|magic| bytes[..4] == *magic) {
        return Err(Failure::new(
            EXIT_INVALID_INPUT,
            "vz-dns-bind source is not a Mach-O executable",
        ));
    }
    let digest = sha256_hex(bytes);
    if let Some(expected) = expected_sha256 {
        if !expected.eq_ignore_ascii_case(&digest) {
            return Err(Failure::new(
                EXIT_INVALID_INPUT,
                format!("vz-dns-bind SHA-256 mismatch: expected {expected}, got {digest}"),
            ));
        }
    }
    let verify = std::process::Command::new("/usr/bin/codesign")
        .args(["--verify", "--strict"])
        .arg(staged)
        .output()
        .map_err(|error| {
            Failure::new(
                EXIT_RESOLVER,
                format!("cannot run codesign --verify: {error}"),
            )
        })?;
    if !verify.status.success() {
        return Err(Failure::new(
            EXIT_INVALID_INPUT,
            format!(
                "vz-dns-bind code signature invalid: {}",
                String::from_utf8_lossy(&verify.stderr).trim()
            ),
        ));
    }
    let display = std::process::Command::new("/usr/bin/codesign")
        .args(["--display", "--verbose=2"])
        .arg(staged)
        .output()
        .map_err(|error| {
            Failure::new(
                EXIT_RESOLVER,
                format!("cannot run codesign --display: {error}"),
            )
        })?;
    let details = String::from_utf8_lossy(&display.stderr);
    // `codesign --sign -` keeps SwiftPM's linker identifier `vz-dns-bind-<uuid>`.
    let identifier_ok = details.lines().any(|line| {
        line.trim()
            .strip_prefix("Identifier=")
            .is_some_and(|id| id == "vz-dns-bind" || id.starts_with("vz-dns-bind-"))
    });
    if !identifier_ok {
        return Err(Failure::new(
            EXIT_INVALID_INPUT,
            "vz-dns-bind code signature identifier is not vz-dns-bind",
        ));
    }
    Ok(digest)
}

/// Read the source once, stage it 0700 inside the root-owned libexec dir,
/// verify the staged bytes and atomically move them into place. Verification
/// and install use the same bytes, so the user-writable source cannot be
/// swapped between check and copy.
fn install_bind_helper_binary(
    source: &Path,
    binary: &Path,
    allow_uid: u32,
) -> Result<String, Failure> {
    use std::io::Write as _;
    use std::os::unix::fs::OpenOptionsExt;
    let source = check_bind_helper_source_permissions(source, allow_uid)?;
    let bytes = fs::read(&source).map_err(|error| io_failure("read", &source, error))?;
    let staged = binary.with_extension("staged");
    let _ = fs::remove_file(&staged);
    let mut file = fs::OpenOptions::new()
        .write(true)
        .create_new(true)
        .mode(0o700)
        .custom_flags(libc::O_NOFOLLOW)
        .open(&staged)
        .map_err(|error| io_failure("stage", &staged, error))?;
    file.write_all(&bytes)
        .and_then(|_| file.sync_all())
        .map_err(|error| io_failure("stage", &staged, error))?;
    drop(file);
    let expected = std::env::var("VZCTL_DNS_BIND_SHA256").ok();
    let digest = match verify_bind_helper_binary(&staged, &bytes, expected.as_deref()) {
        Ok(digest) => digest,
        Err(failure) => {
            let _ = fs::remove_file(&staged);
            return Err(failure);
        }
    };
    fs::set_permissions(&staged, fs::Permissions::from_mode(0o755))
        .map_err(|error| io_failure("set permissions on", &staged, error))?;
    fs::rename(&staged, binary).map_err(|error| io_failure("install", binary, error))?;
    Ok(digest)
}

fn bind_helper_marker_content(allow_uid: u32) -> String {
    format!("{MANAGED_MARKER}\n# allow-uid: {allow_uid}\n")
}

pub(super) fn bind_helper_plist_content(allow_uid: u32) -> Result<String, Failure> {
    let log = format!("{BIND_HELPER_LOG_DIR}/dns-bind.log");
    let err = format!("{BIND_HELPER_LOG_DIR}/dns-bind.error.log");
    Ok(BIND_HELPER_PLIST_TEMPLATE
        .replace("__BINARY_PATH__", BIND_HELPER_LIBEXEC)
        .replace("__ALLOW_UID__", &allow_uid.to_string())
        .replace("__SOCKET_PATH__", BIND_HELPER_SOCKET)
        .replace("__LOG_PATH__", &log)
        .replace("__ERROR_LOG_PATH__", &err))
}

fn ensure_bind_helper_owned(path: &Path, content: &str) -> Result<(), Failure> {
    if content.lines().any(|line| line == MANAGED_MARKER)
        && content
            .lines()
            .any(|line| line.starts_with("# allow-uid: "))
    {
        Ok(())
    } else {
        Err(Failure::new(
            EXIT_RESOLVER,
            format!(
                "bind-helper collision at {}; file is not managed by vzctl",
                path.display()
            ),
        ))
    }
}

fn launchctl_bootout_bind_helper() {
    let _ = std::process::Command::new("launchctl")
        .args(["bootout", &format!("system/{BIND_HELPER_LABEL}")])
        .status();
}

fn launchctl_bootstrap_bind_helper(plist: &Path) -> Result<(), Failure> {
    let status = std::process::Command::new("launchctl")
        .args(["bootstrap", "system", &plist.display().to_string()])
        .status()
        .map_err(|error| {
            Failure::new(
                EXIT_RESOLVER,
                format!("launchctl bootstrap failed: {error}; run this command with sudo"),
            )
        })?;
    if status.success() {
        Ok(())
    } else {
        Err(Failure::new(
            EXIT_RESOLVER,
            "launchctl bootstrap failed; run this command with sudo",
        ))
    }
}

fn launchctl_kickstart_bind_helper() -> Result<(), Failure> {
    let status = std::process::Command::new("launchctl")
        .args(["kickstart", "-k", &format!("system/{BIND_HELPER_LABEL}")])
        .status()
        .map_err(|error| {
            Failure::new(
                EXIT_RESOLVER,
                format!("launchctl kickstart failed: {error}"),
            )
        })?;
    if status.success() {
        Ok(())
    } else {
        Err(Failure::new(
            EXIT_RESOLVER,
            "launchctl kickstart failed; run this command with sudo",
        ))
    }
}
