# macOS-Pakete v1

`make package` baut Release-Binaries, native Produktions-App und Vendor-Abhängigkeiten.
`scripts/package-macos.sh` erzeugt TAR, PKG und DMG samt SHA-256-Dateien unter
`dist/`. Der Paketbau führt keine Installation aus.

## Native Paketabnahme und Rückwechsel (#128/#129)

| Auswahl für `make package` | App in PKG und DMG | Dateiende vor `.pkg`, `.dmg` und `.tar.gz` |
|---|---|---|
| Standard (`PACKAGE_UI=native`) | Swift/AppKit, Executable `vzctl-macos` | `-darwin-arm64-native` |
| `PACKAGE_UI=tauri` | Tauri, Executable `vzctl-ui` | `-darwin-arm64` |
| `PACKAGE_UI=tauri-compat` | Tauri-Rückfallversion, Executable `vzctl-ui` | `-darwin-arm64-tauri-compat` |

Alle drei Varianten verwenden `/Applications/vzctl.app`, die App-ID
`dev.vzctl.ui` und den Installer-Beleg `dev.vzctl.installer`.
`VERSION.json` nennt die Variante, die App-ID und das Executable. Beide
App-Versionsfelder entsprechen der vollständigen Produktversion.
`apps/vzctl-macos/build-app.sh` ohne Option baut weiter das separate
`vzctl Native Beta.app` für die parallele Bedienabnahme.

Lokaler Bau und Inhaltsprüfung auf einem Mac mit den Release-Buildwerkzeugen:

```sh
export RELEASE_TAG=dev
unset PACKAGE_UI
make package
scripts/check-package-macos.sh dist/vzctl-dev-darwin-arm64-native.pkg
export PACKAGE_UI=tauri-compat
make package-ui
scripts/sign-macos.sh verify "$(scripts/package-macos.sh --app-path)"
scripts/package-macos.sh
scripts/check-package-macos.sh dist/vzctl-dev-darwin-arm64-tauri-compat.pkg
```

Für einen schlüssellosen Bau die Apple-Signing-Variablen vorab entfernen.
Bei Xcode 27 kann für den Tauri-Bau `CARGO_PROFILE_RELEASE_STRIP=none` nötig
sein, wenn der Linker Cargo-Makros mit `mis-aligned LINKEDIT string pool`
erzeugt. Die Prüfung entpackt das PKG und vergleicht Installerhooks, App,
TAR- und PKG-Inhalt. Sie hängt das DMG schreibgeschützt ein und vergleicht
die enthaltene App, das Installationspaket und die Lizenzdateien mit dem
Build derselben Variante. Bei separat angeheftetem Notarticket vergleicht
sie die archivierten PKG-Inhalte. Signaturen, Paketmetadaten und SHA-256
werden ebenfalls geprüft.

Der Workflow `macOS package acceptance` baut beide Varianten aus einem
frischen Checkout auf einem GitHub-gehosteten macOS-26-Runner mit gepinntem
QEMU-Quellbuild. Er läuft für Paketänderungen im Integrations-PR und per
`workflow_dispatch`. Auf diesem Wegwerf-Runner startet er die App vom
schreibgeschützten DMG, installiert das native PKG, wechselt auf das
Tauri-Kompatibilitäts-PKG derselben Version und aktualisiert wieder auf nativ.
Nach jedem Schritt prüft er beide App-Kopien, CLI, Supervisor, LaunchAgents
und ein erhaltenes Beispielprojekt. Die Artefakte, Prüfsummen und Protokolle
liegen sieben Tage am Actions-Lauf. Die lokalen Befehle oben installieren nichts.

Zwei weitere frische Runner beginnen mit den veröffentlichten Tauri-Paketen
`v0.2.0-alpha3` und `v0.3.0-alpha4`. Der Workflow prüft die SHA-256-Summe
jedes Installers vor dem Start. Der historische Supervisor registriert zwei
Projekte aus dem zugehörigen Quellstand. Nach Installation des nativen
Kandidaten, Rückwechsel zu Tauri und erneuter nativer Installation liest die
Prüfung die ursprünglichen IDs, Namen, Pfade und Öffnungszeitpunkte wieder aus.
YAML und Diagramm werden je Projekt auf der Platte und über die REST-API
bytegenau mit dem Ausgangszustand verglichen. Jeder Lauf liefert ein eigenes
Installationsprotokoll. Damit sind der Versionssprung ab alpha3 und der Wechsel
vom veröffentlichten alpha4 zum aktuellen Build derselben Version unterscheidbar.

Für den Rückwechsel die App beenden und das `-tauri-compat.pkg` derselben
Version installieren. Beide Varianten verwenden die regulären Installerhooks.
Das Rückfallpaket ersetzt das App-Bundle auch bei einer höheren internen
Buildnummer der nativen App. Sparkle verwendet diese Nummer zur Update-Prüfung.
Developer ID, Gatekeeper und Notarisierung brauchen das Releaseprofil (#108).
Die Freigabe zur Übernahme des nativen Paketstandards wird in #128 und #129 dokumentiert.

## Paketinhalt

Pflichtumfang: `vzctl`, `vzctl-mcp`, `vzctl-oidc-simple`, `vz-net`, `vz-edge`,
`vz-supervisor`, `vz-helper`, `vz-dns-bind`, Caddy, Dex und ein relocatable
qemu-img-Bundle. Vendor-Bundles enthalten Lizenz- und Versionsinformationen.
Die Projektlizenz, `THIRD_PARTY_LICENSES` und `VERSION.json` sind ebenfalls
enthalten. Fehlende oder nicht ausführbare Pflichtdateien brechen den Build ab.

`package-metadata.py` vergleicht Cargo-, Swift-, UI-/Tauri-, App-Bundle- und
ausführbare Binary-Versionen. Ein Release-Tag muss dieser Version entsprechen.
Für lokale Pakete ist `RELEASE_TAG=dev` möglich. `pkgbuild` erhält ausschließlich
die numerische Basisversion; ein Alpha-Suffix bleibt in den Metadaten erhalten.
Die Versionsnummer wird nicht automatisch geändert. Git-Commit und Dirty-Status
des Paket-Checkouts stehen in `VERSION.json`; dies ersetzt keine reproduzierbare
Build-Attestierung.

Die App weist macOS 26 als Mindestversion aus. `make ui-build` legt
`dist/THIRD_PARTY_LICENSES` (falls erzeugt) nach `Contents/Resources/` und
signiert danach über `scripts/sign-macos.sh app`: Developer ID mit Hardened
Runtime, wenn `APPLE_SIGNING_IDENTITY` gesetzt ist, sonst ad hoc. Lokale
Dev-Pakete sind keine veröffentlichten Release-Pakete.

Der PKG-Payload installiert die App nach `/Applications`, Programme nach
`/usr/local/bin`, Vendor-Bundles nach `/usr/local/libexec/vzctl` und gemeinsame
Metadaten nach `/usr/local/share/vzctl`. Die App-Komponente ist nicht relocatable;
eine vorhandene Build- oder Runtime-Kopie darf das Installationsziel nicht ändern.

## Installer-Reihenfolge

1. `preinstall` beendet VM-Helper des Console-Users graceful, danach Supervisor,
   Edge und Net. Für Net gelten maximal 60 Sekunden. Kein SIGKILL und kein
   `kickstart -k`. Ein Timeout oder ein verbleibender Prozess einer anderen
   Sitzung verweigert den Austausch.
2. Erst nach erfolgreichem `preinstall` ersetzt Installer den Payload.
3. `postinstall` schreibt Runtime-Dateien und LaunchAgent-Plists mit der UID des
   Console-Users. Die Programme liegen bereits vollständig vor; Startreihenfolge
   ist Net → Edge → Supervisor. Jeder Dienst muss seinen Socket bereitstellen.
   Ein Startfehler wird als Fehler zurückgegeben. Der Job-PATH enthält Homebrew.

Installiert wird ausschließlich auf dem aktuellen Startvolume. Ohne Console-User
werden nur die globalen Dateien installiert. Die Hooks stoppen
keine fremden Nutzersitzungen; vorhandene Prozesse müssen vor dem Update beendet
werden. Eine fehlgeschlagene Nachinstallation kann bereits gestartete Dienste
zurücklassen und benötigt Diagnose; sie wird nicht als Erfolg ausgegeben.

`make test-packaging` prüft Payload, Versionskonflikte, qemu-Relokation,
Prüfsummen, Stop-/Startreihenfolge und Fehlerpfade in temporären Verzeichnissen
mit Fake-Binaries und Fake-Diensten. Native Signatur-, Installer- und
Live-Update-Abnahme erfolgt separat; diese Tests installieren nichts.

## Release nur aus CI

Veröffentlicht wird ausschließlich durch `.github/workflows/release.yml`
(Push eines `v*`-Tags oder `workflow_dispatch` mit vorhandenem Tag; der Workflow
erzeugt keine Tags). Der Release-Workflow verwendet `PACKAGE_UI: native`. Für die
Übergangsversion veröffentlicht er je ein TAR, PKG und DMG mit `-native` und
`-tauri-compat`. Der Tag bestimmt für beide dieselbe Version. Ein expliziter
lokaler Build mit `PACKAGE_UI=tauri` erzeugt die historischen Namen ohne UI-Suffix.

Der Build-Job hat `contents: read`, `id-token: write` und `attestations: write`.
Unmittelbar nach dem Checkout vergleicht er den Tag mit den Versionsangaben
der Cargo-, Swift-, UI- und Tauri-Quellen. Vor dem Taggen lässt sich dieselbe
Prüfung lokal mit `python3 scripts/package-metadata.py --check-source-versions . "v$version"`
ausführen, wobei `version` die geplante Produktversion enthält.
Parallel dazu führt der Job `verify` Tests und Lint für denselben Tag aus. Der
Publish-Job startet erst, wenn beide Jobs erfolgreich sind. Nur `verify` liest
Caches von `main`; der Build-Job verwendet keine. Er wählt den Signiermodus und
importiert vorhandene Zertifikate in einen temporären Schlüsselbund. Er baut und signiert CLI,
Daemons und Vendor-Binaries einmal (`QEMU_IMG_BUILD=source`).
Für jede UI baut er die App mit ihren eigenen
Lizenzhinweisen, prüft den von `--app-path` gemeldeten Bundle-Pfad und
notarisiert die Apps gemäß Releaseprofil vor dem Verpacken. Nach dem Stapling
der PKGs und DMGs aktualisiert er deren SHA-256-Dateien. Ein gemeinsames
Quellarchiv deckt die gebündelten GPL-/LGPL-Komponenten ab. `SHA256SUMS`
und die Provenienz-Attestierung umfassen alle Pakete und das Quellarchiv.
Unmittelbar vor dem Upload prüft der macOS-26-Runner für jede gebaute Variante
Paketinhalt, Metadaten und Signaturen. Mit Developer ID für App und Installer
und bestätigten Notartickets für alle Apps, PKGs und DMGs verwendet er die
folgenden Gatekeeper-Prüfungen.

- `syspolicy_check distribution` für die App im entpackten PKG und im schreibgeschützt eingehängten DMG.
- `spctl --assess --type install` für das separate PKG und den Installer im DMG.
- `spctl --assess --type open --context context:primary-signature` für das auszuliefernde DMG.

Ein deaktivierter Gatekeeper auf dem Runner oder eine Ablehnung blockiert
bei diesem Profil den Upload und die Veröffentlichung. Fehlt das vollständige
Releaseprofil, weist der Release-Text Gatekeeper als `not assessed` aus.
Die Abnahme mit echten Release-Zugangsdaten ist unter #108 offen.
[Prüfbefehle von Apple DTS](https://developer.apple.com/forums/thread/130560)

Der Publish-Job hat als einziger `contents: write`. Ein fehlendes Release wird als Draft
angelegt (`--verify-tag`), Assets werden mit `--clobber` hochgeladen, danach
veröffentlicht. Ein erneuter Lauf für denselben Tag ersetzt die Assets und
aktualisiert die Angaben zu Signaturen, Notartickets und Gatekeeper im Release-Text.
Attestierungen brauchen ein öffentliches Repository oder GitHub Enterprise
Cloud; in privaten Repositories ist der Schritt nicht blockierend.

## Sparkle-Updates für die native App

Die native Release-App verwendet den signierten Appcast unter
`https://frankhildebrandt.github.io/vzctl/appcast.xml`. Vorabversionen nutzen
`appcast-preview.xml`. Sparkle prüft alle 24 Stunden, solange die App läuft. Im App-Menü gibt es die manuelle Prüfung.
Unter **Einstellungen → Updates** lässt sich die automatische Prüfung ausschalten.
Sparkle installiert nach Bestätigung das reguläre native PKG mit den bestehenden
Installerhooks. Automatische Downloads und Installationen sind deaktiviert.

Einmalig das EdDSA-Schlüsselpaar mit
`bin/generate_keys --account dev.vzctl.ui` erzeugen. Sparkle speichert den
privaten Schlüssel unter diesem Account im macOS-Schlüsselbund. Den öffentlichen
Schlüssel als GitHub-Actions-Variable `SPARKLE_PUBLIC_KEY` hinterlegen. Den
privaten Schlüssel mit `bin/generate_keys --account dev.vzctl.ui -x DATEI`
exportieren und als GitHub-Actions-Secret `SPARKLE_PRIVATE_KEY` hinterlegen.
Für Folge-Updates denselben Schlüssel verwenden. Releases mit diesem Profil
benötigen Developer-ID-Signierung und Notarisierung für App und Installer.

Die Release-CI signiert nach der Gatekeeper-Prüfung das fertige native PKG
und den Appcast. Die Dev-Pipeline veröffentlicht den höchsten signierten Stand
jeweils für stabile Versionen und für Vorabversionen. Der Feed für
Vorabversionen bietet auch Nachfolger aus stabilen Releases an. Pro Release
wird das Paket über SHA-256 und Sparkles EdDSA-Signatur geprüft. Sparkle nutzt eine numerische Bundle-Version, die
Alpha-, Beta- und RC-Stände vor der zugehörigen stabilen Version sortiert.
Builds ohne gesetzten öffentlichen Schlüssel verwenden kein Update-Profil.

## Signierung und Notarisierung

`scripts/sign-macos.sh` kapselt Signatur, Prüfung und Notarisierung. Der
Release-Text nennt App- und Installer-Signatur einzeln. Mit App-Zertifikat und
App-Identität signiert der Workflow Apps und DMGs mit Developer ID. Fehlt die
Installer-Identität, bleibt das PKG unsigniert und die Notarisierung von PKG
und DMG entfällt. Ohne App-Zertifikat oder App-Identität baut der Workflow
weiterhin ad hoc signierte Apps und unsignierte PKGs und DMGs. Der Release-Text
kennzeichnet diesen Fall mit einer Warnung.

| Secret | Inhalt |
|---|---|
| `APPLE_CERTIFICATE` | Base64 einer `.p12` mit *Developer ID Application* und *Developer ID Installer* (inkl. Schlüssel) |
| `APPLE_CERTIFICATE_PASSWORD` | Passwort der `.p12` |
| `APPLE_SIGNING_IDENTITY` | z. B. `Developer ID Application: Name (TEAMID)` |
| `APPLE_INSTALLER_SIGNING_IDENTITY` | z. B. `Developer ID Installer: Name (TEAMID)` (`pkgbuild --sign`) |
| `APPLE_API_KEY`, `APPLE_API_ISSUER`, `APPLE_API_KEY_P8` | Notarisierung per App-Store-Connect-API-Key (Key-ID, Issuer-ID, Base64 der `.p8`) — bevorzugt |
| `APPLE_ID`, `APPLE_PASSWORD`, `APPLE_TEAM_ID` | alternativ Notarisierung per Apple-ID + app-spezifischem Passwort |

Developer-ID-Signaturen nutzen Hardened Runtime und sicheren Zeitstempel für
alle Mach-O-Dateien (eigene Binaries, Caddy, Dex, qemu-img und dessen dylibs,
App). `vz-helper`, `vz-supervisor` und `vz-net` erhalten exakt
`packaging/macos/vzctl.entitlements` (`com.apple.security.virtualization`),
alle anderen Binaries keine Entitlements; `sign-macos.sh verify` erzwingt das.
`com.apple.vm.networking` und `get-task-allow` sind in Release-Builds verboten
(`daemon/VzHelper.entitlements` bleibt nur für lokale Debug-Builds). Notarisiert
und gestapelt werden App, `.pkg` und `.dmg`; die Binaries im tar.gz sind
dieselben signierten Dateien und über ihre cdhashes vom Notarisierungsticket
erfasst (Online-Prüfung, kein Stapling für tar.gz möglich).

## Drittanbieter-Lizenzen und Corresponding Source

`scripts/third-party-licenses.py` erzeugt `THIRD_PARTY_LICENSES` aus
`cargo metadata --locked` (Workspace und Tauri, normale + Build-Abhängigkeiten
für `aarch64-apple-darwin`), den npm-Produktionsabhängigkeiten der UI und den
Go-Modulen des Guest-Agents.
Die native Variante führt Yams und das darin eingebettete C-Target `CYaml` (LibYAML)
sowie SwiftTerm und dessen von Ghostty übernommene Link-Prüfung mit ihren
jeweiligen MIT-Lizenztexten auf. Der Pin `swift-argument-parser` gehört zum
SwiftTerm-Werkzeug `termcast` und wird nicht in die App gelinkt. Beta- und
Produktions-App enthalten diese Texte auch einzeln in `Contents/Resources/`. Der LibYAML-Text stammt aus
der von Yams übernommenen Fassung und ist in den drei nachgezogenen Upstream-Commits
bytegleich. [LibYAML-Original](https://github.com/yaml/libyaml/blob/acd6f6f014c25e46363e718381e0b35205df2d83/License) · [Import in Yams](https://github.com/jpsim/Yams/commit/409e565756cfdf50642a59c8f4290a6961fe7f1d) · [Nachgezogene Änderungen](https://github.com/jpsim/Yams/commit/c7a3398466895c46c875966fc9da6ad11619bce6)

Die erzeugte Lizenzsammlung liegt im tar.gz, unter `/usr/local/share/vzctl/`,
im DMG und in `vzctl.app/Contents/Resources/`.
`make check-third-party-licenses` (CI) bricht bei fehlenden Lizenzangaben oder
Lizenzen außerhalb der Allowlist ab; `cargo deny` prüft dieselbe Allowlist
(`deny.toml`).

Vendor-Pins: Caddy per SHA-256 des Release-Archivs, Dex per Commit-SHA des Tags
(`go build -mod=readonly`), Builder-Appliance per datiertem Debian-Snapshot mit
SHA-512, QEMU per SHA-256 des Quell-Tarballs. Release-Pakete enthalten
qemu-img nur aus dem gepinnten Source-Build (`BUILD=source`); `package-macos.sh`
verweigert für Release-Tags jedes andere Bundle. Das Bundle enthält den vollen
GPL-2.0-Text (`LICENSE`), `licenses/` (QEMU COPYING/COPYING.LIB sowie die
Lizenztexte der gebündelten glib/gettext/pcre2-dylibs) und `SOURCES`
(Komponente, Version, Lizenz, Quell-URL, SHA-256). Daraus baut
`scripts/corresponding-source.sh` das Release-Asset
`vzctl-<tag>-corresponding-source.tar.gz` mit verifizierten Quellarchiven,
Homebrew-Rezepten und Lizenztexten.
