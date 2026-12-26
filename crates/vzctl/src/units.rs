//! Sizes and durations as written in host and stack configs (`4GiB`, `60G`,
//! `30m`, `168h`). Every value formats back to the text it parses from.
use std::time::Duration;

/// `512MiB`, `4GiB`, `4G`, `1TiB` (binary units) → MiB.
pub(crate) fn parse_mib(text: &str) -> Option<u64> {
    let (number, unit) = split_number(text)?;
    let factor = match unit.to_ascii_lowercase().as_str() {
        "m" | "mi" | "mib" => 1,
        "g" | "gi" | "gib" => 1024,
        "t" | "ti" | "tib" => 1024 * 1024,
        _ => return None,
    };
    number.checked_mul(factor)
}

/// `4GiB` for whole GiB, else `1536MiB`.
pub(crate) fn format_mib(mib: u64) -> String {
    if mib.is_multiple_of(1024) {
        format!("{}GiB", mib / 1024)
    } else {
        format!("{mib}MiB")
    }
}

/// `60G`, `60GiB`, `1T` → whole GiB.
pub(crate) fn parse_gib(text: &str) -> Option<u64> {
    let mib = parse_mib(text)?;
    mib.is_multiple_of(1024).then_some(mib / 1024)
}

/// Root capacity in a stack. Keep the historical GB/TB spellings binary.
pub(crate) fn parse_vm_disk_gib(text: &str) -> Result<u64, String> {
    let (number, unit) = split_number(text)
        .filter(|_| !text.starts_with('0'))
        .ok_or_else(|| format!("invalid VM disk size: {text}"))?;
    let factor = match unit.to_ascii_lowercase().as_str() {
        "g" | "gi" | "gb" | "gib" => 1,
        "t" | "ti" | "tb" | "tib" => 1024,
        _ => return Err(format!("disk must use GiB/TiB for VM creation: {text}")),
    };
    // The byte length passed to ftruncate must fit the signed file offset.
    number
        .checked_mul(factor)
        .filter(|gib| *gib <= (i64::MAX as u64 >> 30))
        .ok_or_else(|| format!("VM disk size is too large: {text}"))
}

pub(crate) fn format_gib(gib: u64) -> String {
    format!("{gib}G")
}

/// `0`, `90s`, `30m`, `24h`, `7d`.
pub(crate) fn parse_duration(text: &str) -> Option<Duration> {
    if text == "0" {
        return Some(Duration::ZERO);
    }
    let (number, unit) = split_number(text)?;
    let factor = match unit {
        "s" => 1,
        "m" => 60,
        "h" => 3600,
        "d" => 86_400,
        _ => return None,
    };
    number.checked_mul(factor).map(Duration::from_secs)
}

/// The largest of `h`, `m`, `s` that divides the value; `0` for zero.
pub(crate) fn format_duration(duration: Duration) -> String {
    match duration.as_secs() {
        0 => "0".into(),
        secs if secs.is_multiple_of(3600) => format!("{}h", secs / 3600),
        secs if secs.is_multiple_of(60) => format!("{}m", secs / 60),
        secs => format!("{secs}s"),
    }
}

/// `42GiB` → (42, "GiB"); both parts must be present.
fn split_number(text: &str) -> Option<(u64, &str)> {
    let split = text.find(|c: char| !c.is_ascii_digit())?;
    let number = text[..split].parse().ok()?;
    Some((number, &text[split..]))
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn sizes_round_trip_and_reject_unknown_units() {
        assert_eq!(parse_mib("4GiB"), Some(4096));
        assert_eq!(parse_mib("1536M"), Some(1536));
        assert_eq!(format_mib(4096), "4GiB");
        assert_eq!(format_mib(1536), "1536MiB");
        assert_eq!(parse_gib("60G"), Some(60));
        assert_eq!(parse_gib("1T"), Some(1024));
        assert_eq!(format_gib(60), "60G");
        for bad in ["", "4", "GiB", "4XB", "-1G"] {
            assert_eq!(parse_mib(bad), None, "{bad}");
        }
        assert_eq!(parse_gib("1536M"), None);
    }

    #[test]
    fn durations_round_trip() {
        for (text, secs) in [("0", 0), ("90s", 90), ("30m", 1800), ("168h", 604_800)] {
            assert_eq!(parse_duration(text), Some(Duration::from_secs(secs)));
            assert_eq!(format_duration(Duration::from_secs(secs)), text);
        }
        assert_eq!(parse_duration("7d"), Some(Duration::from_secs(604_800)));
        assert_eq!(parse_duration("30"), None);
        assert_eq!(parse_duration("1w"), None);
    }
}
