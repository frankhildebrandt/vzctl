# macOS-Pakete v1

`make package` baut Release-Binaries, Tauri-App und Vendor-Abhängigkeiten.
`scripts/package-macos.sh` erzeugt TAR, PKG und DMG samt SHA-256-Dateien unter
`dist/`. Der Paketbau führt keine Installation aus.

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
erzeugt keine Tags). Ablauf im Build-Job (`contents: read`, `id-token`/
`attestations: write`): `make ci lint` → Signiermodus bestimmen → Zertifikate
in einen temporären Keychain importieren → `make release` →
`make third-party-licenses` → `make ui-build` → `QEMU_IMG_BUILD=source make
vendor` → `sign-macos.sh vendor|verify` → App notarisieren → Paketbau →
pkg/dmg notarisieren und stapeln → `make corresponding-source` →
`SHA256SUMS` → `actions/attest-build-provenance`. Der Publish-Job hat als
einziger `contents: write` und ist idempotent: fehlendes Release wird als Draft
angelegt (`--verify-tag`), Assets werden mit `--clobber` hochgeladen, danach
veröffentlicht. Ein erneuter Lauf für denselben Tag ersetzt nur die Assets.
Attestierungen brauchen ein öffentliches Repository oder GitHub Enterprise
Cloud; in privaten Repositories ist der Schritt nicht blockierend.

## Signierung und Notarisierung

`scripts/sign-macos.sh` kapselt Signatur, Prüfung und Notarisierung. Developer
ID ist aktiv, sobald die Secrets gesetzt sind; sonst wird ad hoc signiert, der
Workflow warnt sichtbar („UNSIGNED (ad-hoc)“) und der Release-Text trägt eine
Warnung. Repository-Secrets:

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
Go-Modulen des Guest-Agents. Es liegt im tar.gz, unter
`/usr/local/share/vzctl/`, im DMG und in `vzctl.app/Contents/Resources/`.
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
