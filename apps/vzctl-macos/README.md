# vzctl Native Beta

Die SwiftUI-App läuft ab macOS 26. Ihre Startansicht zeigt die VMs des Hosts. In der Seitenleiste lässt sich ein registriertes Projekt auswählen. **Ablage → Projektordner öffnen** öffnet einen Stack aus seinem Ordner. Jedes Fenster verwaltet seine VM, die Logquelle und deren Verbindung. **⌘N** öffnet ein weiteres Fenster. Über die Info-Schaltfläche lässt sich die Supervisor-Version prüfen.

Der Beta-Client hat die eigene Bundle-ID `dev.vzctl.ui.native-beta` und kann neben Tauri geöffnet werden.

## Bauen und starten

Ab Repository-Stamm mit der Swift-6.2-Toolchain oder neuer ausführen.

```sh
swift test --package-path apps/vzctl-macos -Xswiftc -warnings-as-errors
apps/vzctl-macos/build-app.sh
open 'apps/vzctl-macos/.build/vzctl Native Beta.app'
```

Das Skript baut ein lokal signiertes Release-Bundle. SwiftPM löst das für YAML gepinnte Yams beim ersten Build auf. Der HTTP-Transport verwendet libcurl aus dem macOS-SDK. Für den Standardstart muss der Supervisor seinen Unix-Socket unter `~/Library/Application Support/vzctl/api.sock` anbieten.

## Im Labor verwenden

Das [Referenzlabor](https://github.com/frankhildebrandt/vzctl/blob/81e6b43/docs/planing/native-app-labor.md) hat eigene Sockets. Einer neuen App-Instanz lässt sich der vom Labor ausgegebene Pfad direkt mitgeben.

```sh
open -n --env "VZCTL_STATE_DIR=$lab/state" --env "VZCTL_API_LISTEN=unix:$lab/state/api.sock" \
  'apps/vzctl-macos/.build/vzctl Native Beta.app'
```

Bei Loopback-TCP `VZCTL_API_LISTEN=tcp:127.0.0.1:PORT` und dasselbe `VZCTL_STATE_DIR` wie beim Supervisor setzen. Das dortige `api.token` authentifiziert die Verbindung. Das [REST-Protokoll](../../docs/specs/supervisor-rest-v1.md) beschreibt Antworten, Jobs und Ereignisse.

## Diagnose und Einstellungen

**Doctor** zeigt die Host-Prüfungen und passende Aktionen für CA, Bind-Helper und vz-edge. Mit ausgewähltem Projekt lassen sich dessen Resolver installieren und entfernen. Die App ruft ausschließlich die dafür vorgesehenen REST-Routen auf. Der Supervisor übernimmt den macOS-Admin-Dialog und setzt beim Bind-Helper die Benutzer-ID. Ein Abbruch beendet den Aufruf.

**Projekt-Debug** verwendet die konfigurierten PostgreSQL-, MySQL- und NATS-Quellen des gewählten Stacks. **Fehler dieser Sitzung** sammelt bis zu 100 Einträge fensterübergreifend im Arbeitsspeicher. **Diagnose kopieren** exportiert Zeitpunkt, Aktion, Fehlerkategorie und verfügbare HTTP-/CLI-Codes. Für eine erfolgreiche Abfrage enthält der Export die Aktion und gegebenenfalls die Zeilenzahl. Datenbankzeilen und NATS-Inhalte sind in der Ergebnisansicht einsehbar.

**Einstellungen** am unteren Rand der Seitenleiste oder **⌘,** öffnet die App- und Host-Einstellungen. Die OIDC-Host-Defaults liegen unter `$VZCTL_STATE_DIR/config/oidc-uplink.yaml`, das Host-Secret unter `config/oidc/client-secret`. Der Projekteinstieg **OIDC** bearbeitet `spec.oidc.uplink` in der jeweiligen `hypernetwork.config.yaml`. Die App erkennt zwischenzeitliche Dateiänderungen und verwendet dieselbe Projektsperre wie die CLI. Ein eigenes Stack-Secret liegt unter `$VZCTL_STATE_DIR/projects/<spec.project>/oidc/uplink-secret`. Neue Secret-Dateien und Ersatzdateien haben Modus `0600`.

### Persistenter Vertrag für den Import in #127

`NativePreferences` verwendet im UserDefaults-Bereich `dev.vzctl.ui.native-beta` den Schlüssel `vzctl.ui.settings.v1`. Der Wert ist ein Property-List-Dictionary mit zwei Strings.

| Feld | Zulässige Werte | Standard |
| --- | --- | --- |
| `locale` | `system`, `deDE`, `enUS` | `system` |
| `theme` | `system`, `light`, `dark`, `crt`, `hot-pink`, `business-gray` | `system` |

Ein Import kann die Tauri-Werte unverändert über `NativeLanguage(rawValue:)` und `NativeTheme(rawValue:)` validieren und auf der gemeinsamen `NativePreferences`-Instanz setzen. Die Instanz schreibt die Auswahl sofort und aktualisiert offene Fenster und App-Menübefehle. Beim Lesen fällt jedes fehlende oder unbekannte Feld einzeln auf `system` zurück. Die Systemsprache folgt der bevorzugten macOS-Sprache mit Deutsch oder Englisch. Das Systemfarbschema folgt der macOS-Darstellung.

### Fensterabnahme

Nach dem Release-Build führt `scripts/native-app-lab/verify-diagnostics.sh` einen Test mit zwei signierten Fenstern, eigener Bundle-ID und eigenem Simulator für die Supervisor-REST-Routen aus. Der Runner braucht macOS-Bedienungshilfen. Er prüft Menübefehle, Fokus, VoiceOver-Rollen und Beschriftungen, Sprache, Theme, Admin-Abbruch, Debug-Abfrage, Zwischenablage und Verbindungsausfall. Der Kopiertest stellt die vorherigen Zwischenablageeinträge wieder her.
