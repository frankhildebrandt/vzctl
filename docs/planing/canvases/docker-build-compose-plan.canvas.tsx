import {
  Callout, Card, CardBody, CardHeader, Divider, Grid, H1, H2, H3,
  Pill, Row, Stack, Table, Text, TodoList,
} from "cursor/canvas";

/**
 * Implementation plan: Dockerfile builds and extended Compose support for
 * stacks through the config, CLI, native app and MCP.
 */
export default function DockerBuildComposePlan() {
  return (
    <Stack gap={24} style={{ padding: 24, maxWidth: 1100 }}>
      <Stack gap={8}>
        <H1>Docker ausbauen · Dockerfile-Builds & Compose im Stack</H1>
        <Text tone="secondary">
          Dockerfile-Builds und Compose-Umgebungen lassen sich über die Stack-Konfiguration,
          die CLI, die native App und vier MCP-Tools verwalten.
        </Text>
        <Row gap={8}>
          <Pill>Docker-Integration in PR #273</Pill>
          <Pill tone="info">Stand 2026-12-05</Pill>
          <Pill tone="info">Epic #257</Pill>
          <Pill tone="success">S0–S7 umgesetzt</Pill>
        </Row>
      </Stack>

      <H2>Entscheidungen</H2>
      <Table
        headers={["Thema", "Entscheidung", "Folge"]}
        rows={[
          ["Compose", "Referenz ausbauen (kein Import)", "Compose-File bleibt Source of Truth; neue Optionen pro File"],
          ["Dockerfile-Build", "Über Docker-Context vzctl-{project}", "docker build auf dem Host, Kontext per SSH zur Docker-VM; BuildKit-Cache entscheidet"],
          ["Entfernen", "Apply räumt auf", "Managed Container ohne Config-Eintrag → rm; entfernte Compose-Projekte → compose down (ohne -v)"],
        ]}
      />

      <H2>Befunde im Bestand</H2>
      <Table
        headers={["ID", "Befund", "Quelle", "Konsequenz"]}
        rows={[
          ["B1", "composeFiles + containers (nur image) existieren bereits; ensure-only, kein Prune", "crates/vzctl/src/docker.rs#L531", "Ausbauen statt neu bauen"],
          ["B2", "Container/Compose hängen im VM-Resource-Spec; jede Änderung außer „neue Container“ markiert die VM-Änderung als breaking", "crates/vzctl/src/reconciler/plan.rs#L151", "Eigene Resource-Kinds docker_container / compose_project"],
          ["B3", "compose up -d ohne --build → geändertes Dockerfile wird nicht neu gebaut", "crates/vzctl/src/docker.rs#L870", "build-Option pro Compose-Eintrag"],
          ["B4", "docker.rs hatte 1664 Zeilen (Context, Cloud-Init, Container, Compose, DNS, Doctor)", "crates/vzctl/src/docker.rs", "Erledigt in S0: Fassade + 7 Module"],
          ["B5", "Keine stack-Mutationen für Container/Compose (nur vm|net|volume|mount)", "crates/vzctl/src/stack.rs#L70", "stack container|compose add|remove"],
          ["B6", "App kennt composeFiles/containers im Topologie-Editor nicht; ContainerPage zeigt nur docker ps", "apps/vzctl-macos/Sources/VzctlMacApp/ContainerPage.swift", "Docker-Bereich im VM-Inspector + Gruppierung nach Herkunft"],
          ["B7", "vzctl-mcp hat docker_ps etc.; Thread „Systemdienste über MCP“ baut MCP gerade um", "crates/vzctl-mcp/src/lib.rs#L545", "MCP-Slice erst danach"],
        ]}
      />

      <H2>Ziel-Schema (hypernetwork/v1, abwärtskompatibel)</H2>
      <Card>
        <CardBody>
          <pre style={{ margin: 0, fontSize: 12 }}>{`vms:
  docker:
    roles: [docker]
    composeFiles:
      - compose.yaml                 # Kurzform bleibt gültig
      - file: apps/api/compose.yaml  # Langform
        profiles: [dev]
        envFiles: [apps/api/.env]
        build: always                # missing (Default) | always | never
    containers:
      redis:
        image: redis:7-alpine        # entweder image …
      api:
        build:                       # … oder build (genau eins)
          context: ./api             # relativ zur Config, muss existieren
          dockerfile: Dockerfile     # relativ zu context, Default Dockerfile
          args: { NODE_ENV: dev }
          target: runtime
        ports: ["8080:8080"]
        env: { LOG_LEVEL: debug }`}</pre>
        </CardBody>
      </Card>
      <Table
        headers={["Regel", "Detail"]}
        rows={[
          ["image XOR build", "Validierung in Rust (validation/containers.rs) und Swift (TopologyWorkloadValidation.swift, ohne Dateiprüfung — die macht vzctl validate nach dem Speichern)"],
          ["Image-Tag für Builds", "vzctl.local/{vm}/{container}:latest (Docker-VM gehört genau einem Projekt); Recreate nur wenn Image-ID ≠ Image des laufenden Containers"],
          ["Build-Plattform", "linux/arm64 (Docker-VM); amd64-only Basisimages schlagen mit klarer Meldung fehl"],
          ["Compose-Projektname", "unverändert {vm}-{stem}, jetzt ComposeFile::project_name; Duplikate pro VM werden abgelehnt (vorher überschrieben sich apps/a/compose.yaml und apps/b/compose.yaml); Prune über Plan-Deletes (compose_project) — kein Owner-Label nötig"],
          ["Resume-Inputs", "Dockerfile und envFiles in collect_inputs (inputs.rs) — erledigt"],
          ["Kompatibilität", "Alte Configs serialisieren byte-gleich (VM-Spec-Vergleich im State); Container-Hash von Image-Containern gepinnt — kein Recreate durchs Update"],
          ["Container-Herkunft", "aus Labels in vzctl docker ps (docker/origin.rs + ps.rs): vzctl.dev/managed → stack, com.docker.compose.project → compose, sonst manual; builtFrom aus neuem Label vzctl.dev/build-context; REST reicht durch"],
          ["JSON-Schema", "zur Laufzeit erzeugt (vzctl validate --schema); ComposeFile = anyOf string | ComposeFileOptions"],
        ]}
      />

      <H2>Reconciler</H2>
      <Grid columns={2} gap={16}>
        <Card>
          <CardHeader><H3>Neue Resource-Kinds</H3></CardHeader>
          <CardBody>
            <Stack gap={6}>
              <Text>• docker_container „{"{vm}/{name}"}“ · Spec = ContainerConfig</Text>
              <Text>• compose_project „{"{vm}/{project}"}“ · Spec = Compose-Eintrag</Text>
              <Text>• VM-Spec ohne containers/composeFiles → Container-Änderung recreatet nie die VM</Text>
              <Text>• only_new_containers_added entfällt</Text>
            </Stack>
          </CardBody>
        </Card>
        <Card>
          <CardHeader><H3>Apply-Schritte</H3></CardHeader>
          <CardBody>
            <Stack gap={6}>
              <Text>• ensure_containers: build → create/recreate (Hash + Image-ID)</Text>
              <Text>• compose: up -d [--build] [--profile] [--env-file]</Text>
              <Text>• delete docker_container (aus dem Plan) → docker rm -f, nur eigene Container</Text>
              <Text>• delete compose_project (aus dem Plan) → compose -p … down (ohne -v)</Text>
              <Text>• Fortschritt pro Container/Projekt im Job-Log</Text>
            </Stack>
          </CardBody>
        </Card>
      </Grid>

      <H2>Slices</H2>
      <TodoList
        todos={[
          { id: "s0", content: "#258 S0 · docker.rs aufteilen: docker/{exec,context,cloud_init,containers,compose,dns,doctor}.rs + cli/tests.rs — kein Verhaltenswechsel; 25/25 Docker-Tests, Clippy sauber", status: "completed" },
          { id: "s1", content: "#259 S1 · Schema + Validierung: build, Compose-Langform (profiles/envFiles/build), image XOR build, eindeutige Compose-Projekte; Compose-Flags schon im Apply; Swift-Parität → S5", status: "completed" },
          { id: "s2", content: "#260 S2 · Reconciler: docker_container/compose_project, Legacy-State-Migration, docker build + Recreate nach Image-ID, Entfernen über Plan-Deletes (nicht breaking); Live-Abnahme offen (Docker-VMs gestoppt)", status: "completed" },
          { id: "s3", content: "#261 S3 · CLI: stack container add|remove (--image | --build …), stack compose add|remove (Kurz-/Langform automatisch); validiert, atomisch, Kommentare bleiben; Help, Skill, cli-contract; 5 CLI-Tests + Fehler-Contract", status: "completed" },
          { id: "s4", content: "#262 S4 · Herkunft: docker ps/REST liefern source (stack|compose|manual), composeProject, service, builtFrom; Spalte SOURCE; Swift-Modell ContainerSource (unbekannt → manual) + Wire-Test", status: "completed" },
          { id: "s5", content: "#263 S5 · App: Swift-Modell + Validierung (TopologyWorkloads*), Docker-Abschnitte im VM-Inspector mit Sheets (Image|Dockerfile, Compose-Optionen, Dateiauswahl relativ zum Stack), Entfernen per Bestätigungs-Modal, ContainerPage nach Herkunft gruppiert; YAML aus der App besteht vzctl validate; Apply-Abnahme offen", status: "completed" },
          { id: "s6", content: "#264 S6 · Doku + Beispiel: docker.md (Dockerfile-Builds, .dockerignore, arm64), hypernetwork-v1, Starlight-Guide (Builds, CLI/App), skill/yaml.md; examples/edge-dmz mit hello (Dockerfile) + whoami (Compose-Langform), edge-dmz-Test prüft docker_container/compose_project im Plan; validate + Docs-Build grün", status: "completed" },
          { id: "s7", content: "#265 S7 · MCP kann Container und Compose-Dateien in der Stack-Konfiguration hinzufügen und entfernen. Der Stdio-Test prüft die gespeicherte YAML und die Herkunft in docker_ps. Der Skill vzctl-stacks enthält Beispiele.", status: "completed" },
        ]}
      />

      <H2>CLI-Entwurf</H2>
      <Card>
        <CardBody>
          <pre style={{ margin: 0, fontSize: 12 }}>{`vzctl stack container add docker api --build ./api [--dockerfile F] [--build-arg K=V] [--target T] -p 8080:8080 -e K=V
vzctl stack container add docker redis --image redis:7-alpine
vzctl stack container remove docker api
vzctl stack compose add docker apps/api/compose.yaml [--profile dev] [--env-file .env] [--build missing|always|never]
vzctl stack compose remove docker apps/api/compose.yaml
# danach wie gewohnt: vzctl plan | vzctl apply`}</pre>
        </CardBody>
      </Card>

      <H2>Abnahme</H2>
      <Table
        headers={["Fall", "Erwartung"]}
        rows={[
          ["Dockerfile geändert → apply", "Image neu gebaut, nur dieser Container recreated, VM unverändert"],
          ["Nichts geändert → apply", "Build aus Cache, kein Recreate"],
          ["Container aus Config entfernt → apply", "Container weg, Volumes bleiben, manuelle Container unberührt"],
          ["Compose-Eintrag entfernt → apply", "compose down für genau dieses Projekt"],
          ["Docker-VM gestoppt", "Plan zeigt Container-Schritte neutral; kein Auto-Start"],
          ["App: Container hinzufügen", "hypernetwork.config.yaml geändert, vzctl validate grün, Apply aus der App"],
          ["MCP-Aufruf über stdio", "Dockerfile, Image und Compose werden über die echte CLI eingetragen und entfernt. Bei einem Validierungsfehler bleibt die Datei bytegleich."],
          ["Builds", "cargo + swift ohne Warnings"],
        ]}
      />

      <Callout tone="warning" title="Risiken">
        Build-Kontext wird bei jedem Apply per SSH hochgeladen (große Kontexte → .dockerignore empfehlen).
        Entfernen folgt dem Plan: Ressourcen aus altem State werden aus dem VM-Spec abgeleitet.
        Container gleichen Namens, die nicht dieser VM gehören, bleiben stehen und werden im Job-Log gemeldet.
      </Callout>

      <Divider />
      <Text tone="secondary">S0–S6 aus PR #273 sind auf main. S7 gehört zu #265. Die manuelle Apply-Abnahme auf iq-store steht noch aus.</Text>
    </Stack>
  );
}
