# Docker Context (Alpha)

Stack-VMs mit `roles: [docker]` bekommen eine Docker-Engine und einen SSH-basierten
Host-Context. TCP `2375` ohne SSH ist Non-Goal.

Bei Create wächst die Root-Disk auf mindestens **8 GiB** (sealed Ubuntu-Roots sind
~3.5 GiB und reichen nicht für `docker.io`). Cloud-Init mountet zuerst die
Data-Disk unter `/var/lib/docker` und legt Apt-Caches dorthin. User `vzctl`
(SSH-Context) und `vzctl-agent` (`vm exec`) landen in Gruppe `docker`.

## Flow

1. `vzctl up` / `apply` erzeugt bei `roles: [docker]` ein ed25519-Keypair unter
   `~/Library/Application Support/vzctl/projects/{project}/docker/`.
2. NoCloud-Seed injiziert User `vzctl` (Gruppe `docker`) + `authorized_keys`.
3. Attachment-Label `vzctl.dev/dns-services=docker` → DNS
   `docker.svc.{project}.vz.test` (nur auf vmnet-Attachments).
4. Apply-Step `ensure_docker_context` legt Context `vzctl-{project}` an:
   `ssh://vzctl@docker.svc.{project}.vz.test`.
   Der SSH-Alias erhält bei jedem Kontextzugriff ein `HostName` mit der aktuellen
   privaten vmnet-Adresse der ausgewählten, laufenden Docker-VM. Dadurch darf
   derselbe Service-Name als HTTPS-Ingress auf Host-Loopback zeigen, ohne den
   SSH-Steuerkanal umzulenken. Logische Docker-Bridges sind keine SSH-Ziele.
   Projektweite Zugriffe verlangen genau eine Docker-VM; VM-spezifische
   Container-Schritte wählen ihren VM-Key. Fehlende oder mehrdeutige
   Management-Attachments werden abgelehnt.
   SSH-Pfade mit Leerzeichen werden gequotet; `~/.ssh/config` bekommt ein
   `Include` auf die vzctl-`ssh_config` (Docker Desktop ignoriert oft
   `DOCKER_SSH_COMMAND`). Bei VM-Recreate werden stale Host-Keys entfernt.
5. Apply-Step `ensure_containers` (danach): pro Docker-VM `composeFiles` via
   `docker compose up -d` und deklarative `containers`; vorher entfernt Apply,
   was der Plan als `delete` führt
   (Labels `vzctl.dev/managed`, `vzctl.dev/vm`, `vzctl.dev/hash`).
6. Danach veröffentlicht vzctl laufende, stack-eigene Container als
   `{container}.{docker-net}.{project}.vz.test` (A, Wildcard-A und PTR).
   Der Kurzname gilt am Guest-DNS der primären vmnet-NIC der Docker-VM.
7. `down --purge` entfernt DNS-Records und Context.

## Deklarative Container

Unter `spec.vms.<docker-vm>`:

```yaml
vms:
  docker:
    roles: [docker]
    composeFiles:
      - compose.yaml                  # Kurzform
      - file: apps/api/compose.yaml   # Langform
        profiles: [dev]
        envFiles: [apps/api/.env]
        build: always                 # missing (Default) | always | never
    containers:
      redis:
        image: redis:7-alpine
        ports: ["6379:6379"]
        env: { REDIS_PASSWORD: dev }
        volumes: ["./data/redis:/data"]
        restart: unless-stopped
      api:
        build:                        # statt image
          context: apps/api
          target: runtime
          args: { NODE_ENV: dev }
```

- Mehrere Compose-Files sind erlaubt (je eigenes Compose-Projekt `{vm}-{stem}`).
- Fehlende/geänderte managed Container anlegen/recreaten, aus der Config entfernte
  löschen; Compose-Einträge, die wegfallen, enden mit `compose down` (ohne `-v`).
  Manuell gestartete Container bleiben. Container-Änderungen berühren die
  Docker-VM nicht.
- DNS berücksichtigt nur laufende deklarative Container und Container aus den
  konfigurierten Compose-Projekten. Manuelle Container werden nicht als Teil
  des Stacks veröffentlicht. Namen müssen kleingeschriebene DNS-Labels sein;
  `svc` ist reserviert.
- Compose-Container werden dafür idempotent zusätzlich mit der verwalteten
  Docker-Bridge verbunden. Der DNS-A-Record verwendet nur die Adresse aus dem
  deklarierten `backend: docker`-CIDR; die Compose-interne Verbindung bleibt
  erhalten.
- Bind-Mounts nutzen den Project-Mount (Host-Pfad = Guest-Pfad).

### Dockerfile-Builds

- `docker build` läuft auf dem Host gegen den Context `vzctl-{project}`; der
  Build-Kontext geht bei **jedem** Apply per SSH an die Docker-VM. Eine
  `.dockerignore` im Kontext hält den Upload klein.
- Image-Tag `vzctl.local/{vm}/{container}:latest`. BuildKit cached Layer;
  recreatet wird nur, wenn sich die Image-ID ändert.
- Die Docker-VM ist `linux/arm64`: Basis-Images brauchen eine arm64-Variante.
- `vzctl docker ps` zeigt die Herkunft (`SOURCE`); gebaute Container tragen
  das Label `vzctl.dev/build-context`.
- Beispiel: `examples/edge-dmz` (`services/hello/Dockerfile`,
  `services/compose.yaml`).

Bearbeiten ohne Texteditor:

- CLI: `vzctl stack container add|remove`, `vzctl stack compose add|remove`
  (siehe [CLI Contract](specs/cli-contract-v1.md)).
- App: Topologie → VM mit Rolle `docker` → Abschnitte „Docker Compose“ und
  „Container“. Dateien und Build-Kontext lassen sich auswählen (relativ zum
  Stack-Ordner), Entfernen fragt nach. Speichern schreibt
  `hypernetwork.config.yaml`, danach wie gewohnt Apply. Die Container-Seite
  gruppiert nach Herkunft (Stack, Compose-Projekt, manuell).

## `backend: docker` (Hypernetwork)

Ein Netz mit `backend: docker` ist kein vmnet, sondern das Docker-Bridge-Subnetz
der Owner-VM (`roles: [docker, router]`, Attachment-IP `.2` = `bip`):

```yaml
networks:
  containers:
    cidr: 10.95.0.0/24
    mode: shared
    natEgress: false
    backend: docker
vms:
  docker:
    roles: [docker, router]
    networks:
      - { name: lan, ip: 10.90.0.10 }
      - { name: containers, ip: 10.95.0.2 }
```

vzctl schreibt `/etc/docker/daemon.json` mit `"bip": "<.2>/<prefix>"` und
`"iptables": false`. Forward/Policies laufen über die Router-nftables der
Docker-VM; Peer-Router bekommen Static Routes zum Container-CIDR.

Image-Pulls nutzen die Parent-NIC (z. B. `lan` → Stack-Router → `natEgress`).

## Project path (virtiofs)

Apply mountet den Stack-Ordner (Verzeichnis von `hypernetwork.config.yaml`)
**1:1** in jede VM mit `roles: [docker]` — gleicher absoluter Host-Pfad im Guest
(Share-Tag `project`). Damit funktionieren Container-Binds unter dem Projektroot:

```bash
# Host: /Users/me/proj/edge-net/app → gleicher Pfad in der Docker-VM
vzctl docker --project edge-dmz -- run --rm -v /Users/me/proj/edge-net/app:/app alpine ls /app
```

Volume-Name `project` ist dafür systemseitig belegt; eigene Volumes sollten
einen anderen Namen nutzen. Der Guest-Bind liegt in der Init-Mount-Namespace
(sichtbar für die Docker-Engine).

## CLI

```bash
vzctl docker --project edge-dmz ps --all
vzctl docker --project edge-dmz inspect <id>
vzctl docker --project edge-dmz start|stop|restart <id>
vzctl docker --project edge-dmz run --image nginx:alpine --name web -p 8080:80
# `--project` / `--format` dürfen auch nach dem Verb stehen:
vzctl docker run --project edge-dmz --image nginx:alpine --format json
vzctl docker -- ps
vzctl docker --project edge-dmz -- compose version
```

Ohne `--project` nimmt `vzctl docker` das Projekt aus `./hypernetwork.config.yaml`
(`spec.project`). Gibt es dort keinen Stack, geht der Befehl an die
Default-Docker-VM `default/docker` im globalen Default-Netz. Der Projektname
`default` ist dafür reserviert; `vzctl validate` lehnt ihn ab und `vzctl doctor`
warnt vor anderen VMs unter `default/`.

### Lifecycle der Default-Docker-VM

`vzctl docker …` ohne Stack bringt die Default-VM vorher selbst hoch: fehlt sie,
wird sie aus den Einstellungen angelegt (bei `auto` mit 2 vCPU, 4 GiB, 60G,
innerhalb der `autosize`-Grenzen), dann gestartet. Der Befehl wartet, bis
Guest-Agent und `docker info` antworten. Läuft die VM schon, kostet das nur
eine Supervisor-Abfrage. Fortschritt steht auf stderr.

```bash
vzctl docker default ensure   # anlegen falls nötig, starten, warten
vzctl docker default start    # nur starten (fehlt sie: Fehler)
vzctl docker default stop     # graceful; fehlt oder gestoppt: ok
vzctl docker default status   # Zustand, Größen, letzte Nutzung/Prune/Trim
vzctl docker default maintain [--now] [--dry-run]   # Wartung, s. u.
```

Gestoppt ist ein normaler Zustand: `status` meldet ihn neutral, gestartet wird
nur über `ensure`/`start`, einen `vzctl docker`-Aufruf oder `docker.sock`
(s. u.). Ein direktes
`docker --context vzctl-default` startet die VM nicht und zählt nicht als
Nutzung: Laufen dabei keine Container und ist der Gast ruhig, kann Idle-Stop
die VM nach `idleStop` stoppen. Für die direkte Arbeit mit `docker` ist deshalb
`docker.sock` gedacht. Jede Nutzung schreibt
`lastUsed` nach `projects/default/docker/activity.json` (Grundlage für
Idle-Stop). Mit `enabled: false` scheitern alle diese Wege mit Exit 12.
`--no-start` (z. B. `vzctl docker ps --no-start`) nutzt die VM nur, wenn sie
läuft, und zählt nicht als Nutzung; so liest die App, ohne die VM zu wecken.

### `docker.sock`, Ports und Ordner des Mac

`vz-supervisor` hält `vzctl docker default serve` am Laufen. Der Prozess endet
mit dem Supervisor und bietet drei Dinge:

**Socket.** `~/Library/Application Support/vzctl/docker.sock` (nur für den
eigenen Benutzer) führt zur Docker-Engine in der VM. Jede Verbindung startet die
VM bei Bedarf und zählt als Nutzung. Scheitert der Start, zeigt `docker` die
Meldung von vzctl. Den Standardpfad richtet Root einmalig ein:

```bash
sudo vzctl docker default install-socket     # /var/run/docker.sock, auch nach Neustart
docker context use default
docker ps
sudo vzctl docker default uninstall-socket   # wieder entfernen
```

Gehört `/var/run/docker.sock` zu einer anderen Docker-Installation, bricht der
Befehl ab. Ohne Root geht ein eigener Context:

```bash
docker context create vzctl \
  --docker "host=unix://$HOME/Library/Application Support/vzctl/docker.sock"
docker context use vzctl
```

**Ports.** Veröffentlichte TCP-Ports laufender Container antworten auf
`127.0.0.1` des Mac, auch wenn der Container nur auf `127.0.0.1` veröffentlicht
(`-p 127.0.0.1:5432:5432`). Das geschieht über dieselbe SSH-Verbindung, kurz
nach dem Containerstart. Nicht weitergeleitet werden UDP, Ports unter 1024 und
Ports, die auf dem Mac belegt sind; `vzctl docker default status` nennt den Grund.

**Ordner.** `shares` (Default `[~]`) macht Ordner des Mac unter demselben Pfad in
der VM sichtbar, damit `docker run -v "$PWD":/app …` funktioniert. **Container
mit einem solchen Mount können dort auch schreiben.** Erlaubt sind Ordner unter
`/Users` und `/Volumes`; andere Pfade wie `/tmp` meinen weiterhin die VM.
Änderungen gelten ab dem nächsten Start der VM:

```bash
vzctl docker default config set shares '[~/Repositories, /Volumes/Data]'
vzctl docker default config set shares '[]'   # nichts teilen
```

Docker wartet beim Booten auf diese Ordner. Schützt macOS einen Ordner (z. B.
Dokumente), fragt es beim ersten Zugriff nach einer Freigabe für `vz-helper`.

### Wartung: Prune, Trim, Idle-Stop

`vzctl docker default maintain` ist ein idempotenter Wartungsschritt, den der
Supervisor periodisch ausführt. Eine gestoppte, fehlende oder abgeschaltete VM wird
neutral übersprungen und nie gestartet. Bei laufender VM, alles per Guest-Agent
(kein SSH):

1. **Prune**, wenn `prune.every` seit dem letzten Prune vergangen ist (oder
   `--now`): gestoppte Container älter als `prune.stoppedContainersAfter`,
   dangling Images, Build-Cache älter als `prune.buildCacheAfter`. Nie Volumes,
   nie benutzte Images (kein `--volumes`, kein `-a`).
2. **Trim** nach dem Prune (`trim: afterPrune`): `fstrim -av` im Gast gibt die
   freien Blöcke an macOS zurück; gemessen wird der belegte Platz des Bundles.
   Virtualization.framework setzt Discards als Löcher in die sparse
   `disk.raw` um (geprüft im Spike #275). Ubuntu mountet schon mit `discard`,
   gelöschte Daten kommen also meist sofort zurück; `fstrim` ist das
   Sicherheitsnetz für alles ohne Discard. Das erste `fstrim` eines Clones
   meldet zusätzlich Blöcke, die er mit dem Base-Image teilt; auf dem Host
   bringt das kaum Platz.
3. **Idle-Stop** (graceful), wenn keine Container laufen, die letzte Nutzung
   länger als `idleStop` her ist und der Gast ruhig ist (CPU ≤ 10 %, load1 ≤ 0,5;
   unbekannte Last zählt als beschäftigt).

Der Supervisor ruft `maintain` alle 60 s auf; ist die VM abgeschaltet,
erst wieder, wenn sich die Einstellungsdatei ändert. Ergebnisänderungen
meldet das Event `docker.default.status.changed`; REST: `GET
/v1/docker/default`, `POST /v1/docker/default/{ensure,maintain,stop}` (Jobs).
`--dry-run` zeigt nur den Plan. Das Ergebnis steht in
`projects/default/docker/maintenance.json` (`lastPrune`, `lastTrim`, `lastRun`
mit Aktionen, `keptBecause` und freigegebenen Bytes) und in `status`.

### Größe: `auto` wächst im Betrieb

- **RAM:** Die VM startet mit dem Maximum aus `autosize.memory`. Der Gast hält
  alles oberhalb des Minimums zurück und verdoppelt den geöffneten RAM, sobald
  weniger als 1 GiB verfügbar ist, ohne Neustart. Braucht ein Container
  schlagartig viel, wartet er kurz, statt beendet zu werden. Der Mac belegt nur,
  was der Gast wirklich benutzt hat. **Zurück bekommt er diesen RAM erst beim Stopp der
  VM**, also spätestens beim Idle-Stop.
- **CPUs:** immer das Maximum aus `autosize.cpus`. Ungenutzte Kerne kosten fast
  nichts; das Minimum hat keine Wirkung mehr.
- **Disk:** über 75 % Füllstand wächst die (sparse) Disk beim nächsten Start um
  25 %, nie kleiner; der Gast vergrößert das Dateisystem beim Boot.
- **Grenzen des Mac:** nie mehr CPUs als der Mac hat, und mindestens 20 % seines
  RAM (2 GiB) bleiben macOS.
- **Feste Größen** (`cpus: 4`, `memory: 6GiB`) gelten genau so und ab dem nächsten
  Start.

Eine neue VM läuft beim ersten Start mit 2 CPUs und 4 GiB und richtet dabei die
Reserve ein; ab dem zweiten Start gilt die volle Größe. Im Gast erledigt das der
Dienst `vzctl-memory-reserve` mit reservierten Huge Pages und einem weichen
Limit für `system.slice`. Der Kernel startet
dafür mit `init_on_alloc=0`, sonst würde schon das Reservieren den Speicher
beschreiben. `free` im Gast zählt die Reserve als belegt, ebenso
ein älterer Guest-Agent (`vzctl vm agent upgrade default/docker`).

`vzctl docker default status` zeigt aktive, nächste und konfigurierte Größe, bei
laufender VM den geöffneten RAM (`open`, höchstens eine Minute alt) und den
frühesten Idle-Stop (`idleStopAt` = letzte Nutzung + `idleStop`).

### Einstellungen der Default-Docker-VM

Host-Setting unter `~/Library/Application Support/vzctl/config/default-docker.yaml`
(nicht im Stack, nicht in Git). Die Datei enthält nur gesetzte Schlüssel; alles
andere hat diese Defaults:

```yaml
enabled: true
image: ubuntu-latest        # versiegeltes Image wie bei vm create --from
cpus: auto                  # oder feste Zahl
memory: auto                # oder z. B. 6GiB
disk: auto                  # oder z. B. 80G
autosize:
  cpus: [2, 6]              # auto nimmt das Maximum
  memory: [2GiB, 12GiB]     # Start und Obergrenze im Betrieb
  disk: [40G, 200G]
idleStop: 30m               # 0 = nie
prune:
  every: 24h
  stoppedContainersAfter: 24h
  buildCacheAfter: 168h
trim: afterPrune            # afterPrune | never
shares: [~]                 # Ordner unter /Users oder /Volumes, [] = keine
```

```bash
vzctl docker default config show
vzctl docker default config set memory 8GiB
vzctl docker default config set autosize.memory '[2GiB, 16GiB]'
vzctl docker default config unset memory          # zurück auf auto
vzctl docker default config replace --stdin < settings.yaml
```

Ungültige Werte (Grenzen, `min > max`, `idleStop` unter 5 min, `prune.every`
unter 1 h, unbekannte Schlüssel) enden mit Exit 3; die Datei bleibt unverändert.
`config show --format json` liefert neben den wirksamen `settings` die in der
Datei gesetzten `overrides`; Editoren (die App) schreiben nur diese zurück,
damit Defaults nicht festgeschrieben werden.

### In der App

Die Host-Seite **Default-Docker** zeigt Zustand, Größen (aktiv, beim nächsten
Start, eingestellt), letzte Nutzung, Idle-Stop, Prune/Trim und freigegebenen
Platz, dazu die Container gruppiert nach Herkunft. Starten legt die VM bei
Bedarf an; Stoppen und „Jetzt aufräumen“ fragen vorher nach. „Container
erstellen“ startet eine gestoppte VM zuerst. Die Einstellungen stehen unter
**Einstellungen → Default-Docker-VM**. Die Seite aktualisiert sich über die
Events `docker.default.status.changed` und `vm.state`.

### Container, Images und Volumes

Die Seite **Container** eines Stacks und **Default-Docker** haben drei Bereiche:

- **Container:** erstellen (auch mit Volumes), starten, stoppen, neu starten,
  löschen, Logs und Inspect. Volumes bleiben beim Löschen erhalten.
- **Images:** laden, löschen und „Aufräumen“ (nur Images ohne Tag).
- **Volumes:** anlegen und löschen, mit Größe und den Containern, die sie nutzen.

Löschen fragt immer nach. Images und Volumes, die ein Container nutzt, lassen
sich nicht löschen. Container aus der Stack-Config legt das nächste
`vzctl apply` wieder an.

Strukturierte Verben (`ps`, `inspect`, `start`, `stop`, `restart`, `run`, dazu
nur mit JSON `rm`, `logs`, `image`, `volume`) liefern mit `--format json` ein
Envelope für CLI/UI. `run` ist immer detached (`-d`).
`ps` zeigt pro Container die Herkunft (`SOURCE`): `stack` (aus
`vms.*.containers`), `compose:{project}` oder `manual`.

Passthrough (`--` oder unbekannte Args) setzt den Context und reicht Args an das
lokale `docker`-Binary durch. `DOCKER_SSH_COMMAND` nutzt die vzctl-SSH-Config
(`IdentityFile`, `accept-new`).

## cloudInit

`spec.vms.*.cloudInit` wird mit dem System-Seed gemerged (System-Skalare gewinnen;
Listen werden angehängt). Beispiel: [`examples/edge-dmz/cloud-init/docker.yaml`](../examples/edge-dmz/cloud-init/docker.yaml).

## doctor

`doctor` prüft optional vorhandene Contexts (WARN bei Unreachable / fehlendem
`docker`-CLI).
