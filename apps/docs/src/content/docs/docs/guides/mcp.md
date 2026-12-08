---
title: KI-Agents (MCP)
description: vzctl per Model Context Protocol steuern – Zugriffstoken, Scopes, Client-Konfiguration und Skills.
---

vzctl bringt mit `vzctl-mcp` einen MCP-Server mit. Darüber steuern KI-Agents
alles, was auch die CLI kann: Systemdienste, VMs, Stacks, Images, Gast-Befehle,
systemd, Docker und Debug-Quellen. Der Server spricht die aktuelle
MCP-Version **2026-07-28** und handelt mit älteren Clients die jeweils
passende Version aus.

## Zwei Wege

| Weg | Für | Zugriff |
|---|---|---|
| **HTTP-Dienst** `http://127.0.0.1:7319/mcp` | alle Clients mit Streamable HTTP | Bearer-Token mit Scope |
| **stdio** `vzctl-mcp` | Clients, die den Server selbst starten | lokaler Benutzer, voller Zugriff |

Der HTTP-Dienst läuft als LaunchAgent `com.vzctl.mcp` neben `net`, `edge` und
`supervisor`. Er lauscht nur auf Loopback und lehnt Browser-Anfragen ab.

```bash
vzctl mcp status
vzctl services start mcp   # falls nicht geladen
```

## Zugriffstoken anlegen

Tokens entstehen nur über die CLI oder die App, nie über MCP selbst.

**CLI**

```bash
vzctl mcp token create --name claude-code --scope control
vzctl mcp token list
vzctl mcp token revoke t_1a2b3c4d
```

**App:** Einstellungen → MCP → *Token erstellen*. Das Geheimnis erscheint
genau einmal, zusammen mit fertigen Client-Snippets. Widerrufen geht über
*Widerrufen…* mit Bestätigung.

Gespeichert wird nur der SHA-256-Hash in
`~/Library/Application Support/vzctl/mcp/tokens.json` (Rechte `0600`). Ein
Widerruf gilt ab der nächsten Anfrage.

## Scopes

| Scope | Erlaubt |
|---|---|
| `read` | Status, Inspect, Logs, Listen, Diff, Validate, lesende Debug-Abfragen |
| `control` | zusätzlich Lifecycle von VMs, Stacks, Containern und Units, `stack_apply`, `vm_create`, `vm_exec`, Image pull/bake/seal |
| `admin` | zusätzlich Systemdienste starten/stoppen/neu starten, `vm_delete`, `stack_purge`, `vzctl_run` |

Tools oberhalb des Token-Scopes tauchen in `tools/list` nicht auf und werden
beim Aufruf abgelehnt. Nimm den kleinsten Scope, der reicht.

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

## Systemdienste per MCP

`services_status` funktioniert auch, wenn der Supervisor nicht läuft.
`services_start`, `services_stop` und `services_restart` (Scope `admin`)
nehmen `all`, `net`, `edge` oder `supervisor`. `all` meint über MCP die drei
Kerndienste; der MCP-Dienst beendet sich nie selbst. Ein Neustart von `net`
stoppt vorher alle laufenden VMs geordnet.

## Skills

Der Server liefert passende Agent-Skills über die MCP-Skills-Extension aus
(`skill://vzctl/SKILL.md` usw.):

- `vzctl` – Überblick, YAML, CLI, MCP-Referenz
- `vzctl-services` – Systemdienste prüfen und steuern
- `vzctl-stacks` – Stacks validieren, diffen, anwenden, stoppen, entfernen
- `vzctl-vm-debug` – VMs und Dienste darin untersuchen
- `vzctl-images` – Images pullen, baken, versiegeln

Für Clients ohne Skills-Extension installiert `vzctl skill --install-global`
dieselben Dateien nach `~/.agents/skills/`.
