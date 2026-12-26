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

## Git-Stände und Basisimages im Team festschreiben

Bereite die Git-Checkouts und Images auf einem Mac vor. Mit dem folgenden
Befehl schreibst du die geprüften Commit-IDs und Image-Prüfsummen neben die
YAML. Nimm `hypernetwork.lock.json` ins Repository auf.

```bash
vzctl stack lock -C ./lab
```

Bei einer Quelle mit `path` zählt der lokale Commit. Bei `url` fragt vzctl den
Branch mit `git ls-remote` ab. Ein vorhandener verwalteter Klon muss auf
demselben Stand sein. Committe Änderungen an getrackten Dateien zuerst.
Wenn das Stack-Repo selbst eine Quelle ist, committe die Lockdatei separat.
So bleibt der Commit des übrigen Projekts der festgeschriebene Stand.

Auf einem zweiten Mac brauchst du dieselben Git-Stände und lokalen
Image-Dateien. Bei einem Image mit `tag` zählt auch die Prüfsumme der
versiegelten Datei. Ein neuer Bake mit gleichem Tag kann andere Bytes liefern.

```bash
vzctl stack lock --check -C ./lab
vzctl plan --locked -C ./lab
vzctl apply --locked -C ./lab
```

Nur der erste Befehl funktioniert auch ohne Supervisor. Bei einer Abweichung
nennt vzctl die betroffene Quelle oder das Image und endet mit Code `3`.
Prüfe den Unterschied. Stelle die vorgesehenen Eingaben bereit oder schreibe
die Lockdatei mit `vzctl stack lock` bewusst neu und prüfe den Git-Diff.
Ohne `--locked` bleiben Plan und Apply unabhängig von der Datei.

### Beispiel für die CI

Auf einem vorbereiteten Mac mit den Checkouts und dem lokalen Image-Store
genügt ein prüfender Schritt. Für ein als Quelle eingetragenes Stack-Repo
muss der Checkout auch den Commit vor den reinen Lockdatei-Commits enthalten.

```yaml
- name: Git-Stände und Basisimages prüfen
  run: vzctl stack lock --check -C ./lab --format json
```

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
