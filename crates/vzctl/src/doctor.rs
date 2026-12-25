//! Read-only host and supervisor diagnostics.

use crate::*;

pub(crate) fn parse_doctor_options(
    args: impl Iterator<Item = String>,
) -> Result<DoctorOptions, String> {
    let mut format = OutputFormat::Human;
    let mut min_free_gib = std::env::var("VZCTL_DOCTOR_MIN_FREE_GIB")
        .ok()
        .map(|value| parse_min_free_gib(&value))
        .transpose()?
        .unwrap_or(DEFAULT_MIN_FREE_GIB);
    let mut stack = None;
    let mut args = args.peekable();

    while let Some(arg) = args.next() {
        match arg.as_str() {
            "--format" => {
                let value = args
                    .next()
                    .ok_or_else(|| "--format requires human or json".to_string())?;
                format = match value.as_str() {
                    "human" => OutputFormat::Human,
                    "json" => OutputFormat::Json,
                    _ => return Err(format!("unsupported doctor format: {value}")),
                };
            }
            "--min-free-gib" => {
                let value = args
                    .next()
                    .ok_or_else(|| "--min-free-gib requires an integer".to_string())?;
                min_free_gib = parse_min_free_gib(&value)?;
            }
            "--stack" | "-C" => {
                let value = args
                    .next()
                    .ok_or_else(|| "--stack requires a path".to_string())?;
                stack = Some(PathBuf::from(value));
            }
            "-h" | "--help" => {
                return Err(
                    "usage: vzctl doctor [--format human|json] [--min-free-gib N] [--stack|-C dir]"
                        .to_string(),
                )
            }
            _ => return Err(format!("unknown doctor option: {arg}")),
        }
    }

    Ok(DoctorOptions {
        format,
        min_free_gib,
        stack,
    })
}

pub(crate) fn parse_min_free_gib(value: &str) -> Result<u64, String> {
    let parsed = value
        .parse::<u64>()
        .map_err(|_| format!("invalid minimum free space: {value} GiB"))?;
    if parsed == 0 {
        return Err("minimum free space must be at least 1 GiB".to_string());
    }
    Ok(parsed)
}

pub(crate) fn doctor(options: DoctorOptions) -> ExitCode {
    let macos_version = macos_major();
    let state_dir = state_dir();
    let images_dir = std::env::var_os("VZCTL_IMAGES_DIR")
        .map(PathBuf::from)
        .unwrap_or_else(|| state_dir.join("images"));
    let dns_port = std::env::var("VZCTL_DNS_PORT")
        .ok()
        .and_then(|value| value.parse().ok())
        .unwrap_or(DEFAULT_DNS_PORT);

    let mut checks = vec![
        check_macos(macos_version),
        check_source_root(Path::new(hostbin::BUILD_ROOT), cfg!(feature = "packaged")),
    ];
    checks.extend(check_daemon_binaries());
    checks.push(check_apfs(&images_dir));
    checks.push(check_disk_space(&images_dir, options.min_free_gib));
    checks.push(storage::doctor_check(&state_dir));
    let (dns_port_check, dns_port_free) = check_dns_port(dns_port);
    let host_probe = dns::doctor_host_listener_check(dns_port, dns_port_free == Some(false));
    checks.push(settle_dns_port_check(
        dns_port_check,
        dns_port_free == Some(false) && host_probe.ok,
    ));
    checks.push(check_resolvers(dns_port, dns_port_free));
    checks.push(check_vmnet_hint(macos_version));
    checks.push(check_image_backend(&images_dir));
    checks.push(check_supervisor());
    checks.push(Check::new(
        host_probe.id,
        if host_probe.ok {
            CheckStatus::Ok
        } else {
            CheckStatus::Warn
        },
        host_probe.message,
        host_probe.details,
    ));
    let bind_helper = dns::doctor_bind_helper_check();
    checks.push(Check::new(
        bind_helper.id,
        if bind_helper.ok {
            CheckStatus::Ok
        } else {
            CheckStatus::Warn
        },
        bind_helper.message,
        bind_helper.details,
    ));
    for docker_check in [
        docker::doctor_check(&state_dir),
        docker::default_project_check(&state_dir),
    ] {
        checks.push(Check::new(
            docker_check.id,
            if docker_check.ok {
                CheckStatus::Ok
            } else {
                CheckStatus::Warn
            },
            docker_check.message,
            docker_check.details,
        ));
    }
    checks.push(check_certs_host_trust(&state_dir));
    if let Some(stack) = &options.stack {
        checks.extend(observability::doctor_stack_checks(
            stack,
            &supervisor_socket_path(),
        ));
    }

    let exit_code = if macos_version.unwrap_or(0) < 26 {
        EXIT_HOST_UNSUPPORTED
    } else if checks
        .iter()
        .any(|check| check.id == "supervisor.health" && check.status == CheckStatus::Fail)
    {
        EXIT_SUPERVISOR
    } else if checks
        .iter()
        .any(|check| check.id == "build.source_root" && check.status == CheckStatus::Fail)
    {
        EXIT_UNAVAILABLE
    } else {
        0
    };

    match options.format {
        OutputFormat::Human => print_human_report(&checks, exit_code),
        OutputFormat::Json => print_json_report(&checks, exit_code),
    }
    ExitCode::from(exit_code)
}

pub(crate) fn print_human_report(checks: &[Check], exit_code: u8) {
    println!("vzctl doctor");
    for check in checks {
        println!("  {}: {}", check.status.label(), check.message);
    }
    println!("  result: exit {exit_code}");
}

pub(crate) fn print_json_report(checks: &[Check], exit_code: u8) {
    println!("{}", doctor_json(checks, exit_code));
}

pub(crate) fn doctor_json(checks: &[Check], exit_code: u8) -> Value {
    let warning_count = checks
        .iter()
        .filter(|check| check.status == CheckStatus::Warn)
        .count();
    let failure_count = checks
        .iter()
        .filter(|check| check.status == CheckStatus::Fail)
        .count();
    let report = json!({
        "apiVersion": CLI_API_VERSION,
        "command": "doctor",
        "status": if failure_count > 0 { "fail" } else if warning_count > 0 { "warn" } else { "ok" },
        "exit_code": exit_code,
        "summary": {
            "ok": checks.len() - warning_count - failure_count,
            "warnings": warning_count,
            "failures": failure_count,
        },
        "checks": checks.iter().map(Check::to_json).collect::<Vec<_>>(),
    });
    report
}

pub(crate) fn check_macos(version: Option<u32>) -> Check {
    match version {
        Some(version) if version >= 26 => Check::new(
            "host.macos",
            CheckStatus::Ok,
            format!("macOS {version} meets the 26+ baseline"),
            json!({ "major": version, "minimum_major": 26 }),
        ),
        Some(version) => Check::new(
            "host.macos",
            CheckStatus::Fail,
            format!("macOS {version} is unsupported; macOS 26+ required (ADR 0001)"),
            json!({ "major": version, "minimum_major": 26 }),
        ),
        None => Check::new(
            "host.macos",
            CheckStatus::Fail,
            "macOS version could not be determined; macOS 26+ required (ADR 0001)",
            json!({ "major": null, "minimum_major": 26 }),
        ),
    }
}

fn check_source_root(root: &Path, packaged: bool) -> Check {
    let details = json!({
        "path": root,
        "commit": hostbin::BUILD_COMMIT,
        "checkout_fallback": !packaged,
    });
    let build = format!(
        "source root {} (commit {})",
        root.display(),
        hostbin::BUILD_COMMIT
    );
    let (status, message) = if packaged {
        (CheckStatus::Ok, format!("{build}, packaged tools"))
    } else if !root.is_dir() {
        (
            CheckStatus::Fail,
            format!("{build}: {}", hostbin::REINSTALL),
        )
    } else if let Some(missing) = ["crates/vzctl/Cargo.toml", "daemon/Package.swift"]
        .map(|file| root.join(file))
        .into_iter()
        .find(|path| !path.is_file())
    {
        (
            CheckStatus::Fail,
            format!(
                "{build}: {} missing; reinstall with `make install`",
                missing.display()
            ),
        )
    } else {
        (CheckStatus::Ok, build)
    };
    Check::new("build.source_root", status, message, details)
}

pub(crate) fn check_daemon_binaries() -> Vec<Check> {
    ["vz-helper", "vz-supervisor"]
        .into_iter()
        .map(check_daemon_binary)
        .collect()
}

pub(crate) fn check_daemon_binary(name: &'static str) -> Check {
    let id = if name == "vz-helper" {
        "codesign.vz-helper"
    } else {
        "codesign.vz-supervisor"
    };
    let path = match hostbin::resolve(name) {
        Ok(path) => path,
        Err(message) => {
            return Check::new(
                id,
                CheckStatus::Warn,
                message,
                json!({ "binary": name, "found": false }),
            )
        }
    };

    let verified = Command::new("codesign")
        .args(["--verify", "--strict"])
        .arg(&path)
        .output();
    let signature = Command::new("codesign")
        .args(["-dv", "--verbose=4"])
        .arg(&path)
        .output();
    let entitlements = Command::new("codesign")
        .args(["-d", "--entitlements", ":-"])
        .arg(&path)
        .output();

    let (Ok(verified), Ok(signature), Ok(entitlements)) = (verified, signature, entitlements)
    else {
        return Check::new(
            id,
            CheckStatus::Warn,
            format!("cannot inspect {name} with codesign ({})", path.display()),
            json!({ "binary": name, "path": path, "found": true }),
        );
    };

    let signature_text = command_text(&signature);
    let entitlement_text = command_text(&entitlements);
    let signed = verified.status.success();
    let has_virtualization = has_virtualization_entitlement(&entitlement_text);
    let ad_hoc = signature_text.contains("Signature=adhoc");
    let details = json!({
        "binary": name,
        "path": path,
        "found": true,
        "signed": signed,
        "ad_hoc": ad_hoc,
        "virtualization_entitlement": has_virtualization,
    });

    if signed && has_virtualization {
        Check::new(
            id,
            CheckStatus::Ok,
            format!(
                "{name} is {}signed with com.apple.security.virtualization",
                if ad_hoc { "ad-hoc " } else { "" }
            ),
            details,
        )
    } else {
        let mut missing = Vec::new();
        if !signed {
            missing.push("valid code signature");
        }
        if !has_virtualization {
            missing.push("com.apple.security.virtualization entitlement");
        }
        Check::new(
            id,
            CheckStatus::Warn,
            format!(
                "{name} missing {} ({})",
                missing.join(" and "),
                path.display()
            ),
            details,
        )
    }
}

pub(crate) fn command_text(output: &std::process::Output) -> String {
    format!(
        "{}{}",
        String::from_utf8_lossy(&output.stdout),
        String::from_utf8_lossy(&output.stderr)
    )
}

pub(crate) fn has_virtualization_entitlement(output: &str) -> bool {
    let Some(key_index) = output.find("com.apple.security.virtualization") else {
        return false;
    };
    let remainder = &output[key_index..];
    remainder.contains("<true/>")
        || remainder.contains("<true />")
        || remainder.contains("= 1")
        || remainder.contains("true")
}

pub(crate) fn check_apfs(path: &Path) -> Check {
    let probe_path = existing_ancestor(path);
    let Some(filesystem) = filesystem_type(&probe_path) else {
        return Check::new(
            "storage.apfs",
            CheckStatus::Warn,
            format!("cannot inspect filesystem for {}", path.display()),
            json!({ "path": path, "probe_path": probe_path }),
        );
    };
    if filesystem.eq_ignore_ascii_case("apfs") {
        Check::new(
            "storage.apfs",
            CheckStatus::Ok,
            format!("{} is on APFS (clonefile capable)", probe_path.display()),
            json!({ "path": path, "probe_path": probe_path, "filesystem": filesystem, "clonefile_capable": true }),
        )
    } else {
        Check::new(
            "storage.apfs",
            CheckStatus::Warn,
            format!(
                "{} is on {}; APFS is required for clonefile-backed images",
                probe_path.display(),
                if filesystem.is_empty() {
                    "an unknown filesystem"
                } else {
                    &filesystem
                }
            ),
            json!({ "path": path, "probe_path": probe_path, "filesystem": filesystem, "clonefile_capable": false }),
        )
    }
}

pub(crate) fn filesystem_type(path: &Path) -> Option<String> {
    let output = Command::new("stat")
        .args(["-f", "%T"])
        .arg(path)
        .output()
        .ok()?;
    if !output.status.success() {
        return None;
    }
    let stat_value = String::from_utf8_lossy(&output.stdout).trim().to_string();
    if !stat_value.starts_with('/') {
        return (!stat_value.is_empty()).then_some(stat_value);
    }

    let mounts = Command::new("mount").output().ok()?;
    if !mounts.status.success() {
        return None;
    }
    filesystem_for_mount_point(&String::from_utf8_lossy(&mounts.stdout), &stat_value)
}

pub(crate) fn filesystem_for_mount_point(mounts: &str, mount_point: &str) -> Option<String> {
    let marker = format!(" on {mount_point} (");
    mounts.lines().find_map(|line| {
        let options = line.split_once(&marker)?.1;
        Some(options.split(',').next()?.trim().to_string())
    })
}

pub(crate) fn existing_ancestor(path: &Path) -> PathBuf {
    let mut candidate = path;
    loop {
        if candidate.exists() {
            return candidate.to_path_buf();
        }
        match candidate.parent() {
            Some(parent) => candidate = parent,
            None => return PathBuf::from("/"),
        }
    }
}

pub(crate) fn check_disk_space(path: &Path, minimum_gib: u64) -> Check {
    let probe_path = existing_ancestor(path);
    let output = Command::new("df").arg("-Pk").arg(&probe_path).output();
    let available_kib = output
        .ok()
        .filter(|output| output.status.success())
        .and_then(|output| parse_df_available_kib(&String::from_utf8_lossy(&output.stdout)));
    let Some(available_kib) = available_kib else {
        return Check::new(
            "storage.disk_space",
            CheckStatus::Warn,
            format!("cannot determine free space for {}", probe_path.display()),
            json!({ "path": path, "probe_path": probe_path, "minimum_gib": minimum_gib }),
        );
    };

    let available_gib = available_kib as f64 / 1024.0 / 1024.0;
    let details = json!({
        "path": path,
        "probe_path": probe_path,
        "available_bytes": available_kib * 1024,
        "available_gib": (available_gib * 10.0).round() / 10.0,
        "minimum_gib": minimum_gib,
    });
    if available_kib >= minimum_gib * 1024 * 1024 {
        Check::new(
            "storage.disk_space",
            CheckStatus::Ok,
            format!("{available_gib:.1} GiB free (minimum {minimum_gib} GiB)"),
            details,
        )
    } else {
        Check::new(
            "storage.disk_space",
            CheckStatus::Warn,
            format!("only {available_gib:.1} GiB free; at least {minimum_gib} GiB recommended"),
            details,
        )
    }
}

pub(crate) fn parse_df_available_kib(output: &str) -> Option<u64> {
    let line = output.lines().rfind(|line| !line.trim().is_empty())?;
    line.split_whitespace().nth(3)?.parse().ok()
}

pub(crate) fn check_dns_port(port: u16) -> (Check, Option<bool>) {
    let address = SocketAddrV4::new(Ipv4Addr::LOCALHOST, port);
    let udp = UdpSocket::bind(address);
    let tcp = TcpListener::bind(address);
    let udp_free = udp.is_ok();
    let tcp_free = tcp.is_ok();
    let udp_error = udp.as_ref().err().map(ToString::to_string);
    let tcp_error = tcp.as_ref().err().map(ToString::to_string);
    let details = json!({
        "address": Ipv4Addr::LOCALHOST,
        "port": port,
        "udp_free": udp_free,
        "tcp_free": tcp_free,
        "udp_error": udp_error,
        "tcp_error": tcp_error,
    });
    if udp_free && tcp_free {
        (
            Check::new(
                "dns.host_port",
                CheckStatus::Ok,
                format!("127.0.0.1:{port} is free for UDP and TCP DNS"),
                details,
            ),
            Some(true),
        )
    } else if udp
        .as_ref()
        .is_err_and(|error| error.kind() != std::io::ErrorKind::AddrInUse)
        || tcp
            .as_ref()
            .is_err_and(|error| error.kind() != std::io::ErrorKind::AddrInUse)
    {
        (
            Check::new(
                "dns.host_port",
                CheckStatus::Warn,
                format!(
                    "cannot reliably probe 127.0.0.1:{port} (UDP: {}; TCP: {})",
                    udp_error.as_deref().unwrap_or("free"),
                    tcp_error.as_deref().unwrap_or("free")
                ),
                details,
            ),
            None,
        )
    } else {
        (
            Check::new(
                "dns.host_port",
                CheckStatus::Warn,
                format!(
                    "127.0.0.1:{port} is in use ({})",
                    match (udp_free, tcp_free) {
                        (false, false) => "UDP and TCP",
                        (false, true) => "UDP",
                        (true, false) => "TCP",
                        (true, true) => unreachable!(),
                    }
                ),
                details,
            ),
            Some(false),
        )
    }
}

/// An occupied DNS port is expected while the vzctl listener answers on it;
/// only a port held by something that does not answer DNS stays a warning.
pub(crate) fn settle_dns_port_check(check: Check, served_by_vzctl: bool) -> Check {
    if !served_by_vzctl || check.status != CheckStatus::Warn {
        return check;
    }
    let server = check.details["port"]
        .as_u64()
        .map(|port| format!("127.0.0.1:{port}"))
        .unwrap_or_else(|| "the DNS port".into());
    Check::new(
        check.id,
        CheckStatus::Ok,
        format!("{server} is served by the vzctl DNS listener"),
        check.details,
    )
}

pub(crate) fn check_resolvers(dns_port: u16, dns_port_free: Option<bool>) -> Check {
    let resolver_dir = std::env::var_os("VZCTL_RESOLVER_DIR")
        .map(PathBuf::from)
        .unwrap_or_else(|| PathBuf::from("/etc/resolver"));
    let files = resolver_files(&resolver_dir);
    if files.is_empty() {
        return Check::new(
            "dns.resolvers",
            CheckStatus::Ok,
            "no *.vz.test resolver files installed (expected before DNS setup)",
            json!({ "directory": resolver_dir, "files": [] }),
        );
    }

    let malformed = files
        .iter()
        .filter(|path| !resolver_points_to(path, dns_port))
        .map(|path| path.display().to_string())
        .collect::<Vec<_>>();
    let file_names = files
        .iter()
        .map(|path| path.display().to_string())
        .collect::<Vec<_>>();
    let details = json!({
        "directory": resolver_dir,
        "files": file_names,
        "expected_nameserver": "127.0.0.1",
        "expected_port": dns_port,
        "malformed": malformed,
        "orphaned": dns_port_free == Some(true),
    });

    if !malformed.is_empty() {
        Check::new(
            "dns.resolvers",
            CheckStatus::Warn,
            format!(
                "{} resolver file(s) do not point to 127.0.0.1:{dns_port}",
                malformed.len()
            ),
            details,
        )
    } else if dns_port_free == Some(true) {
        Check::new(
            "dns.resolvers",
            CheckStatus::Warn,
            format!(
                "{} *.vz.test resolver file(s) appear orphaned; DNS port {dns_port} is free",
                files.len()
            ),
            details,
        )
    } else if dns_port_free == Some(false) {
        Check::new(
            "dns.resolvers",
            CheckStatus::Ok,
            format!(
                "{} *.vz.test resolver file(s) point to 127.0.0.1:{dns_port}",
                files.len()
            ),
            details,
        )
    } else {
        Check::new(
            "dns.resolvers",
            CheckStatus::Warn,
            format!(
                "{} *.vz.test resolver file(s) are configured, but listener state is unknown",
                files.len()
            ),
            details,
        )
    }
}

pub(crate) fn resolver_files(directory: &Path) -> Vec<PathBuf> {
    let Ok(entries) = fs::read_dir(directory) else {
        return Vec::new();
    };
    let mut files = entries
        .flatten()
        .map(|entry| entry.path())
        .filter(|path| {
            path.is_file()
                && path
                    .file_name()
                    .and_then(|name| name.to_str())
                    .is_some_and(|name| name.ends_with(".vz.test"))
        })
        .collect::<Vec<_>>();
    files.sort();
    files
}

pub(crate) fn resolver_points_to(path: &Path, dns_port: u16) -> bool {
    let Ok(contents) = fs::read_to_string(path) else {
        return false;
    };
    let mut nameserver_ok = false;
    let mut port_ok = false;
    for line in contents.lines() {
        let fields = line.split_whitespace().collect::<Vec<_>>();
        match fields.as_slice() {
            ["nameserver", "127.0.0.1"] => nameserver_ok = true,
            ["port", value] if *value == dns_port.to_string() => port_ok = true,
            _ => {}
        }
    }
    nameserver_ok && port_ok
}

pub(crate) fn check_vmnet_hint(macos_version: Option<u32>) -> Check {
    if macos_version.is_some_and(|version| version >= 26) {
        Check::new(
            "network.vmnet",
            CheckStatus::Ok,
            "custom vmnet API baseline is available; CRUD/rebuild is supervisor-managed",
            json!({
                "doctor_creates_network": false,
                "host_gateway_dns_suffix": ".254",
                "host_service_suffix": ".253",
                "router_suffix": ".2",
                "guest_range": ".10+",
                "bridged_networking": "out_of_scope",
            }),
        )
    } else {
        Check::new(
            "network.vmnet",
            CheckStatus::Warn,
            "custom vmnet requires macOS 26+; live network creation is not tested",
            json!({ "live_create_tested": false }),
        )
    }
}

pub(crate) fn check_image_backend(images_dir: &Path) -> Check {
    let (status, message, details) = builder::doctor_builder_check(images_dir);
    let status = match status.as_str() {
        "ok" => CheckStatus::Ok,
        "fail" => CheckStatus::Fail,
        _ => CheckStatus::Warn,
    };
    Check::new("image.backend", status, message, details)
}

pub(crate) fn check_certs_host_trust(state_dir: &Path) -> Check {
    let details = crate::certs::host_trust_status(state_dir);
    let present = details
        .get("present")
        .and_then(|v| v.as_bool())
        .unwrap_or(false);
    let trusted = details
        .get("trusted")
        .and_then(|v| v.as_bool())
        .unwrap_or(false);
    if !present {
        Check::new(
            "certs.host_trust",
            CheckStatus::Ok,
            "no local CA yet (optional until ingress/OIDC)",
            details,
        )
    } else if trusted && details.get("name_constrained").and_then(|v| v.as_bool()) == Some(false) {
        Check::new(
            "certs.host_trust",
            CheckStatus::Warn,
            "vzctl Local CA is trusted but has no name constraints (pre-F58 root); run vzctl certs ca upgrade --output <dir> and promote the candidate",
            details,
        )
    } else if trusted {
        Check::new(
            "certs.host_trust",
            CheckStatus::Ok,
            "vzctl Local CA is trusted in the macOS Keychain",
            details,
        )
    } else {
        Check::new(
            "certs.host_trust",
            CheckStatus::Warn,
            "Local CA exists but is not trusted in the Keychain; browsers show SEC_ERROR_UNKNOWN_ISSUER — run vzctl certs ca install",
            details,
        )
    }
}

pub(crate) fn check_supervisor() -> Check {
    let path = supervisor_socket_path();
    let mut stream = match UnixStream::connect(&path) {
        Ok(stream) => stream,
        Err(error)
            if matches!(
                error.kind(),
                std::io::ErrorKind::NotFound | std::io::ErrorKind::ConnectionRefused
            ) =>
        {
            return Check::new(
                "supervisor.health",
                CheckStatus::Warn,
                format!("supervisor not running ({})", path.display()),
                json!({ "socket": path, "running": false }),
            )
        }
        Err(error) => {
            return Check::new(
                "supervisor.health",
                CheckStatus::Fail,
                format!("supervisor socket {}: {error}", path.display()),
                json!({ "socket": path, "error": error.to_string() }),
            )
        }
    };

    let timeout = Some(Duration::from_secs(2));
    if let Err(error) = stream.set_read_timeout(timeout) {
        return supervisor_failure(&path, format!("read timeout setup: {error}"));
    }
    if let Err(error) = stream.set_write_timeout(timeout) {
        return supervisor_failure(&path, format!("write timeout setup: {error}"));
    }

    let request = json!({
        "jsonrpc": "2.0",
        "method": "daemon.health",
        "id": 1
    });
    if let Err(error) = writeln!(stream, "{request}") {
        return supervisor_failure(&path, format!("health request: {error}"));
    }

    let mut response = String::new();
    if let Err(error) = BufReader::new(stream).read_line(&mut response) {
        return supervisor_failure(&path, format!("health response: {error}"));
    }
    let value: Value = match serde_json::from_str(&response) {
        Ok(value) => value,
        Err(error) => {
            return supervisor_failure(&path, format!("invalid health JSON: {error}"));
        }
    };
    let result = &value["result"];
    if result["ok"] != true || result["db_ok"] != true {
        return supervisor_failure(&path, format!("health is not ok: {value}"));
    }
    let network_orphans = result["network_orphans"].as_u64().unwrap_or(0);
    let dns_ok = result["dns_ok"].as_bool().unwrap_or(true);
    let vz_net_ok = result["vz_net_ok"].as_bool().unwrap_or(true);
    let vz_edge_ok = result["vz_edge_ok"].as_bool().unwrap_or(true);
    let dns = &result["dns"];
    let vz_net = &result["vz_net"];
    let vz_edge = &result["vz_edge"];
    let network_resilience = &result["network_resilience"];
    let details = json!({
        "socket": path,
        "running": true,
        "version": result["version"],
        "pid": result["pid"],
        "db_ok": true,
        "dns_ok": dns_ok,
        "dns": dns,
        "vz_net_ok": vz_net_ok,
        "vz_net": vz_net,
        "vz_edge_ok": vz_edge_ok,
        "vz_edge": vz_edge,
        "networks": result["networks"],
        "network_orphans": network_orphans,
        "network_resilience": network_resilience,
    });
    let resilience_state = network_resilience["state"].as_str().unwrap_or("unknown");
    let resilience_internal_ok = network_resilience["internal_ok"].as_bool().unwrap_or(true);
    if let Some((status, message)) =
        resilience_doctor_status(resilience_state, resilience_internal_ok)
    {
        return Check::new("supervisor.health", status, message, details);
    }
    if !vz_net_ok {
        return Check::new(
            "supervisor.health",
            CheckStatus::Warn,
            "supervisor is up, but vz-net is unavailable (net.sock); vmnet acquire will fail until com.vzctl.net is running",
            details,
        );
    }
    if !vz_edge_ok {
        let mut edge_details = details;
        if let Some(obj) = edge_details.as_object_mut() {
            obj.insert("remediation".to_string(), supervisor_edge_remediation());
        }
        return Check::new(
            "supervisor.health",
            CheckStatus::Warn,
            "supervisor is up, but vz-edge is unavailable or degraded (edge.sock); DNS, ports and ingress need com.vzctl.edge",
            edge_details,
        );
    }
    if network_orphans > 0 {
        return Check::new(
            "supervisor.health",
            CheckStatus::Warn,
            format!(
                "supervisor is healthy, but {network_orphans} vmnet CIDR(s) could not be rebuilt; \
                 an unclean vz-net exit may have orphaned reservations until reboot"
            ),
            details,
        );
    }
    if !dns_ok {
        let last_error = dns["last_error"].as_str().unwrap_or("dns degraded");
        return Check::new(
            "supervisor.health",
            CheckStatus::Warn,
            format!(
                "supervisor is up, but DNS is degraded ({last_error}); \
                 guest :53 needs: sudo vzctl dns install-bind-helper"
            ),
            details,
        );
    }

    Check::new(
        "supervisor.health",
        CheckStatus::Ok,
        format!(
            "supervisor {} (pid {}, db ok, dns ok)",
            result["version"].as_str().unwrap_or("unknown"),
            result["pid"]
        ),
        details,
    )
}

pub(crate) fn supervisor_edge_remediation() -> Value {
    json!({
        "edge": {
            "action": "restart",
            "service": "edge",
            "label": "com.vzctl.edge",
            "cli": "vzctl services restart edge",
        }
    })
}

pub(crate) fn resilience_doctor_status(
    state: &str,
    internal_ok: bool,
) -> Option<(CheckStatus, String)> {
    if !internal_ok {
        return Some((
            CheckStatus::Fail,
            format!("hypernetwork internal dataplane is degraded ({state})"),
        ));
    }
    if matches!(
        state,
        "offline" | "captive" | "conflict" | "degraded" | "suspended"
    ) {
        return Some((
            CheckStatus::Warn,
            format!("hypernetwork resilience state is {state}"),
        ));
    }
    None
}

pub(crate) fn supervisor_failure(path: &Path, error: String) -> Check {
    Check::new(
        "supervisor.health",
        CheckStatus::Fail,
        format!("supervisor {error}"),
        json!({ "socket": path, "error": error }),
    )
}

#[cfg(test)]
mod source_root_tests {
    use super::*;

    #[test]
    fn local_builds_diagnose_a_missing_checkout_and_packages_only_report_provenance() {
        let missing =
            std::env::temp_dir().join(format!("vzctl-missing-checkout-{}", std::process::id()));
        let check = check_source_root(&missing, false);
        assert_eq!(check.status, CheckStatus::Fail);
        assert!(check.message.contains(missing.to_str().unwrap()));
        assert!(check.message.contains("make install"));
        assert_eq!(check_source_root(&missing, true).status, CheckStatus::Ok);
        assert_eq!(
            check_source_root(Path::new(hostbin::BUILD_ROOT), false).status,
            CheckStatus::Ok
        );
    }
}
