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

## Projektbetrieb für #128

Am 3. Dezember 2026 schlossen am privaten Supervisor auf macOS 27.2.1 vier REST-Jobs erfolgreich ab. Die Prüfung verwendete die Beta-Basis `bf0942b` und einen validierten Stack mit einer deklarierten VM. Beide Up-Aufträge registrierten einen eigenen `sleep`-Prozess per `helper.hello`. Down und Purge liefen durch die Rust-CLI und den Supervisor. Das Labor prüfte die tatsächlichen Signale an den beiden Prozessen. Ein Gastbetriebssystem wurde dafür nicht gebootet.

Der Fensterschritt auf macOS 26 wiederholte den Ablauf am PR-Stand `8c374f0`. Das signierte Fenster zeigte für jede Bestätigung eine neue Job-ID, „Abgeschlossen“, die Stackphase und den passenden VM-Zähler. Vor jeder Bestätigung war die Liste der Workeraufrufe unverändert. Ein separater Fensterschritt brach Down und Purge jeweils ab und bestätigte, dass der Worker dafür keinen Auftrag erhielt. [Runner-Protokoll](https://github.com/frankhildebrandt/vzctl/actions/runs/47000866308/job/143892819195) · [Prüftreiber](../../scripts/native-app-lab/measure-lifecycle.swift)

| Auftrag | Job-ID im lokalen Socketlauf | Job-ID im macOS-26-Fensterlauf | Geprüftes Ergebnis |
|---|---|---|---|
| Up | `3166f601-ddba-41a8-8b88-627ef1d4774d` | `2624fcff-5fae-4220-b272-9a290199065a` | `cycle/web` wechselte im Inventar von `stopped` auf `running`. |
| Down | `424e0a5c-75be-48b2-a187-39eadf8dedeb` | `f132d842-725c-4e26-b856-4054b1cf7e6e` | SIGTERM beendete den ersten Laborprozess. Manifest und Testdisk waren bytegleich, die VM stand im Inventar auf `stopped`. |
| Up | `a6ffa402-2d4f-44c9-bbdb-ea4a19251c9c` | `99de5fc9-31dd-4ae8-ace0-39904f496b98` | Das erhaltene Bundle erschien mit dem zweiten Laborprozess wieder als `running`. |
| Purge | `883ba7d2-d0f2-421d-9726-76d85f9f8227` | `8dbf0701-7c2d-499a-81ce-4d5b060e38b5` | SIGKILL beendete den zweiten Laborprozess. Nur `cycle/web` verschwand aus dem Inventar und sein Bundle aus dem Dateisystem. |

Nach jedem Job prüfte der Treiber Job-ID, Jobart, Ergebnis, Stackphase und die vollständige Argumentliste. Auf `up` bzw. `down` folgten `-C <registrierter Projektpfad> --format json --progress plain`. Nur der vierte Aufruf enthielt zusätzlich `--purge`. Die Registrierung und die Quelldateien beider Projekte blieben erhalten. Die Kontroll-VMs `edge-dmz/web` und `cycle/unmanaged` blieben gestoppt und ihre Bundles bytegleich. Der Stackstatus führt die weiterhin deklarierte VM auch nach Purge als gestoppt. Das separate VM-Inventar und der Dateivergleich belegen ihre Entfernung.

Der fensterlose Lauf lässt sich mit den gebauten Debug-Binärdateien wiederholen.

```sh
VZCTL_LAB_SUPERVISOR_BIN="$PWD/daemon/.build/debug/vz-supervisor" \
VZCTL_LAB_CLI_BIN="$PWD/target/debug/vzctl" \
  scripts/native-app-lab/measure-native.sh --probe lifecycle
```

Im ersten integrierten Fensterlauf auf `bf0942b` erreichte der Journaltest die Ingress-Controls und lief bei „Gestoppt“ in einen Timeout. Sein Treiber erwartete deutschen Text und startete die App in der Systemsprache. Lokal lieferte das Journal-Labor `phase=down`, `fixture/stopped` und `checks=skipped`. Bei englischer Systemsprache ergab die Sprachprobe mit den echten App-Einstellungen „Stack · Stopped“, mit der prozesslokalen Vorgabe `deDE` dagegen „Stack · Gestoppt“. Der Treiber setzt die Sprache beim Start, prüft den REST-Ausgangszustand und liest den vollständigen Text am Phasenfeld. Das ursprüngliche Protokoll enthält den vom Runner angezeigten Text nicht. [Betroffener Actions-Job](https://github.com/frankhildebrandt/vzctl/actions/runs/46995846697/job/143874914130)

Im Dashboard scheiterte der macOS-26-Lauf von `8c374f0` beim Abbruch von „Projekt vergessen“ mit AX-Fehler `-25205`. Die vorangehende Ordnerwahl und die Anzeige des registrierten Projekts unter „Zuletzt geöffnet“ waren erfolgreich. [Runner-Protokoll](https://github.com/frankhildebrandt/vzctl/actions/runs/47000866308/job/143892819195) · [Dashboard-Treiber](../../scripts/native-app-lab/check-workspace.swift)
