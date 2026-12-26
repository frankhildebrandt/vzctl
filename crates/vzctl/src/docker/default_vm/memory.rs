//! Memory that grows while the VM runs. An `auto` VM boots with the most it
//! may use; the guest keeps what lies beyond `autosize.memory`'s minimum
//! reserved until it runs low. The Mac only backs memory the guest touched.
use super::guest;
use super::settings::{Settings, Sizing};
use crate::failure::Failure;
use std::path::Path;

const SCRIPT: &str = include_str!("memory-reserve.sh");
const SCRIPT_PATH: &str = "/usr/local/lib/vzctl/memory-reserve";
const UNIT_PATH: &str = "/etc/systemd/system/vzctl-memory-reserve.service";
const GRUB_PATH: &str = "/etc/default/grub.d/99-vzctl-memory.cfg";
/// Without it the kernel clears, and so touches, every page it reserves.
const GRUB: &str = "# Managed by vzctl: lets memory-reserve hold pages without touching them.\n\
GRUB_CMDLINE_LINUX=\"$GRUB_CMDLINE_LINUX init_on_alloc=0\"\n";
const ENABLE: &str = "set -e
sudo -n systemctl daemon-reload
sudo -n systemctl -q enable vzctl-memory-reserve
sudo -n grep -qw init_on_alloc=0 /boot/grub/grub.cfg || sudo -n update-grub 2>&1";

/// Sets the running guest up; it reserves memory from its next boot on.
pub(super) fn install(state_dir: &Path, settings: &Settings) -> Result<(), Failure> {
    guest::install_file(state_dir, SCRIPT_PATH, SCRIPT, "755")?;
    guest::install_file(state_dir, UNIT_PATH, &unit(settings), "644")?;
    guest::install_file(state_dir, GRUB_PATH, GRUB, "644")?;
    guest::run(state_dir, &["sh", "-c", ENABLE].map(String::from)).map(drop)
}

/// A VM of fixed size has nothing beyond its floor, so it reserves nothing.
fn unit(settings: &Settings) -> String {
    let floor = match settings.memory_mib {
        Sizing::Fixed(mib) => mib,
        Sizing::Auto => settings.autosize.memory_mib.min,
    };
    format!(
        "# Managed by vzctl\n\
         [Unit]\n\
         Description=Reserve memory until the guest needs it\n\
         Before=docker.service\n\
         [Service]\n\
         ExecStart={SCRIPT_PATH} {floor}\n\
         Slice=-.slice\n\
         OOMScoreAdjust=-1000\n\
         [Install]\n\
         WantedBy=multi-user.target\n"
    )
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn the_reserve_starts_beyond_the_minimum_or_the_fixed_size() {
        let mut settings = Settings::default();
        assert!(unit(&settings).contains("memory-reserve 2048\n"));
        settings.memory_mib = Sizing::Fixed(6144);
        assert!(unit(&settings).contains("memory-reserve 6144\n"));
    }
}
