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

Bei Releases mit beiden Varianten installiert das Paket mit der Endung
`-native.pkg` die native macOS-App. Das Paket `-tauri-compat.pkg` desselben
Tags ermöglicht den Rückwechsel. Ältere Tauri-Releases tragen keinen
UI-Zusatz im Dateinamen. [Verfügbare Releases](https://github.com/frankhildebrandt/vzctl/releases)

Vom Repository-Root (aus dem Checkout bauen):

```bash
make install
export PATH="$HOME/.local/bin:$PATH"
vzctl doctor
```

`make install` legt Binaries unter `~/.local/bin` ab, installiert die native App
nach `~/Applications/vzctl.app` und aktiviert den LaunchAgent
`com.vzctl.supervisor.plist`. Die Tauri-App gibt es nur noch als Rückfall:
`make install PACKAGE_UI=tauri-compat`. Laufende Agents werden vor dem Binary-Replace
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

Die ältere Tauri-UI startet weiter mit `make ui-install` und `make ui-dev`.

### Wechsel zwischen Tauri und nativer App

Beide Apps öffnen dieselbe `hypernetwork.config.yaml` und greifen über den Supervisor auf dieselben VMs zu. Für zuletzt geöffnete Projektordner, Sprache und Farbschema hat jede App ihr eigenes Profil.

**Mit den Releasepaketen wechseln**

Vor jeder Paketinstallation laufende Jobs abschließen, Gäste geordnet herunterfahren und vzctl beenden. Beide Pakete ersetzen `/Applications/vzctl.app`. Der Installer stoppt die VM-Helper und startet die Hostdienste neu.

1. Wer von `v0.2.0-alpha3` oder `v0.3.0-alpha4` kommt und sein Profil mitnehmen möchte, installiert zuerst das `-tauri-compat.pkg` der gewünschten Übergangsversion. Es ergänzt den Profilexport. Wenn Tauri den Export bereits anbietet, geht es direkt mit Schritt 2 weiter.
2. Tauri im bisherigen macOS-Benutzerkonto öffnen. Unter **Settings → Profil für die native Mac-App → Profil exportieren …** die Datei `vzctl-ui-profile.json` sichern.
3. Tauri beenden, das `-native.pkg` derselben Übergangsversion installieren und **vzctl** öffnen. Unter **Einstellungen → Tauri-Profil → Tauri-Profil importieren …** die JSON-Datei auswählen. Der Import ergänzt den Verlauf. Sprache und Farbschema werden übernommen, wenn im nativen Profil noch keine eigene Auswahl gespeichert ist.
4. Unter **Zuletzt geöffnet** das gewünschte Projekt öffnen. Für verschobene Ordner **Ordner zuordnen …** wählen. Wer den Export überspringt, kann vorhandene Projekte über **Projektordner öffnen** auswählen.

Für den Rückwechsel das `-tauri-compat.pkg` aus demselben Release installieren und Tauri öffnen. Tauri verwendet wieder sein eigenes Profil. [Paketabnahme](https://github.com/frankhildebrandt/vzctl/pull/159)

**Mit der separat installierten Beta wechseln**

Nach dem Export **vzctl Native Beta** öffnen und die JSON-Datei wie in Schritt 3 importieren. Für den Rückweg die Beta beenden und Tauri öffnen. Wenn der Supervisor weiterläuft, kann die Tauri-Übergangsversion mit Jobbeobachtung ein laufendes Apply unter derselben Job-ID anzeigen. Dafür muss der Supervisor das Statusfeld `activeJob` liefern.

## Doctor

`vzctl doctor` prüft macOS, Entitlements, APFS, Disk-Space, DNS und Supervisor-Health.
Warnungen bleiben Exit `0`; harte Fehler und Abhilfen stehen in der Repo-Datei
`docs/doctor.md`.
