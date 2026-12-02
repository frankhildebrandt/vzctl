# M3-Abnahme der nativen Ressourcenansichten

Am 2. Dezember 2026 lief die Fensterabnahme auf einem MacBook Pro mit M1 Pro und macOS 27.2.1 (26B131) vollständig durch. Das geprüfte Beta-Binary hatte den SHA-256 `e1941ba80931e02d9a70ea97e755963803a501a262182cec04c03d912b5dc7e2`, der Supervisor `9e3c3459a06ebbf6bef8885b8e24b4091ea1e370a9387ab8857ca0cd5e302046`. Die Signaturprüfung des Release-Bundles und die Kompilierung der Testwerkzeuge mit `-warnings-as-errors` waren erfolgreich.

| Prüfung | Beobachtung im Fenster und im Labor |
| --- | --- |
| Netzwerke | In jedem Projekt war nur sein eigenes `lan` sichtbar. „Abbrechen“ beim Löschen von `edge-dmz/lan` ließ beide Einträge im Supervisor bestehen. Die bestätigte Löschung von `edge-alt/lan` entfernte dessen Zeile und ließ `edge-dmz/lan` in der Datenbank. Beide Dialoge zeigten das betroffene Projekt und den Netznamen. |
| Container | Die beiden Listen enthielten getrennte Container-IDs. Im jeweiligen Inspect erschien der projektspezifische Wert. Bei `edge-dmz` wechselte der Detailstatus von `exited` auf `running`; der Worker erhielt genau einen Startauftrag. Nachdem der Test die Docker-VM von `edge-alt` als gestoppt gemeldet hatte, erschien „Docker-VM ist gestoppt“. Der Worker erhielt in diesem Zustand keinen Docker-Aufruf. |
| Image-Ersetzung | „Abbrechen“ im Dialog für `ubuntu@v1` erhielt den Dateiinhalt `fixture-old` und löste keinen Image-Auftrag aus. Nach „Ersetzen“ erhielt der Worker genau einen Rebake für `ubuntu`, Tag `v1`. |
| Job und Builder-Log | Der Supervisor vergab `f772ccf5-c285-4c5c-a685-3647f067e650`. Während er `running` meldete, zeigte das Fenster `[builder-serial] fixture preparing`. Nach dem Wechsel zu Netzen und zurück standen dieselbe ID und dieselbe Zeile im Fenster. Nach Freigabe des Workers erschienen „Erfolgreich“ und `[builder-serial] fixture sealed`. Der Kontrollabruf bestätigte dieselbe Job-ID, `succeeded`, die letzte Logzeile und den neuen Tag-Inhalt `fixture-new`. |

Bei einem früheren Lauf schlug der Worker beim Schreiben der Testdatei fehl. Die App zeigte „Fehlgeschlagen“ und den Fehlertext im Job-Log. Der erfolgreiche Lauf verwendete eine temporäre Datei direkt im privaten Laborordner.

## Aufbau

Der Test öffnet eine neue Instanz der signierten Beta `dev.vzctl.ui.native-beta` und bedient ihr macOS-Fenster über die Bedienungshilfen. Ein eigener M0-Supervisor läuft mit Unix-Socket, Projektordnern und SQLite-Datenbank unter einem frischen, privaten Laborverzeichnis. Die Projekte `edge-dmz` und `edge-alt` haben jeweils ein Netz namens `lan`; die Adressen sind `10.71.0.0/24` und `10.72.0.0/24`. Der Supervisor legt beide Netze per REST mit Backend `docker` an. Das benötigt keine Host-Bridge.

Der Supervisor führt die Container- und Image-Aufträge mit einem kleinen Testworker aus. Dieser liefert pro Projekt einen unterscheidbaren Container, protokolliert jeden Schreibauftrag und kann eine gestoppte Docker-VM melden. Beim Rebake versiegelt er eine Testdatei. Die REST-Aufrufe, Job-ID, Statusübergänge und Übernahme der Builder-Zeilen aus stderr stammen vom echten Supervisor. Docker-Engine, Builder-VM, Image-Download und Festplatteninhalt eines bootfähigen Images liegen außerhalb dieser Fensterabnahme.

## Nachstellen

Voraussetzungen sind ein lokal gebauter Release-Supervisor, das signierte Beta-Bundle, die M0-Laborskripte, eine angemeldete macOS-Sitzung und Bedienungshilfe-Zugriff für den Testtreiber. Der Treiber schließt die eigene App-Instanz und entfernt sein Labor beim Beenden.

```sh
export VZCTL_M0_LAB_DIR="$PWD/scripts/native-app-lab"
export VZCTL_LAB_SUPERVISOR_BIN="$PWD/daemon/.build/release/vz-supervisor"
scripts/native-app-lab/check-resources.sh --probe
scripts/native-app-lab/check-resources.sh 'apps/vzctl-macos/.build/vzctl Native Beta.app'
```

`VZCTL_M0_LAB_DIR` kann auch auf eine separat ausgecheckte M0-Version zeigen. `--probe` prüft die registrierten Testprojekte, Netzwerke, Container und den versiegelten Tag direkt am lokalen REST-Endpunkt.
