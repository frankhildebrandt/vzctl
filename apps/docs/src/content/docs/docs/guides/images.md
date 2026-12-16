---
title: "Images: Upstream, Agent-Injektion, Bake als Fallback"
description: Offizielle ARM64-Cloud-Images direkt nutzen; der Guest-Agent kommt beim ersten Boot. Bake und Seal bleiben der Fallback.
---

Zielplattform: **ARM64 Cloud/Server-Images** (keine Installer-ISOs).

```text
Standard:  pull                                  (clone-safe Upstream-Image)
Fallback:  pull → bake --tag → seal --tag        (z. B. arch-latest, eigene Images)
```

## Standard: Upstream-Image ohne Bake

Mit `vzctl image pull debian-13-raw` erhältst du Debians ARM64-Festplatte
direkt aus dem offiziellen Archiv. vzctl prüft die SHA-512-Prüfsumme und
entpackt `disk.raw` mit dem macOS-Werkzeug `tar`. Für diesen Weg brauchst
du kein QEMU.

Offizielle Cloud-Images mit cloud-init sind **clone-safe**: Sie enthalten keine
machine-id und keine SSH-Host-Keys. vzctl bootet sie unverändert.

| clone-safe | nicht clone-safe |
| --- | --- |
| `ubuntu-*`, `debian-*`, `alpine-latest`, `fedora-latest`, `rocky-latest`, `alma-latest`, `opensuse-latest` | `arch-latest` (UTM-Snapshot), `fedora-coreos-latest`, `flatcar-latest`, `photon-latest`, `opensuse-microos-latest`, `talos-latest` |

`vzctl image list --format json` zeigt das Feld `clone_safe` für lokale Images
und den Katalog.

```bash
vzctl image pull ubuntu-24.04
vzctl vm create web --from ubuntu-24.04 --disk 10
```

Im Stack lässt man `tag` weg:

```yaml
spec:
  images:
    ubuntu:
      from: ubuntu-24.04
      role: base
```

`vzctl apply` pullt dann nur. `vzctl plan` zeigt das Image als `pulled` und
keinen Bake- oder Seal-Schritt. Ohne `tag` und mit nicht clone-safe Alias
meldet `vzctl validate` einen Fehler an `spec.images.<name>.tag`.

## Woher kommt der Guest-Agent?

Jede VM bekommt ein eigenes NoCloud-Seed (`cidata.iso`). Bei Upstream-Images
liegt dort zusätzlich der Ordner `vzctl/` mit Agent, `iwatch`, systemd- und
OpenRC-Units und dem Skript `install-agent`. Die Binaries sind normale Dateien
auf dem ISO, nicht base64 in `user-data`.

Beim ersten Boot passiert Folgendes:

1. Der erste `bootcmd`-Eintrag mountet `LABEL=cidata` read-only.
2. `install-agent` kopiert die Dateien, legt den User `vzctl-agent` an und
   aktiviert den Dienst (systemd oder OpenRC).
3. cloud-init schreibt danach Token, CA und Helper-Skripte (`write_files`).
4. Der Agent startet, sobald das Token da ist.

Bei späteren Boots ist der Agent schon installiert; das Skript macht dann
nichts. Updates kommen weiter über `vzctl apply` (`ensure_guest_utils`) oder
`vzctl vm agent upgrade`. Ein Reboot setzt den Agent nie auf die Version vom
ISO zurück.

`vm create`, `image bake` und `apply` entpacken den Linux/arm64-Agenten
aus der installierten CLI. Go wird nur beim Bauen von `vzctl` gebraucht.

## Fallback: Bake und Seal

Bake und Seal braucht man nur noch für:

- nicht clone-safe Images wie `arch-latest`,
- eigene Images,
- Images mit fest eingebackenen Anpassungen.

```bash
vzctl image bake arch-latest --tag v1
vzctl image seal arch-latest --tag v1
```

CLI und REST brauchen `--tag` / `body.tag`. Im Stack pinnt
`spec.images.*.tag` das sealed Artefakt (`sealed/<canonical>@<tag>.raw`).
Apply skippt Bake/Seal, wenn der Tag schon sealed ist. Bake nutzt dasselbe
Skript `install-agent` wie der erste Boot.

Bake/Seal laufen über lokales `virt-customize` oder eine Builder-VM. Fehlt die
Appliance, provisioniert `vzctl` sie einmalig aus `debian-latest`
(Job-Log: Pull + libguestfs-Install). Override: `VZCTL_BUILDER_IMAGE`.

`vm create --from <alias>` nimmt zuerst einen sealed Tag, sonst das
Upstream-Image (nur clone-safe). Ein nicht clone-safe Alias ohne Seal endet
mit Exit `15` und dem Hinweis auf `image bake`/`image seal`.

## Clones

Base-Images (sealed oder Pull-Objekt) werden nie writable geöffnet; Pull setzt
das Objekt read-only. VMs sind APFS Linked Clones mit sparse erweiterter
Root-Disk; unveränderte Blöcke bleiben zwischen allen VMs geteilt. Identity
(machine-id, MAC, SSH-Host-Keys, cloud-init instance-id) wird pro Clone neu
gesetzt.

## Contracts im Repository

- `docs/images/pull-contract-v1.md` — Katalog, `clone_safe`, Store
- `docs/images/bake-contract-v1.md` — Bake (Fallback)
- `docs/images/seal-contract-v1.md` — Seal (Fallback)
- `docs/specs/guest-agent-v1.md` — Abschnitt „Agent install (bake and first boot)“
- `docs/specs/hypernetwork-v1.md` — `spec.images.*.tag`
