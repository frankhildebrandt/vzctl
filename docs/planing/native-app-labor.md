# NativeApp · lokales Referenzlabor

Für [#117](https://github.com/frankhildebrandt/vzctl/issues/117) läuft ein eigener echter `vz-supervisor` mit eigener CLI. Projektregistrierung, VM-Inventar, REST, RPC und Wiederverbindung lassen sich so neben einer laufenden Installation testen.

## Einrichten

Benötigt werden macOS 26 oder neuer, Git, Python 3 für die Log-Fixture sowie die Swift- und Rust-Toolchains. Aus dem Repository-Root beide Binaries zum selben Referenzstand bauen. Das Skript verwendet diese lokalen Release-Builds.

```sh
cargo build --release --locked -p vzctl
swift build -c release --package-path daemon --product vz-supervisor
```

Für einen Vergleich aus einem weiteren Checkout können `VZCTL_LAB_CLI_BIN` und `VZCTL_LAB_SUPERVISOR_BIN` die absoluten Pfade seiner Release-Builds vorgeben. Für die Log-Prüfung muss dieser Stand bereits `GET /v1/vms/{id}/guest-services` unterstützen.

```sh
tool=./scripts/native-app-lab/lab.sh
lab=$("$tool" create)
echo "$lab"
"$tool" start "$lab"
curl --unix-socket "$lab/state/api.sock" -fsS http://localhost/v1/stacks
```

`create` kopiert das eingecheckte `examples/edge-dmz` aus `HEAD` einschließlich Diagramm und cloud-init in `$lab/project/edge-dmz`. Ein Labor hat den Modus 0700 und liegt unter `/tmp/vzn-XXXXXX`. `start` wartet auf die REST-API und registriert diesen Pfad als Stack `edge-dmz`. Auch nach einem zweiten Start gibt es genau diesen einen Eintrag. Neue Labore enthalten vier deklarierte VMs, das Runtime-Inventar ist anfangs leer.

| Inhalt | Pfad |
|---|---|
| SQLite, VM-Bundles und Helper-Sockets | `$lab/state` |
| Supervisor-RPC, REST | `$lab/state/vz.sock`, `$lab/state/api.sock` |
| CLI-Serial-Logs | `$lab/logs` |
| Standardausgabe und Fehler des Supervisors | `$lab/supervisor.log` |

## Projekt, VM und Live-Logs prüfen

Der automatisierte Transporttest legt ein eigenes frisches Labor an. Er prüft VM-Auswahl per REST, Log-Snapshot, SSE-Rate und Wiederanmeldung nach dem Supervisor-Neustart und räumt danach auf.

```sh
python3 scripts/native-app-lab/check-logs.py
```

Für den sichtbaren Durchlauf im Referenzfenster das oben gestartete Labor verwenden.

1. In einem zweiten Terminal `lab` auf den ausgegebenen Laborpfad setzen und die Fixture im Vordergrund starten. Auf die Meldung `edge-dmz/host ready` warten.

   ```sh
   python3 scripts/native-app-lab/log-fixture.py "$lab"
   ```

2. Für den Tauri-Vergleich eine Referenz-App mit eigenem WebKit-Profil verwenden. Der App-Prozess braucht `VZCTL_STATE_DIR="$lab/state"`, `VZCTL_API_LISTEN="unix:$lab/state/api.sock"` und `VZCTL_LOGS_DIR="$lab/logs"`. Umgebungsvariablen für einen neuen Prozess im Terminal setzen. Sie erreichen ein zuvor geöffnetes Fenster nicht. Die Projektliste im WebKit-LocalStorage gehört zum UI-Profil und überlebt einen Supervisor-Ausfall.
3. Projekt **edge-dmz** öffnen, **host** auswählen und dessen Live-Logs öffnen. Ein separater Fixture-Prozess simuliert den Guest-Agent mit einem Logdienst. Der echte CLI-Worker und die UDS-/REST-Anbindung bleiben im Datenpfad. Die Fixture liefert 400 Snapshot-Zeilen und danach 20 Zeilen pro Sekunde. Alle anderen VMs bleiben aus. Für einen direkten Inventarvergleich dienen beide REST-Abfragen.

   ```sh
   curl --unix-socket "$lab/state/api.sock" -fsS http://localhost/v1/vms
   curl --unix-socket "$lab/state/api.sock" -fsS 'http://localhost/v1/vms/edge-dmz%2Fhost'
   ```

4. Bei sichtbarem Log-Tab im ersten Terminal den Supervisor neu starten. Die Fixture läuft währenddessen weiter. Auswahl, erneuter Snapshot und wieder eintreffende Logzeilen für die jeweilige App protokollieren. Für einen längeren Ausfall `stop` und `start` einzeln ausführen.

   ```sh
   "$tool" restart "$lab"
   curl --unix-socket "$lab/state/api.sock" -fsS http://localhost/v1/stacks/edge-dmz
   ```

5. Referenzfenster schließen und die Fixture mit Strg-C beenden. Im ersten Terminal den Supervisor stoppen und das Labor entfernen. Für die nächste Fixture-Session ein frisches Labor anlegen.

   ```sh
   "$tool" destroy "$lab"
   ```

## Grenzen des Labors

Das Skript startet den Supervisor direkt als Benutzerprozess. Es verwaltet ausschließlich die gespeicherte PID mit zum Labor passendem Socket-Argument. Die Controller-Registrierung ist anfangs leer. `vz-net`, `vz-edge`, privilegierter DNS-Helper und Docker bleiben im Labor aus. Entsprechend können Netz-, Ingress- und Gast-Probes fehlende Dienste melden.

Das mitgelieferte macOS-Profil begrenzt Schreibzugriffe und Netzwerk-Sockets des Supervisors und seiner Worker auf das Labor. Es erlaubt das Starten der beiden ausgewählten Binaries sowie `sw_vers`, `netstat` und `route`. Damit sind Host-Neustart, Admin-Dialoge, LaunchAgent-Steuerung und VM-Boot über einen Helper im Referenzlauf deaktiviert. Das Profil gilt für den gestarteten Supervisor und seine Kinder. In der separat gestarteten UI nur die beschriebenen Lese- und Navigationswege verwenden.

Der Vergleich misst die Oberfläche und den Transport. Ein echter VM-Lifecycle-Test benötigt einen eigenen virtualisierungsfähigen Test-Mac mit Test-Installation, eigenem State, `vz-net`, `vz-edge`, signiertem `vz-helper` und einem versiegelten Testimage. Dort eine neue Wegwerf-VM anlegen und ausschließlich diese VM starten, stoppen und entfernen. Der Referenzlauf startet keine zuvor abgestellten Nutzer-VMs.
