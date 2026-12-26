# Storage v1

Disk-Images von VMs und die Image-Bibliothek können auf einem externen
APFS-Volume liegen. Alles andere im State-Verzeichnis bleibt intern.

## Wahl des Speicherorts

`config/storage.json` im State-Verzeichnis:

```json
{ "default": "internal", "stacks": { "shop": "<volume-uuid>" } }
```

Werte sind `internal` oder die UUID eines Volumes. Stacks ohne Eintrag folgen
dem Default. Eine VM ohne Projekt zählt als eigener Stack mit ihrem Namen. Die Wahl steht bewusst nicht in `hypernetwork.config.yaml`: Ein Volume
gibt es nur auf diesem Mac, die Datei wandert mit dem Git-Repo.

Ein Volume muss APFS und beschreibbar sein. Andere Dateisysteme können keine
Linked Clones. Sie werden mit Exit `27` abgelehnt.

## Dateilayout

| Pfad | Inhalt |
|---|---|
| `volumes/<uuid>` | Link auf `<mountpoint>/vzctl/<uuid>`, die Wurzel dieses State-Verzeichnisses auf dem Volume |
| `volumes/<uuid>/disks/<project>/<vm>-<disk>-<hex>.raw` | Disk einer VM |
| `volumes/<uuid>/bases/*.raw` | Read-only-Kopie eines Basis-Images, wenn die Bibliothek auf einem anderen Volume liegt |
| `volumes/<uuid>/images-<hex>/` | Umgezogene Bibliothek; `images` ist dann ein Link darauf |
| `vms/{project}/{vm}/disk.raw` | Datei oder Link auf eine Disk unter `volumes/<uuid>/disks` |

Bundles mit Manifest, Token und NVRAM bleiben intern. So bleibt eine VM auch
ohne Datenträger sichtbar. Ob eine VM erreichbar ist, entscheidet allein ihr
Link. Wird ein Volume unter anderem Namen gemountet, findet `vzctl` es über die
UUID und erneuert `volumes/<uuid>`.

## Zustand

Jede VM trägt in `vm list`, `vm inspect` (`vm.storage`), `stack status`
(`vms[].storage`) und `storage status` ein Objekt `storage`:

```json
{ "location": "<uuid>", "volume": "VM-Platte", "state": "missing" }
```

`location` ist `internal` oder eine UUID, `volume` fehlt bei `internal`.

| `state` | Bedeutung |
|---|---|
| `available` | erreichbar |
| `missing` | nicht angeschlossen |
| `denied` | angeschlossen, aber macOS verweigert den Zugriff (Datenschutz → Wechselmedien) |
| `waiting` | angeschlossen, aber nach 5 Sekunden ohne Antwort: macOS hält jeden Zugriff an, bis der Dialog für Wechselmedien beantwortet ist |

`storage status` liefert `summary`:

- `default`, `library`: Speicherort des Defaults und der Bibliothek
- `volumes[]`: `uuid`, `name`, `mount`, `filesystem`, `state`, `usable`,
  `problem`, `free_bytes`, `total_bytes`. Bekannte, fehlende Volumes tragen nur
  `uuid`, `name`, `state` und `usable: false`.
- `stacks[]`: `name`, `choice` (`default`, `internal` oder UUID), `vms[]` mit
  `id` und `storage`

`stack status` meldet `VOLUME_UNAVAILABLE` (degraded), `doctor` den Check
`storage.volumes` als WARN.

macOS fragt je Programm. VMs, Jobs und REST laufen unter `vz-supervisor`, die
CLI unter dem Terminal. Der Supervisor schaut nach der Antwort von selbst
erneut nach und meldet `storage.status.changed`.

## Umzug

`storage default <ziel> --migrate` zieht die Bibliothek und alle VMs ohne eigene
Wahl um, `storage move <stack> --to <ziel>` die VMs eines Stacks.

1. Ziel und Quellen müssen erreichbar sein und genug Platz bieten.
2. Laufende VMs werden normal gestoppt.
3. Jede Disk wird kopiert. Blöcke, die dem Basis-Image gleichen, bleiben mit ihm
   geteilt. Nach `fsync` ersetzt ein atomarer Rename den alten Eintrag. Erst
   dann wird die alte Datei gelöscht.
4. Die Wahl wird zuletzt gespeichert. Genau die VMs, die vorher liefen, starten
   wieder.

Ein abgebrochener Umzug lässt sich wiederholen. Jede VM liegt dabei vollständig
am alten oder am neuen Ort. VMs, die schon gestoppt waren, startet die
Wiederholung nicht. Während eines Umzugs warten `vm create` und Image-Commands
nicht, sie brechen mit Exit `27` ab.

## Fehlender Datenträger

- `vm start`, `up` und `apply` ändern nichts und liefern Exit `27` mit dem Namen
  des Volumes. Der Supervisor lehnt den Start auch direkt ab (`409
  failed_precondition`). Das gilt auch, solange macOS den Zugriff sperrt oder auf
  eine Antwort wartet. Der Start hängt dann nicht.
- `vm delete` verweigert ebenfalls. Mit `--force` bleiben unerreichbare
  Platten als `abandoned_disks` auf dem Volume zurück. `down --purge --dry-run`
  zeigt eine eindeutig zugeordnete, getrennte Platte mit `external: true`
  und `action: keep`. Beim Entfernen des Bundles bleibt die Platte erhalten.
  Die CLI listet ihren Pfad in `abandoned_disks` auf.
  Eine fehlende Datei auf einem erreichbaren Volume, unklare Links oder
  gesperrter Zugriff blockieren Purge. Nach dem Wiederverbinden ist eine
  neue Vorschau erforderlich.
- Verschwindet das Volume im Betrieb, beendet der Supervisor die VM hart und
  setzt sie auf `failed`. Damit schreibt sie nicht weiter auf ein Laufwerk, das
  es nicht mehr gibt. Nicht geschriebene Daten sind verloren. Deshalb VMs vor
  dem Auswerfen stoppen.
