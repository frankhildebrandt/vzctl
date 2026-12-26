use super::*;
use super::{mutate::*, schema::*, validation::*};
use jsonschema::error::ValidationErrorKind;
use serde_json::{json, Value};
use std::collections::BTreeSet;

#[test]
fn http_probe_expect_accepts_legacy_spelling_and_emits_canonical() {
    for spelling in ["http2xx", "http_2xx"] {
        let expect: ProbeExpect = serde_json::from_value(json!(spelling)).unwrap();
        assert_eq!(expect, ProbeExpect::Http2xx);
        assert_eq!(serde_json::to_value(expect).unwrap(), json!("http2xx"));
        let schema = json_schema();
        let validator = jsonschema::validator_for(&schema).unwrap();
        let mut document: Value = serde_yaml::from_str(include_str!(
            "../../../../examples/edge-dmz/hypernetwork.config.yaml"
        ))
        .unwrap();
        document["spec"]["observability"] = json!({"probes": [{"name": "web", "from": "host", "target": "https://example.test", "expect": spelling}]});
        assert!(validator.is_valid(&document), "schema rejects {spelling}");
    }
}

#[test]
fn graphics_is_an_opt_in_boolean_without_drift_for_headless_vms() {
    let mut document: Value = serde_yaml::from_str(include_str!(
        "../../tests/fixtures/validate/valid-full.yaml"
    ))
    .unwrap();
    let validate = |doc: &Value| validate_source(&doc.to_string());
    let original = serde_json::to_value(validate(&document).unwrap()).unwrap();
    let validator = jsonschema::validator_for(&json_schema()).unwrap();
    for enabled in [true, false] {
        document["spec"]["vms"]["web"]["graphics"] = json!(enabled);
        assert!(validator.is_valid(&document));
        let parsed = serde_json::to_value(validate(&document).unwrap()).unwrap();
        if enabled {
            assert_eq!(parsed["spec"]["vms"]["web"]["graphics"], true);
        } else {
            assert_eq!(parsed, original);
        }
    }
    document["spec"]["vms"]["web"]["graphics"] = json!("true");
    assert!(!validator.is_valid(&document));
    assert!(validate(&document).is_err());
}

#[test]
fn vm_disk_alias_matches_the_exported_schema_and_serializes_as_disk() {
    let fixture: Value = serde_yaml::from_str(include_str!(
        "../../tests/fixtures/validate/valid-full.yaml"
    ))
    .unwrap();
    let validator = jsonschema::validator_for(&json_schema()).unwrap();

    for (fields, valid) in [
        (json!({"disk": "4G"}), true),
        (json!({"dataDisk": "4G"}), true),
        (json!({"disk": "4Gi"}), true),
        (json!({"dataDisk": "2Ti"}), true),
        (json!({"dataDisk": "1tB"}), true),
        (json!({"disk": "512M"}), false),
        (json!({"dataDisk": "1PiB"}), false),
        (json!({"disk": "4G", "dataDisk": "4G"}), false),
        (json!({}), false),
        (json!({"dataDisk": "0G"}), false),
        (json!({"dataDisk": 4}), false),
        (json!({"disk": "4G", "extraDisk": "1G"}), false),
    ] {
        let mut document = fixture.clone();
        let vm = document["spec"]["vms"]["router"].as_object_mut().unwrap();
        vm.remove("disk").unwrap();
        vm.extend(fields.as_object().unwrap().clone());
        assert_eq!(validator.is_valid(&document), valid, "{fields}");
        let result = validate_source(&document.to_string());
        assert_eq!(
            result
                .as_ref()
                .is_ok_and(|env| unsupported_settings(env).is_empty()),
            valid,
            "{fields}: {:?}",
            result.as_ref().err()
        );
        if valid {
            let environment = result.unwrap();
            let router = serde_json::to_value(&environment.spec.vms["router"]).unwrap();
            assert_eq!(
                &router["disk"],
                fields.get("disk").unwrap_or(&fields["dataDisk"])
            );
            assert!(router.get("dataDisk").is_none());
        }
    }
}

#[test]
fn journald_units_validate_and_resolve() {
    let path = PathBuf::from(env!("CARGO_MANIFEST_DIR"))
        .join("../../examples/edge-dmz/hypernetwork.config.yaml");
    let environment = validate_path(&path).unwrap();
    let units = journald_units_for_runtime_vm(&environment, "edge-dmz/web");
    assert!(units.iter().any(|unit| unit == "caddy.service"));

    let issues = validate_source(
        r#"
apiVersion: hypernetwork/v1
kind: Environment
metadata: { name: lab }
spec:
  project: lab
  domain: lab.vz.test
  dns:
    enabled: true
    hostResolver: true
    hostListen: 127.0.0.1:15353
    forward: { enabled: true, upstream: system }
  images:
    base: { from: ubuntu-latest, role: base, tag: v1 }
  networks:
    lan: { cidr: 10.0.0.0/24, mode: shared }
  routes: []
  policies: []
  vms:
    web:
      from: base
      disk: 10G
      networks: [{ name: lan, ip: 10.0.0.10 }]
      logs:
        journald: [badname]
"#,
    )
    .unwrap_err();
    assert!(issues.iter().any(|issue| issue.path.contains("journald")));
}

#[test]
fn exported_schema_rejects_missing_required_sections() {
    let schema = json_schema();
    let compiled = jsonschema::validator_for(&schema).unwrap();
    let document = json!({
        "apiVersion": "hypernetwork/v1",
        "kind": "Environment",
        "metadata": { "name": "edge-dmz" },
        "spec": { "project": "edge-dmz" }
    });
    let paths = compiled
        .iter_errors(&document)
        .map(|error| {
            let mut path = pointer_to_json_path(&error.instance_path().to_string());
            if let ValidationErrorKind::Required { property } = error.kind() {
                path.push('.');
                path.push_str(property.as_str().unwrap());
            }
            path
        })
        .collect::<BTreeSet<_>>();
    assert!(paths.contains("$.spec.domain"));
    assert!(paths.contains("$.spec.vms"));
}

#[test]
fn positive_fixture_deserializes_to_typed_config() {
    let environment = validate_source(include_str!(
        "../../tests/fixtures/validate/valid-full.yaml"
    ))
    .unwrap();
    assert_eq!(environment.metadata.name, "edge-dmz");
    assert_eq!(
        environment.spec.images["ubuntu-base"].tag.as_deref(),
        Some("v1")
    );
    assert_eq!(environment.spec.vms["router"].networks.len(), 2);
    assert_eq!(environment.spec.vms["web"].cpus, Some(2));
    assert_eq!(environment.spec.vms["web"].memory.as_deref(), Some("2Gi"));
    assert_eq!(environment.spec.ports.len(), 1);
    assert_eq!(
        environment.spec.vms["web"].ports,
        vec!["8080:80".to_string()]
    );
    assert!(environment.spec.vms["docker"]
        .roles
        .iter()
        .any(|role| role == "docker"));
}

#[test]
fn docker_backend_fixture_validates() {
    let environment = validate_source(include_str!(
        "../../tests/fixtures/validate/valid-docker-backend.yaml"
    ))
    .unwrap();
    assert_eq!(
        environment.spec.networks["containers"].backend,
        NetworkBackend::Docker
    );
    assert!(environment.spec.vms["docker"]
        .roles
        .iter()
        .any(|role| role == "router"));
}

#[test]
fn docker_containers_fixture_validates_with_base() {
    let path = PathBuf::from(env!("CARGO_MANIFEST_DIR"))
        .join("tests/fixtures/validate/valid-docker-containers.yaml");
    let environment = validate_path(&path).unwrap();
    let docker = &environment.spec.vms["docker"];
    assert_eq!(
        docker.compose_files,
        vec![ComposeFile::from("compose.yaml")]
    );
    assert_eq!(
        docker.containers["redis"].image.as_deref(),
        Some("redis:7-alpine")
    );
    assert_eq!(
        docker.containers["redis"].restart.as_deref(),
        Some("unless-stopped")
    );
}

#[test]
fn dns_visible_vm_network_and_container_names_reserve_svc() {
    let source = include_str!("../../tests/fixtures/validate/valid-docker-containers.yaml");
    for changed in [
        source
            .replacen("    lan:", "    svc:", 1)
            .replace("name: lan", "name: svc"),
        source.replacen("    docker:", "    svc:", 1),
        source.replacen("        redis:", "        svc:", 1),
    ] {
        let issues = validate_source(&changed).unwrap_err();
        assert!(issues
            .iter()
            .any(|issue| issue.message.contains("never svc")));
    }
}

#[test]
fn containers_require_docker_role() {
    let issues = validate_source(include_str!(
        "../../tests/fixtures/validate/invalid-containers-no-docker-role.yaml"
    ))
    .unwrap_err();
    assert!(issues
        .iter()
        .any(|issue| { issue.path.contains(".containers") && issue.message.contains("docker") }));
}

#[test]
fn missing_compose_file_is_rejected() {
    let source = r#"
apiVersion: hypernetwork/v1
kind: Environment
metadata: { name: bad }
spec:
  project: bad
  domain: bad.vz.test
  dns: { enabled: true, hostResolver: true, hostListen: "127.0.0.1:15353", forward: { enabled: true, upstream: system } }
  images: { ubuntu-base: { from: ubuntu-latest, role: base, tag: v1 } }
  networks:
    lan: { cidr: 10.90.0.0/24, mode: shared }
  routes: []
  policies: []
  vms:
    docker:
      from: ubuntu-base
      disk: 40G
      networks:
        - { name: lan, ip: 10.90.0.10 }
      roles: [docker]
      composeFiles: [missing-compose.yaml]
"#;
    let dir = PathBuf::from(env!("CARGO_MANIFEST_DIR")).join("tests/fixtures/validate");
    let issues = validate_source_with_base(source, Some(&dir)).unwrap_err();
    assert!(issues.iter().any(|issue| {
        issue.path.contains("composeFiles") && issue.message.contains("not found")
    }));
}

#[test]
fn docker_backend_rejects_missing_router_role() {
    let source = r#"
apiVersion: hypernetwork/v1
kind: Environment
metadata: { name: bad }
spec:
  project: bad
  domain: bad.vz.test
  dns: { enabled: true, hostResolver: true, hostListen: "127.0.0.1:15353", forward: { enabled: true, upstream: system } }
  images: { ubuntu-base: { from: ubuntu-latest, role: base, tag: v1 } }
  networks:
    lan: { cidr: 10.90.0.0/24, mode: shared, natEgress: false }
    containers: { cidr: 10.95.0.0/24, mode: shared, natEgress: false, backend: docker }
  routes: []
  policies: []
  vms:
    docker:
      from: ubuntu-base
      disk: 40G
      networks:
        - { name: lan, ip: 10.90.0.10 }
        - { name: containers, ip: 10.95.0.2 }
      roles: [docker]
"#;
    let issues = validate_source(source).unwrap_err();
    assert!(issues
        .iter()
        .any(|issue| issue.message.contains("docker, router")));
}

#[test]
fn rejects_invalid_image_tag() {
    let source = r#"
apiVersion: hypernetwork/v1
kind: Environment
metadata: { name: bad }
spec:
  project: bad
  domain: bad.vz.test
  dns: { enabled: true, hostResolver: true, hostListen: "127.0.0.1:15353", forward: { enabled: true, upstream: system } }
  images: { ubuntu-base: { from: ubuntu-latest, role: base, tag: "-bad" } }
  networks:
    lan: { cidr: 10.90.0.0/24, mode: shared }
  routes: []
  policies: []
  vms:
    web:
      from: ubuntu-base
      disk: 8G
      networks:
        - { name: lan, ip: 10.90.0.10 }
"#;
    let issues = validate_source(source).unwrap_err();
    assert!(issues.iter().any(|issue| {
        issue.path.contains(".tag")
            && (issue.message.contains("image tag") || issue.message.contains("does not match"))
    }));
}

fn untagged_image_source(alias: &str) -> String {
    format!(
        r#"
apiVersion: hypernetwork/v1
kind: Environment
metadata: {{ name: up }}
spec:
  project: up
  domain: up.vz.test
  dns: {{ enabled: true, hostResolver: true, hostListen: "127.0.0.1:15353", forward: {{ enabled: true, upstream: system }} }}
  images: {{ base: {{ from: {alias}, role: base }} }}
  networks:
    lan: {{ cidr: 10.90.0.0/24, mode: shared }}
  routes: []
  policies: []
  vms:
    web:
      from: base
      disk: 8G
      networks:
        - {{ name: lan, ip: 10.90.0.10 }}
"#
    )
}

#[test]
fn untagged_clone_safe_image_is_an_upstream_base() {
    let environment = validate_source(&untagged_image_source("ubuntu-24.04")).unwrap();
    assert_eq!(environment.spec.images["base"].tag, None);
}

#[test]
fn untagged_image_must_be_clone_safe() {
    let issues = validate_source(&untagged_image_source("arch-latest")).unwrap_err();
    assert!(issues.iter().any(|issue| {
        issue.path.contains(".tag") && issue.message.contains("arch-latest is not clone-safe")
    }));
}

#[test]
fn port_forward_parser_accepts_vm_and_stack_forms() {
    let vm = parse_port_forward("8080:80", Some("web")).unwrap();
    assert_eq!(vm.bind, "127.0.0.1");
    assert_eq!(vm.host_port, 8080);
    assert_eq!(vm.vm, "web");
    assert_eq!(vm.guest_port, 80);

    let bound = parse_port_forward("127.0.0.1:8080:80", Some("web")).unwrap();
    assert_eq!(bound.host_port, 8080);

    let stack = parse_port_forward("5432:db:5432", None).unwrap();
    assert_eq!(stack.vm, "db");
    assert_eq!(stack.guest_port, 5432);

    let full = parse_port_forward("127.0.0.1:2222:router:22", None).unwrap();
    assert_eq!(full.vm, "router");
    assert_eq!(full.host_port, 2222);
}

#[test]
fn rejects_unknown_role_and_port_collision() {
    let source = r#"
apiVersion: hypernetwork/v1
kind: Environment
metadata: { name: edge-dmz }
spec:
  project: edge-dmz
  domain: edge-dmz.vz.test
  dns:
    enabled: true
    hostResolver: true
    hostListen: "127.0.0.1:15353"
    forward: { enabled: true, upstream: system }
  images:
    ubuntu-base: { from: ubuntu-latest, role: base, tag: v1 }
  networks:
    dmz: { cidr: 10.80.0.0/24, mode: shared }
  routes: []
  policies: []
  ports: ["8080:web:80"]
  vms:
    web:
      from: ubuntu-base
      disk: 4G
      networks: [{ name: dmz, ip: 10.80.0.10 }]
      roles: [builder]
      ports: ["8080:80"]
"#;
    let issues = validate_source(source).unwrap_err();
    assert!(issues
        .iter()
        .any(|issue| issue.message.contains("unsupported VM role")));
    assert!(issues
        .iter()
        .any(|issue| issue.message.contains("collides")));
}

#[test]
fn rejects_unknown_volume_and_reserved_tag() {
    let source = r#"
apiVersion: hypernetwork/v1
kind: Environment
metadata: { name: edge-dmz }
spec:
  project: edge-dmz
  domain: edge-dmz.vz.test
  dns:
    enabled: true
    hostResolver: true
    hostListen: "127.0.0.1:15353"
    forward: { enabled: true, upstream: system }
  images:
    ubuntu-base: { from: ubuntu-latest, role: base, tag: v1 }
  networks:
    dmz: { cidr: 10.80.0.0/24, mode: shared }
  routes: []
  policies: []
  volumes:
    vzctl: /tmp
  vms:
    web:
      from: ubuntu-base
      disk: 4G
      networks: [{ name: dmz, ip: 10.80.0.10 }]
      mounts:
        - { source: missing, target: /srv/app }
        - { source: missing, target: /srv/app }
"#;
    let issues = validate_source(source).unwrap_err();
    assert!(issues
        .iter()
        .any(|issue| issue.message.contains("reserved tag")));
    assert!(issues
        .iter()
        .any(|issue| issue.message.contains("unknown volume")));
    assert!(issues
        .iter()
        .any(|issue| issue.message.contains("duplicate mount target")));
}

#[test]
fn policy_via_requires_router_attached_to_networks() {
    let source = r#"
apiVersion: hypernetwork/v1
kind: Environment
metadata: { name: edge-dmz }
spec:
  project: edge-dmz
  domain: edge-dmz.vz.test
  dns: { enabled: true, hostResolver: true, hostListen: "127.0.0.1:15353", forward: { enabled: true, upstream: system } }
  images: { ubuntu-base: { from: ubuntu-latest, role: base, tag: v1 } }
  networks:
    dmz: { cidr: 10.80.0.0/24, mode: shared, natEgress: true }
    lan: { cidr: 10.90.0.0/24, mode: shared, natEgress: false }
  routes: []
  policies:
    - name: lan-to-internet
      network: lan
      via: web
      forward: deny-all
      allow:
        - { to: internet, proto: tcp, ports: [443] }
  vms:
    router:
      from: ubuntu-base
      disk: 4G
      roles: [router]
      networks:
        - { name: dmz, ip: 10.80.0.2 }
        - { name: lan, ip: 10.90.0.2 }
    web:
      from: ubuntu-base
      disk: 4G
      networks: [{ name: dmz, ip: 10.80.0.10 }]
"#;
    let issues = validate_source(source).unwrap_err();
    assert!(issues.iter().any(|issue| {
        issue.path.contains("policies[0].via")
            && issue.message.contains("does not have role router")
    }));
}

#[test]
fn policy_via_pins_valid_router() {
    let source = r#"
apiVersion: hypernetwork/v1
kind: Environment
metadata: { name: edge-dmz }
spec:
  project: edge-dmz
  domain: edge-dmz.vz.test
  dns: { enabled: true, hostResolver: true, hostListen: "127.0.0.1:15353", forward: { enabled: true, upstream: system } }
  images: { ubuntu-base: { from: ubuntu-latest, role: base, tag: v1 } }
  networks:
    dmz: { cidr: 10.80.0.0/24, mode: shared, natEgress: true }
    lan: { cidr: 10.90.0.0/24, mode: shared, natEgress: false }
  routes: []
  policies:
    - name: lan-to-internet
      network: lan
      via: router
      forward: deny-all
      allow:
        - { to: internet, proto: tcp, ports: [443] }
  vms:
    router:
      from: ubuntu-base
      disk: 4G
      roles: [router]
      networks:
        - { name: dmz, ip: 10.80.0.2 }
        - { name: lan, ip: 10.90.0.2 }
"#;
    let environment = validate_source(source).unwrap();
    assert_eq!(environment.spec.policies[0].via.as_deref(), Some("router"));
}

#[test]
fn accepts_volumes_and_mounts_without_path_base() {
    let source = r#"
apiVersion: hypernetwork/v1
kind: Environment
metadata: { name: edge-dmz }
spec:
  project: edge-dmz
  domain: edge-dmz.vz.test
  dns:
    enabled: true
    hostResolver: true
    hostListen: "127.0.0.1:15353"
    forward: { enabled: true, upstream: system }
  images:
    ubuntu-base: { from: ubuntu-latest, role: base, tag: v1 }
  networks:
    dmz: { cidr: 10.80.0.0/24, mode: shared }
  routes: []
  policies: []
  volumes:
    web-src: ../app
  vms:
    web:
      from: ubuntu-base
      disk: 4G
      networks: [{ name: dmz, ip: 10.80.0.10 }]
      mounts:
        - { source: web-src, target: /srv/app }
"#;
    let environment = validate_source(source).unwrap();
    assert_eq!(environment.spec.volumes["web-src"], "../app");
    assert_eq!(environment.spec.vms["web"].mounts.len(), 1);
    assert_eq!(environment.spec.vms["web"].mounts[0].target, "/srv/app");
}

#[test]
fn negative_fixture_reports_referential_paths_and_cycle() {
    let issues = validate_source(include_str!(
        "../../tests/fixtures/validate/invalid-references.yaml"
    ))
    .unwrap_err();
    let paths = issues
        .iter()
        .map(|issue| issue.path.as_str())
        .collect::<BTreeSet<_>>();
    assert!(paths.contains("$.spec.routes[0].via"));
    assert!(paths.contains("$.spec.vms.web.networks[0].ip"));
    assert!(issues
        .iter()
        .any(|issue| issue.message.contains("dependency cycle")));
    assert!(issues
        .iter()
        .any(|issue| issue.message.contains("collides with DHCP")));
}

#[test]
fn observability_probe_rejects_unknown_vm() {
    let source = r#"
apiVersion: hypernetwork/v1
kind: Environment
metadata: { name: lab }
spec:
  project: lab
  domain: lab.vz.test
  dns: { enabled: true, hostResolver: true, hostListen: "127.0.0.1:15353", forward: { enabled: true, upstream: system } }
  images: { ubuntu-base: { from: ubuntu-latest, role: base, tag: v1 } }
  networks: { lan: { cidr: 10.90.0.0/24, mode: shared } }
  routes: []
  policies: []
  observability:
    probes:
      - { name: nats, from: unknown-vm, target: "10.90.0.2:4222", expect: tcp }
  vms:
    web:
      from: ubuntu-base
      disk: 4G
      networks: [{ name: lan, ip: 10.90.0.10 }]
"#;
    let issues = validate_source(source).unwrap_err();
    assert!(issues.iter().any(|issue| {
        issue.path.contains("observability.probes") && issue.message.contains("unknown VM")
    }));
}

const LOOPBACK_DATA_SOURCES: &str =
    include_str!("../../tests/fixtures/validate/valid-data-sources-loopback.yaml");

#[test]
fn observability_loopback_sources_accept_sql_and_nats_via_vm() {
    validate_source(LOOPBACK_DATA_SOURCES).unwrap();
}

#[test]
fn observability_loopback_sources_still_reject_public_hosts() {
    let issues =
        validate_source(&LOOPBACK_DATA_SOURCES.replace("host: 127.0.0.1", "host: 8.8.8.8"))
            .unwrap_err();
    for kind in ["postgres", "mysql", "nats"] {
        assert!(issues.iter().any(|issue| issue.path
            == format!("$.spec.observability.dataSources.{kind}.entries.local.host")));
    }
}

#[test]
fn observability_loopback_sources_require_existing_via_vm() {
    let issues =
        validate_source(&LOOPBACK_DATA_SOURCES.replace("via: web", "via: absent")).unwrap_err();
    for kind in ["postgres", "mysql", "nats"] {
        assert!(issues.iter().any(|issue| issue.path
            == format!("$.spec.observability.dataSources.{kind}.via")
            && issue.message.contains("unknown VM")));
    }
    assert!(validate_source(&LOOPBACK_DATA_SOURCES.replace("        via: web\n", "")).is_err());
}

#[test]
fn observability_data_sources_require_valid_default_and_via() {
    let source = r#"
apiVersion: hypernetwork/v1
kind: Environment
metadata: { name: lab }
spec:
  project: lab
  domain: lab.vz.test
  dns: { enabled: true, hostResolver: true, hostListen: "127.0.0.1:15353", forward: { enabled: true, upstream: system } }
  images: { ubuntu-base: { from: ubuntu-latest, role: base, tag: v1 } }
  networks: { lan: { cidr: 10.90.0.0/24, mode: shared } }
  routes: []
  policies: []
  observability:
    dataSources:
      postgres:
        default: missing
        via: unknown-vm
        entries:
          app:
            host: postgres.core.lab.vz.test
            port: 5432
            database: app
            user: ro
  vms:
    web:
      from: ubuntu-base
      disk: 4G
      networks: [{ name: lan, ip: 10.90.0.10 }]
"#;
    let issues = validate_source(source).unwrap_err();
    assert!(issues
        .iter()
        .any(|issue| { issue.path.contains("dataSources.postgres.default") }));
    assert!(issues.iter().any(|issue| {
        issue.path.contains("dataSources.postgres.via") && issue.message.contains("unknown VM")
    }));
}

#[test]
fn accepts_ingress_oidc_and_certs() {
    let source = r#"
apiVersion: hypernetwork/v1
kind: Environment
metadata: { name: edge-dmz }
spec:
  project: edge-dmz
  domain: edge-dmz.vz.test
  dns:
    enabled: true
    hostResolver: true
    hostListen: "127.0.0.1:15353"
    forward: { enabled: true, upstream: system }
  images:
    ubuntu-base: { from: ubuntu-latest, role: base, tag: v1 }
  networks:
    dmz: { cidr: 10.80.0.0/24, mode: shared }
  routes: []
  policies: []
  certs: { enabled: true, onRotate: reinject }
  ingress:
    enabled: true
    bind: "127.0.0.1"
    hostAliases: true
    routes:
      - { host: web.svc.edge-dmz.vz.test, to: "web:80", requires: [oidc] }
      - { host: auth.svc.edge-dmz.vz.test, to: "oidc:5556" }
  oidc:
    enabled: true
    mode: embedded
    issuer: https://auth.svc.edge-dmz.vz.test
    listen: "127.0.0.1:5556"
    clients: auto
  vms:
    web:
      from: ubuntu-base
      disk: 4G
      networks: [{ name: dmz, ip: 10.80.0.10 }]
      requires: [oidc]
"#;
    let environment = validate_source(source).unwrap();
    assert!(environment.spec.ingress.as_ref().unwrap().enabled);
    assert_eq!(
        environment.spec.oidc.as_ref().unwrap().issuer,
        "https://auth.svc.edge-dmz.vz.test"
    );
}

#[test]
fn rejects_localhost_oidc_issuer_and_unknown_ingress_vm() {
    let source = r#"
apiVersion: hypernetwork/v1
kind: Environment
metadata: { name: edge-dmz }
spec:
  project: edge-dmz
  domain: edge-dmz.vz.test
  dns:
    enabled: true
    hostResolver: true
    hostListen: "127.0.0.1:15353"
    forward: { enabled: true, upstream: system }
  images:
    ubuntu-base: { from: ubuntu-latest, role: base, tag: v1 }
  networks:
    dmz: { cidr: 10.80.0.0/24, mode: shared }
  routes: []
  policies: []
  ingress:
    enabled: true
    routes:
      - { host: web.svc.edge-dmz.vz.test, to: "missing:80" }
      - { host: auth.localhost, to: "oidc:5556" }
  oidc:
    enabled: true
    issuer: https://auth.localhost
    listen: "127.0.0.1:5556"
  vms:
    web:
      from: ubuntu-base
      disk: 4G
      networks: [{ name: dmz, ip: 10.80.0.10 }]
"#;
    let issues = validate_source(source).unwrap_err();
    assert!(issues
        .iter()
        .any(|issue| issue.message.contains("unknown VM")));
    assert!(issues
        .iter()
        .any(|issue| issue.message.contains("*.localhost")));
    assert!(issues
        .iter()
        .any(|issue| issue.message.contains("never use *.localhost")));
}

#[test]
fn ingress_hosts_must_be_strict_svc_names() {
    let template = r#"
apiVersion: hypernetwork/v1
kind: Environment
metadata: { name: edge-dmz }
spec:
  project: edge-dmz
  domain: edge-dmz.vz.test
  dns:
    enabled: true
    hostResolver: true
    hostListen: "127.0.0.1:15353"
    forward: { enabled: true, upstream: system }
  images:
    ubuntu-base: { from: ubuntu-latest, role: base, tag: v1 }
  networks:
    dmz: { cidr: 10.80.0.0/24, mode: shared }
  routes: []
  policies: []
  ingress:
    enabled: true
    routes:
      - { host: HOST, to: "web:80" }
  vms:
    web:
      from: ubuntu-base
      disk: 4G
      networks: [{ name: dmz, ip: 10.80.0.10 }]
"#;
    let ok = template.replace("HOST", "web.svc.edge-dmz.vz.test");
    assert!(validate_source(&ok).is_ok());
    for bad in [
        "\"web.svc.edge-dmz.vz.test {\\n\\tadmin localhost:2019\\n}\"",
        "\"../../../../tmp/x.svc.edge-dmz.vz.test\"",
        "\"web.svc.edge-dmz.vz.test/../../x\"",
        "Web.svc.edge-dmz.vz.test",
        "web.example.com",
        "svc.edge-dmz.vz.test",
        "\"*.svc.edge-dmz.vz.test\"",
        "web.svc.other.vz.test",
        "-web.svc.edge-dmz.vz.test",
    ] {
        let source = template.replace("HOST", bad);
        let issues = validate_source(&source).unwrap_err();
        assert!(
            issues.iter().any(|issue| issue.path.ends_with(".host")
                && issue.message.contains("ingress route host")),
            "{bad}: {issues:?}"
        );
    }
    assert!(validate_ingress_host("web.svc.x.example.com", "x.example.com").is_err());
}

#[test]
fn accepts_partial_oidc_uplink_override() {
    let source = r#"
apiVersion: hypernetwork/v1
kind: Environment
metadata: { name: edge-dmz }
spec:
  project: edge-dmz
  domain: edge-dmz.vz.test
  dns:
    enabled: true
    hostResolver: true
    hostListen: "127.0.0.1:15353"
    forward: { enabled: true, upstream: system }
  images:
    ubuntu-base: { from: ubuntu-latest, role: base, tag: v1 }
  networks:
    dmz: { cidr: 10.80.0.0/24, mode: shared }
  routes: []
  policies: []
  certs: { enabled: true, onRotate: reinject }
  ingress:
    enabled: true
    bind: "127.0.0.1"
    hostAliases: true
    routes:
      - { host: web.svc.edge-dmz.vz.test, to: "web:80", requires: [oidc] }
      - { host: auth.svc.edge-dmz.vz.test, to: "oidc:5556" }
  oidc:
    enabled: true
    mode: embedded
    issuer: https://auth.svc.edge-dmz.vz.test
    listen: "127.0.0.1:5556"
    clients: auto
    uplink:
      type: oidc
      clientID: edge-dmz-dex
      clientSecretFile: host
  vms:
    web:
      from: ubuntu-base
      disk: 4G
      networks: [{ name: dmz, ip: 10.80.0.10 }]
      requires: [oidc]
"#;
    let environment = validate_source(source).unwrap();
    let uplink = environment
        .spec
        .oidc
        .as_ref()
        .unwrap()
        .uplink
        .as_ref()
        .unwrap();
    assert_eq!(uplink.client_id.as_deref(), Some("edge-dmz-dex"));
    assert_eq!(uplink.client_secret_file.as_deref(), Some("host"));
    assert!(uplink.issuer.is_none());
}

#[test]
fn rejects_oidc_uplink_http_issuer() {
    let source = r#"
apiVersion: hypernetwork/v1
kind: Environment
metadata: { name: edge-dmz }
spec:
  project: edge-dmz
  domain: edge-dmz.vz.test
  dns:
    enabled: true
    hostResolver: true
    hostListen: "127.0.0.1:15353"
    forward: { enabled: true, upstream: system }
  images:
    ubuntu-base: { from: ubuntu-latest, role: base, tag: v1 }
  networks:
    dmz: { cidr: 10.80.0.0/24, mode: shared }
  routes: []
  policies: []
  ingress:
    enabled: true
    routes:
      - { host: auth.svc.edge-dmz.vz.test, to: "oidc:5556" }
  oidc:
    enabled: true
    issuer: https://auth.svc.edge-dmz.vz.test
    listen: "127.0.0.1:5556"
    uplink:
      type: oidc
      issuer: http://login.example.com
      clientID: vzctl-dex
  vms:
    web:
      from: ubuntu-base
      disk: 4G
      networks: [{ name: dmz, ip: 10.80.0.10 }]
"#;
    let issues = validate_source(source).unwrap_err();
    assert!(issues.iter().any(|issue| issue
        .message
        .contains("oidc.uplink.issuer must be an https://")));
}

#[test]
fn rejects_inline_oidc_client_secret() {
    let source = r#"
apiVersion: hypernetwork/v1
kind: Environment
metadata: { name: edge-dmz }
spec:
  project: edge-dmz
  domain: edge-dmz.vz.test
  dns:
    enabled: true
    hostResolver: true
    hostListen: "127.0.0.1:15353"
    forward: { enabled: true, upstream: system }
  images:
    ubuntu-base: { from: ubuntu-latest, role: base, tag: v1 }
  networks:
    dmz: { cidr: 10.80.0.0/24, mode: shared }
  routes: []
  policies: []
  oidc:
    enabled: true
    issuer: https://auth.svc.edge-dmz.vz.test
    listen: "127.0.0.1:5556"
    uplink:
      type: oidc
      issuer: https://login.example.com
      clientID: vzctl-dex
      clientSecret: inline-not-allowed
  vms:
    web:
      from: ubuntu-base
      disk: 4G
      networks: [{ name: dmz, ip: 10.80.0.10 }]
"#;
    let issues = validate_source(source).unwrap_err();
    assert!(issues.iter().any(|issue| {
        issue.message.contains("clientSecret")
            || issue.message.contains("unknown field")
            || issue.kind == "schema"
    }));
}

#[test]
fn accepts_oidc_simple_with_users_and_custom_claims() {
    let source = r#"
apiVersion: hypernetwork/v1
kind: Environment
metadata: { name: edge-dmz }
spec:
  project: edge-dmz
  domain: edge-dmz.vz.test
  dns:
    enabled: true
    hostResolver: true
    hostListen: "127.0.0.1:15353"
    forward: { enabled: true, upstream: system }
  images:
    ubuntu-base: { from: ubuntu-latest, role: base, tag: v1 }
  networks:
    dmz: { cidr: 10.80.0.0/24, mode: shared }
  routes: []
  policies: []
  certs: { enabled: true, onRotate: reinject }
  ingress:
    enabled: true
    bind: "127.0.0.1"
    hostAliases: true
    routes:
      - { host: web.svc.edge-dmz.vz.test, to: "web:80", requires: [oidc] }
      - { host: auth.svc.edge-dmz.vz.test, to: "oidc:5556" }
  oidc:
    enabled: true
    mode: oidc-simple
    issuer: https://auth.svc.edge-dmz.vz.test
    listen: "127.0.0.1:5556"
    clients: auto
    users:
      - username: alice
        email: alice@dev.local
        role: admin
        teams: [platform]
      - username: bob
        email: bob@dev.local
  vms:
    web:
      from: ubuntu-base
      disk: 4G
      networks: [{ name: dmz, ip: 10.80.0.10 }]
      requires: [oidc]
"#;
    let environment = validate_source(source).unwrap();
    let oidc = environment.spec.oidc.as_ref().unwrap();
    assert_eq!(oidc.mode, OidcMode::OidcSimple);
    assert_eq!(oidc.users.len(), 2);
    assert_eq!(oidc.users[0].username, "alice");
    assert_eq!(
        oidc.users[0].claims.get("role").and_then(|v| v.as_str()),
        Some("admin")
    );
}

#[test]
fn rejects_oidc_simple_without_users_or_with_uplink() {
    let source = r#"
apiVersion: hypernetwork/v1
kind: Environment
metadata: { name: edge-dmz }
spec:
  project: edge-dmz
  domain: edge-dmz.vz.test
  dns:
    enabled: true
    hostResolver: true
    hostListen: "127.0.0.1:15353"
    forward: { enabled: true, upstream: system }
  images:
    ubuntu-base: { from: ubuntu-latest, role: base, tag: v1 }
  networks:
    dmz: { cidr: 10.80.0.0/24, mode: shared }
  routes: []
  policies: []
  certs: { enabled: true, onRotate: reinject }
  ingress:
    enabled: true
    bind: "127.0.0.1"
    routes:
      - { host: auth.svc.edge-dmz.vz.test, to: "oidc:5556" }
  oidc:
    enabled: true
    mode: oidc-simple
    issuer: https://auth.svc.edge-dmz.vz.test
    listen: "127.0.0.1:5556"
    clients: auto
    uplink:
      type: oidc
      issuer: https://login.example
      clientID: x
      clientSecretFile: host
  vms:
    web:
      from: ubuntu-base
      disk: 4G
      networks: [{ name: dmz, ip: 10.80.0.10 }]
"#;
    let issues = validate_source(source).unwrap_err();
    assert!(issues
        .iter()
        .any(|issue| issue.message.contains("users must list")));
    assert!(issues
        .iter()
        .any(|issue| issue.message.contains("uplink is not allowed")));
}

#[test]
fn rejects_users_on_embedded_oidc() {
    let source = r#"
apiVersion: hypernetwork/v1
kind: Environment
metadata: { name: edge-dmz }
spec:
  project: edge-dmz
  domain: edge-dmz.vz.test
  dns:
    enabled: true
    hostResolver: true
    hostListen: "127.0.0.1:15353"
    forward: { enabled: true, upstream: system }
  images:
    ubuntu-base: { from: ubuntu-latest, role: base, tag: v1 }
  networks:
    dmz: { cidr: 10.80.0.0/24, mode: shared }
  routes: []
  policies: []
  certs: { enabled: true, onRotate: reinject }
  ingress:
    enabled: true
    bind: "127.0.0.1"
    routes:
      - { host: auth.svc.edge-dmz.vz.test, to: "oidc:5556" }
  oidc:
    enabled: true
    mode: embedded
    issuer: https://auth.svc.edge-dmz.vz.test
    listen: "127.0.0.1:5556"
    clients: auto
    users:
      - username: alice
        email: alice@dev.local
  vms:
    web:
      from: ubuntu-base
      disk: 4G
      networks: [{ name: dmz, ip: 10.80.0.10 }]
"#;
    let issues = validate_source(source).unwrap_err();
    assert!(issues
        .iter()
        .any(|issue| issue.message.contains("only valid with mode: oidc-simple")));
}

#[test]
fn json_pointer_is_rendered_as_readable_json_path() {
    assert_eq!(
        pointer_to_json_path("/spec/vms/web/networks/0/ip"),
        "$.spec.vms.web.networks[0].ip"
    );
    assert_eq!(
        pointer_to_json_path("/spec/vms/weird.name/from"),
        "$.spec.vms[\"weird.name\"].from"
    );
}

#[test]
fn resilience_defaults_safe_and_validates_probe_url() {
    let source = include_str!("../../tests/fixtures/validate/valid-full.yaml");
    let environment = validate_source(source).unwrap();
    assert!(environment.spec.resilience.network.egress_probe.enabled);
    assert_eq!(
        environment.spec.resilience.network.egress_probe.url,
        "https://captive.apple.com/"
    );
    assert!(
        !environment
            .spec
            .resilience
            .network
            .restart_vms_on_stuck_egress
    );

    let invalid = source.replacen(
            "\n  vms:",
            "\n  resilience:\n    network:\n      egressProbe:\n        enabled: true\n        url: https://user:secret@example.com/\n      restartVMsOnStuckEgress: false\n  vms:",
            1,
        );
    let issues = validate_source(&invalid).unwrap_err();
    assert!(issues
        .iter()
        .any(|issue| issue.path.contains("resilience.network.egressProbe.url")));
}

#[test]
fn project_default_is_reserved_for_the_default_docker_vm() {
    let environment = scaffold_environment("default", "10.80.0.0/24").unwrap();
    let issues = validate_source(&serialize_environment_yaml(&environment)).unwrap_err();
    assert!(issues
        .iter()
        .any(|issue| issue.path == "$.spec.project" && issue.message.contains("reserved")));
}

#[test]
fn scaffold_environment_matches_ui_defaults() {
    let environment = scaffold_environment("My Lab", "10.80.0.0/24").unwrap();
    assert_eq!(environment.metadata.name, "my-lab");
    assert_eq!(environment.spec.project, "my-lab");
    assert_eq!(environment.spec.domain, "my-lab.vz.test");
    assert_eq!(environment.spec.networks["lan"].cidr, "10.80.0.0/24");
    assert!(environment.spec.images.contains_key("ubuntu-base"));
    assert!(environment.spec.vms.is_empty());
    validate_source(&serialize_environment_yaml(&environment)).unwrap();
}

#[test]
fn resolve_image_key_accepts_config_key_or_pull_alias() {
    let environment = scaffold_environment("lab", "10.80.0.0/24").unwrap();
    assert_eq!(
        resolve_image_key(&environment, "ubuntu-base").unwrap(),
        "ubuntu-base"
    );
    assert_eq!(
        resolve_image_key(&environment, "ubuntu-latest").unwrap(),
        "ubuntu-base"
    );
    assert!(resolve_image_key(&environment, "missing").is_err());
}

#[test]
fn next_free_ip_skips_used_addresses() {
    let mut environment = scaffold_environment("lab", "10.80.0.0/24").unwrap();
    add_vm(
        &mut environment,
        "web",
        &AddVmOptions {
            from_image: "ubuntu-base".to_string(),
            network: Some("lan".to_string()),
            ip: Some("10.80.0.10".to_string()),
            disk: "4G".to_string(),
            cpus: None,
            memory: None,
            graphics: false,
            roles: Vec::new(),
            cloud_init: None,
            host: None,
        },
    )
    .unwrap();
    assert_eq!(next_free_ip(&environment, "lan").unwrap(), "10.80.0.11");
}

#[test]
fn guest_allocation_uses_the_real_subnet_bounds() {
    let mut environment = validate_source(include_str!(
        "../../tests/fixtures/validate/valid-full.yaml"
    ))
    .unwrap();
    let mut vm = environment.spec.vms["web"].clone();
    environment.spec.vms.clear();
    for offset in 10..=252 {
        vm.networks[0].ip = format!("10.80.0.{offset}");
        environment
            .spec
            .vms
            .insert(format!("vm{offset}"), vm.clone());
    }
    let cidr = |environment: &mut Environment, value: &str| {
        environment.spec.networks.get_mut("dmz").unwrap().cidr = value.to_string();
    };
    assert!(next_free_ip(&environment, "dmz").is_err());
    cidr(&mut environment, "10.80.0.0/23");
    assert_eq!(next_free_ip(&environment, "dmz").unwrap(), "10.80.0.253");
    vm.networks[0].ip = "10.80.0.253".to_string();
    environment.spec.vms.insert("vm253".to_string(), vm);
    assert_eq!(next_free_ip(&environment, "dmz").unwrap(), "10.80.0.254");
    environment.spec.vms.clear();
    cidr(&mut environment, "10.80.0.0/29");
    assert!(next_free_ip(&environment, "dmz")
        .unwrap_err()
        .contains("no free IP"));
}

#[test]
fn serialize_round_trips_through_validator() {
    let environment = scaffold_environment("lab", "10.80.0.0/24").unwrap();
    let yaml = serialize_environment_yaml(&environment);
    assert!(yaml.contains("apiVersion: hypernetwork/v1"));
    // Serde defaults are not spelled out (#87 F49 minimal output).
    assert!(!yaml.contains("null"));
    assert!(!yaml.contains("serviceClaims"));
    validate_source(&yaml).unwrap();
}

#[test]
fn host_mode_is_readable_but_neither_supported_nor_exported() {
    let source = include_str!("../../tests/fixtures/validate/valid-full.yaml").replacen(
        "mode: shared",
        "mode: host",
        1,
    );
    let environment = validate_source(&source).unwrap();
    let issues = unsupported_settings(&environment);
    assert_eq!(issues.len(), 1);
    assert_eq!(issues[0].path, "$.spec.networks.dmz.mode");
    let document: Value = serde_yaml::from_str(&source).unwrap();
    let schema = json_schema();
    assert!(!jsonschema::validator_for(&schema)
        .unwrap()
        .is_valid(&document));
}
