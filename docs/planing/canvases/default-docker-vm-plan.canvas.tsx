import {
  Callout, Card, CardBody, CardHeader, Divider, Grid, H1, H2, H3,
  Pill, Row, Stack, Table, Text, TodoList,
} from "cursor/canvas";

/**
 * Implementation plan: a host-global default Docker VM that the supervisor
 * keeps clean (safe prune), small (fstrim → host disk space) and idle-stopped.
 */
export default function DefaultDockerVMPlan() {
  return (
    <Stack gap={24} style={{ padding: 24, maxWidth: 1100 }}>
      <Stack gap={8}>
        <H1>Default-Docker-VM · aufgeräumt, getrimmt, idle-gestoppt</H1>
        <Text tone="secondary">
          Eine host-globale Docker-VM ohne Stack für „mal eben einen Container“. Der Supervisor räumt sie sicher auf,
          gibt Disk-Platz an den Host zurück und stoppt sie im Leerlauf. App und CLI starten sie bei Bedarf.
        </Text>
        <Row gap={8}>
          <Pill tone="info">Stand 2026-12-05</Pill>
          <Pill tone="success">Entscheidungen bestätigt</Pill>
          <Pill>PR #284 auf main</Pill>
          <Pill tone="info">Epic #274</Pill>
          <Pill tone="success">D0–D8 fertig</Pill>
        </Row>
      </Stack>

      <H2>Entscheidungen (mit Frank geklärt)</H2>
      <Table
        headers={["Thema", "Entscheidung", "Folge"]}
        rows={[
          ["Umfang", "Host-global, genau eine VM", "Stack-Docker-VMs bleiben unberührt; Default springt nur ein, wenn kein Projekt eine Docker-VM hat bzw. ausdrücklich gewählt"],
          ["Aufräumen", "Sicher", "Gestoppte Container nach Frist, hängende Images, Build-Cache. Nie Volumes, nie laufende Container, nie getaggte Images"],
          ["Trimmen", "Disk-Platz zurück + Idle-Stop", "fstrim im Gast nach Prune; VM stoppt im Leerlauf, Start bei Bedarf"],
          ["Ausführung", "Supervisor-Controller", "Läuft ohne App; Rust-Logik (testbar), Swift nur Timer + Status/Event, wie ControllerReconciler"],
        ]}
      />

      <H2>Weitere Entscheidungen (bestätigt)</H2>
      <Table
        headers={["Frage", "Entscheidung", "Hinweis"]}
        rows={[
          ["Identität", "Projekt-Name „default“ reservieren, VM default/docker (Code erzwingt „default“ bei --role docker ohne Projekt schon heute)", "Eigener Bezeichner außerhalb der Projekt-Namen (mehr Umbau in REST/Pfaden)"],
          ["Defaults", "Idle-Stop 30 min · Prune täglich · gestoppte Container nach 24 h · Build-Cache älter 7 Tage · fstrim nach jedem Prune · Start mit 2 vCPU / 4 GiB / 60G", "anpassbar: vzctl docker default config set … / REST PUT /v1/docker/default/config"],
          ["Autosizing", "VM lernt CPU/RAM/Disk aus vm.agent.stats; angewendet beim nächsten Start (CPU/RAM sind ab Start fest), Disk wächst nur", "Grenzen in config; feste Zahl schaltet Autosizing pro Ressource ab"],
          ["Branch", "Neuer Branch auf Basis von PR #273 (nutzt docker/-Module)", "Erst nach Merge von #273 starten"],
          ["docker CLI direkt", "Auto-Start nur über vzctl docker und App; docker --context vzctl-default bei gestoppter VM scheitert mit Hinweis", "SSH-Wrapper, der vorher startet (komplex)"],
        ]}
      />

      <H2>Befunde im Bestand</H2>
      <Table
        headers={["ID", "Befund", "Quelle", "Konsequenz"]}
        rows={[
          ["D-B1", "--role docker ohne --project erzwingt Projekt „default“ (VM default/<name>, Keys unter projects/default/docker/)", "crates/vzctl/src/vm_create.rs#L369", "Identität default/docker nutzt vorhandenen Pfad"],
          ["D-B2", "Docker-Transport verlangt attachment.project == project; Default-Netz-Attachments haben project nil → Fehler „project/backend mismatch“", "crates/vzctl/src/docker/transport.rs#L118", "Ausnahme für die Default-Docker-VM"],
          ["D-B3", "vzctl docker ohne Projekt: infer_project oder Fehler; VM muss laufen, kein Auto-Start", "crates/vzctl/src/docker/cli.rs#L332", "Fallback auf Default + ensure (start + warten)"],
          ["D-B4", "Einziger periodischer Worker: ControllerReconciler (30 s, ruft vzctl controller reconcile, Status-Datei + Event); keine REST/App-Anbindung", "daemon/Sources/VzSupervisor/ControllerReconciler.swift#L35", "Gleiches Muster: Timer → vzctl docker default maintain"],
          ["D-B5", "Host-Settings nur für OIDC-Uplink (config/oidc-uplink.yaml, GET/PUT /v1/oidc/uplink)", "crates/vzctl/src/oidc.rs#L158", "config/default-docker.yaml + GET/PUT /v1/docker/default/config"],
          ["D-B6", "Agent-exec mit sudo NOPASSWD, max 600 s; vm.agent.stats liefert CPU/IO", "guest-agent/cmd/vzctl-agent/main.go#L65", "Prune/fstrim/Idle-Messung ohne neue Agent-Capability"],
          ["D-B7", "Disks: raw clonefile auf virtio-blk. D0 (#275): Discard wird angeboten, Ubuntu mountet / mit discard, fstrim.timer aktiv; 2 GiB löschen → Host bekommt 2046 MiB zurück", "daemon/Sources/VzHelper/VirtualMachineRuntime.swift#L389", "Trim klappt: fstrim nach Prune als Sicherheitsnetz, kein Plan B"],
          ["D-B10", "Supervisor-RPC vm.list liefert nur laufende VMs; gestoppte Docker-VM → Meldung „exactly one … VM“ statt „gestoppt“", "crates/vzctl/src/docker/transport.rs#L56", "Erledigt in D3: Zustand aus Bundle + vm.list; Stack-VM meldet „gestoppt, starte mit vzctl vm start …“"],
          ["D-B8", "vm.start blockiert nur ≤5 s (Helper-Claim); Agent-Ready separat", "daemon/Sources/VzSupervisor/SupervisorServer.swift#L59", "ensure wartet auf Agent + docker info"],
          ["D-B9", "App ContainerPage nur pro Projekt; gestoppt = nur Navigation, kein Start", "apps/vzctl-macos/Sources/VzctlMacApp/ContainerPage.swift#L32", "Host-Seite „Default-Docker“ mit Start/Stop/Aufräumen"],
        ]}
      />

      <Grid columns={2} gap={16}>
        <Card>
          <CardHeader><H3>Wartungszyklus (Controller, alle 60 s)</H3></CardHeader>
          <CardBody>
            <Stack gap={6}>
              <Text>• VM gestoppt → nichts tun (normaler Zustand, neutral)</Text>
              <Text>• Prune fällig → container prune (until=Frist), image prune (nur dangling), builder prune (until=Frist)</Text>
              <Text>• danach sudo fstrim -av; Host-Größe der Disk vorher/nachher messen</Text>
              <Text>• Idle = keine laufenden Container + keine vzctl-docker-Nutzung + CPU niedrig über Fenster → graceful stop</Text>
              <Text>• Ergebnis → status.json + Event docker.default.status.changed</Text>
            </Stack>
          </CardBody>
        </Card>
        <Card>
          <CardHeader><H3>Start bei Bedarf</H3></CardHeader>
          <CardBody>
            <Stack gap={6}>
              <Text>• vzctl docker ohne Projekt (oder --project default)</Text>
              <Text>• App: „Container starten“ / Default-Docker-Seite</Text>
              <Text>• ensure: anlegen (falls fehlt) → starten → warten auf Agent + docker info</Text>
              <Text>• jede Nutzung schreibt last-used → verhindert Idle-Stop</Text>
            </Stack>
          </CardBody>
        </Card>
      </Grid>

      <Card>
        <CardHeader><H3>Autosizing (D8)</H3></CardHeader>
        <CardBody>
          <Stack gap={6}>
            <Text>• Controller sammelt bei laufender VM alle 60 s RAM (ohne Page-Cache), load1 und Dateisystem-Füllstand</Text>
            <Text>• Tages-Spitzen der letzten 7 Tage → p95 × 1,25; RAM auf 512 MiB, CPUs auf ganze Zahl gerundet, in Grenzen</Text>
            <Text>• OOM-Kills im Gast seit letztem Start → RAM sofort eine Stufe höher</Text>
            <Text>• Disk: Füllstand über 75 % → logische Größe +25 % (sparse, kostet nichts bis belegt); nie verkleinern, Platz kommt per fstrim zurück</Text>
            <Text>• Angewendet nur bei gestoppter VM vor dem nächsten Start; Status zeigt „gelernt“ vs. „aktiv“</Text>
          </Stack>
        </CardBody>
      </Card>

      <H2>Host-Settings (D2 umgesetzt)</H2>
      <Card>
        <CardBody>
          <pre style={{ margin: 0, fontSize: 12 }}>{`# ~/Library/Application Support/vzctl/config/default-docker.yaml
enabled: true
image: ubuntu-latest        # sealed Alias wie bei vm create --from
memory: auto              # Start 4GiB, lernt mit
disk: auto                # Start 60G, wächst nur
cpus: auto                # Start 2
autosize:
  cpus: [2, 6]
  memory: [2GiB, 12GiB]
  disk: [40G, 200G]
idleStop: 30m               # 0 = nie
prune:
  every: 24h
  stoppedContainersAfter: 24h
  buildCacheAfter: 168h
trim: afterPrune            # afterPrune | never`}</pre>
        </CardBody>
      </Card>

      <H2>Slices</H2>
      <TodoList
        todos={[
          { id: "d0", content: "#275 D0 · Spike TRIM: Online-Discard und fstrim geben Platz an den Host zurück (2 GiB → 2046 MiB); Empfehlung fstrim nach Prune", status: "completed" },
          { id: "d1", content: "#276 D1 · Identität: Projekt „default“ reserviert (Rust + Swift), Transport für default/docker im Default-Netz, vzctl docker: --project → Stack im Ordner → default; doctor warnt vor fremden VMs unter default/", status: "completed" },
          { id: "d2", content: "#277 D2 · Host-Settings: config/default-docker.yaml (nur gesetzte Schlüssel), Validierung je Schlüssel, atomisch unter Lock; vzctl docker default config show|set|unset|replace; REST GET/PUT /v1/docker/default/config", status: "completed" },
          { id: "d3", content: "#278 D3 · Lifecycle: vzctl docker default ensure|start|stop|status, vzctl docker ohne Stack ruft ensure (frischer Host: angelegt + bereit in 17 s, Neustart 5 s), lastUsed in activity.json, enabled:false → Exit 12", status: "completed" },
          { id: "d4", content: "#279 D4 · Wartung: vzctl docker default maintain [--now] [--dry-run] per Agent-exec: Prune (nie Volumes/-a), fstrim, Idle-Stop (keine Container, lastUsed > idleStop, CPU ruhig); maintenance.json. Live: 1,57 GB Docker / 2,54 GB Host frei, Idle-Stop in 1 s", status: "completed" },
          { id: "d5", content: "#280 D5 · Supervisor-Controller: DefaultDockerController (60 s, ein Lauf, disabled → Pause bis Settings-Änderung), default-docker-status.json, Event docker.default.status.changed; REST GET /v1/docker/default + POST ensure|maintain|stop als Jobs (einer gleichzeitig). Live-Lauf nach make install offen", status: "completed" },
          { id: "d6", content: "#282 D6 · App: Host-Seite „Default-Docker“ (Container-Liste, Status, Start/Stop, „Jetzt aufräumen“ mit Bestätigungs-Modal) + Settings-Abschnitt", status: "completed" },
          { id: "d8", content: "#281 D8 · Autosizing: maintain sammelt Tagesspitzen (7 Tage, sizing.json), p95 × 1,25 in Grenzen, OOM-Tag zählt als voller RAM + Stufe, Disk >75 % → +25 % (growpart verifiziert); resize vor dem nächsten Start. Live: OOM → 4→5 GiB, Disk 60→70G", status: "completed" },
          { id: "d7", content: "#283 D7 · Doku (docker.md, Starlight, Skill, cli-contract, supervisor-rest); MCP später mit dem MCP-Thread", status: "completed" },
        ]}
      />

      <H2>Abnahme</H2>
      <Table
        headers={["Fall", "Erwartung"]}
        rows={[
          ["vzctl docker run … ohne Projekt, VM fehlt", "VM wird angelegt, gestartet, Container läuft"],
          ["30 min ohne Container/Nutzung", "VM graceful gestoppt, Status neutral „idle-gestoppt“"],
          ["Prune fällig", "Nur gestoppte (alt) Container, dangling Images, alter Build-Cache weg; Volumes + laufende Container bleiben"],
          ["Nach Prune + fstrim", "Host-Größe von disk.raw sinkt messbar (D0 belegt: Discard wirkt)"],
          ["Stack mit eigener Docker-VM", "Default-VM wird nicht benutzt und nicht angefasst"],
          ["App „Jetzt aufräumen“", "Bestätigungs-Modal, danach Status mit freigegebenem Platz"],
          ["Container braucht über Tage mehr RAM", "Nach nächstem Idle-Stop startet die VM mit mehr RAM (innerhalb der Grenzen)"],
          ["Builds", "cargo + swift ohne Warnings"],
        ]}
      />

      <Callout tone="warning" title="Risiken">
        TRIM ist nicht offiziell dokumentiert; D0 hat es auf macOS 26 belegt. Nach OS-Updates erneut prüfen
        (Apples containerization hatte eine Regression). docker --context vzctl-default direkt kann eine gestoppte VM
        nicht starten; docker.sock (vzctl docker default serve) kann es. Projekt „default“ lehnt die Validierung jetzt ab; doctor warnt vor fremden VMs unter default/.
      </Callout>

      <Divider />
      <Text tone="secondary">Epic #274 ist mit PR #284 abgeschlossen. Die Container der Default-VM sind über docker_ps mit dem Projekt default lesbar. Die vier Werkzeuge aus #265 bearbeiten Docker-Einträge in Stacks. Der Klick-Test der App-Seite steht noch aus.</Text>
    </Stack>
  );
}
