//! `vzctl storage` against a real external APFS volume (a disk image).
#![cfg(target_os = "macos")]

use serde_json::{json, Value};
use std::fs;
use std::io::{BufRead, BufReader, Write};
use std::os::unix::fs::{MetadataExt, PermissionsExt};
use std::os::unix::net::UnixListener;
use std::path::{Path, PathBuf};
use std::process::Command;
use std::sync::{Arc, Mutex};
use std::thread;
use std::time::Duration;

const MIB: usize = 1 << 20;

struct Volume {
    image: PathBuf,
    name: String,
}

impl Volume {
    fn create(directory: &Path, filesystem: &str) -> Self {
        let name = format!("vzt{}{}", std::process::id(), filesystem.len());
        let image = directory.join(format!("{name}.sparseimage"));
        hdiutil(&[
            "create", "-quiet", "-size", "300m", "-type", "SPARSE", "-fs", filesystem,
        ])
        .args(["-volname", &name])
        .arg(&image)
        .status()
        .map(|status| assert!(status.success()))
        .unwrap();
        let volume = Self { image, name };
        volume.attach();
        volume
    }

    fn attach(&self) {
        let status = hdiutil(&["attach", "-quiet", "-nobrowse"])
            .arg(&self.image)
            .status();
        assert!(status.unwrap().success());
    }

    fn path(&self) -> PathBuf {
        Path::new("/Volumes").join(&self.name)
    }

    /// Retries for a while: on a busy Mac, macOS refuses to eject a volume that
    /// another process still looks at.
    fn eject(&self) {
        let ejected = (0..20).any(|_| {
            let status = hdiutil(&["detach", "-quiet", "-force"])
                .arg(self.path())
                .status();
            let gone = status.unwrap().success() || !self.path().exists();
            if !gone {
                thread::sleep(Duration::from_millis(500));
            }
            gone
        });
        assert!(ejected, "cannot eject {}", self.name);
    }
}

impl Drop for Volume {
    fn drop(&mut self) {
        let _ = hdiutil(&["detach", "-quiet", "-force"])
            .arg(self.path())
            .status();
    }
}

fn hdiutil(args: &[&str]) -> Command {
    let mut command = Command::new("hdiutil");
    command.args(args);
    command
}

struct Host {
    directory: tempfile::TempDir,
    calls: Arc<Mutex<Vec<String>>>,
}

impl Host {
    /// A state directory with a sealed library image, `shop/db` and `lab/one`
    /// cloned from it, and a supervisor on which `shop/db` runs.
    fn new() -> Self {
        let directory = tempfile::Builder::new()
            .prefix("vzs")
            .tempdir_in("/private/tmp")
            .unwrap();
        let host = Self {
            directory,
            calls: Arc::default(),
        };
        let base = host.state().join("images/sealed/ubuntu@v1.raw");
        fs::create_dir_all(base.parent().unwrap()).unwrap();
        fs::write(&base, vec![7; 40 * MIB]).unwrap();
        fs::set_permissions(&base, fs::Permissions::from_mode(0o400)).unwrap();
        let hash = base
            .to_str()
            .unwrap()
            .bytes()
            .fold(0xcbf2_9ce4_8422_2325_u64, |hash, byte| {
                (hash ^ u64::from(byte)).wrapping_mul(0x100_0000_01b3)
            });
        fs::write(
            host.state().join(format!("images/ubuntu-v1-{hash:016x}.sealed.json")),
            json!({ "apiVersion": "vzctl.dev/image-seal/v1", "sealed": true, "format": "raw", "source_path": base })
                .to_string(),
        )
        .unwrap();
        for id in ["shop/db", "shop/web", "lab/one"] {
            host.add_vm(id, &base);
        }
        host.serve();
        host
    }

    fn state(&self) -> PathBuf {
        self.directory.path().join("state")
    }

    fn disk(&self, id: &str) -> PathBuf {
        self.state().join("vms").join(id).join("disk.raw")
    }

    fn add_vm(&self, id: &str, base: &Path) {
        let disk = self.disk(id);
        fs::create_dir_all(disk.parent().unwrap()).unwrap();
        fs::write(&disk, contents(id)).unwrap();
        let manifest = json!({ "managed-by": "vzctl", "vm_id": id, "base": { "path": base } });
        fs::write(disk.with_file_name("vm.json"), manifest.to_string()).unwrap();
    }

    fn serve(&self) {
        let listener = UnixListener::bind(self.state().join("vz.sock")).unwrap();
        let calls = self.calls.clone();
        thread::spawn(move || {
            let mut running = true;
            for stream in listener.incoming() {
                let mut stream = stream.unwrap();
                let mut line = String::new();
                BufReader::new(stream.try_clone().unwrap())
                    .read_line(&mut line)
                    .unwrap();
                let request: Value = serde_json::from_str(&line).unwrap();
                let method = request["method"].as_str().unwrap();
                match method {
                    "vm.stop" => running = false,
                    "vm.start" => running = true,
                    _ => {}
                }
                let result = match method {
                    "vm.list" if running => {
                        json!([{ "vm_id": "shop/db", "state": "running", "pid": 1 }])
                    }
                    "vm.list" => json!([]),
                    "net.list" => json!({ "networks": [], "attachments": [] }),
                    "vm.network.ensure" => json!({
                        "network": { "name": "default", "cidr": "10.9.0.0/24", "gateway": "10.9.0.254", "dns": "10.9.0.254" },
                        "attachment": { "ip": "10.9.0.10" },
                        "prefix": 24, "automatic": true, "created": true,
                    }),
                    _ => {
                        let id = request["params"]["vm_id"].as_str().unwrap();
                        calls.lock().unwrap().push(format!("{method} {id}"));
                        json!({ "vm_id": id, "state": "running" })
                    }
                };
                let reply = json!({ "jsonrpc": "2.0", "id": request["id"], "result": result });
                writeln!(stream, "{reply}").unwrap();
            }
        });
    }

    fn run(&self, args: &[&str]) -> (i32, Value) {
        let output = Command::new(env!("CARGO_BIN_EXE_vzctl"))
            .args(args)
            .args(["--format", "json"])
            .env("VZCTL_STATE_DIR", self.state())
            .env_remove("VZCTL_IMAGES_DIR")
            .output()
            .unwrap();
        let reply = serde_json::from_slice(&output.stdout)
            .unwrap_or_else(|error| panic!("{args:?}: {error}: {output:?}"));
        (output.status.code().unwrap(), reply)
    }

    fn ok(&self, args: &[&str]) -> Value {
        let (code, reply) = self.run(args);
        assert_eq!(code, 0, "{args:?}: {reply}");
        reply
    }

    fn assert_disks_intact(&self) {
        for id in ["shop/db", "shop/web", "lab/one"] {
            assert!(fs::read(self.disk(id)).unwrap() == contents(id), "{id}");
        }
    }
}

/// 60 MiB: the base with one changed byte, then a hole.
fn contents(id: &str) -> Vec<u8> {
    let mut bytes = vec![7; 40 * MIB];
    bytes[id.len() * MIB] = 1;
    bytes.resize(60 * MIB, 0);
    bytes
}

fn device(path: &Path) -> u64 {
    fs::metadata(path).unwrap().dev()
}

fn used_bytes(volume: &Volume) -> u64 {
    let output = Command::new("df")
        .arg("-k")
        .arg(volume.path())
        .output()
        .unwrap();
    let text = String::from_utf8(output.stdout).unwrap();
    let used = text
        .lines()
        .last()
        .unwrap()
        .split_whitespace()
        .nth(2)
        .unwrap();
    used.parse::<u64>().unwrap() * 1024
}

#[test]
fn stacks_move_survive_an_eject_and_come_back() {
    let host = Host::new();
    let volume = Volume::create(host.directory.path(), "APFS");
    let before = used_bytes(&volume);

    let reply = host.ok(&["storage", "move", "shop", "--to", &volume.name]);
    assert_eq!(reply["summary"]["moved"], json!(["shop/db", "shop/web"]));
    host.assert_disks_intact();
    assert_eq!(device(&host.disk("shop/db")), device(&volume.path()));
    assert_ne!(device(&host.disk("lab/one")), device(&volume.path()));
    // Two 40 MiB disks and their base share blocks.
    assert!(used_bytes(&volume) < before + 60 * MIB as u64);
    // Only the VM that ran was stopped, and it runs again.
    assert_eq!(
        *host.calls.lock().unwrap(),
        ["vm.stop shop/db", "vm.start shop/db"]
    );

    volume.eject();
    let listed = host.ok(&["vm", "list"]);
    let db = listed["vms"]
        .as_array()
        .unwrap()
        .iter()
        .find(|vm| vm["id"] == "shop/db")
        .unwrap();
    assert_eq!(db["storage"]["state"], "missing");
    assert_eq!(db["storage"]["volume"], volume.name.as_str());
    let (code, reply) = host.run(&["vm", "start", "shop/web"]);
    assert_eq!(code, 27);
    assert!(
        reply["summary"]["message"]
            .as_str()
            .unwrap()
            .contains(&volume.name),
        "{reply}"
    );
    assert_eq!(host.run(&["vm", "delete", "shop/web"]).0, 27);
    assert_eq!(
        host.run(&["storage", "move", "shop", "--to", "internal"]).0,
        27
    );

    // Mounted under another name, the disks are found again.
    volume.attach();
    let renamed = Volume {
        image: volume.image.clone(),
        name: format!("{}r", volume.name),
    };
    let status = Command::new("diskutil")
        .args(["quiet", "rename", &volume.name, &renamed.name])
        .status();
    assert!(status.unwrap().success());
    host.ok(&["vm", "start", "shop/web"]);
    host.assert_disks_intact();

    host.ok(&["storage", "move", "shop", "--to", "internal"]);
    host.assert_disks_intact();
    assert!(!host.disk("shop/db").is_symlink());
    let status = host.ok(&["storage", "status"]);
    assert_eq!(status["summary"]["stacks"][1]["choice"], "internal");
    let uuid = status["summary"]["volumes"]
        .as_array()
        .unwrap()
        .iter()
        .find(|entry| entry["name"] == renamed.name.as_str())
        .unwrap()["uuid"]
        .clone();
    let home = renamed.path().join("vzctl").join(uuid.as_str().unwrap());
    assert!(
        !home.join("bases").exists(),
        "unused base copies are removed"
    );
}

#[test]
fn migrating_the_default_moves_everything_without_its_own_choice() {
    let host = Host::new();
    let volume = Volume::create(host.directory.path(), "Case-sensitive APFS");
    host.ok(&["storage", "move", "lab", "--to", "internal"]);

    let reply = host.ok(&["storage", "default", &volume.name, "--migrate"]);
    assert_eq!(reply["summary"]["library_moved"], true);
    assert_eq!(reply["summary"]["moved"], json!(["shop/db", "shop/web"]));
    host.assert_disks_intact();
    let images = host.state().join("images");
    assert_eq!(device(&images), device(&volume.path()));
    assert_ne!(device(&host.disk("lab/one")), device(&volume.path()));
    let sealed = fs::metadata(images.join("sealed/ubuntu@v1.raw")).unwrap();
    assert_eq!(sealed.mode() & 0o777, 0o400);

    // New VMs are cloned from the moved library, linked on the volume.
    let base = images.join("sealed/ubuntu@v1.raw");
    let before = used_bytes(&volume);
    let base = base.to_str().unwrap();
    host.ok(&[
        "vm",
        "create",
        "shop/new",
        "--from",
        base,
        "--disk",
        "1",
        "--project",
        "shop",
    ]);
    assert_eq!(device(&host.disk("shop/new")), device(&volume.path()));
    assert!(used_bytes(&volume) < before + 10 * MIB as u64);
    assert_eq!(
        host.run(&[
            "vm",
            "create",
            "lab/new",
            "--from",
            base,
            "--disk",
            "1",
            "--project",
            "lab"
        ])
        .0,
        0
    );
    assert_ne!(device(&host.disk("lab/new")), device(&volume.path()));
    host.ok(&["vm", "delete", "shop/new"]);
    host.ok(&["vm", "delete", "lab/new"]);
    let disks = Command::new("find")
        .arg(volume.path())
        .args(["-name", "new-*"])
        .output()
        .unwrap();
    assert!(
        disks.stdout.is_empty(),
        "the disk on the volume is deleted too"
    );

    // Everything is at its target, so repeating it moves nothing.
    let again = host.ok(&["storage", "default", &volume.name, "--migrate"]);
    assert_eq!(again["summary"]["moved"], json!([]));

    host.ok(&["storage", "default", "internal", "--migrate"]);
    host.assert_disks_intact();
    assert!(!images.is_symlink());
    assert!(images.join("sealed/ubuntu@v1.raw").is_file());
    let entries = fs::read_dir(host.state()).unwrap().flatten();
    assert!(entries
        .map(|entry| entry.file_name())
        .all(|name| name != "bases"));
}

#[test]
fn volumes_without_apfs_are_refused() {
    let host = Host::new();
    let volume = Volume::create(host.directory.path(), "ExFAT");
    let (code, reply) = host.run(&["storage", "default", &volume.name]);
    assert_eq!(code, 3);
    assert!(
        reply["summary"]["message"]
            .as_str()
            .unwrap()
            .contains("need APFS"),
        "{reply}"
    );
}
