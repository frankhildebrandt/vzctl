# Debian 13 mit Xfce im Mac-Fenster

Das Beispiel startet eine ARM64-VM mit 2 vCPUs, 4 GiB RAM und 16 GiB
Root-Festplatte. Apples Virtualization.framework liefert Bildschirm, Tastatur
und Maus. Der Alias `debian-13-raw` verwendet Debians fertige RAW-Festplatte.
Auch der erste Download kommt ohne QEMU aus.

## Start

Du brauchst eine angemeldete grafische macOS-Sitzung, die aktuellen Versionen
von CLI, Supervisor und Helper sowie Internetzugang für die erste Einrichtung.
Führe im Wurzelverzeichnis des Repositorys diese Befehle aus.

```bash
vzctl validate -C examples/linux-desktop
vzctl up -C examples/linux-desktop
vzctl vm display linux-desktop/desk
```

Beim ersten Start installiert [Cloud-init](desktop.yaml) Xorg, LightDM,
Xfce, das Terminal und Mousepad. Du kannst den Fortschritt aus einem zweiten
Terminal mit `vzctl vm exec linux-desktop/desk -- cloud-init status --long`
prüfen, sobald der Gast-Agent läuft.

**Lokale Testumgebung.** LightDM meldet den Benutzer `desktop` automatisch an.
Das Konto hat ein gesperrtes Passwort und keine sudo-Rechte. Wer den Bildschirm
über den Supervisor öffnen kann, kann die Sitzung bedienen. Verwende für
vertrauliche Daten einen eigenen Login und deaktiviere die automatische Anmeldung.

## Bedienung

In der macOS-App öffnest du **Alle VMs → linux-desktop/desk → Bildschirm öffnen**.
Ziehe am Fensterrand, um die Arbeitsfläche anzupassen. Der Xfce-Autostart
übernimmt die bevorzugte Größe des virtuellen Monitors per `xrandr`.
Das rote Schließfeld schließt nur das Fenster. `vzctl vm display linux-desktop/desk`
öffnet dieselbe Sitzung wieder. Die serielle Konsole bleibt über
`vzctl vm attach linux-desktop/desk` erreichbar.

Speichere deine Arbeit vor dem Herunterfahren. `vzctl down -C examples/linux-desktop`
stoppt den Stack und erhält die Festplatte.

## Eigene VM

Setze in [hypernetwork.config.yaml](hypernetwork.config.yaml) unter der VM
`graphics: true` und wende die Änderung mit `vzctl apply` an. Bei einer
laufenden VM wird die Grafik erst beim nächsten Start aktiv. Wenn du nur
`graphics` änderst, bleiben Festplatte und Identität erhalten.

Für eine einzeln verwaltete VM gibt es `vzctl vm modify <id> --graphics on`
und `--graphics off`. Installiere den gewünschten Desktop im Gast. Das
Hinzufügen der virtuellen Geräte führt Cloud-init auf einer vorhandenen
Installation nicht erneut aus.
