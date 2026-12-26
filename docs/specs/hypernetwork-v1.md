# hypernetwork/v1

`hypernetwork/v1` ist der deklarative Desired State für einen vzctl-Stack.
Die Rust-Typen und das daraus erzeugte JSON Schema liegen in
`crates/vzctl/src/config.rs`.

## Validieren

```bash
vzctl validate -C ./examples/edge-dmz
vzctl validate -C ./examples/edge-dmz --format json
vzctl validate --schema > hypernetwork-v1.schema.json
```

`-C` akzeptiert ein Verzeichnis mit `hypernetwork.config.yaml` oder direkt
eine Config-Datei. Erfolg liefert Exit `0`, ungültige Config Exit `3` und
Usage-Fehler Exit `2`. Das JSON-Ergebnis folgt dem CLI-v1-Envelope.

Fehler enthalten einen JSON-Pfad und eine Art:

```json
{
  "kind": "semantic",
  "path": "$.spec.routes[0].via",
  "message": "route via references unknown VM \"missing-router\""
}
```

## Stack bootstrap (CLI)

Neue Stacks ohne UI scaffolden:

```bash
vzctl stack init ./my-lab --name my-lab
vzctl stack vm add web -C ./my-lab --network lan
mkdir -p ./my-lab/share
vzctl stack volume add app ./share -C ./my-lab
vzctl stack mount add web --source app --target /srv/app -C ./my-lab
vzctl validate -C ./my-lab
vzctl apply -C ./my-lab
```

`vzctl stack` mutiert nur `hypernetwork.config.yaml` (kein `.vzctl/diagram.json`).
Details: [CLI Contract v1](cli-contract-v1.md#vzctl-stack-initvmnetvolumemountcontainercompose).

## Pflichtstruktur

- `apiVersion: hypernetwork/v1`, `kind: Environment`
- `metadata.name`
- `spec.project` (nicht `default`: reserviert für die Default-Docker-VM `default/docker`), `spec.domain` mit Suffix `.vz.test`
- `spec.dns`, `images`, `networks`, `routes`, `policies`, `vms`
- Image: `from` (pull alias), `role: base`, optional `tag` (Artifact-Pin für
  sealed Bake/Seal, 1–64 `[A-Za-z0-9][A-Za-z0-9._-]*`)
- VM: `from`, `disk`, mindestens ein `networks[]` mit `name` und `ip`

Ein Image-Tag pinnt das registrierte, versiegelte Artefakt. Apply verwendet es
mit vorhandenem Raw und Sealmarker unverändert, auch wenn dessen Guest-Toolkit
älter ist oder keine Versionsangabe hat. `ensure_guest_utils` aktualisiert die
Gäste nach dem Start; ein CLI-Update baut das gemeinsame Base-Image nicht neu.
Ein ausdrücklich ausgeführtes `image bake … --tag …` bleibt möglich.
Eine Raw-Datei ohne passenden registrierten Tag gilt nicht als vorhandener Pin.

Ohne `tag` bootet die VM das gepullte Upstream-Image unverändert (kein Bake,
kein Seal). Das ist nur für Katalog-Aliase mit `clone_safe: true` erlaubt;
sonst meldet `validate` einen Fehler an `$.spec.images.<name>.tag` mit dem
Hinweis, einen Tag zu setzen. Apply pullt fehlende Aliase, `plan` meldet den
Image-Zustand `pulled` statt `sealed`, und `vm create` erhält den
Pull-Objektpfad `objects/<sha256>.raw`. Der Guest-Agent kommt dann beim ersten
Boot aus dem NoCloud-Seed (siehe [Guest-Agent v1](guest-agent-v1.md),
„Agent install“). Mit `tag` gilt der Bake/Seal-Pfad oben unverändert; er bleibt
für nicht clone-safe Images (z. B. `arch-latest`) und eigene Anpassungen nötig.

Netzwerk-Namen in YAML bleiben projektlokale kurze Keys, etwa `lan`.
Runtime-Antworten ergänzen eine stabile `NetworkRecord.id` und
`NetAttachment.network_id`; `name` beziehungsweise `network` bleiben kurz.
Clients verbinden Attachments und Aktionen über diese IDs, damit gleichnamige
Netze verschiedener Projekte getrennt bleiben. IDs werden aus den
Runtime-Antworten übernommen und nicht aus dem Anzeigenamen erraten.

`disk` ist die nutzbare Root-Kapazität der VM. Die Größe ist eine positive
ganze Zahl in GiB (`G`, `Gi`, `GB`, `GiB`) oder TiB (`T`, `Ti`, `TB`, `TiB`).
Groß- und Kleinschreibung sind gleichwertig. Der APFS Linked Clone wird vor
dem ersten Boot sparse auf diese Größe erweitert. Alle VMs teilen unveränderte
Blöcke des read-only Base-Images (sealed oder Upstream), erhalten aber eine
isolierte COW-Schreibschicht.
`dataDisk` wird beim Einlesen alter v1-Configs als Alias für `disk` akzeptiert.
`clone` ist optional und ausschließlich `linked`. `cpus` (positive Ganzzahl) und
`memory` (mindestens 256 MiB; MiB als bare Integer oder Size wie
`2Gi`/`2048MiB`) sind optional und steuern Helper-Resources beim Create
(Defaults: 2 vCPUs / 1024 MiB). `cloudInit`,
`dependsOn`, `roles` sowie das v0.2-Vorbereitungsfeld `requires` sind optional.

`spec.vms.<name>.graphics` ist ein optionaler boolescher Wert (Standard `false`).
Mit `true` richtet der Helper beim Start einen Virtio-Bildschirm, eine
USB-Tastatur und ein absolutes USB-Zeigegerät ein. `vzctl vm display <id>`
öffnet das zugehörige Fenster auf dem Mac. Der Desktop wird im Gast installiert,
wie im [Beispiel mit Debian und Xfce](../../examples/linux-desktop/README.md).
Eine reine Grafikänderung erfordert kein `--force`. Apply aktualisiert das
Bundle für den nächsten Start und lässt eine laufende Sitzung unangetastet.

Netz-Recovery ist optional und standardmäßig vollständig nicht-destruktiv:

```yaml
resilience:
  network:
    egressProbe:
      enabled: true
      url: https://captive.apple.com/
    restartVMsOnStuckEgress: false
```

Die Probe-URL muss `http` oder `https` verwenden und darf keine Zugangsdaten
enthalten. `restartVMsOnStuckEgress` gilt nur für VMs dieses Stacks. Ein
Runtime-Fallback ist ausschließlich erlaubt, wenn alle Attachments des
betroffenen Netzes dieselbe Opt-in-Policy besitzen; manuelle/fremde VMs
blockieren ihn. Die aufgelöste Policy wird beim Apply in SQLite persistiert.

`roles` akzeptiert nur `router` und `docker`. `cloudInit` ist ein relativer Pfad
zur Stack-Config und wird beim Create mit dem System-NoCloud-Seed gemerged
(System-Felder gewinnen bei Skalar-Konflikten; Listen werden angehängt).

`from` und `cloudInit` (Pfad und Dateiinhalt) wirken nur beim Erzeugen einer VM. Ändert sich eines davon bei einer bestehenden VM, plant `apply` ein
`recreate` (`breaking`, der Grund nennt das Feld): Nach Bestätigung oder mit
`--force` wird die VM samt Disk gelöscht und neu erzeugt, sonst bricht `apply`
vor jeder Änderung ab. `up` lässt die VM unverändert und nennt sie in der
Abschlussmeldung.

Geänderte `mounts` übernimmt `apply` in der bestehenden VM, ohne sie neu zu
starten und ohne Bestätigung. Mounts aus `vzctl vm mount` bleiben dabei erhalten.
Ändert sich nur der Host-Pfad unter `spec.volumes`, erkennt der Plan das nicht.

Router installieren `nftables` und `python3`. Ihr Bootstrap sperrt Forwarding
in der eigenen Tabelle `inet vzctl`, bevor `ip_forward` aktiviert wird;
der persistente Bootdefault bleibt `ip_forward=0`. Docker- und Agent-Start
prüfen diesen Schutz ebenfalls. Apply installiert die Startschutz-Regeln auch
auf bestehenden VMs: privilegierte systemd-Prestart-Schritte beziehungsweise
OpenRC-`need`-Abhängigkeiten. Fremde oder mehrdeutige OpenRC-Servicekonfiguration
blockiert diese Installation, statt sie zu überschreiben. Der Bootstrap ersetzt keine
fremden Firewalltabellen. Alte, vom vzctl-Cloud-init erzeugte globale
`ip/filter/FORWARD`-DROP-Chains werden nur bei nachgewiesener Herkunft und
vollständig leerer Chain gemeinsam mit den neuen Regeln in einer atomaren
nftables-Transaktion entfernt. Fremde Regeln oder unklare Herkunft stoppen
Apply mit Fehler, ohne die Firewall zu ändern.
Scheitert erst die nftables-Transaktion, bleiben vorhandene Firewall und
gespeicherte Routen unverändert; bereits installierter eigener Bootschutz
(`ip_forward=0`, Startschutz-Regeln) bleibt bestehen und wird im Fehler genannt.

VM-Logs (journald, lazy on-demand — kein Apply-`ensure`):

```yaml
vms:
  web:
    logs:
      journald:
        - nginx.service
        - caddy.service
```

- Units erscheinen in UI/CLI-Navigation (`kind: journald`); `iwatch` bleibt runtime-only.
- Source-ID = voller Unit-Name (`nginx.service`); Follow nur bei offenem Stream/CLI-Follow.
- `q` / `minLevel` / Feld-Filter mappen auf `journalctl` (`--grep`, `-p`, Post-Filter).

Docker-Container (nur bei `roles` inkl. `docker`):

```yaml
vms:
  docker:
    roles: [docker]
    composeFiles:
      - compose.yaml              # Kurzform: Pfad relativ zur Config
      - file: apps/api/compose.yaml   # Langform
        profiles: [dev]           # --profile
        envFiles: [apps/api/.env] # --env-file, relativ zur Config
        build: always             # missing (Default) | always (--build) | never (--no-build)
    containers:
      redis:
        image: redis:7-alpine
        ports: ["6379:6379"]      # Docker -p, nicht Host-Port-Forward
        env: { REDIS_PASSWORD: dev }
        volumes: ["./data/redis:/data"]
        restart: unless-stopped
        command: ["redis-server", "--appendonly", "yes"]
      api:
        build:                    # statt image: Image aus Dockerfile
          context: apps/api       # relativ zur Config
          dockerfile: Dockerfile  # relativ zu context (Default Dockerfile)
          args: { NODE_ENV: dev } # --build-arg
          target: runtime         # Multi-Stage-Target
        ports: ["8080:8080"]
```

- `composeFiles`: Apply ruft pro Eintrag
  `docker compose -f … -p {vm}-{stem} [--env-file …] [--profile …] up -d [--build|--no-build]`.
  Kurz- und Langform sind mischbar; der Projektname `{vm}-{stem}` muss pro VM
  eindeutig sein.
- `containers`: Label `vzctl.dev/managed`; fehlende/geänderte recreaten,
  aus der Config entfernte löschen (`docker rm -f`). Manuell gestartete Container
  bleiben unberührt.
- Plan/Diff führen Container als `docker_container` `{vm}/{name}` und Compose-Einträge
  als `compose_project` `{vm}/{project}`. Änderungen daran berühren die VM nicht und
  sind nicht breaking; entfernte Compose-Einträge enden mit `compose down` (Volumes
  bleiben).
- `containers.*.build`: Das Image heißt `vzctl.local/{vm}/{container}:latest`
  und wird über den Docker-Context gebaut (Build-Kontext geht per SSH an die
  Docker-VM, Plattform `linux/arm64`). Jedes Apply baut; der BuildKit-Cache
  hält unveränderte Builds billig, und nur eine neue Image-ID recreatet den
  Container. Eine `.dockerignore` im Kontext begrenzt den Upload;
  Basis-Images müssen `linux/arm64` anbieten.
- Volume-Hostpfade relativ zur Config (gleicher Abs-Pfad im Guest via Project-Mount)

Host-Port-Forwards:

- Stack: `spec.ports` — `"8080:web:80"` oder `"127.0.0.1:8080:web:80"`
- VM: `spec.vms.*.ports` — `"8080:80"` oder `"127.0.0.1:8080:80"`

Alpha bindet nur `127.0.0.1`; `0.0.0.0` und doppelte Host-`(bind,port)` sind
Validate-Fehler. Unbekannte Felder werden abgewiesen. Das exportierte Schema ist
JSON Schema Draft 7 und hat die ID
`https://vzctl.dev/schemas/hypernetwork-v1.schema.json`.

virtiofs-Mounts (siehe [virtiofs-v1.md](virtiofs-v1.md)):

- Stack: `spec.volumes` — Map `name → Hostpfad` (relativ zur Config-Datei oder absolut)
- VM: `spec.vms.*.mounts` — `{ source: <volume>, target: /abs/path, readOnly?: false }`
- Volume-Namen: 1–36 Zeichen `[A-Za-z0-9][A-Za-z0-9_-]*`, Tag `vzctl` ist reserviert
- Targets absolut und unique pro VM; `source` muss ein bekanntes Volume referenzieren
- `readOnly` ist per Default `false` (Guest darf schreiben) — für reine Quellen `readOnly: true` setzen
- Trust-Boundary: Hostpfade werden nach Symlink-Auflösung geprüft. Erlaubt sind
  Verzeichnisse **innerhalb des Stack-Verzeichnisses**; außerhalb nur unter einem
  Eintrag der Host-Allowlist `$VZCTL_STATE_DIR/config/volume-allowlist` (nicht im
  Repo). Sensible Pfade (`/`, `$HOME`, `~/.ssh`, `~/.gnupg`, `~/.aws`, `~/.kube`,
  `~/Library` inkl. State-Dir, `/etc`, `/System`, `/private/etc`, …) sind immer
  verboten — Details in [virtiofs-v1.md](virtiofs-v1.md#host-path-trust-boundary-specvolumes)

v0.2 Ingress / CA / OIDC (siehe [certs-v1.md](certs-v1.md), [ingress-v1.md](ingress-v1.md),
[oidc-v1.md](oidc-v1.md)):

```yaml
certs:
  enabled: true
  onRotate: reinject   # reinject | reboot
ingress:
  enabled: true
  bind: "127.0.0.1"    # nur Loopback in v0.2
  hostAliases: true    # web.localhost → gleicher Upstream (Host only)
  redirectHttp: true
  routes:
    - { host: web.svc.edge-dmz.vz.test, to: "web:80", requires: [oidc] }
    - { host: auth.svc.edge-dmz.vz.test, to: "oidc:5556" }
oidc:
  enabled: true
  mode: oidc-simple
  issuer: https://auth.svc.edge-dmz.vz.test   # nie *.localhost
  listen: "127.0.0.1:5556"
  clients: auto
  users:
    - { username: alice, email: alice@dev.local, role: admin }
    - { username: bob, email: bob@dev.local }
# Dex-Alternative:
# oidc:
#   mode: embedded
#   issuer: https://auth.svc.edge-dmz.vz.test
#   listen: "127.0.0.1:5556"
#   clients: auto
#   passwordFile: .vzctl/oidc/passwords.bcrypt
#   uplink:                                      # optional; Host-Defaults + Override
#     type: oidc
#     issuer: https://login.corp.example
#     clientID: edge-dmz-dex
#     clientSecretFile: host                     # host | relativ zu projects/{p}/oidc/
#     scopes: [openid, profile, email]
#     getUserInfo: true
```

- `ingress.routes[].to`: `vm:port` oder `oidc:<port>`
- `oidc.issuer` Host muss `auth.svc.{domain}` sein und (wenn Ingress enabled)
  zu einer Route mit `to: oidc:…` passen
- `requires: [oidc]` (VM oder Route) braucht `oidc.enabled`
- `*.localhost` ist kein kanonischer Route-Host; nur Host-Alias über `hostAliases`
- `oidc.mode`: `embedded` (Dex) oder `oidc-simple` (Dev-Picker-IdP; Referenzbeispiel)
- `oidc-simple`: `users` Pflicht; `passwordFile`/`uplink` verboten (siehe
  [oidc-v1.md](oidc-v1.md))
- `oidc.uplink` ist optional (Dex OIDC-Federator, nur `mode: embedded`). Host-Defaults unter
  `Application Support/vzctl/config/oidc-uplink.yaml`; Project-Felder
  überschreiben. Secrets nur als File-Ref, nie inline `clientSecret`
  (siehe [oidc-v1.md](oidc-v1.md))

## Observability (optional)

```yaml
observability:
  probes:
    - { name: router-nats, from: sat, target: "main-node.core.lab.vz.test:4222", expect: tcp }
    - { name: host-ingress, from: host, target: "https://main-node.svc.lab.vz.test/", expect: http_2xx }
  dataSources:
    postgres:
      default: app
      via: debug-tools
      entries:
        app:
          host: postgres.core.lab.vz.test
          port: 5432
          database: app
          user: app_ro
          passwordFile: ./secrets/pg.ro
```

`from` ist `host` oder ein VM-Key unter `spec.vms`. `expect` ist `tcp`,
`http_2xx` oder `dns`. `dataSources` deklariert Postgres/MySQL/NATS für
read-only Debug-Queries via Via-VM — siehe [debug-sources-v1.md](debug-sources-v1.md).
`vzctl stack status` führt die Probes aus. `http_2xx` führt vom gewählten
Host oder Gast einen GET auf die angegebene HTTP(S)-URL aus. Nur Antworten
von 200 bis 299 zählen als Erfolg. Redirects werden nicht verfolgt.
`dns` prüft, ob die Namensauflösung Adressen liefert. Das aktuelle
Gastprotokoll versucht bei der Abfrage zusätzlich einen TCP-Verbindungsaufbau
(standardmäßig Port 22). Dessen Ergebnis beeinflusst den DNS-Befund nicht.
Für die Erreichbarkeit eines Ports dient `tcp`. Abhängigkeiten von gestoppten VMs werden mit
`reason: vm_stopped` übersprungen.

## Git-Sources (optional)

Git-Checkouts, die der Supervisor beobachtet und per Fast-Forward
aktualisiert: das Stack-Repo selbst und beliebige Kind-Repos
(Epic [#289](https://github.com/frankhildebrandt/vzctl/issues/289)).

```yaml
sources:
  self:                         # Stack-Repo selbst
    path: .                     # lokaler Checkout, relativ zur Config
    branch: auto                # Default bei path: Branch des Checkouts
    poll: 5m                    # fehlt = nur manuell prüfen
    hooks:
      preApply: ["make lab-prepare"]
      postApply: ["make lab-update"]
  app:
    url: git@github.com:org/app.git   # managed Klon unter projects/{project}/sources/app
    branch: main                      # Pflicht bei url
    poll: 10m
```

- Source-Key: 1–32 Zeichen `[a-z0-9-]`, beginnt alphanumerisch (dient als
  Verzeichnisname des managed Klons).
- Genau eins von `path` oder `url`. `url`: `https://`, `ssh://`, `file:///`
  oder scp-artig `user@host:path`, nie mit Passwort/Token.
- `branch`: gültiger Git-Branch-Name oder `auto`; `auto` nur bei `path`.
- `poll`: Dauer `30s`–`24h` (`s|m|h|d`).
- `hooks.preApply`/`hooks.postApply`: je max. 16 Shell-Befehle, laufen im
  Checkout-Verzeichnis — erst nach Host-Freigabe.
- Ein fehlender Checkout ist kein Config-Fehler, sondern Runtime-Zustand
  `missing`.
- Auto-Apply, Pause und Hook-Freigabe stehen bewusst **nicht** in der YAML:
  sie liegen host-seitig beim Supervisor, damit ein Umschalten den Checkout
  nicht dirty macht.
- Updates sind nur Fast-Forward bei sauberem Working Tree; nie `reset` oder
  `force`.

## Gemeinsame Auflösung (optional)

`vzctl stack lock` erfasst alle Schlüssel von `spec.sources` und
`spec.images` in [hypernetwork.lock.json](stack-lock-v1.md). Die YAML
bleibt die gewünschte Konfiguration. Das Lockfile ergänzt die aufgelösten
Git-Commits und Image-Digests und enthält keine Pfade, URLs oder Hooks.
`plan --locked` und `apply --locked` prüfen auch bei mehreren Macs den
gesamten Stack, bevor der Reconciler die lokalen VMs auswählt.

## Mehrere Macs (optional)

```yaml
spec:
  hosts: [macbook, studio]
  networks:
    lan: { cidr: 10.90.0.0/24, mode: shared, span: cluster }
  vms:
    web: { host: macbook, ... }
    db: { host: studio, ... }
```

Jeder Mac wendet dieselbe Config an und verwaltet nur die VMs mit seinem Namen
(`vzctl cluster init --name <name>`). Kein Mac steuert einen anderen. **Stand:**
Die Netze verbinden die Macs noch nicht; VMs auf verschiedenen Macs erreichen
sich nicht. `plan` und `apply` warnen davor.

- `spec.hosts`: bis zu sieben eindeutige Namen, je ein kleingeschriebenes
  DNS-Label. Die Reihenfolge vergibt später die Mac-Adressen; neue Macs nur
  hinten anhängen. Ohne `hosts` ändert sich nichts.
- `vms.*.host` ist mit `hosts` Pflicht und muss dort stehen, ohne `hosts` ist es
  unzulässig. `stack vm add` setzt ohne `--host` den Namen dieses Macs.
- `networks.*.span` (`local` Default, `cluster`): Ein vmnet mit VMs auf mehreren
  Macs braucht `cluster`. Dann ist `.3`–`.9` für die Macs reserviert, und das
  Netz muss mindestens ein /28 sein. `backend: docker` bleibt `local`.
- Bei mehr als einem Eintrag in `hosts` sind `oidc`, `kubernetes.clusters`,
  `serviceProviders` und `serviceClaims` noch nicht erlaubt.
- Jeder Mac lässt weg, was nur andere betrifft: deren VMs, Images, Volumes und
  Netze (außer `span: cluster`), Routen und Policies fremder Router sowie Ports,
  Ingress-Routen und Probes, die zu fremden VMs führen. Auf eine fremde VM in
  `dependsOn` wird nicht gewartet. Pfade von Volumes, die nur andere Macs
  mounten, müssen lokal nicht existieren.

Ändert sich `host`, gehen keine Daten verloren:

| Mac | Plan-Aktion | Wirkung |
|---|---|---|
| bisheriger | `retain` (`breaking`) | VM wird gestoppt, ihre Platte bleibt. Löschen nur mit `vzctl vm delete` |
| neuer | `create` (`breaking`) | VM startet mit leerer Platte. Daten werden nicht kopiert |
| Rückkehr | `create` (`breaking`) | Die behaltene Platte wird weiterverwendet. Passen Größe, Rollen oder IPs nicht, bricht Apply ab |

Der neue Mac erkennt den Umzug nur, wenn er den Stack schon einmal mit der VM auf
dem anderen Mac angewendet hat; sonst ist es ein normales `create`. Eine ganz aus
der Config entfernte VM löscht ihr Mac wie bisher.

Ein Mac ohne Namen oder außerhalb von `hosts` bricht `plan`, `up`, `apply` und
`stack status` mit Exit `3` ab, bevor sich etwas ändert. `down` funktioniert dort
trotzdem: Es umfasst alle VMs des Stacks, die laut letztem Apply hier laufen.
Nach einem Umzug behaltene Platten löscht auch `down --purge` nicht.

## Semantische Regeln

- Image-, Network-, Route-, Policy- und VM-Referenzen müssen existieren.
- `route.via` muss eine Router-VM sein, die an Quell- und Zielnetz hängt.
- Netz-CIDRs müssen gültige kanonische IPv4-Netze mit einem Präfix ab /8 sein.
- Überlappungen mit später auftauchenden Host-/VPN-Routen ändern die Config
  nie automatisch; sie werden als Runtime-Konflikt diagnostiziert.
- `networks.*.backend` (Default `vmnet`): `vmnet` erzeugt ein Custom-vmnet;
  `docker` ist ein logisches Subnetz auf einer Docker+Router-VM (`docker0`
  bip = `.2`, kein vmnet). Dann: `natEgress: false`, kein DHCP, genau eine
  angehängte VM mit `roles: [docker, router]` und Attachment-IP `.2`, plus
  mindestens ein vmnet-Attachment.
- `networks.*.mode` ist immer `shared`. `host` hatte nie eine Wirkung und wird
  von `validate`, `plan`, `diff`, `up`, `apply` und `stack net add` mit Exit `3`
  abgelehnt; ein host-only-Netz entsteht mit `natEgress: false`. Bestehende
  Stacks mit `mode: host` lassen sich weiter ansehen, bearbeiten, stoppen und
  mit `down --purge` entfernen. Der Wechsel auf `shared` ändert das laufende
  Netz nicht und braucht keine Bestätigung.
- `networks.*.natEgress` (Default `true`): Host-NAT/Internet. Bei `false`
  ist das Netz host-only; Internet nur über Router + Policy `to: internet`.
- Statische IPs müssen innerhalb ihres Netzes eindeutig sein. Erlaubt sind
  Netzadresse + 2 für den Router und Gastadressen ab Netzadresse + 10.
  Die beiden letzten Adressen vor dem Broadcast gehören dem Mac
  (`.254` Gateway/DNS und `.253` Ingress in einem /24). Ein vmnet muss
  mindestens ein /29 sein. In einem /29 bleibt nur die Routeradresse.
- `validate`, `plan`, `diff`, `up` und `apply` melden nicht umsetzbare
  Disk-Größen, Netzpräfixe und Gastadressen mit Exit `3`. Bestehende
  Konfigurationen, die ältere Versionen mit diesen Werten geschrieben haben,
  lassen sich weiter einsehen, schrittweise korrigieren und mit `down` stoppen.
- DHCP und statische VM-IP auf demselben Netz sind unzulässig. DHCP bleibt
  gemäß G0/Decision Log standardmäßig aus.
- `dependsOn` darf nur bekannte VMs referenzieren und muss ein DAG bilden.
- Policies referenzieren bekannte Netze; `allow[].to` darf ein Netzname oder
  `internet` sein. `to: internet` erfordert eine Router-VM am Quellnetz, die
  auch an mindestens ein `natEgress: true`-Netz hängt — Ausnahme: Quellnetz
  mit `backend: docker` (Forward ohne lokale MASQUERADE). TCP/UDP brauchen Ports,
  ICMP nicht.
- `routes[]` (`from`, `to`, `via`) legt auf jeder laufenden Member-VM von
  `from` eine Route `<to-CIDR> via <IP von via in from>` an. Ausgenommen sind
  die Router-VM selbst und VMs, die schon an `to` hängen. Die Routen bleiben
  über Gast-Neustarts erhalten; Details in [routes.md](../routes.md#member-routen).
  Die Firewall-Freigabe kommt weiterhin nur aus `policies`.
- `policies.*.via` (optional) pinnt die Policy auf eine Router-VM (Config-Key),
  analog zu `routes.*.via`. Die VM muss `roles: [router]` haben und am
  Quellnetz hängen (sowie an jedem `allow.to`-Netz außer `internet`). Bei
  mehreren Routern am Quellnetz ohne `via` schlägt Apply mit Ambiguity fehl.
- `composeFiles` / `containers` nur auf VMs mit `roles` inkl. `docker`.
  Compose-Pfade müssen relativ zur Config existieren. DNS-sichtbare VM-, Netz-
  und Container-Namen sind kleingeschriebene DNS-Labels (1–63 Zeichen,
  `[a-z0-9-]`, alphanumerischer Anfang/Ende) und niemals `svc`. Jeder Container
  setzt genau eins von `image` oder `build`; `build.context` besteht dieselbe
  Host-Pfad-Prüfung wie `spec.volumes` und enthält das Dockerfile. Env-Files
  müssen existieren, Profile folgen `[a-zA-Z0-9][a-zA-Z0-9_.-]*`. Compose-/Container-VMs müssen an genau dem deklarierten
  `backend: docker` hängen, dessen Name im Container-FQDN verwendet wird.

DNS verwendet `spec.project` als Stack-Label:
`{vm/container}.{network}.{project}.vz.test`, inklusive Wildcard-A und
IPv4-PTR. Innerhalb des owning Netzes reicht der einzelne Host-/Containername.

Die Validierung verändert weder Runtime-State noch Journal/Lease. Reconcile
und Apply folgen separat in [#37](https://github.com/frankhildebrandt/vzctl/issues/37).
