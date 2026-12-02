# vzctl Native Beta

Die SwiftUI-App läuft ab macOS 26. Ihre Startansicht zeigt die VMs des Hosts. In der Seitenleiste lässt sich ein registriertes Projekt auswählen. **Ablage → Projektordner öffnen** öffnet einen Stack aus seinem Ordner. Jedes Fenster verwaltet seine VM, die Logquelle und deren Verbindung. **⌘N** öffnet ein weiteres Fenster. Über die Info-Schaltfläche lässt sich die Supervisor-Version prüfen.

Im Projektfenster öffnet **Topologie** den X6-Editor. Palette und Inspector bearbeiten Netze, VMs und Firewall-Regeln. **Speichern** schreibt die Projektdatei `hypernetwork.config.yaml` und das Layout in `.vzctl/diagram.json` über den Supervisor. Anschließend prüft `vzctl validate` die gespeicherte Konfiguration.

Der Beta-Client hat die eigene Bundle-ID `dev.vzctl.ui.native-beta` und kann neben Tauri geöffnet werden.

## Bauen und starten

Ab Repository-Stamm mit der Swift-6.2-Toolchain oder neuer ausführen.

```sh
swift test --package-path apps/vzctl-macos -Xswiftc -warnings-as-errors
npm ci --prefix apps/vzctl-ui
apps/vzctl-macos/build-app.sh
open 'apps/vzctl-macos/.build/vzctl Native Beta.app'
```

Das Skript baut ein lokal signiertes Release-Bundle. SwiftPM verwendet die libcurl des macOS-SDK. Node baut die lokalen Web-Werkzeuge aus dem eingecheckten npm-Lockfile. Für den Standardstart muss der Supervisor seinen Unix-Socket unter `~/Library/Application Support/vzctl/api.sock` anbieten.

**Werkzeuge → Web-Werkzeuge öffnen** (⌘⌥T) öffnet ein Testfenster mit X6 und xterm.js. Der Graph enthält einen verschiebbaren Knoten. Das Terminal gibt Eingaben lokal zurück. Jedes Werkzeugfenster hat eigene Sitzungen. Beide Werkzeuge funktionieren auch ohne Supervisor.

## Im Labor verwenden

Das [Referenzlabor](https://github.com/frankhildebrandt/vzctl/blob/81e6b43/docs/planing/native-app-labor.md) hat eigene Sockets. Einer neuen App-Instanz lässt sich der vom Labor ausgegebene Pfad direkt mitgeben.

```sh
open -n --env "VZCTL_STATE_DIR=$lab/state" --env "VZCTL_API_LISTEN=unix:$lab/state/api.sock" \
  'apps/vzctl-macos/.build/vzctl Native Beta.app'
```

Bei Loopback-TCP `VZCTL_API_LISTEN=tcp:127.0.0.1:PORT` und dasselbe `VZCTL_STATE_DIR` wie beim Supervisor setzen. Das dortige `api.token` authentifiziert die Verbindung. Das [REST-Protokoll](../../docs/specs/supervisor-rest-v1.md) beschreibt Antworten, Jobs und Ereignisse.


Die Fensterabnahme für die Topologie startet einen eigenen Supervisor und prüft zwei temporäre Projektkopien. Sie benötigt das gebaute App-Bundle, die Release-Binaries von CLI und Supervisor sowie die macOS-Freigabe für Bedienungshilfen. Der Treiber adressiert ausschließlich AX-Elemente seines eigenen Prozesses. Die Pfade der Binaries lassen sich mit `VZCTL_LAB_CLI_BIN` und `VZCTL_LAB_SUPERVISOR_BIN` setzen.

```sh
scripts/native-app-lab/check-topology.sh
```
