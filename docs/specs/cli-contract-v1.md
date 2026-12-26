# CLI Contract v1

Diese Spezifikation definiert den stabilen, maschinenlesbaren Vertrag der
`vzctl`-CLI. Sie ergänzt die commandspezifische Dokumentation, insbesondere
[`docs/doctor.md`](../doctor.md), und richtet die Exitcodes an
[ADR 0003](../adr/0003-apply-state.md) aus.

## Ausgabe

- stdout enthält ausschließlich angeforderte Daten.
- Bei `--format json` ist stdout genau ein gültiges JSON-Dokument. Zusätzliche
  Statuszeilen, Fortschritt und Hinweise sind dort nicht erlaubt. Dies gilt
  auch für frühe Parse-, Validierungs- und Laufzeitfehler der JSON-fähigen
  Commands, unabhängig von der Position des `--format json`-Paars.
- stderr enthält Diagnostics für Menschen: Usage-Fehler, Warnungen,
  Fortschritt und Fehlerdetails. Consumers dürfen stderr nicht parsen.
- Ein Fehler darf strukturierte Daten auf stdout liefern. Maßgeblich ist immer
  `exit_code`; Prozess-Exitcode und JSON-`exit_code` müssen identisch sein.
- Human-Ausgabe bleibt der Default. Commands mit Maschinen-Consumer bieten
  `--format json`; Streaming-Commands dürfen stattdessen NDJSON spezifizieren.

Bei einem unbekannten oder fehlenden Verb eines JSON-fähigen Namespace ist
`command` der bekannte Namespace, z. B. `image`. Ein unbekannter Root-Command
verwendet `command=unknown`, Exit `2`. Nach Auflösung einer Operation bleibt
ihr kanonischer Commandname auch im Fehlerfall erhalten; frühe Parserfehler
dürfen den bekannten Namespace verwenden. Human-Hilfe, `skill`, Schemaexport,
Docker-Passthrough und die unten beschriebenen Streams haben eigene Verträge.

## JSON-Envelope

Jedes JSON-Dokument besitzt diese stabilen Felder:

```json
{
  "apiVersion": "vzctl.dev/v1",
  "command": "version",
  "status": "ok",
  "exit_code": 0,
  "summary": {
    "message": "vzctl 0.0.1"
  },
  "version": {
    "cli": "0.0.1"
  }
}
```

| Feld | Vertrag |
|---|---|
| `apiVersion` | exakt `vzctl.dev/v1`; bestimmt die Envelope-Major-Version |
| `command` | kanonischer Command ohne Flags, z. B. `doctor` oder `vm.list` |
| `status` | `ok`, `warn` oder `fail` |
| `exit_code` | Integer, identisch zum Prozess-Exitcode |
| `summary` | kleines Objekt mit stabilen, commandspezifischen Kennzahlen/Texten |
| Payload | commandspezifische Top-Level-Felder, z. B. `checks` oder `version` |

Innerhalb von v1 dürfen optionale Felder additiv ergänzt werden. Bestehende
Felder dürfen nicht umbenannt, entfernt oder semantisch geändert werden.
Breaking Changes benötigen eine neue `apiVersion`. Feldreihenfolge ist nicht
Teil des Vertrags.

`vm.create` liefert ab der Root-Disk-Migration `vzctl.dev/v2`: `disks.root`
beschreibt die konfigurierte Root-Kapazität; die frühere zusätzliche
`disks.data` entfällt. Alle übrigen Commands bleiben auf `vzctl.dev/v1`.

## Status und WARN/FAIL

- `ok`: Operation erfolgreich, keine relevante Warnung.
- `warn`: Operation erfolgreich, aber mit behebbaren Hinweisen, oder ein
  erfolgreich abgefragter Zustand ist noch nicht bereit. WARN führt außerhalb
  der folgenden Health-/Bereitschaftsprüfungen zu Exit `0`.
- `fail`: Operation nicht erfolgreich oder eine dokumentierte harte
  Voraussetzung ist verletzt. Der Exitcode ist ungleich `0`.
- Ausführungsfehler und harte Voraussetzungen verwenden `fail`. Davon
  unterschieden werden erfolgreich gelesene, aber nicht bereite Zustände:
  `stack.status`/Alias `status` liefert `warn/1` bei degraded,
  `kubernetes.status` liefert `warn/24` bei nicht bereiten Clustern,
  `controller.status` und `controller.reconcile` liefern `warn/24` bei
  Pending-/Failed-Claims oder Warnungen. Diese Nonzero-Codes sind beabsichtigt:
  CI und Agenten dürfen den Zustand nicht als bereit behandeln.
- `controller.watch --format json` ist NDJSON. Das `exit_code` jedes Records
  bewertet den jeweiligen Zyklus; es ist nicht der finale Prozesscode des
  laufenden Streams. Ctrl-C beendet den Stream mit `0`.

Für `doctor` sind nur ein nicht gesunder erreichbarer Supervisor und eine nicht
erfüllte macOS-26-Baseline Hard-Fails. Fehlende lokale Builds, Signaturen,
Resolver oder APFS-Empfehlungen bleiben WARN/Exit `0`, soweit
[`docs/doctor.md`](../doctor.md) nichts Strengeres festlegt.

## Stabile Exitcodes

| Code | Bedeutung | Quelle/Beispiel |
|---|---|---|
| `0` | Erfolg; WARN erlaubt | global, `doctor`, `stack.status` healthy |
| `1` | Stack degraded | `stack.status` — CI soll JSON `summary.health` lesen |
| `2` | Usage, unbekannter Command/Flag, oder Stack critical | CLI Usage; `stack.status` |
| `3` | ungültige Eingabe oder Validierung | `doctor`-Optionen |
| `5` | unvollständiges Apply-Journal; Resume/Abort nötig | ADR 0003 |
| `6` | Apply-Lease wird von anderem Holder gehalten | ADR 0003 |
| `10` | Supervisor-Socket oder Health fehlerhaft | `doctor` |
| `11` | Host-Baseline macOS 26 nicht erfüllt/nicht ermittelbar | `doctor` |
| `12` | Command/Backend noch nicht verfügbar oder implementiert | Alpha |
| `13` | Image-Customization fehlgeschlagen | `image seal` |
| `14` | Image-Invariante/Preservation fehlgeschlagen | `image seal` |
| `15` | Image-Marker oder Read-only-State fehlgeschlagen | `image seal` |
| `16` | VM-Root-/Data-Disk-Vorbereitung fehlgeschlagen | `vm create` |
| `17` | Network-Operation fehlgeschlagen | Konflikt, nicht gefunden, vmnet-Rebuild |
| `18` | Route-/Policy- oder Guest-Agent-Operation fehlgeschlagen | Guest-Agent, nftables, `vm.exec` |
| `19` | macOS-Resolver-Operation fehlgeschlagen | Rechte, Kollision, unsicherer Pfad |
| `20` | DNS-Query fehlgeschlagen | Timeout, Protokollfehler oder DNS-RCODE ungleich `NOERROR` |
| `21` | Image-Netzwerk-/Metadatenfehler | Download, Release-Metadaten |
| `22` | Image-Checksum fehlgeschlagen | Upstream-/lokaler Digest-Mismatch |
| `23` | Image-Architektur unsupported | `image pull` ist ARM64-only |
| `24` | Reconciler- oder VM-Lifecycle-Operation fehlgeschlagen | `up`, `apply`, `down`, `vm start|stop|delete` |
| `25` | Host-Service-Lifecycle fehlgeschlagen | `services start|stop|restart` (Helper-Timeout, vz-net bootout, Socket nicht ready) |
| `26` | Debug-Datenquelle oder Voraussetzung fehlgeschlagen | `debug doctor|postgres|mysql|nats` |
| `27` | Externer Datenträger fehlt oder ist unbrauchbar, oder Umzug fehlgeschlagen | `storage default|move`, `vm create|start|delete`, `up`, `apply` |
| `124` | Gesamtfrist abgelaufen | `stack wait` |
| `130` | Abbruch mit Strg-C | `stack wait` |

Exitcodes werden innerhalb von v1 nicht wiederverwendet. Ein Command darf nur
Codes aus dieser Tabelle oder aus seiner commandspezifischen Erweiterung
liefern. `apply` verwendet `5` und `6` für Journal/Lease. Ungültige
Reconciler-Flags liefern `2`, widersprüchliche `--resume --abort` liefern `3`.

## Commands v1 und VM-Create v2

### `vzctl version --format json`

Das Objekt `version` enthält `cli`, `commit` und `source_root`.
Außerhalb eines Git-Checkouts lautet der Commit `unknown`.
`vzctl --version` zeigt die Herkunft auch im Textformat an. Erfolg ist `status=ok`, Exit `0`.

### `vzctl doctor --format json`

Payload: `checks[]` mit stabilen Check-IDs. Die Summary enthält `ok`,
`warnings` und `failures`. Exitcodes: `0`, `3`, `10`, `11`, `12`.

`vzctl doctor --stack|-C <dir>` erweitert die Checks um Stack-Observability
(VMs running, Agent health, Guest-DNS-Probe, deklarative YAML-Probes).
Hints sind actionable (z. B. `vm agent upgrade`, Resolver installieren).

### `vzctl plan|diff|up|apply|down|adopt`

```bash
vzctl plan [-C <directory|config>] [--locked] [--format human|json]
vzctl diff [-C <directory|config>] [--format human|json]
vzctl up [-C <directory|config>] [--force] [--progress plain|ui|off] [--format human|json]
vzctl apply [-C <directory|config>] [--locked] [--force] [--resume|--abort [--reason <text>]] [--journal-id <id>] [--progress plain|ui|off] [--format human|json]
vzctl down [-C <directory|config>] [--purge [--dry-run | --plan-id <id>]] [--progress plain|ui|off] [--format human|json]
vzctl adopt [-C <directory|config>] [--format human|json]
```

Alle Commands verwenden zuerst denselben `hypernetwork/v1`-Validator wie
`vzctl validate`. `plan` und `diff` lesen nur Desired YAML und den bekannten
Actual-State aus Supervisor-SQLite. `up` erzeugt fehlende Ressourcen und
startet gestoppte VMs, löscht aber nichts. Wechselt der `host` einer VM, stoppt
`up` wie `apply` sie auf dem alten Mac (`retain`, `breaking`) und behält ihre Platte. `apply` korrigiert Drift; VM- und
Netz-Recreates sowie Deletes sind `breaking` und benötigen interaktive
Bestätigung oder `--force`. Ohne sie endet der Aufruf vor jeder Änderung mit
Exit `3`; die Meldung nennt jede Action mit Namen und Grund. Ein geändertes
`from` oder `cloudInit` (auch nur der Dateiinhalt) einer bestehenden VM ist
`action=recreate`: Die VM wird samt Disk gelöscht und neu erzeugt. Geänderte
`mounts` sind ein nicht-brechendes `update`; `apply` hängt sie in der laufenden VM
um. `up` führt VM-Änderungen nicht aus und hängt sie mit Verweis auf `vzctl apply` an
`summary.message` an; der Drift bleibt im Plan sichtbar.
`down` stoppt in umgekehrter `dependsOn`-Reihenfolge und braucht auch bei
geänderter Config keine Bestätigung.
Rein additive deklarative Container sind ein nicht-brechendes VM-Update, wenn
alle bestehenden Container, `composeFiles` und sämtliche übrigen VM-Felder
unverändert bleiben. Erste Bindings für einen nachweislich neuen deklarativen
Consumer werden als `create` geplant. Bindings an bestehende Consumer oder
Consumer mit unbekanntem beziehungsweise Compose-basiertem Altbestand bleiben
`recreate`/`breaking`; Änderungen oder Entfernungen bestehender Container sowie
VM-/Netz-/Diskänderungen werden dadurch nicht freigegeben.
`down --purge` hart-killt Helper (`SIGKILL`), löscht ausschließlich Ressourcen mit
`managed-by=vzctl` und passender Project-/Stack-Zuordnung (kein graceful Shutdown).
Fehlt eine zuvor lokal verwaltete VM in der aktuellen YAML und gibt es noch
ihr Bundle oder einen Eintrag in `vm.list`, bricht Purge vor dem ersten Eingriff
mit Exitcode `3` ab. Die Meldung nennt die betroffenen IDs. Die VM nach Prüfung
wieder deklarieren oder die bestätigte Instanz separat entfernen. Bereits
vollständig entfernte VMs und als `remote_vm` geführte Einträge blockieren nicht.
`adopt` ist report-only (kein Lease, kein
Journal, kein Mutate): sichere stale Helper-Locks unter
`$VZCTL_STATE_DIR/helpers/<id>.lock` werden als `actions[]` mit
`action=report`, `kind=helper-lock` gemeldet. Safe bedeutet: Lock-Datei
existiert, `flock(LOCK_EX|LOCK_NB)` gelingt oder die gespeicherte PID ist tot,
und die VM ist in `vm.list` nicht `starting`/`running`. Ohne sichere Orphans
liefert `adopt` einen unveränderten Plan (`actions=[]`, `changed=false`).
Reclaim/`doctor --fix-locks` bleiben späteren Slices vorbehalten.
Exitcodes für `adopt`: `0`, `2`, `3`, `10`.

Das JSON-Envelope enthält `stack_id`, optional `journal` und `actions[]` mit
`action`, `kind`, `name`, `breaking` und `reason`. Bei Stacks
mit `spec.hosts` nennt `cluster` den Namen dieses Macs (`host`), die VMs auf
anderen Macs (`remote_vms`: VM → Mac) und `warnings`. Ein unveränderter Plan bzw.
ein wiederholtes erfolgreiches `apply` liefert `actions=[]`, Exit `0`.
Bei `plan`/`diff` ist `journal` das unvollständige Journal (`id`, `generation`,
`step`, `status`, `error`, `mode`, `purge`, `updated_at`, `resumable`) oder `null`.
Bei `mode: down` und `purge: true` setzt Resume das endgültige Löschen der VMs
und ihrer Platten fort. Bei unbekanntem `purge` vorab den ursprünglichen Auftrag prüfen.
`resumable` setzt den ursprünglichen Desired-Hash voraus. Für Purge muss
außerdem der geprüfte Plan im Journal stehen. Human-Output nennt den nächsten Schritt.

#### Löschvorschau

```bash
vzctl down -C ./shop --purge --dry-run --format json
# Erst nach Prüfung die plan_id aus genau dieser Antwort übergeben.
vzctl down -C ./shop --purge --plan-id <plan_id>
```

Die Vorschau liest YAML, Inventar, Bundles, Hilfsprozesse, Netze und
Portweiterleitungen. Sie schreibt keine Dateien, repariert keine Links,
registriert keinen Stack und
öffnet weder Lease noch Journal. Sie startet und stoppt keine VM.
Das [JSON-Beispiel](../../crates/vzctl/tests/golden/down-purge.json) zeigt
`dry_run: true`, `summary.changed: false`, `stack_id`, `config_revision` und
`plan_id`. Beide Revisionen sind 64 kleine Hex-Zeichen. Die Plan-ID ist
undurchsichtig und gilt nur für die geprüfte Auswahl auf diesem Mac.

Jede Zeile in `actions[]` nennt `kind`, `name`, `owner`, `reason`, `breaking`
und `action` (`delete`, `keep` oder `unresolved`). Je nach Ressource kommen
`vm_id`, `instance_id`, `path`, `host`, `state` oder `cidr` hinzu. Bei Platten
steht `external`, bei Basisimages `read_only: true`. Host-Volumes, Basisimages,
nach einem Hostwechsel zurückbehaltene VMs und Platten auf bekannten,
getrennten Datenträgern bleiben erhalten. Unklare Besitzer, widersprüchliche
Pfade, fremde Netz- oder Portzuordnungen an ausgewählten VMs und fehlende
Platten auf erreichbaren Datenträgern blockieren alle Löschungen.
Eine vollständige Vorschau hat auch dann Exit `0` und meldet
`executable: false`. Eine Freigabe erfordert `executable: true`.

Die Ausführung prüft Konfigurationsdatei, Inventar, Instanz- und
Dateiidentitäten sowie Laufzeit erneut, auch unter den Schreibsperren.
Eine abweichende Plan-ID oder ungeklärte Ressource liefert Exit `3` vor
dem ersten Eingriff. Neue Vorschau einholen und erneut bestätigen.
Ohne `--plan-id` prüft `down --purge` den aktuellen Stand im selben Aufruf.
Die Flags `--dry-run` und `--plan-id` schließen einander aus und erfordern
`down --purge` (sonst Exit `2`). Resume darf nur verbliebene, bereits
bestätigte Ziele löschen. Ein älteres Journal ohne Plan oder ein geändertes
Ziel liefert Exit `5`. Dann das Journal prüfen und gegebenenfalls abbrechen.

#### Weitere Plan- und Journalfelder

Plan-/Diff-Kategorien umfassen auch `port`, `volume`, `certs`, `ingress`, `oidc`,
`resilience`, `observability` und `input` (Fingerprint einer referenzierten Datei).
`input` speichert keine Dateiinhalte. Der Resume-Hash deckt das ganze normalisierte
YAML-Dokument und bekannte Eingabedateien ab. Ein unabhängiger Heartbeat erhält die
300s-Lease während langer Schritte; Erneuerungsverlust liefert Exit `6` spätestens
an der nächsten Step-Grenze. Details und Snapshot-Grenzen: [ADR 0003](../adr/0003-apply-state.md).

Jeder Reconciler-Step hat eine Deadline (Default 10 min, längere Steps 20–45 min,
`ensure_images` 120 min). `VZCTL_STEP_TIMEOUT=<sekunden>` überschreibt alle Steps,
`VZCTL_STEP_TIMEOUT_<STEP>` (z. B. `VZCTL_STEP_TIMEOUT_ENSURE_IMAGES`) einen einzelnen;
`0` schaltet die Deadline ab. Bei Ablauf wird der Step-Prozess beendet (SIGTERM,
dann SIGKILL), der Step bleibt `failed`/resumierbar (Exit `24`), und der Heartbeat
erneuert die Lease nicht über Deadline + 60 s hinaus. Ein Journal-Step, den die
aktuelle Version nicht kennt, wird bei `--resume` mit Exit `5` abgelehnt
(`--abort` verwenden).

Ein incomplete Journal blockiert neue Operationen mit Exit `5`. Die Meldung
beginnt stabil mit `incomplete journal <id> at <step>`, nennt Status und Fehler
und ob Resume möglich ist (Config unverändert) oder nur `--abort`.
`apply --resume` setzt dasselbe Journal beim gespeicherten Step und mit unveränderter
Desired-Generation fort. Wurde das Journal seit dem Einlesen abgeschlossen, abgebrochen
oder ersetzt, endet der Versuch mit Exit `5`. Das gilt auch bei identischem Desired-Hash.
Mit `--journal-id <id>` bei `--resume` oder `--abort` gilt diese Prüfung schon ab
der Auswahl des Journals in `plan` oder `diff`. Ein inzwischen ausgetauschtes
Journal bleibt unberührt. Für `--resume` und für einen Abbruch mit ID muss
der Supervisor die Journal-ID prüfen können. Fehlt diese Unterstützung,
bricht die CLI mit Exit `10` ab. Den Supervisor gemeinsam mit der CLI aktualisieren.
`apply --abort` markiert die Operation als abgebrochen und gibt nur die
Lease frei. `--reason <text>` (nur mit `--abort`) speichert den Grund als
`error` des Journals. Eine aktive Lease eines anderen Holders liefert Exit `6`. Fehler
innerhalb eines Reconciler-Steps bleiben als `failed` resumierbar und liefern
Exit `24`, soweit das aufgerufene Primitive keinen spezifischeren v1-Exitcode
liefert.

Bei Human-Ausgabe verwenden `up` und `apply` auf einem interaktiven Terminal
standardmäßig das Live-Dashboard; `down` bleibt standardmäßig `plain`.
`--progress ui|plain|off` überschreibt die Auswahl. Ohne TTY fällt `ui` mit
Diagnostic auf `plain` zurück. Plain-Zeilen auf stderr enthalten Uhrzeit,
Gesamtprozent, Jobhierarchie und Dauer. JSON-stdout bleibt davon unberührt;
ohne explizites `--progress` ist Progress bei `--format json` aus.

Der Fortschritt zählt feste Arbeitsanteile abgeschlossener bzw. messbarer
Unterjobs und ist monoton; für nicht messbare laufende Jobs wird kein
Zeitfortschritt erfunden. Im Dashboard wählen `↑`/`↓` Jobs, `Enter` klappt
Unterjobs auf und `L` zeigt das begrenzte Joblog. Das erste `Ctrl-C` wechselt
zum Plain-Follow; ein weiteres beendet den Prozess mit resumierbarem Journal.

Nach `await_agents` wartet `await_cloud_init` bei neu erstellten oder ersetzten
VMs parallel auf Cloud-init. Exit `1`, Exit `2`, `disabled`, fehlendes
`cloud-init` und Timeout (180 s, mit Docker-Rolle oder Grafik 600 s) liefern Exit `24`. Angezeigt werden
nur strukturierte Stufen und eine sichere Inhaltszusammenfassung.
Ein Helper mit `state=failed` beendet `await_agents` sofort; dessen
`last_error` wird auf eine Zeile und 160 Zeichen begrenzt sowie um mögliche
Secrets bereinigt ausgegeben.

### `vzctl stack fork`

Für einen Feature-Branch eine zweite Konfiguration anlegen. Das
[YAML-Beispiel](../../examples/stack-fork/hypernetwork.config.yaml) braucht
keine zusätzlichen Dateien. Alle drei Befehle im selben Verzeichnis ausführen.

```bash
vzctl stack fork -C ./examples/stack-fork --name feature-x --output ../feature-x --dry-run
vzctl stack fork -C ./examples/stack-fork --name feature-x --output ../feature-x
vzctl validate -C ../feature-x
```

`-C` oder `--config` wählt ein Verzeichnis oder eine YAML-Datei (Standard
`.`). `--output` ist ein Verzeichnis relativ zum Arbeitsverzeichnis oder ein
absoluter Pfad. `--name` muss ein freies, kleingeschriebenes DNS-Label sein.
`default` bleibt reserviert. Der Name wird zu `metadata.name`, `spec.project`
und zum ersten Teil von `<name>.vz.test`. VM- und Netzschlüssel bleiben
erhalten. Damit zeigen auch Routen, Policies und `dependsOn` auf die VMs und
Netze des neuen Projekts.

`--dry-run` liest nur. `--format json` liefert `command: stack.fork` mit
`dry_run`, `path`, `project`, `domain`, `registry_checked`, `notes` und
`changes`. Jede Änderung nennt `path`, `from` und `to` als Text. Die Vorschau
reserviert keine Ressourcen. Vor der Anlage prüft die CLI den Plan erneut.
Bei geänderten Zuteilungen, unklaren Verweisen oder einer vorhandenen
Zielkonfiguration bricht sie ab (Exit 3). Es gibt kein `--force`.

**Belegung auf diesem Mac.** Die CLI prüft die Quelle, direkte Nachbarordner
von Quelle und Ziel mit Stack-YAML, lokale Projektverzeichnisse, IPv4-Routen
und sichtbare TCP-Listener. Sie liest über den Supervisor registrierte
Verzeichnisse samt YAML sowie Netz-, Port- und VM-Inventar. Die Projekt-ID
kommt aus der YAML, auch wenn der Anzeigename in der Registry abweicht.
Ein frisches State-Verzeichnis ohne Registry erlaubt die lokale Prüfung
(`registry_checked: false`). Eine vorhandene, unerreichbare Registry oder
eine fehlgeschlagene Inventarabfrage führt zu Exit 10.

- Die neuen Netze einschließlich Docker, Pod- und Service-CIDRs liegen in
  privaten IPv4-Bereichen. Präfixlänge und Gast-Offsets bleiben erhalten.
  Überlappungen in der Quelle müssen vor dem Fork aufgelöst werden.
- Host-Forwards, Ingress samt Caddy-Ports und OIDC erhalten freie Ports.
  Gast- und Containerports sowie der gemeinsame DNS-Listener bleiben gleich.
  Der Fork schaltet kurze Ingress-Aliase wie `web.localhost` ab. Probes,
  Dienstverweise, OIDC-Issuer und Weiterleitungen folgen den neuen Adressen.
- Lokale Git-Quellen, Cloud-init, Compose, Build-Kontexte und Manifeste
  müssen im Ziel-Checkout unter ihren relativen Pfaden bereitliegen.
  Externe Volumes brauchen weiterhin die Host-Freigabe. Gemeinsame
  Schreibmounts sind gesperrt. Mit `--volume data=./own-data` bei Vorschau
  und Anlage wählst du ein eigenes, vorhandenes Verzeichnis unter dem Ziel.
  Die Option lässt sich für mehrere Volumes wiederholen.
- Geheimdateien im Checkout müssen separat bereitgestellt werden. Beim
  OIDC-Uplink bleibt `clientSecretFile: host` ein Verweis. Relative Namen
  beziehen sich auf das **neue** Projekt im Host-State. Dessen Secret vor
  dem ersten Apply gesondert bereitstellen. Quell-Hooks, Container-`env`,
  `command`, Build-Argumente und freie OIDC-Claims außer `role` können
  Geheimnisse enthalten und werden mit Feldpfad abgewiesen.

Geschrieben wird nur die frisch validierte `hypernetwork.config.yaml` mit
der üblichen lokalen Schreibsperre. Kommentare, Git-Repos, Lockfiles der
Quelle, Secrets, VM-Platten und Laufzeitdaten werden nicht kopiert. Ein
Fork führt weder Registrierung noch Apply aus und startet keine VM.

Ein vorhandenes [`hypernetwork.lock.json`](stack-lock-v1.md) bleibt im
Quellprojekt unverändert. Auch eine bereits im Ziel vorhandene Lockdatei
bleibt erhalten. Prüfe sie mit `vzctl stack lock --check -C ../feature-x`.
Fehlt sie oder soll der neue Branch festgeschrieben werden, erzeuge sie
nach Prüfung der Eingaben mit `vzctl stack lock -C ../feature-x`.

### `vzctl stack init|vm|net|volume|mount|container|compose`

```bash
vzctl stack init [DIR] --name <project> [--cidr CIDR] [--force] [--no-register] [-C path] [--format human|json]
vzctl stack vm add <name> [-C path] [--from image-key|pull-alias] [--network net] [--ip addr] [--disk SIZE]
  [--cpus N] [--memory size] [--graphics] [--role router|docker] [--cloud-init path] [--host mac] [--format human|json]
vzctl stack vm remove <name> [-C path] [--format human|json]
vzctl stack net add <name> --cidr CIDR [-C path] [--mode shared] [--backend vmnet|docker]
  [--nat-egress|--no-nat-egress] [--format human|json]
vzctl stack net remove <name> [-C path] [--format human|json]
vzctl stack volume add <name> <path> [-C path] [--format human|json]
vzctl stack volume remove <name> [-C path] [--format human|json]
vzctl stack mount add <vm> --source <volume> --target <path> [--read-only] [-C path] [--format human|json]
vzctl stack mount remove <vm> --target <path> [-C path] [--format human|json]
vzctl stack container add <vm> <name> (--image IMG | --build CTX [--dockerfile F] [--build-arg K=V]… [--target T])
  [-p SPEC]… [-e K=V]… [-v SPEC]… [--restart POLICY] [-C path] [--format human|json]
vzctl stack container remove <vm> <name> [-C path] [--format human|json]
vzctl stack compose add <vm> <file> [--profile P]… [--env-file F]… [--build missing|always|never]
  [-C path] [--format human|json]
vzctl stack compose remove <vm> <file> [-C path] [--format human|json]
```

`stack init` schreibt nur `hypernetwork.config.yaml` (UI-Scaffold-Parität, kein
`diagram.json`). `-C` / `--config` und das optionale `DIR`-Argument verweisen
auf ein Stack-Verzeichnis; Default ist das aktuelle Verzeichnis. Vor dem
Schreiben wird die volle `hypernetwork/v1`-Validierung ausgeführt; bei Fehler
bleibt die Datei unverändert. Ohne `--force` überschreibt `stack init` auch bei
parallelen Aufrufen keine vorhandene Datei und keinen symbolischen Link.
Genau ein Aufruf kann eine neue Config unter demselben Pfad anlegen.

`stack init`, `up`, `apply` und `down` ohne `--purge` melden das Verzeichnis beim
Supervisor an, damit der Stack in App, REST und MCP erscheint. Ist der Supervisor
nicht erreichbar, läuft `stack init` ohne Fehler weiter. `stack init --no-register`
legt die Datei ohne Kontakt zum Supervisor an. `plan`, `diff` und `status`
registrieren nichts.

Mutationen laden die Config, ändern sie in-memory und schreiben atomisch nur bei
validem Ergebnis. Geschrieben wird nur die Differenz: unveränderte Abschnitte,
Kommentare, Flow-Stil und unbekannte bzw. neuere Felder bleiben erhalten.
Load → Mutate → Write läuft unter `flock` auf `.hypernetwork.config.yaml.lock`
im Stack-Verzeichnis (Timeout 10 s); geschrieben wird über eine eindeutige
Temp-Datei mit fsync auf Datei und Verzeichnis. Die Lock-Datei gehört nicht ins
Repo (`.gitignore`-Eintrag `.hypernetwork.config.yaml.lock`). `stack vm add` vergibt
ohne `--ip` die nächste freie Gast-IP ab Netzadresse + 10 bis vor die beiden
Mac-Adressen (Docker-Backend + 2). `--disk` erwartet ganze GiB oder TiB mit
Einheit, etwa `4Gi` oder `1TiB`. `--memory` muss mindestens 256 MiB betragen.
Volume-Pfade müssen existierende Verzeichnisse sein (relativ zur Config oder
absolut).

`stack container|compose` ändern `vms.<vm>.containers` bzw.
`vms.<vm>.composeFiles` einer VM mit `roles: [docker]`. `container add` braucht
genau eine Quelle (`--image` oder `--build`); `--dockerfile`, `--target` und
`--build-arg` nur mit `--build`. Build-Kontext, Dockerfile, Compose- und
Env-Dateien müssen existieren (relativ zur Config). `compose add` schreibt die
Kurzform (nur Pfad), solange keine Option gesetzt ist, sonst die Langform
(`file`, `profiles`, `envFiles`, `build`); dieselbe Datei zweimal ist ein
Fehler. Container und Compose-Projekte laufen erst mit `vzctl apply` an bzw.
werden dort entfernt.

JSON-Payloads: `stack.init` → `path`, `name`, `project`; `stack.vm.add` →
`path`, `vm`, `ip`; Remove-Commands → `path` plus entfernter Key (`vm`,
`network`, `volume`); Mount-Commands → `path`, `vm`, `source`, `target`,
optional `readOnly`; `stack.container.add` → `path`, `vm`, `container`, `spec`;
`stack.container.remove` → `path`, `vm`, `container`; `stack.compose.add` →
`path`, `vm`, `composeFile` (String oder Objekt); `stack.compose.remove` →
`path`, `vm`, `composeFile`. Exitcodes: `0`, `2`, `3`.

### `vzctl stack status|watch`

```bash
vzctl stack status [-C dir] [--format human|json] [--verbose]
vzctl stack watch [-C dir] [--filter glob] [--interval sec]
vzctl status -C dir
```

`stack.status` liefert die kanonische Stack-ID als
`stack.stack_id` (`spec.project:metadata.name`). Die ID des einzelnen
Vorgangs steht separat in `journal.id` von `plan` und `diff`.
Der Bericht aggregiert VM-Laufzustand, Agent health/stats, Guest-DNS-Probe
gegen Peer-FQDNs (`{vm}.{net}.{project}.vz.test:22`) und deklarative
`spec.observability.probes`. JSON-Envelope `apiVersion: vzctl.dev/v1` mit
`warnings[]` (stabile Codes: `DNS_GUEST_PROBE_FAIL`, `DNS_HOST_PROBE_FAIL`,
`TCP_PROBE_FAIL`, `HTTP_PROBE_FAIL`,
`AGENT_DEGRADED`, `AGENT_EXEC_TIMEOUT`, `VM_NOT_RUNNING`, `AGENT_NOT_READY`,
`ROUTE_STATUS_AMBIGUOUS`, `INGRESS_UNREACHABLE`, `MOUNT_MISSING`,
`VOLUME_UNAVAILABLE`) und
`summary.health` `ok`|`degraded`|`critical`. Exit `0`/`1`/`2`. Ziel < 10s.

Ein sauber gestoppter Helper (einschließlich nach normalem Stop aus `vm.list`
entfernter Einträge) ist kein Gesundheitsfehler. Agent-, Router-, Peer- und
explizit auf diese VM zielende Probe-/Ingress-Prüfungen melden
`status: skipped`, `reason: vm_stopped`; aktive VMs desselben Stacks werden
weiter geprüft. `failed`, unbekannte Zustände und nicht erreichbare Agents
laufender VMs bleiben Fehler. Fehlende, mehrdeutige oder ungültige
`vm.list`-Antworten brechen die Erhebung ab, statt einen Stop zu behaupten.
`summary.stopped_vms` zählt normale Stops; `summary.checks: skipped` bedeutet,
dass alle VMs gestoppt sind und auch keine unabhängige Host-Prüfung aussteht.
Die UI stellt diesen Fall neutral als „Gestoppt · nicht geprüft“ dar.
Host-OIDC, aktive Ingress-Ziele und unabhängige deklarierte Host-Probes bleiben
prüfpflichtig; ihre Fehler werden nicht durch einen VM-Stop verdeckt.
Netzwerk-Egress-Diagnosen bleiben auf `spec.networks` mit aktiven Mitgliedern
beschränkt; das globale Runtime-Default-Netz wird dadurch nicht neu bewertet.


`stack.watch` korreliert periodische Status-Ticks mit `events.subscribe` und
schreibt NDJSON auf stdout. `--filter` ist eine Komma-Liste von Globs
(`vm.*`, `probe.*`, `stack.status`). Ctrl-C beendet mit Exit `0`.

### `vzctl stack wait`

```bash
vzctl stack wait [-C dir|config] (--probe NAME | --claim NAME)... [--timeout SEKUNDEN] [--format human|json]
```

`wait` liest die validierte Konfiguration beim Start wie `stack status` in der
lokalen Sicht dieses Mac. Mindestens eine Auswahl ist Pflicht. `--probe`
bezeichnet einen Namen aus `spec.observability.probes`, `--claim` einen Schlüssel
aus `spec.serviceClaims`. Beide Optionen sind wiederholbar. Dieselbe Auswahl
zählt einmal, in der Reihenfolge des ersten Auftretens. Automatische Peer-Probes
und erst in Kubernetes entdeckte Claims sind keine auswählbaren YAML-Ziele.

Die erste Prüfung beginnt sofort. Nach einer erfolglosen Runde wartet die CLI
höchstens 500 ms. **Alle ausgewählten Ziele müssen in derselben Runde bereit
sein.** Die monotone Gesamtfrist umfasst Validierung, Inventar, Einzelabfragen
und Pausen. `--timeout` akzeptiert positive ganze Sekunden, Standard 120.
Ein nach Fristablauf eintreffendes Ergebnis zählt nicht. Strg-C bricht auch
eine laufende Abfrage ab.

- Jede Runde liest `vm.list`. Für abhängige VMs muss der Zustand `running`
  feststehen. Eine gestoppte oder im gültigen Inventar fehlende VM ergibt
  `Skipped` mit `vm_stopped`. Andere Zustände wie `failed` oder unbekannte
  Werte ergeben `Unknown` mit `vm_not_running`. Unabhängige Host-Probes
  bleiben prüfbar.
- Die Probe verwendet die Prüfungen von `stack status`. Eine HTTP-Probe kann
  sich etwa von 503 auf 204 erholen. Eine fehlgeschlagene DNS-Prüfung bei
  funktionierender direkter IP genügt für eine TCP-Probe nicht.
- Für einen Claim liest die CLI den letzten lokalen Controller-Status und
  vergleicht den Sollzustand wie `controller status`. Erforderlich sind
  `state=Ready` und die eindeutige Bedingung `Ready=True`. Auch Provider-,
  Backend- und Empfänger-VMs müssen laufen. Die CLI startet keine VMs,
  registriert keinen Stack und löst keinen Abgleich aus.

`--format json` schreibt genau ein v1-Dokument mit `command=stack.wait`.
Nach erfolgreichem Parsen enthalten `summary.elapsed_ms` die Gesamtdauer und
`summary.timeout_seconds` die Frist. `targets[]` liefert je Auswahl `kind`
(`probe` oder `claim`), `name`, `state`, `reason` und `elapsed_ms` seit
Aufruf bis zur letzten Beobachtung. Bei einer blockierenden VM kommen `vm` und
`vm_state` hinzu. Bei einer unvollständigen Runde markiert
`checked_in_last_round=false` ältere oder noch fehlende Ergebnisse. Ohne
abgeschlossene Beobachtung gilt `Unknown` mit der Ursache und der bisherigen
Gesamtdauer. Freie Fehlermeldungen der Provider und Bindings fehlen im Bericht.

Erfolg liefert `ok/0`. Fehler liefern `fail` und den passenden Exitcode.

| Code | Ergebnis |
|---|---|
| `2` | Unbekannte Option, fehlender Wert oder ungültiges Format |
| `3` | Fehlende oder unbekannte Auswahl, ungültige Konfiguration oder Frist |
| `10` | Supervisor nicht erreichbar oder Inventar unbrauchbar |
| `24` | Signalbehandlung oder Abfrage konnte nicht eingerichtet werden |
| `124` | Gesamtfrist erreicht, auch während einer einzelnen Abfrage |
| `130` | Mit Strg-C abgebrochen |

### `vzctl stack lock`

```bash
vzctl stack lock [-C <directory|config>] [--check] [--format human|json]
vzctl plan --locked -C ./lab
vzctl apply --locked -C ./lab
```

`stack lock` schreibt [hypernetwork.lock.json](stack-lock-v1.md) atomar
neben die validierte YAML. `--check` prüft die vollständige Auflösung ohne
Schreibzugriff und ohne Supervisor. Das JSON-Envelope hat `command=stack.lock`,
`file`, `change=written|unchanged|verified` und das Dokument in `lock`.
Ungültige Optionen liefern Exit `2`. Fehlende, nicht auflösbare oder
abweichende Eingaben sowie ein unbekanntes Dateiformat liefern Exit `3`.
`summary.message` nennt die betroffenen Schlüssel unter `sources` und `images`.

`plan --locked` und `apply --locked` prüfen vor dem ersten Supervisor-Aufruf.
`--force` umgeht die Prüfung nicht. Nur ein mit `--locked` begonnener Lauf
kann mit `apply --locked --resume` fortgesetzt werden. Sein Journal trägt
in der Planausgabe zusätzlich `locked: true`. `--abort` bleibt ohne Lock
verfügbar und lässt sich nicht mit `--locked` kombinieren. Aufrufe ohne
`--locked` lesen die Datei nicht.

### `vzctl stack sources`

```bash
vzctl stack sources status|fetch|pull [name…] [-C path] [--format human|json]
vzctl stack sources update [name…] [--confirm] [--trusted-hooks HASH] [-C path] [--format human|json]
vzctl stack sources branches|reset <name> [-C path] [--format human|json]
vzctl stack sources switch <name> (--branch <ref> | --return) [-C path] [--format human|json]
```

Git-Sources aus `spec.sources` (siehe [hypernetwork-v1.md](hypernetwork-v1.md)).
`status` liest nur lokale Refs, `fetch` holt den Remote (managed Klone werden
dabei angelegt), `pull` macht nur `merge --ff-only`. Git läuft nie interaktiv
(`GIT_TERMINAL_PROMPT=0`, `GCM_INTERACTIVE=never`, SSH `BatchMode=yes`) und mit Timeout.
Auth kommt aus dem ssh-agent des LaunchAgents (`SSH_AUTH_SOCK` von launchd)
oder dem Keychain-Credential-Helper.

`sources[]` je Source: `name`, `kind` (`path`|`url`), `dir`, `tracking`
(`auto` oder Branch), `branch`, `head`, `upstream`, `ahead`, `behind`, `dirty`
(nur getrackte Dateien), `commits[]` (neue Upstream-Commits, max. 20: `sha`,
`subject`, `author`, `date`), `error?` und `state`:
`up_to_date|update_available|dirty|diverged|detached|wrong_branch|no_upstream|missing|error`.
`status`/`fetch` liefern zusätzlich `hooks` (deklarierte Hooks je Source) und
`hooks_hash` (SHA-256 über alle Hooks, `null` ohne Hooks) und `poll_seconds`
(kürzestes `poll` aller Sources, `null` = kein Polling).
`pull` liefert `pulled[]` mit `result` `pulled|skipped|failed`.

`branches`, `reset` und `switch` gelten für `path`-Sources am Wurzelverzeichnis
eines Git-Worktrees. `branches`
liefert lokal bekannte Branches als `branches[]` mit vollständigem `ref`
(`refs/heads/…` oder `refs/remotes/…`) und lesbarem `name`. `reset` stellt
Index und getrackte Dateien aus dem aktuellen `HEAD` wieder her. Die aktive
Stack-YAML, Commits und ungetrackte Dateien bleiben erhalten.

`switch --branch` nimmt einen vollständigen Branch-Ref und öffnet dessen
Commit mit detached `HEAD`. Ausgangspunkt ist ein lokaler Branch oder ein
bereits temporärer Checkout. Der Worktree muss sauber sein und die aktive
Stack-YAML erhalten bleiben. `switch --return` stellt den ursprünglichen
Branch wieder her. Der temporäre Checkout meldet `temporary_branch` und
`return_branch` im Status und pausiert `sources update` bis zur Rückkehr.

`update` = fetch → pull → Gate → Guest-Utils-Preflight → `preApply` → Journal-Recovery → `apply` →
`postApply`. Ohne `--confirm` wird nur angewendet, was gerade gepullt wurde,
und nur wenn der Plan keine `breaking`-Actions hat und `hooks_hash` gleich
`--trusted-hooks` ist. Vor dem ersten Hook prüft der Preflight die Agent-Version
und das Staging im State-Verzeichnis. Die Recovery liest nach `preApply` das Journal aus
`plan` und bindet die gewählte ID über `--journal-id`. Gleicher Desired-Hash → `apply --resume`; geänderte Config →
`apply --abort --reason "superseded: …"`, dann `apply`; ein offenes `down`
bleibt unangetastet und das Update scheitert mit Hinweis. Netze, VMs und CA
werden dabei nicht neu erzeugt. `result`:
`up_to_date|blocked|awaiting_confirmation|applied` (+ `reason`, `recovery`,
`breaking[]`, `hooks_hash`, `hooks_trusted`, `pulled[]`, `sources[]`).
`recovery` beschreibt, was mit einem Journal geschah. Ein `apply`-Fehler
beginnt mit `vzctl apply failed:`. Scheitert ein `postApply` nach erfolgreichem
Resume, beginnt die Fehlermeldung mit `vzctl apply --resume completed journal <id>.`
und nennt den fehlgeschlagenen Hook.
`--confirm` wendet auch ohne neue Commits an (`apply --force`) und führt die
aktuellen Hooks aus. Fehler (Pull, Hook, Apply) → Exit `24` mit
`summary.message`. Exitcodes: `0`, `2`, `3`, `24`.

### `vzctl validate`

```bash
vzctl validate [-C <directory|config>] [--format human|json]
vzctl validate --schema
```

`validate` prüft `hypernetwork/v1` zuerst gegen das aus den Serde-Typen
erzeugte JSON Schema und danach auf referentielle Integrität. Fehler stehen als
`errors[]` mit `kind`, `path` (JSONPath) und `message` im Envelope. Erfolg
liefert Exit `0`, Config-/Schema-/Referenzfehler Exit `3`, Usage Exit `2`.
`--schema` exportiert das Draft-7-Schema als reines JSON-Dokument nach stdout.
Details: [hypernetwork/v1](hypernetwork-v1.md).

### `vzctl image list --format json`

Payloads: `images` (lokaler Cache) und `catalog` (alle Pull-Aliase);
kanonischer Command ist `image.list`. `summary` enthält `count` und
`images_dir`. Jede Cache-Zeile meldet Alias/Kanonik, Distribution/Release,
aufgelösten Raw-Pfad, SHA256 sowie `baked`/`sealed` (und optional
`agent_version`) und `tags[]` (pro Artifact-Pin). Leerer Cache liefert Exit `0` mit `images=[]`. Usage `2`,
Store-Fehler `15`. Details: [Image Pull Contract v1](../images/pull-contract-v1.md).

### `vzctl image pull <alias> [--signature auto|require|off] [--expect-digest sha256:<hex>] --format json`

Payloads: `image` und `source`; kanonischer Command ist `image.pull`.
`summary.change` ist `pulled` oder beim idempotenten Re-Pull `unchanged`.
`image` enthält Alias/Kanonik, Release, `architecture=arm64`, den
aufgelösten Raw-Pfad, SHA256, Manifest und den Seal-State. Ein frischer Pull
liefert `sealed=false`; ein unveränderter Re-Pull darf nach separatem Seal
`sealed=true` liefern. `source` enthält URL, Eingabeformat und verifizierten
Upstream-Digest.

Erfolg liefert Exit `0`, Usage `2`, unbekannte Aliase `3`, fehlende lokale
Konvertierungswerkzeuge `12`, Store-/Normalisierungsfehler `15`,
Netzwerk-/Metadatenfehler `21`, Checksumfehler `22` und unsupported Arch `23`.
Details: [Image Pull Contract v1](../images/pull-contract-v1.md).

### `vzctl image bake <alias> --tag <tag> --format json`

Payload: `image`; kanonischer Command ist `image.bake`.
`summary.change` ist `baked` oder `unchanged`. Bake schreibt
`baked/<canonical>@<tag>.raw` und setzt `tags.<tag>.baked_image` im
Alias-Manifest; das Pull-Objekt bleibt unverändert. Details:
[Image Bake Contract v1](../images/bake-contract-v1.md).

### `vzctl image seal <name|path> --tag <tag> --format json`

Payload: `image`, `cleanup` und `preserved`; kanonischer Command ist
`image.seal`. Erfolg und idempotentes „already sealed“ liefern Exit `0`.
Usage liefert `2`, ungültiger bzw. nicht auflösbarer Input `3`, fehlendes
Customize-Backend (lokal oder Builder-Appliance) `12` und die
commandspezifischen Fehler `13`–`15`.
Details stehen im [Image Seal Contract v1](../images/seal-contract-v1.md).

### `vzctl vm create <id> --from <image> --disk <GiB> [--cpus N] [--memory <SIZE>] [--graphics] [--network <name>] [--project P] [--root-password-file <path>|--root-password-stdin] --format json`

`--disk` legt die nutzbare Root-Kapazität fest. vzctl erstellt auf APFS einen
isolierten Linked Clone, dessen unveränderte Blöcke mit dem sealed Base geteilt
bleiben, und erweitert Partition sowie Root-Dateisystem beim ersten Boot.
`--from` akzeptiert ein sealed Image (Pfad oder Alias mit sealed Tag) oder
einen gepullten, clone-safe Alias bzw. dessen Pull-Objekt. `image.source` ist
`sealed` (mit `marker`) oder `upstream` (mit `alias`, `sha256`,
`marker: null`); `vm.json` speichert dasselbe Objekt unter `base`. Bei
`upstream` liegt das Agent-Payload als Dateien unter `vzctl/` auf
`cidata.iso` und installiert sich beim ersten Boot. Ein gepullter, nicht
clone-safe Alias endet mit Exit `15` und Hinweis auf `image bake`/`image seal`.
`--data-disk` bleibt als veralteter CLI-Alias für `--disk` akzeptiert.

Payloads: `vm`, `network`, `image`, `disks`, `identity`, `cloud_init` und `warnings`;
kanonischer Command ist `vm.create`. Pro Bundle entstehen eine neue
cloud-init `instance-id`, eine local-admin MAC (`02:…`), Hostname/FQDN,
`cidata.iso` und ein privater Agent-Token. `vm.resources` enthält `cpus` und
`memory_mib` (Defaults `2` / `1024`); `--cpus` und `--memory` (mindestens
256 MiB; bare MiB oder `512M`/`2G`/`2Gi`) überschreiben sie und landen in
`vm.json`. Bei kleinen bare Werten nennt die Diagnose explizit die MiB-Semantik
und eine passende GiB-Schreibweise.
`--graphics` setzt `vm.resources.graphics` auf `true`. Fehlt das Feld, startet
der Helper ohne Grafik. Das Flag installiert keine Gastpakete.
`cloud_init.summary` enthält additiv Datasource, Rollen, Paketnamen,
Zieldateipfade sowie die Anzahl von Kommandos und Benutzern. Datei-Inhalte,
Kommandotexte, Passwörter und Token-Werte werden nie aufgenommen.

VM-IDs sind entweder flach (`web`, 1–63 Zeichen) oder namespaced
(`{project}/{vm}`, Gesamtlänge ≤127, genau ein `/`). Mit `--project P` und
flacher ID wird die Runtime-ID zu `P/<id>` (bereits passendes `P/<id>` bleibt;
anderes Prefix ist ungültig). Ohne `--project` bleibt die ID unverändert.
Stack-Apply (`plan|up|apply`) speichert Config-Keys kurz (`spec.vms.web`),
nutzt aber Runtime-IDs `{project}/{vm}` für Bundle, RPC und Attachments.
DNS-Labels nutzen den Basename (`web` aus `edge-dmz/web`); Zone weiter über
`project`. Bestehende flache Stack-VMs brauchen Recreate (`down`/`delete` +
`apply` bzw. `--force`). Mit
`--root-password-file <path>` (`-` = stdin) oder `--root-password-stdin` setzt
cloud-init `disable_root: false` und `chpasswd` für `root` mit `type: hash`
(SHA-512-crypt `$6$`, kein Klartext in der NoCloud-ISO); eine abschließende
Newline wird entfernt, mehrzeilige Passwörter sind ungültig. `ssh_pwauth` wird
**nicht** implizit gesetzt (F64) — SSH-Passwort-Login nur per eigenem
`--cloud-init`-Snippet mit `ssh_pwauth: true`. `--root-password <secret>` bleibt
kompatibel, ist aber deprecated (Warnung auf stderr, Passwort in argv/`ps`
sichtbar). Das Passwort erscheint nicht im JSON-Envelope. Ohne `--network` wird das
konfigurierte Default-Netz verwendet; `network` enthält Name, CIDR, IP,
Prefix, Gateway/DNS `.254` und `automatic=true`. `--network` oder ein bestehendes
explizites Attachment gewinnt. APFS liefert
`disks.root.clone=linked`. Nicht-APFS fällt mit `status=warn`, Exit `0` und
`clone=full` zurück. Usage liefert `2`, ungültige IDs/Größen/Formate/leeres
Passwort `3`, inkonsistenter Seal-State `15` und Fehler bei `clonefile`, Vollkopie,
Sparse-Image, NoCloud-Seed oder Manifest `16`. Fehlende Default-Konfiguration,
unbekannte Netze und IP-/Attachment-Konflikte liefern `17`.

Die Base wird ausschließlich read-only verwendet. `disks.root` und
`disks.data` sind die writable VZ-Attachments. Details und manueller
APFS-Space-Smoke stehen in
[`p1-linked-clone.md`](../spikes/p1-linked-clone.md).
Der Identity-Vertrag und Live-Boot-Nachweis stehen in
[`p1-identity-reset.md`](../spikes/p1-identity-reset.md).

### `vzctl vm list|start|stop|restart|delete` und `vzctl ps`

```bash
vzctl vm list [--format human|json]
vzctl vm start <id> [--format human|json]
vzctl vm stop <id> [--wait true|false] [--format human|json]
vzctl vm restart <id> [--format human|json]
vzctl vm delete <id> [--instance-id <ID>] [--force] [--format human|json]
vzctl vm modify <id> [--cpus N] [--memory <SIZE>] [--graphics on|off] [--format human|json]
vzctl vm display <id> [--format human|json]
vzctl ps [--format human|json]
```

Mit `--instance-id` prüft `vm delete` die erwartete `identity.instance_id`
unter der Bundle-Sperre. Bei fehlender oder abweichender Identität bricht
die CLI vor dem Stoppen und Löschen mit Exit 3 ab. Das gilt auch mit `--force`.

Kanonische Commands sind `vm.list`, `vm.start`, `vm.stop`, `vm.restart`, `vm.delete`,
`vm.modify` und `ps`. `vm.list` und `ps` mergen lokale Bundles unter `$VZCTL_STATE_DIR/vms/*/vm.json`
mit dem Supervisor-RPC `vm.list` (Runtime-State/PID) und `net.list`
(Attachments → `ips[]` / `networks[{name,ip}]`). Fehlen Attachments, greift der
Fallback auf `vm.json` `identity.nics[].address` (außer `dhcp`). Ohne
erreichbaren Supervisor bleiben Disk-Bundles sichtbar (`state=stopped`) und das
Envelope liefert `status=warn`, Exit `0`. `storage` nennt je VM den Speicherort
und ob er erreichbar ist ([`storage-v1.md`](storage-v1.md)).

`vm.start` prüft das Bundle-Manifest und ruft `vm.start` mit `vm_id` und
`bundle` auf. Der Supervisor wartet vor dem Spawn bis zu fünf Sekunden auf
die tatsächliche Prozess-/Lockfreigabe des vorherigen Helpers und danach
bis zu fünf Sekunden auf die Lockübernahme durch genau den neuen PID.
CLI und Reconciler geben diesem Start-RPC 20 Sekunden Antwortzeit, damit
beide begrenzten Phasen samt Transportreserve innerhalb der Clientfrist liegen.
Timeout oder früher Prozessfehler liefern einen Fehler statt eines
Start-Erfolgs; fremde Locks werden weder gelöscht noch zwangsweise übernommen.
`starting` bleibt asynchron (kein Guest-Ready-Versprechen); bereits gemeldetes
`running` wird übernommen, bereits gemeldetes `failed` als Fehler ausgegeben.
`vm.stop` ruft `vm.stop` auf und wartet standardmäßig bis der
Helper nicht mehr `starting`/`running` ist (`--wait false` überspringt das
Warten). `vm.restart` ist `stop --wait` gefolgt von `start`. `vm.delete` stoppt, detacht Netz-Attachments der VM, und löscht nur
Bundles mit `managed-by=vzctl`. Primär ruft es Supervisor-`vm.purge` auf
(Helper-Bookkeeping, SQLite-`network_attachments`/`port_forwards`, DNS-Reload).
`--force` toleriert Supervisor-/Stop-/Detach-Fehler und löscht danach das
Bundle; fehlt das Bundle (Orphan nur noch in `vm.list`/DB), räumt `--force`
Runtime/DB trotzdem auf und liefert `purged_bundle: false` sowie
`purged_runtime: true` wenn `vm.purge` greift.
Ein vorhandener Ordner ohne `vm.json` ist kein verwaister Laufzeiteintrag.
Selbst mit `--force` bleiben Projektordner und unvollständige Bundles erhalten.

Usage liefert `2`, ungültige IDs oder fehlende/unmanaged Bundles `3`
(ohne `--force` bei fehlendem Bundle),
Socket-/Protokollfehler bei start/stop `10`, Bundle-Purge-Fehler `16`,
Detach-Konflikte `17` und Timeout/Lifecycle-Fehler `24`.

### `vzctl storage status|default|move`

```bash
vzctl storage status [--format human|json]
vzctl storage default <volume|internal> [--migrate] [--format human|json]
vzctl storage move <stack> --to <volume|internal|default> [--format human|json]
```

Kanonische Commands sind `storage.status`, `storage.default` und
`storage.move`. `<volume>` ist Name, Mountpoint oder UUID eines APFS-Volumes.
Payload, Dateilayout und Umzug: [`storage-v1.md`](storage-v1.md). Exitcodes:
`0`, `2`, `3`, `10`, `24`, `27`.

### `vzctl cluster init|status`

```bash
vzctl cluster init --name <name> [--force] [--format human|json]
vzctl cluster status [--format human|json]
```

Gibt diesem Mac den Namen, unter dem ihn Stacks in `spec.hosts` nennen
([Mehrere Macs](hypernetwork-v1.md#mehrere-macs-optional)). Der Name liegt in
`$VZCTL_STATE_DIR/cluster.json`. Umbenennen braucht `--force`, weil Stacks die
VMs des alten Namens danach als fremd ansehen. Kanonische Commands sind
`cluster.init` und `cluster.status` mit `summary.name` (`null` ohne Namen).
Exitcodes: `0`, `2`, `3`, `24`.

### `vzctl vm display <id> [--format human|json]`

Der Command `vm.display` öffnet oder fokussiert das native Fenster einer laufenden
Grafik-VM. Der Helper benötigt dafür keinen Gast-Agenten. Beim Schließen bleiben
VM und Sitzung erhalten. Bei Erfolg enthält das Envelope
`"display":{"opened":true,"vm_id":"linux-desktop/desk"}`. Eine gestoppte VM
oder eine VM ohne aktive Grafik liefert Exit `24`. Es gibt keinen automatischen Start.

In `vm list` und `vm inspect` beschreibt `graphics` bei laufender VM die aktive
Hardware. Das Feld `vm.resources.graphics` in Inspect beschreibt die Konfiguration
für den nächsten Start. Beide Werte können bis zum Neustart voneinander abweichen.

### `vzctl vm modify <id> [--cpus N] [--memory <SIZE>] [--graphics on|off] [--format human|json]`

Kanonischer Command ist `vm.modify`. Patcht `resources.{cpus,memory_mib,graphics}` in
`$VZCTL_STATE_DIR/vms/<id>/vm.json`. Mindestens eine der Optionen `--cpus`,
`--memory` oder `--graphics` ist Pflicht. Größenparsing entspricht `vm create` (mindestens
256 MiB; bare MiB oder `512M`/`2G`/`2Gi`). Es gibt keinen Hotplug: Änderungen greifen erst beim
nächsten Helper-Start. Läuft die VM, liefert das Envelope
`restart_required: true` und `live: false` ohne Auto-Restart. Payload enthält
`vm.resources`. Usage ohne Flags liefert `2`, ungültige IDs/Werte `3`,
fehlendes/ungültiges Manifest `16`.

### `vzctl stack logs`

```bash
vzctl stack logs [-C DIR|FILE] [--tail N] [--format human|json]
```

`stack.logs` liefert einmalig die letzten N Meldungen über alle Quellen
zusammen (Standard 200, zulässig 1 bis 1000). `-C` oder `--config` wählt
das Verzeichnis oder die YAML-Datei, ohne Angabe gilt das Arbeitsverzeichnis.
Der Befehl berücksichtigt nur lokale VMs aus der geprüften Konfiguration.
Er liest vorhandene serielle Logs auch nach einem Stop. Nur bei `running`
fragt er die konfigurierten journald-Units, veröffentlichte iwatch-Dienste
und zugehörige Container ab. Docker läuft mit `--no-start`, Projekt und
VM-Schlüssel. Container müssen laut Konfiguration und Labels von dieser VM
verwaltet werden oder zu einem ihrer deklarierten Compose-Projekte gehören.
Auch beendete Container können noch Logs liefern.

Für Container ermittelt die CLI bei jeder Abfrage die laufende Docker-VM
und deren eindeutige Management-IP. Sie verbindet sich per SSH direkt mit
dieser Adresse und liest den Docker-Socket im Gast. Der private Schlüssel
`id_ed25519` und der passende Hostschlüssel in `known_hosts` müssen im
Verzeichnis `projects/<projekt>/docker` des lokalen Zustands vorhanden sein.
Die CLI legt keine Schlüssel an und ändert weder bekannte Hosts noch die
SSH-Konfiguration oder Docker-Kontexte. Fehlt eine Voraussetzung, weicht sie
auf keine andere VM aus. Die betroffene Quelle meldet einen Fehler.

Jede Abfrage hat eine eigene Frist von 3 Sekunden. Pro Quelle werden höchstens
N Zeilen berücksichtigt. Die CLI liest höchstens das letzte MiB der seriellen
Datei und überspringt einen angeschnittenen Zeilenanfang. Sie begrenzt
RPC-Antworten und jeden Docker-Ausgabestrom auf je 1 MiB. Es gelten zusätzlich
die Grenzen der Gast-API. Zeilen mit erkennbaren Zugangsdaten und private
Schlüsselblöcke ersetzt sie vor der Zusammenführung durch `[redacted]`.
Text wird nach der Prüfung bei 4096 Byte UTF-8-sicher gekürzt. Diese Filter
können nicht alle vertraulichen Inhalte erkennen.

Das v1-Envelope enthält `stack.project` aus `spec.project` und `stack.name` aus
`metadata.name`. `summary` nennt `tail`, die ausgegebenen `lines`, davon
`redacted`, und die Zahl der Fehlschläge `failed_sources`.

- `lines[]` enthält `vm_id` als `projekt/vm`, `source` (`serial`, `journald`,
  `iwatch` oder `container`), gegebenenfalls `service` oder `container`, dazu
  `timestamp`, `time_status` und `text`. Zeitstempel bleiben im Original.
  RFC 3339 wird mit Zeitzone und Sekundenbruchteilen ausgewertet. Fehlende
  Zeiten (`null`, `missing`) und nicht lesbare Gastzeiten (`invalid`) stehen
  vor datierten Zeilen. Dann folgt die Zeit aufsteigend. Bei Gleichstand
  entscheiden VM-ID, Quellenart, Name und die Reihenfolge innerhalb der Quelle.
  Ohne lesbare Zeit kann eine Meldung deshalb aus dem gemeinsamen Auszug fallen.
- `time_status` ist sonst `ok` oder `clock_skew`. Letzteres markiert einen
  Zeitpunkt mehr als fünf Minuten nach Beginn der Abfrage auf dem Mac oder
  einen Rücksprung um mehr als fünf Minuten innerhalb der Quelle. Es erfolgt
  keine Zeitkorrektur.
- `sources[]` nennt die gleiche Zuordnung, `status` (`ok`, `skipped`, `fail`),
  `lines` vor der gemeinsamen Auswahl, `truncated` bei erkannter Begrenzung
  und bei Bedarf `reason`. Die Quellen `vm`, `services` und `docker` melden
  zusätzlich Probleme bei der Ermittlung des Zustands oder der Quellen.
  `vm_stopped` ist neutral. Fehler laufender Gäste bleiben sichtbar.

Leer oder vollständig übersprungen ergibt `ok` mit Exit 0. Bei Teilausfall
bleiben die erfolgreichen Quellen erhalten (`warn`, Exit 0). Schlägt jede
versuchte Logabfrage fehl, gilt `fail` mit Exit 26, auch bei `lines: []`.
Ungültige Optionen liefern Exit 2, eine ungültige Stack-Auswahl Exit 3.
Im Textformat steht je eine Meldung mit Zeit, VM-ID und Quelle auf stdout.
Hinweise zu Ausfällen und übersprungenen Quellen gehen an stderr.

### `vzctl vm inspect|logs|exec|transfer|attach|services|ps|probe|health|stats`

```bash
vzctl vm inspect <id> [--format human|json]
vzctl vm logs <id> [-f|--follow] [--tail N] [--format human|json]
             [--source NAME|--list-sources] [--restart [--wait-service SEKUNDEN]]
             [--q QUERY] [--min-level L] [--group-field F] [--group-value V]
             [--filter k=v]...
vzctl vm exec <id> [-i|--interactive] [-t|--tty] [--cwd PATH] [--env K=V]... [--timeout-ms N] [--] <cmd> [args...]
vzctl vm probe <id> --target HOST:PORT [--via dns|ip|both] [--format human|json]
vzctl vm health <id> [--format human|json]
vzctl vm stats <id> [--format human|json]
vzctl vm transfer <id> <src> <dst> [--format human|json]
vzctl vm attach <id>
vzctl vm services <id> [--type service|timer|socket] [--all] [--format human|json]
vzctl vm services <id> status <unit> [--format human|json]
vzctl vm services <id> [start|stop|restart <unit>] [--format human|json]
vzctl vm ps <id> [--format human|json]
vzctl vm agent upgrade <id>|--all [--format human|json]
```

Kanonische Commands sind `vm.inspect`, `vm.logs`, `vm.exec`, `vm.probe`,
`vm.health`, `vm.stats`, `vm.transfer`,
`vm.attach`, `vm.services`, `vm.ps` (Gast-Prozessliste; Host-Übersicht bleibt
`vzctl ps`) und `vm.agent.upgrade` (Guest-Utils-Live-Rollout).

`vm.probe` ruft Guest-Agent `network_probe` mit Connect-`target` auf. `via=ip`
oder `both` löst den Hostnamen über Host-DNS (`127.0.0.1:15353`) auf und setzt
`connect_ip`, damit Guest-DNS-Ausfälle den TCP-Pfad nicht blockieren.
Erwartetes Lab-Muster: `dns FAIL` + `ip OK`. `vm.health` / `vm.stats` mappen
1:1 auf Agent-RPCs. `inspect` enthält additiv `health_detail`.

Bei `vm.exec` Exit `18` schreibt die CLI Agent-Health und Stats auf stderr.

`inspect` merged Bundle-Manifest, Runtime-`vm.list`, Attachments und optional
Agent `health`/`version`/`report_ip`. Das Envelope enthält additiv
`logs.serial` mit dem kanonischen Pfad
`~/Library/Logs/vzctl/<StateFileName>.serial.log` (auch wenn die Datei noch
fehlt). `vm.logs` liest diesen Serial-Log (Alpha: kein Agent-Tail). Default ist
`--tail 200`. Zeilen mit offensichtlichen Secrets (`password`, `chpasswd`,
`root_password`) werden als `[redacted]` ersetzt; `summary.redacted` zählt sie.
`--follow`/`-f` streamt nach dem Tail weiter (nur `--format human`; mit JSON
Exit `3`). Fehlendes Bundle liefert Exit `3`, fehlende Serial-Log-Datei Exit
`10` („is the VM started?“).

`--source serial` ist das heutige Serial-Verhalten (Default ohne `--source`).
`--source <name>` liest die iwatch- oder journald-API (builtin `journalctl` für
Units aus `hypernetwork.config.yaml` `logs.journald`, lazy on-demand).
Filter `--q`, `--min-level`, `--group-field`/`--group-value`, wiederholbares
`--filter k=v` (journald mappt auf `journalctl --grep` / `-p`). Unbekannter Name
→ Exit `18`, Helper fehlt → Exit `10`. Filter ohne `--source` (≠ serial) → Exit
`3`. `--list-sources` listet `{name, kind}` (`iwatch` | `journald`). `--restart`
nur für `iwatch` (journald → Exit `3`); sendet `POST /api/restart` an die Quelle.
Mit `--wait-service 90` wartet die CLI bis zu 90 Sekunden auf die Registrierung.
Sie wiederholt nur den Agent-Fehler `not_found: service not found` im Abstand
von fünf Sekunden, solange der Agent laut `health.uptime_ms` vor höchstens
zwei Minuten gestartet ist. Standard ist 0 Sekunden. HTTP- und
Verbindungsfehler werden sofort gemeldet.
Bei `-f` für iwatch-Quellen führen HTTP-Fehler beim Öffnen zu Exit `18`.
Mit einem aktuellen Helper prüft die CLI auch den Abschlussstatus des Streams.
Bei älteren Helpern bleibt ein einfaches Stream-Ende mehrdeutig.
JSON-Snapshot: `source` plus `lines[]` im iwatch-
`LineEvent`-Format. Follow+JSON bleibt Exit `3`.

`exec` proxied über Supervisor `vm.exec`
zum Helper-Guest-Agent; der CLI-Exitcode ist der Guest-`exit` (0–255).
`transfer` kopiert Dateien zwischen Host und Gast über `vm.exec`. Der Gastpfad
hat die Form `<id>:<guest-path>`. Das Limit beträgt 256 KiB Nutzdaten pro Datei
in beide Richtungen (darüber Exit `12`). Beim Lesen aus dem Gast nutzt die CLI
für Dateien über 128 KiB zwei begrenzte Blöcke und prüft das Ergebnis mit
`sha256sum` im Gast. Bei abweichendem Inhalt bleibt die Zieldatei unverändert
(Exit `18`).
Bei systemd läuft der Guest-Agent mit `PrivateTmp=yes`: Dateien unter `/tmp`
und `/var/tmp` sind nur in seinem Mount-Namespace sichtbar. Ein über
`systemd-run` gestarteter Dienst sieht diese Dateien nicht automatisch.
Für die Übergabe an solche Dienste ein eigenes Verzeichnis außerhalb dieser
Pfade verwenden, mit Modus `0700` und Geheimnisdateien `0600`; temporäre
Zugangsdaten anschließend entfernen. `sudo` innerhalb von `vm exec` bleibt
im Namespace des Agents.
`services` wraps guest systemd when the agent exposes capability `systemd`
(`vm.agent.systemd.*`); older agents fall back to `systemctl` via `exec` for
list/start/stop/restart only. JSON includes structured `units[]` or `unit` and
`systemd.available`. Subscribe to unit changes with
`vzctl events subscribe --filter 'vm.systemd.*'`. `vm ps` bleibt ein fester
`exec`-Wrapper (`ps`).
`attach` öffnet die Serial-Console am Helper-Socket
`$VZCTL_STATE_DIR/helpers/<FNV64(vm-id)>.console.sock` im Raw-TTY-Modus. Der
hash-only Dateiname hält den AF_UNIX-Pfad auch bei Project-prefixten VM-IDs kurz.
Detach mit **Ctrl-P Ctrl-Q** (wie Docker; nicht Ctrl-C — das geht im Raw-Modus
an den Guest). Literal Ctrl-P an den Guest: Ctrl-P Ctrl-P.

`exec` unterstützt `-i/--interactive` und `-t/--tty` nur **gemeinsam** (`-it`):
Supervisor `vm.exec_tty` → Helper-Unix-Socket mit Mux-Frames → Guest-PTY
(Capability `exec_tty`). Detach ebenfalls Ctrl-P Ctrl-Q. Ohne `-it` bleibt
One-Shot-`exec` unverändert.
Usage liefert `2`, ungültige IDs/Pfade `3`, fehlender Supervisor/Helper/
Console-Socket/`vm.logs`-Serial-Datei `10`, zu große Transfers `12`,
Agent-/Guest-Fehler `18`.

`vm agent upgrade` synchronisiert `vzctl-agent`, privilegierte Helper-Skripte
(`/usr/local/lib/vzctl/*`), sudoers und systemd-Unit auf den Host-Stand aus
`guest-agent/VERSION` (ohne Re-Bake). `--all` wählt alle laufenden VMs aus dem
Supervisor. Das JSON-Envelope enthält `results[]` mit `status` `unchanged` oder
`upgraded` sowie `summary.bundle_id` / `summary.agent_version`. Ein Upgrade
meldet `agent_restarted: true`, sobald der neu gestartete Agent antwortet.
Ein fehlender laufender Helper/Agent liefert Exit `18`, fehlgeschlagenes
Staging des eingebetteten Agenten Exit `12`. Der Apply-Step `ensure_guest_utils`
ruft dieselbe Rollout-Logik für alle Stack-VMs auf.

### `vzctl net create|attach|list|detach|delete|default`

Kanonische Commands sind `net.create`, `net.attach`, `net.list`, `net.detach`
und `net.delete`. Alle unterstützen `--format human|json`; JSON verwendet das
v1-Envelope. `net list` liefert `networks[]` und `attachments[]`.

Ungültige CIDRs/IPs, bridged Mode und ungültige Metadaten liefern Exit `3`.
Socket-/Protokollfehler liefern `10`. Fachliche Konflikte – etwa Delete mit
Attachments, NIC-Änderung an einer laufenden VM, Duplicate-IP oder ein
fehlgeschlagener vmnet-Rebuild – liefern `17`. Labels sind wiederholbare
`--label key=value`; `--project` und `--stack` ergänzen den Desired State.
Details: [`docs/network.md`](../network.md).

```bash
vzctl net default show [--format human|json]
vzctl net default set <name> --cidr <CIDR> [--format human|json]
```

Kanonische Commands sind `net.default.show` und `net.default.set`. Das
JSON-Envelope enthält `default_network`; ohne Konfiguration ist der Wert
`null`. Bei Konfiguration enthält er `mode=shared`, `access=full`,
`nat_egress=true` und den Zustand der zugehörigen Network-Row.

### `vzctl route apply|plan|status`

```bash
vzctl route apply|plan [--config <path>] [--router <vm-id>] [--format human|json]
vzctl route status [--router <vm-id>] [--format human|json]
```

`route apply` und `route plan` lesen `spec.policies` aus der angegebenen
Environment-Datei beziehungsweise aus `./hypernetwork.config.yaml`.
`spec.project` begrenzt die Auswahl auf Router dieses Projekts. Ein kurzer
`--router ops` wird dabei zu `<project>/ops`; ein expliziter Router eines anderen
Projekts ist ein Fehler. Ohne Projekt in der Config ist `--router` Pflicht.
Ein globales `plan`/`apply` ohne beide Angaben wird abgelehnt. Dasselbe gilt für
die Supervisor-RPCs: `project` oder `router` ist Pflicht; ein gemeinsames
`project`/`router` muss übereinstimmen. Stack-Apply sendet immer sein Projekt.
`route status` bleibt ohne Filter global und ausschließlich lesend.

Sie validieren Router-Rolle, mindestens zwei Attachments, gültige Routeradressen,
`forward: deny-all`, Zielnetze, Protokolle und Ports. `plan` verändert den Gast
nicht. `status` liest den aktiven nftables-Status über Helper und Guest-Agent.

Das v1-Ergebnis enthält `routers[]`, `summary.changed` und pro Router
`active`, `forward_policy`, `policies[]`, `rules[]` und `policy_changes[]`.
Mit `spec.project` senden `plan`/`apply` auch `spec.routes` mit (RPC-Parameter
`routes`). Das Ergebnis enthält dann zusätzlich `members[]` mit `vm_id`,
`routes[]` (`destination`, `via`) und bei `apply` `changed`; ohne Member-VMs
fehlt das Feld. Siehe [routes.md](../routes.md#member-routen).
Exit `18` steht für Route-/Guest-Apply-/Statusfehler, Exit `3` für ungültige
Konfiguration, Rollen oder Topologien.

### `vzctl dns status|query|install-resolver|uninstall-resolver`

```bash
vzctl dns status [--format human|json]
vzctl dns query <name> \
  [--type A|AAAA|PTR] [--server <IP:port>] [--format human|json]
```

`dns.status` ruft Supervisor-RPC `dns.status` auf und spiegelt
`DNSServer.health()` / `daemon.health.dns` (`ok`, `listeners`, `records`,
`zones`, `ttl`, `upstream`, `last_error`). Human- und JSON-Ausgabe trennen
die Sektionen `host_resolver`, `bridge_dns`, `upstream` und `last_probe`.
Kanonischer Command: `dns.status`.
`ok=true` liefert Exit `0`; Supervisor down oder `ok=false` liefert Exit `10`
mit `status=fail` und dem `dns`-Payload. Usage `2`.

`dns.query` sendet ein UDP-DNS-Paket direkt an den angegebenen Server. Der
Default ist `127.0.0.1:15353`; der Command hängt nicht von `/etc/resolver` oder
der libc-Namensauflösung ab. Der Default-Typ ist `A`, zusätzlich wird `AAAA`
und `PTR` unterstützt.

Das JSON-Envelope enthält `query`, `rcode`, `rcode_code`, `authoritative`,
`truncated` und `answers[]`. Jeder Answer enthält `name`, `type`, `class`,
`ttl` und `data`. `NOERROR` liefert Exit `0`, auch bei leerer Answer-Liste.
Timeouts, ungültige/truncated Antworten und RCODES ungleich `NOERROR` liefern
Exit `20`; soweit eine DNS-Antwort vorliegt, bleiben deren RCODE und Answers im
Fail-Envelope erhalten. Usage liefert `2`, ungültige Namen, Typen und
Server-Endpunkte liefern `3`.

Der v1-Client ist UDP-only. Eine Antwort mit gesetztem `TC`-Bit wird deshalb
als Exit `20` gemeldet; TCP-Fallback ist nicht Teil dieses Slices.

```bash
vzctl dns install-resolver \
  [--project <name>] [--config <path>] [--cidr <IPv4/len>]... \
  [--format human|json]
vzctl dns uninstall-resolver \
  [--project <name>] [--config <path>] [--format human|json]
```

Die kanonischen Commands heißen `dns.install-resolver` und
`dns.uninstall-resolver`. Ohne `--project` wird `spec.project` aus
`hypernetwork.config.yaml` gelesen. Das JSON-Envelope enthält `resolver` mit
`project`, `domain`, `path`, `nameserver`, `port` und `managed`;
`summary.change` ist `installed`, `updated`, `unchanged`, `removed` oder
`absent`.

Ungültige Projekte/Configs/CIDRs liefern Exit `3`. Fehlende Rechte, fremde
Dateien, Symlinks und Projekt-/Config-Kollisionen liefern Exit `19`.
Idempotente No-op-Installationen und -Deinstallationen liefern Exit `0`.
Install verwaltet zusätzlich pro Hypernetwork-CIDR einen geteilten
Reverse-Scope (z. B. `/etc/resolver/80.0.10.in-addr.arpa` für
`10.0.80.0/24`); die CIDRs stammen aus `spec.networks.*.cidr` plus
wiederholbarem `--cidr`. Reverse-Scopes werden erst nach dem letzten
vzctl-Projekt entfernt; eine ältere globale Datei
`/etc/resolver/in-addr.arpa` wird beim Install mit bekannten CIDRs migriert.
Kollisionen mit einem fremden Reverse-Scope liefern ebenfalls Exit `19`.

```bash
vzctl docker [--project <name>] [--format human|json] ps [--all]
vzctl docker [--project <name>] [--format human|json] inspect <id>
vzctl docker [--project <name>] [--format human|json] start|stop|restart <id>
vzctl docker [--project <name>] [--format human|json] run --image <img> [--name N] [-e K=V]... [-p host:guest]... [-v source:path]... [-- <cmd>...]
vzctl docker [--project <name>] --format json rm [--force] <id>
vzctl docker [--project <name>] --format json logs [--tail N] <id>
vzctl docker [--project <name>] --format json image ls|prune
vzctl docker [--project <name>] --format json image pull <image>
vzctl docker [--project <name>] --format json image rm [--force] <image>
vzctl docker [--project <name>] --format json volume ls
vzctl docker [--project <name>] --format json volume create|rm <name>
vzctl docker [--project <name>] [--] <docker-args...>
vzctl port list [--project <name>] [--stack <name>] [--format human|json]
```

Strukturierte Verben (`ps`, `inspect`, `start`, `stop`, `restart`, `run`) liefern
bei `--format json` ein CLI-v1-Envelope (`command`: `docker.*`, Container-Liste
unter `summary.containers`, Inspect unter `summary.inspect`, Run unter
`summary.container_id`). `run` startet immer detached (`-d`). Jede
`ps`-Zeile trägt `source` (`stack` | `compose` | `manual`) und je nach Herkunft
`composeProject`, `service` oder `builtFrom`; die menschliche Ausgabe zeigt das
als Spalte `SOURCE` (`compose:{project}`). Details:
[Supervisor REST v1](supervisor-rest-v1.md#docker).

Passthrough (`--` oder unbekannte Args) bleibt: lokales `docker`-Binary mit Context
`vzctl-{project}` (SSH). Exitcode folgt dem docker-Prozess; Setup-Fehler vor
dem Exec nutzen Exit `24` / `3`. Siehe [`docs/docker.md`](../docker.md).

`port.list` folgt dem CLI-v1-Envelope; Payload `ports[]` mit `bind`,
`host_port`, `guest_ip`, `guest_port`, `vm_id`, `state`, `source`. Siehe
[`docs/ports.md`](../ports.md).

#### `vzctl dns install-bind-helper` — Quellprüfung (F67)

Läuft als root und kopiert `vz-dns-bind` nach `/usr/local/libexec/vzctl/`.
Quelle nur: neben dem kanonischen `vzctl`-Binary, `/usr/local/bin` oder
`/opt/homebrew/bin` (keine CWD-relativen oder `$HOME`-Pfade mehr);
`VZCTL_DNS_BIND_BIN` muss absolut sein und erzeugt eine Warnung. Vor dem
Aktivieren: Quelle (kanonisch) und Verzeichnis gehören root oder der
`allow-uid` und sind nicht group/world-writable; die Bytes werden **einmal**
gelesen, 0700 im root-eigenen libexec-Verzeichnis gestaged, dort geprüft
(Mach-O, `codesign --verify --strict`, Identifier `vz-dns-bind`/`vz-dns-bind-*`,
optional `VZCTL_DNS_BIND_SHA256`) und atomar umbenannt. Der SHA-256 wird auf
stderr ausgegeben. Mit Ad-hoc-Signaturen gibt es keine Team-ID; die Prüfung
erkennt Manipulation/Austausch, ersetzt aber keine Developer-ID-Signatur.

Beim Ersetzen wartet der Befehl bis zu zehn Sekunden, bis launchd den alten
Dienst entladen hat, und lädt dann den neuen. Ist schon alles aktuell, startet
er den Dienst neu und lädt ihn vorher, falls er in launchd fehlt.


### `vzctl services status|start|stop|restart`

```bash
vzctl services status [--format human|json]
vzctl services start  [all|core|net|edge|supervisor|mcp] [--format human|json]
vzctl services stop   [all|core|net|edge|supervisor|mcp] [--format human|json]
vzctl services restart [all|core|net|edge|supervisor|mcp] [--format human|json]
```

Steuert die User-LaunchAgents `com.vzctl.net`, `com.vzctl.edge`,
`com.vzctl.supervisor` und `com.vzctl.mcp` (Plists unter
`~/Library/LaunchAgents/`). Default-Ziel ist `all`. `core` enthält net, edge und
supervisor. Die MCP-Tools für die Dienststeuerung verwenden `core` für `all`.
Die CLI berücksichtigt bei `all` auch den installierten HTTP-Dienst.
`services start all` und `restart all` überspringen ihn, wenn er deaktiviert ist.
`services stop all` lässt seine Anmeldeeinstellung unverändert.

Nur ein ausdrückliches `services start mcp` oder `restart mcp` aktiviert den
LaunchAgent dauerhaft, `services stop mcp` deaktiviert ihn. Eine erneute
Startanforderung lässt laufende Sitzungen bestehen. Die Wahl bleibt bei Updates
und nach der Anmeldung erhalten. Neue Installationen starten ohne HTTP-Dienst.
Die Steuerung verändert weder Zugriffstoken noch stdio-Prozesse. `dns-bind`
(Root-LaunchDaemon) bleibt unter `vzctl dns install-bind-helper`.

Start-Reihenfolge: `vz-net` → `vz-edge` → `vz-supervisor` → `vzctl-mcp`. Stop bei
`all`/`core`/`net`: VM-Helper graceful stoppen, dann `mcp` → `supervisor` →
`edge` → `net` (`launchctl bootout`; **kein** `kickstart -k` auf `vz-net`).
`restart net` recycelt danach auch `edge` und `supervisor`.

Kanonische Commands: `services.status`, `services.start`, `services.stop`,
`services.restart`. Payload `services[]` mit `id`, `label`, `loaded`,
`socket`, `socket_ready`, `plist` (status) bzw. `changed`, `message`
(start/stop/restart).

Exitcodes: Usage `2`, unbekannter Service-Name `3`, fehlende LaunchAgents
`12`, Lifecycle-Fehler `25`. Nicht-macOS: `12`.

### `vzctl mcp status|token`

```bash
vzctl mcp status [--format human|json]
vzctl mcp token list [--format human|json]
vzctl mcp token create --name <name> [--scope read|control|admin] [--stack-id <registry-id>] [--ttl-seconds <seconds>] [--format human|json]
vzctl mcp token revoke <id> [--format human|json]
```

Verwaltet die Zugriffstoken des MCP-HTTP-Dienstes (`com.vzctl.mcp`,
Spec [vzctl-mcp-v1](vzctl-mcp-v1.md)). Einziger Schreiber des Token-Stores
`$VZCTL_STATE_DIR/mcp/tokens.json` (0600, nur SHA-256 der Secrets); REST
`/v1/mcp*` und die native App rufen diesen Command.

Kanonische Commands und Payload:

| Command | Payload |
|---|---|
| `mcp.status` | `mcp{url, listen, protocol_version, service{label, installed, loaded}, token_count}` |
| `mcp.token.list` | `tokens[]{id, name, scope, created_unix, stack_id?, project?, stack_path?, expires_unix?}` |
| `mcp.token.create` | Wie ein Listeneintrag unter `token`, dazu einmalig `token.secret` und `summary.changed=true` |
| `mcp.token.revoke` | `token{id}`, `summary.changed=true` |

Default-Scope bei `create` ist `read`. Namen sind 1–64 Zeichen (Buchstaben,
Ziffern, Leerzeichen, `-`, `_`, `.`) und eindeutig. Exitcodes: Usage `2`,
ungültiger Name/Scope, doppelter Name oder unbekannte ID `3`, Store-I/O `12`.

#### Lesetoken für einen Stack

```bash
vzctl mcp token create --name lab-debug --scope read --stack-id lab --ttl-seconds 3600
```

Nur bei `read` sind die beiden Grenzen einzeln oder zusammen zulässig.
`--stack-id` wählt die Registry-ID aus `GET /v1/stacks` bzw. `stack_list`.
Die CLI löst sie über den laufenden Supervisor auf und speichert zusätzlich
`spec.project` und den kanonischen Stack-Ordner. `--ttl-seconds` ist eine
ganze Zahl von 1 bis 4294967295. Ab `expires_unix = created_unix + ttl_seconds`
(Unix-Sekunden) ist der Token ungültig. Ohne die jeweilige Option gilt er für
alle Projekte bzw. unbefristet. Fehlende oder mehrdeutige Zuordnung und
ungültige Laufzeit ergeben Exit `3`, eine unerreichbare Registry Exit `12`.
Abgelaufene Einträge bleiben bis zum Widerruf in der Liste. Für Grenzen und
Werkzeuge gilt der [MCP-Vertrag](vzctl-mcp-v1.md#projektgebundene-lesetokens).

### `vzctl skill [--install-local|--install-global]`

Kanonischer Command: `skill`. Ohne Flags schreibt stdout alle gebündelten
Agent-Skills (`vzctl`, `vzctl-services`, `vzctl-stacks`, `vzctl-vm-debug`,
`vzctl-images`) inklusive Anhänge, jeweils mit einem Header
`===== <skill>/<datei> =====`. `--install-local` schreibt bzw. aktualisiert
`./.agents/skills/<skill>/`, `--install-global` schreibt
`~/.agents/skills/<skill>/` (`HOME`). Gleiche Dateien bleiben unverändert.
Änderungen werden pro Datei atomar veröffentlicht. Verknüpfungen als
Skill-Ordner oder Zieldatei werden abgelehnt. Dieselben Dateien liefert `vzctl-mcp`
über die MCP-Skills-Extension aus. Beide
Install-Flags zusammen oder unbekannte Optionen liefern Exit `2`.
`--help` druckt die Usage nach stdout, Exit `0`.
Ein fehlendes, leeres oder relatives `HOME` bei `--install-global` sowie
Schreibfehler beim Installieren liefern Exit `3`.
JSON-Format gibt es nicht; stdout bleibt Klartext.

### `vzctl help` und `vzctl <command> help`

Kanonischer Command: `help`. Ohne Topic druckt stdout die kurze Command-Liste.
`vzctl help exit-codes` (alias `vzctl help --exit-codes`) listet die stabilen
Exitcodes. `vzctl help <command>` und `vzctl <command> help` (sowie `-h` /
`--help` an derselben Stelle) drucken die Namespace-Hilfe nach stdout, Exit `0`.
Unbekanntes Topic oder unbekannter Command: Exit `2`. Fehlende Subcommands
ohne `help` bleiben Usage auf stderr, Exit `2`.

Das Event-Envelope und `events subscribe` werden separat in
[#19](https://github.com/frankhildebrandt/vzctl/issues/19) spezifiziert. Events
verwenden NDJSON und sind nicht Teil des Ein-Dokument-Vertrags dieses Slices.


### `vzctl port list`

`port list [--project P] [--stack S] [--format human|json]` liefert die
Host-Forwards unter `ports[]`, mit `summary.count`. Der Listener ist loopback-only.
Exitcodes: `0`, `2`, `10` sowie ein vom Supervisor gemeldeter spezifischer Fehlercode. Änderungen erfolgen über deklarative Ports und Apply.

### `vzctl certs ca init|upgrade|install`, `certs mint|fingerprint`

`certs ca init [--force]`, `certs ca upgrade --output <new-private-directory>`,
`certs ca install`, `certs mint <san> [--san alias...]`
und `certs fingerprint` unterstützen `--format human|json`. Payload: `data`.
Die Standardfelder `status`, `exit_code`, `summary` ergänzen additiv die älteren
Felder `kind` und `ok`; diese und `data` bleiben für vorhandene UI-Consumer erhalten.
Fehler liefern JSON auf stdout und eine Diagnostic auf stderr. Exitcodes: `0`,
`2` (Usage), `3` (z. B. fehlender Fingerprint), `10` (CA-/Keychain-/Mint-Fehler).
`ca init` erzeugt nur lokale CA-Dateien; `ca install` ändert Host-Trust.
`ca upgrade` erzeugt ausschließlich einen privaten, vollständigen Kandidaten außerhalb
von `VZCTL_STATE_DIR`. Es verändert weder aktive CA/Leafs noch Keychain, Guests oder
Dienste. Ein vorhandenes Output-Verzeichnis oder `--force` wird abgelehnt.
`command=certs.ca.upgrade`; `data` enthält `staged=true`, `promoted=false`,
`manifest`, `manifest_sha256`, `certificates`, `old_fingerprint`, `new_fingerprint`
und `next`. `certificates` zählt Root plus Leafs. Exit `2` bei fehlendem/ungültigem
Output-Argument, Exit `10` bei Bestands-/Profil-/Dateifehlern. Details und Promotion-
Voraussetzungen: [Local CA v1](certs-v1.md#explizites-profil-upgrade-f45).

`certs rollout` und `certs verify` sind keine implementierten eigenständigen
Operationen und liefern Exit `2`. Rollout erfolgt durch `apply`, Prüfung über Guest-Exec.

### `vzctl oidc status|clients`

Beide Commands akzeptieren `--project P` und `--format human|json`.
`oidc status` liefert `data.running`, `data.pid`, `data.project`, `data.runtime`
und `data.uplink`; ein nicht laufender optionaler IdP ist kein CLI-Ausführungsfehler.
`oidc clients` benötigt ein Projekt und liefert `data.clients`.
Standard-Envelope plus additive Legacy-Felder `kind`, `ok`, `data` wie bei `certs`.
Exitcodes: `0`, `2` (Usage), `10` (Datei-/Config-Fehler). `oidc token` ist nur ein
Hinweis auf Auth Code + PKCE und liefert Exit `2`.

### `vzctl docker`

`docker [--project P] [--format human|json] ps|inspect|start|stop|restart|run`
verwendet den verwalteten SSH-Kontext. Strukturierte Verben liefern den
Standard-Envelope mit kanonischem `command=docker.<verb>` und ihrem Payload.
Ohne `--project` gilt `spec.project` aus `./hypernetwork.config.yaml`, sonst das reservierte Projekt
`default` (Default-Docker-VM `default/docker` im globalen Default-Netz).
`--no-start` nutzt die Default-Docker-VM nur, wenn sie läuft (sonst Exit `24`),
und zählt nicht als Nutzung für Idle-Stop; vor einem `--` wirkt es wie die
anderen globalen Flags.

`stack logs` nutzt intern `docker --project P --no-start --vm KEY -- …`
für die laufende VM `P/KEY`. Dieser Modus erlaubt ausschließlich die feste
Containerliste mit Zuordnungslabels und `logs --timestamps --tail N ID`
mit hexadezimaler Container-ID. Ein explizites Projekt außer `default` und
`--no-start` sind Pflicht. Andere Befehle und freie Optionen werden abgewiesen.

`rm`, `logs`, `image …` und `volume …` sind nur mit `--format json` und genau in
den oben genannten Formen strukturiert; sonst gehen dieselben Wörter unverändert
an die Docker-CLI. Payloads: `logs` → `{id, logs}` (stdout und stderr nach Zeit
sortiert, Default 500 Zeilen); `image ls` → `images[]` mit `{id, reference,
repository, tag, size, created, containers}` (`repository`/`tag` sind `null` ohne
Tag, `reference` ist dann die ID); `volume ls` → `volumes[]` mit `{name, driver,
size, containers, usedBy}`. `containers` zählt die Container, die das Objekt
nutzen, auch gestoppte. Lehnt Docker ab, steht der Grund in `summary.message`.
Exitcodes: `0`, `2` (Usage), `24` (Docker-/Kontextfehler). Startet Docker erfolgreich, wird dessen Prozess-Exitcode
auch bei strukturierten Verben unverändert in Prozess und Envelope übernommen;
der Payload dieser Verben liegt unter `summary`.
Der ausdrücklich gewählte Passthrough `docker [--project P] -- <docker-args...>`
übernimmt Ausgabe und Exitcode der Docker-CLI; dafür gilt kein vzctl-JSON-Envelope.

`docker default config show|set <key> <value>|unset <key>|replace --stdin [--format json]`
liest und ändert die Host-Einstellungen der Default-Docker-VM
(`$VZCTL_STATE_DIR/config/default-docker.yaml`). Kommandos
`docker.default.config.{show,set,unset,replace}`; Payload unter `summary`:
`{path, exists, settings, overrides}` (`overrides` = die in der Datei gesetzten
Schlüssel, `{}` ohne Datei). `settings` ist die vollständige, kanonische Form
(fehlende Schlüssel = Defaults) und wird von `replace` unverändert angenommen.
`set` nimmt Punkt-Schlüssel (`autosize.memory`) und liest den Wert als YAML
(`auto`, `4`, `[2GiB, 12GiB]`). Exitcodes: `0`, `2` (Usage), `3` (ungültig;
`summary.issues` je `key: Meldung`, Datei unverändert), `24` (IO).

`docker default ensure|start|stop|status [--format json]` steuert die
Default-Docker-VM; Kommandos `docker.default.{ensure,start,stop,status}`.
Vor dem Start einer gestoppten VM wendet `ensure`/`start` die nächste Größe an
(Schritt `resize`).
`ensure` legt die VM bei Bedarf an, startet sie und wartet auf Guest-Agent und
`docker info`; `start` tut dasselbe ohne Anlegen. Payload `{message, vmId, was,
steps}` (`was`: `missing|stopped|starting|running`, `steps` aus
`create|resize|start|wait|waitStopped`). `stop` ist graceful und idempotent (`{message, vmId, was}`).
`status` liefert `{vmId, state, enabled, image, idleStop, idleStopAt, resources:
{configured, active, memoryOpen, learned}, activity: {lastUsed}, maintenance: {lastPrune,
lastTrim, lastRun}}`; `idleStopAt` ist der früheste Idle-Stop (letzte Nutzung
+ `idleStop`) einer laufenden VM, sonst `null`;
`active` und `learned` (`{cpus, memory, disk, reasons}`, die Größe beim nächsten
Start) sind `null`, solange die VM fehlt; `memoryOpen` ist der RAM, den der
laufende Gast bisher geöffnet hat (`null`, wenn unbekannt); `lastRun` ist der letzte `maintain`-Payload. Fortschritt steht auf stderr. Strukturierte `docker`-Verben ohne Stack
rufen vorher `ensure` auf (außer mit `--no-start`) und übernehmen dessen Exitcode. Exitcodes: `0`, `2`
(Usage), `3` (ungültige Einstellungen), `10` (Supervisor), `12` (`enabled:
false`), `24` (Lifecycle, Timeout, `start` ohne VM). Eine VM, die gerade stoppt,
wird abgewartet und dann gestartet.

`status` nennt außerdem `shares` (geteilte Ordner) und `ports`: `{hostPort,
protocol, container, target, problem}` je veröffentlichtem Port; `problem` ist
`null`, wenn `127.0.0.1:hostPort` weiterleitet, sonst der Grund.

`docker default serve` bedient `$VZCTL_STATE_DIR/docker.sock` und die Ports. Der
Supervisor startet ihn; er endet, wenn stdin schließt, oder mit `24`, wenn der
Socket schon bedient wird.
`docker default install-socket|uninstall-socket [--format json]` (Root) verwaltet
den Link `/var/run/docker.sock` über den LaunchDaemon `com.vzctl.docker-socket`.
Exitcodes: `0`, `3` (nicht Root oder falsches State-Verzeichnis), `24` (Socket
einer anderen Installation, IO), Fehler von `launchctl` wie bei
`dns install-bind-helper`.

`docker default maintain [--now] [--dry-run] [--format json]` (Kommando
`docker.default.maintain`) prunt fällig oder mit `--now`, trimmt danach und
stoppt eine idle VM. Payload `{message, vmId, at, dryRun, skipped, actions,
keptBecause, reclaimed: {dockerBytes, hostBytes}}`; `skipped` ist
`stopped|missing|starting|stopping|disabled` oder `null`, `actions` aus
`prune|trim|stop`. Übersprungen ist Erfolg. `--dry-run` schreibt nichts.
Während `ensure`, `start` oder ein automatischer Start auf Docker wartet, meldet
die Wartung `keptBecause: "Docker in use"` und führt keine Aktionen aus. Vor
einem Idle-Stop prüft sie erneut, ob inzwischen eine Nutzung begonnen oder
`lastUsed` sich geändert hat. Ein verworfener Stopp fehlt in `actions`.
Exitcodes: `0`, `2` (Usage), `3` (ungültige Einstellungen), `10` (Supervisor),
`18` (Gast-Befehl gescheitert), `24` (Lifecycle/IO).

### `vzctl debug`

`sources list`, `doctor`, `postgres query`, `mysql query` und
`nats streams|sub|kv get|kv watch` verwenden `-C <Stack>` und die Quellen unter
`spec.observability.dataSources`. `--format json` liefert einen einzelnen
Standard-Envelope; begrenzte Subscribe-/Watch-Ergebnisse werden darin gesammelt.
SQL-Abfragen sind read-only und durch `--max-rows`/`--timeout` begrenzt;
NATS-Subscribe durch `--count`/`--timeout`. Secrets werden über Dateien referenziert.
Exitcodes: `0`, `2` (Usage), `3` (Config/Quelle/Abfrage ungültig), `10` (Supervisor),
`26` (fehlende Guest-Tools, Datenquelle oder Ausführung fehlgeschlagen).

### `vzctl events subscribe`

Für den offenen NDJSON-Stream gilt [Event Stream v1](events-v1.md), kein einzelner
JSON-Envelope. Eine ausbleibende Subscription-Bestätigung endet mit Exit `10`.
Teilframes bleiben über Read-Timeouts erhalten; additive Event-Typen und Felder
werden unverändert weitergegeben.


### `vzctl diagnose`

`diagnose [-C STACK] --output <neue-Datei.json> [--format human|json]` erstellt ein Diagnosebundle
mit eigener Version `vzctl.dev/diagnose/v1`. Die CLI-Antwort bleibt im Standard-Envelope
und enthält `path`, `summary.bytes` und `summary.warnings`. Exitcodes: `0` (auch bei
unvollständigen Diagnosequellen, `status=warn`), `2` (Usage), `3` (Dateifehler).

Die explizite Ausgabedatei wird ausschließlich neu mit Modus `0600` angelegt;
bestehende Dateien oder Symlinks werden nicht überschrieben. Grenze: 64 KiB,
64 VMs und 32 Journale (unvollständige zuerst, danach neueste), jeweils drei Sekunden Lesezeit pro Quelle.
Enthalten sind Host-Kapazität, Dienst-Socket-Präsenz, ausgewählte Health-/VM-Felder
und Journal-Metadaten. Keine Rohlogs, Config-Inhalte, Environment, Journal-Payloads,
Fehlertexte oder Credentials; auffällige Metadaten werden redigiert. Das Bundle
ist eine Momentaufnahme, kein vollständiges Systemabbild.

Mit `-C STACK` ergänzen `controllers` und `kubernetes` Status, Registry-Generation,
Claim-/Ressourcenidentitäten, Conditions und feste Fehlercodes. Je Quelle gelten
3 Sekunden, 1 MiB interne Prozessausgabe und 16 KiB projizierter JSON-Inhalt;
maximal 16 Claims, 8 Cluster mit je 8 Nodes/Manifesten und 16 Issues. Überläufe
werden als `truncated`/`DiagnosticSectionLimit` gemeldet, fehlende Quellen mit
`StatusCollectionUnavailable`. Keine Bindings oder freien Gastfehler im Bundle.
Ohne `-C` sind diese Abschnitte `not-requested` und `stack_status_not_requested`
ist ein Hinweis. Es werden keine registrierten Stack-Pfade automatisch abgefragt.


### RAM-Budget bei Plan/Apply

Der additive RAM-Report vergleicht den konfigurierten Stack mit dem physischen
Host-RAM. VM-Default: 1024 MiB; Hostreserve: mindestens 2 GiB oder 20 Prozent.
Überschreitung liefert eine konkrete Warnung, keine Sperre und keine automatische
Ressourcenänderung. Andere Stacks/Apps und aktuell freier RAM werden nicht
berechnet; der Report ist ein Kapazitätshinweis, keine Speicherreservierung.

### `vzctl image rebake`

`image rebake <alias> --tag <tag> [--format human|json]` führt Bake und Seal mit
Force für denselben Alias/Tag aus. Der kanonische Command bleibt auch bei
Parse-, Bake- oder Seal-Fehlern `image.rebake`. Erfolg liefert `image.alias`,
`image.tag`, `image.path`, `image.agent_version`, `image.sealed=true` und
`summary.change=rebaked`. Fehlercodes entsprechen dem fehlgeschlagenen
Bake-/Seal-Schritt; Usage ist `2`, fehlende Eingabe `3`. Es gelten dieselben
Backend-/Image-Invarianten wie bei getrenntem Bake und Seal.

### `vzctl kubernetes status|kubeconfig`

```bash
vzctl kubernetes status [-C DIR] [--cluster NAME] [--format human|json]
vzctl kubernetes kubeconfig --cluster NAME --output PATH [-C DIR] [--format human|json]
```

Kanonische Commands: `kubernetes.status`, `kubernetes.kubeconfig`.
Status enthält `data.project`, `data.clusters[]` und `summary.clusters`.
Alle abgefragten Cluster bereit: `ok/0`; mindestens ein Cluster nicht bereit:
`warn/24`. Abfrage-/Ausführungsfehler: `fail/24`, ungültige Config/Clusterwahl:
`fail/3`, Usage: `fail/2`.

Kubeconfig-Export legt ausschließlich eine neue Datei mit `0600` an; vorhandene
Dateien und Symlinks werden nicht überschrieben. Credentials erscheinen nicht
auf stdout. Erfolg liefert `data.cluster`, `data.path`, `data.credentials=file-only`,
`data.mode=0600` und `summary.path`, Exit `0`. Datei-/Guest-Fehler liefern `24`.

### `vzctl controller status|reconcile|watch`

```bash
vzctl controller status [-C DIR] [--format human|json]
vzctl controller reconcile [-C DIR] [--format human|json]
vzctl controller watch [-C DIR] [--interval 5..3600] [--format human|json]
```

Kanonische Commands entsprechen `controller.<verb>`. Payload `data` enthält
Projekt-/Claimstatus, Bedingungen, Kubernetes-Quellen und Warnungen;
`summary.claims` zählt Claims. Status enthält keine Bindungs-Credentials.
`status` liest den gespeicherten Zustand; `reconcile` gleicht deklarierte
Claims ab. Alle Claims `Ready`/`Retained` und keine Warnung: `ok/0`.
Andere Zustände oder Warnungen: `warn/24`. Parsefehler liefern `fail/2`;
Config-/Storage-/Ausführungsfehler `fail/24`.

Watch lädt die Config vor jedem Zyklus neu (Default 30 Sekunden). Im JSON-Modus
schreibt es pro Zyklus genau ein kompaktes Envelope als NDJSON-Zeile.
`exit_code` ist der Zykluscode; nach einem Zyklusfehler läuft Watch weiter.
Ctrl-C beendet den Stream mit Prozess-Exit `0`. Der interne
`reconcile --registered <generation>`-Aufruf ist ausschließlich für den
Supervisor bestimmt und kein öffentlicher CLI-Workflow.
