# vzctl

macOS Virtualization.framework–based **devstack supervisor**: Git-native multi-VM environments, custom networks, Hypervisor-DNS, linked clones, Docker context.

> Status: **Alpha · 0.3.0-alpha5**. Deklarative VM-/Docker-/K3s-Stacks, die native UI und gemeinsame Controller für HTTPS-Ingress, OIDC/OAuth2, PostgreSQL und S3 sind implementiert und mit realen Anwendungen abgenommen. Pakete und Versionshinweise: [Releases](https://github.com/frankhildebrandt/vzctl/releases). Die saubere PKG-Erstinstallation und das PKG-Update auf einem separaten Mac mit macOS 26 bleiben offen ([#76](https://github.com/frankhildebrandt/vzctl/issues/76)). Nachweise und Fortschritt: [`docs/planing/`](docs/planing/).

## Quick start

```bash
# Release-Binaries installieren und Supervisor als LaunchAgent aktivieren
make install

# CLI
cargo run -p vzctl -- doctor
cargo run -p vzctl -- events subscribe --filter 'vm.*,apply.*'
cargo run -p vzctl -- validate -C ./examples/edge-dmz

# Daemons bauen (macOS 26+)
cd daemon && swift build
.build/debug/vz-supervisor doctor
.build/debug/vz-helper version
```

Das [Linux-Desktop-Beispiel](examples/linux-desktop/README.md) startet
Debian 13 mit Xfce. Öffne das native Mac-Fenster in der App über
**Bildschirm öffnen** oder mit `vzctl vm display linux-desktop/desk`.

`vzctl doctor` prüft macOS, Codesigning/Entitlements, APFS, freien Disk-Space,
DNS-Port/Resolver und Supervisor-Health. Warnungen bleiben Exit 0; harte
Exitcodes und Abhilfen stehen in der
[Doctor-Interpretationshilfe](docs/doctor.md). Supervisor-State liegt
standardmäßig unter `~/Library/Application Support/vzctl/`;
`VZCTL_STATE_DIR` überschreibt den Pfad für Entwicklung und Tests.

`make install` installiert CLI, MCP-Server und die Host-Daemons
benutzerlokal nach `~/.local/bin`. Der Supervisor wird als
`~/Library/LaunchAgents/com.vzctl.supervisor.plist` registriert und sofort
gestartet. Bei einer bestehenden Installation werden die geprüften Binaries
atomar ersetzt und die LaunchAgents neu gestartet. Weil ein Neustart von
`vz-net` bestehende vmnet-Attachments ungültig macht, werden laufende VMs davor
graceful gestoppt. Ein anschließendes `vzctl up -C <stack>` startet sie wieder.
Liegen Caddy/Dex unter `daemon/Vendor/` (`make vendor`), kopiert `install`
sie zusätzlich nach `~/Library/Application Support/vzctl/bin/` für Ingress/OIDC.
`qemu-img` wird immer mitvendored (`make vendor-qemu-img`) nach
`~/Library/Application Support/vzctl/libexec/qemu-img/` — Image-Pull braucht
kein Homebrew-QEMU.

`make install` signiert mit einem Zertifikat aus deinem Schlüsselbund, wenn es
eines gibt (Developer ID, sonst Apple Development). So fragt macOS nicht nach
jeder Installation neu, ob vzctl auf Wechselmedien zugreifen darf. Ein anderes
Zertifikat wählst du mit `VZCTL_LOCAL_SIGNING_IDENTITY=<Name oder SHA-1>`, mit
`VZCTL_LOCAL_SIGNING_IDENTITY=-` wird ad hoc signiert.

Mit `vzctl skill` liest du alle fünf gebündelten Agent-Skills. Für ein einzelnes
Projekt schreibt `vzctl skill --install-local` sie unter `./.agents/skills/`.
[Der MCP-Server](docs/specs/vzctl-mcp-v1.md) liefert dieselben Inhalte direkt.
Über stdio hat ein Client die Rechte des lokalen Benutzers.

Der lokale MCP-HTTP-Dienst ist bei Neuinstallationen aus. Schalte ihn in
**Einstellungen → MCP** oder mit `vzctl services start mcp` ein.
Für die [App-Diagnose und Logs](apps/docs/src/content/docs/docs/guides/mcp.md)
genügt ein Lesetoken (`vzctl mcp token create --name app-debug --scope read`).
`vzctl services stop mcp` schaltet den Dienst wieder aus.

Die Quellinstallation aus `.t3/worktrees`, `.codex/worktrees` und temporären
macOS-Verzeichnissen erfordert `make install ALLOW_EPHEMERAL=1`. `vzctl --version` zeigt den gebauten
Git-Commit und den Quellpfad. `vzctl doctor` prüft den Checkout für lokale
Entwicklungs-Fallbacks.
Mit `CARGO_TARGET_DIR` verwenden Build, Signierung, Installation und Paketierung
denselben Cargo-Artefaktordner. Relative Pfade beziehen sich auf das Repository.

Falls `~/.local/bin` noch nicht im `PATH` liegt:

```bash
export PATH="$HOME/.local/bin:$PATH"
```

Für einen Installations-Test ohne launchd-Aktivierung:

```bash
make install ACTIVATE=0
```

Ingress/OIDC-Vendor:

```bash
make vendor          # Caddy + Dex + qemu-img nach daemon/Vendor/
make install-vendor  # → Application Support/vzctl/{bin,libexec}/
make validate        # examples/edge-dmz Schema
```

Ein Entwicklungs-Build der nativen App (`vzctl Native Beta`) läuft neben der
installierten App. Beide greifen standardmäßig auf denselben Supervisor zu. Der
Entwicklungs-Build hat eine eigene Bundle-ID für seine Einstellungen. Die
Anleitung beschreibt auch den Start mit einem separaten Test-Supervisor.
[App bauen und starten](apps/vzctl-macos/README.md#bauen-und-starten)

## Tests

`make ci` prüft Formatierung, Tests, Builds und Schema. Die
Zertifikatstests benötigen OpenSSL 3 oder neuer für die strikte Prüfung der
vollständigen Zertifikatskette. Auf macOS:

```bash
brew install openssl@3
VZCTL_TEST_OPENSSL="$(brew --prefix openssl@3)/bin/openssl" make test-cli
```

Die CI stellt diese Abhängigkeit ausdrücklich bereit; die Prüfung wird bei
fehlendem OpenSSL nicht übersprungen.

## Layout

| Path | Role |
|---|---|
| `crates/vzctl` | Rust CLI (`doctor`, stacks, certs, oidc, …) |
| `crates/vzctl-mcp`, `crates/vzctl-mcp-auth` | MCP-Server, Berechtigungen und Zugriffstoken |
| `crates/vzctl-skills/skills` | Gemeinsame Agent-Anleitungen für CLI und MCP |
| `daemon/` | Swift `vz-net`, `vz-edge`, `vz-supervisor` und `vz-helper` (ADR 0002) |
| `daemon/Vendor/` | Gepinnte Caddy/Dex/qemu-img-Binaries (`make vendor`) |
| `apps/vzctl-macos/` | Native SwiftUI-App für macOS 26 und neuer, Standard für `make package` |
| `guest-agent/` | vsock Guest-Agent |
| `docs/adr/` | Accepted ADRs (macOS 26, process ownership, apply) |
| `docs/spikes/g0-network.md` | G0 network/DNS/crash spike |
| `spikes/g0/` | Measurement harness |

## Website / Docs

Produktseite und Anleitung: [https://frankhildebrandt.github.io/vzctl/](https://frankhildebrandt.github.io/vzctl/)  
Quelle: [`apps/docs/`](apps/docs/) (Astro + Starlight, GitHub Pages).  
Aktueller Release: [Latest Release](https://github.com/frankhildebrandt/vzctl/releases/latest).

## Docs (Repo)

| Document | Description |
|---|---|
| [Planning index](docs/planing/README.md) | Übersicht |
| [Implementation plan](docs/planing/01-implementation-plan.md) | Phasen + Gates |
| [Decision log](docs/planing/04-decision-log.md) | Architektur-Entscheidungen |
| [ADR 0002](docs/adr/0002-process-ownership.md) | Supervisor vs Helper |
| [ADR 0003](docs/adr/0003-apply-state.md) | Apply / Journal |
| [`vzctl doctor`](docs/doctor.md) | Checks, Konfiguration und Exitcodes |
| [CLI Contract v1](docs/specs/cli-contract-v1.md) | JSON, stdout/stderr und Exitcodes |
| [hypernetwork/v1](docs/specs/hypernetwork-v1.md) | Config-Schema, Validierung und JSON-Pfade |
| [Image Pull](docs/images/pull-contract-v1.md) | Katalog, `clone_safe`, Upstream-Images ohne Bake |
| [Image Bake](docs/images/bake-contract-v1.md) / [Seal](docs/images/seal-contract-v1.md) | Fallback für nicht clone-safe und eigene Images |
| [Guest-Agent v1](docs/specs/guest-agent-v1.md) | Wire-Protokoll, Rollout und Agent-Install beim ersten Boot |
| [Event Stream v1](docs/specs/events-v1.md) | NDJSON-Envelope, Typen und Filter |
| [Router und Policies](docs/routes.md) | nftables Forward-Policies, Plan und Status |
| [Dienst-Controller und K3s](docs/specs/service-controllers-v1.md) | Deklarative Dienste, Kubernetes-Manifestreferenzen, Bindings und Agent-Verträge |
| [Controller-Lab](docs/planing/07-controller-lab-acceptance.md) | Live-Nachweise und offene Installerkriterien |

## License

[vzctl Public License v1](LICENSE) — AGPL-basierte Source-Available-Lizenz:

- Änderungen müssen veröffentlicht werden (Copyleft / Affero: Corresponding Source bei Distribution und bei Netz-Nutzung einer modifizierten Version)
- kein Verkauf (inkl. Enterprise-/Pro-Builds, bezahlte Forks)
- kein Bundling / OEM / White-Label in kommerzieller Software
- kein bezahltes Hosting / SaaS von vzctl selbst (keine Thin-Wrapper)

Erlaubt: interne Nutzung, auch kommerziell; echte Beratungs-/Support-Dienste.
Rein private interne Mods ohne Weitergabe/Netz-Interaktion für Dritte müssen nicht veröffentlicht werden.
Basis-Copyleft: [GNU AGPLv3](LICENSE.AGPL-3.0) (per Referenz). Keine OSI-/FSF-Open-Source-Lizenz. Sonderrechte nur per kommerzieller Vereinbarung.
