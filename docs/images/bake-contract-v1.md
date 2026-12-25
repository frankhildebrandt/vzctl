# Image Bake Contract v1

`vzctl image bake <alias> --tag <tag>` baut den Guest-Agent in ein zuvor
gepulltes Raw-Objekt ein, ohne das content-addressed Pull-Objekt zu
verändern. Das Ergebnis ist ein **getaggtes** Artefakt.

```bash
vzctl image pull ubuntu-latest
vzctl image bake ubuntu-latest --tag v1
vzctl image seal ubuntu-latest --tag v1
```

Bake ist der **Fallback**. Standard für clone-safe Katalog-Aliase ist das
unveränderte Pull-Objekt; der Guest-Agent installiert sich dann beim ersten Boot
aus dem NoCloud-Seed (siehe [Pull Contract](pull-contract-v1.md) und
[Guest-Agent v1](../specs/guest-agent-v1.md), „Agent install“). Bake braucht man
für nicht clone-safe Images (z. B. `arch-latest`), eigene Images und
eingebackene Anpassungen. Danach folgt [Seal](seal-contract-v1.md).

`--tag` ist Pflicht (1–64 `[A-Za-z0-9][A-Za-z0-9._-]*`). Tags sind unabhängige
Artifact-Pins; mehrere Tags dürfen parallel existieren.

## Zustandsmaschine

| Zustand | Pfad | Manifest |
|---|---|---|
| pulled | `objects/<sha>.raw` | `tags` leer oder ohne Eintrag |
| baked | `baked/<canonical>@<tag>.raw` | `tags.<tag>.baked=true`, `baked_image…` |
| sealed | `sealed/<canonical>@<tag>.raw` | `tags.<tag>.sealed=true`, `sealed_image…` |

- Pull-Objekte bleiben immutable.
- Bake kopiert das Pull-Objekt nach `baked/<canonical>@<tag>.raw`, customized nur die Kopie.
- `image seal --tag` materialisiert aus dem Bake-Tag wenn vorhanden, sonst aus `objects/`.
- Bake auf **dasselbe** schon sealed Tag → `unchanged`, außer die Guest-Toolkit-Version
  (`guest-agent/VERSION`) ist älter als der Host; dann Rebake erlaubt. Explizit:
  `image rebake <alias> --tag <tag>` oder `image bake --force` + `image seal --force`.
- Bake auf ein anderes Tag bleibt erlaubt.
- Idempotent: gleiches Tag + gleicher `agent_version` → `summary.change=unchanged`.

## Backend

Gleiches Backend wie Seal: lokales `virt-customize` oder Builder-VM. Beide
rufen das gemeinsame Skript `guest-agent/scripts/install-agent --force` auf,
das auch der First-Boot-Pfad nutzt (systemd und OpenRC).
Der CLI-Build kompiliert den Linux/arm64-Agenten mit Go und bettet ihn mit
seinen Init-Dateien in `vzctl` ein. Die Version kommt aus `guest-agent/VERSION`.
Eine abweichende `VZCTL_AGENT_VERSION` wird beim Bau der CLI gesetzt.
Laufzeit und Metadaten verwenden dieselbe eingebettete Version. `iwatch` kommt von GitHub Releases
(`linux_arm64` von GitHub `releases/latest`, Override
`VZCTL_IWATCH_VERSION` / lokal `VZCTL_IWATCH_BIN`) nach
`/usr/local/bin/iwatch`. Geprüfte Releases liegen unter
`$VZCTL_STATE_DIR/guest-utils/iwatch/{tag}/` und werden ohne Netz wiederverwendet.
Fehlender Download/Checksum → Exit `12`.

## CLI-/JSON-Vertrag

Command `image.bake`. Payloads: `summary.change=baked|unchanged`,
`image.{alias,canonical_alias,tag,path,baked,agent_version}`.

| Exit | Bedeutung |
|---|---|
| `0` | gebacken oder unverändert |
| `2` | Usage (inkl. fehlendes/`ungültiges` `--tag`) |
| `3` | Alias fehlt |
| `12` | Backend, Staging oder Helper nicht verfügbar |
| `13` | Bake/`virt-customize` fehlgeschlagen |
| `15` | Manifest/State inkonsistent |
