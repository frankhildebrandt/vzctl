# M1-Abnahme der nativen macOS-App

Die native Beta öffnet Projekte und zeigt VM-Inventar, Details und Live-Logs über denselben Supervisor wie Tauri. Für den Vergleich lief auf dem Mac tatsächlich das signierte Release-Bundle. CLIs, Supervisor, Testdaten und Messpunkte entsprechen dem [Tauri-Referenzlauf](https://github.com/frankhildebrandt/vzctl/blob/021189a56b650a23a16267d1980d7a2f5b6a856e/docs/planing/native-app-referenzmessung.md).

## Entscheidung

Die Betriebsansichten können auf dieser Basis weitergebaut werden. Die Beta erhält Fensterzustand und Live-Logs über einen Ausfall hinweg. Im gleichen Log-Szenario sank der mediane Speicherbedarf von 170,21 auf 37,16 MiB. Der Test umfasst den Projekt- und Logablauf. Für Terminal, Topologie und Release-Pakete gelten die eigenen späteren Abnahmen.

## Messwerte

| Lauf | VM-Liste bedienbar | App + WebKit | CPU bei Live-Logs | Sichtbare Lognummern vor/nach CPU-Fenster |
| --- | ---: | ---: | ---: | --- |
| 1 | 518 ms | 37,38 MiB | 26,58 % | 430 → 604 |
| 2 | 613 ms | 37,14 MiB | 26,45 % | 670 → 843 |
| 3 | 588 ms | 37,33 MiB | 26,42 % | 906 → 1.073 |
| 4 | 677 ms | 37,14 MiB | 26,50 % | 1.134 → 1.304 |
| 5 | 617 ms | 37,16 MiB | 26,29 % | 1.365 → 1.536 |

| Median aus fünf Läufen | Tauri | Native Beta | Veränderung |
| --- | ---: | ---: | ---: |
| VM-Liste bedienbar | 830 ms | 613 ms | −26,1 % |
| Physischer Footprint | 170,21 MiB | 37,16 MiB | −78,2 % |
| CPU bei 20 Logzeilen/s | 40,60 % | 26,45 % | −34,9 % |

Tauri nutzte drei zugeordnete WebKit-Prozesse. Bei der nativen Beta waren es in allen fünf Läufen null.

## Funktionsabnahme

- **Ausfall und Wiederverbindung.** Während der Anzeige von `edge-dmz/host` fiel der Test-Supervisor aus. Die native App zeigte den Offlinezustand. Nach weiteren vier Sekunden startete der Treiber den Supervisor. Bei unverändertem Fenster und ohne manuelle Aktion stieg die sichtbare Lognummer von 1.603 auf 1.664 und 1.705. Die Fixture zählte genau einen aktiven Stream. Die sichtbaren Zeilennummern waren eindeutig. Tauri benötigte im Referenzlauf ein erneutes Öffnen der Quelle.
- **Gestoppte VM.** Der eigene Laborgast `edge-dmz/web` war vor und nach dem Supervisor-Neustart im echten VM-Inspect als `stopped` registriert.
- **Zwei Fenster.** Das erste Fenster zeigte `edge-dmz/host`, ein mit ⌘N geöffnetes zweites Fenster `edge-alt/host`. Sichtbare Logzeilen mit unterschiedlichen Inhalten stiegen gleichzeitig an. Der Wechsel des zweiten Fensters ins erste Projekt beendete dessen bisherigen Stream. Zurück im zweiten Projekt lief dort wieder genau ein Stream mit eindeutigen Zeilen. Nach dem Schließen des zweiten Fensters zählten die beiden Quellen einen bzw. null Streams. Im ersten Fenster lief die Ausgabe weiter.

## Versuchsaufbau

MacBookPro18,1, Apple M1 Pro mit 10 CPU-Kernen und 32 GiB RAM, macOS 27.2.1 (26B131), 2. Dezember 2026. Beide Apps liefen im Vordergrund. Pro Durchlauf wurde die App mit neuem Prozess und warmen System-Caches gestartet. Während der fünf Läufe war ein Projekt mit vier deklarierten VMs und dem simulierten Gast `edge-dmz/host` registriert. Sein Stream liefert einen Snapshot mit 400 Zeilen und anschließend 20 nummerierte SSE-Zeilen pro Sekunde.

- **Startdauer.** Von der Startanforderung an macOS bis zur bedienbaren Zeile der Test-VM in der globalen VM-Liste. Diese Liste ist in der nativen Beta das Startfenster. In Tauri öffnet der Referenztreiber sie vom Dashboard.
- **Speicher.** Physischer Footprint zum Zeitpunkt der bedienbaren VM-Liste. Mitgezählt werden die App und die WebKit-Prozesse, für die sie verantwortlich ist.
- **CPU.** User- und Kernelzeit dieser Prozesse über zehn Sekunden, in Prozent eines CPU-Kerns. Das Fenster beginnt erst, wenn die App eine neuere Zeile als den aktuellen Server-Snapshot darstellt. Innerhalb des Messfensters erfolgen keine Accessibility-Abfragen.

## Nachmessen

Die passenden Release-Binaries für CLI und Supervisor bauen. Die Schritte stehen im [M0-Laborhandbuch](https://github.com/frankhildebrandt/vzctl/blob/021189a56b650a23a16267d1980d7a2f5b6a856e/docs/planing/native-app-labor.md). Das Terminal braucht unter macOS die Freigabe für Bedienungshilfen. Das Testfenster während des Laufs sichtbar lassen.

```sh
apps/vzctl-macos/build-app.sh
scripts/native-app-lab/measure-native.sh "$PWD/apps/vzctl-macos/.build/vzctl Native Beta.app" 5
```

Für einen Checkout ohne den M0-Labor-PR kann man die dort geprüfte Fassung unter `.build` bereitstellen. Anschließend den Messbefehl oben ausführen.

```sh
m0="$PWD/apps/vzctl-macos/.build/m0-tools"
mkdir -p "$m0"
git archive 021189a56b650a23a16267d1980d7a2f5b6a856e scripts/native-app-lab | tar -xf - -C "$m0"
export VZCTL_M0_LAB_DIR="$m0/scripts/native-app-lab"
```

Der Treiber legt sein Labor unter `/tmp` an. Nach den fünf Läufen ergänzt er einen als gestoppt registrierten Gast und ein zweites Projekt mit eigenem Log-Publisher. Beide Fenster und alle Hilfsprozesse gehören zur Messung. Der Treiber entfernt den Laborzustand am Ende.

## Identität der Binärdateien

| Datei | SHA-256 |
| --- | --- |
| Native Beta `vzctl-macos` | `bfe0b2d44c0f83d4a19a6aa44da2a719ce23acd29db24b4b059a1549be9d296d` |
| `vzctl` | `02d0ef635a8d1da7aed2b6688dad61a6baf9140c25bb87a251c03fbb5a8b933f` |
| `vz-supervisor` | `9e3c3459a06ebbf6bef8885b8e24b4091ea1e370a9387ab8857ca0cd5e302046` |
