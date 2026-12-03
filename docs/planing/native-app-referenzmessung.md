# Tauri-Referenz für die native Mac-App

Die Messung verwendet die optimierte Tauri-App aus Commit `81ed86c`. Das Messbundle hat die Kennung `dev.vzctl.ui.measurement`. CLI und Supervisor stammen aus demselben Quellstand. Die App rendert in WKWebView und verwendet ihren regulären Rust-Proxy. Der Supervisor bedient ein eigenes Projekt mit vier deklarierten VMs und dem simulierten, laufenden Gast `edge-dmz/host`. Der Gast liefert einen Snapshot mit 400 Zeilen und danach 20 nummerierte SSE-Zeilen pro Sekunde.

## Nachmessen

Voraussetzungen sind ein Mac ab macOS 26, eine angemeldete grafische Sitzung, die Build-Werkzeuge des Projekts und die macOS-Bedienungshilfenfreigabe für das ausführende Terminal. Das Messwerkzeug öffnet nur Links in seinem eigenen Fenster. Die Messinstanz wird beim Start in den Vordergrund geholt. Ihr Fenster für den gesamten Lauf sichtbar lassen und beim nativen Vergleich dieselben Fensterbedingungen verwenden. Der Lauf beendet Test-App, Fixture und Test-Supervisor.

Vom Repository-Stamm aus ausführen. Für CLI und Supervisor gelten die Buildbefehle im [Laborhandbuch](native-app-labor.md).

```sh
cd apps/vzctl-ui
npm ci
CARGO_PROFILE_RELEASE_STRIP=none npm run tauri:build -- --bundles app \
  --config '{"identifier":"dev.vzctl.ui.measurement","productName":"vzctl Measurement"}'
cd ../..
scripts/native-app-lab/measure.sh \
  "$PWD/apps/vzctl-ui/src-tauri/target/release/bundle/macos/vzctl Measurement.app" 5
```

Der Build mit erhaltenen Symbolen umgeht einen Fehler beim Laden von Rust-Makros mit dem lokalen Xcode-27-Linker (`mis-aligned LINKEDIT string pool`). Die Optimierung bleibt auf Release. Die App kann parallel zur normalen Tauri-App installiert werden. Zum vollständigen Entfernen können das Messbundle sowie ausschließlich der Messkennung zugehörige Einträge unter `~/Library/WebKit`, `~/Library/Caches` und `~/Library/Preferences` gelöscht werden.

## Messpunkte

- **Startdauer in Millisekunden.** Vom Startaufruf an macOS bis zur geöffneten VM-Liste und einem bedienbaren Link auf `edge-dmz/host`. Der Treiber betätigt den Link zur VM-Liste und kontrolliert die URL der Webansicht und den VM-Link über Accessibility. Jeder Lauf startet einen neuen App-Prozess. Dateisystem- und WebKit-Caches bleiben warm.
- **Speicher in MiB.** Beim Erreichen der VM-Liste summiert der Treiber den physischen Footprint (`ri_phys_footprint`) von App und WebKit-Prozessen, deren verantwortliche PID zur Messinstanz gehört. Ein fehlender WebContent-Prozess führt zum Abbruch.
- **CPU in Prozent eines Kerns.** Der Treiber öffnet das Projekt, wählt die VM und öffnet ihre Live-Logquelle über die Projekt-Sidebar. Nach einer sichtbaren Zeile jenseits des aktuellen Server-Snapshots beginnt das zehnsekündige Messfenster. CPU-Zeit ist die Differenz aus User- und Kernelzeit der zugehörigen Prozesse, umgerechnet mit der Mach-Timebase und geteilt durch die verstrichene Zeit. Währenddessen läuft keine Accessibility-Abfrage. Der Treiber kontrolliert danach Prozesszuordnung und neue sichtbare Zeilen.
- **Wiederverbindung.** Nach der letzten CPU-Messung fragt der Treiber die höchste Lognummer beim Supervisor ab und startet diesen neu. Die Fixture verbindet sich mit dessen neuer Socket-Instanz. Der Treiber prüft acht Sekunden auf neuere UI-Zeilen und öffnet den Stream bei Bedarf erneut. Eine zusätzliche sichtbare Zeile jenseits eines weiteren Server-Snapshots bestätigt, dass die Live-Anzeige wieder fortschreitet.

## Referenzlauf

MacBookPro18,1 · Apple M1 Pro · 10 CPU-Kerne · 32 GiB · macOS 27.2.1 (26B131) · Xcode 27.2 (27B52) · Rust 1.96 · Node 26.13. Die Größen geben den gemeinsamen physischen Footprint der UI-Prozesse auf diesem Mac an. Kaltstart meint hier einen Prozessneustart mit dem gleichen Benutzerprofil.

Gemessen am 2. Dezember 2026 in fünf aufeinanderfolgenden Läufen mit demselben Labor. In jedem Lauf gehörten drei WebKit-Prozesse zur App. Der Startwert des ersten Laufs enthält den ersten Start der Messreihe.

| Lauf | VM-Liste bedienbar | App + WebKit | CPU bei Live-Logs | Sichtbare Lognummern vor/nach CPU-Fenster |
| --- | ---: | ---: | ---: | --- |
| 1 | 1.361 ms | 149,88 MiB | 40,60 % | 659 → 846 |
| 2 | 830 ms | 172,08 MiB | 41,23 % | 1.114 → 1.306 |
| 3 | 731 ms | 161,60 MiB | 40,55 % | 1.569 → 1.763 |
| 4 | 833 ms | 172,10 MiB | 40,13 % | 2.031 → 2.220 |
| 5 | 810 ms | 170,21 MiB | 41,33 % | 2.486 → 2.680 |
| **Median** | **830 ms** | **170,21 MiB** | **40,60 %** | |

**Neustart am Ende von Lauf 5.** Vor dem Stoppen stand der Test-Supervisor bei Zeile 2.701. Acht Sekunden nach dem Neustart zeigte die offene Logansicht weiterhin den alten Stand. Nach erneutem Öffnen der Quelle in der Projekt-Sidebar zeigte die App Zeile 2.849 und danach 2.890. Für #119 dient diese Bedienfolge als Vergleich. Die native App soll die Ausgabe selbstständig fortsetzen.

Die SHA-256-Werte identifizieren die verwendeten Binärdateien.

| Datei | SHA-256 |
| --- | --- |
| Tauri `vzctl-ui` | `dfab32ca57b96f8f522110eaf55230d246c03a43ab4b82b08ffda15f5103cb29` |
| `vzctl` | `02d0ef635a8d1da7aed2b6688dad61a6baf9140c25bb87a251c03fbb5a8b933f` |
| `vz-supervisor` | `9e3c3459a06ebbf6bef8885b8e24b4091ea1e370a9387ab8857ca0cd5e302046` |
