//! Autosizing: daily peaks and the size they recommend.
use super::guest::parse_usage;
use super::settings::{Bounds, Settings, Size, Sizing};
use super::sizing::{recommend, record, DayPeak, Record, Sample};

const ACTIVE: Size = Size {
    cpus: 2,
    memory_mib: 4096,
    disk_gib: 60,
};

fn sample(memory_mib: u64, cores: f64) -> Sample {
    Sample {
        memory_mib,
        memory_total_mib: 3895,
        cores,
        disk_used_percent: 40.0,
        oom_kills: 0,
    }
}

/// Seven days whose peaks are `memory_mib` and `cores`.
fn week(memory_mib: u64, cores: f64) -> Record {
    let mut learned = Record::default();
    for day in 1..=7 {
        record(
            &mut learned,
            &sample(memory_mib, cores),
            &format!("2026-12-0{day}"),
        );
    }
    learned
}

#[test]
fn samples_keep_the_daily_peak_for_seven_days() {
    let mut learned = Record::default();
    record(&mut learned, &sample(1000, 0.5), "2026-11-28");
    record(&mut learned, &sample(3000, 0.2), "2026-11-28");
    record(&mut learned, &sample(2000, 1.5), "2026-11-28");
    assert_eq!(
        learned.days["2026-11-28"],
        DayPeak {
            memory_mib: 3000,
            cores: 1.5
        }
    );
    for day in 1..=7 {
        record(&mut learned, &sample(100, 0.1), &format!("2026-12-0{day}"));
    }
    assert_eq!(learned.days.len(), 7);
    assert!(!learned.days.contains_key("2026-11-28"));
    assert!(!learned.oom_since_start);
    record(
        &mut learned,
        &Sample {
            oom_kills: 1,
            ..sample(100, 0.1)
        },
        "2026-12-07",
    );
    assert!(learned.oom_since_start);
    assert_eq!(
        learned.days["2026-12-07"].memory_mib, 3895,
        "an OOM day is a full day"
    );
    assert_eq!(learned.disk_used_percent, Some(40.0));
}

#[test]
fn without_samples_the_active_size_stays() {
    let learned = recommend(&Settings::default(), ACTIVE, &Record::default());
    assert_eq!(learned.size, ACTIVE);
    assert_eq!(learned.reasons, ["no samples yet"]);
}

#[test]
fn p95_with_headroom_rounds_memory_to_512_and_cpus_up() {
    // 3000 MiB × 1.25 = 3750 → 4096; 2.5 cores × 1.25 = 3.1 → 4.
    let learned = recommend(&Settings::default(), ACTIVE, &week(3000, 2.5));
    assert_eq!((learned.size.cpus, learned.size.memory_mib), (4, 4096));
    assert_eq!(learned.reasons.len(), 2);
}

#[test]
fn recommendations_stay_within_the_autosize_bounds() {
    let idle = recommend(&Settings::default(), ACTIVE, &week(300, 0.05));
    assert_eq!((idle.size.cpus, idle.size.memory_mib), (2, 2048));
    let busy = recommend(&Settings::default(), ACTIVE, &week(20_000, 12.0));
    assert_eq!((busy.size.cpus, busy.size.memory_mib), (6, 12 * 1024));
}

#[test]
fn an_oom_kill_raises_memory_a_step_over_the_active_size() {
    let mut learned = week(1000, 0.1);
    learned.oom_since_start = true;
    // p95 alone would shrink to 2048; the OOM wins: 4096 × 1.25 = 5120.
    let size = recommend(&Settings::default(), ACTIVE, &learned);
    assert_eq!(size.size.memory_mib, 5120);
    assert!(size.reasons.iter().any(|reason| reason.contains("OOM")));
}

#[test]
fn memory_does_not_shrink_back_after_an_oom_day() {
    let mut learned = week(500, 0.1);
    let oom = Sample {
        oom_kills: 1,
        ..sample(500, 0.1)
    };
    record(&mut learned, &oom, "2026-12-07");
    learned.oom_since_start = false; // Already applied at the last start.
    let raised = Size {
        memory_mib: 5120,
        ..ACTIVE
    };
    // 3895 × 1.25 = 4869 → 5120, not back to 2048.
    let size = recommend(&Settings::default(), raised, &learned).size;
    assert_eq!(size.memory_mib, 5120);
}

#[test]
fn the_disk_grows_when_filling_up_and_never_shrinks() {
    let mut learned = week(1000, 0.1);
    learned.disk_used_percent = Some(80.0);
    assert_eq!(
        recommend(&Settings::default(), ACTIVE, &learned)
            .size
            .disk_gib,
        75
    );
    learned.disk_used_percent = Some(60.0);
    assert_eq!(
        recommend(&Settings::default(), ACTIVE, &learned)
            .size
            .disk_gib,
        60
    );
    let big = Size {
        disk_gib: 190,
        ..ACTIVE
    };
    learned.disk_used_percent = Some(99.0);
    assert_eq!(
        recommend(&Settings::default(), big, &learned).size.disk_gib,
        200
    );
    let smaller = Settings {
        disk_gib: Sizing::Fixed(40),
        ..Settings::default()
    };
    assert_eq!(recommend(&smaller, ACTIVE, &learned).size.disk_gib, 60);
}

#[test]
fn fixed_sizes_stay_fixed() {
    let mut settings = Settings {
        cpus: Sizing::Fixed(8),
        memory_mib: Sizing::Fixed(16 * 1024),
        ..Settings::default()
    };
    settings.autosize.cpus = Bounds { min: 1, max: 2 };
    let mut learned = week(1000, 0.1);
    learned.oom_since_start = true;
    let size = recommend(&settings, ACTIVE, &learned).size;
    assert_eq!((size.cpus, size.memory_mib), (8, 16 * 1024));
}

#[test]
fn guest_usage_is_parsed_from_df_and_vmstat() {
    let output = "/dev/vda1 61884 25992 35876 43% /\noom_kill 2\n";
    assert_eq!(parse_usage(output), Some((43.0, 2)));
    assert_eq!(parse_usage("garbage"), None);
}
