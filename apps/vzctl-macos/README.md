# vzctl Native Beta

Die SwiftUI-App läuft ab macOS 26. Ihre Startansicht zeigt die VMs des Hosts. In der Seitenleiste lässt sich ein registriertes Projekt auswählen. **Ablage → Projektordner öffnen** öffnet einen Stack aus seinem Ordner. Jedes Fenster verwaltet seine VM, die Logquelle und deren Verbindung. **⌘N** öffnet ein weiteres Fenster. Über die Info-Schaltfläche lässt sich die Supervisor-Version prüfen.

Der Beta-Client hat die eigene Bundle-ID `dev.vzctl.ui.native-beta` und kann neben Tauri geöffnet werden.

**VM erstellen** legt im Projekt eine Deklaration an. Der nächste Stack-Apply erstellt ihr Bundle. Unter **Alle VMs** lässt sich eine eigenständige VM aus einem versiegelten Image erstellen. **VM verwalten** bietet Lifecycle, Ressourcen, Mounts, Dienste, serielles Log und Inspect. Beim Ersetzen einer vorhandenen VM wird das alte Bundle nach Bestätigung gelöscht. Bei einer deklarierten VM übernimmt der nächste Stack-Apply die Neuanlage.

Ressourcen und Mounts einer deklarierten VM werden zuerst in der Projektdatei gespeichert und dann auf ihr vorhandenes Bundle angewendet. Gleichzeitige Änderungen derselben Deklaration erkennt der Editor an ihrer Revision. Live-Logs verwenden die vom Gast veröffentlichten Quellen und die im Projekt deklarierten Journald-Units. VM-Verwaltung benötigt App, Supervisor und CLI aus demselben Stand.

## Bauen und starten

Ab Repository-Stamm mit der Swift-6.2-Toolchain oder neuer ausführen.

```sh
swift test --package-path apps/vzctl-macos -Xswiftc -warnings-as-errors
apps/vzctl-macos/build-app.sh
open 'apps/vzctl-macos/.build/vzctl Native Beta.app'
```

Das Skript baut ein lokal signiertes Release-Bundle. SwiftPM und die mit dem macOS-SDK ausgelieferte libcurl genügen. Für den Standardstart muss der Supervisor seinen Unix-Socket unter `~/Library/Application Support/vzctl/api.sock` anbieten.

## Im Labor verwenden

Das [Referenzlabor](https://github.com/frankhildebrandt/vzctl/blob/81e6b43/docs/planing/native-app-labor.md) hat eigene Sockets. Einer neuen App-Instanz lässt sich der vom Labor ausgegebene Pfad direkt mitgeben.

```sh
open -n --env "VZCTL_STATE_DIR=$lab/state" --env "VZCTL_API_LISTEN=unix:$lab/state/api.sock" \
  'apps/vzctl-macos/.build/vzctl Native Beta.app'
```

Bei Loopback-TCP `VZCTL_API_LISTEN=tcp:127.0.0.1:PORT` und dasselbe `VZCTL_STATE_DIR` wie beim Supervisor setzen. Das dortige `api.token` authentifiziert die Verbindung. Das [REST-Protokoll](../../docs/specs/supervisor-rest-v1.md) beschreibt Antworten, Jobs und Ereignisse.

Für den nativen UI-Test mit zwei Projekten werden die M0-Laborskripte, Release-Builds von Supervisor und CLI sowie das signierte App-Bundle benötigt. Der Test bedient die Fenster per macOS-Bedienungshilfen. Er prüft die Projektdateien, VM-Manifeste, Dienstaktionen und die verbundenen Logstreams.

```sh
mkdir -p apps/vzctl-macos/.build/m0-tools
git archive 021189a scripts/native-app-lab | tar -xf - -C apps/vzctl-macos/.build/m0-tools
VZCTL_M0_LAB_DIR="$PWD/apps/vzctl-macos/.build/m0-tools/scripts/native-app-lab" \
  scripts/native-app-lab/measure-native.sh "$PWD/apps/vzctl-macos/.build/vzctl Native Beta.app" management
```
