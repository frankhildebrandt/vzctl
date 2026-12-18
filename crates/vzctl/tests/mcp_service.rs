//! Exercise the real service commands against an isolated launchd domain.
#![cfg(target_os = "macos")]

use serde_json::Value;
use std::fs;
use std::os::unix::fs::PermissionsExt;
use std::process::Command;

#[test]
fn mcp_switch_survives_start_all_and_leaves_other_services_alone() {
    let home = tempfile::tempdir().unwrap();
    let agents = home.path().join("Library/LaunchAgents");
    fs::create_dir_all(&agents).unwrap();
    for service in ["net", "edge", "supervisor", "mcp"] {
        fs::write(agents.join(format!("com.vzctl.{service}.plist")), "").unwrap();
    }
    let state = home.path().join("state");
    fs::create_dir(&state).unwrap();
    for socket in ["net.sock", "edge.sock", "vz.sock"] {
        fs::write(state.join(socket), "").unwrap();
    }
    let launchctl = home.path().join("launchctl");
    fs::write(
        &launchctl,
        r#"#!/bin/sh
set -eu
cd "$HOME"
case "$1" in
    print-disabled)
        echo 'disabled services = {'
        if test -f disabled; then echo '  "com.vzctl.mcp" => disabled'
        elif test -f enabled; then echo '  "com.vzctl.mcp" => enabled'
        fi
        echo '}'
        ;;
    print) test -f "${2##*/}" ;;
    disable) test "${2##*/}" = com.vzctl.mcp; touch disabled; rm -f enabled ;;
    enable) test "${2##*/}" = com.vzctl.mcp; rm -f disabled; touch enabled ;;
    bootout) rm -f "${2##*/}" ;;
    bootstrap)
        name=${3##*/}
        if test "$name" = com.vzctl.mcp.plist && test -f disabled; then exit 7; fi
        touch "${name%.plist}" ;;
    kickstart) if test "$2" = "-k" && test "${3##*/}" = com.vzctl.mcp; then exit 7; fi ;;
    *) exit 2 ;;
esac
"#,
    )
    .unwrap();
    fs::set_permissions(launchctl, fs::Permissions::from_mode(0o700)).unwrap();
    let run = |args: &[&str]| {
        let output = Command::new(env!("CARGO_BIN_EXE_vzctl"))
            .env("HOME", home.path())
            .env("PATH", format!("{}:/usr/bin:/bin", home.path().display()))
            .env("VZCTL_STATE_DIR", &state)
            .args(args)
            .args(["--format", "json"])
            .output()
            .unwrap();
        assert!(output.status.success(), "{args:?}: {output:?}");
        serde_json::from_slice::<Value>(&output.stdout).unwrap()
    };
    let status = || run(&["mcp", "status"])["mcp"]["service"].clone();
    run(&["services", "start", "mcp"]);
    run(&["services", "start", "mcp"]);
    assert_eq!(status()["loaded"], true);
    assert!(!home.path().join("com.vzctl.net").exists());
    run(&["services", "stop", "mcp"]);
    assert_eq!(status()["loaded"], false);
    run(&["services", "start", "all"]);
    assert_eq!(status()["loaded"], false);
    assert!(home.path().join("com.vzctl.net").exists());
    run(&["services", "start", "mcp"]);
    assert_eq!(status()["loaded"], true);
    assert!(!home.path().join("disabled").exists());
    // ACTIVATE=0 stages a disabled plist without changing the launchd domain.
    fs::remove_file(home.path().join("com.vzctl.mcp")).unwrap();
    fs::remove_file(home.path().join("enabled")).unwrap();
    fs::write(
        agents.join("com.vzctl.mcp.plist"),
        r#"<plist version="1.0"><dict><key>Disabled</key><true/></dict></plist>"#,
    )
    .unwrap();
    run(&["services", "start", "all"]);
    assert_eq!(status()["loaded"], false);
    run(&["services", "start", "mcp"]);
    fs::remove_file(home.path().join("com.vzctl.mcp")).unwrap();
    run(&["services", "start", "all"]);
    assert_eq!(status()["loaded"], true);
}
