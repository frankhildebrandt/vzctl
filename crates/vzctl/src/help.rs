use std::process::ExitCode;

use crate::exit::EXIT_USAGE;

/// True when `token` is a help request (`help`, `-h`, `--help`).
pub(crate) fn is_help(token: &str) -> bool {
    matches!(token, "help" | "-h" | "--help")
}

/// True when the first remaining argument asks for help.
pub(crate) fn first_is_help(args: &[String]) -> bool {
    args.first().map(String::as_str).is_some_and(is_help)
}

/// Print topic help to stdout when the first arg is a help token.
pub(crate) fn handled(args: &[String], topic: &str) -> bool {
    if first_is_help(args) {
        print_topic(topic);
        true
    } else {
        false
    }
}

/// Run `run` unless the remaining args are a help request.
pub(crate) fn with_help(
    topic: &str,
    args: impl Iterator<Item = String>,
    run: impl FnOnce(std::vec::IntoIter<String>) -> ExitCode,
) -> ExitCode {
    let rest: Vec<_> = args.collect();
    if handled(&rest, topic) {
        ExitCode::SUCCESS
    } else {
        run(rest.into_iter())
    }
}

/// `vzctl help [topic]`.
pub(crate) fn command(mut args: impl Iterator<Item = String>) -> ExitCode {
    match args.next().as_deref() {
        None | Some("help") | Some("-h") | Some("--help") => {
            print_root();
            ExitCode::SUCCESS
        }
        Some(topic) => {
            if print_topic(topic) {
                ExitCode::SUCCESS
            } else {
                eprintln!("unknown help topic: {topic}");
                eprintln!("see: vzctl help");
                ExitCode::from(EXIT_USAGE)
            }
        }
    }
}

/// Print help for a command name or `exit-codes`. Returns false if unknown.
pub(crate) fn print_topic(topic: &str) -> bool {
    match topic {
        "exit-codes" | "--exit-codes" => print_exit_codes(),
        "stack" | "status" => print_stack(),
        "validate" => print_validate(),
        "plan" => print_reconcile("plan"),
        "diff" => print_reconcile("diff"),
        "up" => print_reconcile("up"),
        "apply" => print_reconcile("apply"),
        "down" => print_reconcile("down"),
        "adopt" => print_reconcile("adopt"),
        "image" => print_image(),
        "storage" => print_storage(),
        "cluster" => print_cluster(),
        "vm" => print_vm(),
        "ps" => print_ps(),
        "net" => print_net(),
        "route" => print_route(),
        "dns" => print_dns(),
        "debug" => print_debug(),
        "docker" => print_docker(),
        "port" => print_port(),
        "doctor" => print_doctor(),
        "diagnose" => print_diagnose(),
        "kubernetes" => print_kubernetes(),
        "controller" => print_controller(),
        "version" => print_version(),
        "services" => print_services(),
        "certs" => print_certs(),
        "oidc" => print_oidc(),
        "events" => print_events(),
        "skill" => print_skill(),
        "mcp" => print_mcp(),
        _ => return false,
    }
    true
}

fn print_root() {
    println!(
        "\
vzctl — Environments-as-Code for macOS Virtualization (Alpha)

Usage:
  vzctl <command> [options]
  vzctl <command> help
  vzctl help [command]
  vzctl help exit-codes
  vzctl --version

Commands:
  stack            Scaffold/mutate hypernetwork.config.yaml
  validate         Schema + semantics (offline)
  plan, diff       Desired vs actual (no mutate)
  up, apply        Create / reconcile
  down, adopt      Stop / report stale helper locks
  image            Pull, bake, seal ARM64 base images
  storage          Keep VMs on an external APFS volume and move them
  cluster          Name this Mac for stacks shared by several Macs
  vm, ps           VM lifecycle and host process list
  net, route       Networks and guest forwarding
  dns, docker, port, debug
  doctor, diagnose, version, services, certs, oidc, events, status
  mcp              MCP server access tokens and endpoint
  kubernetes       Pinned K3s clusters and manifest reconciliation
  controller       Service claims, bindings and reconciliation
  skill            Print or install the agent skills

Most commands accept --format human|json.
Run `vzctl <command> help` for flags. Exit codes: `vzctl help exit-codes`."
    );
}

fn print_exit_codes() {
    println!(
        "\
vzctl exit codes

  0   success (warnings allowed)
  1   stack status degraded
  2   usage, or stack status critical
  3   invalid input or validation
  5   incomplete apply journal
  6   apply lease held
  10  supervisor socket or health is bad
  11  macOS 26 baseline is not met
  12  command backend unavailable or not implemented
  13  image customization failed
  14  image seal invariant failed
  15  image seal state/marker failed
  16  VM root disk preparation failed
  17  network operation failed
  18  route or guest-agent operation failed
  19  resolver operation failed
  20  DNS query failed or returned a non-zero rcode
  21  image download/metadata network failure
  22  image checksum mismatch or invalid checksum metadata
  23  image architecture unsupported
  24  reconciler or VM lifecycle operation failed
  25  host service lifecycle failed
  26  debug data source exec or prerequisites failed
  27  external volume missing or unusable, or storage move failed
  124 stack wait timed out
  130 stack wait interrupted by Ctrl-C

stdout is data; stderr is diagnostics. JSON uses apiVersion vzctl.dev/v1
(except vm.create: vzctl.dev/v2). WARN stays exit 0 unless documented as hard-fail."
    );
}

fn print_stack() {
    println!(
        "\
vzctl stack — write hypernetwork.config.yaml (source of truth)

  init [DIR] --name <project> [--cidr CIDR] [--force] [--no-register] [-C path]
  fork [-C path] --name <project> --output DIR [--dry-run] [--volume NAME=PATH]…
  status [-C dir] [--format human|json] [--verbose]
  watch [-C dir] [--filter glob] [--interval sec]
  wait [-C dir] (--probe NAME | --claim NAME)... [--timeout sec] [--format human|json]
  sources status|fetch|pull [name…] [-C path]
  sources branches|reset <name> [-C path]
  sources switch <name> (--branch <ref> | --return) [-C path]
  lock [-C <directory|config>] [--check] [--format human|json]
  logs [-C path] [--tail N] [--format human|json]
  vm add <name> [-C path] [--from image-key|pull-alias] [--network net] [--ip addr]
       [--disk SIZE] [--cpus N] [--memory SIZE] [--graphics] [--role router|docker] [--cloud-init path]
       [--host mac]
  vm remove <name> [-C path]
  vm config [-C path] --format json
  vm edit <project/vm> [-C path] --format json  (edit JSON on stdin)
  net add <name> --cidr CIDR [-C path] [--mode shared] [--backend vmnet|docker]
       [--nat-egress|--no-nat-egress]
  net remove <name> [-C path]
  volume add <name> <path> [-C path]
  volume remove <name> [-C path]
  mount add <vm> --source <volume> --target <path> [--read-only] [-C path]
  mount remove <vm> --target <path> [-C path]
  container add <vm> <name> (--image IMG | --build CTX [--dockerfile F] [--build-arg K=V]
       [--target T]) [-p SPEC] [-e K=V] [-v SPEC] [--restart POLICY] [-C path]
  container remove <vm> <name> [-C path]
  compose add <vm> <file> [--profile P] [--env-file F] [--build missing|always|never] [-C path]
  compose remove <vm> <file> [-C path]

Mutations validate then write atomically. Default directory is `.`.
`init --no-register` skips registration with the supervisor.

Fork a parallel stack (no registration, apply, VM start or file copies):
  vzctl stack fork -C ./lab --name feature-x --output ../feature-x --dry-run
  vzctl stack fork -C ./lab --name feature-x --output ../feature-x
  vzctl validate -C ../feature-x
Prepare relative inputs in the target checkout. For shared writable volumes,
repeat --volume NAME=PATH with separate existing target directories.
Preview writes nothing. Creation never replaces an existing configuration.

`container`/`compose` need a VM with the docker role; repeat -p/-e/-v/--build-arg,
--profile and --env-file. `vzctl apply` builds, (re)creates and removes them.
`status` aggregates VM/agent/DNS/route health (exit 0 ok, 1 degraded, 2 critical).
`watch` emits NDJSON from status ticks plus event-like probe codes.
`wait` checks all selected YAML probes and service claims together without starting VMs.
Repeat --probe and --claim as needed. The total timeout defaults to 120 seconds.
Exit 0 ready, 3 invalid selection, 10 supervisor unavailable, 124 timeout, 130 Ctrl-C.
`sources` reports Git sources (spec.sources); `pull` only fast-forwards clean,
non-diverged checkouts and never resets or forces.
`lock` writes Git commit IDs and local base image digests to hypernetwork.lock.json.
`lock --check` only verifies them (exit 3 on drift). URL sources use git ls-remote.
Use `plan --locked` and `apply --locked` to require matching pins before changes.
`logs` merges the last N messages across VMs, guest services and containers.
`--format human|json` is accepted except on `watch`, which always emits NDJSON."
    );
}

fn print_validate() {
    println!(
        "\
vzctl validate — schema + referential checks (offline)

  vzctl validate [-C <directory|config>] [--format human|json]
  vzctl validate --schema

`-C` is a stack directory or the YAML file. `--schema` prints JSON Schema
Draft 7 to stdout and cannot be combined with `-C` or `--format`."
    );
}

fn print_reconcile(mode: &str) {
    let extra = match mode {
        "plan" => " [--locked]",
        "up" => " [--force] [--progress plain|ui|off]",
        "apply" => " [--locked] [--force] [--resume|--abort [--reason <text>]] [--journal-id <id>] [--progress plain|ui|off]",
        "down" => " [--purge [--dry-run | --plan-id <sha256>]] [--progress plain|ui|off]",
        _ => "",
    };
    let notes = match mode {
        "plan" | "diff" => {
            "Read-only compare of desired YAML vs supervisor state. Needs a running supervisor."
        }
        "up" => {
            "Create missing resources and start stopped VMs. Does not delete. `--force` skips confirmations."
        }
        "apply" => {
            "Reconcile drift. Breaking VM/net recreate needs confirm or `--force`.\nIncomplete journal: `--resume` (config unchanged, see `plan`) or `--abort` (exit 5). Lease held: exit 6.\nWith `--resume` or `--abort`, `--journal-id <id>` requires the journal from `plan` (exit 5 if changed or closed).\nStep timeout (exit 24): `VZCTL_STEP_TIMEOUT[_<STEP>]=<seconds>`, 0 disables."
        }
        "down" => {
            "Graceful stop in reverse dependsOn order. Preview with `--purge --dry-run`. `--purge --plan-id <sha256>` rechecks the plan, hard-stops helpers and deletes managed resources."
        }
        "adopt" => "Report-only stale helper locks. No lease, journal, or mutate.",
        _ => "",
    };
    println!(
        "\
vzctl {mode} — stack reconcile

  vzctl {mode} [-C <directory|config>]{extra} [--format human|json]

{notes}"
    );
    if matches!(mode, "plan" | "apply") {
        println!("`--locked` verifies hypernetwork.lock.json from `vzctl stack lock` before contacting the supervisor.\nGit or image drift fails with exit 3. No fetch, image pull, bake or seal.");
    }
}

fn print_image() {
    println!(
        "\
vzctl image — ARM64 cloud/server disks (not installer ISOs)

  list [--format human|json]
  pull <alias> [--signature auto|require|off] [--expect-digest sha256:<hex>] [--format human|json]
  bake <alias> --tag <tag> [--format human|json]
  seal <name|path> --tag <tag> [--format human|json]
  rebake <alias> --tag <tag> [--format human|json]  (force bake + seal)

Aliases include ubuntu-latest, ubuntu-26.04, ubuntu-24.04, ubuntu-22.04,
ubuntu-20.04, debian-latest, debian-13, debian-13-raw, debian-12, debian-11, alpine-latest,
fedora-latest, rocky-latest, alma-latest, arch-latest, opensuse-latest,
coreos-latest, flatcar-latest, photon-latest, opensuse-microos-latest,
talos-latest.

For clone_safe aliases, omit `spec.images.*.tag` to clone the pulled image directly.
For tagged images: pull → bake --tag → seal --tag. Apply reuses sealed tags."
    );
}

fn print_storage() {
    println!(
        "\
vzctl storage — keep VM disks on an external APFS volume

  status [--format human|json]
  default <volume|internal> [--migrate] [--format human|json]
  move <stack> --to <volume|internal|default> [--format human|json]

<volume> is a name, mount point or UUID. `default` sets where new VMs go;
`--migrate` also moves the image library and every stack without its own choice.
`move` gives one stack (or standalone VM) its own location and moves it there.
Running VMs are shut down for the move and started again afterwards.
Base images are copied along, so disks stay linked clones on the new volume.
Without the volume its VMs are listed but cannot start (exit 27)."
    );
}

fn print_cluster() {
    println!(
        "\
vzctl cluster — share one stack config between several Macs

  init --name <name> [--force] [--format human|json]
  status [--format human|json]

`init` names this Mac. A stack lists its Macs in `spec.hosts` and each VM names
one in `host`; every Mac applies the same config and manages only its own VMs.
If a VM's `host` changes, its old Mac stops it and keeps the disk; the new Mac
creates it with an empty one. Nothing is copied. `vzctl vm delete` removes the
kept disk. Networks do not connect the Macs yet."
    );
}

pub(crate) fn print_stack_logs() {
    println!(
        "\
vzctl stack logs — recent messages from the local VMs of one stack

  vzctl stack logs [-C DIR|FILE] [--tail N] [--format human|json]

Merge serial, journald, iwatch and stack container logs. The last N messages
across all sources are printed oldest first (default 200, range 1..1000).
Undated messages sort first. Original times and suspected clock skew are shown.
Each read has a 3s deadline. Stopped VMs stay off. Docker uses --no-start.
Container logs use the project's SSH key and known_hosts directly. No Docker
context or SSH files are changed. Missing or untrusted keys fail that source.
Partial results include source failures. Exit 26 if all reads fail."
    );
}

fn print_vm() {
    println!(
        "\
vzctl vm — imperative VM lifecycle (prefer YAML + apply for stacks)

  create <id> --from <image> --disk <GiB> [--cpus N] [--memory SIZE] [--graphics]
       [--network name] [--role router|docker] [--cloud-init PATH]
       [--project P] [--root-password-file PATH|--root-password-stdin] [--mount tag=…,source=…,target=…[,ro]]
  list [--format human|json]
  start|stop|restart|delete|inspect <id>
  display <id>                               (open or focus the running VM's window)
  stop <id> [--wait true|false]
  delete <id> [--force]
  modify <id> [--cpus N] [--memory SIZE] [--graphics on|off]  (restart needed)
  logs <id> [-f|--follow] [--tail N] [--source NAME] [--list-sources]
       [--q QUERY] [--min-level L] [--group-field F] [--group-value V]
       [--filter k=v]... [--restart [--wait-service SECONDS]]
  exec <id> [-it] [--cwd PATH] [--env K=V]... [--timeout-ms N] -- <cmd> [args...]
  transfer <id> <src> <dst>                  (max 256 KiB)
  attach <id>                                (detach: Ctrl-P Ctrl-Q)
  services <id> [--type service|timer|socket] [--all]
           [status <unit>|start|stop|restart <unit>]
  ps <id>
  probe <id> --target HOST:PORT [--via dns|ip|both] [--timeout-ms N]
  health <id>
  stats <id>
  mount|unmount|mounts ...
  agent upgrade <id>|--all

Stack runtime IDs are {{project}}/{{vm}}. `--format human|json` where noted.
Interactive exec needs -it together (capability exec_tty)."
    );
}

fn print_ps() {
    println!(
        "\
vzctl ps — host-side VM process overview

  vzctl ps [--format human|json]

Guest process list is `vzctl vm ps <id>`."
    );
}

fn print_net() {
    println!(
        "\
vzctl net — host networks and VM attachments

  create <name> --cidr CIDR [--mode shared] [--nat-egress true|false]
       [--label key=value] [--project P] [--stack S]
  attach <vm> --network <name> --ip <address>
       [--label key=value] [--project P] [--stack S]
  list [--format human|json]
  detach <vm> --network <name-or-id> [--project P]
  delete <name-or-id> [--project P]
  default show
  default set <name> --cidr CIDR

`--mode` is shared in v0.1 (bridged unsupported). Most commands accept
`--format human|json`. Prefer `spec.networks` in YAML + apply for stacks."
    );
}

fn print_route() {
    println!(
        "\
vzctl route — guest nftables forward policy

  apply|plan [--config <path>] [--router <vm-id>] [--format human|json]
  status [--router <vm-id>] [--format human|json]

Reads spec.policies from the environment file (default ./hypernetwork.config.yaml).
plan/apply requires spec.project in that file or an explicit --router.
A short router name is scoped to the config project; cross-project routers are rejected.
status without --router reads all projects.
`plan` does not mutate the guest. `via` is required when several routers match."
    );
}

fn print_debug() {
    println!(
        "\
vzctl debug — read-only observability queries via configured via-VMs

  sources list [-C dir] [--type postgres|mysql|nats] [--format human|json]
  doctor [-C dir] [--format human|json]
  postgres query [-C dir] [--source NAME] [--max-rows N] [--timeout 30s] -- SQL
  mysql query [-C dir] [--source NAME] [--max-rows N] [--timeout 30s] -- SQL
  nats streams [-C dir] [--source NAME] [--format human|json]
  nats sub [-C dir] [--source NAME] --subject SUBJ [--count N] [--timeout 30s]
  nats kv get [-C dir] [--source NAME] --bucket B --key K
  nats kv watch [-C dir] [--source NAME] --bucket B [--key K] [--timeout 30s]

Sources are declared under observability.dataSources in hypernetwork.config.yaml.
Secrets use passwordFile/tokenFile/credsFile (never inline). Queries run in the
via VM using psql, mysql, or nats CLI."
    );
}

fn print_dns() {
    println!(
        "\
vzctl dns — Hypervisor DNS and macOS resolver

  status [--format human|json]
  query <name> [--type A|AAAA|PTR] [--server IP:port] [--format human|json]
  install-resolver [--project P] [--config <path>] [--cidr <IPv4/len>]... [--format human|json]
  uninstall-resolver [--project P] [--config <path>] [--format human|json]
  install-bind-helper [--allow-uid <uid>]|uninstall-bind-helper [--format human|json]

Guest nameserver is bridge .254:53 (needs bind-helper). Host resolver is
127.0.0.1:15353. `status` reports host_resolver, bridge_dns, and upstream
separately. Resolver/bind-helper writes need privileges."
    );
}

fn print_docker() {
    println!(
        "\
vzctl docker — Docker via SSH context vzctl-{{project}} (not TCP 2375)

  vzctl docker [--project P] [--format human|json] ps [--all]
  vzctl docker [--project P] [--format human|json] inspect <id>
  vzctl docker [--project P] [--format human|json] start|stop|restart <id>
  vzctl docker [--project P] [--format human|json] run --image <img> [--name N]
       [-e K=V]... [-p host:guest]... [-- <cmd>...]
  vzctl docker [--project P] [--] <docker-args...>
  vzctl docker default ensure|start|stop|status
  vzctl docker default maintain [--now] [--dry-run]
  vzctl docker default install-socket|uninstall-socket   (/var/run/docker.sock; sudo)
  vzctl docker default config show|set <key> <value>|unset <key>|replace --stdin

Structured verbs return a JSON envelope. Unknown args pass through to docker.
The --vm selector is reserved for read-only queries from stack logs.
VM needs roles: [docker]. Without --project: spec.project of ./hypernetwork.config.yaml,\nelse the default Docker VM default/docker, created and started on demand.\n--no-start uses it only when it runs and does not count as use for idle-stop."
    );
}

fn print_port() {
    println!(
        "\
vzctl port — host TCP forwards (127.0.0.1 only)

  list [--project P] [--stack S] [--format human|json]

Declared in YAML as spec.ports (`8080:web:80`) or spec.vms.*.ports (`8080:80`)."
    );
}

fn print_doctor() {
    println!(
        "\
vzctl doctor — host baseline and supervisor health

  vzctl doctor [--format human|json] [--min-free-gib N] [--stack|-C dir]

Hard-fail: unhealthy supervisor (10) or macOS < 26 (11). Other issues are WARN / exit 0.
`--stack` adds stack status checks with actionable hints.
Override minimum free disk with --min-free-gib or VZCTL_DOCTOR_MIN_FREE_GIB."
    );
}

fn print_version() {
    println!(
        "\
vzctl version

  vzctl version [--format human|json]
  vzctl --version                 Show version, build commit and source root"
    );
}

fn print_services() {
    println!(
        "\
vzctl services — host LaunchAgents (vz-net, vz-edge, vz-supervisor, vzctl-mcp)

  status [--format human|json]
  start|stop|restart [all|core|net|edge|supervisor|mcp] [--format human|json]

Default target is all. Core includes net, edge and supervisor.
Direct start/stop of mcp persists across logins. Start/restart all skips disabled MCP.
Start order: net → edge → supervisor → mcp.
Stop all/core/net: helpers graceful, then mcp → supervisor → edge → net (no SIGKILL on vz-net).
dns-bind (root) is `vzctl dns install-bind-helper`, not this command."
    );
}

fn print_mcp() {
    println!(
        "\
vzctl mcp — MCP server (vzctl-mcp) endpoint and access tokens

  status [--format human|json]
  token list [--format human|json]
  token create --name <name> [--scope read|control|admin]
               [--stack-id <registry-id>] [--ttl-seconds <seconds>] [--format human|json]
  token revoke <id> [--format human|json]

Scopes: read = status/logs, control = lifecycle/apply/exec,
admin = host services, delete/purge, generic vzctl. Default scope: read.
For read only, limit access to one registered stack and/or a positive lifetime:
  vzctl mcp token create --name lab-debug --scope read --stack-id lab --ttl-seconds 3600
Use the registry ID from stack_list. A stack token excludes host tools.
Without limits the token covers all projects and has no expiry. List shows expires_unix.
The secret is printed once. The store holds metadata and a SHA-256 hash (0600).
HTTP agent com.vzctl.mcp listens on 127.0.0.1:7319. New installs default to off.
Use `vzctl services start mcp` or `vzctl services stop mcp` to change it persistently.
Use a read token for stack_debug, job_logs and VM diagnostics. Host logs need host-wide read.
Local stdio clients run `vzctl-mcp` independently with full access and no token."
    );
}

fn print_certs() {
    println!(
        "\
vzctl certs — local CA and leaf certs

  ca init [--force] [--format human|json]
  ca upgrade --output <new-private-directory> [--format human|json]
  ca install [--format human|json]
  mint <san> [--san alias...] [--format human|json]
  fingerprint [--format human|json]
  rollout / verify are not standalone operations (exit 2).
  Use apply for CA rollout; use vm exec with curl --fail for verification."
    );
}

fn print_oidc() {
    println!(
        "\
vzctl oidc — stack OIDC status

  status [--project P] [--format human|json]
  clients [--project P] [--format human|json]
  token is not a token-issuing command (exit 2).
  Use Auth Code + PKCE in the browser.

Config lives in hypernetwork.config.yaml (`oidc:`). Secrets are file refs, never inline."
    );
}

fn print_events() {
    println!(
        "\
vzctl events — NDJSON event stream

  subscribe [--filter 'vm.*,apply.*']

stdout is one JSON object per line. Filter is a comma-separated glob list."
    );
}

fn print_skill() {
    println!(
        "\
vzctl skill — bundled agent skills for vzctl

  (no flags)          Print all bundled skills and attachments to stdout
  --install-local     Write/update ./.agents/skills/<skill> for every bundled skill
  --install-global    Write/update ~/.agents/skills/<skill> for every bundled skill"
    );
}

fn print_diagnose() {
    println!("vzctl diagnose — bounded support bundle\n\n  vzctl diagnose [-C STACK] --output <new-file.json> [--format human|json]\n\nIncludes host capacity, service sockets, allowlisted supervisor/VM state and recent journal metadata.\n-C adds bounded controller and Kubernetes status for that stack.\nNo raw logs, environment, config contents or credentials. File mode 0600; never overwrites.");
}

fn print_kubernetes() {
    println!("vzctl kubernetes — declarative K3s clusters\n\n  status [-C DIR] [--cluster NAME] [--format human|json]\n  kubeconfig --cluster NAME --output PATH [-C DIR] [--format human|json]\n\nClusters and local manifest references live in hypernetwork.config.yaml.\nKubeconfig is written to a new private file (0600), never stdout.");
}

fn print_controller() {
    println!("vzctl controller — declarative service claims\n\n  status [-C DIR] [--format human|json]\n  reconcile [-C DIR] [--format human|json]\n  watch [-C DIR] [--interval 5..3600] [--format human|json]\n\nProviders and claims live in hypernetwork.config.yaml. Status never includes credentials.\nWatch reloads the stack each cycle; JSON mode emits NDJSON snapshots with per-cycle exit_code.\nCtrl-C stops the stream with exit 0. Claims removed from YAML retain data.\nVM/Docker bindings: /run/vzctl/bindings/<claim>/binding.json inside containers,\n/var/lib/vzctl/bindings/<claim>/binding.json on VMs. Kubernetes receives Secrets.");
}
