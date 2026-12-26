//! The size of the next start.
use super::guest::parse_usage;
use super::settings::{Settings, Size, Sizing};
use super::sizing::{next, Mac, Record};

const ACTIVE: Size = Size {
    cpus: 2,
    memory_mib: 4096,
    disk_gib: 60,
};
const MAC: Mac = Mac {
    cpus: 18,
    memory_mib: 50_000,
};

fn reserving() -> Record {
    Record {
        reserves_memory: true,
        ..Record::default()
    }
}

#[test]
fn auto_takes_the_most_autosize_allows() {
    let size = next(&Settings::default(), ACTIVE, &reserving(), MAC).size;
    assert_eq!((size.cpus, size.memory_mib), (6, 12 * 1024));
}

#[test]
fn memory_stays_until_the_guest_reserves_the_surplus() {
    let learned = next(&Settings::default(), ACTIVE, &Record::default(), MAC);
    assert_eq!(learned.size.memory_mib, 4096);
    assert!(learned.reasons.is_empty());
}

#[test]
fn a_small_mac_limits_auto() {
    let mac = Mac {
        cpus: 4,
        memory_mib: 6144,
    };
    let size = next(&Settings::default(), ACTIVE, &reserving(), mac).size;
    assert_eq!((size.cpus, size.memory_mib), (4, 6144));
}

#[test]
fn fixed_sizes_stay_fixed() {
    let settings = Settings {
        cpus: Sizing::Fixed(8),
        memory_mib: Sizing::Fixed(16 * 1024),
        ..Settings::default()
    };
    let size = next(&settings, ACTIVE, &reserving(), MAC).size;
    assert_eq!((size.cpus, size.memory_mib), (8, 16 * 1024));
}

#[test]
fn the_disk_grows_when_filling_up_and_never_shrinks() {
    let disk = |settings: &Settings, active: u64, used: f64| {
        let active = Size {
            disk_gib: active,
            ..ACTIVE
        };
        let record = Record {
            disk_used_percent: Some(used),
            ..Record::default()
        };
        next(settings, active, &record, MAC).size.disk_gib
    };
    let auto = Settings::default();
    assert_eq!(disk(&auto, 60, 80.0), 75);
    assert_eq!(disk(&auto, 60, 60.0), 60);
    assert_eq!(disk(&auto, 190, 99.0), 200);
    let smaller = Settings {
        disk_gib: Sizing::Fixed(40),
        ..Settings::default()
    };
    assert_eq!(disk(&smaller, 60, 80.0), 60);
}

/// `sizing.json` of earlier versions held daily peaks.
#[test]
fn an_older_record_is_still_read() {
    let old = r#"{"days":{"2026-12-01":{"memoryMib":900,"cores":0.5}},"oomSinceStart":true,"diskUsedPercent":41.0}"#;
    let record: Record = serde_json::from_str(old).unwrap();
    assert_eq!(record.disk_used_percent, Some(41.0));
    assert!(!record.reserves_memory);
}

#[test]
fn guest_usage_is_parsed_from_df_and_meminfo() {
    let output = "/dev/vda1 61884 25992 35876 43% /\n12220416\n4943\n2048\n";
    assert_eq!(parse_usage(output), Some((43.0, 2048)));
    assert_eq!(parse_usage("garbage"), None);
}
