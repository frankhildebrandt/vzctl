# vzctl Native Beta

Die SwiftUI-App läuft ab macOS 26. Das Dashboard zeigt registrierte Projekte mit Stack- und Dienstzustand. **Projekt anlegen** schreibt eine `hypernetwork.config.yaml` in einen neuen Unterordner und registriert diesen beim Supervisor. **Ablage → Projektordner öffnen** öffnet vorhandene Stacks.

Ein Projekt in der Seitenleiste öffnet den Betrieb. **Plan** zeigt die geplanten Aktionen, **Diff** zusätzlich deren Gründe. Beide lesen den Maßnahmenplan über den REST-Endpunkt `/diff`. **Up**, **Apply** und **Down** zeigen vor dem Start den betroffenen Stack. **Stack entfernen** führt nach Bestätigung `down --purge` aus.

Die Job-ID, der letzte Fortschritt und das Log bleiben beim Wechsel zwischen Projekten, VM-Ansicht und Fenstern erhalten. Nach Verbindungsverlust fragt die App denselben Job erneut ab. Bei verlorenem Startbeleg oder entferntem Job zeigt sie den unklaren Ausgang. Das Apply-Journal kommt aus dem Supervisor und ist auch nach einem App-Neustart verfügbar. Eine aktive oder unlesbare Lease sperrt die Recovery. Fortsetzen und Abbrechen haben eigene Bestätigungen.

**Alle VMs** öffnet das Host-Inventar, **Virtuelle Maschinen** unter einem Projekt dessen VM-Liste. Jedes Fenster verwaltet seine VM und Logquelle. **⌘N** öffnet ein weiteres Fenster.

In der Detailansicht einer laufenden VM öffnet **Konsole öffnen** die serielle Konsole. **Shell öffnen** startet jeweils eine eigene interaktive `/bin/sh` über den Gast-Agenten mit `exec_tty`. Die Tabs behalten ihre Ausgabe beim Wechsel zwischen VMs und Live-Logs. **Ctrl-P Ctrl-Q** trennt die aktive Sitzung. Beim Schließen eines Projektfensters werden seine Sitzungen freigegeben.

Der Beta-Client hat die eigene Bundle-ID `dev.vzctl.ui.native-beta` und kann neben Tauri geöffnet werden.

Unter **Netze** stehen das Standardnetz und die zugeordneten VMs. Ein ausgewähltes Projekt begrenzt die Netzliste und öffnet **Container** für seinen Docker-Kontext. **Host → Images** zeigt den gemeinsamen Katalog, lokale Tags und das Log des zuletzt gestarteten Image-Jobs. Ein laufender Auftrag bleibt beim Seiten- oder Fensterwechsel unter derselben Job-ID sichtbar.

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

Der reproduzierbare [M3-App-Test](../../docs/planing/native-app-m3-abnahme.md) prüft Projektanlage, Navigation während Apply und Journal-Recovery in einem eigenen Labor.

Die Fensterabnahme verwendet eine laufende Wegwerf-VM mit angemeldeter serieller Shell. Der Prüfprozess benötigt die macOS-Bedienungshilfe und einen privaten Laborordner unter `/tmp`. Er prüft im signierten Fenster unter anderem Unicode-Einfügen, die PTY-Größe mit `stty size` und die Freigabe der TTY-Sockets.

```sh
swiftc -warnings-as-errors scripts/native-app-lab/check-web-tools.swift -o "$lab/check-web-tools"
"$lab/check-web-tools" "$app" "$lab/state" "$vm_id"
```
