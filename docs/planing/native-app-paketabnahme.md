# Paketabnahme der nativen macOS-App

Am 2. Dezember 2026 prüfte ein frischer GitHub-Runner mit macOS 26.7.2 (25G332) auf arm64 die Pakete der Version `0.3.0-alpha4`. Der Paket-PR stand bei `2ae5a0b`, der getestete Zusammenführungsstand bei `55237febfad1b4e6c6598853cf840c5a7b650291`. [Protokoll des Paketlaufs](https://github.com/frankhildebrandt/vzctl/actions/runs/46989243389/job/143851356623)

| Prüfung | Beobachtung |
| --- | --- |
| Paketinhalte | Beide Varianten lieferten TAR-Archiv, PKG und DMG. Die Paketprüfung kontrollierte Programme, Lizenzen und App-Metadaten. |
| DMG-Erststart | Der Runner öffnete die native App direkt vom schreibgeschützten Disk-Image. macOS bestätigte Bundle-Pfad, Produktions-ID `dev.vzctl.ui`, erfolgreichen Start und reguläres Beenden. |
| Installation und Rückwechsel | Der macOS-Installer installierte nacheinander den nativen Kandidaten, das Tauri-Rückfallpaket und erneut den nativen Kandidaten. Bei jedem Schritt wurden beide App-Pfade, die ausführbare Datei und die Paketversion geprüft. |
| Betrieb nach jeder Installation | Alle drei LaunchAgents waren geladen. CLI und Supervisor antworteten. Das Beispielprojekt `edge-dmz` bestand die Validierung, und die SHA-256-Prüfsumme seiner `hypernetwork.config.yaml` blieb über alle drei Installationen identisch. |

Die Apps und Binärdateien wurden für diesen Lauf ad hoc signiert. Die PKGs waren unsigniert. Developer-ID-Signierung und Notarisierung bleiben unter #108 offen. Der Standardaufruf aus #202 baute anschließend die native App. DMG-Erststart, Installation, Rückwechsel zu Tauri und erneutes natives Upgrade bestanden auf macOS 26. [Paketlauf des Standardwechsels](https://github.com/frankhildebrandt/vzctl/actions/runs/47044706789/job/144041488103) Dieser Lauf belegt den Wechsel beider Oberflächen innerhalb derselben Paketversion.

Im [CI-Artefakt](https://github.com/frankhildebrandt/vzctl/actions/runs/46989243389/artifacts/15665731122) liegen sechs Pakete, Prüfsummen und die Installationsprotokolle. GitHub bewahrt dieses Artefakt bis zum 9. Dezember 2026 auf. Der [Testablauf im Repository](https://github.com/frankhildebrandt/vzctl/blob/2ae5a0b/scripts/smoke-package-runner.sh) ist reproduzierbar.

## Übernahme bestehender Projekte aus veröffentlichten Versionen

Am 3. Dezember wurden die veröffentlichten Tauri-Pakete `v0.2.0-alpha3` und `v0.3.0-alpha4` anhand ihrer SHA-256-Summen geprüft. Für jeden Lauf registrierte der aus dem Originalpaket entpackte Supervisor zwei Projekte in einer privaten Datenbank. Nach dem Beenden öffnete der neue Supervisor dieselbe Datenbank. In beiden Läufen blieben IDs, Namen, Pfade und Öffnungszeitpunkte identisch. Beide YAML-Dateien und beide Diagramme waren über die API und im Dateisystem bytegleich. Eine geänderte YAML, ein vertauschtes Diagramm und eine entfernte Registrierung führten im Gegentest zum erwarteten Fehler.

Für die Prüfung der Installerhooks verwendete der Upgrade-PR je einen frischen macOS-Runner pro Ausgangsversion. [Upgrade-PR](https://github.com/frankhildebrandt/vzctl/pull/169)

Der erste Runner installierte das native Paket erfolgreich über Alpha 3. Danach lehnte die neue CLI alle vier VMs im Originalprojekt ab, weil das exportierte Schema den dokumentierten Schlüssel `dataDisk` nicht kannte. Außerdem meldete `jq` beim Lesen der installierten `VERSION.json` fehlende Rechte. Der frühere Shell-Test lief nach diesem Fehler weiter. [Protokoll des Alpha-3-Upgrades](https://github.com/frankhildebrandt/vzctl/actions/runs/46997154740/job/143890096635)

Die korrigierte CLI validierte die unveränderten Beispiele aus beiden Release-Tags. Ein Bytevergleich mit den jeweiligen Git-Objekten bestätigte beide YAML-Dateien. Der Rust-Writer und der gemeinsame Topologieeditor behalten den vorhandenen Schlüssel bei einer Größenänderung bei. Das gleichzeitige Setzen von `disk` und `dataDisk` führt zu einem Fehler. Diese Prüfung betrifft die Projektdateien. Bestehende VM-Datenträger waren kein Teil des Tests.

PKG und TAR liefern `VERSION.json` jetzt mit Modus `0644`. Der Pakettest prüft die Rechte in beiden Artefakten. Bei fehlenden Metadaten oder einer falschen Paketvariante brach die neue Installationsprüfung in beiden Gegenproben mit Exitcode 1 ab.

Mit der Korrektur in `65a7c9f` bestanden am 3. Dezember beide Installerläufe auf macOS 26.7.2 (25G332), arm64. Getestet wurde der Zusammenführungsstand `66d0cac`. Jeder Runner installierte das per SHA-256 geprüfte Tauri-Originalpaket und registrierte zwei Projekte. Anschließend installierte er nacheinander den nativen Kandidaten, das Tauri-Rückfallpaket und erneut den nativen Kandidaten, jeweils in Version `0.3.0-alpha4`. Nach jedem Wechsel antworteten CLI und Supervisor. Projekt-IDs, Namen, Pfade und Öffnungszeiten blieben erhalten. YAML und Diagramm beider Projekte waren im Dateisystem und über die API bytegleich. Das VM-Inventar war leer. [Lauf ab Alpha 3](https://github.com/frankhildebrandt/vzctl/actions/runs/47006240294/job/143935668967) · [Lauf ab Alpha 4](https://github.com/frankhildebrandt/vzctl/actions/runs/47006240294/job/143935669044)

Die Kandidaten-Apps waren ad hoc signiert, die Kandidaten-PKGs unsigniert. Die Prüfung mit Developer ID, Notarisierung und Gatekeeper bleibt unter [#108](https://github.com/frankhildebrandt/vzctl/issues/108) offen. Der Integrationsstand `ebc7c4e` in #190 hat einen eigenen Paketlauf. Auf seinen erfolgreichen Paket-Smoke folgen beide historischen Upgrade-Jobs. [Paketlauf für #190](https://github.com/frankhildebrandt/vzctl/actions/runs/47027291883)

## Rückwechsel mit `make install`

Am 3. Dezember 2026 wurde der Make-Aufruf auf macOS 27.2.1 (26B131, arm64) mit ad hoc signierten Test-Apps in einem temporären `Applications` geprüft. Auf `b968a63` blieben beim Wechsel von Native zu Tauri `Contents/MacOS/vzctl-macos` und `Contents/Resources/NativeEmbeds` zurück. Bei einem Tauri-Update blieb die entfernte Ressource `obsolete.css` liegen. In beiden Fällen endete `codesign --verify --deep --strict` mit Exitcode 1.

Mit der gemeinsamen Kopierroutine für Makefile und PKG-Hook entsprach das Ziel in beiden Fällen der Tauri-Quelle (`diff -qr` und Signaturprüfung jeweils Exitcode 0). Ein simulierter Kopierabbruch nach dem Schreiben einer Teildatei ließ die native App intakt. Beim simulierten Fehler beim Umbenennen wurde sie wiederhergestellt. Beide Fehlerversuche hinterließen nur die ursprüngliche, gültig signierte App. Reproduzierbar mit `python3 scripts/test-package-macos.py -v -k test_make_install`. Die Agent-Verwaltung übernimmt im Test ein Platzhalter.

## LibYAML in den nativen Paketen

Auf macOS 27.2.1 arm64 fehlte im bisherigen nativen Bundle der eigene Lizenztext für das C-Target von Yams 6.2.2. Die Quelle des Hinweises ließ sich in allen vier von Yams übernommenen LibYAML-Ständen auf denselben Git-Blob `3d82c281ee8ceb45368153139f5935bd8d39c816` zurückführen. [Originaltext](https://github.com/yaml/libyaml/blob/acd6f6f014c25e46363e718381e0b35205df2d83/License) · [Herkunft im Paketvertrag](../specs/macos-packaging-v1.md#drittanbieter-lizenzen-und-corresponding-source)

Am 3. Dezember 2026 war die separat mitgelieferte Datei in beiden ad hoc signierten App-Bundles bytegleich zum Original. Die Prüfung des lokalen `0.3.0-alpha4`-Entwicklungspakets verglich die Lizenzsammlungen im TAR, im entpackten PKG und im schreibgeschützt eingehängten DMG. Auch beide ausgepackten App-Kopien bestanden die Signaturprüfung. Ein Gegentest ersetzte die LibYAML-Datei in allen Kopien durch denselben falschen Text. Der Prüfer erkannte den Fehler beim Vergleich mit dem Original. Alle 23 isolierten Pakettests bestanden. Für diese Prüfung wurde kein Paket installiert. [Paketprüfer](../../scripts/check-package-macos.sh) · [Regressionstest](../../scripts/test-package-macos.py)

## Standardaufruf und Rückfallpaket

Am 3. Dezember 2026 baute der Umstellungsbranch auf macOS 27.2.1 arm64 mit ungesetztem `PACKAGE_UI` die native Produktions-App und drei Pakete mit der Endung `-native`. Am Tauri-Bundlepfad lag beim Bau keine App. Verwendet wurde das normale Make-Paketrezept mit vorhandenen Vendor-Binaries (`make -o vendor package`). Danach erzeugte `PACKAGE_UI=tauri-compat` die drei Rückfallartefakte für dieselbe Version.

Die Release-Prüfung mit ungesetztem `PACKAGE_UI` entpackte beide PKGs, prüfte die beiden TARs und hängte beide DMGs schreibgeschützt ein. Beide Varianten meldeten `0.3.0-alpha4` und die Bundle-ID `dev.vzctl.ui`. Native enthielt `vzctl-macos`, der Rückfall `vzctl-ui`. Alle sechs Prüfsummen, beide App-Signaturen und die Prüfungen der Lizenzdateien bestanden. Das Entwicklungsprofil verwendete Ad-hoc-App-Signaturen und unsignierte Installer. Die Pakettests bestanden in 25 isolierten Fällen. [Release-Prüfer](../../scripts/package-release-macos.sh) · [Pakettests](../../scripts/test-package-macos.py)
