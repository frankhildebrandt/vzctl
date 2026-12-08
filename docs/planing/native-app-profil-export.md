# Tauri-Profilexport im Mac-Fenster

Am 2. Dezember 2026 wurde der Export aus #127 auf macOS 27.2.1 (arm64) über den nativen Speicherdialog geprüft. Das Release-Testbundle hatte die Kennung `dev.vzctl.ui.profilecheck` und einen eigenen WebKit-Profilspeicher. Ein privater Supervisor stellte das Beispielprojekt `edge-dmz` über einen Unix-Socket bereit.

| Aktion | Beobachtetes Ergebnis |
| --- | --- |
| In den Einstellungen Deutsch und Business Gray wählen, anschließend „Profil exportieren …“ | Der native Speicherdialog schlug `vzctl-ui-profile.json` vor. |
| Abbrechen | Die Oberfläche meldete „Export abgebrochen.“ Der Zielordner enthielt keine Exportdatei. |
| Erneut exportieren und im Laborordner sichern | Die Oberfläche meldete „Profildatei gespeichert.“ Die JSON-Datei hatte 167 UTF-8-Bytes und den Modus `0600`. |
| Test-App regulär beenden und erneut öffnen | Das Projekt erschien wieder in der Projektliste. Beide Einstellungen waren weiterhin ausgewählt. Die Exportdatei blieb bytegleich. |

Die Datei enthielt `version: 1`, genau ein Projekt mit `path`, `name` und `openedAt` (1796248781000 Millisekunden) sowie `locale: deDE` und `theme: business-gray`. Der Pfad zeigte auf das Laborprojekt. Weitere Schlüssel waren nicht enthalten.

## Nachstellen

1. Einen isolierten Supervisor mit registriertem Beispielprojekt starten und dessen Verzeichnis als `LAB` setzen.
2. Unter `apps/vzctl-ui` das Testbundle mit `npm run tauri -- build --bundles app --config '{"identifier":"dev.vzctl.ui.profilecheck","productName":"vzctl Profilecheck"}'` bauen. `APP` auf `src-tauri/target/release/bundle/macos/vzctl Profilecheck.app` setzen. Mit `codesign --verify --deep --strict "$APP"` prüfen. Für diesen Lauf musste das lokale Testbundle mit `codesign --force --sign - "$APP"` signiert werden. Die anschließende Prüfung bestand.
3. Mit `open -n --env "VZCTL_STATE_DIR=$LAB/state" --env "VZCTL_API_LISTEN=unix:$LAB/state/api.sock" "$APP"` starten. Einmal die Projektliste öffnen. Die Schritte aus der Tabelle durchführen. Den frischen Laborordner im Speicherdialog mit ⇧⌘G auswählen.
4. Mit `stat -f '%Lp %z' "$LAB/vzctl-ui-profile.json"` Modus und Dateigröße prüfen. `cat "$LAB/vzctl-ui-profile.json"` zeigt Projekte und Einstellungen. Die Bytezahl hängt auch von der Länge der Projektpfade ab. Nach der Prüfung die Test-App beenden und den Labor-Supervisor stoppen.
