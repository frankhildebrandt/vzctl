---
title: Images
description: ARM64-Cloud-Images pullen und direkt nutzen, oder bakken und sealen.
---

Workflow:

```text
pull                         (clone-safe Upstream-Image, Standard)
pull → bake --tag → seal --tag   (Fallback, z. B. arch-latest)
```

Zielplattform: **ARM64 Cloud/Server-Images** (keine Installer-ISOs).

## Pull

```bash
vzctl image list
vzctl image pull ubuntu-latest
```

Bekannte Aliase u. a. `ubuntu`, `debian`, `alpine`, `arch`, `fedora`, `rocky`,
`alma`, `opensuse`, `coreos`, `flatcar`, `photon`, `talos-latest`
(siehe Contract `docs/images/pull-contract-v1.md`).

## Upstream ohne Bake/Seal

Offizielle Cloud-Images mit cloud-init sind clone-safe (`clone_safe` in
`vzctl image list --format json`): `ubuntu-*`, `debian-*`, `alpine-latest`,
`fedora-latest`, `rocky-latest`, `alma-latest`, `opensuse-latest`.

```bash
vzctl image pull ubuntu-24.04
vzctl vm create web --from ubuntu-24.04 --disk 10
```

Der Guest-Agent liegt als Dateien auf dem NoCloud-Seed (`cidata.iso`) und
installiert sich beim ersten Boot. In `hypernetwork.config.yaml` lässt man dafür
`tag` weg.

## Bake & Seal

```bash
vzctl image bake ubuntu-latest --tag v1
vzctl image seal ubuntu-latest --tag v1
```

CLI und REST brauchen `--tag` / `body.tag`. Die Config pinnt sealed Artefakte über
`spec.images.*.tag` (`baked|sealed/<canonical>@<tag>.raw`).

Apply skippt Bake/Seal, wenn der Tag bereits sealed ist. Ohne `tag` gibt es
keinen Bake/Seal-Schritt; nicht clone-safe Aliase (z. B. `arch-latest`)
brauchen dann einen Tag.

Bake/Seal nutzen lokales `virt-customize` oder eine Builder-VM. Fehlt die
Appliance, provisioniert `vzctl` sie einmalig aus `debian-latest`
(Job-Log: Pull + libguestfs-Install). Override: `VZCTL_BUILDER_IMAGE`.

## Clones

Base-Images (sealed oder Pull-Objekt) nie writable öffnen. VMs sind APFS Linked Clones mit sparse
erweiterter Root-Disk; unveränderte Blöcke bleiben zwischen allen VMs geteilt.
Identity (machine-id, MAC, SSH-Host-Keys, cloud-init instance-id) wird pro Clone neu gesetzt.
