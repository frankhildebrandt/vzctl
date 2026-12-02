# Abnahme der integrierten macOS-Beta

## Messaufbau

Am 2. Dezember 2026 lief das signierte Release-Bundle auf einem MacBook Pro `MacBookPro18,1` mit Apple M1 Pro, 10 CPU-Kernen, 32 GiB RAM und macOS 27.2.1 (26B131). Für alle fünf Starts wurde dieselbe signaturgeprüfte Kopie verwendet. Die Beta lief im Vordergrund. Für dieses Zeitfenster waren keine weiteren GUI-Abnahmen eingeplant. Die anfängliche Systemlast betrug 4,35 / 6,81 / 10,67 über 1 / 5 / 15 Minuten. Der Rechner war kein exklusiver Benchmark-Host.

Das private M0-Labor enthielt `edge-dmz` mit vier deklarierten VMs. Die CLI und der Supervisor waren echte Release-Binaries aus der VM-Verwaltung. Ein Gast-Publisher simulierte einen Snapshot mit 400 Zeilen und anschließend 20 nummerierte SSE-Zeilen pro Sekunde. Die Tauri-Referenz und die M1-Messung benutzten frühere CLI- und Supervisor-Builds. Projekt, Loglast, Hardware und Messpunkte sind vergleichbar. [Tauri-Referenz](native-app-referenzmessung.md) · [M1-Abnahme](native-app-m1-abnahme.md)

- **Startdauer** umfasst den neuen Prozess, das Öffnen der VM-Liste vom Dashboard und eine bedienbare Zeile für `edge-dmz/host`. Dateicaches blieben warm. Die Tauri-Referenz benötigte diesen Navigationsschritt ebenfalls. Das frühere M1-Bundle startete direkt mit der Liste.
- **Speicher** ist der physische Footprint von App und eindeutig zugeordneten WebKit-Prozessen, sobald die VM-Zeile bedienbar ist.
- **CPU** ist die User- und Kernelzeit der UI-Prozesse während zehn Sekunden mit laufendem Logstrom, in Prozent eines CPU-Kerns. Vor und nach dem Zeitfenster wurden neue sichtbare Zeilen kontrolliert. Topologie-Editor und Terminal waren währenddessen geschlossen.

| Prüfobjekt | SHA-256 |
| --- | --- |
| Signiertes `vzctl-macos`, Bundle-ID `dev.vzctl.ui.native-beta` | `fbff5ad1d276b760d291a4ee722a452c5b4fdf1413a46a0a4180b95adb10cab5` |
| `vzctl` | `9ea79dad538233e5b2ec36e7fc983866167eaa9b50af5c7252a2af089f2e8848` |
| `vz-supervisor` | `6418f87caf4517ce94025122c3e4a1f2739ad70e08669f7e8230de598c8819c1` |

## Fünf Starts und Live-Loglast

| Lauf | VM-Liste bedienbar | App + WebKit | CPU bei 20 Zeilen/s | WebKit-Prozesse | Sichtbare Lognummern vor/nach CPU-Fenster |
| --- | ---: | ---: | ---: | ---: | --- |
| 1 | 827 ms | 45,31 MiB | 24,74 % | 0 | 436 → 610 |
| 2 | 754 ms | 45,00 MiB | 24,58 % | 0 | 675 → 849 |
| 3 | 727 ms | 45,09 MiB | 23,88 % | 0 | 913 → 1.090 |
| 4 | 794 ms | 45,25 MiB | 29,50 % | 0 | 1.154 → 1.328 |
| 5 | 805 ms | 45,27 MiB | 24,49 % | 0 | 1.395 → 1.569 |

| Median aus fünf Läufen | Tauri M0 | Native M1 | Integrierte Beta | Integrierte Beta gegenüber Tauri |
| --- | ---: | ---: | ---: | ---: |
| VM-Liste bedienbar | 830 ms | 613 ms | **794 ms** | −4,3 % |
| Physischer Footprint | 170,21 MiB | 37,16 MiB | **45,25 MiB** | −73,4 % |
| CPU bei 20 Zeilen/s | 40,60 % | 26,45 % | **24,58 %** | −39,5 % |

Die integrierte Beta brauchte im Median 124,96 MiB weniger physischen Speicher und 16,02 Prozentpunkte weniger CPU als Tauri. Der Startunterschied von 36 ms ist klein gegenüber der Streuung der fünf Einzelstarts. Bei Tauri gehörten drei WebKit-Prozesse zur Messinstanz. Diese Messung beschreibt den VM-/Log-Ablauf mit geschlossenem Terminal und Editor.

## Wiederverbindung, Fenster und Abbau

Nach den fünf Starts ergänzte der Treiber die gestoppte Fixture-VM `edge-dmz/web`. Beim Supervisor-Ausfall zeigte das bestehende Fenster den Offlinezustand. Nach weiteren vier Sekunden startete der Treiber den Supervisor neu. Ohne Bedienaktion stieg die sichtbare Lognummer von **1.631** über **1.697** auf **1.735**. Es lief genau ein Stream mit eindeutigen sichtbaren Zeilennummern. Der unabhängige VM-Inspect meldete vor und nach dem Ausfall `stopped`. Tauri hatte im Referenzlauf ein erneutes Öffnen der Quelle verlangt.

Im ersten Fenster liefen die Logs von `edge-dmz/host`, im zweiten die von `edge-alt/host`. Beide Quellen lieferten unterscheidbare, fortlaufende Daten. Beim Projektwechsel im zweiten Fenster sank die Zahl der zugehörigen aktiven Streams auf 0, während das erste Fenster seinen Stream behielt. Nach Rückkehr und anschließendem Schließen des zweiten Fensters zählten die Quellen erneut **1 / 0**. Die Ausgabe im ersten Fenster lief weiter.

Der vollständige Treiber endete mit Exitcode 0. Das temporäre Messlabor `/tmp/vzn-qTdxwg` und beide Supervisor-Sockets waren danach entfernt. Die separate signierte Messkopie wurde abgebaut. Sämtliche VM-Zustände in diesem Messlauf kamen aus privaten Fixtures.

## Projekt-Debug und Topologie

Im selben signierten Build wurde `edge-dmz` im Projekt-Debug geöffnet. Nach dem geladenen Leerzustand zeigte der Wechsel zur Topologie das Netz `10.80.1.0/24`, `Host: web` und die Verbindung `via router` im sichtbaren Ausschnitt des X6-Canvas. Dieser Wechsel gelang zweimal im selben Fenster. Projekt-YAML und Diagrammdatei waren nach beiden Durchgängen bytegleich zum Anfang. Der Test beendete seine App-Instanz und baute sein M0-Labor ab. [Fenstertest](../../scripts/native-app-lab/check-debug-topology.swift)

## Wiederholen

Mit lokal gebauten Release-Binaries für CLI und Supervisor die beiden Prüfungen nacheinander vom Repository-Stamm aus starten. Für Binärdateien außerhalb der üblichen Buildpfade `VZCTL_LAB_CLI_BIN` und `VZCTL_LAB_SUPERVISOR_BIN` auf deren absolute Pfade setzen. Die grafische Sitzung und der Messtreiber benötigen Bedienungshilfe-Zugriff.

```sh
app="$PWD/apps/vzctl-macos/.build/vzctl Native Beta.app"
scripts/native-app-lab/measure-native.sh "$app" 5
swift scripts/native-app-lab/check-debug-topology.swift "$app"
```
