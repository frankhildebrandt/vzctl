---
title: Docker
description: Docker-Role, SSH-Context, deklarative Container und die Default-Docker-VM.
---

VMs mit `roles: [docker]` bekommen eine Docker-Engine und einen SSH-basierten
Host-Context. Offenes TCP `2375` ist Non-Goal.

## Flow

1. Apply legt ein ed25519-Keypair unter
   `~/Library/Application Support/vzctl/projects/{project}/docker/` an.
2. Cloud-Init injiziert User `vzctl` (Gruppe `docker`) inkl. `authorized_keys`.
3. Label `vzctl.dev/dns-services=docker` → `docker.svc.{project}.vz.test`.
4. Context `vzctl-{project}`: `ssh://vzctl@docker.svc.{project}.vz.test`.
5. Step `ensure_containers`: `composeFiles` und deklarative `containers`.
6. Laufende Stack-Container erscheinen als
   `{container}.{docker-net}.{project}.vz.test`.

```bash
vzctl docker -- ps
vzctl docker -- inspect <id>
```

## Deklarative Spec

```yaml
vms:
  docker:
    roles: [docker]
    composeFiles:
      - compose.yaml                  # Kurzform
      - file: services/compose.yaml   # Langform
        profiles: [demo]
        envFiles: [services/demo.env]
        build: missing                # missing | always | never
    containers:
      redis:
        image: redis:7-alpine
        ports: ["6379:6379"]
      hello:
        build:                        # Image aus Dockerfile statt image
          context: services/hello
          dockerfile: Dockerfile      # optional, relativ zu context
```

Apply legt managed Container an, recreatet geänderte und entfernt gelöschte; manuelle Container bleiben unberührt. Entfernte Compose-Einträge enden mit `compose down` (Volumes bleiben). Container-Änderungen berühren die Docker-VM nicht.

## Dockerfile-Builds

- Gebaut wird auf dem Host über den Context `vzctl-{project}`. Der Build-Kontext
  geht bei jedem Apply per SSH an die Docker-VM – eine `.dockerignore` hält ihn klein.
- Die Docker-VM ist `linux/arm64`; Basis-Images brauchen eine arm64-Variante.
- Recreate nur bei neuer Image-ID; der BuildKit-Cache macht unveränderte Builds schnell.

## Bearbeiten über CLI und App

```bash
vzctl stack container add docker hello --build services/hello
vzctl stack container add docker cache --image redis:7-alpine -p 6379:6379
vzctl stack compose add docker services/compose.yaml --profile demo --env-file services/demo.env
vzctl stack container remove docker cache
```

In der App: Topologie → VM mit Rolle `docker` → „Docker Compose“ und „Container“.
Beide schreiben `hypernetwork.config.yaml`; gestartet wird mit Apply.
`vzctl docker ps` und die Container-Seite der App zeigen die Herkunft
(Stack, Compose-Projekt, manuell).

## Container, Images und Volumes verwalten

Die App zeigt unter **Container** (je Stack) und **Host → Default-Docker** drei
Bereiche:

- **Container:** erstellen, starten, stoppen, löschen, Logs und Inspect
- **Images:** laden, löschen, Images ohne Tag aufräumen
- **Volumes:** anlegen, löschen, Größe und Nutzer sehen

Löschen fragt immer nach. Was ein Container nutzt, lässt sich nicht löschen. Ein
gelöschtes Volume ist samt Daten weg. Container aus der Stack-Config legt das
nächste `vzctl apply` wieder an.

Im Terminal geht dasselbe mit den normalen Docker-Befehlen:

```bash
vzctl docker logs -f web
vzctl docker image ls
vzctl docker volume rm data
vzctl docker --format json volume ls     # als JSON für Skripte
```

## Default-Docker-VM

Ohne Stack braucht Docker keine eigene VM: `vzctl docker` ohne `--project` und
ohne `./hypernetwork.config.yaml` nutzt die Host-VM `default/docker` im
Default-Netz. Sie wird beim ersten Aufruf angelegt (bei `auto` mit 2 vCPU,
4 GiB, 60G) und bei Bedarf gestartet. Der Projektname `default` ist dafür
reserviert.

```bash
vzctl docker run --image nginx:alpine --name web -p 8080:80
vzctl docker ps
vzctl docker default ensure|start|stop|status
vzctl docker default maintain --now      # jetzt aufräumen
```

**Aufräumen** macht der Supervisor selbst (alle 60 s geprüft, Prune standardmäßig
täglich): gestoppte Container älter als 24 h, dangling Images und Build-Cache
älter als 7 Tage. **Nie** gelöscht werden Volumes und benutzte Images.
Danach gibt `fstrim` den freien Platz an macOS zurück.

**Idle-Stop:** Laufen keine Container, ist der Gast ruhig und die letzte Nutzung
länger als `idleStop` (30m) her, stoppt die VM graceful. Gestoppt ist normal;
der nächste `vzctl docker`-Aufruf startet sie wieder. Während der Start auf
Docker wartet, bleibt die VM an. Beginnt eine neue Nutzung beim Aufräumen,
verwirft der Supervisor den geplanten Idle-Stop.

**Größe:** Bei `memory: auto` startet die VM mit wenig RAM und öffnet im Betrieb
mehr, sobald Container ihn brauchen, bis zum Maximum in `autosize`. Der Mac
bekommt ihn beim Stopp der VM zurück. CPUs stehen immer alle erlaubten bereit,
die Disk wächst beim nächsten Start.

### Direkt mit `docker` arbeiten

```bash
sudo vzctl docker default install-socket   # einmalig: /var/run/docker.sock
docker context use default
docker run -d -p 8080:80 -v "$PWD":/usr/share/nginx/html nginx:alpine
curl http://127.0.0.1:8080
```

- **Socket:** Jede Verbindung startet die VM bei Bedarf und zählt als Nutzung.
- **Ports:** Veröffentlichte TCP-Ports antworten auf `127.0.0.1` des Mac. UDP und
  Ports unter 1024 werden nicht weitergeleitet; `vzctl docker default status`
  nennt den Grund.
- **Ordner:** Dein Home-Verzeichnis ist unter demselben Pfad in der VM sichtbar,
  **auch zum Schreiben**. Mit `vzctl docker default config set shares '[]'`
  schaltest du das ab. Änderungen gelten ab dem nächsten Start der VM.

**Grenze:** Der Context `vzctl-default` (SSH) startet die VM nicht und zählt nicht
als Nutzung.

Einstellungen stehen in `~/Library/Application Support/vzctl/config/default-docker.yaml`
(nur gesetzte Schlüssel):

```bash
vzctl docker default config show
vzctl docker default config set memory 8GiB      # fest statt auto
vzctl docker default config set idleStop 0       # nie automatisch stoppen
vzctl docker default config unset memory         # zurück auf auto
```

In der App: **Host → Default-Docker** zeigt Zustand, Größen, Aufräum-Verlauf und
Container; Stoppen und „Jetzt aufräumen“ fragen nach. Die Werte stehen unter
**Einstellungen → Default-Docker-VM**. Details: `docs/docker.md` im Repository.

## `backend: docker`

Ein Netz mit `backend: docker` exponiert die Docker-Bridge als Hypernetwork-CIDR.
Owner-VM braucht `roles: [docker, router]`, Attachment-IP `.2` (= `bip`), kein vmnet.
Peer-Router bekommen Static Routes.
