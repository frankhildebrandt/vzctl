//! Volumes mounted under `/Volumes`.
use std::path::{Path, PathBuf};

const DIRECTORY: &str = "vzctl";

#[derive(Clone, Debug)]
pub(super) struct Mounted {
    pub(super) name: String,
    pub(super) mount: PathBuf,
    pub(super) uuid: Option<String>,
    pub(super) filesystem: String,
    pub(super) read_only: bool,
    pub(super) free_bytes: u64,
    pub(super) total_bytes: u64,
}

impl Mounted {
    /// vzctl's directory on the volume. The UUID in the path keeps a different
    /// disk with the same name from being mistaken for this one.
    pub(super) fn home(&self, uuid: &str) -> PathBuf {
        self.mount.join(DIRECTORY).join(uuid)
    }

    pub(super) fn is_called(&self, value: &str) -> bool {
        self.name == value
            || self.mount == Path::new(value)
            || self
                .uuid
                .as_deref()
                .is_some_and(|uuid| uuid.eq_ignore_ascii_case(value))
    }

    /// Why VMs cannot live here; linked clones need a writable APFS volume.
    pub(super) fn problem(&self) -> Option<String> {
        if !self.filesystem.eq_ignore_ascii_case("apfs") {
            return Some(format!(
                "it is formatted as {}, linked clones need APFS",
                self.filesystem
            ));
        }
        if self.read_only {
            return Some("it is mounted read-only".into());
        }
        self.uuid
            .is_none()
            .then(|| "it has no volume UUID".to_string())
    }
}

#[cfg(target_os = "macos")]
pub(crate) use macos::filesystem_type;
#[cfg(target_os = "macos")]
pub(super) use macos::{free_bytes, mounted};

#[cfg(target_os = "macos")]
mod macos {
    use super::Mounted;
    use std::ffi::{CStr, CString};
    use std::os::raw::{c_char, c_int};
    use std::os::unix::ffi::OsStrExt;
    use std::path::{Path, PathBuf};
    use std::{io, mem, ptr};

    pub(in crate::storage) fn mounted() -> Vec<Mounted> {
        file_systems()
            .iter()
            .filter_map(|entry| {
                let mount = PathBuf::from(text(&entry.f_mntonname));
                let name = mount.strip_prefix("/Volumes").ok()?.to_str()?.to_string();
                Some(Mounted {
                    uuid: uuid(&mount),
                    filesystem: text(&entry.f_fstypename),
                    read_only: entry.f_flags & libc::MNT_RDONLY as u32 != 0,
                    free_bytes: entry.f_bavail * u64::from(entry.f_bsize),
                    total_bytes: entry.f_blocks * u64::from(entry.f_bsize),
                    name,
                    mount,
                })
            })
            .collect()
    }

    pub(in crate::storage) fn free_bytes(path: &Path) -> io::Result<u64> {
        let entry = file_system(path)?;
        Ok(entry.f_bavail * u64::from(entry.f_bsize))
    }

    /// Filesystem that holds `path`, such as `apfs`; a link counts as what it
    /// points to.
    pub(crate) fn filesystem_type(path: &Path) -> Option<String> {
        Some(text(&file_system(path).ok()?.f_fstypename))
    }

    fn file_system(path: &Path) -> io::Result<libc::statfs> {
        let path = CString::new(path.as_os_str().as_bytes())?;
        // SAFETY: statfs is plain data, valid when zeroed; the kernel fills it
        // and only reads the NUL-terminated path.
        let (status, entry) = unsafe {
            let mut entry: libc::statfs = mem::zeroed();
            (libc::statfs(path.as_ptr(), &mut entry), entry)
        };
        if status != 0 {
            return Err(io::Error::last_os_error());
        }
        Ok(entry)
    }

    fn file_systems() -> Vec<libc::statfs> {
        // SAFETY: a null buffer only asks for the number of mounts.
        let count = unsafe { libc::getfsstat(ptr::null_mut(), 0, libc::MNT_NOWAIT) };
        let Ok(count) = usize::try_from(count) else {
            return Vec::new();
        };
        // SAFETY: statfs is plain data and valid when zeroed.
        let mut entries = vec![unsafe { mem::zeroed::<libc::statfs>() }; count];
        let bytes = mem::size_of_val(entries.as_slice()) as c_int;
        // SAFETY: the buffer is writable for exactly `bytes` bytes.
        let filled = unsafe { libc::getfsstat(entries.as_mut_ptr(), bytes, libc::MNT_NOWAIT) };
        entries.truncate(usize::try_from(filled).unwrap_or(0));
        entries
    }

    fn text(value: &[c_char]) -> String {
        // SAFETY: statfs strings are NUL-terminated within their array.
        unsafe { CStr::from_ptr(value.as_ptr()) }
            .to_string_lossy()
            .into_owned()
    }

    /// Volume UUID in the form Disk Utility shows.
    fn uuid(mount: &Path) -> Option<String> {
        #[repr(C)]
        struct Reply {
            length: u32,
            uuid: [u8; 16],
        }
        let path = CString::new(mount.as_os_str().as_bytes()).ok()?;
        let mut reply = Reply {
            length: 0,
            uuid: [0; 16],
        };
        // SAFETY: attrlist is plain data; both buffers outlive the call and the
        // reply size is passed along.
        let status = unsafe {
            let mut wanted: libc::attrlist = mem::zeroed();
            wanted.bitmapcount = libc::ATTR_BIT_MAP_COUNT;
            wanted.volattr = libc::ATTR_VOL_INFO | libc::ATTR_VOL_UUID;
            libc::getattrlist(
                path.as_ptr(),
                ptr::from_mut(&mut wanted).cast(),
                ptr::from_mut(&mut reply).cast(),
                mem::size_of::<Reply>(),
                0,
            )
        };
        if status != 0 || reply.length as usize != mem::size_of::<Reply>() {
            return None;
        }
        let hex = hex::encode_upper(reply.uuid);
        Some(
            [
                &hex[..8],
                &hex[8..12],
                &hex[12..16],
                &hex[16..20],
                &hex[20..],
            ]
            .join("-"),
        )
    }
}

#[cfg(not(target_os = "macos"))]
pub(super) fn mounted() -> Vec<Mounted> {
    Vec::new()
}

#[cfg(not(target_os = "macos"))]
pub(super) fn free_bytes(_path: &Path) -> std::io::Result<u64> {
    Err(std::io::ErrorKind::Unsupported.into())
}

#[cfg(not(target_os = "macos"))]
pub(crate) fn filesystem_type(_path: &Path) -> Option<String> {
    None
}
