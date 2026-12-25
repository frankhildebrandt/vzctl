# vzctl daemon/helper (P0)

`vz-net` (HyperNetwork Supervisor) owns live `vmnet_network_ref` values and host
bridges over `$VZCTL_STATE_DIR/net.sock`
([vz-net-v1](../docs/specs/vz-net-v1.md), [ADR 0002](../docs/adr/0002-process-ownership.md)).

`vz-edge` owns DNS, host port/ingress listeners and the supervised Caddy,
Dex and oidc-simple processes over `$VZCTL_STATE_DIR/edge.sock`
([vz-edge-v1](../docs/specs/vz-edge-v1.md)).

`vz-supervisor` owns durable desired state and accepts newline-framed JSON-RPC over its
user-only UDS. Er broadcastet den versionierten
[Event Stream v1](../docs/specs/events-v1.md) an `events.subscribe`-Clients.
Zusätzlich lauscht die [REST Control-Plane v1](../docs/specs/supervisor-rest-v1.md)
(default `unix:$VZCTL_STATE_DIR/api.sock`, konfigurierbar via `VZCTL_API_LISTEN`
oder `--api-listen`).
`vz-helper` owns exactly one `VZVirtualMachine` per process.

`vz-edge` betreibt außerdem den autoritativen
[Dual-DNS](../docs/dns.md): Host `127.0.0.1:15353`, Guest-Bridge `.254:53`,
Actual-State-A-Records und UDP-Forwarding. Guest-`:53` braucht den Root-Helper:

```sh
sudo vzctl dns install-bind-helper
```

Für lokale unprivilegierte Läufe ohne Bind-Helper:

```sh
export VZCTL_STATE_DIR=/tmp/vzctl-dev
daemon/.build/debug/vz-net serve &
VZCTL_DNS_GUEST_PORT=15353 \
VZCTL_DNS_UPSTREAM=system \
daemon/.build/debug/vz-edge serve &
daemon/.build/debug/vz-supervisor serve
```

## Build and sign

```sh
swift build --package-path daemon
daemon/scripts/codesign-helper.sh daemon/.build/debug/vz-helper
codesign --force --sign - --entitlements daemon/VzHelper.entitlements \
  daemon/.build/debug/vz-net daemon/.build/debug/vz-supervisor
codesign --force --sign - daemon/.build/debug/vz-edge
```

The development signature contains `com.apple.security.virtualization` and
intentionally does **not** contain `com.apple.vm.networking`.

Für eine Release-Installation inklusive `vz-net`, `vz-edge` und Supervisor:

```sh
make install
launchctl print "gui/$(id -u)/com.vzctl.supervisor"
launchctl print "gui/$(id -u)/com.vzctl.edge"
sudo vzctl dns install-bind-helper
```

CLI, `vz-net`, `vz-edge`, Supervisor, Helper und `vz-dns-bind` landen standardmäßig in `~/.local/bin`.
`install-bind-helper` kopiert den Bind-Helper nach `/usr/local/libexec/vzctl/`
und aktiviert LaunchDaemon `com.vzctl.dns-bind`. Das Ziel kann mit `PREFIX` oder
`BINDIR` überschrieben werden. `ACTIVATE=0` installiert und validiert den
LaunchAgent, ohne ihn zu laden. Wiederholtes `make install` ersetzt die Binaries
atomar und startet Net-, Edge- und Control-Plane-LaunchAgents neu. Vor dem
`vz-net`-Shutdown werden laufende VM-Helper per SIGTERM graceful gestoppt, weil
ihre serialisierten Attachments einen `vz-net`-Neustart nicht überleben. Bleibt
ein Helper hängen, bricht die Installation ab und lässt `vz-net` unangetastet;
SIGKILL wird nicht verwendet. `vzctl up -C <stack>` startet die VMs danach neu.

## VM bundle and run

The boot disk must be a writable raw Ubuntu arm64 disk image (not QCOW2):

```text
vm.bundle/
├── disk.raw       # sparse writable APFS COW root; shares sealed base blocks
├── dataDisk.raw   # optional legacy extra disk (existing bundles only)
├── cidata.iso     # optional cloud-init seed
├── agent.token    # optional guest-agent token, mode 0600
├── vm.json        # optional vzctl manifest incl. persisted NIC MAC
└── nvram.bin      # generated on first run
```

For `vzctl vm create` bundles, the helper reads `identity.nics[0].mac` from
`vm.json` and applies it to a fresh `VZVirtioNetworkDeviceConfiguration`.
`--mac-address` overrides the manifest for manual bundles.

Start the supervisor and helper:

```sh
daemon/.build/debug/vz-supervisor serve
daemon/.build/debug/vz-helper run --vm-id demo/web --bundle /path/to/vm.bundle
```

Serial output goes to `~/Library/Logs/vzctl/<safe-vm-id>.serial.log`. Every start begins
a new file; the previous run stays in `<safe-vm-id>.serial.log.previous`.
`SIGTERM` requests a clean VM stop before the helper exits: the guest gets
`VZCTL_HELPER_STOP_TIMEOUT` seconds (default 25, 1…3600) to power off before
the helper forces the VM off. `vm.purge` / `down --purge` SIGKILLs the helper
instead (no grace). A UDS disconnect
only logs once per error and the five-second heartbeat keeps retrying.

The per-VM lock is an advisory `flock` under
`~/Library/Application Support/vzctl/helpers/` (or `VZCTL_STATE_DIR/helpers`).
The file records the current PID. A second live helper fails immediately.
After a crash, the kernel releases the lock; the next helper adopts the stale
file and replaces its PID. The helper never kills an unknown PID. A future
supervisor reconciler may choose an explicit kill policy.

Large VM disks stay outside Git; `*.raw`, `*.img`, `*.qcow2`, `*.iso` and
`nvram.bin` are ignored for bundle directories.

## launchd

`launchd/com.vzctl.helper.plist.template` documents the job shape.
Generate an escaped per-VM plist with:

```sh
daemon/.build/debug/vz-helper launchd-plist \
  --vm-id demo-web --bundle /path/to/vm.bundle \
  --executable "$PWD/daemon/.build/debug/vz-helper" > /tmp/demo-web.plist
```

`KeepAlive.SuccessfulExit=false` restarts crashes but not clean shutdowns;
`ThrottleInterval=10` bounds restart loops. Helper stdout/stderr go to
`~/Library/Logs/vzctl/`.

Development smokes:

```sh
daemon/scripts/smoke-helper-isolation.sh
daemon/scripts/smoke-helper-rpc.sh
daemon/scripts/smoke-helper-launchd.sh
daemon/scripts/smoke-helper-two-vms.sh /path/to/source.raw /path/to/cidata.iso
daemon/scripts/smoke-edge-cp-crash.sh
```

The quick isolation smoke uses two mock helpers only to test process/lock
isolation. The two-VM smoke clones the supplied G0 raw Ubuntu disk into two
temporary bundle directories, verifies serial output, kills A with `SIGKILL`,
then cleanly stops B with `SIGTERM`.

Control-plane-owned vmnet CRUD and desired attachments are implemented in #31;
see [`docs/network.md`](../docs/network.md). Router and policy plans from
#32/#33 are rendered as nftables and sent Supervisor → per-VM helper →
Guest-Agent over vsock; see [`docs/routes.md`](../docs/routes.md). The existing standalone helper command
still uses NAT when started directly. Applying a desired attachment remains
part of the supervisor-driven helper start path; the Helper receives only a
serialized vmnet attachment handle and never owns the registry ref.
