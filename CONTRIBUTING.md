# Mitwirken an vzctl

Danke für das Interesse! Bitte vor einem Beitrag lesen:
[`LICENSE`](LICENSE) (vzctl Public License v1, source-available),
[`AGENTS.md`](AGENTS.md) (Projektregeln) und [`SECURITY.md`](SECURITY.md)
(Sicherheitsmeldungen nie als öffentliches Issue).

## Lizenz der Beiträge

Beiträge werden unter derselben Lizenz wie das Projekt eingebracht
([`LICENSE`](LICENSE), „inbound = outbound“). Diese Datei ändert keine
Lizenzbedingungen.

## Developer Certificate of Origin (DCO)

Jeder Commit braucht eine `Signed-off-by`-Zeile mit echtem Namen und
erreichbarer E-Mail. Damit bestätigst du das DCO 1.1 (unten):

```sh
git commit -s -m "fix(dns): …"
```

Vergessen? `git commit --amend -s` bzw. `git rebase --signoff main`.
Commits mit KI-Unterstützung zusätzlich mit `Co-Authored-By:` kennzeichnen;
die Sign-off-Verantwortung bleibt beim menschlichen Autor.

```
Developer Certificate of Origin
Version 1.1

Copyright (C) 2004, 2006 The Linux Foundation and its contributors.

Everyone is permitted to copy and distribute verbatim copies of this
license document, but changing it is not allowed.


Developer's Certificate of Origin 1.1

By making a contribution to this project, I certify that:

(a) The contribution was created in whole or in part by me and I
    have the right to submit it under the open source license
    indicated in the file; or

(b) The contribution is based upon previous work that, to the best
    of my knowledge, is covered under an appropriate open source
    license and I have the right under that license to submit that
    work with modifications, whether created in whole or in part
    by me, under the same open source license (unless I am
    permitted to submit under a different license), as indicated
    in the file; or

(c) The contribution was provided directly to me by some other
    person who certified (a), (b) or (c) and I have not modified
    it.

(d) I understand and agree that this project and the contribution
    are public and that a record of the contribution (including all
    personal information I submit with it, including my sign-off) is
    maintained indefinitely and may be redistributed consistent with
    this project or the open source license(s) involved.
```

## Entwicklung

- Voraussetzungen: macOS 26+ (Apple Silicon), Rust laut
  [`rust-toolchain.toml`](rust-toolchain.toml), Swift 6, Go 1.26, Node 22.
- `make help` listet alle Targets. Vor einem PR mindestens:
  `make fmt-check test lint`, bei UI-Änderungen `make ui-check`,
  bei Dependency-Änderungen `make audit check-third-party-licenses`.
- Builds bleiben warning-frei (Rust `-D warnings`, Swift
  `-warnings-as-errors`, clippy `-D warnings`).
- `make install` stoppt laufende Agents vor dem Binary-Austausch; `vz-net`
  wird nur graceful beendet.
- Commits im Conventional-Commits-Stil (`feat:`, `fix:`, `ci:`, `docs:`,
  `chore(deps):` …) mit Issue-Referenz (`#123`).
- Neue Dependencies: Lizenz muss in der Allowlist von `deny.toml` bzw.
  `scripts/third-party-licenses.py` stehen; Lockfiles mitcommitten.

## Pipelines

| Workflow | Auslöser | Aufgabe |
| --- | --- | --- |
| `pr.yml` | Pull Request | Checks, Audit und Doku-Build; Paket- und Fensterabnahme bei passenden Änderungen |
| `dev.yml` | Push auf `main` | Checks, Dev-Pakete, Audit, Doku; schreibt als einzige die Build-Caches |
| `release.yml` | `v*`-Tag | prüft, baut, signiert und veröffentlicht |

`_checks.yml`, `_package.yml` und `.github/actions/` sind gemeinsame Bausteine.
Branches ohne PR prüfen: `gh workflow run pr.yml --ref <branch>`.

## Releases

Releases baut und veröffentlicht ausschließlich
[`.github/workflows/release.yml`](.github/workflows/release.yml) beim Push
eines `v*`-Tags (Details: [`docs/specs/macos-packaging-v1.md`](docs/specs/macos-packaging-v1.md)).
Lokale `make package`-Artefakte sind Dev-Pakete und werden nicht verteilt.
Änderungen gehören in [`CHANGELOG.md`](CHANGELOG.md) unter „Unreleased“.
