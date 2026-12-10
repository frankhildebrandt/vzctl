use std::{env, path::PathBuf, process::Command};

#[path = "build/provenance.rs"]
mod provenance;

fn main() {
    let source_root = PathBuf::from(env!("CARGO_MANIFEST_DIR"))
        .join("../..")
        .canonicalize()
        .expect("locate vzctl source root");
    provenance::emit(&source_root);
    println!("cargo:rerun-if-changed=../../guest-agent");
    println!("cargo:rerun-if-env-changed=GO");
    println!("cargo:rerun-if-env-changed=VZCTL_AGENT_VERSION");

    let version = env::var("VZCTL_AGENT_VERSION")
        .unwrap_or_else(|_| include_str!("../../guest-agent/VERSION").to_owned());
    let version = version.trim();
    assert!(
        !version.is_empty()
            && version.len() <= 64
            && version
                .bytes()
                .all(|c| c.is_ascii_alphanumeric() || b".+_-".contains(&c)),
        "invalid guest-agent version"
    );
    println!("cargo:rustc-env=VZCTL_BUILT_AGENT_VERSION={version}");
    let agent = PathBuf::from(env::var_os("OUT_DIR").expect("Cargo OUT_DIR")).join("vzctl-agent");
    let status = Command::new(env::var_os("GO").unwrap_or_else(|| "go".into()))
        .current_dir(source_root.join("guest-agent"))
        .env("CGO_ENABLED", "0")
        .env("GOOS", "linux")
        .env("GOARCH", "arm64")
        .args([
            "build",
            "-mod=readonly",
            "-buildvcs=false",
            "-trimpath",
            "-ldflags",
        ])
        .arg(format!("-s -w -buildid= -X main.version={version}"))
        .arg("-o")
        .arg(agent)
        .arg("./cmd/vzctl-agent")
        .status()
        .expect("Go is required to build the embedded Linux/arm64 guest agent");
    assert!(
        status.success(),
        "Go build of the embedded guest agent failed: {status}"
    );
}
