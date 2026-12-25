use super::copy::copy_image;
use super::*;
use std::io::ErrorKind;
use std::os::unix::fs::{MetadataExt, PermissionsExt};
use std::sync::mpsc;
use std::time::{Duration, Instant};

fn linked_vm(state: &Path) -> Storage {
    let storage = Storage::at(state.to_path_buf());
    fs::create_dir_all(state.join("vms/shop/db")).unwrap();
    fs::create_dir_all(state.join("volumes")).unwrap();
    symlink(
        "/Volumes/Gone Disk/vzctl/AB-CD",
        state.join("volumes/AB-CD"),
    )
    .unwrap();
    fs::write(state.join("vms/shop/db/vm.json"), "{}").unwrap();
    symlink(
        state.join("volumes/AB-CD/disks/shop/db-disk-1.raw"),
        state.join("vms/shop/db/disk.raw"),
    )
    .unwrap();
    storage
}

#[test]
fn copy_keeps_base_blocks_holes_mode_and_time() {
    let dir = tempfile::tempdir().unwrap();
    let (base, disk, copy) = (
        dir.path().join("base"),
        dir.path().join("disk"),
        dir.path().join("copy"),
    );
    let mut contents = vec![7_u8; 3 << 20];
    fs::write(&base, &contents).unwrap();
    // The disk changed one block, zeroed another and grew by a hole.
    contents[1_000_000] = 9;
    contents[2 << 20..(2 << 20) + 200_000].fill(0);
    fs::write(&disk, &contents).unwrap();
    let file = fs::OpenOptions::new().write(true).open(&disk).unwrap();
    file.set_len(64 << 20).unwrap();
    fs::set_permissions(&disk, fs::Permissions::from_mode(0o400)).unwrap();
    contents.resize(64 << 20, 0);

    for reference in [Some(base.as_path()), None] {
        let mut read = 0;
        copy_image(&disk, reference, &copy, &mut |bytes| read += bytes).unwrap();
        assert!(fs::read(&copy).unwrap() == contents);
        let (before, after) = (fs::metadata(&disk).unwrap(), fs::metadata(&copy).unwrap());
        assert_eq!(read, before.len());
        assert_eq!(after.mode(), before.mode());
        assert_eq!(after.modified().unwrap(), before.modified().unwrap());
        assert!(after.blocks() * 512 < 8 << 20, "holes stay holes");
        fs::remove_file(&copy).unwrap();
    }
}

#[test]
fn missing_volume_is_named_and_blocks_use_but_not_listing() {
    let dir = tempfile::tempdir().unwrap();
    let storage = linked_vm(dir.path());

    let failure = storage.require_disks("shop/db").unwrap_err();
    assert_eq!(failure.code, EXIT_STORAGE);
    assert_eq!(
        failure.message,
        "volume \"Gone Disk\" is not connected; connect it to use shop/db"
    );
    assert_eq!(
        storage.describe_vm("shop/db"),
        serde_json::json!({ "location": "AB-CD", "volume": "Gone Disk", "state": "missing" })
    );
    let status = storage.status().unwrap();
    assert_eq!(status["stacks"][0]["vms"][0]["id"], "shop/db");
    assert!(status["volumes"]
        .as_array()
        .unwrap()
        .iter()
        .any(|volume| volume["uuid"] == "AB-CD" && volume["state"] == "missing"));
}

#[test]
fn deleting_without_the_volume_needs_abandon() {
    let dir = tempfile::tempdir().unwrap();
    let storage = linked_vm(dir.path());
    let bundle = dir.path().join("vms/shop/db");

    assert!(storage.remove_bundle(&bundle, false).is_err());
    assert!(bundle.join("vm.json").is_file());
    let abandoned = storage.remove_bundle(&bundle, true).unwrap();
    assert_eq!(
        abandoned,
        [dir.path().join("volumes/AB-CD/disks/shop/db-disk-1.raw")]
    );
    assert!(!bundle.exists());
}

#[test]
fn stacks_follow_the_default_unless_they_choose() {
    let dir = tempfile::tempdir().unwrap();
    let storage = Storage::open(dir.path());
    storage
        .update_settings(|settings| {
            settings.default = Location::Volume("AB-CD".into());
            settings.stacks.insert("shop".into(), Location::Internal);
        })
        .unwrap();
    let settings = storage.settings().unwrap();
    assert_eq!(*settings.location("shop"), Location::Internal);
    assert_eq!(
        *settings.location("other"),
        Location::Volume("AB-CD".into())
    );

    fs::write(dir.path().join("config/storage.json"), "{\"defualt\":1}").unwrap();
    assert_eq!(storage.settings().unwrap_err().code, EXIT_INVALID_INPUT);
}

/// Retries for a moment: a process that another test just spawned holds copies
/// of open locks until its `exec`.
fn eventually<T>(mut attempt: impl FnMut() -> Result<T, Failure>) -> Result<T, Failure> {
    for _ in 0..100 {
        if let Ok(value) = attempt() {
            return Ok(value);
        }
        std::thread::sleep(std::time::Duration::from_millis(10));
    }
    attempt()
}

#[test]
fn a_move_excludes_image_jobs_and_vm_creation() {
    let dir = tempfile::tempdir().unwrap();
    let storage = Storage::open(dir.path());
    let creating = (
        storage.lock_shared().unwrap(),
        storage.lock_shared().unwrap(),
    );
    assert!(storage.lock_exclusive().is_err());
    drop(creating);
    let _moving = eventually(|| storage.lock_exclusive()).unwrap();
    assert_eq!(storage.lock_shared().unwrap_err().code, EXIT_STORAGE);
}

#[test]
fn a_volume_held_back_by_macos_is_waiting_and_not_missing() {
    let answer =
        |result: io::Result<()>| Access::from_answer(Duration::from_secs(5), move || result);
    assert_eq!(answer(Ok(())), Access::Available);
    let denied = Err(ErrorKind::PermissionDenied.into());
    assert_eq!(answer(denied), Access::Denied);
    assert_eq!(answer(Err(ErrorKind::NotFound.into())), Access::Missing);

    let (dialog, answered) = mpsc::channel::<()>();
    let waiting = Access::from_answer(Duration::from_millis(20), move || {
        let _ = answered.recv();
        Ok(())
    });
    assert_eq!(waiting, Access::Waiting);
    drop(dialog);
}

#[test]
fn a_volume_that_does_not_answer_is_asked_once() {
    let dir = tempfile::tempdir().unwrap();
    let storage = linked_vm(dir.path());
    let volume = Location::Volume("AB-CD".into());
    storage.waiting.borrow_mut().insert(volume);

    let started = Instant::now();
    let failure = storage.require_disks("shop/db").unwrap_err();
    assert_eq!(failure.code, EXIT_STORAGE);
    assert!(failure.message.contains("allow access in the macOS dialog"));
    assert_eq!(storage.describe_vm("shop/db")["state"], "waiting");
    assert!(started.elapsed() < Duration::from_secs(1));
}

#[cfg(target_os = "macos")]
#[test]
fn the_filesystem_is_the_one_behind_a_link() {
    let dir = tempfile::tempdir().unwrap();
    let link = dir.path().join("images");
    symlink("/dev", &link).unwrap();
    assert_eq!(filesystem_type(&link).as_deref(), Some("devfs"));
    assert_eq!(filesystem_type(Path::new("/")).as_deref(), Some("apfs"));
    assert_eq!(filesystem_type(&dir.path().join("none")), None);
}
