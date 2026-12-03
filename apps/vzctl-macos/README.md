# vzctl Native Beta

Die SwiftUI-App läuft ab macOS 26. Das Dashboard zeigt registrierte Projekte mit Stack- und Dienstzustand. **Projekt anlegen** schreibt eine `hypernetwork.config.yaml` in einen neuen Unterordner und registriert diesen beim Supervisor. **Ablage → Projektordner öffnen** öffnet vorhandene Stacks.

Ein Projekt in der Seitenleiste öffnet den Betrieb. **Plan** zeigt die geplanten Aktionen, **Diff** zusätzlich deren Gründe. Beide lesen den Maßnahmenplan über den REST-Endpunkt `/diff`. **Up**, **Apply** und **Down** zeigen vor dem Start den betroffenen Stack. **Stack entfernen** führt nach Bestätigung `down --purge` aus.

Die Job-ID, der letzte Fortschritt und das Log bleiben beim Wechsel zwischen Projekten, VM-Ansicht und Fenstern erhalten. Nach Verbindungsverlust fragt die App denselben Job erneut ab. Bei verlorenem Startbeleg oder entferntem Job zeigt sie den unklaren Ausgang. Das Apply-Journal kommt aus dem Supervisor und ist auch nach einem App-Neustart verfügbar. Eine aktive oder unlesbare Lease sperrt die Recovery. Fortsetzen und Abbrechen haben eigene Bestätigungen.

**Alle VMs** öffnet das Host-Inventar, **Virtuelle Maschinen** unter einem Projekt dessen VM-Liste. Jedes Fenster verwaltet seine VM und Logquelle. **⌘N** öffnet ein weiteres Fenster.

In den **Live-Logs** hält **Ansicht anhalten** die Zeilen zum Lesen fest. Auch das Scrollen zu älteren Zeilen unterbricht das automatische Mitlaufen. Der Zähler zeigt, wie viele neue Zeilen währenddessen eingetroffen sind. **Zurück zu Live** springt zu den neuesten Zeilen. Das gilt für iwatch und Journald in jedem Fenster einzeln.

In der Detailansicht einer laufenden VM öffnet **Konsole öffnen** die serielle Konsole. **Shell öffnen** startet jeweils eine eigene interaktive `/bin/sh` über den Gast-Agenten mit `exec_tty`. Die Tabs behalten ihre Ausgabe beim Wechsel zwischen VMs und Live-Logs. **Ctrl-P Ctrl-Q** trennt die aktive Sitzung. Beim Schließen eines Projektfensters werden seine Sitzungen freigegeben.

Im Projektfenster öffnet **Topologie** den X6-Editor. Palette und Inspector bearbeiten Netze, VMs und Firewall-Regeln. **Speichern** schreibt die Projektdatei `hypernetwork.config.yaml` und das Layout in `.vzctl/diagram.json` über den Supervisor. Anschließend prüft `vzctl validate` die gespeicherte Konfiguration.

Mit **Tab** erreichst du das Auswahlfeld **Element** im Inspektor. Wähle mit **↑** oder **↓** eine VM oder ein Netz. Drücke **Eingabe**, um ins Namensfeld zu wechseln, und nach dem Umbenennen noch einmal **Eingabe**, um den Namen zu übernehmen. Mit **Speichern** schreibst du die Änderung ins Projekt.

Der Beta-Client hat die eigene Bundle-ID `dev.vzctl.ui.native-beta` und kann neben Tauri geöffnet werden.

Unter **Netze** stehen das Standardnetz und die zugeordneten VMs. Ein ausgewähltes Projekt begrenzt die Netzliste und öffnet **Container** für seinen Docker-Kontext. **Host → Images** zeigt den gemeinsamen Katalog, lokale Tags und das Log des zuletzt gestarteten Image-Jobs. Ein laufender Auftrag bleibt beim Seiten- oder Fensterwechsel unter derselben Job-ID sichtbar.

**VM erstellen** legt im Projekt eine Deklaration an. Der nächste Stack-Apply erstellt ihr Bundle. Unter **Alle VMs** lässt sich eine eigenständige VM aus einem versiegelten Image erstellen. **VM verwalten** bietet Lifecycle, Ressourcen, Mounts, Dienste, serielles Log und Inspect. Beim Ersetzen einer vorhandenen VM wird das alte Bundle nach Bestätigung gelöscht. Bei einer deklarierten VM übernimmt der nächste Stack-Apply die Neuanlage.

Ressourcen und Mounts einer deklarierten VM werden zuerst in der Projektdatei gespeichert und dann auf ihr vorhandenes Bundle angewendet. Gleichzeitige Änderungen derselben Deklaration erkennt der Editor an ihrer Revision. Live-Logs verwenden die vom Gast veröffentlichten Quellen und die im Projekt deklarierten Journald-Units. VM-Verwaltung benötigt App, Supervisor und CLI aus demselben Stand.

## Bauen und starten

Ab Repository-Stamm mit der Swift-6.2-Toolchain oder neuer ausführen.

```sh
swift test --package-path apps/vzctl-macos -Xswiftc -warnings-as-errors
npm ci --prefix apps/vzctl-ui
apps/vzctl-macos/build-app.sh
open 'apps/vzctl-macos/.build/vzctl Native Beta.app'
```

Das Skript baut ein lokal signiertes Release-Bundle. SwiftPM lädt das gepinnte Yams beim ersten Build. Der Transport verwendet die libcurl des macOS-SDK. Node baut die lokalen Web-Werkzeuge aus dem eingecheckten npm-Lockfile. Für den Standardstart muss der Supervisor seinen Unix-Socket unter `~/Library/Application Support/vzctl/api.sock` anbieten.

**Werkzeuge → Web-Werkzeuge öffnen** (⌘⌥T) öffnet ein Testfenster mit X6 und xterm.js. Der Graph enthält einen verschiebbaren Knoten. Das Terminal gibt Eingaben lokal zurück. Jedes Werkzeugfenster hat eigene Sitzungen. Beide Werkzeuge funktionieren auch ohne Supervisor.

## Im Labor verwenden

Das [Referenzlabor](https://github.com/frankhildebrandt/vzctl/blob/81e6b43/docs/planing/native-app-labor.md) hat eigene Sockets. Einer neuen App-Instanz lässt sich der vom Labor ausgegebene Pfad direkt mitgeben.

```sh
open -n --env "VZCTL_STATE_DIR=$lab/state" --env "VZCTL_API_LISTEN=unix:$lab/state/api.sock" \
  'apps/vzctl-macos/.build/vzctl Native Beta.app'
```

Bei Loopback-TCP `VZCTL_API_LISTEN=tcp:127.0.0.1:PORT` und dasselbe `VZCTL_STATE_DIR` wie beim Supervisor setzen. Das dortige `api.token` authentifiziert die Verbindung. Das [REST-Protokoll](../../docs/specs/supervisor-rest-v1.md) beschreibt Antworten, Jobs und Ereignisse.

Der reproduzierbare [M3-App-Test](../../docs/planing/native-app-m3-abnahme.md) prüft Projektanlage, Navigation während Apply und Journal-Recovery in einem eigenen Labor.

Die Fensterabnahme verwendet eine laufende Wegwerf-VM mit angemeldeter serieller Shell. Der Prüfprozess benötigt die macOS-Bedienungshilfe und einen privaten Laborordner unter `/tmp`. Er prüft im signierten Fenster unter anderem Unicode-Einfügen, die PTY-Größe mit `stty size` und die Freigabe der TTY-Sockets.

```sh
swiftc -warnings-as-errors scripts/native-app-lab/owned-app.swift scripts/native-app-lab/check-web-tools.swift -o "$lab/check-web-tools"
"$lab/check-web-tools" "$app" "$lab/state" "$vm_id"
```

## Diagnose und Einstellungen

**Doctor** zeigt die Host-Prüfungen und passende Aktionen für CA, Bind-Helper und vz-edge. Mit ausgewähltem Projekt lassen sich dessen Resolver installieren und entfernen. Die App ruft ausschließlich die dafür vorgesehenen REST-Routen auf. Der Supervisor übernimmt den macOS-Admin-Dialog und setzt beim Bind-Helper die Benutzer-ID. Ein Abbruch beendet den Aufruf.

**Projekt-Debug** verwendet die konfigurierten PostgreSQL-, MySQL- und NATS-Quellen des gewählten Stacks. **Fehler dieser Sitzung** sammelt bis zu 100 Einträge fensterübergreifend im Arbeitsspeicher. **Diagnose kopieren** exportiert Zeitpunkt, Aktion, Fehlerkategorie und verfügbare HTTP-/CLI-Codes. Für eine erfolgreiche Abfrage enthält der Export die Aktion und gegebenenfalls die Zeilenzahl. Datenbankzeilen und NATS-Inhalte sind in der Ergebnisansicht einsehbar.

**Einstellungen** am unteren Rand der Seitenleiste oder **⌘,** öffnet die App- und Host-Einstellungen. Die OIDC-Host-Defaults liegen unter `$VZCTL_STATE_DIR/config/oidc-uplink.yaml`, das Host-Secret unter `config/oidc/client-secret`. Der Projekteinstieg **OIDC** bearbeitet `spec.oidc.uplink` in der jeweiligen `hypernetwork.config.yaml`. Die App erkennt zwischenzeitliche Dateiänderungen und verwendet dieselbe Projektsperre wie die CLI. Ein neues Stack-Secret wird über den Projekt-Endpunkt des Supervisors gespeichert. Bei einem älteren Supervisor bittet die App vor dem Speichern um ein Update. Die Datei liegt unter `$VZCTL_STATE_DIR/projects/<spec.project>/oidc/uplink-secret`. Neue Secret-Dateien und Ersatzdateien haben Modus `0600`. Muss der Editor einen YAML-Abschnitt neu formatieren, übernimmt er dabei abgelöste Kommentare als Kommentarzeilen am Dateianfang.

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

Die Fensterabnahme für die Topologie startet einen eigenen Supervisor und prüft zwei temporäre Projektkopien. Sie benötigt das gebaute App-Bundle, die Release-Binaries von CLI und Supervisor sowie die macOS-Freigabe für Bedienungshilfen. Der Treiber adressiert ausschließlich AX-Elemente seines eigenen Prozesses. Die Pfade der Binaries lassen sich mit `VZCTL_LAB_CLI_BIN` und `VZCTL_LAB_SUPERVISOR_BIN` setzen.

```sh
scripts/native-app-lab/check-topology.sh
```

Für den nativen UI-Test mit zwei Projekten werden die M0-Laborskripte, Release-Builds von Supervisor und CLI sowie das signierte App-Bundle benötigt. Der Test bedient die Fenster per macOS-Bedienungshilfen. Er prüft die Projektdateien, VM-Manifeste, Dienstaktionen und die verbundenen Logstreams.

```sh
mkdir -p apps/vzctl-macos/.build/m0-tools
git archive 021189a scripts/native-app-lab | tar -xf - -C apps/vzctl-macos/.build/m0-tools
VZCTL_M0_LAB_DIR="$PWD/apps/vzctl-macos/.build/m0-tools/scripts/native-app-lab" \
  scripts/native-app-lab/measure-native.sh "$PWD/apps/vzctl-macos/.build/vzctl Native Beta.app" management
```

`scripts/native-app-lab/verify-profile-import.sh` prüft den Import über echte macOS-Dateidialoge in einer separaten signierten Testkopie. Optional akzeptiert der Test eine Tauri-Exportdatei mit einem verfügbaren Projekt, Sprache `deDE` und Theme `business-gray`. Er verwendet eine Kopie der Datei und einen eigenen REST-Testsocket.
