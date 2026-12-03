---
title: Installation
description: vzctl und Supervisor lokal auf macOS 26+ installieren.
---

## Voraussetzungen

- macOS **26** oder neuer (Pre-26 ist unsupported)
- Apple Silicon
- Xcode Command Line Tools / Swift-Toolchain für Daemon-Builds aus dem Repo
- optional: Homebrew (`/opt/homebrew/bin` muss im LaunchAgent-PATH liegen)

## Release-Install

Aktuelle Builds: [Latest Release](https://github.com/frankhildebrandt/vzctl/releases/latest)
(immer der neueste Tag, z. B. `.pkg` / `.dmg` / `.tar.gz`).

Vom Repository-Root (aus dem Checkout bauen):

```bash
make install
export PATH="$HOME/.local/bin:$PATH"
vzctl doctor
```

`make install` legt Binaries unter `~/.local/bin` ab und aktiviert den LaunchAgent
`com.vzctl.supervisor.plist`. Laufende Agents werden vor dem Binary-Replace
gestoppt; `vz-net` nur graceful (kein SIGKILL), damit keine CIDR-Orphans bleiben.

Test ohne launchd-Aktivierung:

```bash
make install ACTIVATE=0
```

State-Verzeichnis (Default):

```text
~/Library/Application Support/vzctl/
```

Override: `VZCTL_STATE_DIR`.

## Vendor

Caddy/Dex für Ingress/OIDC, plus `qemu-img` für Image-Pull:

```bash
make vendor
make install-vendor
```

`make install` holt `qemu-img` auch allein (`make install-qemu-img`), ohne Caddy/Dex.
Das Bundle liegt unter `~/Library/Application Support/vzctl/libexec/qemu-img/`.

## UI (optional)

```bash
make ui-install
make ui-dev
```

### Wechsel zwischen Tauri und nativer App

Beide Apps öffnen dieselben Projektordner mit `hypernetwork.config.yaml` und greifen über denselben Supervisor auf die vorhandenen VMs zu. Änderungen am Projekt sind in beiden Apps sichtbar. Die Liste zuletzt geöffneter Projekte, Sprache und Farbschema speichert jede App in ihrem eigenen Profil.

1. In der Tauri-Übergangsversion **Settings → Profil für die native Mac-App → Profil exportieren …** wählen und `vzctl-ui-profile.json` sichern.
2. Tauri beenden und **vzctl Native Beta** öffnen (beim Paketkandidaten **vzctl**). Unter **Einstellungen → Tauri-Profil → Tauri-Profil importieren …** die JSON-Datei wählen. Die App ergänzt den Verlauf und übernimmt Sprache und Farbschema, sofern sie im nativen Profil noch nicht eingestellt sind.
3. Unter **Zuletzt geöffnet** das Projekt mit **Öffnen** auswählen. Für einen verschobenen Ordner **Ordner zuordnen …** wählen. Ohne Profildatei lässt sich das Projekt direkt über **Projektordner öffnen** auswählen.
4. Für den Rückweg die separate Beta beenden, Tauri öffnen und denselben Projektordner wählen. Tauri verwendet wieder sein eigenes Profil. Ein laufendes Apply lässt sich bei unverändert laufendem Supervisor in beiden Apps unter derselben Job-ID verfolgen. Dafür braucht Tauri die Übergangsversion mit Jobbeobachtung und der Supervisor das Statusfeld `activeJob`. Bei älteren Versionen den Auftrag in der ursprünglichen App bis zum Ende verfolgen.

**Bei einer Paketinstallation** ersetzen die Paketkandidaten dieselbe App unter `/Applications/vzctl.app`. Sobald sie für die gewünschte Version bereitstehen, für den Hinweg das Paket mit der Endung `-native.pkg` und für den Rückweg `-tauri-compat.pkg` derselben Version installieren. Vor dem Paketwechsel laufende Jobs abschließen, laufende Gäste geordnet herunterfahren und die App beenden. Der Installer stoppt VM-Helper und startet die Hostdienste neu. [Paketabnahme in PR #159](https://github.com/frankhildebrandt/vzctl/pull/159)

## Doctor

`vzctl doctor` prüft macOS, Entitlements, APFS, Disk-Space, DNS und Supervisor-Health.
Warnungen bleiben Exit `0`; harte Fehler und Abhilfen stehen in der Repo-Datei
`docs/doctor.md`.
