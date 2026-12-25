# Decision Log

Entscheidungen aus [Fable-Review](02-fable-review.md) und [GPT-SOL-Review](05-gpt-sol-review.md) (2026-07-30).

## Fable Must-Fixes (übernommen)

| # | Entscheidung | Default |
|---|---|---|
| 1 | Prozessmodell | **Supervisor + 1 Helper-Prozess pro VM** |
| 2 | Guest control plane | **vsock Guest-Agent** first-class; SSH Fallback |
| 3 | DNS-Anbieter | **Hypervisor** autoritativ für interne Zone |
| 4 | Host-Auflösung | **macOS `/etc/resolver/…`** → Hypervisor-DNS |
| 5 | `*.localhost` | Nur Host-Alias in v0.2 — nie OIDC-Issuer |
| 6 | Ingress / OIDC / CA | **v0.2** |
| 7 | Build vs Embed | **Caddy + Dex embedden** |
| 8 | Positionierung | compose für VM-Topologien, nicht OrbStack-Klon |

## GPT-SOL Must-Fixes (übernommen)

| # | Entscheidung | Default |
|---|---|---|
| 9 | Domain | **`{vm}.{net}.{project}.vz.test`** (nicht `.vz`) |
| 10 | DNS Binding | **Dual Listener**: Host Loopback + Guest-erreichbare IP |
| 11 | DNS Forward | Extern ja (Upstream = system, VPN dokumentieren) |
| 12 | `dns query` | Spricht **direkt** vzctl-DNS (nicht nur libc/dig) |
| 13 | Spike Timing | **G0 vor P0** — Go/No-Go für Netz/Entitlements |
| 14 | macOS Baseline | **Fest: Mindestversion macOS 26**; Pre-26 unsupported |
| 15 | Bridged | v0.1 **out of scope** |
| 16 | IP-Precedence | **cloud-init static** Primär; kein wildes DHCP+static |
| 17 | Router-IP | **`.2`** je Net (Host-Bridge/DNS = **`.254`**; geschützter Host-/Ingress-Alias = **`.253`**) |
| 18 | Isolation | `routes` + **`policies`** (Forward allow/deny) |
| 19 | Ownership ADR | VZ=Helper; vmnet+DNS+Journal=Supervisor; Reconnect spezifiziert |
| 20 | Apply | **Journal + Resume/Abort** — [ADR 0003](../adr/0003-apply-state.md) |
| 21 | Guest-Agent | ~~**In sealed Base vorinstalliert** (nicht First-Boot-Install)~~ → abgelöst durch #30 |
| 25 | Image Customize Backend | **Builder-VM** mit gepinnter Appliance auf macOS; lokales `virt-customize` wenn vorhanden (CI/Linux). Seal und Bake teilen das Backend, bleiben getrennte Contracts. |
| 26 | Docker-Netz | **`backend: docker`** als first-class Hypernetwork (Bridge/bip = CIDR, Firewall via Router-Rolle) |
| 27 | Ingress Split-Horizon | Host → `127.0.0.1`; Guest → nur lokale `.253`; fremdes Projekt `NXDOMAIN`; PF erlaubt auf `.253` nur Ingress. Docker nutzt Primary-vmnet der owning VM. |
| 28 | Guest-DNS Port-Isolation | `.254:53` bleibt der Guest-Contract; PF leitet auf `.254:15054` um, damit `mDNSResponder` nicht den Host-Horizont ausliefert. |
| 29 | Stack-Maschinen-DNS | VM/Container: `{name}.{network}.{project}.vz.test` + Wildcard-A + IPv4-PTR; Kurzname nur im owning Netz; `svc` reserviert. macOS-PTR über gemeinsamen `in-addr.arpa`-Resolver; mDNS bleibt link-lokal. |
| 30 | Guest-Agent-Auslieferung (Kurswechsel #244, 2026-12-05) | **First-Boot-Install über das NoCloud-Seed** für clone-safe Upstream-Images; Bake/Seal nur noch Fallback. Begründung: Bake kopiert nur Dateien und installiert keine Pakete; der Agent hängt für Token, CA, Helper und Sudoers schon heute an cloud-init. Offizielle Cloud-Images sind clone-safe. Ein CI-Bake mit Image-Registry entfällt damit. |
| 31 | Mac-Adressen im Netz (2026-12-25) | Gateway/DNS **`.254`**, Ingress **`.253`** statt `.0`/`.1`. vmnet setzt die Bridge exakt auf die übergebene Subnetz-Adresse; G0 hatte `.0` fälschlich für vorgegeben gehalten. Bestehende Gäste stellt `ensure_guest_utils` um. |
| 32 | Mehrere Macs (2026-12-25) | **Variante A:** Jeder Mac wendet dieselbe Config an und verwaltet nur seine VMs (`spec.hosts`, `vms.*.host`, `networks.*.span: cluster`). Kein Leader, keine Fernsteuerung. Wechselt `host`, stoppt der alte Mac die VM und behält ihre Platte. Go/No-Go erst nach Test mit zwei Macs. Plan: [Canvas](canvases/multi-mac-cluster-plan.canvas.tsx). |
| 22 | MVP Label | v0.1 = **Alpha**; virtiofs + Docker-Polish → **v0.1.x** |
| 23 | Guest-DNS-IP | Host-Bridge **`.254`** (UDP gemessen); Host-Listener parallel `127.0.0.1` |
| 24 | G0 Verdict | **Go**; ADR 0002+0003 accepted |

## Offen (Spike / ADR)

- Sleep/Wake Clock-Drift (manuelle Prozedur)
- launchd-Plist-Details / XPC vs. UDS für Helper (P0 Implementierung)
- ~~Ownership ADR~~ → [0002](../adr/0002-process-ownership.md)
- ~~Apply Journal Spec~~ → [0003](../adr/0003-apply-state.md)
- ~~Ob Pre-26 jemals supportet wird~~ → **nein** (ADR 0001)

Protokoll: [g0-network.md](../spikes/g0-network.md)

## Umgesetzt

- Entscheidung 18: #33 rendert deklarative `policies:` als atomare nftables-
  Forward-Tabelle auf der Router-VM. Default bleibt `DROP`; Plan und JSON-Status
  laufen über den vorhandenen Helper→Guest-Agent-Pfad aus #32.
- Entscheidung 30: #266 legt das Agent-Bundle als Dateien unter `vzctl/` auf
  `cidata.iso`; ein `bootcmd` führt das gemeinsame Skript `install-agent` aus
  (auch von Bake genutzt, no-op wenn der Agent schon da ist). #267 ergänzt
  `clone_safe` im Katalog, `vm create` aus Pull-Objekten und optionales
  `spec.images.*.tag` (ohne Tag kein Bake/Seal). Doku: #255.
- Entscheidung 26: `networks.*.backend: docker` exponiert die Docker-Bridge als
  Hypernetwork-CIDR (kein vmnet; Owner `roles: [docker, router]`, bip `.2`;
  Peer-Router bekommen Static Routes; nftables steuert Forward).
