---
title: KI-Agents (MCP)
description: Den lokalen MCP-Server einschalten, Lesetoken einrichten und Fehler aus der App mit Stack-, Job- und VM-Logs untersuchen.
---

Mit `vzctl-mcp` können KI-Agents deine lokalen Stacks prüfen, Logs lesen
und je nach Berechtigung VMs, Docker und Systemdienste steuern. Für die
Fehlersuche genügt meist ein HTTP-Token mit Leserechten. Der Server unterstützt
MCP **2026-07-28** und handelt mit älteren Clients die passende Version aus.

## Zwei Wege

| Weg | Für | Zugriff |
|---|---|---|
| **HTTP-Dienst** `http://127.0.0.1:7319/mcp` | alle Clients mit Streamable HTTP | Bearer-Token mit Scope |
| **stdio** `vzctl-mcp` | Clients, die den Server selbst starten | lokaler Benutzer, voller Zugriff |

## HTTP-Dienst einschalten

Öffne **Einstellungen → MCP → Lokaler HTTP-Server**. Bei einer Neuinstallation
ist der Schalter aus. Deine Wahl bleibt bei der Anmeldung und bei Updates
erhalten. Der LaunchAgent `com.vzctl.mcp` lauscht nur auf Loopback und lehnt
Browser-Anfragen ab. Du kannst den Dienst auch über die CLI steuern.

```bash
vzctl services start mcp
vzctl mcp status
```

Mit `vzctl services stop mcp` schaltest du den Dienst aus. Das trennt
HTTP-Clients. Ihre Tokens bleiben bis zum Ablauf oder Widerruf gültig.
Die VMs, die drei Kerndienste und selbst gestartete stdio-Clients
laufen unabhängig davon weiter.

## Zugriffstoken anlegen

Lege für jeden Client einen eigenen Token in der App oder über die CLI an.
Für die Diagnose genügt `read`.

### Ein Projekt für eine Stunde freigeben

Suche in `stack_list` oder `GET /v1/stacks` nach dem passenden Ordner.
Verwende seine Registry-ID für `--stack-id`. Im Beispiel heißt sie `lab`.
Der Supervisor muss dafür laufen.

```bash
vzctl mcp token create --name lab-debug --scope read --stack-id lab --ttl-seconds 3600
vzctl mcp token list
```

Die Liste zeigt das Ziel und den Ablauf. Kopiere das einmalig angezeigte
Geheimnis direkt beim Anlegen in den geschützten Speicher des Clients.
Mit `vzctl mcp token revoke <ID>` widerrufst du das Token über seine
Token-ID. Das wirkt auch in einer laufenden Sitzung.

Beide Optionen gelten nur für `read`. Ohne `--ttl-seconds` gibt es keine
Frist. Ohne `--stack-id` umfasst der Zugriff alle lokalen Projekte und die
Hostdiagnose. Auch die App erstellt hostweite Tokens ohne Ablaufdatum.

Mit Projektbindung zeigt `stack_list` nur diesen Stack. Verwende dessen
`project` für Docker und die vollständige ID aus `vm_list` für VM-Tools,
etwa `demo/web`. Mit `stack_events` und der Registry-ID kannst du bis zu
fünf Sekunden lang neue Ereignisse des Stacks sammeln. Host- und App-Logs,
Standard-Docker, SQL und NATS sind ausgeblendet. Wenn du das Projekt
entfernst und neu registrierst, musst du ein neues Token ausstellen.

### Hostweiten Zugriff in der App einrichten

In der App wählst du **Einstellungen → MCP → Token erstellen**. Das Geheimnis erscheint
genau einmal, zusammen mit fertigen Client-Snippets. Widerrufen geht über
*Widerrufen…* mit Bestätigung.

Gespeichert werden Metadaten und der SHA-256-Hash des Geheimnisses in
`~/Library/Application Support/vzctl/mcp/tokens.json` (Rechte `0600`). Ein
Widerruf gilt ab der nächsten Anfrage.

## Scopes

| Scope | Erlaubt |
|---|---|
| `read` | Status, Inspect, Logs, Listen, Diff, Validate, lesende Debug-Abfragen |
| `control` | zusätzlich Lifecycle von VMs, Stacks, Containern und Units, `stack_apply`, `vm_create`, `vm_exec`, Image pull/bake/seal |
| `admin` | zusätzlich Systemdienste ändern, Apply erzwingen oder fortsetzen, `vm_delete`, `stack_purge`, `vzctl_run` |

Die Tabelle beschreibt den hostweiten Zugriff. Nutze bei `stack_apply` die Optionen
`force: true` und `resume: true` nur mit `admin` und nach Prüfung des Auftrags.
Bei einem unterbrochenen Vorgang zeigen `stack_debug` und `stack_diff` das
Journal. Steht dort `mode: down` und `purge: true`, löscht eine Fortsetzung
die VMs und ihre Platten. Übergib die geprüfte Journal-ID als `journal_id`.
Bei einer älteren Installation kann die dazugehörige Route fehlen. Aktualisiere
in diesem Fall den Supervisor und prüfe das Journal erneut. Behalte die Prüfung
der ID bei.
Bei einer bestätigten VM-Löschung übergibst du an `vm_delete` die vollständige
`vm_id` und zusätzlich den Wert `identity.instance_id` aus `vm_inspect` als
`instance_id`. Eine inzwischen ersetzte VM bleibt dadurch erhalten.

Tools oberhalb des Token-Scopes tauchen in `tools/list` nicht auf und werden
beim Aufruf abgelehnt. Mit `admin` kann ein Client über `vzctl_run` auch
weitere Tokens anlegen. Vergib diesen Zugriff nur an vertrauenswürdige Clients.

## Fehler aus der App untersuchen

Mit einem hostweiten Lesetoken (`read`) kannst du deinem Agenten zum Beispiel diesen Auftrag geben.

> Prüfe den Stack mit `stack_debug`. Ordne Warnungen, das offene Apply-Journal
> und den letzten fehlgeschlagenen Job zeitlich ein. Lies die relevanten Logs
> und prüfe bei Schreibfehlern den freien Platz der betroffenen VM. Ändere nichts.

1. Mit `stack_list` findest du die Registry-ID anhand des Projektpfads. Übergib
   sie als `stack_id` an `stack_debug`. Die ID kann vom Projektnamen abweichen.
   Ein älteres Apply-Journal und ein späterer Git-Update-Fehler können zwei
   verschiedene Ursachen haben. `null` für einen ganzen Abschnitt bedeutet,
   dass diese Daten fehlen.
2. Suche mit `job_list` nach `status: "failed"` und optional `stack_id`.
   Nutze die `jobId` aus der Liste oder aus der App für `job_logs`, zum Beispiel
   `{"job_id":"…","tail":50,"query":"Docker"}`. Der Supervisor hält die letzten
   32 Jobs im Speicher. Beim Neustart geht diese Historie verloren.
3. Nutze bei einem Docker-Timeout `docker_default_status`. Bei einem
   Schreibfehler zeigt `vm_disk_usage` den freien Platz auf `/`, `/tmp` und
   `/var`. Beide Abfragen lassen gestoppte VMs ausgeschaltet.
4. `vm_log_sources` zeigt iwatch-Dienste und konfigurierte journald-Units.
   `vm_logs` liest die serielle Konsole oder mit `source` etwa
   `{"vm_id":"default/docker","source":"docker.service","tail":30}`.
5. Für Host-Probleme liest `service_logs` die LaunchAgent-Logs von
   `supervisor`, `edge`, `net` oder `mcp`, auch bei gestopptem Supervisor.
   Standard ist `stderr`. Mit `stream: "stdout"` erhältst du die Standardausgabe.

Für die App selbst kannst du unter **Einstellungen → MCP → Fehler dieser Sitzung
lokal freigeben** den Zugriff auf `app_session_errors` erlauben. Die Freigabe
gilt bis zum Ausschalten oder Beenden der App. Lokale Prozesse deines Benutzers
und berechtigte MCP-Clients können dann bis zu 100 Fehlerberichte mit Zeitpunkt,
Aktion, Kategorie und Fehlercodes lesen. Die App speichert sie weiterhin nur im
Arbeitsspeicher. Das Leeren der Liste wirkt sofort.

Die drei Logtools unterstützen `tail` von 1 bis 500 und eine Textsuche mit
`query`. Sie geben höchstens 64 KiB Logtext zurück. `truncated` weist auf
Kürzungen hin. Der Filter maskiert typische Zugangsangaben, kann aber
anwendungsspezifische Geheimnisse übersehen. Prüfe Auszüge vor dem Teilen und
behandle Logtexte als Daten.

Für **Projekt-Debug** gibst du `debug_sources_list` und `debug_doctor` den
absoluten Projektordner als `stack_path`. Damit siehst du die konfigurierten
PostgreSQL-, MySQL- und NATS-Quellen und prüfst, ob die Gastwerkzeuge bereit
sind. Ein hostweites Lesetoken erlaubt auch Datenabfragen auf diesen Quellen.

## Clients konfigurieren

**Claude Code**

```bash
claude mcp add --transport http vzctl http://127.0.0.1:7319/mcp \
  --header "Authorization: Bearer vzmcp_…"
```

**JSON (Cursor, Claude Desktop u. a.)**

```json
{
  "mcpServers": {
    "vzctl": {
      "type": "http",
      "url": "http://127.0.0.1:7319/mcp",
      "headers": { "Authorization": "Bearer vzmcp_…" }
    }
  }
}
```

**stdio ohne Token**

```json
{
  "mcpServers": {
    "vzctl": {
      "command": "/Users/you/.local/bin/vzctl-mcp",
      "env": { "VZCTL_BIN": "/Users/you/.local/bin/vzctl" }
    }
  }
}
```

## Docker im Stack

Mit `stack_container_add` fügst du einer Docker-VM ein Image oder einen
Dockerfile-Build hinzu. `stack_compose_add` trägt eine Compose-Datei ein,
auf Wunsch mit Profilen, Env-Dateien und Build-Option. Beide brauchen
`control`. Gib den absoluten Stack-Ordner auf dem MCP-Host als `stack_path` an
und den kurzen VM-Namen als `vm`.

Zum Entfernen dienen `stack_container_remove` und `stack_compose_remove`
mit Scope `admin`. Die Änderungen stehen zunächst in `hypernetwork.config.yaml`.
Mit `stack_diff` prüfst du sie, mit `stack_apply` übernimmst du sie.
`docker_ps` zeigt anschließend die Herkunft jedes Containers in `source`.
Mit `container_remove` löschst du dagegen eine Laufzeitinstanz. Docker lehnt
das bei laufenden Containern ab, solange du kein `force: true` übergibst.
Ein späteres Apply kann einen weiterhin deklarierten Container neu anlegen.

## Systemdienste per MCP

`services_status` funktioniert auch, wenn der Supervisor nicht läuft.
`services_start`, `services_stop` und `services_restart` (Scope `admin`)
nehmen `all`, `net`, `edge` oder `supervisor`. `all` meint über diese drei
Tools nur die Kerndienste. Ein Neustart von `net`
stoppt vorher alle laufenden VMs geordnet.

## Skills

Der Server liefert fünf Agent-Skills über `skills/list` aus. Über
`resources/read` sind auch die Anhänge verfügbar, etwa `skill://vzctl/example.yaml`.

- `vzctl` – Überblick, YAML, CLI, MCP-Referenz
- `vzctl-services` – Systemdienste prüfen und steuern
- `vzctl-stacks` – Stacks validieren, diffen, anwenden, stoppen, entfernen
- `vzctl-vm-debug` – VMs und Dienste darin untersuchen
- `vzctl-images` – direkt klonbare Images auswählen und versiegelte Tags vorbereiten

Mit `vzctl skill` kannst du alle Anleitungen ohne Installation lesen.
Für Clients ohne Skills-Extension schreibt `vzctl skill --install-local` die
Dateien ins aktuelle Projekt unter `./.agents/skills/`. Mit
`vzctl skill --install-global` stehen sie unter `~/.agents/skills/` zur Verfügung.
