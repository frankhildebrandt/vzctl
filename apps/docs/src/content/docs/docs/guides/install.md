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

Das Paket mit der Endung `-native.pkg` installiert die native macOS-App,
CLI und Hostdienste. Ältere Tauri-Releases tragen keinen UI-Zusatz im
Dateinamen. [Verfügbare Releases](https://github.com/frankhildebrandt/vzctl/releases)

Vom Repository-Root (aus dem Checkout bauen):

```bash
make install
export PATH="$HOME/.local/bin:$PATH"
vzctl doctor
```

`make install` legt Binaries unter `~/.local/bin` ab, installiert die native App
nach `~/Applications/vzctl.app` und aktiviert den LaunchAgent
`com.vzctl.supervisor.plist`. Laufende Agents werden vor dem Binary-Replace
gestoppt; `vz-net` nur graceful (kein SIGKILL), damit keine CIDR-Orphans bleiben.

`make install` signiert mit einem Zertifikat aus deinem Schlüsselbund, wenn es
eines gibt (Developer ID, sonst Apple Development). So fragt macOS nicht nach
jeder Installation neu, ob vzctl auf Wechselmedien zugreifen darf. Ein anderes
Zertifikat wählst du mit `VZCTL_LOCAL_SIGNING_IDENTITY=<Name oder SHA-1>`, mit
`VZCTL_LOCAL_SIGNING_IDENTITY=-` wird ad hoc signiert.

Test ohne launchd-Aktivierung:

```bash
make install ACTIVATE=0
```

State-Verzeichnis (Default):

```text
~/Library/Application Support/vzctl/
```

Override: `VZCTL_STATE_DIR`.

### Updates in der nativen App

Bei Releases mit eingerichtetem Sparkle prüft vzctl standardmäßig täglich auf
Updates, solange die App läuft. Du kannst die Prüfung unter **Einstellungen →
Updates** ausschalten oder unter **vzctl → Nach Updates suchen …** selbst starten.
Die Installation braucht deine Bestätigung und macOS-Admin-Rechte. Das Update
installiert das reguläre PKG mit App, CLI und Host-Diensten. Schließe vorher
laufende Jobs ab und fahre Gäste geordnet herunter.

Von einer älteren App ohne Sparkle wechselst du einmal manuell per PKG.

## Vendor

Caddy/Dex für Ingress/OIDC, plus `qemu-img` für Image-Pull:

```bash
make vendor
make install-vendor
```

`make install` holt `qemu-img` auch allein (`make install-qemu-img`), ohne Caddy/Dex.
Das Bundle liegt unter `~/Library/Application Support/vzctl/libexec/qemu-img/`.

## macOS-App

Das `-native.pkg` installiert die native App unter `/Applications/vzctl.app`.
Was sie kann, steht unter [macOS-App](/vzctl/docs/guides/app/).
Aus dem Repo bauen:

```bash
swift test --package-path apps/vzctl-macos -Xswiftc -warnings-as-errors
apps/vzctl-macos/build-app.sh
```

Die frühere Tauri-UI unter `apps/vzctl-ui` wird nicht mehr gebaut oder ausgeliefert.

### Umstieg von der Tauri-App

Die native App öffnet dieselbe `hypernetwork.config.yaml` und greift über den Supervisor auf dieselben VMs zu. Zuletzt geöffnete Projektordner, Sprache und Farbschema liegen in einem eigenen Profil.

Vor der Paketinstallation laufende Jobs abschließen, Gäste geordnet herunterfahren und vzctl beenden. Das Paket ersetzt `/Applications/vzctl.app`. Der Installer stoppt die VM-Helper und startet die Hostdienste neu.

1. Wer sein Tauri-Profil mitnehmen möchte, exportiert es vorher. `v0.3.0-alpha5` ist das letzte Release mit `-tauri-compat.pkg`; es ergänzt den Export, falls die installierte Tauri-Version ihn noch nicht anbietet. Unter **Settings → Profil für die native Mac-App → Profil exportieren …** die Datei `vzctl-ui-profile.json` sichern.
2. Das `-native.pkg` installieren und **vzctl** öffnen. Unter **Einstellungen → Tauri-Profil → Tauri-Profil importieren …** die JSON-Datei auswählen. Der Import ergänzt den Verlauf. Sprache und Farbschema werden übernommen, wenn im nativen Profil noch keine eigene Auswahl gespeichert ist.
3. Unter **Zuletzt geöffnet** das gewünschte Projekt öffnen. Für verschobene Ordner **Ordner zuordnen …** wählen. Wer den Export überspringt, kann vorhandene Projekte über **Projektordner öffnen** auswählen.

Neuere Releases enthalten kein Tauri-Paket mehr.

## Doctor

`vzctl doctor` prüft macOS, Entitlements, APFS, Disk-Space, DNS und Supervisor-Health.
Warnungen bleiben Exit `0`; harte Fehler und Abhilfen stehen in der Repo-Datei
`docs/doctor.md`.
