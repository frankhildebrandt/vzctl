---
title: macOS-App
description: Die native vzctl-App — Dashboard, Betrieb, VMs, Topologie und Schnellzugriff im Überblick.
---

Die native App ist die grafische Oberfläche für vzctl ab macOS 26. Sie spricht
mit demselben Supervisor wie die CLI. Jede Änderung an Projekten landet in
`hypernetwork.config.yaml`. Installation siehe [Installation](/vzctl/docs/guides/install/).

Die Bilder zeigen Beispieldaten aus dem Render-Skript
`scripts/native-app-lab/render-design.py`.

## Dashboard

![Dashboard mit vier Projekten: edge-dmz wird abgeglichen, build-lab läuft, picker-project und playground sind gestoppt](../../../../assets/app/dashboard.webp)

Das Dashboard zeigt alle registrierten Projekte mit Stackzustand, letztem
Öffnen und laufendem Auftrag. Die Kacheln oben führen zu Projekten, VMs, Netzen
und Images. Ein gestoppter Stack ist ein normaler Zustand und erscheint neutral.
Echte Probleme stehen rot direkt unter dem Projektpfad.

- **Projekt anlegen …** schreibt eine neue `hypernetwork.config.yaml` in einen Unterordner.
- **Ordner öffnen …** registriert einen vorhandenen Stack.
- Stacks aus CLI, REST-API und MCP erscheinen von selbst: `vzctl stack init`,
  `up`, `apply` und `down` melden ihr Verzeichnis an.
- Ein Klick auf die Zeile öffnet das Projekt.

## Betrieb

![Betrieb von edge-dmz mit laufendem Apply bei 68 Prozent, Fortschrittslog, VM-Liste und Ingress-Adressen](../../../../assets/app/betrieb.webp)

Im **Betrieb** stehen Stackzustand, Befehle und der laufende Auftrag.
**Plan** und **Diff** lesen nur. **Up**, **Apply** und **Down** fragen vor dem
Start nach. **Stack entfernen …** führt nach Bestätigung `down --purge` aus.

Job-ID, Fortschritt und Log bleiben beim Wechsel zwischen Seiten und Fenstern
erhalten. Nach einem Verbindungsverlust fragt die App denselben Job erneut ab.

![Gestoppter Stack playground mit der Karte „Der Stack ist gestoppt“ und dem Knopf Up](../../../../assets/app/betrieb-gestoppt.webp)

Die Karte unter dem Stackzustand nennt den nächsten sinnvollen Schritt: **Up**
bei einem gestoppten Stack, **Fortsetzen** nach einer Unterbrechung, **Plan**
bei einem laufenden Stack.

## Virtuelle Maschinen

![VM-Liste von edge-dmz mit vier laufenden VMs](../../../../assets/app/vms.webp)

**Virtuelle Maschinen** zeigt die VMs eines Projekts, **Alle VMs** das ganze
Host-Inventar. Starten, Stoppen und Terminal stehen direkt in der Zeile.
**VM erstellen …** legt im Projekt eine Deklaration an. Der nächste Apply
erstellt das Bundle.

### VM-Seite

![VM-Seite edge-dmz/host mit Live-Logs von docker.service](../../../../assets/app/vm-logs.webp)

Die VM-Seite hat feste Tabs: **Logs**, **Übersicht**, **Mounts**, **Dienste**,
**Serielles Log** und **Inspect**. Nach einem Trenner folgen die offenen
Konsolen- und Shell-Sitzungen; **×** schließt sie. Rechts neben dem Titel laufen
CPU, RAM und IOPS als Verlauf mit.

Aktionen stehen in der Titelleiste und wechseln mit dem Kontext: Starten,
Stoppen und Neustarten, **Konsole** und **Neue Shell**, im Tab **Logs**
**Ansicht anhalten** bzw. **Zurück zu Live**, in einer Sitzung **Trennen**.

Bei VMs mit aktivierter **Grafischer Konsole** öffnet **Bildschirm öffnen**
das native Mac-Fenster der laufenden VM. Du findest den Befehl auch im
Kontextmenü der VM-Liste. Schließt du das Fenster, läuft Linux weiter.
Öffne es erneut, um in derselben Sitzung weiterzuarbeiten.

Du kannst die Grafik in den VM-Ressourcen oder in der Topologie einschalten.
Die Änderung gilt beim nächsten VM-Start. Für eine Desktop-Oberfläche brauchst
du im Gast einen Fenstermanager oder eine Desktop-Umgebung wie Xfce.

- **Logs** zeigt Journald-Units und vom Gast veröffentlichte Quellen. Die Quelle
  wählt das Auswahlfeld vor dem Textfilter.
- **Konsole** öffnet die serielle Konsole.
- **Neue Shell** startet eine interaktive Shell über den Gast-Agenten
  (Capability `exec_tty`). **Ctrl-P Ctrl-Q** trennt die Sitzung.

![Übersicht der VM mit Zustand, Herkunft, Ressourcen, Gast-Agent und Messwerten](../../../../assets/app/vm-uebersicht.webp)

Die **Übersicht** zeigt Ressourcen und Agent-Zustand.
**Ressourcen ändern …** schreibt zuerst die Projektdatei und wendet die
Änderung dann auf das Bundle an.

![Diensteliste mit Filter Alle, Aktiv und Inaktiv](../../../../assets/app/vm-dienste.webp)

Unter **Dienste** stehen die systemd-Units des Gasts. Die Zähler auf den
Filtern zeigen vorab, wie viele Units laufen. Stoppen und Neustarten fragen nach.

## Topologie

![Topologie-Karte von edge-dmz mit den Netzen dmz, lan und containers sowie Routen](../../../../assets/app/topologie-karte.webp)

**Topologie** ist der Editor für Netze, VMs, Routen und Firewall-Regeln.
Die **Karte** zeigt jedes Netz als Bahn mit seinen VMs und Routern.
Der Inspektor rechts bearbeitet das gewählte Element.

![Zugriffsmatrix: welches Netz welches andere erreicht](../../../../assets/app/topologie-zugriff.webp)

**Zugriff** zeigt als Matrix, welches Netz welches andere erreicht. Eine Zelle
anklicken ändert die Regeln. **Liste** zeigt alle Elemente als Tabelle.

![Dialog „Änderungen speichern“ mit der Liste der neuen Elemente](../../../../assets/app/topologie-speichern.webp)

**Speichern** (**⌘S**) zeigt zuerst alle Änderungen. Danach schreibt die App
`hypernetwork.config.yaml` und prüft sie mit `vzctl validate`. Kommentare und
unbekannte Felder bleiben erhalten. Laufende VMs ändern sich erst mit Plan/Apply.

## Netze

![Alle Netze mit Default-Netz shared und den Netzen von edge-dmz](../../../../assets/app/netze.webp)

**Netze** zeigt das Default-Netz und alle Projektnetze mit CIDR und Backend.
Neue Netze entstehen in der Topologie eines Projekts.

## Externer Datenträger

Unter **Einstellungen → Speicherort der VMs** wählst du, wo VMs und Images
liegen: auf diesem Mac oder auf einem externen APFS-Volume. Stacks können einen
eigenen Speicherort bekommen. Ein Umzug fragt vorher nach, stoppt laufende VMs
und startet sie danach wieder.

Fehlt der Datenträger, zeigt die App oben auf jeder Seite eine Warnung mit
seinem Namen und den betroffenen VMs. In der VM-Liste steht dann **Datenträger
„…“ fehlt**. Mehr dazu unter
[Externer Datenträger](/vzctl/docs/guides/storage/).

## Default-Docker

**Host → Default-Docker** zeigt die [Default-Docker-VM](/vzctl/docs/guides/docker/#default-docker-vm):
Zustand, Größe (aktiv, beim nächsten Start, eingestellt), letzte Nutzung,
Idle-Stop, Prune und Trim mit freigegebenem Platz, darunter ihre Container
nach Herkunft. Gestoppt ist ein normaler Zustand. **Starten** legt die VM bei
Bedarf an, **Container erstellen** startet sie vorher. **Stoppen** und **Jetzt
aufräumen** fragen nach. Die Einstellungen stehen unter **Einstellungen →
Default-Docker-VM**; gespeichert werden nur geänderte Werte.

## Schnellzugriff und Kürzel

![Schnellzugriff mit Aktionen und VMs](../../../../assets/app/schnellzugriff.webp)

**⌘K** öffnet den Schnellzugriff auf Projekte, VMs, Seiten und Aktionen.
**⌘/** zeigt alle Kürzel.

| Bereich | Kürzel |
| --- | --- |
| Navigation | **⌘0** Dashboard, **⌘1**–**⌘8** Seiten des Projekts, **⌃1**–**⌃9** Projekt wechseln |
| Projekt | **⇧⌘P** Plan, **⇧⌘D** Diff, **⌥⌘↑** Up, **⌥⌘↩** Apply, **⌥⌘↓** Down |
| VM | **⌃⌘U** starten, **⌃⌘X** stoppen, **⌘T** Shell, **⇧⌘T** Konsole, **⌘L** Live-Logs |

Das Symbol in der Menüleiste zeigt den Zustand aller Projekte. Es startet und
stoppt Stacks und VMs auch ohne offenes Fenster.

## Dunkler Modus

![Betrieb von edge-dmz im dunklen Modus](../../../../assets/app/betrieb-dunkel.webp)

Unter **Einstellungen → Darstellung** wählst du Hell, Dunkel oder System.
Topologie und Terminal folgen der Auswahl.

## Bilder neu erzeugen

```bash
python3 scripts/native-app-lab/render-design.py /private/tmp/vz-design-bilder
VZCTL_TOPOLOGY_PREVIEW_OUTPUT=/private/tmp/vz-topologie \
  swift test --package-path apps/vzctl-macos --filter exportTopologyPreviews
```

Beide Läufe rendern die echten SwiftUI-Ansichten unsichtbar mit festen
Testdaten. Für die Doku werden die Bilder als WebP unter
`apps/docs/src/assets/app/` abgelegt.
