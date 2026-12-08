# M2-Entscheidung für X6 und xterm.js

Beide Werkzeuge können in der nativen Beta weiterverwendet werden. Die Abnahme lief am 2. Dezember 2026 mit dem signierten Release-Bundle auf einem Apple M1 Pro unter macOS 27.2.1. Die App erhielt ein eigenes, leeres Zustandsverzeichnis ohne Supervisor. Ein macOS-Sandboxprofil sperrte ausgehende IP-Verbindungen der App. WKWebView lud beide Seiten aus dem Bundle über `vzctl-embed://bundle/`. Der App-Code sperrt externe Webressourcen zusätzlich über eine WK-Inhaltsregel und die CSP der Seiten. Der Build benötigt die npm-Abhängigkeiten, der getestete Start keinen Entwicklungsserver.

### X6

**Weiter mit [#126](https://github.com/frankhildebrandt/vzctl/issues/126).** Im ersten Fenster ließ sich der Testknoten mit der Maus von (64, 64) nach (144, 128) ziehen. Swift zeigte die neue Position an. Nach dem Wechsel in ein zweites Werkzeugfenster und zurück blieb sie erhalten. Der Knoten des zweiten Fensters stand bei (64, 64).

Für die produktive Topologie stehen das Laden realer Stacks, das verlustfreie Schreiben von `hypernetwork.config.yaml` und der Rundlauf der Diagrammpositionen aus. Der Spike verschiebt einen einzelnen Knoten im Speicher.

### xterm.js

**Weiter mit [#125](https://github.com/frankhildebrandt/vzctl/issues/125).** Die Tastatureingaben `abc` und `def` erreichten jeweils die eigene Swift-Session und wurden über die Rückrichtung im zugehörigen Webterminal sichtbar. Der Treiber prüft den gerenderten Inhalt beider Terminals. Eine Fenstervergrößerung änderte die gemeldete Größe von 54 × 20 auf 62 × 24. Nach „Trennen“ im zweiten Webterminal meldete Swift „Beendet“ und die Webansicht „Getrennt“. Das erste Fenster nahm auch nach dem Schließen des zweiten die Eingabe `cab` an und zeigte das Echo.

Die Abnahme verwendet eine lokale Echo-Session. Für Console und Exec-TTY folgen das Weiterreichen über den Helper-Socket, Abbruch beim Ende des Gastprozesses und die Prüfung unter hoher Ausgabelast.

### Nachstellen

Ein grafisch angemeldeter Benutzer und die Bedienungshilfenfreigabe für das ausführende Terminal sind erforderlich. Der Treiber öffnet zwei frische Werkzeugfenster. Er sendet Tasten an die gestartete PID und prüft vor jedem Mausereignis, welcher Prozess den Zielpunkt empfängt.

```sh
apps/vzctl-macos/build-app.sh
app="$PWD/apps/vzctl-macos/.build/vzctl Native Beta.app"
codesign --verify --deep --strict "$app"
swiftc -warnings-as-errors scripts/native-app-lab/owned-app.swift scripts/native-app-lab/check-web-tools.swift -o /tmp/vz-check-web-tools
/tmp/vz-check-web-tools "$app"
```

Der [damalige WK-Integrationstest](https://github.com/frankhildebrandt/vzctl/blob/e67ae71/apps/vzctl-macos/Tests/NativeToolsKitTests/NativeToolTests.swift) prüft zusätzlich Nachrichtentyp, Fenster-, Projekt- und Sitzungszuordnung, externe Navigation und Handler-Abbau beim Schließen. Der [Fenstertest](../../scripts/native-app-lab/check-web-tools.swift) bedient die im Bundle ausgelieferten X6- und xterm.js-Bibliotheken.
