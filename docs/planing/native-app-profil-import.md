# Abnahme des nativen Profilimports

Am 2. Dezember 2026 lief der Import für #127 auf macOS 27.2.1 (arm64, Swift 6.4.2). Die signierte native Testkopie hatte eine eigene Bundle-ID, eigene Preferences und einen privaten REST-Testsocket. Als Eingabe diente eine Kopie des 167 Byte großen Exports aus dem echten Tauri-Speicherdialog. Sie enthielt das Laborprojekt `edge-dmz`, `openedAt: 1796248781000`, `deDE` und `business-gray`.

| Prüfung | Beobachtung |
| --- | --- |
| Import über den Dateidialog in den Einstellungen | Deutsch und Business Gray waren ausgewählt. Unter **Zuletzt geöffnet** ließ sich der Projektordner öffnen. |
| Sprache auf Englisch setzen und über **Zuletzt geöffnet** erneut importieren | Die Oberfläche bestätigte den Import auf Englisch. |
| Datei mit Version 2 wählen | Die Fehlermeldung nannte Version 2 und die unterstützte Version 1. |
| Zusätzliches Profil mit fehlendem Ordner einlesen, Ordner zuordnen und erneut importieren | Die App zeigte den fehlenden Pfad. Der zugeordnete Ordner war anschließend verfügbar. Beim Reimport blieb die Zuordnung bestehen. |
| Projektdatei und Test-Supervisor prüfen | Die Konfiguration von `edge-dmz` blieb bytegleich. Das private State-Verzeichnis enthielt nur den Testsocket. Bis zum ausdrücklichen Öffnen zeichneten die REST-Logs ausschließlich GETs auf. Erst **Öffnen** registrierte das Projekt mit `POST /v1/stacks` am Test-Supervisor. |
| Nach dem nativen Import zur Tauri-App zurückkehren | Nach dem Neustart des privaten M0-Supervisors und des dedizierten Tauri-Bundles zeigte `/projects` weiterhin `edge-dmz`. Unter `/settings` waren Deutsch und Business Gray ausgewählt. Der Export blieb bytegleich und die App beendete sich regulär. |

Alle 36 Swift-Tests und der Release-Build bestanden mit `-warnings-as-errors`. Die Tests umfassten die 4-MiB-Grenze einschließlich LF, einen Verlauf mit 802 Projekten, ungültige Dateien ohne Teilübernahme, leere Profile und den Reimport mit neu geladener Preferences-Instanz. Auch die Zwei-Fenster-Abnahme aus #124 bestand.

## Nachstellen

Vom Repository-Stamm ausführen. Für die Fenstertests braucht der Runner macOS-Bedienungshilfen. Das Importskript erzeugt standardmäßig ein eigenes Beispiel. Als optionales Argument akzeptiert es den Pfad zum oben beschriebenen Tauri-Export.

```sh
swift test --package-path apps/vzctl-macos -Xswiftc -warnings-as-errors
apps/vzctl-macos/build-app.sh
scripts/native-app-lab/verify-profile-import.sh
scripts/native-app-lab/verify-diagnostics.sh
```
