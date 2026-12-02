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

### Tauri-Profil übernehmen

Unter **Einstellungen → Tauri-Profil** oder **Projekte → Zuletzt geöffnet** öffnet **Tauri-Profil importieren** den Dateidialog. Der Schritt ist freiwillig und wiederholbar. **Zuletzt geöffnet** führt auch die in der Beta geöffneten Projekte auf.

Der Import liest das JSON-Austauschformat in Version 1 (UTF-8, maximal 4 MiB einschließlich Zeilenende). Er prüft die ganze Datei vor der Übernahme. Ein leeres gültiges Profil lässt den Bestand unverändert. Eine andere Version oder ein ungültiges Feld zeigt die App als Fehler an.

- Pro Pfad bleibt der Eintrag mit dem neuesten `openedAt` (Epoch-Millisekunden). Bei Gleichstand bleibt der vorhandene Eintrag. Gleiche Zeitstempel sortiert die Liste nach Pfad.
- **Ordner zuordnen** verbindet einen fehlenden Eintrag mit einem vorhandenen Ordner mit `hypernetwork.config.yaml`. Die Zuordnung gilt auch beim nächsten Import derselben Quelle.
- Sprache und Farbschema werden einzeln übernommen, wenn die Beta für das jeweilige Feld noch keine Auswahl gespeichert hat. Auch eine gespeicherte Wahl von **Systemstandard** bleibt erhalten.
- Verlauf, Zuordnungen und Einstellungen liegen lokal in den Preferences der Beta. Erst **Öffnen** verwendet die Projektregistrierung des Supervisors.

`NativePreferences` verwendet im UserDefaults-Bereich `dev.vzctl.ui.native-beta` den Schlüssel `vzctl.ui.settings.v1`. Der Wert ist ein Property-List-Dictionary mit zwei Strings.

| Feld | Zulässige Werte | Standard |
| --- | --- | --- |
| `locale` | `system`, `deDE`, `enUS` | `system` |
| `theme` | `system`, `light`, `dark`, `crt`, `hot-pink`, `business-gray` | `system` |

Die gemeinsame Instanz schreibt die Auswahl sofort und aktualisiert offene Fenster und App-Menübefehle. Beim Lesen fällt jedes fehlende oder unbekannte Feld einzeln auf `system` zurück. Die Systemsprache folgt der bevorzugten macOS-Sprache mit Deutsch oder Englisch. Das Systemfarbschema folgt der macOS-Darstellung.

### Fensterabnahme

Nach dem Release-Build führt `scripts/native-app-lab/verify-diagnostics.sh` einen Test mit zwei signierten Fenstern, eigener Bundle-ID und eigenem Simulator für die Supervisor-REST-Routen aus. Der Runner braucht macOS-Bedienungshilfen. Er prüft Menübefehle, Fokus, VoiceOver-Rollen und Beschriftungen, Sprache, Theme, Admin-Abbruch, Debug-Abfrage, Zwischenablage und Verbindungsausfall. Der Kopiertest stellt die vorherigen Zwischenablageeinträge wieder her.

`scripts/native-app-lab/verify-profile-import.sh` prüft den Import über echte macOS-Dateidialoge in einer separaten signierten Testkopie. Optional akzeptiert der Test eine Tauri-Exportdatei mit einem verfügbaren Projekt, Sprache `deDE` und Theme `business-gray`. Er verwendet eine Kopie der Datei und einen eigenen REST-Testsocket.
