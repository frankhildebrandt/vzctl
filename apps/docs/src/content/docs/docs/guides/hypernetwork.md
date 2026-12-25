---
title: Hypernetwork
description: Deklarativer Desired State mit hypernetwork.config.yaml.
---

`hypernetwork/v1` ist der Desired State eines vzctl-Stacks. Die Datei heißt
üblicherweise `hypernetwork.config.yaml` und liegt im Stack-Verzeichnis (oder Git-Repo).

## Pflichtstruktur

- `apiVersion: hypernetwork/v1`, `kind: Environment`
- `metadata.name`
- `spec.project`, `spec.domain` mit Suffix `.vz.test`
- `spec.dns`, `images`, `networks`, `routes`, `policies`, `vms`

Minimalbeispiel:

```yaml
apiVersion: hypernetwork/v1
kind: Environment
metadata:
  name: demo
spec:
  project: demo
  domain: demo.vz.test
  dns:
    enabled: true
    hostResolver: true
    hostListen: 127.0.0.1:15353
    forward:
      enabled: true
      upstream: system
  images:
    ubuntu:
      from: ubuntu-latest
      role: base
      tag: v1
  networks:
    lan:
      cidr: 10.90.0.0/24
      mode: shared
  routes: []
  policies: []
  vms:
    web:
      from: ubuntu
      disk: 4Gi
      networks:
        - name: lan
          ip: 10.90.0.10
```

## Lifecycle

| Befehl | Wirkung |
| --- | --- |
| `validate` | Schema + Semantik offline |
| `plan` / `diff` | Desired vs. Actual (ohne Mutation) |
| `up` / `apply` | Create/Reconcile |
| `down` | Stop / Teardown (graceful) |
| `down --purge` | harte Entfernung |
| `adopt` | report-only (stale Locks melden) |

Unvollständige Apply-Journals: `--resume` (nur bei unveränderter Config) oder `--abort`. `vzctl plan` zeigt, welcher Weg geht. Git-Updates (`stack sources update`) setzen ein Journal selbst fort oder verwerfen es als veraltet.

## Wichtige Felder

- **Images:** `from` (Pull-Alias), `role: base`, optional `tag` pinnt sealed Artefakte
  (ohne `tag`: clone-safe Upstream-Image, Agent kommt beim ersten Boot)
- **VMs:** `from`, `disk` (Root-Kapazität), mindestens ein Netz mit `name` + `ip`
- **Optional:** `cpus`, `memory`, `graphics`, `cloudInit`, `dependsOn`, `roles` (`router`, `docker`)
- **Nur beim Erzeugen wirksam:** `from` und `cloudInit` (auch der Dateiinhalt).
  Änderst du sie bei einer bestehenden VM, löscht `apply` die VM samt Disk und legt sie neu an,
  aber erst nach Bestätigung oder mit `--force`
- **Mounts:** Geänderte `mounts` übernimmt `apply` in der laufenden VM
- **Policies:** bei mehreren passenden Routern `policies.*.via` setzen

VMs ohne explizites Netz landen im konfigurierbaren Default-Netz (shared, NAT-Egress).

Topology- und Projekt-Edits in der UI schreiben immer diese Config — sie ist Source of Truth.

Vollständige Spec: `docs/specs/hypernetwork-v1.md` im Repository.

## Linux mit grafischer Oberfläche

Im Verzeichnis `examples/linux-desktop` liegt ein vollständiges Beispiel mit
Debian 13, Xfce und LightDM. Im Wurzelverzeichnis des Repositorys startest du es so.

```bash
vzctl validate -C examples/linux-desktop
vzctl up -C examples/linux-desktop
vzctl vm display linux-desktop/desk
```

Beim ersten Start lädt Debian die Desktop-Pakete aus dem Internet. Der lokale
Benutzer `desktop` wird automatisch angemeldet und hat keine sudo-Rechte.
Alle Personen mit Zugriff auf das VM-Fenster können diese Testsitzung bedienen.
Zum Herunterfahren verwende `vzctl down -C examples/linux-desktop`.

Bei eigenen VMs aktiviert `graphics: true` den virtuellen Bildschirm sowie
Tastatur und Maus. Den Desktop richtest du im Gast ein. Wenn du allein
`graphics` änderst, aktualisiert `vzctl apply` die VM für den nächsten Start.
Deine laufende Sitzung bleibt dabei erhalten.
