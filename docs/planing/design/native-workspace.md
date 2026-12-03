# Gestaltung des nativen Projektfensters

Im täglichen Betrieb braucht man zuerst den Projektnamen, den Zustand des Stacks und den Fortschritt des letzten Befehls. ImageGen hat dafür eine dunkle Arbeitsfläche mit violettem Akzent und einem Stapelsymbol vorgeschlagen. Das Motiv verbindet Dashboard, Projektnavigation und Betrieb. Im hellen Modus trägt ein dunkleres Violett dieselbe Bedeutung.

| Entwurf | Aus der App |
| --- | --- |
| [Designboard mit den drei Anmerkungen von ImageGen](native-workspace-konzept.png) | [Projektbetrieb, dunkel](native-betrieb-dunkel.png) · [Dashboard, hell](native-dashboard-hell.png) |

## Was die Gestaltung beim Arbeiten verändert

- **Den Grund einer Warnung sehen.** In der hellen Dashboard-Aufnahme sind zwei Stacks gestoppt. Bei `picker-project` steht die fehlgeschlagene Host-DNS-Prüfung direkt unter dem Projektpfad. `playground` zeigt nur den neutralen Zustand „Gestoppt“. Der laufende Apply von `edge-dmz` zeigt in derselben Liste 68 % Fortschritt.
- **Projekt erkennen.** Der Name steht über den Werkzeugen in der Seitenleiste. Im Arbeitsbereich stehen Name und Ordnerpfad zusammen. Auf dem Dashboard öffnet die ganze Projektzeile das Projekt. Der sekundäre Knopf zum Vergessen hat eine eigene Bestätigung.
- **Die passende Aktion wählen.** Plan und Diff stehen als lesende Befehle zusammen. Apply erhält den Akzent. Down und „Stack entfernen …“ erklären ihre jeweilige Wirkung vor dem Ausführen. Ein gestoppter Stack erhält ein Pausensymbol und die Beschriftung „Gestoppt“.
- **Wissen, was als Nächstes kommt.** Unter dem Stackzustand steht ein Satz mit genau einem Knopf: Up bei einem gestoppten Stack, Fortsetzen nach einer Unterbrechung, Plan bei einem laufenden Stack, Apply nach einem Plan mit Änderungen. Ein leerer Host zeigt die vier Schritte bis zum ersten Stack.
- **Von überall steuern.** Punkte in der Seitenleiste und das Symbol in der Menüleiste zeigen denselben Projektzustand. Menü, Kontextmenü, Schnellzugriff und Kürzel führen dieselben Befehle aus und teilen eine Bestätigung im Fenster.
- **An der VM bleiben.** Logs, Terminal, Übersicht, Mounts, Dienste und Inspect sind Bereiche einer Seite. Früher lag die Verwaltung in einem Dialog über den Logs.
- **Einen Auftrag verfolgen.** Schritt, Prozentwert und Log stehen zusammen, vor der VM-Liste und den Ingress-Adressen. Ein Fensterwechsel kann den laufenden Auftrag wieder anzeigen. Die Daten stammen aus dem bestehenden Supervisor. Bei 725 Punkten Fensterbreite rücken Aktionen in zwei Zeilen und Dashboard-Kacheln in zwei Spalten.
- **Im Editor und Terminal weiterarbeiten.** Topologie und Terminal sind native Ansichten. Die Topologie zeigt Netze als Spuren und VMs als Karten, dazu eine Zugriffsmatrix und eine Liste; vor dem Speichern stehen die Änderungen an `hypernetwork.config.yaml` in einer Prüfung. Ein Wechsel unter „Darstellung“ färbt beide um. Der Editor behält seinen ungespeicherten Entwurf und das Terminal seine Ausgabe. Bei „System“ folgt jedes Werkzeug dem hellen oder dunklen Mac-Fenster.

Im Bereich „Dienste“ einer VM stehen die Zähler auf den Filterknöpfen. Damit sieht man vor dem Filtern, wie viele Units laufen. Aktive Dienste, wartende Timer und lauschende Sockets stehen zuerst. Ein abgeschlossener Einmaldienst bleibt unter „Inaktiv“ mit seinem ursprünglichen systemd-Zustand sichtbar. [Diensteliste im hellen Modus](native-dienste-hell.png)

## Die Ansichten nachstellen

`python3 scripts/native-app-lab/render-design.py /private/tmp/vz-design-bilder` rendert Dashboard und Betrieb bei 1100 und 725 Punkten Breite, dazu VM-Liste, VM-Seite, Netze, gestoppten Stack, Schnellzugriff und Kürzelübersicht. Die Diensteliste wird mit 620 Punkten Breite auf Deutsch in Hell und auf Englisch in Dunkel geprüft. Nach der Aufnahme schaltet der Test am AppKit-Regler auf inaktive Dienste und zurück. Ein lokaler Testserver liefert feste Supervisor-Antworten. Alle Fenster bleiben bei diesem Bildtest unsichtbar.

<details>
<summary>Originalbriefing für das integrierte ImageGen</summary>

Use case: ui-mockup. Design a genuinely distinctive, shippable native macOS 26 interface for "vzctl", a local hypervisor and declarative DevStack workbench for developers. You are the product designer. Choose a coherent visual direction yourself for an app that is currently a plain list of grey buttons. The app manages local projects (YAML), virtual machines, networks, images, jobs, diagnostics, consoles and terminals. A user opens a project, runs Plan or Diff, then Apply, and watches its progress and log. They must immediately recognize which project is selected, whether its VMs are running or stopped, and whether an operation needs intervention. A stopped project is a normal state. Destructive operations require confirmation. Audience: daily Mac user who likes useful density, precise typography, keyboard navigation and considered visual details.

Deliver one high-fidelity landscape design board. Most of the image is ONE front-facing macOS app window with readable German UI in the selected project's "Betrieb" screen, shown in your chosen appearance. Preserve recognizable native macOS window chrome, a compact contextual sidebar (vzctl brand -> Dashboard at top, selected project "edge-dmz", project tools, Settings at bottom), and clear hierarchy. Show a credible project title and path, stack status, safe/read-only commands Plan and Diff, lifecycle actions Up, Apply, Down, a visible running job with percentage and a few lines of monospaced log. Find an elegant way to demote dangerous "Purge" yet keep it discoverable. Keep everything legible and realistically implementable with SwiftUI, system symbols and flat/native shapes. Data and labels should be useful; no invented metrics or sparklines, slogans, fake notifications, sci-fi graphics, background photography, or marketing. A second dashboard layout does not need to be drawn. Outside the app frame, along the bottom of the design board, include exactly three short German designer annotations, giving your visual and usability rationale for your specific choices. These are design notes outside the product. Give the app a recognizable visual signature and offer a practical direction that also translates to light/dark appearance.

</details>
