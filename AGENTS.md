# vzctl

CLI-first-DevStacks auf Apple Silicon mit Virtualization.framework ab macOS 26.
Die einzige ausgelieferte Oberfläche ist die native SwiftUI-App.

## Zusammenarbeit

- Antworte kurz und in einfachem Deutsch. Nutze für Analysen, Vergleiche und Pläne bevorzugt ein Canvas in [docs/planing/canvases](docs/planing/canvases/) und halte es aktuell.
- Für Plan-Reviews ein ausdrücklich genanntes Modell als Subagent einsetzen. Sonst das Parent-/Auto-Modell erben. Kein stiller Modellwechsel.
- GitHub-Issues umsetzbar beschreiben, Befunde und Abhängigkeiten verlinken. Nach einem Slice Abnahme prüfen, zugehörige Issues nachtragen bzw. schließen, Canvas aktualisieren und Folgeprompt liefern. Commit und Push auf Wunsch. [Beitragsregeln](CONTRIBUTING.md) und [Lizenz](LICENSE) beachten.

## Was bei Änderungen erhalten bleiben muss

- **Stack und Topologie** werden in `hypernetwork.config.yaml` gespeichert. Validieren und atomar schreiben. OIDC-Overrides gehören in den Stack, Host-Defaults und Secrets bleiben außerhalb des Repos. `adopt` ist rein lesend.
- **Identität** getrennt halten. Registry-ID aus der Stack-Liste, Projekt aus `spec.project`, VM-Schlüssel aus `spec.vms`. Laufzeit-ID `projekt/vm` als ein REST-Pfadsegment kodieren und erst nach dem Aufteilen dekodieren. `default` ist für `default/docker` reserviert.
- **Gestoppt** ist normal. Nur erwartbare Folgefehler abhängiger Probes neutral behandeln. Unbekannte Zustände und Fehler laufender Dienste sichtbar lassen. Für Tests keine vom Nutzer gestoppten VMs starten. Docker-Abfragen können die Standard-VM starten, dafür `--no-start` nutzen.
- **Löschen** in der UI immer per Bestätigungsdialog. Normales `down` stoppt geordnet. `down --purge` stoppt VMs hart und löscht sie samt Daten. Basisimages nie schreibbar öffnen.
- **Dienste** starten in der Reihenfolge `vz-net` → `vz-edge` → `vz-supervisor` → optional MCP. `make install` stoppt die VMs und Dienste vor dem Austausch in umgekehrter Dienstreihenfolge. `vz-net` ausschließlich per bootout/SIGTERM beenden, sonst bleiben CIDRs belegt. LaunchAgents und Jobs brauchen `/opt/homebrew/bin` im PATH.
- **macOS** braucht bei ad hoc signierten VZ-Binaries nur `com.apple.security.virtualization`. Das zusätzliche Entitlement `com.apple.vm.networking` führt zum SIGKILL. Unix-Socket-Pfade müssen inklusive Nullbyte in 104 Byte passen. Für Builder kurze Pfade unter `/tmp/vzb-*` nutzen.
- **DNS** läuft in `vz-edge`. Host-Resolver unter `/etc/resolver` zeigen auf `127.0.0.1:15353`. Für Gast-DNS auf Port 53 braucht es den Root-Helper `vz-dns-bind`. In einem /24 liegen Gateway und DNS auf `.254`, Ingress auf `.253`.
- **Navigation** mit kontextueller Sidebar und Einstellungen unten. Zum Dashboard über die Markenleiste, „Zurück“ erst in tieferen Ebenen.

## Einstieg je Aufgabe

| Bereich | Code und maßgebliche Verträge | Lokale Prüfung |
| --- | --- | --- |
| Rust-CLI, YAML, Apply | [crates/vzctl](crates/vzctl/), [CLI](docs/specs/cli-contract-v1.md), [Schema](docs/specs/hypernetwork-v1.md), [Journal](docs/adr/0003-apply-state.md) | `make fmt-check test-cli clippy validate` |
| KI-Clients | [Skills](crates/vzctl-skills/skills/), [MCP-Server](crates/vzctl-mcp/), [MCP-Vertrag](docs/specs/vzctl-mcp-v1.md) | `make test-cli` prüft CLI und MCP gemeinsam |
| Swift-Dienste | [daemon](daemon/), [Prozesse](docs/adr/0002-process-ownership.md), [REST](docs/specs/supervisor-rest-v1.md), [Netz](docs/specs/vz-net-v1.md), [Edge](docs/specs/vz-edge-v1.md) | `make test-daemon` |
| Mac-App | [UI und SupervisorKit](apps/vzctl-macos/README.md) | `make test-native` |
| Linux-Gast | [guest-agent](guest-agent/), [Protokoll](docs/specs/guest-agent-v1.md), [Images](docs/images/pull-contract-v1.md) | `make test-agent vet-agent` |
| Pakete und Doku | [Paketvertrag](docs/specs/macos-packaging-v1.md), [Astro/Starlight](apps/docs/) | `make test-packaging`, `npm --prefix apps/docs run build` |

Rust und Swift ohne Warnungen bauen. `make ci lint` deckt die Kernprüfungen ab.
Für isolierte Tests `VZCTL_STATE_DIR` auf einen kurzen temporären Pfad setzen.
Normale Laufzeitdaten liegen unter `~/Library/Application Support/vzctl/`.
Weitere Befehle mit `make help` oder `vzctl help <thema>` nachschlagen.

Die Regeln hier betreffen die Arbeit **am Repository**. Für Menschen und Agents,
die vzctl **verwenden**, sind die gebündelten Skills die gemeinsame Quelle.
`vzctl skill` zeigt sie ohne Installation.
