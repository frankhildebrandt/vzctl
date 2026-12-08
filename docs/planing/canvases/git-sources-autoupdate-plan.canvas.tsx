import {
  Callout, Card, CardBody, CardHeader, Grid, H1, H2, Pill, Row, Stack, Table, Text, TodoList,
} from "cursor/canvas";

/**
 * Implementation plan: stack Git sources (stack repo + child repos) that the
 * supervisor fetches periodically, shows in the app and updates on one click
 * or automatically (opt-in). Replaces the external lab bot (grokbot).
 */
export default function GitSourcesAutoUpdatePlan() {
  return (
    <Stack gap={24} style={{ padding: 24, maxWidth: 1100 }}>
      <Stack gap={8}>
        <H1>Git-Sources · Lab hält sich selbst aktuell</H1>
        <Text tone="secondary">
          Stack-Repo und Kind-Repos stehen in hypernetwork.config.yaml. Der Supervisor macht regelmäßig git fetch,
          zeigt den Stand in der App und aktualisiert per Klick oder per Auto-Apply. Ersetzt grokbot.
        </Text>
        <Row gap={8}>
          <Pill tone="info">Stand 2026-12-08</Pill>
          <Pill tone="success">Grundentscheidungen bestätigt</Pill>
          <Pill tone="success">V1, V2 bestätigt</Pill>
          <Pill tone="info">Epic #289</Pill>
          <Pill>Branch t3/git-repository-auto-update</Pill>
          <Pill tone="success">S1–S6 committet (bis 08831b3), S6 Lab-Abnahme offen</Pill>
        </Row>
      </Stack>

      <H2>Entscheidungen (mit Frank geklärt)</H2>
      <Table
        headers={["Thema", "Entscheidung", "Folge"]}
        rows={[
          ["Repos", "Stack-Repo + alle Kind-Repos, explizit in spec.sources", "Validierbar, keine Magie über Submodules oder Pfade"],
          ["Checkout", "Lokaler Checkout (path) oder managed Klon (url)", "Managed unter projects/{p}/sources/{name}"],
          ["Branch", "branch: auto erkennt den Branch des Checkouts", "Detached HEAD → nur anzeigen, kein Update"],
          ["Sicherheit Checkout", "Nur ff-only, nur bei sauberem Tree, nie reset/force", "Dirty oder divergiert → Status anzeigen, nichts tun"],
          ["UI-Edits", "Dirty durch UI-Edit blockiert Auto-Update sichtbar", "Badge „lokale Änderungen“ in der Sources-Seite"],
          ["Destruktiv", "Auto-Apply nur ohne breaking Actions", "Plan mit breaking > 0 wartet auf Bestätigungs-Modal"],
          ["Branch-Wechsel", "Nur managed Klon; lokaler Checkout nur mit Bestätigung", "Kein stiller Eingriff in Franks Working Copy"],
          ["Default", "notify + One-Click-Update; Auto-Apply per Schalter", "Kein Update ohne Opt-in"],
          ["Nacharbeit", "Apply + optionale Hooks (preApply/postApply)", "Ersetzt make-Skripte aus dem NetI-Checkout schrittweise"],
        ]}
      />

      <H2>Weitere Entscheidungen (bestätigt)</H2>
      <Grid columns={2} gap={16}>
        <Card>
          <CardHeader>V1 · Schalter liegen host-seitig, nicht in der YAML</CardHeader>
          <CardBody>
            <Text>
              Auto-Apply, Pause und Hook-Freigabe liegen in SQLite pro registriertem Stack. Grund: ein Schalter in der
              YAML macht den Checkout dirty und blockiert genau das Update, das er steuern soll. Die YAML beschreibt nur,
              was beobachtet wird (sources, poll, hooks).
            </Text>
          </CardBody>
        </Card>
        <Card>
          <CardHeader>V2 · Hooks brauchen Host-Freigabe</CardHeader>
          <CardBody>
            <Text>
              Hooks sind Code aus dem Repo. Wer mergen darf, könnte sonst Befehle auf dem Mac ausführen. Daher: Hooks
              laufen erst nach einmaliger Freigabe in der App. Ändern sich Hook-Befehle durch ein Update, gilt das als
              breaking → Bestätigung nötig, kein Auto-Apply.
            </Text>
          </CardBody>
        </Card>
      </Grid>

      <H2>Befunde im Bestand</H2>
      <Table
        headers={["ID", "Befund", "Quelle", "Konsequenz"]}
        rows={[
          ["G-B1", "Kein Git-Code in CLI oder Daemon", "crates/vzctl/src, daemon/Sources", "Neues Modul crates/vzctl/src/sources/ (git über Prozess, kein libgit2)"],
          ["G-B2", "Periodischer Worker als Muster: Swift-Timer ruft vzctl … --format json", "daemon/Sources/VzSupervisor/ControllerReconciler.swift#L35", "SourceWatcher gleich bauen; Logik in Rust, Swift nur Timer + Status + Event"],
          ["G-B3", "Plan kennt breaking pro Action und zählt sie", "crates/vzctl/src/reconciler/plan.rs#L335", "Auto-Apply-Gate: breaking == 0"],
          ["G-B4", "Docker-Build: Image-ID entscheidet über Recreate", "crates/vzctl/src/docker/build.rs#L6", "Kind-Repo als Build-Kontext → Update + Apply baut Container neu"],
          ["G-B5", "Job-Env erbt Prozess-Env, PATH inkl. Homebrew", "daemon/Sources/VzSupervisor/RestJobs.swift#L149", "SSH_AUTH_SOCK im LaunchAgent live prüfen; sonst Keychain-Credential-Helper"],
          ["G-B6", "Stack-Registry + Jobs + SSE vorhanden", "docs/specs/supervisor-rest-v1.md", "Neue Routen unter /v1/stacks/{id}/sources"],
          ["G-B7", "update ohne neue Commits meldet up_to_date, auch wenn ein früherer Pull nie angewendet wurde", "Smoke-Test S3", "Supervisor merkt pending_apply bis update --confirm → applied (S4)"],
          ["G-B8", "LaunchAgent-Env hat SSH_AUTH_SOCK (launchd ssh-agent); SSH-Fetch ohne Prompt verifiziert; HTTPS über GCM", "ps eww vz-supervisor", "GCM_INTERACTIVE=never zusätzlich gesetzt"],
        ]}
      />

      <H2>Config-Skizze</H2>
      <Callout tone="info">
        {`spec:
  sources:
    self:                  # Stack-Repo selbst
      path: .
      branch: auto
      poll: 5m             # weglassen = kein Polling, nur manuell
      hooks:
        postApply: ["make lab-update"]
    app:
      url: git@github.com:org/app.git
      branch: main
      poll: 10m`}
      </Callout>

      <H2>Ablauf eines Updates</H2>
      <Table
        headers={["Schritt", "Was passiert", "Abbruch wenn"]}
        rows={[
          ["1 fetch", "git fetch pro Source (Timer oder „Jetzt prüfen“)", "Netz/Auth-Fehler → Status error, Event"],
          ["2 status", "Branch, HEAD, upstream, ahead/behind, dirty, neue Commits", "—"],
          ["3 notify", "Event stack.sources.update_available, Badge in der App", "Pausiert → nur Status"],
          ["4 pull", "git merge --ff-only für alle behind-Sources", "dirty, divergiert, detached"],
          ["5 plan", "vzctl plan auf neuem Stand", "breaking > 0 oder Hook-Änderung → warten auf Bestätigung"],
          ["6 hooks pre", "preApply im Repo-Verzeichnis, Ausgabe ins Job-Log", "Exit ≠ 0"],
          ["7 apply", "bestehende Apply-Pipeline mit Journal", "Apply-Fehler (Journal → resume/abort)"],
          ["8 hooks post", "postApply, Ausgabe ins Job-Log", "Exit ≠ 0 → Status failed"],
        ]}
      />

      <H2>Slices</H2>
      <TodoList
        items={[
          { label: "S1 #290 Spec: spec.sources in hypernetwork-v1.md + Schema + validate (path/url exklusiv, poll-Dauer, hooks-Form)", done: true },
          { label: "S2 #291 Rust: vzctl stack sources status|fetch|pull --format json (ff-only, dirty/divergiert/detached/wrong_branch, managed Klon)", done: true },
          { label: "S3 #292 Rust: stack sources update (Gate: breaking + hooks_hash, --confirm, --trusted-hooks) + Hooks-Runner mit Timeout", done: true },
          { label: "S4 #293 Supervisor: SourceWatcher (Timer je poll), Host-State in SQLite v3 (pause, autoApply, trustedHooksHash, pending), Events", done: true },
          { label: "S5 #294 REST: GET /v1/stacks/{id}/sources, POST …/fetch, …/update → Job, PUT …/settings; Spec supervisor-rest-v1.md", done: true },
          { label: "S6 #295 App: Sources-Seite in Stack-Sidebar (Stand, Commits, Prüfen, Update, Pause, Auto-Apply-Schalter, Hook-Freigabe, Bestätigungs-Modal)", done: true },
          { label: "S7 #296 Doku (apps/docs) + Live-Abnahme im Lab, grokbot abschalten", done: false },
        ]}
      />

      <H2>Risiken</H2>
      <Table
        headers={["Risiko", "Gegenmaßnahme"]}
        rows={[
          ["Fetch hängt (Auth-Prompt, Netz)", "GIT_TERMINAL_PROMPT=0, GCM_INTERACTIVE=never, BatchMode SSH, Timeout"],
          ["Update während laufendem Apply", "Ein Job pro Stack; Update wartet oder wird übersprungen"],
          ["Mehrere Sources teilweise aktualisiert", "Erst alle pullen, dann ein Plan/Apply; Fehler bei einem → nichts anwenden"],
          ["Hooks als RCE-Pfad", "V2: Host-Freigabe, Hook-Änderung = breaking"],
        ]}
      />
    </Stack>
  );
}
