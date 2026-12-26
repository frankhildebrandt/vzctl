# Stack-Lock v1

`vzctl stack lock -C ./lab` löst die Git-Quellen und Basisimages aus
[`hypernetwork.config.yaml`](hypernetwork-v1.md) auf. Der Befehl schreibt
`lab/hypernetwork.lock.json`. Die YAML bestimmt weiterhin, welche Quellen,
Aliase und Tags der Stack verwenden soll. Das Lockfile hält den dazu
geprüften Stand fest. Es kann zusammen mit der YAML versioniert werden.

## Dateiformat

Das folgende Beispiel nutzt synthetische Commit-IDs und Prüfsummen.

```json
{
  "apiVersion": "vzctl.dev/stack-lock/v1",
  "sources": {
    "app": {
      "commit": "0123456789abcdef0123456789abcdef01234567"
    }
  },
  "images": {
    "base": {
      "from": "ubuntu-latest",
      "canonical_alias": "ubuntu-latest",
      "tag": "v1",
      "upstream_digest": "sha256:1111111111111111111111111111111111111111111111111111111111111111",
      "sha256": "2222222222222222222222222222222222222222222222222222222222222222",
      "sealed_sha256": "3333333333333333333333333333333333333333333333333333333333333333"
    }
  }
}
```

- `sources` und `images` enthalten genau die jeweiligen YAML-Schlüssel in
  lexikografischer Reihenfolge. Eine leere Map wird als `{}` geschrieben.
- `commit` ist die vollständige Git-Objekt-ID mit 40 oder 64 Hex-Ziffern.
- `from` ist der gewünschte Alias, `canonical_alias` der im lokalen Store
  aufgelöste Alias. `sha256` bezeichnet das normalisierte Pull-Objekt.
  Falls das Manifest Quellmetadaten hat, enthält `upstream_digest` den
  Download-Digest mit Präfix `sha256:` oder `sha512:`.
- Nur mit `tag` erscheint zusätzlich `sealed_sha256` für die versiegelte
  Raw-Datei. SHA-256-Werte haben 64, SHA-512-Werte 128 kleine Hex-Ziffern.
- UTF-8, zwei Leerzeichen Einrückung, abschließender Zeilenumbruch.
  Pfade, URLs, Zugangsdaten, Hooks, Zeiten und Hostdaten bleiben außerhalb
  der Datei. Doppelte Schlüssel sind ungültig.

Nach der Auflösung nimmt die CLI kurz die Schreibsperre der YAML und
prüft, ob sich die Eingaben oder das Lockfile inzwischen geändert haben.
Dann schreibt sie eine temporäre Datei im Zielverzeichnis, ruft `fsync`
auf und benennt die Datei atomar um.
Bei gleichen Bytes bleibt die vorhandene Datei unverändert. Symlinks,
fremde Formate und unbekannte Versionen werden nicht überschrieben.

## Git-Quellen

Bei `path` muss der vorhandene Checkout am Wurzelverzeichnis seines
Git-Worktrees angegeben sein. Der lokale Stand zählt, auch wenn ein Remote
weiter ist. Bei `branch: auto` ist auch ein detached `HEAD` möglich.
Ein fester Branch muss ausgecheckt sein. Wie bei `stack sources status`
blockieren lokale Änderungen an getrackten Dateien, einschließlich des
Index. Ungetrackte Dateien gehören nicht zum Commit.

Enthält der Checkout die Lockdatei selbst, bleibt genau diese Datei bei
der Git-Prüfung außen vor. Ein Commit kann seine eigene ID nicht enthalten.
Deshalb folgt vzctl beim Auflösen von `HEAD` den Eltern aufeinanderfolgender
Commits, die ausschließlich diese Lockdatei ändern. Leere Commits und
Merges zählen. Erst Projektänderungen committen, danach die Lockdatei
erzeugen und separat committen. In CI dafür genügend Historie auschecken.

Bei `url` fragt vzctl mit `git ls-remote` exakt `refs/heads/<branch>` ab.
Ein gleichnamiger Tag zählt nicht. Der Zugriff läuft ohne interaktive
Rückfragen mit dem Git-Timeout der Sources. Ein vorhandener verwalteter
Klon muss sauber sein und zu Branch und Commit passen. Fehlt der Klon,
genügt der Remote-Stand. Kein Lock-Befehl klont, holt Objekte, wechselt
den Branch, führt Stack-Hooks aus oder setzt Dateien zurück.

## Images

Die CLI verwendet die lokalen Alias-Manifeste aus dem
[Image-Store](../images/pull-contract-v1.md) einschließlich
`VZCTL_IMAGES_DIR`. Sie liest die für die VM gewählte Datei und prüft ihren
SHA-256 gegen das Manifest. Die Basisdatei muss schreibgeschützt sein.
Ohne Tag zählt das Pull-Objekt, auch wenn versiegelte Tags vorhanden sind.
Mit Tag braucht die passende versiegelte Raw-Datei einen gültigen
[Seal-Marker](../images/seal-contract-v1.md). Ein gebackenes
Zwischenergebnis reicht nicht aus.

Für einen zweiten Mac die gleichen Artefakte vorab bereitstellen. Für den
Download lässt sich `upstream_digest` mit `image pull --expect-digest`
prüfen. Ein erneuter Bake oder Seal kann andere Bytes erzeugen. Das Lockfile
transportiert keine Images. Es fragt keinen aktuellen Upstream-Katalog ab.
Es erfasst weder Container-Tags noch bereits beschriebene VM-Platten.

## Prüfung und Apply

`stack lock --check` prüft ohne Supervisor. `plan --locked` und
`apply --locked` führen dieselbe Prüfung vor dem ersten Supervisor-Aufruf
aus. Fehler nennen die betroffenen Schlüssel, etwa `sources.app` oder
`images.base`. Eine fehlende oder unerwartete Zuordnung, eine andere
Version, ein nicht verfügbarer Stand oder eine Abweichung führen zu Exit
`3`. Auch `--force` gibt keinen abweichenden Stand frei. Nur der explizite
Schreibbefehl aktualisiert das Lockfile.

Der Reconciler prüft die Eingaben beim erneuten Laden der YAML, vor
Netzänderungen und vor Abschluss erneut. Er reicht den geprüften Pfad an
`vm create` weiter. Mit `--locked` lädt, baut oder versiegelt er keine Images.
Während desselben Aufrufs erkennt vzctl ersetzte Dateien über die lokale
Dateiidentität und Änderungszeiten. Diese Daten gelangen nicht ins Lockfile.
Die Prüfung sperrt externe Git- und Dateizugriffe nicht. Bereits ausgeführte
Schritte werden bei einer späteren Änderung nicht zurückgerollt.

Der [Journal-Hash](../adr/0003-apply-state.md) eines gesperrten Apply
berücksichtigt den Inhalt des Lockfiles. `plan --locked` prüft, ob
`apply --locked --resume` denselben Stand fortsetzen kann. Bei geändertem
Stand oder abweichendem Prüfmodus endet ein Resume mit Exit `5`. Ein
offenes gesperrtes Journal wird von `stack sources update` weder fortgesetzt
noch automatisch verworfen. Ein explizites `apply --abort` bleibt möglich.
Aufrufe ohne `--locked` brauchen und lesen kein Lockfile.

Siehe auch [CLI-Vertrag](cli-contract-v1.md#vzctl-stack-lock) und
[CI-Beispiel](../../apps/docs/src/content/docs/docs/guides/hypernetwork.md#beispiel-für-die-ci).
