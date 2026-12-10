//! Resolve the host tools shipped by source installs, tarballs and macOS packages.

use std::env;
use std::fs;
use std::os::unix::fs::PermissionsExt;
use std::path::{Path, PathBuf};

pub(crate) const BUILD_ROOT: &str = env!("VZCTL_BUILD_SOURCE_ROOT");
pub(crate) const BUILD_COMMIT: &str = env!("VZCTL_BUILD_COMMIT");
pub(crate) const REINSTALL: &str =
    "vzctl wurde aus einem Checkout gebaut, der nicht mehr existiert; neu installieren: `make install`";

pub(crate) fn resolve(name: &str) -> Result<PathBuf, String> {
    let paths = candidates(name);
    if let Some(path) = paths.iter().find(|p| is_executable(p)) {
        return Ok(fs::canonicalize(path).unwrap_or_else(|_| path.to_owned()));
    }
    let checked = paths
        .iter()
        .map(|p| p.display().to_string())
        .collect::<Vec<_>>()
        .join(", ");
    let hint = if !cfg!(feature = "packaged") && !Path::new(BUILD_ROOT).is_dir() {
        REINSTALL
    } else {
        match name {
            "qemu-img" => "run `make install-qemu-img` or set VZCTL_QEMU_IMG",
            "caddy" | "dex" => "run `make vendor && make install-vendor`",
            _ => "run `make install`",
        }
    };
    Err(format!(
        "{name} executable not found (checked {checked}); {hint}"
    ))
}

fn candidates(name: &str) -> Vec<PathBuf> {
    let daemon_override = match name {
        "vz-helper" => env::var_os("VZCTL_HELPER_PATH"),
        "vz-supervisor" => env::var_os("VZCTL_SUPERVISOR_PATH"),
        _ => None,
    };
    if let Some(path) = daemon_override {
        return vec![path.into()];
    }
    let mut paths = Vec::new();
    if name == "qemu-img" {
        paths.extend(env::var_os("VZCTL_QEMU_IMG").map(PathBuf::from));
    }
    if let Some(root) = env::var_os("VZCTL_SOURCE_ROOT").filter(|p| !p.is_empty()) {
        paths.extend(checkout_candidates(Path::new(&root), name));
    }
    let exe = env::current_exe().and_then(fs::canonicalize).ok();
    paths.extend(installed_candidates(
        name,
        &crate::state_dir(),
        exe.as_deref().and_then(Path::parent),
    ));
    if matches!(name, "vz-helper" | "vz-supervisor") {
        paths.extend(env::var_os("VZCTL_DAEMON_DIR").map(|dir| PathBuf::from(dir).join(name)));
    }
    if name == "qemu-img" {
        paths.extend(search_dirs().into_iter().map(|dir| dir.join(name)));
    }
    if !cfg!(feature = "packaged") {
        paths.extend(checkout_candidates(Path::new(BUILD_ROOT), name));
    }
    paths
}

fn installed_candidates(name: &str, state: &Path, bin_dir: Option<&Path>) -> Vec<PathBuf> {
    let bundled = Path::new(name).join(name);
    let mut paths = vec![
        state.join("libexec").join(&bundled),
        state.join("bin").join(name),
    ];
    if let Some(dir) = bin_dir {
        paths.extend([
            dir.join(name),
            dir.join("libexec").join(&bundled),
            dir.join("../libexec/vzctl").join(&bundled),
            dir.join("../libexec").join(&bundled),
        ]);
    }
    paths.push(Path::new("/usr/local/libexec/vzctl").join(&bundled));
    paths
}

fn checkout_candidates(root: &Path, name: &str) -> Vec<PathBuf> {
    match name {
        "vzctl-oidc-simple" => ["target/debug", "target/release"]
            .map(|d| root.join(d).join(name))
            .into(),
        "vz-helper" | "vz-supervisor" => ["daemon/.build/debug", "daemon/.build/release"]
            .map(|d| root.join(d).join(name))
            .into(),
        _ => vec![root.join("daemon/Vendor").join(name).join(name)],
    }
}

fn search_dirs() -> Vec<PathBuf> {
    let mut dirs = Vec::new();
    if let Some(path) = env::var_os("PATH") {
        dirs.extend(env::split_paths(&path));
    }
    if let Some(home) = env::var_os("HOME").map(PathBuf::from) {
        dirs.push(home.join(".local/bin"));
    }
    dirs.extend([
        PathBuf::from("/opt/homebrew/bin"),
        PathBuf::from("/usr/local/bin"),
        PathBuf::from("/Library/Application Support/com.canonical.multipass/bin"),
    ]);
    dirs
}

fn is_executable(path: &Path) -> bool {
    fs::metadata(path)
        .map(|meta| meta.is_file() && meta.permissions().mode() & 0o111 != 0)
        .unwrap_or(false)
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn source_override_and_installed_tools_take_precedence_over_the_build_checkout() {
        let _lock = crate::test_env::lock();
        let root = env::temp_dir().join(format!("vzctl-tool-order-{}", std::process::id()));
        let state = root.join("state");
        let source = root.join("checkout");
        let installed = state.join("bin/dex");
        let overridden = source.join("daemon/Vendor/dex/dex");
        for path in [&installed, &overridden] {
            fs::create_dir_all(path.parent().unwrap()).unwrap();
            fs::write(path, b"").unwrap();
            fs::set_permissions(path, fs::Permissions::from_mode(0o755)).unwrap();
        }
        let old_state = env::var_os("VZCTL_STATE_DIR");
        let old_source = env::var_os("VZCTL_SOURCE_ROOT");
        env::set_var("VZCTL_STATE_DIR", &state);
        env::set_var("VZCTL_SOURCE_ROOT", &source);
        assert_eq!(resolve("dex").unwrap(), overridden.canonicalize().unwrap());
        fs::remove_file(overridden).unwrap();
        assert_eq!(resolve("dex").unwrap(), installed.canonicalize().unwrap());
        for (key, value) in [
            ("VZCTL_STATE_DIR", old_state),
            ("VZCTL_SOURCE_ROOT", old_source),
        ] {
            if let Some(value) = value {
                env::set_var(key, value);
            } else {
                env::remove_var(key);
            }
        }
        fs::remove_dir_all(root).unwrap();
    }

    #[test]
    fn packaged_vendor_layouts_are_checked_before_path_and_checkout() {
        let paths = installed_candidates(
            "qemu-img",
            Path::new("/state"),
            Some(Path::new("/distribution")),
        );
        assert_eq!(paths[0], Path::new("/state/libexec/qemu-img/qemu-img"));
        assert!(paths.contains(&PathBuf::from("/distribution/libexec/qemu-img/qemu-img")));
        assert!(paths.contains(&PathBuf::from(
            "/distribution/../libexec/vzctl/qemu-img/qemu-img"
        )));
        assert!(search_dirs().contains(&PathBuf::from(
            "/Library/Application Support/com.canonical.multipass/bin"
        )));
        assert!(search_dirs().contains(&PathBuf::from("/opt/homebrew/bin")));
        if !cfg!(feature = "packaged") {
            assert_eq!(
                candidates("qemu-img").last(),
                Some(&Path::new(BUILD_ROOT).join("daemon/Vendor/qemu-img/qemu-img"))
            );
        }
    }
}
