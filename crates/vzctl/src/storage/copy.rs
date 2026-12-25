//! Copying disk images between volumes without giving up shared blocks.
use std::fs::{self, File, OpenOptions};
use std::io::{self, Read};
use std::os::unix::fs::{FileExt, OpenOptionsExt, PermissionsExt};
use std::path::Path;

const BLOCK: usize = 64 * 1024;
const CHUNK: usize = 16 * BLOCK;

/// Copies `source` to the new file `target`, keeping mode and modification
/// time. The target starts as a linked clone of `reference` (or as one hole)
/// and only blocks that differ are written: blocks of the base image stay
/// shared and holes stay holes. `progress` receives the bytes just read.
pub(super) fn copy_image(
    source: &Path,
    reference: Option<&Path>,
    target: &Path,
    progress: &mut dyn FnMut(u64),
) -> io::Result<()> {
    let mut input = File::open(source)?;
    let metadata = input.metadata()?;
    let output = create_from(reference, target)?;
    output.set_len(metadata.len())?;
    let mut base = reference.map(File::open).transpose()?;

    let mut wanted = vec![0; CHUNK];
    let mut present = vec![0; CHUNK];
    let mut offset = 0;
    loop {
        let length = fill(&mut input, &mut wanted)?;
        if length == 0 {
            break;
        }
        present.fill(0);
        if let Some(base) = &mut base {
            fill(base, &mut present[..length])?;
        }
        write_differences(&output, &wanted[..length], &present[..length], offset)?;
        offset += length as u64;
        progress(length as u64);
    }
    output.set_permissions(metadata.permissions())?;
    output.set_modified(metadata.modified()?)?;
    output.sync_all()
}

fn create_from(reference: Option<&Path>, target: &Path) -> io::Result<File> {
    let Some(reference) = reference else {
        return OpenOptions::new()
            .write(true)
            .create_new(true)
            .mode(0o600)
            .open(target);
    };
    crate::vm_create::clonefile_path(reference, target)?;
    fs::set_permissions(target, fs::Permissions::from_mode(0o600))?;
    OpenOptions::new().write(true).open(target)
}

fn write_differences(output: &File, wanted: &[u8], present: &[u8], offset: u64) -> io::Result<()> {
    for (index, (new, old)) in wanted.chunks(BLOCK).zip(present.chunks(BLOCK)).enumerate() {
        if new != old {
            output.write_all_at(new, offset + (index * BLOCK) as u64)?;
        }
    }
    Ok(())
}

/// Reads until `buffer` is full or the file ends.
fn fill(file: &mut File, buffer: &mut [u8]) -> io::Result<usize> {
    let mut length = 0;
    while length < buffer.len() {
        match file.read(&mut buffer[length..]) {
            Ok(0) => break,
            Ok(count) => length += count,
            Err(error) if error.kind() == io::ErrorKind::Interrupted => {}
            Err(error) => return Err(error),
        }
    }
    Ok(length)
}
