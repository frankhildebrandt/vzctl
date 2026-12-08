# vzctl MCP Server v1

Model Context Protocol für AI-Agents auf der lokalen vzctl Control-Plane.
Über MCP ist alles steuerbar, was die CLI kann: typisierte Tools für die
häufigen Aktionen, `vzctl_run` für den Rest.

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
- Steuerung: `vzctl services start|stop|restart mcp`. `all` umfasst `mcp`,
  wenn die Plist existiert; `core` umfasst ihn nie.

## Zugriffstoken

| Aspekt | Vertrag |
|---|---|
| Anlegen/Widerrufen | nur `vzctl mcp token create|list|revoke` (CLI) bzw. App → REST `/v1/mcp/tokens` → CLI. Kein MCP-Tool verwaltet Tokens. |
| Format | `vzmcp_` + 43 Zeichen base64url (256 Bit Zufall) |
| Speicher | `$VZCTL_STATE_DIR/mcp/tokens.json`, `0600`, Verzeichnis `0700`, atomar geschrieben, exklusiver Lock; nur `sha256` + `id`, `name`, `scope`, `created_unix` |
| Prüfung | `Authorization: Bearer <secret>`; Store wird pro Anfrage gelesen → Widerruf wirkt sofort. Vergleich in konstanter Zeit. |
| Fehler | `401` mit `WWW-Authenticate: Bearer realm="vzctl-mcp"` |

Crate `crates/vzctl-mcp-auth` hält Store, Scope-Typ und Endpoint-Defaults;
CLI (Schreiber) und Server (Leser) teilen sie.

## Scopes

Geordnet `read` < `control` < `admin`. Die nötige Stufe leitet sich aus den
Tool-Annotations ab (eine Quelle der Wahrheit):

| Annotation | Scope |
|---|---|
| `readOnlyHint = true` | `read` |
| `destructiveHint = false` | `control` |
| sonst (auch fehlende Annotations) | `admin` — fail closed |

Ausnahme-Liste für nicht destruktive Host-Eingriffe: `services_start` → `admin`.
`tools/list` liefert nur erlaubte Tools (`cacheScope: private`);
`tools/call` oberhalb des Scopes → JSON-RPC-Fehler `-32600`.

## Tool-Katalog

| Gruppe | Tools | Scope |
|---|---|---|
| Systemdienste | `services_status` · `services_start` · `services_stop`, `services_restart` | read · admin · admin |
| Host | `doctor`, `health`, `version`, `dns_status`, `port_list`, `net_list`, `oidc_status`, `diagnose`, `controller_status`, `kubernetes_status` | read |
| VMs | `vm_list`, `vm_inspect`, `vm_stats` · `vm_create`, `vm_start`, `vm_stop`, `vm_restart` · `vm_delete` | read · control · admin |
| Gast | `vm_logs`, `guest_services_list` · `vm_exec`, `guest_service_request` | read · control |
| systemd | `systemd_status`, `systemd_list_units` · `systemd_start_unit`, `systemd_stop_unit`, `systemd_restart_unit` | read · control |
| Stacks | `stack_list`, `stack_status`, `stack_validate`, `stack_diff` · `stack_register`, `stack_apply`, `stack_down` · `stack_purge` | read · control · admin |
| Docker im Stack | `stack_container_add`, `stack_compose_add` · `stack_container_remove`, `stack_compose_remove` | control · admin |
| Jobs | `job_status` · `job_cancel` | read · control |
| Images | `image_list` · `image_pull`, `image_bake`, `image_seal` | read · control |
| Docker | `docker_ps`, `container_inspect` · `container_start`, `container_stop`, `container_restart` | read · control |
| Debug-Quellen | `debug_sources_list`, `debug_doctor`, `debug_postgres_query`, `debug_mysql_query`, `debug_nats_streams`, `debug_nats_subscribe`, `debug_nats_kv_get`, `debug_nats_kv_watch` | read |
| Generisch | `vzctl_run` | admin |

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
`crates/vzctl-skills`, Quellen unter `crates/vzctl-skills/skills/`), werden
beim Start nach `$VZCTL_STATE_DIR/mcp/skills/` geschrieben und als
`skill://<name>/SKILL.md` ausgeliefert (`skills/list`, `skills/get`,
`resources/read`, `resources/directory/read`). Skills sind für jeden
gültigen Token sichtbar (keine Geheimnisse).

| Skill | Inhalt |
|---|---|
| `vzctl` | Überblick, YAML (`yaml.md`), CLI (`cli.md`), MCP-Referenz (`mcp.md`), Beispiel |
| `vzctl-services` | Systemdienste diagnostizieren und steuern |
| `vzctl-stacks` | validate → diff → apply → job; down vs purge |
| `vzctl-vm-debug` | VM- und Workload-Debugging von außen nach innen |
| `vzctl-images` | pull → bake → seal, Tags pinnen |

`vzctl skill --install-local|--install-global` schreibt dieselben Dateien nach
`.agents/skills/<name>/`.

## Konfiguration

| Env | Default | Beschreibung |
|---|---|---|
| `VZCTL_API_LISTEN` | `unix:$VZCTL_STATE_DIR/api.sock` | Supervisor REST |
| `VZCTL_STATE_DIR` | `~/Library/Application Support/vzctl` | State, Token-Store, Skills |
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
