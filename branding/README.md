# vzctl · Klon-V

Zwei parallele Schenkel wachsen aus demselben Fuß. Sie stehen für eigenständige VMs,
die ihr versiegeltes Basis-Image teilen. Der kurze linke Schenkel schließt das V.
Entworfen mit GPT Image (GPT-6.2 Astra), danach als Vektor von Hand gezeichnet.

| Quelle | Einsatz |
| --- | --- |
| `vzctl-mark.svg` | Zeichen mit `currentColor`; Quelle für `AppIcon.icon/Assets/mark.svg` der nativen App |
| `vzctl-favicon.svg` | Doku: Favicon, Header und Hero (`#0f6a5a`, für 16 px verstärkt) |
| `vzctl-app-icon.svg` | Referenz für das App-Icon (der frühere Tauri-Iconsatz wird nicht mehr erzeugt) |

Die native App nutzt `apps/vzctl-macos/AppIcon.icon` (Icon Composer, Liquid Glass).
`build-app.sh` kompiliert es mit `actool` zu `Assets.car` und `AppIcon.icns`.

Nach jeder Änderung an einer Quelle `scripts/sync-branding.sh` ausführen und die
erzeugten Dateien mit committen.
