use super::*;

/// Room the guest installer needs: the PEM plus temp files is small, but
/// `update-ca-certificates` rewrites the whole trust bundle and hash links.
const CA_MIN_FREE_KIB: u64 = 4 * 1024;
const CA_MIN_FREE_INODES: u64 = 64;

/// Prints `present` when the CA is installed and trusted (the fingerprint file
/// is written last by both installers), else one `space <path> <kib> <inodes>`
/// line per path the installer writes to. Needs no root; values it cannot
/// read are `-`, as are inodes of file systems without a fixed count (btrfs).
const CA_PREFLIGHT_SCRIPT: &str = r#"fingerprint=$(printf '%s' "$1" | sed 's/^sha256://' | tr '[:upper:]' '[:lower:]')
crt=/usr/local/share/ca-certificates/vzctl-local.crt
if [ "$(cat /var/lib/vzctl/ca.fingerprint 2>/dev/null)" = "$fingerprint" ] && [ -r "$crt" ] \
  && openssl verify -CAfile /etc/ssl/certs/ca-certificates.crt "$crt" >/dev/null 2>&1; then
  echo present
  exit 0
fi
for dir in / /usr/local/share/ca-certificates /var/lib/vzctl; do
  probe=$dir
  while [ ! -d "$probe" ]; do probe=$(dirname "$probe"); done
  kib=$(df -Pk "$probe" 2>/dev/null | awk 'NR==2 {print $4}')
  inodes=$(df -Pi "$probe" 2>/dev/null | awk 'NR==2 {print ($2 == 0 ? "-" : $4)}')
  echo "space $dir ${kib:--} ${inodes:--}"
done
"#;

#[derive(Debug, Eq, PartialEq)]
pub(super) enum CaPreflight {
    /// The CA with this fingerprint is already trusted: nothing to write.
    Present,
    /// Enough room (or the guest could not tell): install.
    Ready,
    /// Not enough room; the message names path, free and needed.
    Short(String),
}

/// Checks one VM before the CA is written. A guest that cannot run the check
/// (old image, no `df`) is not blocked: the installer reports its own errors.
pub(super) fn ca_preflight<F>(vm_id: &str, fingerprint: &str, call: &mut F) -> CaPreflight
where
    F: FnMut(&str, Value) -> Result<Value, Failure>,
{
    let params = json!({
        "vm_id": vm_id,
        "cmd": ["sh", "-c", CA_PREFLIGHT_SCRIPT, "vzctl-ca-preflight", fingerprint],
        "timeout_ms": 15_000,
    });
    match call("vm.exec", params) {
        Ok(result) if result["exit"].as_i64() == Some(0) => {
            evaluate_ca_preflight(result["stdout"].as_str().unwrap_or_default())
        }
        _ => CaPreflight::Ready,
    }
}

pub(super) fn evaluate_ca_preflight(stdout: &str) -> CaPreflight {
    if stdout.lines().any(|line| line.trim() == "present") {
        return CaPreflight::Present;
    }
    let shortages = stdout
        .lines()
        .filter_map(|line| line.strip_prefix("space "))
        .filter_map(space_shortage)
        .collect::<Vec<_>>();
    if shortages.is_empty() {
        CaPreflight::Ready
    } else {
        CaPreflight::Short(shortages.join(", "))
    }
}

/// `<path> <free KiB> <free inodes>` → what is missing on that path, if anything.
fn space_shortage(fields: &str) -> Option<String> {
    let mut fields = fields.split_whitespace();
    let path = fields.next()?;
    let kib = fields.next().and_then(|value| value.parse::<u64>().ok());
    let inodes = fields.next().and_then(|value| value.parse::<u64>().ok());
    let mut missing = Vec::new();
    if let Some(kib) = kib.filter(|kib| *kib < CA_MIN_FREE_KIB) {
        missing.push(format!("{kib} KiB free, {CA_MIN_FREE_KIB} KiB needed"));
    }
    if let Some(inodes) = inodes.filter(|inodes| *inodes < CA_MIN_FREE_INODES) {
        missing.push(format!("{inodes} inodes free, {CA_MIN_FREE_INODES} needed"));
    }
    (!missing.is_empty()).then(|| format!("{path}: {}", missing.join(" and ")))
}
