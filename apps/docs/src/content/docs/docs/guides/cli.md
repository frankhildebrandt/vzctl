---
title: CLI
description: Überblick über vzctl-Befehle und den JSON-Contract.
---

Contract: `docs/specs/cli-contract-v1.md` — JSON-Envelope, stdout = Daten,
stderr = Diagnostics, stabile Exitcodes (`vzctl help exit-codes`).

Hilfe: `vzctl help`, `vzctl <command> help` (z. B. `vzctl net help`).

## Stacks

```bash
vzctl validate -C ./examples/edge-dmz
vzctl plan -C ./examples/edge-dmz
vzctl diff -C ./examples/edge-dmz
vzctl up -C ./examples/edge-dmz
vzctl apply -C ./examples/edge-dmz
vzctl down -C ./examples/edge-dmz
vzctl adopt -C ./examples/edge-dmz
vzctl stack status -C ./examples/edge-dmz
vzctl stack watch -C ./examples/edge-dmz --interval 5
```

### In CI auf Dienste warten

Im Beispiel deklariert der Stack `./lab` die Probe `api` unter
`spec.observability.probes` und den Claim `app-db` unter `spec.serviceClaims`.
Der nächste CI-Schritt läuft erst, wenn beide in derselben Prüfrunde bereit sind.

```bash
set -e
vzctl up -C ./lab --progress off
vzctl stack wait -C ./lab --probe api --claim app-db --timeout 120 \
  --format json > readiness.json || {
    code=$?
    cat readiness.json >&2
    exit "$code"
  }
```

Wähle mindestens eine Probe oder einen Claim. Du kannst beide Optionen
mehrfach angeben. Die Frist gilt für alle Abfragen zusammen und beträgt
standardmäßig 120 Sekunden. `wait` startet keine VM. Eine übersprungene
Prüfung bleibt offen.

Bei Timeout (Exitcode 124) zeigt `targets[]` in `readiness.json` für jedes
Ziel den letzten Zustand, die Ursache und den Zeitpunkt in Millisekunden
seit dem Start. `Http503` weist auf den HTTP-Status hin, `vm_stopped` auf
eine gestoppte VM. Eine ungültige Auswahl liefert 3, ein unerreichbarer
Supervisor 10 und Strg-C 130.

### Unterbrochenen Auftrag prüfen

Bei Exitcode 5 zeigt `vzctl plan -C <ordner> --format json` das offene
`journal`. Prüfe vor dem Fortsetzen `id`, `mode`, `purge` und `resumable`.
Bei `mode: down` und `purge: true` **löscht eine Fortsetzung die VMs und ihre
Platten**. Fehlt die Angabe zu `purge`, kläre zuerst den ursprünglichen Auftrag.

- Mit `vzctl apply -C <ordner> --resume --journal-id <id>` setzt du den geprüften Auftrag fort.
- Mit `vzctl apply -C <ordner> --abort --journal-id <id>` brichst du ihn ab.
  Bereits abgeschlossene Änderungen bleiben bestehen.

Bei einer geänderten ID prüfst du das Journal erneut. Falls der Supervisor
die Prüfung noch nicht unterstützt, aktualisiere ihn zusammen mit der CLI.

### Stack entfernen

`down` stoppt die VMs geordnet und erhält die Platten. `down --purge` stoppt
sie hart und löscht die verwalteten Platten. Fehlt eine früher verwaltete
VM in der YAML, obwohl ihr Verzeichnis oder Laufzeiteintrag noch existiert,
bricht der Befehl vor dem ersten Eingriff mit Exitcode 3 ab. Prüfe die
genannte VM und entscheide, ob sie wieder in die YAML gehört.

## VMs

```bash
vzctl vm list
vzctl vm start <id>
vzctl vm display <id>
vzctl vm modify <id> --graphics on
vzctl vm stop <id>
vzctl vm restart <id>
vzctl vm delete <id> --instance-id <bestätigte-instanz>
vzctl vm ps <id>
vzctl vm inspect <id>
vzctl vm exec <id> -- <cmd>
vzctl vm probe <id> --target HOST:PORT [--via dns|ip|both]
vzctl vm health <id>
vzctl vm stats <id>
vzctl vm attach <id>
vzctl vm logs <id>
vzctl vm mount|unmount|mounts …
```

Runtime-IDs aus Stacks: `{project}/{vm}` (in REST-Pfaden encoded lassen).

Prüfe vor dem Löschen mit `vzctl vm inspect <id> --format json` den Wert
`identity.instance_id`. Übergib ihn mit `--instance-id`. Wurde die VM
inzwischen ersetzt, bleibt die neue Instanz erhalten. Nutze bei Stack-VMs
immer die vollständige ID wie `lab/web`.

Interaktives `vm exec -it` braucht Capability `exec_tty`. Detach am TTY:
**Ctrl-P Ctrl-Q**.

Mit `--graphics` bei `vm create` oder `stack vm add` erhält die VM Bildschirm,
Tastatur und Maus. `vm display` öffnet das Fenster einer laufenden VM.
Bei einer einzeln verwalteten VM ändert `vm modify <id> --graphics on|off`
die Einstellung für den nächsten Start. Im Stack setzt du `graphics: true`
oder `graphics: false` in der YAML-Datei.

## Logs eines Stacks lesen

```bash
vzctl stack logs -C ./lab --tail 200
vzctl stack logs -C ./lab --tail 50 --format json
```

Du erhältst die letzten Meldungen aller lokalen Stack-VMs zusammen. Jede Zeile
zeigt die ursprüngliche Zeit, die VM-ID und die Quelle. So erkennst du auch
bei gleichnamigen Diensten, welcher Gast die Meldung erzeugt hat. Das Limit
gilt zusammen für serielle Logs, journald, iwatch und zugeordnete Container.
Zeilen ohne Zeit stehen am Anfang und können bei knappem Limit entfallen.

Gestoppte VMs bleiben aus. Vorhandene serielle Logs sind weiter lesbar.
Für Container nutzt die CLI den vorhandenen SSH-Schlüssel des Projekts
und prüft den Hostschlüssel der VM. Die SSH-Dateien und der Docker-Kontext
bleiben unverändert. Fehlt ein Schlüssel, siehst du die anderen Logs trotzdem.
Bei Ausfällen zeigt `sources` im JSON, welche Abfragen fehlgeschlagen sind.
Prüfe die Ausgabe vor dem Weitergeben auf vertrauliche Daten.

## Images, DNS, Docker, Ports

```bash
vzctl image list|pull|bake|seal
vzctl storage status|default|move
vzctl dns status|query|install-resolver|uninstall-resolver|install-bind-helper
vzctl docker -- ps|inspect|start|stop|restart|run
vzctl docker default ensure|start|stop|status|maintain|config
vzctl port list
vzctl oidc status
vzctl doctor [--stack|-C dir]
vzctl events subscribe --filter 'vm.*,apply.*'
```

Host-Port-Forwards lauschen auf `127.0.0.1`. Ohne Stack nutzt `vzctl docker`
die [Default-Docker-VM](/vzctl/docs/guides/docker/#default-docker-vm).

## Agent-Skills

```bash
vzctl skill                     # alle fünf Skills und Anhänge auf stdout
vzctl skill --install-local     # alle Skills nach ./.agents/skills/
vzctl skill --install-global    # alle Skills nach ~/.agents/skills/
```

Die fünf Skills erklären Stack-Konfiguration, Betrieb, Gastdiagnose,
Hostdienste und Images. Sie enthalten ein vollständiges YAML-Beispiel und
CLI-Befehle zum Ausprobieren. Der [MCP-Server](/vzctl/docs/guides/mcp/#skills)
liefert dieselben Inhalte ohne Installation im Projekt. Wenn du die Skills
erneut installierst, bleiben unveränderte Dateien erhalten.
