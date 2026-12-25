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

## VMs

```bash
vzctl vm list
vzctl vm start <id>
vzctl vm display <id>
vzctl vm modify <id> --graphics on
vzctl vm stop <id>
vzctl vm restart <id>
vzctl vm delete <id>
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

Interaktives `vm exec -it` braucht Capability `exec_tty`. Detach am TTY:
**Ctrl-P Ctrl-Q**.

Mit `--graphics` bei `vm create` oder `stack vm add` erhält die VM Bildschirm,
Tastatur und Maus. `vm display` öffnet das Fenster einer laufenden VM.
Bei einer einzeln verwalteten VM ändert `vm modify <id> --graphics on|off`
die Einstellung für den nächsten Start. Im Stack setzt du `graphics: true`
oder `graphics: false` in der YAML-Datei.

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

## Agent-Skill

```bash
vzctl skill                     # Skill vzctl + Anhänge auf stdout
vzctl skill --install-local     # alle Skills nach ./.agents/skills/
vzctl skill --install-global    # alle Skills nach ~/.agents/skills/
```

Der Skill beschreibt CLI und `hypernetwork.config.yaml`, damit ein LLM einen
Hypercontainer erzeugen kann. Ohne Flags ist stdout der komplette Skill
(inkl. YAML-Referenz, CLI-Cheat-Sheet und Minimalbeispiel).
