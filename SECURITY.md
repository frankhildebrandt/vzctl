# Security Policy

## Unterstützte Versionen

vzctl ist Alpha-Software. Sicherheitskorrekturen erscheinen nur im jeweils
neuesten Release (aktuell die `0.3.x`-Alphas) und auf `main`. Unterstützt wird
ausschließlich macOS 26 oder neuer auf Apple Silicon.

## Schwachstelle melden

Bitte **keine** öffentlichen Issues für Sicherheitslücken.

1. Bevorzugt: GitHub *Private vulnerability reporting* dieses Repositorys
   („Security“ → „Report a vulnerability“).
2. Falls das nicht verfügbar ist: den Maintainer über GitHub
   (`frankhildebrandt`) kontaktieren und um einen privaten Kanal bitten.

Hilfreich sind: betroffene Version/Commit, Komponente (CLI, `vz-supervisor`,
`vz-net`, `vz-edge`, `vz-helper`, `vz-dns-bind`, Guest-Agent, UI, Installer),
Reproduktionsschritte, Auswirkung und ggf. ein Vorschlag zur Behebung.

## Ablauf

- Eingangsbestätigung innerhalb von 7 Tagen.
- Ersteinschätzung (Schweregrad, betroffene Versionen) innerhalb von 14 Tagen.
- Koordinierte Veröffentlichung nach verfügbarem Fix; Credits auf Wunsch.

## Scope-Hinweise

- `vzctl-oidc-simple` ist ein Dev-only-IdP und nicht für produktive
  Identitäten gedacht; Befunde sind trotzdem willkommen.
- Root-Komponenten (`vz-dns-bind`, `/etc/resolver`-Schreibpfad) und der
  Guest-Agent (vsock, Token-Auth, `NOPASSWD`-sudo im Gast) sind besonders
  relevant.
- Gebündelte Drittkomponenten (Caddy, Dex, qemu-img) bitte zusätzlich upstream
  melden.

## Release-Integrität

Releases entstehen ausschließlich im GitHub-Release-Workflow. Jede Version
enthält `SHA256SUMS`; sofern verfügbar zusätzlich eine Build-Provenance-
Attestierung (`gh attestation verify <datei> -R frankhildebrandt/vzctl`).
Developer-ID-Signierung und Notarisierung sind im Release-Text ausgewiesen;
als „UNSIGNED (ad-hoc)“ markierte Releases sind nicht notarisiert.
