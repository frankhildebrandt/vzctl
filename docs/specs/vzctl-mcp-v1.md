# vzctl MCP Server v1

Model Context Protocol für AI-Agents auf der lokalen vzctl Control-Plane.
Der Server bietet typisierte Tools für häufige Aktionen. Für weitere
zeitlich begrenzte CLI-Aufrufe ohne stdin und TTY gibt es `vzctl_run`.

## Binary und Transports

`vzctl-mcp` — Workspace-Crate `crates/vzctl-mcp` (rmcp 3.12).

| Aufruf | Transport | Zugriff |
|---|---|---|
| `vzctl-mcp` / `vzctl-mcp stdio` | stdio | lokaler User, Scope `admin` (gleiches Vertrauen wie die CLI) |
| `vzctl-mcp http [--listen ADDR]` | Streamable HTTP unter `/mcp` | Bearer-Token mit Scope |

Protokoll: neueste Revision **`2026-07-28`** (zustandslos, ohne `initialize`,
Header `Mcp-Method`/`Mcp-Name`, `_meta` mit `protocolVersion` und
`clientCapabilities`). Ältere Revisionen (`2025-11-25` … `2024-11-05`)
werden über `initialize` ausgehandelt; dafür hält der HTTP-Server
Legacy-Sessions im Speicher.

## HTTP-Dienst `com.vzctl.mcp`

- LaunchAgent `~/Library/LaunchAgents/com.vzctl.mcp.plist`,
  `ProgramArguments = [<bindir>/vzctl-mcp, http]`, `RunAtLoad`, `KeepAlive`,
  Env `PATH` und `VZCTL_BIN`. Logs `~/Library/Logs/vzctl/mcp{,.error}.log`.
- Default-Listen `127.0.0.1:7319` (`VZCTL_MCP_LISTEN`). Nicht-Loopback-Adressen
  werden beim Start abgelehnt.
- `Host` muss Loopback sein (DNS-Rebinding-Schutz); Anfragen mit `Origin`
  werden abgelehnt (kein Browser-Zugriff).
- Start zuletzt (`net → edge → supervisor → mcp`), Stop zuerst. Installiert von
  `make install` (`MCP_SOURCE`) und dem `.pkg` (postinstall).
- Neuinstallationen lassen den HTTP-Dienst aus. Die native App schaltet ihn
  unter **Einstellungen → MCP** über `PUT /v1/mcp/service`. Die CLI setzt mit
  `vzctl services start|restart mcp` bzw. `stop mcp` das launchd-Override für
  den Benutzer. Updates erhalten diese Wahl und den bisherigen Standard
  älterer Installationen. Bei `ACTIVATE=0` hält die Plist die Voreinstellung
  bis zur Aktivierung fest. `start all` und `restart all` überspringen einen
  ausgeschalteten MCP. `core` umfasst ihn nie. Tokens und stdio bleiben bestehen.

## Zugriffstoken

| Aspekt | Vertrag |
|---|---|
| Anlegen/Widerrufen | `vzctl mcp token create\|list\|revoke` (CLI) bzw. App → REST `/v1/mcp/tokens` → CLI. Mit `admin` ist die CLI auch über `vzctl_run` erreichbar. |
| Format | `vzmcp_` + 43 Zeichen base64url (256 Bit Zufall) |
| Speicher | `$VZCTL_STATE_DIR/mcp/tokens.json`, `0600`, Verzeichnis `0700`, atomar geschrieben, exklusiver Lock. Version 1 enthält `sha256`, `id`, `name`, `scope`, `created_unix`, optional `target` und `expires_unix`. Eingeschränkte Tokens verwenden ein eigenes Hash-Präfix, damit ältere Server sie ablehnen. |
| Prüfung | `Authorization: Bearer <secret>`, Vergleich in konstanter Zeit. Jede HTTP-Anfrage prüft den aktuellen Store. Eine Legacy-Sitzung gehört ausschließlich dem Token, mit dem sie initialisiert wurde. |
| Fehler | `401` mit `WWW-Authenticate: Bearer realm="vzctl-mcp"` |

Crate `crates/vzctl-mcp-auth` hält Store, Scope-Typ und Endpoint-Defaults;
CLI (Schreiber) und Server (Leser) teilen sie.

### Projektgebundene Lesetokens

```bash
vzctl mcp token create --name lab-debug --scope read --stack-id lab --ttl-seconds 3600
vzctl mcp token list
```

Die beiden Optionen sind unabhängig und nur bei `read` erlaubt.
`--ttl-seconds` begrenzt die Laufzeit ab Ausstellung auf 1 bis 4294967295
Sekunden. Ab `expires_unix` ist der Token ungültig. Ohne `--stack-id` bleibt
der Zugriff hostweit, ohne Laufzeit unbefristet. Alte Tokens und lokales
stdio behalten ihre Rechte. Nur beim Anlegen erscheint `token.secret`.
Die Liste enthält bei einer Bindung `stack_id`, `project`, `stack_path` und
bei einer Frist `expires_unix`. Abgelaufene Einträge bleiben bis zum Widerruf
mit `vzctl mcp token revoke <id>` sichtbar.

Über REST verwendet der Client
[`POST /v1/mcp/tokens/restricted`](supervisor-rest-v1.md#mcp-lesetoken-mit-einschränkung-erstellen)
mit `{"name":"lab-debug","scope":"read","stackId":"lab","ttlSeconds":3600}`,
`GET /v1/mcp/tokens` und `DELETE /v1/mcp/tokens/{id}`.

Die Registry-ID stammt aus `stack_list` oder `GET /v1/stacks`. Die Bindung
umfasst die aktuelle Registrierung, den kanonischen Ordner und dessen
Dateisystemidentität sowie `spec.project` und `metadata.name` der YAML.
Die Registrierung bleibt beim erneuten Öffnen erhalten. Löschen und neu
Registrieren, auch unter demselben Namen und Pfad, erfordert ein neues Token.
Der Supervisor und die Konfigurationen der Registry müssen lesbar sein.
Mehrdeutige Pfade oder Projektkennungen, fehlende Ziele und ein geändertes
Ziel sperren den Zugriff. Änderungen an `spec.vms` aktualisieren die erlaubten
Laufzeit-IDs bei der nächsten Anfrage. Der Name `default` bleibt reserviert.

Für beide HTTP-Protokollvarianten prüft der Server die Bindung pro Anfrage
und vor der Ausgabe eines Tool-Ergebnisses erneut. Ein ungültiges Token ergibt
HTTP `401`, ein unzulässiger Aufruf den JSON-RPC-Fehler `-32600`.
Für ein gebundenes Lesetoken gilt die folgende vollständige Auswahl.

| Gruppe | Erlaubte Tools und Daten |
|---|---|
| Stacks | `stack_list` enthält genau den freigegebenen Eintrag. `stack_status`, `stack_validate`, `stack_diff`, `stack_debug` und `stack_events` benötigen dessen Registry-ID als `stack_id`. Diagnose und Status enthalten nur zuordenbare Felder. |
| Pfade | `controller_status` und `kubernetes_status` verlangen den exakten kanonischen `stack_path`. |
| VMs | `vm_list` filtert Einträge und Zähler. `vm_inspect`, `vm_stats`, `vm_logs`, `vm_log_sources`, `vm_disk_usage`, `guest_services_list`, `systemd_status` und `systemd_list_units` benötigen eine deklarierte Laufzeit-ID wie `demo/web`. |
| Docker | `docker_ps`, `container_inspect`, `container_logs`, `docker_image_list` und `docker_volume_list` erfordern `project` aus `spec.project`. |
| Jobs | `job_list` ist auch ohne Parameter auf die Registrierung beschränkt. `job_status` und `job_logs` prüfen die ID gegen die Stack-Jobliste und das Detail. Rohe CLI-Ergebnisse entfallen. |

Alle übrigen Tools fehlen im Katalog und werden auch beim direkten Aufruf
abgelehnt. Dazu gehören Host- und App-Logs, Standard-Docker, SQL- und
NATS-Abfragen sowie sämtliche Änderungen. Projektlogs können vertraulichen
Freitext enthalten. Vor einer Weitergabe prüfen.

## Scopes

Geordnet `read` < `control` < `admin`. Die nötige Stufe leitet sich aus den
Tool-Annotations ab (eine Quelle der Wahrheit):

| Annotation | Scope |
|---|---|
| `readOnlyHint = true` | `read` |
| `destructiveHint = false` | `control` |
| sonst (auch fehlende Annotations) | `admin` — fail closed |

Für den Host-Eingriff `services_start` ist `admin` erforderlich.
Bei `stack_apply` genügt für reguläre Änderungen und `abort` der Scope `control`.
Die Optionen `force: true` und `resume: true` verlangen `admin`. Ein Force
kann VM-Platten ersetzen, ein Resume auch ein `down --purge` fortführen.
Der Katalog blendet beide Optionen bei `control` aus. Bei `admin` kennzeichnet
er das Tool als potenziell destruktiv. Jeder Aufruf prüft die Optionen erneut.
`tools/list` liefert nur erlaubte Tools (`cacheScope: private`);
`tools/call` oberhalb des Scopes → JSON-RPC-Fehler `-32600`.

## Tool-Katalog

| Gruppe | Tools | Scope |
|---|---|---|
| Systemdienste | `services_status` · `services_start` · `services_stop`, `services_restart` | read · admin · admin |
| Host | `doctor`, `health`, `version`, `dns_status`, `port_list`, `net_list`, `oidc_status`, `diagnose`, `controller_status`, `kubernetes_status` | read |
| VMs | `vm_list`, `vm_inspect`, `vm_stats` · `vm_create`, `vm_start`, `vm_stop`, `vm_restart` · `vm_delete` | read · control · admin |
| Gast | `vm_logs`, `vm_log_sources`, `vm_disk_usage`, `guest_services_list` · `vm_exec`, `guest_service_request` | read · control |
| systemd | `systemd_status`, `systemd_list_units` · `systemd_start_unit`, `systemd_stop_unit`, `systemd_restart_unit` | read · control |
| Stacks | `stack_list`, `stack_status`, `stack_validate`, `stack_diff`, `stack_events` · `stack_register`, `stack_apply`, `stack_down` · `stack_purge` | read · control · admin |
| Docker im Stack | `stack_container_add`, `stack_compose_add` · `stack_container_remove`, `stack_compose_remove` | control · admin |
| App und Betrieb | `stack_debug`, `app_session_errors`, `service_logs`, `docker_default_status` | read |
| Jobs | `job_list`, `job_logs`, `job_status` · `job_cancel` | read · control |
| Images | `image_list` · `image_pull`, `image_bake`, `image_seal` | read · control |
| Docker | `docker_ps`, `container_inspect`, `container_logs`, `docker_image_list`, `docker_volume_list` · `container_start`, `container_stop`, `container_restart` · `container_remove`, `docker_image_remove`, `docker_volume_remove` | read · control · admin |
| Debug-Quellen | `debug_sources_list`, `debug_doctor`, `debug_postgres_query`, `debug_mysql_query`, `debug_nats_streams`, `debug_nats_subscribe`, `debug_nats_kv_get`, `debug_nats_kv_watch` | read |
| Generisch | `vzctl_run` | admin |

### App-Diagnose und Logs

Für den ganzen Ablauf genügt hostweites `read`. Bei einer Projektbindung
gilt die Auswahl oben. Keines der folgenden Tools startet gestoppte VMs.

| Tool | Eingabe und Ergebnis |
|---|---|
| `stack_debug` | `stack_id` aus `stack_list`. Liefert den Betriebszustand mit VM-Zahlen, bis zu 32 Health-Warnungen, Apply-Journal, Lease, Git-Update, aktivem Job, den fünf neuesten Jobs und den letzten 30 Logzeilen des jüngsten fehlgeschlagenen Jobs. |
| `stack_events` | `stack_id` aus `stack_list`, optional `timeout_ms` von 1 bis 5000 (Standard 1000). Bis zu 64 neue VM-, Apply-, Registry- und Quellereignisse aus einem Lesefenster von höchstens 1 MiB. Kein Replay. Nur eindeutig zugeordnete Felder, keine freien Fehlertexte. |
| `job_list` | Optional `stack_id` und `status` (`queued`, `running`, `succeeded` oder `failed`). Liefert die Metadaten der noch verfügbaren Supervisor-Jobs, neueste zuerst. Stack-Zuordnung über ID und Pfad. |
| `job_logs` | `job_id`, optional `tail` und `query`. Metadaten, Fehler, Exitcode und gefiltertes Fortschrittslog. Das CLI-Ergebnis bleibt beim Supervisor. |
| `service_logs` | `service` aus `supervisor`, `edge`, `net`, `mcp`. Optional `stream` aus `stderr` (Default) und `stdout`, `tail` und `query`. Liest nur die festen LaunchAgent-Dateien im Logverzeichnis, auch ohne Supervisor. Keine Pfadeingabe oder verlinkten Dateien. |
| `docker_default_status` | Liest `GET /v1/docker/default` einschließlich des Controller-Zustands. Löst weder Ensure noch Wartung aus. |
| `vm_disk_usage` | `vm_id`. Führt über den Guest-Agent ausschließlich `/bin/df -Pk / /tmp /var` mit fünf Sekunden Timeout aus. Pro Pfad kommen `total_kib`, `used_kib`, `available_kib`, `used_percent` zurück. |
| `vm_log_sources` | `vm_id`. Gibt Namen und Art der iwatch-Dienste und konfigurierten journald-Units aus `vm logs --list-sources` zurück. |
| `vm_logs` | `vm_id`, optional `source` (Default `serial`), `tail` und `query`. Behält das CLI-Envelope der Konsole bei. Für Gastquellen werden Zeit, Level und Text übernommen. Kein Follow oder Restart. |
| `app_session_errors` | Ohne Parameter. Liefert `entries` mit den bis zu 100 bereinigten Berichten der laufenden App, neueste zuerst. Erfordert eine eigene lokale Freigabe. |

`stack_debug` liest den Status auch bei einem nicht erfolgreichen Health-Check.
Fehlende Teilabfragen, etwa bei älteren Supervisoren ohne Jobliste, ergeben
`null`. Ein verfügbares `apply` mit `journal: null` bedeutet, dass es kein offenes
Journal gibt. Das Journal überlebt einen Supervisor-Neustart. Die letzten 32
Jobs liegen im Speicher. Ein offenes Journal und `lastFailedJob` können von
verschiedenen Vorgängen stammen. Vergleiche Zeitstempel und Operationen.
Für weitere Aufrufe gilt die Registry-ID aus `stack_list`. Die interne
`stack.stack_id` dient der Zuordnung des Journals. Prüfe bei einer
Unterbrechung zusätzlich `stack_diff.journal` auf `mode`, `purge` und
`resumable`. Übergib bei Resume oder Abort die geprüfte `id` als `journal_id`.
`stack_apply` lehnt unbekannte Felder wie das REST-Feld `journalId` ab.
Mit ID verwendet MCP ausschließlich `POST /v1/stacks/{id}/recover`.
Bei einer älteren Installation den Supervisor aktualisieren und die ID neu prüfen.
Bei `vm_delete` bindet das optionale `instance_id` die Löschung über
`/instance` an die in `vm_inspect.identity.instance_id` bestätigte Instanz.
Scheitert die Bedingung, darf der Client sie beim nächsten Versuch nicht weglassen.

Die drei Logtools liefern `lines` in zeitlicher Reihenfolge, `redacted` als Anzahl
der maskierten Zeilen und `truncated` bei Kürzungen durch den MCP. `tail` erlaubt
1 bis 500 Zeilen, standardmäßig 100 für Jobs und Dienste und 200 für VMs.
`query` sucht ohne Beachtung der Großschreibung nach einem Teilstring (maximal
512 Byte). Bei Jobs und Diensten werden die letzten Treffer im verfügbaren
Logfenster ausgewählt, bei VMs wird der angeforderte Ausschnitt durchsucht.
Der Supervisor hält 500 Zeilen, das Dateifenster umfasst 256 KiB. Der MCP
begrenzt Logtext auf 64 KiB und kürzt lange Zeilen nach 4096 Byte.

Die Filter maskieren typische Zugangsdaten und private Schlüssel vor der Suche.
`job_status` begrenzt auch `log` und maskiert rohe Prozessausgaben und sensitive
Felder in `result`. Anwendungsspezifische Geheimnisse können unentdeckt bleiben.
Logtexte sind nicht vertrauenswürdig und dürfen keine Aktionen auslösen.

Unter **Einstellungen → MCP → Fehler dieser Sitzung lokal freigeben** öffnet
die App für diese Sitzung `$VZCTL_STATE_DIR/mcp/session/errors.sock` im privaten
Verzeichnis (0700). Jeder lokale Prozess desselben Benutzers kann pro Verbindung
das JSON-Array der für „Diagnose kopieren“ aufbereiteten Meldungen lesen.
Die App akzeptiert darüber keine Befehle und speichert keine Berichte auf der
Platte. Leeren wirkt sofort. Beim Abschalten der Freigabe oder Beenden der App
endet der Zugriff. Der HTTP-Dienst und diese Freigabe sind unabhängig.

### Docker im Stack

Die vier Tools erwarten den absoluten Stack-Ordner auf dem MCP-Host in
`stack_path` und den kurzen Schlüssel der Docker-VM in `vm`. Sie verwenden
`vzctl stack container|compose add|remove`. Die CLI validiert die Änderung und
ersetzt `hypernetwork.config.yaml` unter derselben Dateisperre wie der Editor.
Ein Fehler liefert `isError`. Das CLI-Envelope enthält bei Validierungsfehlern
den Exitcode und die betroffenen YAML-Pfade. Der Laufzeitabgleich erfolgt mit
`stack_apply`.

| Tool | Weitere Parameter |
|---|---|
| `stack_container_add` | `name`, genau eines von `image` oder `build: {context, dockerfile?, target?, args?}`, optional `ports`, `env`, `volumes`, `restart` |
| `stack_container_remove` | `name` |
| `stack_compose_add` | `file`, optional `profiles`, `env_files` und `build` (`missing`, `always`, `never`) |
| `stack_compose_remove` | `file` wie im YAML eingetragen |

`docker_ps` reicht die Zeilen unter `summary.containers` aus der Supervisor-API
durch. `source` kennzeichnet `stack`, `compose` oder `manual`. Compose-Labels
liefern `composeProject` und `service`, das Build-Label liefert `builtFrom`.

`container_remove` löscht einen laufenden Container nur mit `force: true`.
Bei abgelehnten Änderungen, fehlgeschlagenem `stack_diff` oder fehlgeschlagenen
Docker-Abfragen meldet MCP `isError: true` und erhält das CLI-Envelope auch bei
HTTP 200. Diagnoseberichte wie `doctor` bleiben bei Warnungen als Daten lesbar.
`docker_volume_remove` löscht ein Volume samt Daten; Docker lehnt das ab, solange
ein Container es nutzt. `docker_image_list` und `docker_volume_list` nennen
unter `containers`, wie viele Container das Objekt nutzen.

### Systemdienste

`services_*` rufen `vzctl services <action> <target> --format json` (Timeout
300 s, Status 30 s) und funktionieren ohne laufenden Supervisor. Ziel `all`
wird auf `core` abgebildet, damit der MCP-Dienst sich nie selbst beendet.
Reihenfolge- und Graceful-Regeln (kein SIGKILL auf `vz-net`, VM-Helper vor
`net` stoppen) bleiben ausschließlich in der CLI.

### `vzctl_run`

`args` nach `vzctl`, kein stdin, kein TTY (`attach`, `-it`, `-ti`,
`--interactive`, `--tty` → Fehler). Timeout Default 120 s, max. 900 s;
stdout max. 256 KiB, stderr max. 16 KiB. Antwort
`{exit_code, timed_out, truncated, stdout, stderr}` — `stdout` als JSON, wenn
parsebar. Exit ≠ 0 setzt `isError`.

### Begrenzte Betriebsdiagnose

`controller_status`, `kubernetes_status` und `diagnose` verwenden feste
Argumentlisten, höchstens 60 Sekunden Laufzeit und 1 MiB Prozessausgabe.
Controller-Warnzustände (auch Exit 24) bleiben auswertbare Daten.
Unstrukturierte Fehlerausgaben werden nicht zurückgegeben. Öffentliche
Bindings erlauben ausschließlich `host`, `port`, `database`, `user`, `bucket`,
`region`, `clientID`, `scopes`, `caFile`, `url`, `issuer`, `endpoint`; URLs mit
Userinfo, Query, Fragment oder Encodings werden vollständig redigiert.
Kubernetes-Status enthält ausschließlich Ressourcenidentität, Zustand und
ausgewählte Conditions; `issues` enthält feste Codes. Pro Aufruf höchstens 256
Claims bzw. 64 Cluster mit jeweils 256 Nodes und Manifesten. `diagnose`
erzeugt das Bundle in einem privaten temporären Verzeichnis und entfernt es vor
Rückgabe.

## Skills (SEP-2640)

Capability `extensions["io.modelcontextprotocol/skills"]` mit
`directoryRead`. Die Skills sind im Binary gebündelt (Crate
`crates/vzctl-skills`, Quellen unter `crates/vzctl-skills/skills/`). Jeder
Prozess liest beim Start die gebündelten Dateien aus einem privaten temporären
Verzeichnis in den Speicher. Frühere Kopien im State bleiben unberührt.
Die Einstiegsdateien werden als
`skill://<name>/SKILL.md` ausgeliefert (`skills/list`, `skills/get`,
`resources/read`, `resources/directory/read`). Skills sind für jeden
gültigen Token sichtbar (keine Geheimnisse).

| Skill | Inhalt |
|---|---|
| `vzctl` | Überblick, YAML (`yaml.md`), CLI (`cli.md`), MCP-Referenz (`mcp.md`), Beispiel |
| `vzctl-services` | Systemdienste diagnostizieren und steuern |
| `vzctl-stacks` | validate → diff → apply → job; down vs purge |
| `vzctl-vm-debug` | VM- und Workload-Debugging von außen nach innen |
| `vzctl-images` | Direkt geklonte Images und versiegelte Tags vorbereiten |

`vzctl skill` gibt alle Texte und Beispiele aus. `--install-local` schreibt
sie nach `./.agents/skills/<name>/`, `--install-global` nach
`$HOME/.agents/skills/<name>/`.

## Konfiguration

| Env | Default | Beschreibung |
|---|---|---|
| `VZCTL_API_LISTEN` | `unix:$VZCTL_STATE_DIR/api.sock` | Supervisor REST |
| `VZCTL_STATE_DIR` | `~/Library/Application Support/vzctl` | State, Token-Store und lokale App-Freigabe |
| `VZCTL_LOGS_DIR` | `~/Library/Logs/vzctl` | LaunchAgent- und serielle VM-Logs |
| `VZCTL_BIN` | `vzctl` | CLI für Docker-Konfiguration im Stack, Services, Exec, Logs, Diagnose und `vzctl_run` |
| `VZCTL_MCP_LISTEN` | `127.0.0.1:7319` | HTTP-Listen-Adresse (nur Loopback) |

Client-Beispiele: `examples/mcp/http-mcp.json` (HTTP + Token),
`examples/mcp/cursor-mcp.json` (stdio).

## Architektur

```
Agent (MCP client)
    │ stdio  ─────────────────────────┐
    │ HTTP + Bearer → auth (Scope) ───┤
    ▼                                 ▼
vzctl-mcp: scope filter → tool router (crates/vzctl-mcp/src/tools/*.rs)
    ├─► Supervisor REST /v1/*   (VMs, Stacks, Jobs, Images, Docker, systemd)
    └─► vzctl CLI --format json (services, exec, logs, diagnose, vzctl_run)
```

Neue Tool-Gruppen: eigenes Modul in `src/tools/` mit
`#[tool_router(router = <name>_router)]`, in `tools::all()` mergen, Annotations
setzen (bestimmen den Scope).

## Konventionen

- VM-IDs: `{project}/{vm}`; in REST-Pfaden URL-encoded (`%2F`).
- Tool-Antworten: pretty-printed JSON (Text-Content) außer
  `guest_service_request` (HTTP-Status + Body).
- Fehler: Tool-Ergebnis mit `isError` und Supervisor-/CLI-Fehlertext bzw.
  CLI-Envelope.
- Interaktive Shell (`vm exec -it`, `attach`): nicht über MCP.

## Compatibility

Additive Tool-Namen innerhalb v1. Breaking Changes → Spec `vzctl-mcp-v2`.
