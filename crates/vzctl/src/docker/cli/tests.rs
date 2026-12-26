use super::*;

#[test]
fn parse_ps_all_and_format_json() {
    let parsed = parse_docker_args(
        ["--project", "edge-dmz", "ps", "--all", "--format", "json"]
            .into_iter()
            .map(String::from)
            .collect(),
    )
    .unwrap();
    assert_eq!(parsed.project.as_deref(), Some("edge-dmz"));
    assert_eq!(parsed.format, OutputFormat::Json);
    assert_eq!(parsed.op, DockerOp::Ps { all: true });
}

#[test]
fn parse_inspect_and_lifecycle() {
    let inspect = parse_docker_args(
        ["inspect", "abc123", "--format", "json"]
            .into_iter()
            .map(String::from)
            .collect(),
    )
    .unwrap();
    assert_eq!(
        inspect.op,
        DockerOp::Inspect {
            id: "abc123".into()
        }
    );

    let stop = parse_docker_args(
        ["--project", "p", "stop", "cid"]
            .into_iter()
            .map(String::from)
            .collect(),
    )
    .unwrap();
    assert_eq!(stop.op, DockerOp::Stop { id: "cid".into() });
}

#[test]
fn parse_run_accepts_project_after_verb() {
    let parsed = parse_docker_args(
        [
            "run",
            "--project",
            "edge-dmz",
            "--image",
            "nginx:alpine",
            "--format",
            "json",
        ]
        .into_iter()
        .map(String::from)
        .collect(),
    )
    .unwrap();
    assert_eq!(parsed.project.as_deref(), Some("edge-dmz"));
    assert_eq!(parsed.format, OutputFormat::Json);
    assert_eq!(
        parsed.op,
        DockerOp::Run {
            image: "nginx:alpine".into(),
            name: None,
            env: vec![],
            ports: vec![],
            volumes: Vec::new(),
            cmd: vec![],
        }
    );
}

#[test]
fn parse_run_with_flags_and_cmd() {
    let parsed = parse_docker_args(
        [
            "run",
            "--image",
            "nginx:alpine",
            "--name",
            "web",
            "-e",
            "FOO=bar",
            "-p",
            "8080:80",
            "--",
            "nginx",
            "-g",
            "daemon off;",
        ]
        .into_iter()
        .map(String::from)
        .collect(),
    )
    .unwrap();
    assert_eq!(
        parsed.op,
        DockerOp::Run {
            image: "nginx:alpine".into(),
            name: Some("web".into()),
            env: vec!["FOO=bar".into()],
            ports: vec!["8080:80".into()],
            volumes: Vec::new(),
            cmd: vec!["nginx".into(), "-g".into(), "daemon off;".into()],
        }
    );
}

#[test]
fn parse_passthrough_with_double_dash() {
    let parsed = parse_docker_args(
        ["--project", "p", "--", "compose", "version"]
            .into_iter()
            .map(String::from)
            .collect(),
    )
    .unwrap();
    assert_eq!(
        parsed.op,
        DockerOp::Passthrough(vec!["compose".into(), "version".into()])
    );
}

#[test]
fn parse_unknown_verb_is_passthrough() {
    let parsed =
        parse_docker_args(["compose", "ps"].into_iter().map(String::from).collect()).unwrap();
    assert_eq!(
        parsed.op,
        DockerOp::Passthrough(vec!["compose".into(), "ps".into()])
    );
}

#[test]
fn envelope_shape_for_ps() {
    let body = envelope(
        "docker.ps",
        "ok",
        0,
        json!({
            "message": "1 container(s)",
            "project": "edge-dmz",
            "containers": [{"id": "abc", "names": "web"}],
        }),
    );
    let value: JsonValue = serde_json::from_str(&body).unwrap();
    assert_eq!(value["apiVersion"], API_VERSION);
    assert_eq!(value["command"], "docker.ps");
    assert_eq!(value["status"], "ok");
    assert_eq!(value["summary"]["containers"].as_array().unwrap().len(), 1);
}

#[test]
fn parse_no_start_before_the_passthrough_boundary() {
    let args = |raw: &[&str]| raw.iter().map(|arg| arg.to_string()).collect::<Vec<_>>();
    let read = parse_docker_args(args(&["ps", "--all", "--no-start", "--format", "json"])).unwrap();
    assert!(read.no_start);
    assert_eq!(read.op, DockerOp::Ps { all: true });

    let passthrough = parse_docker_args(args(&["--", "run", "--no-start"])).unwrap();
    assert!(!passthrough.no_start);
    assert_eq!(
        passthrough.op,
        DockerOp::Passthrough(args(&["run", "--no-start"]))
    );
}

#[test]
fn targeted_docker_reads_require_a_stack_and_no_start() {
    let parse =
        |args: &str| parse_docker_args(args.split_whitespace().map(str::to_owned).collect());
    let read =
        parse("--project lab --no-start --vm app -- logs --timestamps --tail 200 ab0123456789")
            .unwrap();
    assert!(read.no_start);
    assert_eq!(
        read.op,
        DockerOp::LogRead {
            key: "app".into(),
            read: LogRead::Lines {
                id: "ab0123456789".into(),
                tail: 200
            },
        }
    );
    assert_eq!(read.project.as_deref(), Some("lab"));
    for args in [
        "--project lab --vm app -- logs --timestamps --tail 1 ab0123456789",
        "--no-start --vm app -- logs --timestamps --tail 1 ab0123456789",
        "--project default --no-start --vm docker -- logs --timestamps --tail 1 ab0123456789",
        "--project lab --no-start --vm other/app -- logs --timestamps --tail 1 ab0123456789",
        "--project lab --no-start --vm app start cache",
        "--project lab --no-start --vm app -- run image",
        "--project lab --no-start --vm app -- --context default ps",
        "--project lab --no-start --vm app -- ps --all --no-trunc --format forbidden",
        "--project lab --no-start --vm app -- logs --timestamps --tail 1001 ab0123456789",
        "--project lab --no-start --vm app -- logs --timestamps --tail 5 ab0123456789;pwd",
        "--project lab --no-start --vm app -- logs --timestamps --tail 5 ab0123456789 --follow",
    ] {
        assert!(parse(args).is_err(), "{args}");
    }
    let passthrough = parse("--no-start -- run --vm app").unwrap();
    assert_eq!(
        passthrough.op,
        DockerOp::Passthrough(vec!["run".into(), "--vm".into(), "app".into()])
    );
}

#[test]
fn undecodable_inspect_output_is_an_error_for_the_envelope() {
    let error = inspected_object("no json").unwrap_err();
    assert!(error.starts_with("docker inspect decode failed"), "{error}");
    assert_eq!(inspected_object(r#"[{"Id":"a"}]"#).unwrap()["Id"], "a");
}

#[test]
fn json_selects_the_managed_verbs_and_human_keeps_the_passthrough() {
    let parse =
        |line: &str| parse_docker_args(line.split(' ').map(String::from).collect()).unwrap();
    let managed = parse("--project demo --no-start --format json volume ls");
    assert!(managed.no_start);
    assert_eq!(structured_command(&managed.op), Some("docker.volume.ls"));
    for line in ["volume ls", "logs -f web", "--format json logs -f web"] {
        assert!(matches!(parse(line).op, DockerOp::Passthrough(_)), "{line}");
    }
}

#[test]
fn run_takes_volumes() {
    let args = ["run", "-v", "data:/data", "--image", "redis"].map(String::from);
    let DockerOp::Run { volumes, .. } = parse_docker_args(args.into()).unwrap().op else {
        panic!("not a run");
    };
    assert_eq!(volumes, ["data:/data"]);
}
