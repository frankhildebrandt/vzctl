//! Maintenance access to the running default Docker VM: commands through the
//! guest agent (root via `sudo -n`, no SSH), guest load, and the host space
//! its disks occupy.
use super::host::vm_id;
use super::{PROJECT, VM};
use crate::exit::EXIT_GUEST;
use crate::failure::Failure;
use serde_json::{json, Value};
use std::collections::BTreeMap;
use std::os::unix::fs::MetadataExt;
use std::path::{Path, PathBuf};

/// The agent's longest exec; prune and fstrim may take a while.
const EXEC_TIMEOUT_MS: u64 = 600_000;

fn socket(state_dir: &Path) -> PathBuf {
    state_dir.join("vz.sock")
}

/// Runs `cmd` in the guest; stdout on exit 0, else a failure with stderr.
pub(super) fn run(state_dir: &Path, cmd: &[String]) -> Result<String, Failure> {
    let outcome = crate::vm::exec_in_vm(
        &vm_id(),
        cmd,
        None,
        &BTreeMap::new(),
        EXEC_TIMEOUT_MS,
        &socket(state_dir),
    )
    .map_err(|message| Failure::new(EXIT_GUEST, message))?;
    if outcome.exit != 0 {
        return Err(Failure::new(
            EXIT_GUEST,
            format!(
                "`{}` failed in {}: {}",
                cmd.join(" "),
                vm_id(),
                outcome.stderr.trim()
            ),
        ));
    }
    Ok(outcome.stdout)
}

/// Number of running containers.
pub(super) fn running_containers(state_dir: &Path) -> Result<usize, Failure> {
    let cmd = ["sudo", "-n", "docker", "ps", "-q"].map(String::from);
    Ok(run(state_dir, &cmd)?
        .lines()
        .filter(|line| !line.is_empty())
        .count())
}

/// `vm.agent.stats`; `null` when the agent does not answer. Its CPU percent
/// covers the time since the previous call, so a run asks once.
pub(super) fn stats(state_dir: &Path) -> Value {
    let params = json!({ "vm_id": vm_id() });
    crate::vm::supervisor_rpc_deadline(&socket(state_dir), "vm.agent.stats", params, 5)
        .unwrap_or(Value::Null)
}

/// Fill of the filesystem holding Docker's data (percent) and the memory
/// (MiB) that is not reserved.
pub(super) fn usage(state_dir: &Path) -> Result<(f64, u64), Failure> {
    let script = "df -P /var/lib/docker / 2>/dev/null | sed -n 2p; \
         awk '/^(MemTotal|HugePages_Free|Hugepagesize):/ { print $2 }' /proc/meminfo";
    let output = run(state_dir, &["sh", "-c", script].map(String::from))?;
    parse_usage(&output).ok_or_else(|| {
        Failure::new(
            EXIT_GUEST,
            format!("unexpected usage output from {}: {output}", vm_id()),
        )
    })
}

/// `df -P` data line (capacity in column 5, e.g. `42%`), then total memory
/// (KiB), free huge pages and their size (KiB).
pub(super) fn parse_usage(output: &str) -> Option<(f64, u64)> {
    let mut lines = output.lines();
    let percent = lines
        .next()?
        .split_whitespace()
        .nth(4)?
        .strip_suffix('%')?
        .parse()
        .ok()?;
    let mut number = || lines.next()?.trim().parse::<u64>().ok();
    let (total_kib, pages, page_kib) = (number()?, number()?, number()?);
    Some((percent, total_kib.checked_sub(pages * page_kib)? / 1024))
}

/// Writes `content` to `path` as root unless the file is current; whether it
/// changed.
pub(super) fn install_file(
    state_dir: &Path,
    path: &str,
    content: &str,
    mode: &str,
) -> Result<bool, Failure> {
    let script = r#"set -e
content=$2
[ "$(cat "$1" 2>/dev/null)" != "${content%
}" ] || exit 0
sudo -n mkdir -p "${1%/*}"
printf '%s' "$content" | sudo -n tee "$1" >/dev/null
sudo -n chmod "$3" "$1"
echo changed"#;
    let command = ["sh", "-c", script, "sh", path, content, mode];
    Ok(!run(state_dir, &command.map(String::from))?.is_empty())
}

/// Host bytes the VM bundle's files occupy (sparse disks count allocated
/// blocks only), so a trim shows as a drop.
pub(super) fn allocated_bytes(state_dir: &Path) -> u64 {
    let bundle = state_dir.join("vms").join(PROJECT).join(VM);
    std::fs::read_dir(bundle)
        .into_iter()
        .flatten()
        .flatten()
        .filter_map(|entry| std::fs::metadata(entry.path()).ok())
        .filter(|metadata| metadata.is_file())
        .map(|metadata| metadata.blocks() * 512)
        .sum()
}
