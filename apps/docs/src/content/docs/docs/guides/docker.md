---
title: Docker
description: Docker-Role, SSH-Context und deklarative Container.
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

## `backend: docker`

Ein Netz mit `backend: docker` exponiert die Docker-Bridge als Hypernetwork-CIDR.
Owner-VM braucht `roles: [docker, router]`, Attachment-IP `.2` (= `bip`), kein vmnet.
Peer-Router bekommen Static Routes.
