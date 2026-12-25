use std::collections::BTreeMap;

use super::sources::NatsResolvedSource;

/// Runs `nats` with the credentials from the environment in a private file that
/// is removed on every exit path; the exit status is the one of `nats`.
const CREDS_SCRIPT: &str = r#"umask 077
creds=$(mktemp) || exit 1
trap 'rm -f "$creds"' EXIT
printf '%s' "$VZCTL_NATS_CREDS" > "$creds" || exit 1
shift
nats --creds "$creds" "$@""#;

pub(crate) struct NatsExecPlan {
    pub env: BTreeMap<String, String>,
    pub cmd: Vec<String>,
}

/// Connection settings for the `nats` CLI; secrets stay out of argv and URL.
fn build_nats_env(source: &NatsResolvedSource) -> BTreeMap<String, String> {
    let mut env = BTreeMap::from([(
        "NATS_URL".into(),
        format!("nats://{}:{}", source.host, source.port),
    )]);
    let secrets = [
        ("VZCTL_NATS_CREDS", &source.creds),
        ("NATS_USER", &source.user),
        ("NATS_PASSWORD", &source.password),
        ("NATS_TOKEN", &source.token),
    ];
    for (key, value) in secrets {
        if let Some(value) = value {
            env.insert(key.into(), value.clone());
        }
    }
    env
}

pub(crate) fn build_streams_argv() -> Vec<String> {
    vec!["nats".into(), "stream".into(), "ls".into(), "--json".into()]
}

pub(crate) fn build_sub_argv(subject: &str, count: u32, timeout_secs: u64) -> Vec<String> {
    vec![
        "nats".into(),
        "sub".into(),
        subject.into(),
        "--count".into(),
        count.to_string(),
        "--timeout".into(),
        format!("{timeout_secs}s"),
    ]
}

pub(crate) fn build_kv_get_argv(bucket: &str, key: &str) -> Vec<String> {
    vec![
        "nats".into(),
        "kv".into(),
        "get".into(),
        bucket.into(),
        key.into(),
    ]
}

pub(crate) fn build_kv_watch_argv(
    bucket: &str,
    key: Option<&str>,
    timeout_secs: u64,
) -> Vec<String> {
    let mut argv = vec!["nats".into(), "kv".into(), "watch".into(), bucket.into()];
    if let Some(key) = key {
        argv.push(key.into());
    }
    argv.push("--timeout".into());
    argv.push(format!("{timeout_secs}s"));
    argv
}

/// Plans the guest command for `nats_argv` (which starts with `nats`).
pub(crate) fn plan_nats_exec(source: &NatsResolvedSource, nats_argv: Vec<String>) -> NatsExecPlan {
    let cmd = if source.creds.is_some() {
        ["sh", "-c", CREDS_SCRIPT, "sh"]
            .into_iter()
            .map(String::from)
            .chain(nats_argv)
            .collect()
    } else {
        nats_argv
    };
    NatsExecPlan {
        env: build_nats_env(source),
        cmd,
    }
}

#[cfg(test)]
mod tests {
    use super::super::sources::ResolvedVia;
    use super::*;
    use std::os::unix::fs::PermissionsExt;
    use std::process::{Command, Output};

    fn source() -> NatsResolvedSource {
        NatsResolvedSource {
            name: "main".into(),
            via: ResolvedVia {
                vm_key: "tools".into(),
                vm_id: "demo/tools".into(),
            },
            host: "nats.lan".into(),
            port: 4222,
            user: None,
            password: None,
            token: None,
            creds: None,
        }
    }

    /// Executes a plan on the host with a fake `nats` as the only addition to PATH.
    fn run_with_fake_nats(plan: &NatsExecPlan, script: &str) -> (tempfile::TempDir, Output) {
        let dir = tempfile::tempdir().unwrap();
        let nats = dir.path().join("nats");
        std::fs::write(&nats, format!("#!/bin/sh\n{script}\n")).unwrap();
        std::fs::set_permissions(&nats, std::fs::Permissions::from_mode(0o755)).unwrap();
        let output = Command::new(&plan.cmd[0])
            .args(&plan.cmd[1..])
            .envs(&plan.env)
            .env("TMPDIR", dir.path())
            .env("PATH", format!("{}:/usr/bin:/bin", dir.path().display()))
            .current_dir(dir.path())
            .output()
            .unwrap();
        (dir, output)
    }

    #[test]
    fn creds_reach_nats_as_a_private_file_and_argv_stays_literal() {
        let mut source = source();
        source.creds = Some("-----BEGIN 'NATS' $USER JWT-----\nx".into());
        let subject = "foo.> $(touch injected); *";
        let plan = plan_nats_exec(&source, build_sub_argv(subject, 1, 1));
        assert!(!plan.cmd.join(" ").contains("BEGIN"));

        let (dir, output) = run_with_fake_nats(
            &plan,
            r#"test "$1" = --creds || exit 9
cat "$2"; echo; ls -l "$2" | cut -c1-10; shift 2; printf '%s\n' "$@""#,
        );
        let stdout = String::from_utf8(output.stdout).unwrap();
        assert!(output.status.success(), "{stdout}");
        assert_eq!(
            stdout,
            format!(
                "{}\n-rw-------\nsub\n{subject}\n--count\n1\n--timeout\n1s\n",
                source.creds.unwrap()
            )
        );
        let left: Vec<_> = std::fs::read_dir(dir.path())
            .unwrap()
            .map(|entry| entry.unwrap().file_name())
            .collect();
        assert_eq!(left, ["nats"]);
    }

    #[test]
    fn creds_wrapper_reports_the_exit_status_of_nats() {
        let mut source = source();
        source.creds = Some("x".into());
        let plan = plan_nats_exec(&source, build_streams_argv());
        let (_dir, output) = run_with_fake_nats(&plan, "exit 7");
        assert_eq!(output.status.code(), Some(7));
    }

    #[test]
    fn password_with_url_characters_is_passed_separately() {
        let mut source = source();
        source.user = Some("app".into());
        source.password = Some("p@ss/w:rd".into());
        let plan = plan_nats_exec(&source, build_streams_argv());
        assert_eq!(plan.env["NATS_URL"], "nats://nats.lan:4222");
        assert_eq!(plan.env["NATS_USER"], "app");
        assert_eq!(plan.env["NATS_PASSWORD"], "p@ss/w:rd");
    }
}
