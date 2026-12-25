//! Verified iwatch releases on disk, one directory per tag. An unreachable
//! GitHub then stages the same binary as before instead of none.
use super::*;

/// Names the version staged last, for when `latest` cannot be resolved.
const LAST_VERSION: &str = "last-version";

pub(super) struct ReleaseCache<'a> {
    root: &'a Path,
}

impl<'a> ReleaseCache<'a> {
    pub(super) fn new(root: &'a Path) -> Self {
        Self { root }
    }

    /// Stages the latest release; without one, the version staged last.
    pub(super) fn stage_latest(
        &self,
        lookup: impl FnOnce() -> Result<String, GuestUtilsError>,
        dest: &Path,
        fetch: &mut Fetch<'_>,
    ) -> Result<String, GuestUtilsError> {
        let latest = lookup().and_then(|version| {
            self.stage(&version, dest, fetch)?;
            self.remember(&version)?;
            Ok(version)
        });
        latest.or_else(|error| {
            let version = fs::read_to_string(self.root.join(LAST_VERSION)).unwrap_or_default();
            if version.is_empty() || self.unpack(&version, dest).is_err() {
                return Err(error);
            }
            eprintln!("warning: using cached iwatch {version}: {error}");
            Ok(version)
        })
    }

    /// Stages exactly `version`, downloading it unless a valid copy is cached.
    pub(super) fn stage(
        &self,
        version: &str,
        dest: &Path,
        fetch: &mut Fetch<'_>,
    ) -> Result<(), GuestUtilsError> {
        if self.unpack(version, dest).is_ok() {
            return Ok(());
        }
        self.download(version, fetch)?;
        self.unpack(version, dest)
    }

    /// Extracts the cached release after checking it against its checksums.
    fn unpack(&self, version: &str, dest: &Path) -> Result<(), GuestUtilsError> {
        let release = self.root.join(release_tag_of(version)?);
        let archive = verified_archive(&release, version)?;
        let work = tempfile::tempdir_in(dest.parent().unwrap_or(dest)).map_err(cache_error)?;
        extract_iwatch(&archive, work.path(), dest)?;
        set_executable(dest)
    }

    /// Publishes a complete, verified download; a damaged entry is replaced.
    fn download(&self, version: &str, fetch: &mut Fetch<'_>) -> Result<(), GuestUtilsError> {
        let release = self.root.join(release_tag_of(version)?);
        fs::create_dir_all(self.root).map_err(cache_error)?;
        let staging = tempfile::tempdir_in(self.root).map_err(cache_error)?;
        let archive = iwatch_archive_name(version);
        let checksums = staging.path().join(CHECKSUMS);
        download_release_asset(version, CHECKSUMS, &checksums, fetch)?;
        expected_sha256(staging.path(), &archive)?;
        download_release_asset(version, &archive, &staging.path().join(&archive), fetch)?;
        verified_archive(staging.path(), version)?;
        if release.exists() && verified_archive(&release, version).is_err() {
            fs::remove_dir_all(&release).map_err(cache_error)?;
        }
        match fs::rename(staging.path(), &release) {
            // A concurrent apply published the same verified release first.
            Err(_) if verified_archive(&release, version).is_ok() => Ok(()),
            result => result.map_err(cache_error),
        }
    }

    fn remember(&self, version: &str) -> Result<(), GuestUtilsError> {
        crate::config::write_durable(&self.root.join(LAST_VERSION), version.as_bytes())
            .map_err(GuestUtilsError::new)
    }
}

fn expected_sha256(release: &Path, archive: &str) -> Result<String, GuestUtilsError> {
    let checksums = fs::read_to_string(release.join(CHECKSUMS))
        .map_err(|error| GuestUtilsError::new(format!("read {CHECKSUMS}: {error}")))?;
    parse_checksums(&checksums, archive)
}

/// Archive in `release` if it matches the published checksum.
fn verified_archive(release: &Path, version: &str) -> Result<PathBuf, GuestUtilsError> {
    let name = iwatch_archive_name(version);
    let expected = expected_sha256(release, &name)?;
    let archive = release.join(name);
    let actual = sha256_file(&archive)?;
    if actual != expected {
        return Err(GuestUtilsError::new(format!(
            "iwatch archive sha256 mismatch: expected {expected} got {actual}"
        )));
    }
    Ok(archive)
}

fn cache_error(error: std::io::Error) -> GuestUtilsError {
    GuestUtilsError::new(format!("iwatch cache: {error}"))
}

#[cfg(test)]
mod tests {
    use super::*;

    /// Release server with one version whose binary holds the version itself.
    struct Server {
        dir: tempfile::TempDir,
        online: bool,
        downloads: usize,
    }

    impl Server {
        fn new() -> Self {
            Self {
                dir: tempfile::tempdir().unwrap(),
                online: true,
                downloads: 0,
            }
        }

        fn lookup(&self, version: &str) -> Result<String, GuestUtilsError> {
            let offline = || GuestUtilsError::new("offline");
            self.online.then(|| version.to_string()).ok_or_else(offline)
        }

        /// Stages the latest release into a fresh directory; returns version and binary.
        fn stage(&mut self, version: &str) -> Result<(String, String), GuestUtilsError> {
            let out = tempfile::tempdir().unwrap();
            let dest = out.path().join("iwatch");
            let cache = self.dir.path().join("cache");
            let latest = self.lookup(version);
            let staged =
                ReleaseCache::new(&cache).stage_latest(|| latest, &dest, &mut |url, _, path| {
                    self.serve(url, version, path)
                })?;
            assert_eq!(fs::read_dir(out.path()).unwrap().count(), 1);
            Ok((staged, fs::read_to_string(dest).unwrap()))
        }

        fn serve(&mut self, url: &str, version: &str, path: &Path) -> Result<(), GuestUtilsError> {
            if !self.online {
                return Err(GuestUtilsError::new("offline"));
            }
            self.downloads += 1;
            let archive = self.dir.path().join(iwatch_archive_name(version));
            fs::write(self.dir.path().join("iwatch"), version).unwrap();
            if url.ends_with(CHECKSUMS) {
                let tar = Command::new("tar")
                    .arg("-czf")
                    .arg(&archive)
                    .arg("-C")
                    .arg(self.dir.path())
                    .arg("iwatch")
                    .status();
                assert!(tar.unwrap().success());
                let sha = sha256_file(&archive).unwrap();
                fs::write(path, format!("{sha}  {}\n", iwatch_archive_name(version))).unwrap();
            } else {
                fs::copy(&archive, path).unwrap();
            }
            Ok(())
        }

        fn cached_archive(&self, version: &str) -> PathBuf {
            let release = self.dir.path().join("cache").join(version);
            release.join(iwatch_archive_name(version))
        }
    }

    fn staged(version: &str) -> (String, String) {
        (version.to_string(), version.to_string())
    }

    #[test]
    fn outage_stages_the_same_binary_and_recovery_downloads_nothing() {
        let mut server = Server::new();
        assert_eq!(server.stage("v1.0.0").unwrap(), staged("v1.0.0"));
        assert_eq!(server.downloads, 2);
        server.online = false;
        assert_eq!(server.stage("v1.0.0").unwrap(), staged("v1.0.0"));
        server.online = true;
        assert_eq!(server.stage("v1.0.0").unwrap(), staged("v1.0.0"));
        assert_eq!(server.downloads, 2);
        assert_eq!(server.stage("v1.1.0").unwrap(), staged("v1.1.0"));
        assert_eq!(server.downloads, 4);
        server.online = false;
        assert_eq!(server.stage("v1.1.0").unwrap(), staged("v1.1.0"));
    }

    #[test]
    fn first_failed_download_reports_the_outage() {
        let mut server = Server::new();
        server.online = false;
        let error = server.stage("v1.0.0").unwrap_err();
        assert_eq!(error.message, "offline");
        server.online = true;
        assert_eq!(server.stage("v1.0.0").unwrap(), staged("v1.0.0"));
    }

    #[test]
    fn damaged_cache_entry_is_never_staged_but_downloaded_again() {
        let mut server = Server::new();
        server.stage("v1.0.0").unwrap();
        fs::write(server.cached_archive("v1.0.0"), b"tampered").unwrap();
        server.online = false;
        assert!(server.stage("v1.0.0").is_err());
        server.online = true;
        assert_eq!(server.stage("v1.0.0").unwrap(), staged("v1.0.0"));
        assert_eq!(server.downloads, 4);
    }
}
