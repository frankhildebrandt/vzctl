# M3-Abnahme der nativen Ressourcenansichten

Am 2. Dezember 2026 lief die Fensterabnahme auf einem MacBook Pro mit M1 Pro und macOS 27.2.1 (26B131) vollständig durch. Das geprüfte Beta-Binary hatte den SHA-256 `e1941ba80931e02d9a70ea97e755963803a501a262182cec04c03d912b5dc7e2`, der Supervisor `9e3c3459a06ebbf6bef8885b8e24b4091ea1e370a9387ab8857ca0cd5e302046`. Die Signaturprüfung des Release-Bundles und die Kompilierung der Testwerkzeuge mit `-warnings-as-errors` waren erfolgreich.

| Prüfung | Beobachtung im Fenster und im Labor |
| --- | --- |
| Netzwerke | In jedem Projekt war nur sein eigenes `lan` sichtbar. „Abbrechen“ beim Löschen von `edge-dmz/lan` ließ beide Einträge im Supervisor bestehen. Die bestätigte Löschung von `edge-alt/lan` entfernte dessen Zeile und ließ `edge-dmz/lan` in der Datenbank. Beide Dialoge zeigten das betroffene Projekt und den Netznamen. |
| Container | Die beiden Listen enthielten getrennte Container-IDs. Im jeweiligen Inspect erschien der projektspezifische Wert. Bei `edge-dmz` wechselte der Detailstatus von `exited` auf `running`; der Worker erhielt genau einen Startauftrag. Nachdem der Test die Docker-VM von `edge-alt` als gestoppt gemeldet hatte, erschien „Docker-VM ist gestoppt“. Der Worker erhielt in diesem Zustand keinen Docker-Aufruf. |
| Image-Ersetzung | „Abbrechen“ im Dialog für `ubuntu@v1` erhielt den Dateiinhalt `fixture-old` und löste keinen Image-Auftrag aus. Nach „Ersetzen“ erhielt der Worker genau einen Rebake für `ubuntu`, Tag `v1`. |
| Job und Builder-Log | Der Supervisor vergab `f772ccf5-c285-4c5c-a685-3647f067e650`. Während er `running` meldete, zeigte das Fenster `[builder-serial] fixture preparing`. Nach dem Wechsel zu Netzen und zurück standen dieselbe ID und dieselbe Zeile im Fenster. Nach Freigabe des Workers erschienen „Erfolgreich“ und `[builder-serial] fixture sealed`. Der Kontrollabruf bestätigte dieselbe Job-ID, `succeeded`, die letzte Logzeile und den neuen Tag-Inhalt `fixture-new`. |

Bei einem früheren Lauf schlug der Worker beim Schreiben der Testdatei fehl. Die App zeigte „Fehlgeschlagen“ und den Fehlertext im Job-Log. Der erfolgreiche Lauf verwendete eine temporäre Datei direkt im privaten Laborordner.

## Zusätzliche Fensterfälle für #128

Am 3. Dezember 2026 legte die signierte App auf dem GitHub-Runner mit macOS 26.7.2 (25G332) im Projekt `edge-dmz` den Fixture-Container `lab-worker` an. Das Formular übergab `fixture/echo:local`, `127.0.0.1:8080:80` und `GREETING=hello lab`. Die zurückgegebene volle ID öffnete das Inspect der passenden Kurz-ID `c0ffee123456`. Beim Abbruch von Stop und Restart blieb die Startzeit erhalten. Die bestätigten Aktionen ergaben insgesamt vier Worker-Aufrufe in der Reihenfolge Run → Stop → Start → Restart. Am Ende zeigte die Liste den laufenden Container mit IP und Port. Inspect bestätigte Env, Portbindung und eine neue Startzeit. [Fensterlauf](https://github.com/frankhildebrandt/vzctl/actions/runs/47001253396/job/143894195806)

Im selben Lauf wählte der Treiber `ubuntu-22.04` im Katalog. Pull erschien als erfolgreicher Supervisor-Job `75c43f91-2905-417e-9b66-507cbc79dacf`. Das Fenster zeigte das heruntergeladene Fixture ohne Tag. `bad/tag` sperrte Bake, Seal und Rebake. Beim anschließenden Klick auf Bake mit `lab-v2` meldete AX den Fehler `-25204`. Die Logansicht verwendet jetzt dieselbe Momentaufnahme für Zeilen und Inhalt. Der Test klickt einmal und wartet auf die auftragsspezifische Logzeile.

Die korrigierte Socketprobe zeigte je eine eigene Job-ID für Pull, Bake und Seal. Nach Bake war ausschließlich `lab-v2` gebacken, nach Seal zusätzlich versiegelt. Der bestehende Eintrag `ubuntu@v1` blieb erhalten. Der Fensterlauf der Korrektur ist für Build `676fe0d` angefordert. Für die Abnahme muss dort der Schritt „Select catalog image, pull, validate tag, bake and seal“ bestehen. [Fensterlauf der Korrektur](https://github.com/frankhildebrandt/vzctl/actions/runs/47002688649/job/143899319427)

## Aufbau

Der Test öffnet eine neue Instanz der signierten Beta `dev.vzctl.ui.native-beta` und bedient ihr macOS-Fenster über die Bedienungshilfen. Ein eigener M0-Supervisor läuft mit Unix-Socket, Projektordnern und SQLite-Datenbank unter einem frischen, privaten Laborverzeichnis. Die Projekte `edge-dmz` und `edge-alt` haben jeweils ein Netz namens `lan`; die Adressen sind `10.71.0.0/24` und `10.72.0.0/24`. Der Supervisor legt beide Netze per REST mit Backend `docker` an. Das benötigt keine Host-Bridge.

Der Supervisor führt die Container- und Image-Aufträge mit einem kleinen Testworker aus. Dieser liefert pro Projekt einen unterscheidbaren Container, protokolliert jeden Schreibauftrag und kann eine gestoppte Docker-VM melden. Beim Rebake aktualisiert er eine Testdatei. Die REST-Aufrufe, Job-IDs, Statusübergänge und Übernahme der Logzeilen aus stderr stammen vom echten Supervisor. Docker-Engine, Builder-VM, Image-Download und Festplatteninhalt eines bootfähigen Images liegen außerhalb dieser Fensterabnahme.

## Nachstellen

Lokal genügt ein gebauter Supervisor für die fensterlose REST-Probe. Für die signierten Fenster nutzt der Ressourcen-Workflow einen GitHub-gehosteten macOS-26-Runner. Jeder Bedienablauf bekommt einen eigenen Supervisor und neue Testdaten. Der Treiber schließt die eigene App-Instanz und entfernt sein Labor beim Beenden. [Workflow](../../.github/workflows/native-resources.yml)

```sh
swift build --package-path daemon --product vz-supervisor -Xswiftc -warnings-as-errors
export VZCTL_LAB_SUPERVISOR_BIN="$PWD/daemon/.build/debug/vz-supervisor"
scripts/native-app-lab/check-resources.sh --probe
```

`--probe` prüft beide Abläufe direkt am privaten REST-Endpunkt. Auf dem Runner bedient derselbe Treiber stattdessen die App über die Bedienungshilfen. Er vergleicht das sichtbare Ergebnis mit dem REST-Inventar und den protokollierten Worker-Aufrufen. Die einzelnen Schritte lassen sich über `images` und `containers` auswählen.
