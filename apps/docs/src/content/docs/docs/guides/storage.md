---
title: Externer Datenträger
description: VMs und Images auf eine externe APFS-Platte legen und umziehen.
---

VMs und Images können auf einer externen Platte liegen. Sie muss mit **APFS**
formatiert sein, denn nur dort teilen sich VMs ihr Basis-Image.

## Alles umziehen

```bash
vzctl storage status
vzctl storage default "VM-Platte" --migrate
```

Der zweite Befehl legt neue VMs künftig auf „VM-Platte“ ab und zieht Images und
vorhandene VMs um. Laufende VMs werden gestoppt und danach wieder gestartet.
Mit `internal` statt des Namens geht es zurück auf den Mac.

Ohne `--migrate` gilt die Wahl nur für neue VMs.

## Einen Stack umziehen

```bash
vzctl storage move shop --to "VM-Platte"
vzctl storage move shop --to default
```

Ein Stack mit eigenem Speicherort bleibt dort, auch wenn sich der Standard
ändert. In der App findest du beides unter **Einstellungen → Speicherort der
VMs**. Die Wahl gilt für diesen Mac und steht nicht in
`hypernetwork.config.yaml`.

## Wenn die Platte fehlt

Die VMs bleiben sichtbar und zeigen, welcher Datenträger fehlt. Ein Start bricht
mit einem Hinweis ab. Schließe die Platte an und starte erneut. Ein neuer Name
der Platte ist kein Problem.

Stoppe die VMs, bevor du die Platte auswirfst. Trennst du sie im Betrieb,
beendet vzctl die betroffenen VMs sofort. Nicht gespeicherte Daten gehen dabei
verloren.

## Zugriff erlauben

macOS fragt beim ersten Mal, ob `vz-supervisor` auf Wechselmedien zugreifen
darf. Bis du antwortest, zeigt vzctl **Zugriff bestätigen** und startet die VMs
auf dieser Platte nicht. Erlaube den Zugriff und starte erneut.

Meldet vzctl **Kein Zugriff**, erlaube in den Systemeinstellungen unter
**Datenschutz & Sicherheit → Dateien und Ordner** den Zugriff auf Wechselmedien.
