# Changelog

Alle nennenswerten Änderungen an vzctl. Format angelehnt an
[Keep a Changelog](https://keepachangelog.com/de/1.1.0/); Versionen folgen
SemVer mit Pre-Release-Suffix (`-alphaN`). Ältere Releases (`v0.1.0-alpha1`
bis `v0.2.0-alpha3`) sind nur über ihre GitHub-Releases dokumentiert.

## [Unreleased]

### Security

- `rmcp` 3.12 (RUSTSEC-2026-0457/0461/0462), `url` 2.5.9, `cookie` 0.18.3,
  `tokio` 1.54.1, `rustix` 1.1.6 in Workspace- und Tauri-Lock.
- `vzctl-oidc-simple`: `jsonwebtoken` 12 + `rsa` 0.10 (Marvin Attack
  RUSTSEC-2023-0071, `crypto-bigint` RUSTSEC-2026-0387).
- UI: `zod` ≥ 4.6.6; Dev: `happy-dom` 21; Docs: `astro` 7.4.13.

### Release / Supply Chain (#91)

- Releases nur aus dem Release-Workflow, idempotent (Draft → Upload
  `--clobber` → Publish), Build-Provenance-Attestierung, Build- und
  Upload-Job mit getrennten Rechten.
- Developer-ID-Signierung mit Hardened Runtime, `pkgbuild --sign`,
  `notarytool` + `stapler`, sobald die Secrets gesetzt sind; ohne Secrets
  ad-hoc mit deutlicher Warnung. Entitlements nur noch
  `com.apple.security.virtualization` (vz-helper, vz-supervisor, vz-net).
- qemu-img in Releases immer aus dem gepinnten Source-Build, vollständige
  GPL-2.0-/LGPL-Texte im Paket, Corresponding-Source-Archiv als Release-Asset.
- Caddy per SHA-256, Dex per Commit-SHA (`-mod=readonly`), Builder-Appliance
  per datiertem Debian-Snapshot + SHA-512 gepinnt.
- `THIRD_PARTY_LICENSES` (Rust, Tauri, npm-Prod, Go) in tar.gz, pkg, dmg und
  App; CI prüft Lizenz-Metadaten.
- CI: SHA-gepinnte Actions, Rechte pro Job, `rust-toolchain.toml`,
  Cargo-Cache, clippy `-D warnings` (Workspace + Tauri), Tauri-Tests,
  UI-Lint, `go vet`, Guest-Agent-Tests mit `-race` auf Linux, `cargo audit`,
  `cargo deny`, `npm audit`, `govulncheck`, Dependabot.
- `CONTRIBUTING.md` (DCO), `SECURITY.md`, Lizenzfelder für UI, Tauri und
  Guest-Agent; `guest-agent/go.mod` auf Go 1.26 (wie CI).

## [0.3.0-alpha4] – 2026-10-20

### Added

- K3s-Unterstützung und Service-Controller (Stack-Manifestreferenzen,
  `examples/k3s`).
- `vzctl-mcp`: stdio-MCP-Server zur Agent-Steuerung.
- Observability: Stack-Probes, `status`/`watch`, Debug-Datenquellen,
  Guest-`iwatch`-Logstreaming in CLI und UI.
- Guest-systemd-Services in CLI, Agent und UI (`vm services`).
- Versionierte Ubuntu-/Debian-Pulls mit OS-/Versionsauswahl; vendored
  qemu-img und Live-Fortschritt für Bake/Seal.
- UI: VM-Shell-Workspace, Logs-Seite, wiederverwendbares UI-Kit.
- Öffentliche Doku (Astro Starlight, GitHub Pages).

### Fixed

- Ingress: ein gemeinsamer Caddy für Multi-Projekt-SNI auf :80/:443;
  Loopback-Gateway-Recovery nach `dns-bind`-Flaps.
- DNS: Reverse-Authority auf Hypernetwork-CIDRs begrenzt, `vz-edge`-DNS
  gehärtet.
- VM: konfigurierte Disk als Shared-Base-Root; Helper-Startvalidierung.

### Release

- macOS-Pakete (tar.gz, pkg, dmg) mit Versions-Guard und Installer-Hooks
  (graceful Stop, Startreihenfolge net → edge → supervisor). Ad-hoc signiert,
  nicht notarisiert.

[Unreleased]: https://github.com/frankhildebrandt/vzctl/compare/v0.3.0-alpha4...HEAD
[0.3.0-alpha4]: https://github.com/frankhildebrandt/vzctl/releases/tag/v0.3.0-alpha4
