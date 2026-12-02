# M3-Abnahme des nativen Projektbetriebs

Der App-Test für #121 bedient das signierte SwiftUI-Release-Bundle über die macOS-Bedienungshilfen. Ein separat gestarteter Supervisor verarbeitet die HTTP-Aufträge und führt sein eigenes SQLite-Journal. Der Fixture-Worker liefert VM- und Dienstzustände und hält den Apply an einem definierten Schritt an. Die M0-Sandbox beschränkt seine Dateizugriffe und Sockets auf das temporäre Labor.

## Beobachtungen am 2. Dezember 2026

- Die App zeigte den gestoppten Stack mit pausierten Gastprüfungen. Plan und Diff zeigten den geplanten VM-Start und seinen Grund. Der Purge-Dialog wurde abgebrochen.
- Nach genau einem bestätigten Apply zeigte die App die Job-ID `78e5f936-f715-4e24-aca3-fb6449f2d1b1`. Der echte Job-Endpunkt meldete für diese ID `running` bei 25 %. Nach dem Wechsel zum Dashboard und zurück waren dieselbe ID und das Phasenlog sichtbar. Apply blieb gesperrt.
- Der Worker meldete die geplante Unterbrechung im Schritt `ensure_nets`. Die App zeigte den Fehler, die Lease und die Warnung des simulierten Diensts in einer laufenden VM. Resume und Abort waren gesperrt.
- Nach Ablauf der Labor-Lease wurde Resume explizit bestätigt. Der Supervisor lehnte die geänderte Konfiguration ab. Der erste Abort-Dialog wurde geschlossen, der zweite bestätigt. Der Supervisor schloss das Journal. Der Worker zählte exakt `apply`, `resume`, `abort`, jeweils einmal.
- Die App legte `native-created/hypernetwork.config.yaml` an und öffnete das registrierte Projekt. `vzctl validate` meldete null Fehler und Exitcode 0.
- Alle 27 Swift-Tests bestanden. Die Socket-Tests prüfen zusätzlich verlorene Startantworten, nicht mehr vorhandene Job-IDs, vorübergehend erfolglose Jobabfragen und einen Lease-Wechsel während der Bestätigung. App und Supervisor wurden mit `-warnings-as-errors` gebaut. Die Bundle-Signatur wurde mit `codesign --verify --strict` geprüft.

SHA-256 des getesteten App-Binarys ist `0197e48516899ddbe40eebb75aed8fcde467e9a032a59a69f1fad20e73b300fe`.

## Nachmessen

Ab Repository-Stamm mit macOS 26 oder neuer und freigegebenen Bedienungshilfen ausführen.

```sh
cargo build --locked --release -p vzctl
swift build --package-path daemon -c release --product vz-supervisor -Xswiftc -warnings-as-errors
swift test --package-path apps/vzctl-macos -Xswiftc -warnings-as-errors
apps/vzctl-macos/build-app.sh

m0="$PWD/apps/vzctl-macos/.build/m0-tools"
mkdir -p "$m0"
git archive 021189a scripts/native-app-lab | tar -xf - -C "$m0"
VZCTL_M0_LAB_DIR="$m0/scripts/native-app-lab" \
  scripts/native-app-lab/measure-native.sh "$PWD/apps/vzctl-macos/.build/vzctl Native Beta.app" operations
```

Der Treiber legt einen frischen State an und entfernt ihn nach dem Lauf. Für die Mutationen verwendet er ausschließlich den Fixture-Worker. Die gebaute Rust-CLI validiert am Ende die von der App erzeugte Projektdatei.
