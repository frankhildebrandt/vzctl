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
fn ndjson_containers_normalize_fields() {
    let stdout = r#"{"ID":"abcd1234","Names":"web","Image":"nginx","Status":"Up 1s","State":"running","Ports":"80/tcp","Command":"\"nginx\"","NetworkSettings":{"Networks":{"bridge":{"IPAddress":"172.17.0.2"}}}}
{"ID":"efgh5678","Names":"db","Image":"postgres","Status":"Exited","State":"exited","Ports":"","Command":"\"postgres\""}
"#;
    let containers = parse_ndjson_containers(stdout);
    assert_eq!(containers.len(), 2);
    assert_eq!(containers[0]["id"], "abcd1234");
    assert_eq!(containers[0]["names"], "web");
    assert_eq!(containers[0]["ip"], "172.17.0.2");
    assert_eq!(containers[1]["state"], "exited");
    assert_eq!(containers[1]["ip"], "");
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
