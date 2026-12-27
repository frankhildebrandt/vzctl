# Changelog

Alle nennenswerten Änderungen an vzctl. Format angelehnt an
[Keep a Changelog](https://keepachangelog.com/de/1.1.0/); Versionen folgen
SemVer mit Pre-Release-Suffix (`-alphaN`). Ältere Releases (`v0.1.0-alpha1`
bis `v0.2.0-alpha3`) sind nur über ihre GitHub-Releases dokumentiert.

## [Unreleased]

### Schutz vor Datenverlust

- `down --purge --dry-run` und **Stack entfernen** in der Mac-App zeigen,
  welche Instanzen, Platten, Volumes und Netze gelöscht werden oder bleiben.
  Die App und `--plan-id` prüfen vor der Löschung den bestätigten Stand.
  Unklare Besitzverhältnisse blockieren den Vorgang (#338).
- `vm delete --force` konnte einen Projektordner samt aller enthaltenen VMs
  löschen, wenn als ID nur der Projektname angegeben war. Vorhandene Ordner
  ohne VM-Manifest bleiben jetzt erhalten. Verwaiste Laufzeiteinträge ohne
  Ordner lassen sich weiterhin aufräumen.
- `down --purge` meldet früher verwaltete VMs, die in der YAML fehlen und
  noch lokal vorhanden sind. Bis zur Klärung bleiben alle VMs und das
  Inventar unverändert.
- Die Mac-App bindet das Löschen an die bestätigte VM-Instanz. CLI und MCP
  können mit `--instance-id` bzw. `instance_id` dieselbe Prüfung verlangen.
- Ein erneuter Versuch mit `apply --resume` bleibt an das gelesene Journal
  gebunden. Mit `--journal-id` lässt sich auch die Bestätigung aus einer
  früheren Abfrage übernehmen. Das gilt ebenso für `--abort`. Vor dem
  Fortsetzen von `down --purge` warnen App und CLI vor dem Verlust der Platten.
  Eigene Aufrufe für bestätigte Journale verhindern, dass ältere Supervisoren
  die ID stillschweigend übergehen.
- Vor einem VM-Ersatz prüft `apply` die verfügbaren Images, Mindestgröße der
  Platte, Cloud-init und benötigte Gastdateien. Ein fehlender Netzwerkadapter
  wird beim Fortsetzen erkannt, eine automatisch zugeteilte IP bleibt gültig.

### Diagnose und Betrieb

- `vzctl stack wait` wartet in CI auf ausgewählte Probes und Claims. Bei
  Zeitüberschreitung zeigt der Bericht, welche Ziele noch fehlen und warum.
- HTTP-Probes prüfen den tatsächlichen HTTP-Status. DNS-Probes im Gast
  bewerten die Auflösung unabhängig vom offenen Port. Guest-Agent 0.1.10
  prüft DNS und direkte IP bei `via: both` parallel.
- Binäre VM-Transfers nutzen die vollen 256 KiB. `vm logs -f` meldet
  fehlgeschlagene Streams, und der Helper beendet auch stille Verbindungen.
- `vzctl stack logs -C ./lab --tail 200` zeigt die letzten 200 Meldungen aus
  seriellen Logs, journald, iwatch und Containern des Stacks in zeitlicher
  Reihenfolge. Ausfälle einzelner Quellen und auffällige Zeiten sind markiert.
- CLI und Supervisor verwenden dieselbe Vorlage für neue Stacks. Parallele
  Aufrufe von `stack init` überschreiben keine vorhandene Konfiguration.
  Pro CLI-Prozess wird das eingebaute Prüfschema nur einmal kompiliert.
- App und Supervisor geben Dateisperren für OIDC-Einstellungen und
  VM-Änderungen auch bei einem parallelen Prozessstart sofort wieder frei.
- Installer prüfen die Erreichbarkeit lokaler Dienste und melden Kopierfehler.
  Laufende Dienste behalten ihre Sockets. Scheitert die Freigabe eines
  vmnet-Netzes, bleibt der Eintrag für den nächsten Versuch erhalten.
- `vz-edge` löscht nach jedem erfolgreichen Abgleich Caddyfiles, die kein
  Ingress mehr nutzt. Altbestände verschwinden in Schritten von 1.000 Dateien.

### KI-Clients

- HTTP-Lesetokens lassen sich mit `--stack-id` auf einen registrierten Stack
  und mit `--ttl-seconds` auf eine Laufzeit begrenzen. Die App zeigt beide
  Grenzen an. `stack_events` liefert aktuelle Ereignisse des gewählten Stacks.
- Die fünf Skills verwenden geprüfte CLI-Beispiele. Lokale und globale
  Installationen aktualisieren geänderte Dateien einzeln und atomar.
  MCP lädt nur die mitgelieferten Skills der laufenden Version.
- `stack_apply` erfordert für `force: true` und `resume: true` den Scope
  `admin`. `container_remove` erzwingt die Löschung nur auf ausdrückliche
  Anforderung. Fehlgeschlagene CLI-Aufrufe werden auch bei HTTP 200 erkannt.
- App, CLI, Supervisor und MCP gemeinsam aktualisieren. Die neue App verlangt
  für das Löschen einer bestätigten Instanz die neue Supervisor-Route.

### Netzwerk

- **Neue Adressen des Mac in jedem Netz:** Gateway und DNS liegen jetzt auf
  `.254`, Ingress auf `.253` (bisher `.0` und `.1`). Nach dem Update den
  Root-Helper erneuern (`sudo vzctl dns install-bind-helper`) und je Stack
  `vzctl apply` ausführen; das stellt laufende bestehende Gäste um. VMs ohne
  Stack: `vzctl vm agent upgrade`.
- `.253` und `.254` sind für VMs reserviert; ein vmnet muss mindestens ein /29
  sein. `vzctl doctor` meldet einen Root-Helper aus einer anderen Version.
- `sudo vzctl dns install-bind-helper` ersetzt einen laufenden Helper wieder
  zuverlässig (bisher möglich: „Bootstrap failed: 5“). Ein zweiter Aufruf lädt
  einen fehlenden Dienst neu.
- Ingress läuft auch auf Ports ab 1024 (`httpPort`/`httpsPort`). Bisher belegten
  Caddy und `vz-edge` denselben Port, und `vzctl apply` brach ab. Weiterleitungen
  und OIDC-Rücksprungadressen enthalten jetzt den Port.
- **Port-Forwards übertragen wieder die richtigen Daten.** In installierten Builds
  schickte `vz-edge` nach dem ersten Byte eigenen Speicherinhalt an beide Seiten.
- `vzctl apply` stoppt laufende VMs jetzt, bevor es ihr Netz ändert. Bisher brach
  es mit „must be stopped before changing network attachments“ ab, wenn eine
  laufende VM aus der Config entfernt wurde, eine neue IP bekam oder ihr Netz neu
  angelegt werden musste.

### Mehrere Macs (Vorstufe)

- Mehrere Macs können dieselbe Stack-Config anwenden, jeder nur mit seinen
  eigenen VMs: `spec.hosts`, `vms.*.host` und `vzctl cluster init --name <name>`.
  **Die Netze verbinden die Macs noch nicht.**
- Wechselt der `host` einer VM, stoppt der alte Mac sie und behält ihre Platte.
  Daten werden nicht kopiert.
- `vzctl stack lock` hält Git-Commits und die Prüfsummen der Basisimages in
  `hypernetwork.lock.json` fest. `stack lock --check`, `plan --locked` und
  `apply --locked` melden geänderte Eingaben vor dem ersten Eingriff.

### Externer Datenträger

- VMs und Images können auf einem externen APFS-Volume liegen, als Standard für
  den ganzen Mac oder je Stack: `vzctl storage status|default|move` und in der
  App unter **Einstellungen → Speicherort der VMs**.
- `vzctl storage default <volume> --migrate` zieht Images und alle VMs ohne
  eigenen Speicherort um. Basis-Images und Linked Clones bleiben dabei geteilt.
  Laufende VMs werden gestoppt und danach wieder gestartet.
- Fehlt der Datenträger, zeigen App und CLI das mit seinem Namen an. `vm start`,
  `up` und `apply` brechen vor jeder Änderung mit Exit `27` ab.
- Wird der Datenträger im Betrieb getrennt, beendet der Supervisor die
  betroffenen VMs und markiert sie als fehlgeschlagen.
- Wartet macOS auf die Freigabe für Wechselmedien, sagen App und CLI das nach
  fünf Sekunden, statt beim Start der VM zu hängen.
- `make install` signiert mit einem Zertifikat aus dem Schlüsselbund, wenn es
  eines gibt. Die Freigabe für Wechselmedien überlebt so weitere Installationen.
- `vzctl doctor` und `vm create` prüfen das Dateisystem des richtigen Volumes,
  nicht mehr immer das des Startvolumes.

### Images

- Das erste `vzctl image bake` auf einem Mac ohne Builder-Appliance läuft wieder
  durch: Die Arbeitskopie eines schreibgeschützten Images ist jetzt beschreibbar,
  und `qemu-img` schreibt nicht mehr in die JSON-Ausgabe.

### App zeigt den Live-Stand

- Stacks, die über CLI, REST-API oder MCP angelegt oder gesteuert werden,
  erscheinen ohne Zutun in der App. `vzctl stack init`, `up`, `apply` und `down`
  melden ihr Verzeichnis beim Supervisor an.
- Alle Seiten folgen Änderungen von außen: Dashboard, VMs, Images, Container,
  Topologie, Diagnose, Debug und Einstellungen. Ungespeicherte Eingaben bleiben
  dabei erhalten.
- Ein `apply` aus dem Terminal erscheint als laufender Vorgang und nicht mehr als
  abgebrochen.
- Zwei Stacks in gleichnamigen Ordnern überschreiben sich nicht mehr.

### Router-VMs

- Neu angelegte Router-VMs starten wieder: Die Bootstrap-Regel für `nft` hatte
  einen Syntaxfehler, dadurch blieb der Guest-Agent dauerhaft aus.

### Guest-Agent 0.1.9

- `exec` mit `sudo` endet jetzt beim Timeout oder Abbruch. Bisher lief der
  Prozess weiter und belegte eine Verbindung.
- Terminal-Sitzungen und Log-Streams hinterlassen nach dem Trennen keine
  Prozesse mehr. Offene Terminals setzen die Health nicht mehr auf `degraded`.
- Der Agent startet und stoppt systemd-Units über `sudo`.
- Dienste, die ein anderer Benutzer im Gast registriert, bleiben sichtbar.
- Farbige Journald-Meldungen erscheinen als Text statt als Zahlenliste.
- Alpine: Der Installer legt die Gruppe `vzctl-agent` an, der Dienst das
  Verzeichnis `/run/vzctl`.

### Stacks und `apply`

- `vzctl stack fork` erzeugt für einen Feature-Branch eine eigene, geprüfte
  Stack-YAML mit freien Netzen und Ports. `--dry-run` zeigt die Änderungen.
  Original, Platten und Secrets bleiben unangetastet. ([#343](https://github.com/frankhildebrandt/vzctl/issues/343))
- Eine bestätigte Rückfrage wirkt jetzt wie `--force`. Bisher brach `apply` nach
  dem Ja trotzdem ab. Steht eine Rückfrage an, nutzt `apply` die einfache Ausgabe
  statt des Dashboards.
- Geänderte `cpus` und `memory` landen in der bestehenden VM, ohne die Platte zu
  ersetzen. Sie gelten ab dem nächsten Start.
- Entfernte Policies und Routen verschwinden auch auf dem Router. Abgeschaltetes
  Ingress oder OIDC wird zurückgezogen.
- `up` und `down` merken sich nur noch, was sie wirklich umgesetzt haben. Ein
  späteres `apply` sieht offene Änderungen wieder.
- Schlägt das Schreiben von `oidc.env` im Gast fehl, meldet `apply` das.
- Geändertes `from` und `cloudInit` (auch nur der Dateiinhalt) gilt bei
  bestehenden VMs nicht mehr stillschweigend als erledigt. Der Plan nennt VM und
  Feld. Nach Bestätigung oder mit `--force` wird die VM **samt Disk** gelöscht und
  neu erzeugt. `up` lässt sie unverändert und weist darauf hin.
- Geänderte `mounts` übernimmt `apply` in der laufenden VM. Platte und VM bleiben.
- `down` braucht auch bei geänderter Config keine Bestätigung mehr.
- `networks.*.mode: host` hatte nie eine Wirkung und wird jetzt mit Hinweis auf
  `natEgress: false` abgelehnt. Bestehende Stacks lassen sich weiter ansehen,
  bearbeiten und stoppen.
- Kubernetes: Bricht `apply` vor dem Neustart von K3s ab, holt der nächste Lauf
  ihn nach.
- Ist GitHub nicht erreichbar, verteilt `apply` keine Guest-Utils ohne `iwatch`
  mehr. Geprüfte Releases bleiben lokal gespeichert.
- VM-Sperren werden sofort freigegeben; vereinzelte Fehler „cannot lock VM bundle“
  entfallen.
- Zwei Ingress-Hosts mit gleichem ersten Namensteil legen Caddy nicht mehr lahm.
- `-C hypernetwork.config.yaml` ohne Verzeichnis findet referenzierte Dateien.
- Git-Quellen überstehen abgebrochene Klone und folgen einer geänderten `url`.
- `vm.json` wird atomar ersetzt und bleibt bei einem Absturz lesbar.

### Hostdienste

- `vz-supervisor` stürzt nicht mehr ab, wenn ein Client systemd-Ereignisse
  abonniert oder eine Anfrage ungültige Zahlen oder Parameter enthält.
- Auftragslogs bleiben nach 500 Zeilen nicht mehr stehen. Geschlossene
  Log-Ansichten geben ihre Verbindung wieder frei.
- Viele offene Verbindungen blockieren die Dienste und den Ingress nicht mehr.
- Ein angehaltenes `vzctl vm attach` oder eine volle Platte friert die VM nicht
  mehr ein.
- Ein belegter Host-Port macht nur noch das eigene `apply` ungültig, nicht mehr
  die Netzwerkdienste aller Stacks.
- Port-Forwards lassen sich auf ein neues Ziel umstellen und verlieren keine
  Antworten mehr, wenn der Client das Senden beendet.
- Router erhalten wieder die Routen zu Docker-Netzen anderer VMs.
- Ein abgestürzter VM-Helper meldet sich nach dem Neustart wieder an.
- Das serielle Log des letzten Laufs bleibt nach einem VM-Neustart als
  `<vm>.serial.log.previous` erhalten.

### Images und Builder

- Ein fehlgeschlagener Bake- oder Seal-Schritt gilt nicht mehr als Erfolg.
- `image bake --force` behält den alten Stand, bis der neue fertig ist. Nach
  einem neuen Bake liefert `image seal` nicht mehr das alte Image.
- `opensuse-latest` lässt sich wieder laden (fest auf Leap 16.0).
- Ein widerrufener Signaturschlüssel wird abgelehnt. Ein ungültiger Wert in
  `VZCTL_IMAGE_SIGNATURE` endet mit Exit 3 statt still mit `auto`.
- Hängende Downloads brechen ab, und Auftragslogs nennen den Fehler von `curl`.

### VMs, Debug und OIDC

- `vm exec` meldet Fehler des Guest-Agents mit Exit 18 statt 10. Eine
  gescheiterte Aktion von `vm services` läuft nicht mehr ein zweites Mal.
- `debug mysql|postgres` verschluckt keine Ergebniszeile mehr; `columns` enthält
  die echten Spaltennamen. NATS-Zugangsdaten funktionieren.
- `events subscribe` bricht bei Umlauten an einer Lesegrenze nicht mehr ab.
- `oidc-simple` leitet nach dem Login mit 303 weiter und schickt das Formular
  nicht mehr an die Anwendung. Discord als Uplink startet wieder.
- Guest-Utils lassen sich auch auf Gästen ohne `/etc/init.d` ausrollen.

### Default-Docker

- **`docker` funktioniert ohne `vzctl` davor:** `docker.sock` auf dem Mac startet
  die Default-VM bei Bedarf. Einmalig `sudo vzctl docker default install-socket`
  legt `/var/run/docker.sock` an.
- Veröffentlichte TCP-Ports (`docker run -p 8080:80`) antworten auf `127.0.0.1`
  des Mac. Ausgenommen sind UDP und Ports unter 1024.
- `docker run -v "$PWD":/app` findet Ordner des Mac. **Das Home-Verzeichnis ist ab
  dem nächsten Start der VM beschreibbar geteilt**; abschalten mit
  `vzctl docker default config set shares '[]'`.
- **Die Default-VM bekommt RAM im laufenden Betrieb:** Bei `memory: auto` öffnet
  sie bis zu 12 GiB, sobald Container ihn brauchen, ohne Neustart. CPUs stehen
  immer alle erlaubten bereit. Der Mac bekommt den RAM beim Stopp der VM zurück.
  Bestehende VMs wechseln ab dem zweiten Start nach dem Update.
- **Container, Images und Volumes in der App verwalten:** löschen, Logs lesen,
  Images laden und aufräumen, Volumes anlegen, je Stack und für die Default-VM.
  Dasselbe gibt es in der REST-API, über MCP und mit `vzctl docker --format json`.
- Die automatische Wartung stoppt `default/docker` nicht mehr, während der
  Start auf Docker wartet oder wenn die VM beim Aufräumen erneut genutzt wurde.

### MCP

- Über MCP lässt sich jetzt alles steuern: neue Tools für Systemdienste
  (`services_status|start|stop|restart`), Images, Container, VM anlegen/löschen,
  Stack diff/down/purge, Jobs abbrechen und `vzctl_run` für jedes weitere
  CLI-Kommando.
- Neuer HTTP-Dienst `com.vzctl.mcp` (Streamable HTTP, `127.0.0.1:7319/mcp`,
  MCP `2026-07-28`) mit Zugriffstoken und Scopes `read`/`control`/`admin`.
  stdio bleibt ohne Token für lokale Clients.
- Tokens verwaltet `vzctl mcp token create|list|revoke` oder die App
  (Einstellungen → MCP); REST `/v1/mcp*`.
- Fünf Agent-Skills (`vzctl`, `vzctl-services`, `vzctl-stacks`,
  `vzctl-vm-debug`, `vzctl-images`), ausgeliefert über die MCP-Skills-Extension
  und `vzctl skill --install-*`.
- Der Schalter unter **Einstellungen → MCP** und `vzctl services start|stop mcp`
  speichern die Wahl über Anmeldungen und Updates hinweg. Bei Neuinstallationen
  bleibt der HTTP-Dienst aus. `start all` und `restart all` respektieren die Wahl.
- Ein Lesetoken reicht für `stack_debug`, `job_list`, `job_logs`, `service_logs`,
  `docker_default_status`, `vm_disk_usage`, `vm_log_sources` und `vm_logs` mit
  iwatch oder journald. Die App kann ihre bereinigten Sitzungsfehler für
  `app_session_errors` bis zum Beenden freigeben.

### Native macOS-App

- Auf macOS 26 wird die SwiftUI-App zum Standard. Sie öffnet die vorhandenen
  Projektdateien und verwaltet dieselben VMs über den Supervisor.
- Bedienung überarbeitet: vollständige Menüs mit Tastaturkürzeln, Schnellzugriff (⌘K),
  Symbol in der Menüleiste, Verlauf mit Zurück und Vorwärts, Kontextmenüs. Der Betrieb nennt
  den nächsten Schritt und kann Aufträge abbrechen. VMs werden direkt auf ihrer Seite verwaltet.
- Logs sind lesbarer: Zeit, Stufe und Text stehen in Spalten, Warnungen und Fehler sind
  farbig hinterlegt. Gefilterte Zeilen lassen sich gesammelt kopieren. Terminal-Steuercodes
  erscheinen nicht mehr als Zeichenmüll. Das serielle Log lädt bei laufender VM nach, und
  Auftragslogs laufen während eines Auftrags mit.
- Terminal und Topologie-Editor sind nativ; die App enthält keine Webview mehr. Die Topologie
  zeigt Netze als Spuren, dazu eine Zugriffsmatrix und eine Liste. Vor dem Speichern zeigt sie
  die Änderungen an `hypernetwork.config.yaml`.
- Wer den Verlauf, die Sprache und das Farbschema aus Alpha 3 oder Alpha 4
  mitnehmen möchte, installiert zuerst das `-tauri-compat.pkg` aus `v0.3.0-alpha5` und
  exportiert dort das Profil. Danach lässt es sich in der nativen App
  importieren. [Anleitung für den Umstieg](apps/docs/src/content/docs/docs/guides/install.md#umstieg-von-der-tauri-app)
- Die Tauri-App ist entfernt (`apps/vzctl-ui`), ebenso die `-tauri-compat`-Pakete
  und die `make ui-*`-Targets. Ihre Quellen liegen im Tag `v0.3.0-alpha5`.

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

### Breaking

- Volumes außerhalb des Stack-Verzeichnisses brauchen einen Eintrag in
  `$VZCTL_STATE_DIR/config/volume-allowlist`; sensible Pfade (`/`, `$HOME`,
  `~/.ssh`, `~/Library`, State-Dir, `/etc` …) sind immer verboten (#88).
- Ingress-Hosts müssen `<name>.svc.{domain}` unter `vz.test` sein;
  `certs mint` signiert nur noch `vz.test`/`localhost` (#88).
- Dex ohne `passwordFile` erzeugt ein zufälliges Admin-Passwort pro Projekt
  (`vzctl oidc status --show-password`) statt `admin`/`password` (#88).
- REST im TCP-Modus verlangt `Authorization: Bearer` aus
  `$VZCTL_STATE_DIR/api.token`, Loopback-`Host` und kein `Origin` (#89).
- `--root-password` ist deprecated (`--root-password-file`/`-stdin`);
  cloud-init erhält nur noch einen SHA-512-crypt-Hash, kein `ssh_pwauth` (#88).

### Fixed

- `vz-dns-bind` stürzt nicht mehr ab, wenn ein Aufrufer vor der Antwort
  auflegt. Bisher beendete SIGPIPE den Helper. Dann fielen alle privilegierten
  Ports (:53, :80, :443) aus, bis launchd ihn neu startete. Danach muss der
  Helper einmal mit `sudo vzctl dns install-bind-helper` aktualisiert werden (#233).
- `certs ca upgrade` vergibt dem Root-Kandidaten eine neue Seriennummer. Mit der
  alten hielt die macOS-Keychain beide Roots für denselben Eintrag.
  `certs ca install` ersetzt ältere vzctl-Roots mit demselben Schlüssel jetzt
  gezielt über den Fingerprint. `doctor` meldet die CA nur noch dann als
  vertraut, wenn genau der aktuelle Fingerprint in der Keychain liegt (#232).
- `spec.routes` legt die Routen jetzt auch auf den Member-VMs an. Bisher wurde
  `from`/`to`/`via` nur validiert. Ein Boot-Dienst im Gast stellt die Routen
  nach jedem Neustart wieder her (#218).
- vz-net gibt die vmnet-Netze vor dem Prozessende frei. Bisher blockierte jeder
  Neustart der Dienste die CIDRs bis zum Reboot des Macs (#216).
- `stack … add/remove` verliert keine Felder (`kubernetes`,
  `serviceProviders`, `serviceClaims`) und keine Kommentare mehr; Writes mit
  `flock`, fsync und eindeutiger Temp-Datei (#87).
- Reconciler: Deadline pro Step (`VZCTL_STEP_TIMEOUT[_<STEP>]`), unbekannte
  Resume-Steps → Exit 5; exec/attach-Framing und EOF-Busy-Loop (#87).
- Supervisor: kein Crash mehr bei negativem `Content-Length`; neuer
  HTTP-Parser mit Limits (413/431/501), Timeouts, SSE-Heartbeats (#89).
- vz-edge: Port-Forward-Proxy schließt seine FDs; `RLIMIT_NOFILE` angehoben (#89).
- SQLite serialisiert mit `withTransaction`, `busy_timeout` und versionierten
  Migrationen (`user_version`); Event-Fanout mit Queue pro Abonnent (#89).
- Helper: Graceful-Stop-Timeout 25 s (`VZCTL_HELPER_STOP_TIMEOUT`),
  PID-Reuse-Schutz, Continuations statt Semaphoren (#89).
- UI: Topology-Save erhält Kommentare und unbekannte Keys (#90).
- Guest-Agent 0.1.8: Antworten < 1 MiB mit `truncated`, optional
  `output_encoding: base64`, non-blocking vsock mit Deadlines, TTY-Drain,
  `services.stream`-Exit als i32 LE, OpenRC mit `supervise-daemon` (#90).

### Security (Due Diligence 2026-11-28, #86)

- Root-CA mit NameConstraints (`vz.test`, `localhost`, private Netze) und
  3 Jahren Laufzeit; `certs ca upgrade` für bestehende CAs (#88).
- Caddy `admin off`; Dex-Config über serde_yaml; MCP-SQL in read-only
  Transaktionen; OIDC-Secret per stdin statt argv (#88).
- `vz-dns-bind` nur Ports 53/80/443 auf Loopback/vmnet-Bridges; Install
  prüft Code-Signatur des Helpers (#88, #89).
- Tauri: strikte CSP, nur noch genutzte IPC-Commands, API-Proxy mit
  Pfad-Allowlist und CR/LF-Schutz (#90).
- Image-Pull: GPG-Prüfung für Ubuntu (`--signature`, `--expect-digest`) (#88).

### Changed

- Refactoring ohne Verhaltensänderung (#92): gemeinsamer Supervisor-RPC-Client,
  ein `Failure`-Typ, Exit-Codes zentral (gegen CLI-Contract getestet),
  `lib.rs`, `config.rs`/`dns.rs`/`docker.rs`/`image.rs` aufgeteilt;
  Swift `RestRouter`/`StateDatabase`/`DNSServer` aufgeteilt, gemeinsame
  Socket-Helper; UI-Seiten aus `routes.tsx` ausgelagert. Einzige sichtbare
  Änderung: einheitlicher Text bei Supervisor-Verbindungsfehlern.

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
