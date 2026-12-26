# Supervisor REST API v1

Lokale Control-Plane für UI und Tools. Ergänzt JSON-RPC über `vz.sock`
([events-v1](events-v1.md), CLI Contract). CLI bleibt auf JSON-RPC; die UI
nutzt REST.

## Transport

| Mode | Spec | Default |
|---|---|---|
| Unix HTTP | `unix:<path>` | `unix:$VZCTL_STATE_DIR/api.sock` |
| TCP HTTP | `tcp:<host>:<port>` | — |

Konfiguration:

- Env `VZCTL_API_LISTEN` (Default: `unix:$VZCTL_STATE_DIR/api.sock`)
- Flag `vz-supervisor serve --api-listen <spec>` (überschreibt Env)

Sicherheit:

- UDS (Default): Mode `0600`, `LOCAL_PEERCRED` Peer-UID muss `geteuid()` sein.
  Keine weiteren Header nötig.
- TCP: nur Loopback (`127.0.0.1` / `localhost` / `::1`). Weil TCP keine
  Peer-Credentials hat, gilt für **jeden** Request:
  - `Authorization: Bearer <token>` ist Pflicht. Der Token liegt in
    `$VZCTL_STATE_DIR/api.token` (Mode `0600`, Owner = Supervisor-User). Der
    Supervisor erzeugt ihn beim Start, falls er fehlt; eine Datei mit
    lockereren Rechten gilt als kompromittiert und wird ersetzt.
    Fehlt/falsch → `401 unauthorized`.
  - `Host` muss den Loopback-Listener adressieren (`127.0.0.1[:port]`,
    `localhost[:port]`, `[::1][:port]`; Port = Listen-Port) → sonst
    `403 forbidden` (Schutz gegen DNS-Rebinding).
  - Requests mit `Origin`-Header werden mit `403 forbidden` abgelehnt
    (keine Browser-/CORS-Zugriffe).

Die native App spricht die REST-API direkt über den UDS bzw. bei
`VZCTL_API_LISTEN=tcp:…` über TCP. Einen zusätzlichen Proxy-Listener gibt es
nicht.

Robustheit / Limits:

- Request-Head max. 64 KiB (`431`), Body max. 8 MiB (`413`).
- `Content-Length` muss eine nicht-negative Dezimalzahl sein; mehrere
  widersprüchliche Werte → `400`. `Transfer-Encoding` (chunked) wird nicht
  unterstützt → `501`.
- Lese-Timeout pro Request 30 s; max. 128 gleichzeitige Verbindungen
  (darüber `503`). Eine Anfrage pro Verbindung (`Connection: close`).
- SSE-Streams (`/v1/events`, `/v1/jobs/{id}/log`) senden bei Leerlauf alle
  15 s einen Kommentar-Heartbeat (`: keepalive`), den Clients ignorieren.
  Langsame Event-Konsumenten werden nach einer begrenzten Queue getrennt,
  statt den Supervisor zu blockieren.

## Konventionen

- Prefix `/v1`
- JSON bodies; `Content-Type: application/json`
- Erfolg: `200` / `201` / `202` mit JSON-Body
- Fehler:

```json
{"error":{"code":"not_found","message":"stack missing","details":{}}}
```

Stabile Error-Codes: `bad_request`, `not_found`, `conflict`, `unauthorized`,
`forbidden`, `failed_precondition`, `internal`, `not_implemented`.

- Resource-IDs mit `/` (z. B. `project/vm`) sind URL-encoded (`project%2Fvm`).
- Long-running Ops antworten mit `202` und `{ "jobId": "…" }`. Status unter
  `GET /v1/jobs/{jobId}`; Fortschritt auch über SSE Events.

## Endpoints

### Daemon

| Method | Path | Beschreibung |
|---|---|---|
| `GET` | `/v1/health` | Health (wie `daemon.health`) |
| `GET` | `/v1/version` | Supervisor-Version |

`/v1/health` und `daemon.health` enthalten additiv `network_resilience` mit
`state`, monotoner `epoch`, `internal_ok`, Host-/Netz-Egress,
`cidr_conflicts`, letztem Event/Fehler und Transition-Zeitpunkt. `vzctl doctor`
meldet Offline/Captive/Konflikt als WARN und nur `internal_ok=false` als FAIL.
Für die Egress-Prüfung eines Netzes bevorzugt der Supervisor eine laufende VM,
die nur an diesem Netz hängt. Stehen ausschließlich VMs mit mehreren
Netzanschlüssen zur Verfügung, prüft er über die Standardroute der ersten
laufenden VM im Netz. In diesem Fall können mehrere Netze denselben Weg testen.
Meldet sich nach einem Supervisor-Neustart ein bereits laufender VM-Helper
erst nach der ersten erfolgreichen Prüfung an, prüft der Supervisor die
Verbindungen erneut. Die Netz-Epoche bleibt dabei erhalten.

### Events

| Method | Path | Beschreibung |
|---|---|---|
| `GET` | `/v1/events?filter=` | SSE (`text/event-stream`); `data:` = Event-Envelope JSON |

### Jobs

| Method | Path | Beschreibung |
|---|---|---|
| `GET` | `/v1/jobs` | `{jobs:[…]}` mit Metadaten aller noch im Speicher vorhandenen Jobs, zuletzt angelegte zuerst |
| `GET` | `/v1/stacks/{id}/jobs` | Dieselben Metadaten für Jobs mit passender Registry-ID, Registrierung und passendem Projektpfad. Unbekannter Stack ergibt `404`. |
| `GET` | `/v1/jobs/{jobId}` | Job-Status (`queued`/`running`/`succeeded`/`failed`) plus `log[]` (bisherige Console-Zeilen) |
| `GET` | `/v1/jobs/{jobId}/log` | SSE Log-Zeilen (Console); live während `running` |
| `POST` | `/v1/jobs/{jobId}/cancel` | Abbruch anfordern (`202`); unbekannter Job `404`, bereits beendet `409` |

Die Listen enthalten `jobId`, `kind`, `status`, `createdAt` und `updatedAt`, bei
Stack-Jobs zusätzlich `projectId` (Registry-ID), `registrationId` und `operation`. Diese Felder stehen auch im
Detailabruf. Argumente, Projektpfade, Logzeilen, Fehler und CLI-Ergebnisse
bleiben aus den Listen heraus. Nach einer Neuregistrierung derselben ID
erscheinen bisherige Jobs nur im globalen Abruf, auch bei identischem Pfad.

Der Supervisor hält die letzten 32 Jobs im Speicher und verdrängt keine aktiven
Jobs. Höchstens vier Jobs laufen gleichzeitig, weitere Starts erhalten `429`.
Beim Öffnen oder Wechseln eines Clients liefert `GET /v1/stacks/{id}/status` im Feld `activeJob` den angenommenen, noch laufenden REST-Auftrag dieses Registrierungseintrags. Beispiel:

```json
{"jobId":"a1","projectId":"team","registrationId":"r1","projectPath":"/work/team","operation":"apply","status":"running"}
```

`activeJob` ist sonst `null`. Ältere Supervisor-Versionen lassen das Feld weg.
Der Wert wird auch bei einem zwischengespeicherten Stackstatus bei jeder Abfrage
neu bestimmt. Registry-ID, Pfad und `registrationId` müssen übereinstimmen.
Die möglichen Operationen sind `up`, `apply`, `down`, `purge`, `resume`, `abort`
und `sources.update`. Ihr Jobstatus ist `queued` oder `running`. Der Client
fragt ausschließlich die konkrete `jobId` per GET bis zum Endstatus ab.
Ein zweiter Start für dieselbe Registry-ID oder denselben Projektpfad liefert
atomar `409 conflict`. Andere Projekte und Image-Jobs laufen unabhängig weiter.

Jobs bleiben an den gestarteten Supervisorprozess gebunden. Nach dessen Neustart zeigen Journal und Lease den Wiederherstellungszustand. Ein im CLI außerhalb der REST-API gestarteter Prozess hat keine REST-Job-ID. Tauri-Versionen vor Einführung der Jobbeobachtung können das neue Feld über „Status“ → „Debug“ einsehen. Die automatische Fortschrittsanzeige beim Rückwechsel setzt die aktualisierte Tauri-Version voraus.

Synchron gestartete CLI-Aufrufe haben ein Zeitlimit von 60 Sekunden, Hintergrundjobs
von zwei Stunden. Timeout und Abbruch enden mit `failed` und einer eindeutigen Meldung.
Der CLI-Prozess wird beendet; bereits angewendete VM-/Netzwerk-Änderungen werden nicht
zurückgerollt. Ein unvollständiger Apply bleibt über sein Journal mit `--resume` oder
`--abort` behandelbar. Beide Ausgabekanäle werden während der Laufzeit geleert.
Stdout ist auf 1 MiB begrenzt (Überschreitung beendet den Job als Fehler), stderr auf
die letzten 256 KiB mit Kürzungshinweis. Das Live-Log hält 500 Zeilen zu maximal
4 KiB; überlange Zeilen werden gekürzt.

Job-Worker setzen `VZCTL_PROGRESS=1` und starten Stack-Jobs explizit mit
`--progress plain`. Dadurch landen Uhrzeit, Prozent, Jobhierarchie sowie
Image-/Cloud-init-Phasen auch bei `--format json` auf stderr und in `log[]` /
SSE. stdout bleibt das JSON-Ergebnis.

### Stacks

| Method | Path | Beschreibung |
|---|---|---|
| `GET` | `/v1/stacks` | Registry-Liste `stacks[]{id,registrationId,path,name,openedAt}`. Die undurchsichtige `registrationId` bleibt beim erneuten Öffnen gleich. Ein Pfadwechsel oder eine Neuregistrierung nach Löschen erzeugt eine neue Kennung. |
| `POST` | `/v1/stacks` | Registrieren/anlegen `{path,name?,id?,create?}` |
| `DELETE` | `/v1/stacks/{id}` | Aus Registry entfernen (kein FS-Delete) |
| `GET` | `/v1/stacks/{id}` | Meta + path |
| `GET`/`PUT` | `/v1/stacks/{id}/config` | `hypernetwork.config.yaml` (text/plain oder JSON `{content}`) |
| `PUT` | `/v1/stacks/{id}/{config,diagram}/if-current?revision=…` | Datei mit Konfliktprüfung speichern |
| `GET` | `/v1/stacks/{id}/vm-config` | Editierbare VM-Felder, Revision je VM, Image- und Netzwerkschlüssel sowie Volumes des registrierten Stacks |
| `PATCH` | `/v1/stacks/{id}/vm-config/{project%2Fvm}` | Validierte, atomare Änderung in `hypernetwork.config.yaml` über `stack vm edit` |
| `GET`/`PUT` | `/v1/stacks/{id}/diagram` | `.vzctl/diagram.json` |
| `POST` | `/v1/stacks/{id}/validate` | `vzctl validate` |
| `GET` | `/v1/stacks/{id}/diff` | `vzctl diff` |
| `GET` | `/v1/stacks/{id}/status` | Status-Bundle |
| `POST` | `/v1/stacks/{id}/up` | Body `{force?}` → Job |
| `POST` | `/v1/stacks/{id}/apply` | Body `{force?,resume?,abort?,journalId?}` → Job |
| `POST` | `/v1/stacks/{id}/recover` | Body `{journalId, resume:true, force?}` oder `{journalId, abort:true}` → Apply-Job |
| `POST` | `/v1/stacks/{id}/down` | Body `{purge?}` → Job |
| `GET` | `/v1/stacks/{id}/purge-plan` | Aktuelle, schreibfreie Löschvorschau ohne Job |
| `POST` | `/v1/stacks/{id}/purge` | Body `{"planId":"<plan_id>"}` → bestätigter Job `stack.down` |
| `GET` | `/v1/stacks/{id}/sources` | Git-Sources: Watcher-Snapshot + Host-Schalter (siehe unten) |
| `POST` | `/v1/stacks/{id}/sources/fetch` | Fetch beim nächsten Watcher-Zyklus, auch pausiert/ohne `poll` → `204` |
| `POST` | `/v1/stacks/{id}/sources/update` | Body `{confirm?,trustHooks?}` → Job `stack.sources.update` |
| `PUT` | `/v1/stacks/{id}/sources/settings` | Body `{autoApply?,pausedUntil?,trustedHooksHash?,dismissPending?}` → Snapshot |
| `GET` | `/v1/stacks/{id}/sources/{name}/branches` | Lokale und bereits geholte Remote-Branches in `branches[]` mit `ref` und `name` |
| `POST` | `/v1/stacks/{id}/sources/{name}/reset` | Body `{"confirm":true}` → Worktree zurücksetzen und Snapshot liefern |
| `POST` | `/v1/stacks/{id}/sources/{name}/switch` | Body `{"ref":"refs/heads/topic"}` oder `{"ref":null}` für die Rückkehr → Snapshot |

`POST /v1/stacks` registriert standardmäßig nur das Verzeichnis. Mit `create: true`
legt der Supervisor eine fehlende `hypernetwork.config.yaml` über
`vzctl stack init --no-register` an. Die CLI normalisiert `name` (sonst den
Verzeichnisnamen) zum Projekt und schreibt die geprüfte Datei atomar. Eine
vorhandene Datei bleibt auch in schreibgeschützten Verzeichnissen unverändert.
Scheitert das Anlegen, entfällt die Registrierung. Bei Erfolg liefert `201`
den Registry-Eintrag.

#### Stack mit Vorschau entfernen

`GET /v1/stacks/{id}/purge-plan` verwendet die Registry-ID als ein kodiertes
Pfadsegment. Die Antwort ist das unveränderte
[CLI-Envelope](cli-contract-v1.md#löschvorschau) von
`down --purge --dry-run --format json` (HTTP `200`, auch bei CLI-Fehlern).
Es gibt keinen Statuscache, Job, Journal- oder Lease-Eintrag.
Die App zeigt die Ressourcen einschließlich Besitzer, Instanzen und Pfaden an.
Sie erlaubt die Bestätigung nur bei erfolgreicher Vorschau mit
`executable: true` und ohne `unresolved`. Abbrechen sendet keinen Auftrag.

`POST /v1/stacks/{id}/purge` akzeptiert ausschließlich die angezeigte
`plan_id` als `planId` aus 64 kleinen Hex-Zeichen. Fehlt sie oder ist die
Anfrage ungültig, folgt `400` vor dem Jobstart. `202` liefert die `jobId`
für `stack.down` mit `operation: purge`. Der Worker prüft `--plan-id` erneut.
Eine geänderte Auswahl lässt den Job vor dem ersten Eingriff scheitern
(CLI-Exit `3`). Erneut anzeigen und bestätigen. Bei `404` auf älteren
Supervisoren endet der Vorgang ohne Ersatzaufruf. `POST /down` bleibt für
geordneten Stopp und ältere Clients mit `{"purge":true}` verfügbar. Es
akzeptiert keine Vorschau- oder Planoptionen.

Für einen bestätigten Auftrag verwenden App und MCP `recover` mit der
`journalId` aus `status` oder `diff`. Der Worker bindet die Operation an
diese ID. Der Job behält den Typ `stack.apply`. Ältere Supervisoren können
bei `apply` unbekannte Felder übergehen. Sie lehnen die neue Route mit 404 ab.
In diesem Fall den Supervisor aktualisieren. Kein erneuter Versuch über `apply`.

Bei `recover` ist die ID Pflicht, bei `apply` optional. Unbekannte Felder,
ungültige IDs sowie eine ID ohne genau eine aktive Option `resume` oder
`abort` führen zu HTTP 400. Das Feld heißt exakt `journalId`.

Die Projektion von `vm-config` enthält unter `networks` die für eine einzelne
Schnittstelle auswählbaren vmnet-Netze. `declaredNetworks` enthält zusätzlich
die im Stack deklarierten Docker-Bridges für die Netzwerkübersicht.

Stack-`id` ist ein stabiler Key (Default: Directory-Basename); Registry in SQLite.
Ist der Basename schon für ein anderes Verzeichnis vergeben, hängt der Supervisor
einen Hash des Pfads an, z. B. `shop-68835dd4640c`. Ein bereits bekanntes Verzeichnis behält seine ID. `vzctl stack
init`, `up`, `apply` und `down` ohne `--purge` registrieren ihr Verzeichnis selbst
über die RPC-Methode `stack.register`. Jede Änderung der Registry erscheint als
Event `stack.registry.changed`.
`DELETE /v1/stacks/{id}` entfernt auch die Source-Einstellungen des Stacks.

#### Git-Sources

`GET …/sources` liefert `autoApply`, `pausedUntil` (ISO-8601 oder `null`;
`4001-…` = bis auf Weiteres), `trustedHooksHash`, `pending` (`result`,
`reason`, `since`, `breaking[]`, `hooks_hash` oder `null`; `since` ist der
Zeitpunkt der Erfassung), `pollSeconds`,
`lastFetchAt`, `lastError`, `updateJobId`, `sources[]` und `hooks` wie
`vzctl stack sources status` (siehe [CLI-Contract](cli-contract-v1.md)),
`hooksHash` und `activeJob` (wie im Status-Bundle; Operation `sources.update`).
Ist ein Update-Job gerade fertig geworden, übernimmt der GET sein Ergebnis
sofort (`pending`, Event `update_finished` genau einmal) und stößt eine neue
Inspektion an. Die Schalter und der laufende Update-Job (`update_job_id`,
`update_job_started_at`, Schema v4) liegen in SQLite (`stack_sources`), nie in
der Stack-YAML. Kennt der Supervisor nach einem Neustart den gespeicherten Job
nicht mehr, endet er als `failed` mit Grund und Startzeit.

`PUT …/sources/settings` ändert nur gesendete Felder: `autoApply` (bool),
`pausedUntil` (ISO-8601, `"forever"` oder `null` = fortsetzen),
`trustedHooksHash` (64 Hex oder `null`), `dismissPending: true` verwirft ein
ausstehendes Update ohne Apply. Unbekannte Felder oder ungültige Werte → `400`.

`POST …/sources/update` startet `vzctl stack sources update` als Job mit dem
gespeicherten `trustedHooksHash`. `confirm: true` wendet auch breaking Pläne
an und führt die aktuellen Hooks aus. `trustHooks` (64 Hex) speichert vorher
den Hash der Hooks, die der Nutzer gesehen hat. Läuft schon ein Job des
Stacks → `409`.

Die Worktree-Routen gelten für deklarierte `path`-Sources am Wurzelverzeichnis
eines Git-Worktrees. Reset verwirft
vorgemerkte und lokale Änderungen an getrackten Dateien seit `HEAD` und
schützt die aktive `hypernetwork.config.yaml`. Branchwechsel verlangen einen
sauberen Worktree und dieselbe aktive YAML auf dem Zielbranch. Der temporäre
Checkout erscheint im Snapshot als `temporary_branch` und `return_branch`.
`fetch` kann weiter prüfen. `update` wartet bis zur Rückkehr. Sobald der
Watcher den temporären Checkout kennt, erhalten manuelle Update-Anfragen
`409 source_temporary_checkout`. Ein gleichzeitig aktiver
Stack-Vorgang oder Watcher-Lauf kann die Worktree-Aktion mit `409 source_busy`
abweisen.

Die Topologie-Editoren laden YAML und Layout einzeln. Jeder erfolgreiche Datei-GET liefert die unveränderten UTF-8-Bytes und einen starken `ETag` (SHA-256 dieser Bytes, 64 kleine Hex-Zeichen in Anführungszeichen). Bei fehlendem Layout liefert GET 404 mit `not_found` für die konkrete Datei. Für diesen Zustand lautet die Revision `missing`.

Zum Speichern sendet der Editor je Datei den neuen UTF-8-Inhalt als rohen Body an `PUT …/{config,diagram}/if-current?revision=…`. Die Revision stammt aus derselben geladenen Datei oder deren letzter eigener Bestätigung, ohne Anführungszeichen. Unter einem exklusiven `flock` prüft der Supervisor die aktuellen Bytes und ersetzt die Datei atomar. Bei abweichendem Stand liefert er `409 conflict`. Liegt der gesendete Inhalt bereits bytegenau vor, bestätigt er ihn erneut. Beide Erfolgsfälle liefern `{"ok":true,"revision":"<sha256>"}`. Eine fehlende oder ungültige Vorbedingung ergibt 400. YAML und Layout sind zwei Schreibvorgänge. Gelingt nur YAML, behält der Editor dessen neue Revision und meldet das ausstehende Layout.

Die Sperre liegt neben dem aufgelösten Ziel (`.<Dateiname>.lock`). CLI-Konfigurationsmutationen einschließlich `stack vm edit` verwenden dieselbe Sperre. Externe Editoren ohne Sperre können zwischen Prüfung und Ersetzen schreiben. Das bisherige PUT ohne Unterpfad bleibt für ältere Clients verfügbar und kann auch einen neueren Stand überschreiben. Neue Editoren können Dateien von älteren Supervisoren lesen. Zum Speichern benötigen sie den neuen Unterpfad und melden andernfalls das nötige Supervisor-Update.

Der Body von `PATCH …/vm-config/{project%2Fvm}` enthält `action`. Bei `create` heißen die Felder `from`, `disk`, `cpus`, `memory`, `roles` und optional `network`. Für bestehende VMs ist die zuletzt gelesene `revision` erforderlich. `resources` setzt `cpus` und `memory`, `replace` zusätzlich `from` und `disk`. `mount` erwartet den Volume-Schlüssel `source`, den Gastpfad `target` und `readOnly`. `unmount` erwartet `target`. `delete` entfernt die Deklaration. Der Worker prüft Projekt, Revision und das resultierende Dokument unter der Schreibsperre. Als Antwort liefert er die aktualisierte Projektion. Ein Stack-Apply ist eine gesonderte Aktion.

Für `create`, `resources` und `replace` ist zusätzlich `graphics` (Boolean)
zulässig. Ohne Angabe bleibt der bestehende Wert erhalten. Neue VMs starten
standardmäßig ohne Grafik.

### VMs

| Method | Path | Beschreibung |
|---|---|---|
| `GET` | `/v1/vms` | Runtime-Liste (+ optional Query) |
| `POST` | `/v1/vms` | Create via Worker |
| `GET` | `/v1/vms/{id}` | Inspect via Worker |
| `POST` | `/v1/vms/{id}/start` | Start |
| `POST` | `/v1/vms/{id}/display` | Natives Fenster des laufenden Helpers öffnen oder fokussieren |
| `POST` | `/v1/vms/{id}/stop` | Stop |
| `POST` | `/v1/vms/{id}/restart` | Restart (`stop --wait` + `start`) |
| `POST` | `/v1/vms/{id}/check-replacement` | Prüft Create-Body, versiegeltes Image und Disk-Größe vor dem Löschen. Keine Runtime-Mutation. |
| `POST` | `/v1/vms/{id}/stop-for-replacement` | Sendet SIGTERM an den bestätigten laufenden Helper. Body mit `instance_id`, `pid` und `helper_start_us` aus Inspect. |
| `POST` | `/v1/vms/{id}/delete-for-replacement` | Entfernt die bestätigte, gestoppte Instanz. Body `{"instance_id":"…"}` aus Inspect. |
| `GET` | `/v1/vms/{id}/logs/serial` | Bis zu 400 redigierte serielle Logzeilen aus dem Logverzeichnis des Supervisors |
| `GET` | `/v1/vms/{id}/stats` | Guest-Agent CPU/RAM/IOPS (`vm.agent.stats`) |
| `GET` | `/v1/vms/{id}/guest-services` | Named guest publishers (`vm.agent.services.list`) |
| `*` | `/v1/vms/{id}/guest-services/{name}/api/...` | Proxy onto the published loopback API (`services.http`; SSE via `services.stream`). Includes iwatch `POST /api/restart`. A body over the agent's 256 KiB cap returns `502` instead of a truncated `200`; read log tails from `/api/logs/sse?tail=N`. |
| `DELETE` | `/v1/vms/{id}?force=` | Delete/purge |
| `DELETE` | `/v1/vms/{id}/instance?instance_id=…&force=…` | Bestätigte Instanz löschen, `instance_id` erforderlich |
| `PATCH` | `/v1/vms/{id}` | Modify resources |
| `GET` | `/v1/vms/{id}/mounts` | Mounts |
| `POST` | `/v1/vms/{id}/mounts` | Add mount |
| `DELETE` | `/v1/vms/{id}/mounts/{tag}` | Remove mount |
| `GET` | `/v1/vms/{id}/systemd` | Guest systemd capability (`vm.agent.systemd.status`) |
| `GET` | `/v1/vms/{id}/systemd/units?type=&all=` | List units (`vm.agent.systemd.list`) |
| `GET` | `/v1/vms/{id}/systemd/units/{unit}` | Show unit (`vm.agent.systemd.show`) |
| `POST` | `/v1/vms/{id}/systemd/units/{unit}/start\|stop\|restart` | Control unit |

Die App bindet das Löschen über `/instance` an die im Dialog bestätigte Instanz.
Eine fehlende oder ungültige ID ergibt HTTP 400. Bei inzwischen ersetztem
Bundle liefert der CLI-Worker HTTP 200 mit `status: fail` und `exit_code: 3`.
Ältere Supervisoren kennen die Unterroute nicht. Ein Client darf nach einem
Fehler keine zweite Anfrage zum unbedingten Löschen senden.

`POST /v1/vms`, `POST …/check-replacement` und `PATCH /v1/vms/{id}`
akzeptieren `graphics` als optionalen booleschen Wert. Die Änderung gilt
beim nächsten VM-Start. Die Laufzeitliste enthält das aktive Feld `graphics`.

`POST /v1/vms/linux-desktop%2Fdesk/display` braucht keinen Body. Die Antwort
ist `200` mit `{"vm_id":"linux-desktop/desk","opened":true}`. Der Supervisor
leitet `vm.display.open` lokal an den laufenden Helper weiter. Er startet
keine VM und überträgt keine Bilddaten über HTTP. Fehlt eine laufende VM
mit Grafik, lautet die Antwort `400` mit `failed_precondition`.

Bei der bestätigten Ersetzung sendet der Client die vollständige VM-ID als einzelnes Segment (z. B. `east%2Fhost`) und die Instanz-ID aus dem bestätigten VM-Detail. Für eine laufende VM liefert Inspect zusätzlich `vm.pid` und `vm.helper_start_us` (Prozessstartzeit in Mikrosekunden seit der Unix-Epoche). Fehlt eines dieser Felder, bricht der Client vor dem Stop ab.

Für `stop-for-replacement` hält der Supervisor die Bundle-Sperre von der Manifestprüfung bis zum Signal. Unter der Sperre der Helper-Registry prüft er den laufenden Datensatz, seinen Bundle-Pfad, den Besitzer der Helper-Sperre und die Prozessidentität. Fehlende oder ungültige Bedingungen ergeben `400`, eine geänderte Instanz, ein anderer Helper oder eine belegte Bundle-Sperre `409`. Bei Erfolg bestätigt `200` den Signalversand mit `command: vm.stop-for-replacement`, `vm.state: stopping` und den drei geprüften Werten. Der Client wartet auf das Prozessende und prüft den Stillstand per Inspect. Bei einem Stopfehler oder einer unpassenden Quittung endet der Vorgang vor der Löschung. Ein älterer Supervisor ohne Unterroute liefert `404`.

Beim Löschen hält der Supervisor die Bundle- und Helper-Sperren bis zum Entfernen. Er prüft den tatsächlichen Bundle-Pfad, `managed-by=vzctl`, die VM-ID, `identity.instance_id` und den Stillstand des Helpers. Bei älteren Manifesten ohne `vm_id` gilt der vollständige Name auf dem Datenträger. Eine fehlende Instanz-ID verhindert den Ersatz.

`200` bestätigt `command: vm.delete-for-replacement`, `vm.id`, `vm.deleted: true` und `identity.instance_id`. Eine fehlende oder leere Bedingung ergibt `400`. Eine belegte Sperre, ein unklarer Zustand oder eine abweichende Identität ergibt `409` vor der Bereinigung. Bei einem Fehler im Edge-Abgleich bleibt das Bundle für einen erneuten Versuch erhalten. Bereits bereinigte Netz- und Portzuordnungen können dann fehlen. Alte Supervisoren antworten auf die Unterroute mit `404`. Der native Client bricht dann ab. Ein vorheriger regulärer Stop und eine bereits gespeicherte Stack-Deklaration bleiben wirksam. Für einzelne VMs gilt der separate DELETE-Vertrag. Ganze Stacks haben eine [eigene Löschvorschau](#stack-mit-vorschau-entfernen).

Die Sperre umfasst REST- und CLI-Worker, die lokale Apply-Bundleänderung und den Start-RPC einschließlich Netzwerk-Recovery. Supervisor und schreibende CLI müssen das gleiche Sperrprotokoll verwenden. Direkte Dateisystemeingriffe und ältere lokale CLI-Binaries liegen außerhalb dieser Garantie. Das Anlegen der Ersatzinstanz ist ein eigener Vorgang. Ein zwischenzeitlich belegter Name führt dort zum Fehler.

### Networks / Ports

| Method | Path | Beschreibung |
|---|---|---|
| `GET` | `/v1/nets` | Snapshot |
| `POST` | `/v1/nets` | Create |
| `DELETE` | `/v1/nets/{id}` | Delete by network ID |
| `POST` | `/v1/nets/{id}/attach` | Attach by network ID |
| `POST` | `/v1/nets/{id}/detach` | Detach by network ID |
| `GET`/`PUT` | `/v1/nets/default` | Default show/set |
| `GET` | `/v1/ports` | Port forwards |

Netzwerk-Snapshots enthalten additiv `networks[].id` und
`attachments[].network_id`. `name`/`network` bleiben die kurzen Namen;
`project` beschreibt den Projektkontext. Clients verwenden die ID für
Zuordnung und Aktionen und zeigen das Projekt im Löschdialog an. Eine ID mit
Slash wird vollständig als einzelnes Pfadsegment kodiert, beispielsweise
`/v1/nets/controller-lab%2Flan`; der Server trennt Segmente vor dem Dekodieren.
Bei einem Netz mit `project` sendet DELETE zusätzlich
`?project=controller-lab`, damit auch bestehende kurze Runtime-IDs eindeutig
dem Eigentümer zugeordnet werden.
`GET /v1/nets/default` ergänzt die aufgelöste ID. Alte Antworten ohne ID dürfen
nur bei eindeutigen Namen aufgelöst werden; ein globales Default-Netz darf
kein gleichnamiges Projektnetz markieren. Bei Mehrdeutigkeit bleiben
destruktive Aktionen gesperrt.

### Images

| Method | Path | Beschreibung |
|---|---|---|
| `GET` | `/v1/images` | List |
| `POST` | `/v1/images/{alias}/pull` | Pull → Job |
| `POST` | `/v1/images/{alias}/bake` | Bake → Job; Body `{ "tag": "v1", "force"?: true }` |
| `POST` | `/v1/images/{alias}/seal` | Seal → Job; Body `{ "tag": "v1", "force"?: true }` |
| `POST` | `/v1/images/{alias}/rebake` | Rebake+Seal → Job; Body `{ "tag": "v1" }` |

### Docker

| Method | Path | Beschreibung |
|---|---|---|
| `GET` | `/v1/projects/{project}/containers` | `docker ps` |
| `GET` | `/v1/projects/{project}/containers/{id}` | Inspect |
| `POST` | `…/start\|stop\|restart` | Lifecycle |
| `POST` | `/v1/projects/{project}/containers` | Run with required `image`, optional `name`, and string arrays `env`, `ports`, `volumes`, `cmd`. Each command element is a separate guest argument. |
| `DELETE` | `/v1/projects/{project}/containers/{id}` | Gestoppten Container löschen; `?force=true` auch einen laufenden. Volumes bleiben |
| `GET` | `/v1/projects/{project}/containers/{id}/logs` | `summary.logs`: die letzten `?tail=` Zeilen (1–5000, Default 500) mit Zeitstempel |
| `GET` | `/v1/projects/{project}/images` | `summary.images` |
| `POST` | `/v1/projects/{project}/images/pull` | Body `{ "image": "redis:7" }` → Job `docker.image.pull` |
| `DELETE` | `/v1/projects/{project}/images/{ref}` | Unbenutztes Image löschen; `ref` prozentkodiert |
| `POST` | `/v1/projects/{project}/images/prune` | Images ohne Tag löschen, die kein Container nutzt |
| `GET` | `/v1/projects/{project}/volumes` | `summary.volumes` |
| `POST` | `/v1/projects/{project}/volumes` | Body `{ "name": "data" }` |
| `DELETE` | `/v1/projects/{project}/volumes/{name}` | Unbenutztes Volume **samt Daten** löschen |

Die `GET`-Routen lesen mit `--no-start`: Die Default-Docker-VM (Projekt
`default`) wird dafür weder gestartet noch als benutzt gezählt; ist sie
gestoppt, kommt `exit_code` 24. Alle anderen Routen bringen sie wie die CLI hoch.
Lehnt Docker etwas ab (z. B. ein benutztes Volume), antwortet die Route mit
`200`, `status: "fail"` und dem Grund in `summary.message`.

Die Felder der Images und Volumes stehen in
[`cli-contract-v1.md`](cli-contract-v1.md#vzctl-docker). Einen Weg, alle
unbenutzten Volumes auf einmal zu löschen, gibt es bewusst nicht.

`GET /v1/projects/{project}/containers` liefert das Envelope von
`vzctl docker ps --all --no-start --format json`; jede Zeile in `summary.containers` trägt
zusätzlich ihre Herkunft (aus den Container-Labels):

| Feld | Wann | Bedeutung |
|---|---|---|
| `source` | immer | `stack` (`vzctl.dev/managed=true`, aus `vms.*.containers`), `compose` (`com.docker.compose.project` gesetzt) oder `manual` |
| `composeProject` | `compose` | Compose-Projektname; für Stack-Compose-Dateien `{vm}-{Dateiname ohne Endung}` |
| `service` | `compose` | Compose-Service |
| `builtFrom` | `stack` mit `build` | Build-Kontext relativ zur Config (`vzctl.dev/build-context`) |

Die Felder sind additiv: Clients ignorieren unbekannte `source`-Werte bzw.
behandeln sie wie `manual`. Container, die vor diesem Feld ohne Build-Label
gestartet wurden, bekommen `builtFrom` erst beim nächsten Recreate.

### Host / Doctor / MCP / Certs / DNS / OIDC

| Method | Path | Beschreibung |
|---|---|---|
| `GET` | `/v1/doctor` | Doctor report |
| `POST` | `/v1/services/edge/restart` | Restart `com.vzctl.edge` LaunchAgent |
| `GET` | `/v1/mcp` | MCP server status (`vzctl mcp status`: `mcp.url`, `listen`, `protocol_version`, `service`, `token_count`) |
| `PUT` | `/v1/mcp/service` | Genau `{"enabled":true}` oder `{"enabled":false}`, sonst `400`. Startet oder stoppt nur den HTTP-LaunchAgent und speichert die Wahl. Antwort ist das CLI-Envelope von `services start` bzw. `services stop` für `mcp`. Der Client liest den tatsächlichen Zustand wieder mit `GET /v1/mcp`. |
| `GET` | `/v1/mcp/tokens` | `tokens[]{id,name,scope,created_unix,stack_id?,project?,stack_path?,expires_unix?}` ohne Geheimnis oder Hash. Enthält auch abgelaufene Einträge. |
| `POST` | `/v1/mcp/tokens` | Pflichtfelder `name` und `scope` (`read`, `control`, `admin`). Bei `read` optional `stackId` und/oder `ttlSeconds`. Metadaten unter `token` und einmalig `token.secret`. |
| `POST` | `/v1/mcp/tokens/restricted` | Wie oben, mindestens eine Grenze ist Pflicht. Für Clients mit unbekannter Supervisor-Version zwingend diese Route nutzen. |
| `DELETE` | `/v1/mcp/tokens/{id}` | Widerruf über die Token-ID (`[a-z0-9_]{1,32}`, sonst `400`). Antwort `token.id` und `summary.changed=true`. |
| `POST` | `/v1/certs/ca/init` | Init CA |
| `POST` | `/v1/certs/ca/install` | Install into Keychain (elevated path) |
| `GET` | `/v1/certs/fingerprint` | CA fingerprint |
| `GET` | `/v1/dns/status` | DNS health |
| `POST` | `/v1/dns/bind-helper` | Install bind helper |
| `POST` | `/v1/dns/resolver` | Install macOS `/etc/resolver` (`config` and/or `project`) |
| `DELETE` | `/v1/dns/resolver` | Uninstall resolver (query/body: `config` and/or `project`) |
| `GET`/`PUT` | `/v1/oidc/uplink` | Host OIDC uplink |
| `GET` | `/v1/docker/default` | Envelope von `vzctl docker default status`; zusätzlich `summary.controller` = `{lastStatus, lastAttemptAt}` des periodischen Wartungslaufs (`null` vor dem ersten Lauf; s. Event `docker.default.status.changed`) |
| `POST` | `/v1/docker/default/{ensure,maintain,stop}` | Job `docker.default.{action}` → `202 {jobId}`; nur ein Default-VM-Job gleichzeitig (sonst `409`). `maintain` nimmt optional `{"now": true, "dryRun": true}` |
| `GET`/`PUT` | `/v1/docker/default/config` | Einstellungen der Default-Docker-VM. `GET` = Envelope von `vzctl docker default config show` (`settings` wirksam, `overrides` = in der Datei gesetzte Schlüssel), `PUT` = JSON- oder YAML-Body an `… config replace --stdin`; ungültig → Envelope mit `exit_code` 3, Datei unverändert |
| `GET` | `/v1/storage` | Envelope von `vzctl storage status` ([`storage-v1.md`](storage-v1.md)) |
| `POST` | `/v1/storage/default` | Job `storage.default` → `202 {jobId}`. Body `{"volume", "migrate"?}`; `migrate: true` zieht Images und VMs mit um |
| `POST` | `/v1/storage/stacks/{stack}` | Job `storage.move` → `202 {jobId}`. Body `{"volume"}` (`internal`, `default` oder Volume). Nur ein Storage-Job gleichzeitig (sonst `409`) |
| `GET` | `/v1/oidc/status` | OIDC status |
| `PUT` | `/v1/projects/{project}/oidc/secret` | Project OIDC secret (`{project}`: `[A-Za-z0-9][A-Za-z0-9._-]{0,62}`, kein `..`; sonst `400`) |
| `GET` | `/v1/projects/{project}/oidc/secret/capabilities` | Read-only. Antwort `{"staging":1}` für die gemeinsame Speicherung mit der Projekt-YAML. |
| `POST` | `/v1/projects/{project}/oidc/secret` | Befüllt eine vom lokalen Editor reservierte Ersatzdatei. JSON-Body `{slot, content}`, Antwort `{slot}`. |
| `POST` | `/v1/host/reboot` | Request host reboot (osascript) |

### MCP-Lesetoken mit Einschränkung erstellen

```http
POST /v1/mcp/tokens/restricted HTTP/1.1
Content-Type: application/json

{"name":"lab-debug","scope":"read","stackId":"lab","ttlSeconds":3600}
```

`stackId` bezeichnet den Eintrag aus `GET /v1/stacks`. Der Supervisor vergibt
beim Übergang auf SQLite-Schema v5 für jeden vorhandenen Eintrag eine eigene
`registrationId`. Die CLI prüft die Zuordnung beim Anlegen. `ttlSeconds` muss
eine JSON-Ganzzahl von 1 bis
4294967295 sein. Ab `expires_unix` (Unix-Sekunden) endet der Zugriff.
Unbekannte Felder, falsche Typen, fehlende Pflichtfelder, führendes `-` in
Name oder ID und Grenzen für andere Scopes führen zu `400`. Die drei
Token-Operationen liefern ein CLI-Envelope mit HTTP `200`. Bei fachlichen
Fehlern `status` und `exit_code` beachten. Ältere Supervisoren ignorieren
neue Felder auf `/tokens`. Bei `404` auf `/restricted` aktualisieren und
die eingeschränkte Anfrage beibehalten.

### Projekt-Secret speichern

Das einfache `PUT` veröffentlicht den UTF-8-Body (`text/plain`) mit atomarem Rename als `projects/{project}/oidc/uplink-secret`. Die neue Datei hat ab dem Anlegen Modus `0600`. Secret-Inhalte werden ausschließlich im Request-Body übertragen.

Der native Editor fragt vor dem ersten Schreibzugriff die Capability ab. Unter der CLI-Projektsperre vergleicht er die YAML mit dem beim Öffnen gelesenen Stand und bereitet die neue YAML vor. Er reserviert eine leere `0600`-Datei namens `.vzctl-oidc-{UUID}` im Secret-Verzeichnis von `spec.project`. Der `POST` öffnet diese Datei relativ zum Projektverzeichnis, prüft Eigentümer, Modus, Dateityp, Linkanzahl und leeren Inhalt und bestätigt die UUID nach dem Schreiben. Client und Supervisor benötigen dafür dasselbe State-Verzeichnis.

Nach der Bestätigung prüft der Editor die YAML erneut und veröffentlicht Secret und YAML. Die Secret-Veröffentlichung teilt sich die Sperre mit dem einfachen `PUT`. Scheitert der YAML-Rename, stellt der Editor die frühere Secret-Datei wieder her oder entfernt die neu angelegte Datei. Bleibt die Bestätigung aus, verwirft er die Ersatzdateien. Ein leeres Secret-Feld und das Entfernen eines Overrides behalten das bestehende Secret.

## Compatibility

Innerhalb von v1 nur additive Änderungen. Breaking Changes brauchen `/v2`.
Clients müssen unbekannte JSON-Felder ignorieren.

Stack-/Image-/Doctor-/Docker-Ops werden in v1 über einen Supervisor-internen
`vzctl`-Worker ausgeführt (JSON-Envelope). Runtime-Ops (`vm`/`net`/`dns`/`port`)
gehen direkt an die bestehenden Supervisor-Handler.

### Interne JSON-RPC-Agent-Route

`vm.agent.ca_inject` ist eine additive lokale JSON-RPC-Route für Apply. Params:
`{vm_id,pem,fingerprint,name?}`. Der Supervisor verlangt einen laufenden Helper
und leitet als `agent.ca_inject` weiter; Erfolg liefert mindestens
`{installed:true,fingerprint,name}`. Helper-, Agent-, Installations- und
Verifikationsfehler werden als Fehler an den Aufrufer zurückgegeben.

`vm.agent.stats` ist analog: Helper leitet `agent.stats` weiter (CPU/RAM/IOPS).

## Status-Bundle, Debug und Jobs (2026-10)

`GET /v1/stacks/{id}/status` enthält neben dem Prozessinventar `sections.health`:
das unveränderte `stack.status`-Envelope aus der CLI. `summary.health` ist
`ok|degraded|critical`; ein Nichtnull-Exitcode löscht die Diagnosedaten nicht.
Prozessphase `running` und Health `degraded` sind gleichzeitig möglich. Eine
fehlgeschlagene Erhebung ist `unknown`, niemals implizit gesund. Nicht
konfiguriertes OIDC wird als `enabled:false,status:disabled` dargestellt.
Die OIDC-Abfrage verwendet ausschließlich `stack.project` aus dem CLI-Bericht.
Fehlt die Kennung, bleibt die Sektion unverfügbar. Bei der Zuordnung von
Stack-VMs zählt die volle Laufzeit-ID einschließlich Projekt.

`sections.apply` ergänzt den gespeicherten unvollständigen CLI-/UI-Vorgang aus
dem vorhandenen `stack.inspect`-Datenmodell. Die Zuordnung benutzt die
kanonische Stack-ID aus `stack.status` oder `diff`. Liefern beide verschiedene
IDs, bleibt das Journal bis zur nächsten konsistenten Abfrage unbekannt.
Die ID des UI-Verzeichniseintrags spielt dabei keine Rolle. Bei erfolgreicher
Erhebung enthält `data` die `stack_id`, `journal` und `lease`; `journal:null`
bedeutet keinen unvollständigen Vorgang. Ein Journal enthält ausschließlich
`id`, `generation`, `status`, `step`, `mode`, `purge`, `error` (maximal 4096 Zeichen) und
`updated_at`; Payload und Ressourcen werden nicht veröffentlicht. Die Lease
enthält `holder` und `expires_at`. Fehlende Identität oder Erhebungsfehler liefern
`ok:false,data:null`. Bei `mode: down` zeigt `purge: true` eine endgültige Löschung
an. Bei fehlender Information bleibt `purge` null. Die Betriebsseite zeigt Ursache und Schritt auch nach
Neustart und verwendet den bestehenden expliziten Resume-/Abort-Pfad.
Aktive oder unlesbare Leases sperren diese UI-Aktionen; der Server prüft bei
jeder Mutation erneut. Das Lesen löst weder Resume noch Abort aus.

`observed_at` ist der Erhebungszeitpunkt. Karten-/Detailabfragen teilen einen
maximal 15 Sekunden gültigen Snapshot; YAML-Änderungen, REST-Mutationen sowie
VM-, Apply- und Storage-Events invalidieren ihn. Journal und Lease werden bei
jeder Abfrage frisch gelesen. Fehlgeschlagene Collections werden nicht gecacht. Das ersetzt
keine Events und ist keine Zusage einer verzögerungsfreien Zustandsanzeige.

Debug-Quellen: `GET /v1/stacks/{id}/debug/sources` (optionaler Query `type`);
`/debug/sources/list` bleibt kompatibler Alias. Doctor: `GET .../debug/doctor`.
SQL: `POST .../debug/postgres/query` bzw. `mysql/query` mit `sql` und optional
`source`, `maxRows`, `timeoutMs`. Unbekannte Routen liefern 404.

Jobs: `POST /v1/jobs/{id}/cancel` fordert CLI-Abbruch an. Bereits angewendete
Ressourcen werden nicht zurückgerollt; ein Apply-Journal bleibt für Recovery
sichtbar. Höchstens vier aktive Jobs; Überlast liefert HTTP 429. Bis zu 32 Jobs
werden im RAM aufbewahrt. Nach Supervisor-Neustart ist der Job-Speicher leer;
Apply-Journale in SQLite bleiben erhalten. stdout ist auf 1 MiB, stderr-Tail auf
256 KiB, einzelne Logzeilen auf 4 KiB begrenzt. Grenzen führen zu expliziten
Fehlern bzw. gekennzeichneter Kürzung. Sync-CLI-Aufrufe haben 60 Sekunden,
Hintergrundjobs zwei Stunden Zeitlimit.
