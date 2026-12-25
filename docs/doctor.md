# `vzctl doctor`

`vzctl doctor` prüft den macOS-Host, ohne Ressourcen anzulegen:

```bash
vzctl doctor
vzctl doctor --format json
vzctl doctor --min-free-gib 40
```

`VZCTL_DOCTOR_MIN_FREE_GIB` setzt das Disk-Limit (Default: 20 GiB).
`VZCTL_IMAGES_DIR`, `VZCTL_HELPER_PATH`, `VZCTL_SUPERVISOR_PATH`,
`VZCTL_DNS_PORT` und `VZCTL_STATE_DIR` überschreiben die geprüften Pfade bzw.
den DNS-Port.

`build.source_root` nennt den Quellpfad und den Git-Commit der CLI.
Bei lokalen Builds prüft der Check, ob das Rust- und das Swift-Projekt für
die Entwicklungs-Fallbacks noch vorhanden sind. Nach dem Entfernen des
Checkouts stellt `make install` aus einem dauerhaften Checkout den Check wieder
her. Release-Pakete verwenden ihre mitgelieferten Programme. Der Quellpfad
dient dort ausschließlich als Herkunftsangabe.
`VZCTL_SOURCE_ROOT` erlaubt bei Bedarf die gezielte Suche in einem anderen
Checkout. Die CLI prüft zuerst diesen expliziten Override, danach die
installierten Werkzeuge und zuletzt bei lokalen Builds den Build-Checkout.

## Interpretation

| Status | Bedeutung |
|---|---|
| `OK` | Check bestanden |
| `WARN` | Setup fehlt, ist noch nicht aktiv oder sollte korrigiert werden; Exit bleibt 0 |
| `FAIL` | Harte Baseline verletzt |

Wichtige Hinweise:

- `vz-helper` und `vz-supervisor` sollen signiert sein und
  `com.apple.security.virtualization` enthalten. Für lokale Builds genügt
  ad-hoc Codesigning mit `daemon/VzHelper.entitlements`.
- Das Images-Verzeichnis soll auf APFS liegen; nur dann steht `clonefile` für
  Linked Clones zur Verfügung. Seal/Bake laufen lokal per `virt-customize` oder
  über die Builder-Appliance (siehe `image.backend`).
- Freier Port `127.0.0.1:15353` ist vor dem DNS-Start normal. Existiert zugleich
  eine passende `/etc/resolver/*.vz.test`, ist sie wahrscheinlich verwaist.
- vmnet wird nicht live angelegt. `doctor` bestätigt nur die macOS-26-Baseline
  und erinnert an die G0-Konvention: Host/DNS `.254`, Router `.2`, Gäste `.10+`.
- `image.backend` prüft offline, ob lokales `virt-customize`/`qemu-img` oder
  eine gecachte Builder-Appliance unter `images/builder/` verfügbar ist.
  Fehlender Cache ist WARN (First-Use-Download bzw. Auto-Provision aus
  `debian-latest` beim ersten Bake/Seal), kein FAIL.
  `qemu-img` für Pull kommt aus dem Vendor-Bundle (`make vendor-qemu-img`).
- Ist der Supervisor erreichbar, meldet `doctor` WARN, sobald persistierte
  vmnet-Netze nach einem Restart nicht rekonstruiert werden konnten. Orphaned
  CIDRs entstehen nach unclean Exit von **`vz-net`** (nicht nach CP-Crash);
  Details stehen in [`network.md`](network.md) und
  [`specs/vz-net-v1.md`](specs/vz-net-v1.md).
- Fehlt `net.sock` / ist `vz_net_ok=false`, warnt `doctor` zusätzlich
  (`supervisor.health` Details enthalten `vz_net`).
- Fehlt `edge.sock` / ist `vz_edge_ok=false`, warnt `doctor` wegen ausgefallener
  DNS-, Port-, Ingress- oder Caddy/Dex-Runtime (`vz_edge` enthält Details).
  Remediation: Doctor-UI „vz-edge neu starten“ oder `vzctl services restart edge`.
- Ein nicht gestarteter Supervisor ist eine Warnung. Ein erreichbarer, aber
  defekter Socket bzw. eine schlechte DB-Health ist ein Fehler.
- `certs.host_trust`: WARN, wenn die Local CA existiert, aber noch nicht in der
  macOS-Keychain liegt (`vzctl certs ca install`). Safari/Chrome/curl brauchen
  das Trust; Firefox/Zen nutzen einen eigenen Store (enterprise roots oder
  manueller Import).

## Exitcodes

| Code | Bedeutung |
|---|---|
| `0` | OK oder nur Warnungen |
| `3` | Ungültige CLI-Option |
| `10` | Supervisor-Socket oder `daemon.health` fehlerhaft |
| `11` | macOS 26 wird nicht erfüllt bzw. nicht erkannt |
| `12` | Checkout für die lokalen Entwicklungs-Fallbacks fehlt oder ist unvollständig |

Bei `--format json` stehen ausschließlich strukturierte Daten auf stdout. Das
Envelope enthält `apiVersion`, `command`, `status`, `exit_code`, `summary` und
stabile Check-IDs. Der vollständige Vertrag steht in
[`docs/specs/cli-contract-v1.md`](specs/cli-contract-v1.md).
