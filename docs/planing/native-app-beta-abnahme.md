# Abnahme der integrierten macOS-Beta

## Entscheidung zum Standardwechsel am 3. Dezember 2026

**VM-Ersatz bestanden. Die sichtbare Prüfung der englischen Log-Lesepause ist offen.** Auf macOS 26 bestand der instanzgebundene VM-Ersatz mit `c50bb41`. Dieser Stand hat denselben Produktcode und denselben Fenstertreiber wie `866f432` aus #190. Die 39 Fälle aus M0 haben Einzelbelege. Beide Clients öffneten dieselben Projekte und verfolgten denselben laufenden Job bis zum Ende. Der Worker erhielt genau einen Apply. [Fensternachweis zum VM-Ersatz](https://github.com/frankhildebrandt/vzctl/actions/runs/47042087556/job/144032684982#step:13:1) · [Funktionsmatrix](native-app-funktionsmatrix.md)

Im gemeinsamen Fensterlauf bestanden auch ⌘Q mit zwei ungespeicherten Projekten und die Einstellungen. Bei der deutschen Lesepause blieben 19 Zeilen stehen, während der Zähler von 12 auf 24 stieg. Zurück zu Live zeigte Zeile 505 im selben Stream. Im anschließenden englischen Lauf meldete der Treiber beim Lesen des sichtbaren Ausschnitts `Expected unique rendered log rows`. Dieselbe Meldung kann bei weniger als zwei sichtbaren Zeilen oder bei mehrfach erfassten Zeilennummern entstehen. Der Lauf belegt die englische Bedienfolge mit Page Up noch nicht. Der bestätigte Paketwechsel aus #202 verwendet die native App als Standard. Die sichtbare englische Bedienprüfung in #128 läuft separat. Die VoiceOver-Hörprüfung ist als Zusatz offen. Developer-ID-Signierung und Notarisierung gehören zur Paketfreigabe. [Log-Lesepause](https://github.com/frankhildebrandt/vzctl/actions/runs/47042087556/job/144032684982#step:17:1) · [Zwei-Projekt-Quit](https://github.com/frankhildebrandt/vzctl/actions/runs/47042087556/job/144032684982#step:18:1) · [Umstellungsentwurf #202](https://github.com/frankhildebrandt/vzctl/pull/202)

Der alte Treiber reproduzierte den Fehler fensterlos mit zwei sichtbaren Zeilenknöpfen, die macOS über `AXChildren` meldete, während `AXVisibleChildren` leer war. In dieser Situation prüft der aktualisierte Treiber die Knöpfe aus `AXChildren` gegen die sichtbare Fensterfläche. Die Gegenproben mit nur einer Zeile, einer doppelten Nummer oder einem Page Up ohne frühere Zeile scheiterten weiterhin. Ein privater Supervisor lieferte vor und nach dem Neustart jeweils 400 unterschiedliche Snapshot-Zeilen und 79 fortlaufende Stream-Zeilen. Vier Modelltests bestanden. Für den ursprünglichen englischen CI-Lauf sind die betroffene Einzelabfrage und die sichtbaren Zeilennummern unbekannt. [Fenstertreiber](../../scripts/native-app-lab/measure-native.swift) · [Modelltests](../../apps/vzctl-macos/Tests/SupervisorKitTests/ProjectWindowModelTests.swift)

Ein weiterer Lauf des alten Treibers auf `107d071` hielt auf Deutsch 19 Zeilen fest. Der Zähler stieg von 10 auf 22, die Liveansicht setzte mit Zeile 621 im selben Stream fort. Auf Englisch brach der Test bei der Fokusprüfung vor dem Tastendruck ab. Der Treiber hatte das erfolgreiche Setzen des AX-Fokus bereits als Grund genommen, den Versuch mit einer sichtbaren Logzeile zu überspringen. Ob der Fokus im Lauf auf dem Scrollbereich, einer anderen Komponente oder einem anderen Fenster lag, lässt sich dem Protokoll nicht entnehmen. [Fokusprüfung im Fensterlauf](https://github.com/frankhildebrandt/vzctl/actions/runs/47036847015/job/144015086799#step:17:1)

Auf `8dac1d5` hielt die deutsche Ansicht 19 Zeilen. Währenddessen stieg der Zähler von 12 auf 25. „Zurück zu Live“ zeigte Zeile 479 im selben Stream. Im englischen Fenster brach der Treiber vor dem Tastendruck ab. Seine gemeinsame Fehlermeldung ließ offen, ob das Tastaturereignis fehlte oder der Fokus während der Abfrage der sichtbaren Zeilen wechselte. [Fensterlauf auf macOS 26](https://github.com/frankhildebrandt/vzctl/actions/runs/47049047863/job/144056011119#step:17:1)

Der neue Treiber liest an festen Stellen im sichtbaren Logbereich, welche Zeilen dort stehen. Nach einem einzigen Bild↑ müssen an mindestens zwei dieser Stellen unterschiedliche frühere Zeilen sichtbar sein. Danach prüft er wie bisher, ob der Ausschnitt bei weiter steigendem Zähler stehen bleibt und „Back to live“ im selben Stream fortsetzt. [Fenstertreiber](../../scripts/native-app-lab/measure-native.swift)

Auf `bc39558` hielt die deutsche Ansicht 19 Zeilen fest. Der Zähler stieg von 11 auf 21, und derselbe Stream zeigte nach dem Fortsetzen Zeile 474. Im englischen Fenster blieb Bild↑ am Live-Ende. Die Logansicht nimmt den Tastendruck jetzt am Ausschnitt und an fokussierten Zeilen an. Sie pausiert den Live-Modus und blättert um knapp eine sichtbare Seite zurück. Der Fenstertreiber prüft vor dem Tastendruck die tatsächlich fokussierte App und das Logfenster. Im selben Lauf bestand die Diagnoseprüfung. Der VM-Editor-Treiber prüft nach Eingaben den Fokuswechsel zwischen Host-Ordner, Tag und Gastpfad. [Fensterlauf auf macOS 26](https://github.com/frankhildebrandt/vzctl/actions/runs/47084505424/job/144176826351)

Auf `b3c66d8` blieb die deutsche Lesepause über 402 bis 414 eingegangene Zeilen im selben Stream stabil. Der englische Treiber und die VM-Editor-Treiber warteten auf den globalen Tastaturfokus des Runners und kamen dadurch nicht zur Eingabe. Die Treiber prüfen jetzt den Fokus im eigenen Testfenster oder Editor und senden die Tasten direkt an dessen Prozess. Die Logprüfung vergleicht weiterhin die sichtbaren Zeilen vor und nach Bild↑. [Fensterlauf](https://github.com/frankhildebrandt/vzctl/actions/runs/47087631967/job/144187847623)

Auf `1808917` bestanden VM-Editor, Einzel-VM, reguläres Ersetzen und Gastdienste. Deutsch hielt 19 Zeilen bei einem Anstieg von 86 auf 97 und setzte bei Zeile 1223 im selben Stream fort. In Englisch lieferte AX nur einen Treffer an den fünf vorgegebenen Höhen, bevor der Test Bild↑ senden konnte. Der Treiber wählt jetzt Messpunkte aus tatsächlich sichtbaren Zeilen und prüft nach dem Tastendruck an denselben Punkten auf ältere Zeilen. Während der kurzen Vorher-Nachher-Messung liefert der Testdatenstrom keine neuen Zeilen. Danach muss dieselbe Verbindung wieder neue Zeilen liefern, während der Ausschnitt stehen bleibt. Der private Socket-Test bestätigte diese Pause und Fortsetzung mit einem einzigen Abonnement. [Fensterlauf](https://github.com/frankhildebrandt/vzctl/actions/runs/47091744063/job/144202186558)

Auf `e80c812` zeigte Bild↑ im englischen Fenster an allen fünf festen Punkten je 16 Zeilen weiter zurück. Beim Fortsetzen fehlte im sichtbaren Ausschnitt eine Zeile nach dem aktuellen Wasserstand. Die Logansicht verwendet jetzt dieselbe SwiftUI-Scrollposition zum Blättern, Laden der Historie und Rückkehr an das Live-Ende. [Bild↑-Nachweis im Fenster](https://github.com/frankhildebrandt/vzctl/actions/runs/47095801746/job/144216300102#step:17:1)

Der gezielte Lauf auf `b2f0752` kam bis zum sichtbaren englischen Live-Log. Der Messaufbau verlangte vor Bild↑ die letzte Zeile des Testservers und lief dabei in einen Timeout. Die Messung verwendet jetzt den tatsächlich sichtbaren Ausschnitt. Die App hält den Live-Modus auch bei Größenänderungen am unteren Rand. Beim Fortsetzen bleibt der sichtbare Nachweis einer neuen Zeile im gleichen Stream erforderlich. [Gezielter Fensterlauf](https://github.com/frankhildebrandt/vzctl/actions/runs/47099975346/job/144230870368)

Der erste Lauf von #207 brach bereits beim Warten auf eine neuere sichtbare Zeile ab. Der Treiber sucht jetzt für jeden Versuch den aktuellen Logbereich und beginnt am Ende des sichtbaren Ausschnitts. Bei einem Timeout nennt er Sprache, Bedienphase und die höchste sichtbare Zeilennummer. Fünf fensterlose Prüffälle bestätigen unter anderem den Wechsel auf einen neu aufgebauten Scrollbereich und dass verdeckte Zeilen die Prüfung nicht erfüllen. [Fensterlauf von #207](https://github.com/frankhildebrandt/vzctl/actions/runs/47053001429/job/144069342192#step:17:1)

Auf `4d92032` startete die Liveansicht in beiden Sprachen. Deutsch hielt 19 Zeilen bei einem Anstieg von 27 auf 39 und setzte denselben Stream bei Zeile 1109 fort. Im englischen Fenster meldete die Punktabfrage von macOS an allen fünf Stellen keine verwertbare Zeile. Der Treiber verwendet jetzt die Rahmen der sichtbaren Zeilenknöpfe im Logbereich, um dieselben Höhen vor und nach Bild↑ zu vergleichen. 13 fensterlose Prüffälle bestanden, darunter eine fehlende Scrollbewegung und der Wechsel auf ein fremdes Fenster. [Fensterlauf auf macOS 26](https://github.com/frankhildebrandt/vzctl/actions/runs/47072750365/job/144136081491#step:17:1)

Auf `707ed35` wechselte Deutsch zur Liveansicht und zeigte eine neuere Zeile. Die anschließende gemeinsame Prüfung von Zähler und Stream schlug fehl. Der Treiber überprüft den Zähler jetzt in der Werkzeugleiste und vergleicht den Abonnementzähler vor und nach dem Wechsel. Eine fensterlose Probe bestätigt den Wechsel der Steuerelemente bei 400 Logzeilen, ohne deren AX-Knoten abzufragen. [Fensterlauf auf macOS 26](https://github.com/frankhildebrandt/vzctl/actions/runs/47077392493/job/144152082005#step:17:1)

Auf `b92ce96` verschwand der Zähler nach „Zurück zu Live“. Dennoch stieg die Zahl der geöffneten Abonnements von eins auf zwei. Im privaten Labor reproduzierten sechs Sekunden Arbeit auf dem UI-Thread diesen Wechsel bei 20 neuen Zeilen pro Sekunde. Mit der Korrektur pausiert der Empfang bei vollem Puffer, bis der Client Platz freigibt. Derselbe Laborlauf setzte die Ausgabe danach mit einer Verbindung fort. Die Sockettests prüfen auch, dass ein Abbruch einen wartenden Empfänger weckt. [Logschritt](https://github.com/frankhildebrandt/vzctl/actions/runs/47080710244/job/144163588250#step:17:1)

Im selben Lauf öffnete ⌘N das zweite Testfenster und ließ es fokussiert. Eine andere App hatte danach die systemweite Tastatur. Der Diagnosetreiber aktiviert die Test-App vor dem Menütest erneut und prüft das zweite Fenster und den aktivierten Menüeintrag, bevor er einmal ⌘, sendet. [Diagnoseschritt](https://github.com/frankhildebrandt/vzctl/actions/runs/47080710244/job/144163588250#step:19:1)

Im macOS-26-Fenster von #192 nannte ⌘Q beide Projekte mit Änderungen. Abbrechen erhielt den Netzentwurf in `loopback` und die Firewall-Regel in `edge-dmz`. „Verwerfen und beenden“ beendete die App regulär. YAML und Layouts beider Projekte blieben bytegleich. Der gemeinsame Stand enthält denselben Fenstertreiber. [Bestandener Zwei-Projekt-Test](https://github.com/frankhildebrandt/vzctl/actions/runs/47028881648/job/143988528096#step:16:1)

Auf macOS 27.2.1 bestanden im gemeinsamen Stand 120 native Tests mit den Ressourcen des signierten Bundles sowie 22 Pakettests. Der gesonderte VM-Labortest bestand ebenfalls. Der optionale Bildexport war ausgeschaltet. CLI, Supervisor und SwiftUI-App bauten mit Compilerwarnungen als Fehler. Im privaten Prozesslabor blieben bei geänderter Instanz, neu gestartetem Helper oder abweichender Startzeit sowohl der aktuelle Prozess als auch sein Bundle erhalten. Beim regulären Ersatz erhielt der alte Helper SIGTERM am intakten Bundle. Up, Down, erneutes Up und Purge liefen mit vier verschiedenen Job-IDs durch. [VM-Labor](../../scripts/native-app-lab/check-workspace-fixture.py) · [Pakettests](../../scripts/test-package-macos.py)

Im früheren Fensterlauf auf `7960056` zeigte die App das erwartete Fenster als fokussiert. Die systemweite Abfrage lieferte keine Tastatur-PID. Im aktuellen Treiber prüfen gezielte Eingaben die PID des App-Fensters, das erwartete Bedienelement und den sichtbaren Übergang. Der systemweite Ordnerdialog behält seine Vordergrundprüfung. [Früherer Fensterlauf](https://github.com/frankhildebrandt/vzctl/actions/runs/47035408855/job/144010239561#step:17:1) · [Fenster-CI des gemeinsamen Stands](https://github.com/frankhildebrandt/vzctl/actions/workflows/native-workspace.yml?query=branch%3Anative-app%2Fbeta-zur-abnahme)

### Topologie in beiden Beispielprojekten

Auf macOS 26 zeigte die signierte integrierte Beta nach zwei Wechseln von Debug zur Topologie in `edge-dmz` das Netz `10.80.1.0/24`, den Host `web` und die Verbindung `via router`. In `loopback` waren nach beiden Wechseln `10.90.0.0/24`, `web` und die LAN-Adresse `10.90.0.10` sichtbar. Die YAML-Dateien blieben bytegleich. Das vorhandene Layout blieb erhalten, beim zweiten Projekt wurde keine Layoutdatei angelegt. Der eingesetzte Fenstertreiber entspricht dem Stand von #164. [Fensternachweis](https://github.com/frankhildebrandt/vzctl/actions/runs/46995846697/job/143874914130)

Auf dem Topologie-Branch bestanden ergänzend alle 20 Browser-Regressionstests mit Chromium und WebKit, darunter die zwei Konflikttests gegen den privaten Supervisor.

### VM-Ersetzung im Kandidaten

Auf der Basis `ebc7c4e` konnte das Löschen den laufenden Helper per SIGKILL beenden. Im Kandidaten validiert die App die Ersatzeingaben bzw. speichert die geprüfte Deklaration. Sie gleicht die Instanz-ID aus dem bestätigten Detail mit Inspect ab. Bei einer laufenden VM folgen regulärer Stop, Prüfung der Antwort, Ende der ursprünglichen PID und erneuter Inspect. Ist die VM bereits eindeutig gestoppt, entfällt der Stop. [Client #194](https://github.com/frankhildebrandt/vzctl/pull/194) · [Ersetzung im Kandidaten](../../apps/vzctl-macos/Sources/SupervisorKit/VMManagementAPI.swift)

Am Löschpunkt prüft der Supervisor vollständigen Bundle-Pfad, Manifestbesitz, VM- und Instanz-ID sowie Helper-Stillstand. Bundle- und Helper-Sperre bleiben bis zum Entfernen gehalten. Ein Konflikt liefert HTTP 409. Ein älterer Supervisor liefert 404 und der Client bricht ab. Erst die passende Löschquittung erlaubt der App die Neuanlage einer Einzel-VM. Bei einer deklarierten VM übernimmt der nächste Apply. [REST-Vertrag](../specs/supervisor-rest-v1.md) · [Supervisor #195](https://github.com/frankhildebrandt/vzctl/pull/195)

**Nachprüfung des Stops zu #128 auf macOS 27.2.1 arm64.** Auf Basis `b968a63` zeichnete die private Socket-Fixture nach Inspect einen Stop mit leerem Body auf. Der Router übergab nur den VM-Namen. Mit der Korrektur quittierte der echte Supervisor eine inzwischen neu angelegte Instanz und einen neu gestarteten Helper desselben Bundles jeweils mit HTTP 409. Der aktuelle Helper lief weiter, sein SIGTERM-Marker blieb aus und das Manifest blieb bytegleich. Auch bei passender PID mit abweichender Startzeit und bei belegter Bundle-Sperre kam 409. Der native Client konnte den bestätigten laufenden Helper regulär ersetzen. Bei fehlender Prozessidentität, fehlender Stop-Unterroute und fehlerhafter Quittung endete der Socket-Test vor der Löschanfrage. Das Labor verwendete einen eigenen Helper-Prozess und temporäre APFS-Bundles. Das Fenster mit diesem Produktstand bestand den bestätigten Ersatz in #200. [Prozesslabor](../../scripts/native-app-lab/check-workspace-fixture.py) · [Client-Sockettests](../../apps/vzctl-macos/Tests/SupervisorKitTests/VMManagementWireTests.swift)

Die Sperre gilt für schreibende CLI-, Apply- und Supervisor-Pfade mit demselben Sperrprotokoll. Ältere lokale CLIs und direkte Dateieingriffe liegen außerhalb dieser Garantie. Bei einem späteren Konflikt können Stop und YAML-Änderung bereits erfolgt sein. Scheitert der Edge-Abgleich, bleibt das Bundle erhalten, einzelne Netz- oder Portzuordnungen können bereits fehlen. Scheitert die Neuanlage nach der Löschquittung, ist das alte Bundle bereits entfernt. [Vertragsgrenzen und Fehlerantworten](../specs/supervisor-rest-v1.md)

**Instanzgebundener Ersatz im signierten Fenster.** Beim Abbrechen behielt `solo` den laufenden Helper und sein Bundle. Nach Bestätigen empfing der Labor-Helper SIGTERM. Das erneut geöffnete VM-Detail zeigte die neue Identität, das gewählte Ersatzimage und drei vCPUs. Der Gastshutdown ist ergänzend an zwei gebooteten Ubuntu-VMs belegt. [Fensterlauf #200](https://github.com/frankhildebrandt/vzctl/actions/runs/47042087556/job/144032684982#step:13:1) · [Gastshutdown beim Ersetzen](#gastshutdown-beim-ersetzen)

**Früherer Fensterbeleg auf macOS 26.** In #194 (`27551f3`) bestand der Schritt für den Ersatz der laufenden Labor-VM. Nach Abbruch lief der Helper unter derselben PID weiter. Manifest und Token blieben bytegleich. Nach Bestätigung belegte der Helper SIGTERM, das wieder geöffnete Detail zeigte drei vCPUs und das Manifest das Ersatzimage. Dieser Stand nutzte bereits den regulären Stop. Die bedingte Löschung kam mit #195 hinzu. [Bestandener Fensterschritt #194](https://github.com/frankhildebrandt/vzctl/actions/runs/47030953675/job/143995385080#step:13:1)

**Privater Labornachweis auf macOS 27.2.1 arm64.** Der produktive Swift-Client, die gebaute CLI und der Supervisor liefen mit temporären APFS-Bundles und einem Prozess als Gast-Helper. Der Helper empfing SIGTERM am intakten alten Bundle. Die Ersatz-VM hatte eine neue Instanz-ID, das gewählte Image, drei vCPUs und 1536 MiB. Bei angehaltenem Start oder Create lieferte die bedingte Löschung 409. Während der Löschung scheiterten ein direkter Start-RPC und ein CLI-Create. Nach Neuanlage wurde die alte Instanz-ID abgewiesen. Das Manifest von `project-1/solo` blieb bytegleich. Die Probe belegt Prozessende und Dateizustand. [Prozesslabor](../../scripts/native-app-lab/check-workspace-fixture.py) · [Nativer Labortest](../../apps/vzctl-macos/Tests/SupervisorKitTests/VMReplacementLabTests.swift)

### Gastshutdown beim Ersetzen

Am 3. Dezember 2026 ersetzte der native Client auf macOS 27.2.1 arm64 in zwei getrennten Laboren je einen laufenden Ubuntu-24.04.4-Gast. Basis war der gemeinsame Anwendungsstand `866f432`. Jeder Gast schrieb nach cloud-init seine Lauf-ID, Linux-Boot-ID und `systemd` auf die serielle Konsole. Beim Ersetzen schrieb ein später systemd-Shutdown-Hook dieselben IDs, nachdem systemd ihm `poweroff` übergeben hatte. Beide ursprünglichen Helper waren anschließend beendet. Die Ersatz-VMs hatten jeweils eine neue Instanz-ID, drei vCPUs und 1536 MiB und standen auf `stopped`. [Nativer Labortest](../../apps/vzctl-macos/Tests/SupervisorKitTests/VMReplacementLabTests.swift) · [Getesteter NoCloud-Seed](../../scripts/native-app-lab/guest-shutdown.cloud-init.yaml)

Im zweiten Lauf las der Swift-Test vor dem Ersetzen 91 Bytes. Unter den danach angehängten 128 Bytes stand der Poweroff-Marker für Boot-ID `419c94c7-61ae-4847-bcc8-02b375b84053`. Der Test dauerte 2,374 Sekunden. Der Nachweis reicht bis zum späten Gast-Hook. Ein hängender Gast kann nach dem standardmäßigen 25-Sekunden-Timeout vom Helper ausgeschaltet werden. [Stop-Verhalten des Helpers](../../daemon/Sources/VzHelper/VirtualMachineRuntime.swift)

Beide Läufe verwendeten einen privaten Supervisor mit echtem signiertem VZ-Helper, eine schreibgeschützte APFS-Kopie desselben Ubuntu-Cloud-Images und einen synthetischen Seal-Eintrag für den Import ins Labor. Die Originaldatei diente nur als Klonquelle. Nach dem Test wurden die beiden VM-Verzeichnisse einschließlich Seed-ISOs und Ersatzdisks entfernt.

**Wiederholen im privaten VM-Labor.** Ein mit `scripts/native-app-lab/lab.sh create` angelegtes Labor benötigt einen eigenen Supervisor auf `$lab/state/api.sock`, den echten VZ-Helper daneben und `VZCTL_LOGS_DIR=$lab/logs` für dessen serielle Ausgabe. Beim Anlegen von `solo` den Platzhalter `__RUN_ID__` im Seed durch eine neue kleingeschriebene UUID ersetzen und die Datei mit `vm create --cloud-init` übergeben. Im Versuch wurde die simulierte Netzzuordnung vor dem Start mit `net detach solo --network fixture-default` gelöst. In `$lab/two.path` steht der absolute Pfad zum importierten Ersatzimage. Sobald das private serielle Log die READY-Zeile enthält, führt dieser Test den Ersatz aus.

```sh
VZCTL_NATIVE_REPLACEMENT_LAB="$lab" VZCTL_NATIVE_SHUTDOWN_RUN_ID="$run_id" \
  swift test --package-path apps/vzctl-macos -Xswiftc -warnings-as-errors --filter replaceRunningStandaloneInLab
```

### Tastatur, Quit und Terminal

- In kopflosem WebKit und Chromium führte Tab zur Elementauswahl. Pfeiltasten unterschieden gleichnamige VMs und Netze. Im unsichtbaren WKWebView des signierten Bundles setzte der Treiber den Ausgangsfokus. AppKit-Pfeiltasten wählten `host`, Eingabe öffnete das Namensfeld. Nach Umbenennen in `host2` löste der Treiber Speichern aus. Die echte Swift-Bridge erhielt die YAML mit genau diesem geänderten Schlüssel. [Browserprüfung](../../apps/vzctl-ui/e2e/topology.spec.ts) · [Bundle-Test](https://github.com/frankhildebrandt/vzctl/blob/e67ae71/apps/vzctl-macos/Tests/NativeToolsKitTests/BundledAppearanceTests.swift)
- Der abgeschlossene Fensterlauf von #191 (Testmerge `a097b13`, macOS 26.7.2) zeigte zwei Fenster mit **einem** Regelentwurf. Nach Abbruch von ⌘Q blieben beide Fenster und Regel #3 erhalten. Die sechs Quit-Modelltests bestanden im Kandidaten. Seine fensterlose REST-Probe bestätigte beide Projekte, YAML und vorhandenes bzw. fehlendes Layout. Der sichtbare Zwei-Entwurf-Ablauf prüft den Netzentwurf in `loopback`, die Regel in `edge-dmz`, beide Namen im Dialog, den Erhalt nach Abbruch und den regulären Ausstieg mit unveränderten Dateien nach „Verwerfen und beenden“. [Beobachtung #191](https://github.com/frankhildebrandt/vzctl/actions/runs/47028591377/job/143987574618#step:16:1) · [Quit-Treiber #192](../../scripts/native-app-lab/check-debug-topology.swift)
- Im allgemeinen macOS-Build von #191 bestand die reguläre native Suite. Später wartete der separate Bundle-Test vergeblich auf die gerenderten xterm-Zeilen im unsichtbaren Fenster. Im Kandidaten prüft der Patch aus #182 den Scrollback über Kopieren in WebKit. Die beiden kopflosen Browser prüfen die zugänglichen Zeilen nach Themewechsel und Verbindungsende. [CI-Befund #191](https://github.com/frankhildebrandt/vzctl/actions/runs/47028580691/job/143987541402#step:15:1) · [Terminal-Testpatch](https://github.com/frankhildebrandt/vzctl/commit/4c80c40fd13daa85130f96badcfbe1d983598ac6)

**Lokaler Prüflauf.** CLI und Daemon bauten mit Compilerwarnungen als Fehler. Die native Release-Beta bestand die strikte Ad-hoc-Signaturprüfung. Der gemeinsame Swift-Runner meldete 119 Tests mit Bundle-Ressourcen, davon 117 ausgeführt und zwei übersprungen. Der VM-Labortest lief separat erfolgreich, der optionale Bildexport blieb aus. Auch der reguläre SwiftPM-Einstieg, 26 Topologie- und Terminal-Browsertests, 247 Web-Unit-Tests, ESLint, sechs Supervisor-Starttests und der Rust-Test für beide lokalen Apply-Löschpfade bestanden. Die Prüfung verwendete private Sockets und unsichtbare Testfenster. [Bundle- und ARIA-Tests](../../apps/vzctl-ui/e2e/terminal-embed.spec.ts) · [Privates Labor](../../scripts/native-app-lab/check-workspace.sh)

Das Workspace-Lockfile entspricht dem Zielbranch. Dessen Dependency-Audit meldet RUSTSEC-2026-0620 für `curve25519-dalek` 5.0.0 im OIDC-Dienst. [Auditprotokoll der Basis](https://github.com/frankhildebrandt/vzctl/actions/runs/47027282477/job/143983194071)

Der signierte Fensterlauf für die gestoppte VM bestand auf macOS 26.7.2 mit Build `1654e6f`. Die Leistungswerte stammen aus fünf Starts der Beta vom 2. Dezember auf macOS 27.2.1. Die VM-Liste war im Median nach 794 ms bedienbar, der Speicherbedarf lag bei 45,25 MiB, die CPU-Last bei 20 Logzeilen/s bei 24,58 % eines Kerns. Die SHA-256-Summen dieses Messbuilds stehen im Messaufbau. [Fensterlauf](https://github.com/frankhildebrandt/vzctl/actions/runs/47024436293/job/143973754646#step:11:1) · [Einzelmessungen](#fünf-starts-und-live-loglast)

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

## Demofenster und acht Shell-Tabs

Am 2. Dezember 2026 bediente ein Accessibility-Treiber eine separate Kopie des signierten Release-Bundles. Das geprüfte App-Binary hatte den SHA-256-Wert `85e9825510dc9d17ea555b727114ef899ec7d86e47e096345687ee38496138cc`. Das Hauptfenster verwendete eigene REST- und TTY-Sockets unter `/private/tmp`. Ein lokaler Simulator lieferte feste Antworten. Die Prüfung benötigte keine laufende VM.

1. **Demo öffnen.** „Ablage → Beispielprojekt öffnen“ bzw. „File → Open example project“ öffnete die Szene `demo`. Die Betriebsansicht zeigte vier VMs für `/demo/edge-dmz`. „Plan“ (`stack.plan`) ergab null Änderungen. „Down“ (`stack.down`) und die Bestätigung (`stack.confirm.run`) lieferten eine eigene `demo-…`-Job-ID (`stack.job-id`).
2. **Topologie und zweiter Start.** Die Auswahl über `demo.pages` öffnete den echten Editor unter `vzctl-embed://bundle/topology.html` (`demo.topology`). Nach Schließen und erneutem Öffnen zeigte die Demo wieder den laufenden Beispiel-Stack und keine vorherige Job-ID. YAML und Diagramm im App-Bundle waren anschließend bytegleich mit den versionierten Beispieldateien. Der private HTTP-Mitschnitt enthielt nur Leseanfragen des Hauptfensters. Zwei Swift-Tests prüfen zusätzlich, dass Topologieänderungen im ersten Fenster dessen Plan verändern und ein zweites Fenster die ursprünglichen Daten behält. [Demo-Tests](../../apps/vzctl-macos/Tests/SupervisorKitTests/DemoProjectTests.swift) · [Beispielprojekt](../../examples/edge-dmz)
3. **Acht Shells einer VM.** Im Hauptfenster öffnete der Treiber über `terminal.shell` acht Shells für `demo-lab/host`. Jede zeigte ihre eigene Kennung `SESSION-1` bis `SESSION-8` im sichtbaren xterm und besaß eine eigene TTY-Verbindung. Nach der achten Shell war der Knopf deaktiviert. „Tab schließen“ (`terminal.remove`) ließ sieben Verbindungen übrig. Eine weitere Shell zeigte `SESSION-9` und belegte den freien Platz. Beim Schließen des Fensters sank die Zahl der privaten TTY-Sockets von acht auf null. Die Grenze gilt pro Fenster und VM für deren Shell-Tabs. [TerminalDock](../../apps/vzctl-macos/Sources/VzctlMacApp/TerminalDock.swift) · [TTY-Wire-Tests](../../apps/vzctl-macos/Tests/NativeToolsKitTests/TerminalWireTests.swift)

In einem separaten Fensterlauf am Integrationsstand `a96c25e` blieb die Shell-Ausgabe nach Navigation über Images, Dashboard und Projekt erhalten. Im Containerdetail (`resources.container.shell`) öffnete dieselbe Container-ID in `edge-dmz/host` und `edge-alt/host` je eine eigene Sitzung. Beide RPC-Aufrufe enthielten exakt `["docker","exec","-it","a11111111111","/bin/sh"]`. Die Rückkehr zum ersten Projekt zeigte wieder dessen Ausgabe. Der Fensterschluss beendete beide Verbindungen. Beim ersten Versuch des VM-Navigationstests fehlte eine über die Zwischenablage eingespeiste Größenabfrage. Der vollständige Wiederholungslauf bestätigte die Eingabe am privaten TTY und den Resize von 19 × 87 auf 19 × 104 Zeilen × Spalten. [AX-Treiber](../../scripts/native-app-lab/check-web-tools.swift)

## Wiederholen

Mit lokal gebauten Release-Binaries für CLI und Supervisor die beiden Prüfungen nacheinander vom Repository-Stamm aus starten. Für Binärdateien außerhalb der üblichen Buildpfade `VZCTL_LAB_CLI_BIN` und `VZCTL_LAB_SUPERVISOR_BIN` auf deren absolute Pfade setzen. Die grafische Sitzung und der Messtreiber benötigen Bedienungshilfe-Zugriff.

```sh
app="$PWD/apps/vzctl-macos/.build/vzctl Native Beta.app"
scripts/native-app-lab/measure-native.sh "$app" 5
swiftc -warnings-as-errors scripts/native-app-lab/{owned-app,check-debug-topology}.swift -o /tmp/vz-check-debug-topology
/tmp/vz-check-debug-topology "$app"
```

## Wechsel zwischen Tauri und nativer App

Zwei Fensterläufe am 2. Dezember 2026 unter macOS 27.2.1 verwendeten jeweils ein frisches M0-Labor mit dem Beispielprojekt `edge-dmz`, einem echten Supervisor und zwei separat signierten Clientprofilen. Der Messtreiber beendete nach jedem Schritt die jeweilige App regulär. Die fünf Wechsel umfassten insgesamt sechs neue App-Prozesse pro Lauf. [Fenstertest](../../scripts/native-app-lab/check-client-switch.swift)

| Schritt | Beobachtung |
| --- | --- |
| Native Topologie speichern | Der Editor schrieb das zusätzliche Netz `10.110.0.0/24` in die Projekt-YAML. |
| In Tauri weiterarbeiten | Der frisch geöffnete Editor zeigte dieses Netz und speicherte das zweite Netz `10.120.0.0/24`. |
| Native Topologie erneut öffnen | Beide Netzbeschriftungen lagen im sichtbaren Canvas. Die echte CLI validierte die resultierende YAML mit Exitcode 0 und leerer Fehlerliste. |
| Native App löst Apply aus | Die Job-ID im Fenster stimmte mit dem an Registry-ID und Pfad gebundenen `activeJob` des Supervisors überein. |
| Tauri → native App → Tauri öffnen | Jede neue Instanz zeigte dieselbe Job-ID. Der Supervisor meldete bei jedem Wechsel 25 % und den Status `running`. |
| Worker freigeben | Das letzte Tauri-Fenster zeigte beim beobachteten Apply den Status `failed` und die absichtlich erzeugte Diagnose „Lab-Worker unterbrochen“. Das Audit enthielt genau einen Apply-Aufruf. Die Projekt-YAML blieb während des Jobs bytegleich. |

Die Job-IDs waren `ee64a09d-ef79-4ffc-a279-631e5df33820` und `15f02389-f9b6-49cb-9838-2c6858bbddb5`. Der zweite Lauf prüfte zusätzlich die Bildschirmkoordinaten der Canvas-Beschriftungen und die konkrete Anzeige `apply · running` und `apply · failed` im Tauri-Fenster. Der kontrollierte Fehler stammt aus dem isolierten Testworker. Der Worker bildete den Checkpoint über das echte Journal und die Fortschrittsausgabe ab. Nutzer-VMs waren an diesem Lauf nicht beteiligt. [Testworker](../../scripts/native-app-lab/operations-worker.swift)

Die automatische Jobbeobachtung beim Rückwechsel setzt die Tauri-Übergangsversion und den aktualisierten Supervisor voraus. Älteres Tauri kann das Bindungsfeld im Debug-Status eines Projektes anzeigen. [REST-Vertrag](../specs/supervisor-rest-v1.md)

Zum Wiederholen die Tauri-App mit der separaten Bundle-ID bauen und ihre Signatur prüfen. Auf dem verwendeten Xcode 27 wurde beim Rust-Releasebuild `CARGO_PROFILE_RELEASE_STRIP=none` gesetzt. Der Treiber erstellt selbst eine native Kopie mit einer neuen Profilkennung und räumt das Labor nach dem Lauf auf. [Startskript](../../scripts/native-app-lab/check-client-switch.sh)

```sh
(cd apps/vzctl-ui && CARGO_PROFILE_RELEASE_STRIP=none npm run tauri -- build --bundles app \
  --config '{"identifier":"dev.vzctl.ui.switchtest","productName":"vzctl Switchtest"}')
tauri="$PWD/apps/vzctl-ui/src-tauri/target/release/bundle/macos/vzctl Switchtest.app"
codesign --verify --deep --strict "$tauri" || codesign --force --sign - --timestamp=none "$tauri"
scripts/native-app-lab/check-client-switch.sh "$PWD/apps/vzctl-macos/.build/vzctl Native Beta.app" "$tauri"
```

## Doctor, OIDC, Projekt-Debug und Fehlerhistorie

Am 2. Dezember 2026 unter macOS 27.2.1 bediente der Accessibility-Treiber zwei Fenster einer signierten Release-Kopie mit eigenem App-Profil. Der Treiber legte zwei temporäre Projekte an. Ein lokaler Unix-Socket lieferte kontrollierte Supervisor-Antworten für Doctor, PostgreSQL, MySQL und NATS. Host-Dienste, Schlüsselbund und Datenbanken des Nutzers blieben unberührt. [Fenstertest](../../scripts/native-app-lab/verify-diagnostics.swift) · [Antworten und Aufrufzähler](../../scripts/native-app-lab/diagnostics-fixture.swift)

| Bedienung im Fenster | Geprüftes Ergebnis |
| --- | --- |
| Doctor | Der erste Bind-Installationsversuch zeigte einen simulierten Abbruch des Admin-Dialogs. Der zweite gelang. CA initialisieren, CA vertrauen und Edge neu starten lösten jeweils genau einen Aufruf aus. Der aktualisierte Bericht zeigte drei erfolgreiche Checks, null Warnungen und null Fehler. |
| Host-OIDC | Der Treiber speicherte Issuer, Client-ID und ein synthetisches Secret. Beim erneuten Öffnen der Einstellungen waren Client-ID und der Hinweis auf das gespeicherte Secret sichtbar. Der Inhalt lag nur unter `config/oidc/client-secret` mit Modus `0600`. |
| Stack-OIDC | Das Fenster speicherte den Override in `hypernetwork.config.yaml` und das synthetische Secret separat unter `projects/fixture/oidc/uplink-secret` mit Modus `0600`. Nach erneuter Navigation erschienen Client-ID und Secret-Hinweis wieder. Abbrechen ließ die gespeicherte YAML unverändert. Nach bestätigtem Entfernen entsprach sie einschließlich Kommentar und Nachbarfeldern wieder dem Original. Die YAML des zweiten Projekts, die Host-Konfiguration und beide Secret-Dateien blieben erhalten. |
| SQL und NATS | PostgreSQL und MySQL lieferten je eine sichtbare Ergebniszeile für `SELECT 1` mit `maxRows=100` aus den Quellen `pg-read` und `mysql-read`. Die Quelle `nats/main` lieferte die Streamliste, eine Nachricht zu `orders.fixture` und einen Wert für Bucket `sessions`, Key `one`. Sämtliche Debug-Aufrufe gehörten zum ausgewählten Projekt `fixture`. |
| Fehlerhistorie | Ein zweiter PostgreSQL-Aufruf lieferte HTTP 400 mit einem synthetischen Passwort in der Fehlermeldung. „Eintrag kopieren“ enthielt die Operation und den HTTP-Status. „Alle kopieren“ enthielt zusätzlich den abgebrochenen Bind-Versuch. Beide Kopien bestanden die Prüfung auf Redaktion. Nach Abbruch des Leerens blieb der Eintrag sichtbar, nach Bestätigung erschien die leere Ansicht. |

**Speichervertrag beim Clientwechsel.** Am 3. Dezember 2026 lief der Speicherpfad des nativen Editors fensterlos über den privaten Unix-Socket eines echten Labor-Supervisors. Nach Setzen, Behalten und Entfernen stimmte die YAML wieder bytegenau mit der Laborkopie überein. Das Secret blieb separat mit Modus `0600` erhalten. Der einfache Tauri-PUT ersetzte es danach erfolgreich. Beide Testwerte fehlten im Supervisor-Log. Zusätzliche Sockettests prüften den unveränderten Tauri-Aufruf, konkurrierende Editoren, eine zwischenzeitliche Dateiänderung und den Rollback mit und ohne vorheriges Secret. Beim älteren Supervisor endete der Versuch mit einem DE/EN-Hinweis vor dem ersten Schreibzugriff. Der Fensterbeleg in der Tabelle stammt vom 2. Dezember. [Speichervertrag](../specs/supervisor-rest-v1.md#projekt-secret-speichern) · [Native Speichertests](../../apps/vzctl-macos/Tests/SupervisorKitTests/NativeSettingsTests.swift) · [REST-Tests](../../daemon/Tests/VzSupervisorTests/SupervisorRobustnessTests.swift)

Zum Wiederholen das integrierte Release-Bundle lokal bauen und im Repository-Stamm `scripts/native-app-lab/verify-diagnostics.sh` ausführen. Die grafische Sitzung braucht Bedienungshilfe-Zugriff. Das Skript prüft die Signatur, signiert eine Kopie mit neuer Profilkennung und entfernt nach dem Test das private Labor. [Startskript](../../scripts/native-app-lab/verify-diagnostics.sh)

## Integrierter Abnahmebuild

Am 2. Dezember 2026 liefen am gemeinsamen Stand `e5d4e36` 89 native Swift-Tests, 273 Daemon-Tests und 242 Webtests erfolgreich. Web-Lint und Web-Build bestanden. Der Release-Build der nativen App bestand mit Swift-Warnungen als Fehler und anschließender lokaler Signaturprüfung. Die verschmolzenen Änderungen umfassen Deutsch/Englisch, konkurrierende Topologie-Schreibvorgänge sowie einen gemeinsamen Ereignisstream für VM-Liste und Projektbetrieb. [Abnahme-PR #162](https://github.com/frankhildebrandt/vzctl/pull/162)

Das private Einzel-VM-Labor erzeugte eine echte APFS-Kopie mit NoCloud-ISO aus einer synthetischen RAW-Datei. Geprüft wurden Registry und Projektdatei, die beiden Netzzuordnungen, ein schreibgeschützter Mount sowie 1536 MiB nach einer RAM-Änderung. Nach dem Ersetzen zeigte Inspect die neue Identität und drei vCPUs. Das Manifest der gleichnamigen VM im anderen Projekt blieb bytegleich. Die Testantworten für Netzwerk, Edge und Gastzustand kamen vom Simulator. [Fensterlose Prüfung](../../scripts/native-app-lab/check-workspace.sh)

Die zehn grafischen Labortreiber prüfen das Ende jeder von ihnen gestarteten App. Der Regressionstest verwendete eigene Prozesse ohne Fenster. Er bestätigte den normalen Abschluss, den Abbau nach einem Testfehler und den gezielten zweiten Beendigungsversuch per SIGTERM. Beim Timeout der Identitätsprüfung beendete der Runner das über `sandbox-exec` gestartete Testkind und holte seinen Exitstatus ab. Ignorierte das Kind SIGTERM, gelang das per SIGKILL. Ein Kontrollprozess desselben Binärpfads blieb in beiden Fällen aktiv. [Lebenszyklusprüfung](../../scripts/native-app-lab/check-owned-app.swift)

Die Abnahmeentscheidung und der letzte macOS-26-Fensternachweis stehen oben im Bericht. [Funktionsmatrix](native-app-funktionsmatrix.md)

### Gemeinsamer Stand für Gestaltung, Topologie und Projektkonfiguration

Der Abnahmebuild vom 3. Dezember 2026 enthält das gestaltete Projektfenster, den Topologietreiber für beide Beispielprojekte und den Projekt-Secret-Endpunkt. Auf diesem Stand bestanden 96 reguläre native Swift-Tests sowie 273 Daemon-Tests mit strengem kooperativem Threadpool. Der optionale Bildexport und die externe DNS-Probe gehören zu getrennten Läufen. Das signierte Release-Bundle bestand die Signaturprüfung.

Die fensterlosen Proben liefen mit dem Supervisor und der CLI aus demselben Quellstand. Sie bestätigten beide Topologieprojekte mit unveränderten Dateien, den Pfad zum Ingress-Ziel und die VM-Verwaltung im privaten Labor. Der frühere Sperrentest blockierte unter derselben CI-Einstellung bis zum Timeout. Mit getrennten Threads für Lockhalter und REST-Aufrufer liefert er den erwarteten Konflikt (HTTP 409).

Die [Fensterprüfung](../../.github/workflows/native-workspace.yml) läuft separat auf macOS 26. Sie prüft Dashboard und Ingress, Down und Purge, Dienstaktionen, den zweimaligen Wechsel von Debug zur Topologie in jedem der beiden Projekte sowie Diagnose und Einstellungen. Beim Projekt-OIDC prüft der Treiber Setzen und Behalten des Secrets, Abbrechen und Bestätigen beim Entfernen des Overrides sowie die Host-Vorgaben nach erneutem Öffnen. Die Ergebnisse der einzelnen Routen stehen in der [Funktionsmatrix](native-app-funktionsmatrix.md).

### Fensterläufe auf macOS 26 am 3. Dezember 2026

Alle Schritte des Workspace-Jobs für #188 bestanden auf macOS 26.7.2 (25G332), arm64. Der Runner baute und signierte den Testmerge `1654e6f` aus PR-Head `33e919f` und Basis `ce28c44`. Der gemeinsame Review-PR #190 führt diesen Stand mit dem Paketkandidaten zusammen. [Workspace-Job #188](https://github.com/frankhildebrandt/vzctl/actions/runs/47024436293/job/143973754646) · [Review-PR #190](https://github.com/frankhildebrandt/vzctl/pull/190)

| Bedienweg | Beobachtung |
| --- | --- |
| Einzel-VM und Mount | Das Fenster zeigte beide Netzadressen von `solo`. Die Inspect-Ansicht entsprach der REST-Antwort. Der schreibgeschützte Mount `src` unter `/mnt/src` blieb nach abgebrochenem Aushängen in beiden Ansichten erhalten. Nach Bestätigung war die Liste leer und die Übersicht ließ sich wieder öffnen. [Fensterlauf #180](https://github.com/frankhildebrandt/vzctl/actions/runs/47013962111/job/143938636500) |
| RAM und Ersetzen der Einzel-VM | Der Verwaltungsdialog zeigte den Neustarthinweis und `2 vCPU · 1.536 MiB`. REST und Manifest enthielten 1536 MiB. Nach Stop und erneutem Öffnen stand auch im deutschen Detail `1.536 MiB`. Abbrechen beim Ersetzen ließ das Manifest bytegleich. Nach Bestätigung verwendete `solo` das gewählte Image und einen neuen Agent-Token. Im wieder geöffneten Detail standen drei vCPUs. Ein Labor-Helper simulierte den Gastzustand und empfing das Stoppsignal. [VM-Verwaltung #188](https://github.com/frankhildebrandt/vzctl/actions/runs/47024436293/job/143973754646#step:11:1) · [Fenstertreiber](../../scripts/native-app-lab/check-workspace.swift) |
| Dienste, Timer und Sockets | Die Suche fand einen Dienst über seine Beschreibung. Zustandsfilter, Zähler und Leerzustand stimmten. Der Typwechsel setzte die Suche zurück. Bei den zwei Timern war `interval.timer` aktiv, der Socket `listen.socket` lauschte. Abbrechen ließ `lab.service` aktiv, bestätigtes Stoppen machte ihn inaktiv. Die Fixture zählte genau einen bestätigten Neustart und einen Stop. [Dienstefilter #188](https://github.com/frankhildebrandt/vzctl/actions/runs/47024436293/job/143973754646#step:15:1) |
| Topologie schließen oder App beenden | In zwei Projektfenstern war ein Regelentwurf in `edge-dmz` offen. Nach Abbrechen beim Fensterschluss und bei ⌘Q blieb Regel #3 sichtbar. Beide Fenster und die Projektdateien blieben erhalten. Verwerfen beim Fensterschluss schloss nur das betroffene Fenster. Nach Speichern eines neuen Netzes ließ sich das andere Fenster direkt schließen. YAML und Layout entsprachen dem gespeicherten Stand, `loopback` blieb unverändert. [Topologie #188](https://github.com/frankhildebrandt/vzctl/actions/runs/47024436293/job/143973754646#step:16:1) · [Fenstertreiber](../../scripts/native-app-lab/check-debug-topology.swift) |
| Sprache und Darstellung | Der zweite App-Prozess übernahm nach regulärem Beenden Englisch und Dunkel bei deutscher Systemsprache. Mit der Systemvorgabe erschienen deutsche Beschriftungen. Beim dritten Start blieben beide Auswahlen auf Systemvorgabe und die OIDC-Überschrift erschien auf Englisch. [Fensterlauf #181](https://github.com/frankhildebrandt/vzctl/actions/runs/47015549170/job/143944001575) |
| Host- und Projekt-OIDC, Doctor und Fehlerhistorie | Sichtbare Speichermeldungen, getrennte Dateien und Modus `0600` stimmten im Labor überein. Beim Bearbeiten blieb das Projekt-Secret erhalten. Abbruch erhielt den Override, bestätigtes Entfernen stellte die ursprüngliche YAML bytegleich wieder her. Beim Wiederöffnen galten die Host-Vorgaben. Doctor meldete nach den simulierten Reparaturen drei erfolgreiche Checks. In beiden kopierten Fehlerberichten waren die Test-Secrets maskiert. [Fensterlauf #181](https://github.com/frankhildebrandt/vzctl/actions/runs/47015549170/job/143944001575) |

Der Folgebranch prüft zusätzlich ⌘Q mit zwei gleichzeitig ungespeicherten Projekten und die bestätigte Ersetzung einer laufenden Einzel-VM. Prüfstand und Belege stehen in der [Entscheidung zum Standardwechsel](#entscheidung-zum-standardwechsel-am-3-dezember-2026).
