import * as React from "react";

const repo = "https://github.com/frankhildebrandt/vzctl/blob/81ed86c010afa723391684d9b2593467203d87e5/";

const github = "https://github.com/frankhildebrandt/vzctl";
const results = [
  { title: "VM-Liste bedienbar", tauri: 830, native: 613, beta: 794, unit: "ms" },
  { title: "Speicher bei bedienbarer Liste", tauri: 170.21, native: 37.16, beta: 45.25, unit: "MiB" },
  { title: "CPU bei 20 Logzeilen/s", tauri: 40.60, native: 26.45, beta: 24.58, unit: "% eines Kerns" },
];
const issuesByPhase: Record<string, number[]> = {
  M0: [117],
  M1: [118, 119],
  M2: [120],
  M3: [121, 122, 123, 124],
  M4: [125, 126],
  M5: [127, 128, 165],
  M6: [129, 130],
};

const phases = [
  {
    id: "M0", title: "Referenz und Testlabor", days: "2–3", needs: "Start",
    build: "Jede Route, jeden Projekt-Tab und alle 13 Tauri-Kommandos einer Funktion und einem Abnahmetest zuordnen. Mit einer Kopie von examples/edge-dmz, eigenem State-Verzeichnis und Test-Supervisor arbeiten.",
    check: "Die heutige App liefert Referenzwerte für Kaltstart bis zur bedienbaren VM-Liste, RAM inklusive WebKit-Prozessen und CPU bei Live-Logs. Auf demselben Mac jeweils fünf Läufe erfassen. Gestoppte Nutzer-VMs bleiben für alle Tests gestoppt.",
    result: "Funktionsmatrix, reproduzierbare Testdaten und Messprotokoll für beide Clients.",
  },
  {
    id: "M1", title: "Erster nativer Bedienablauf", days: "5–8", needs: "M0",
    build: "Vorgeschlagener Ort: apps/vzctl-macos/. Eine separat installierbare SwiftUI-App öffnet einen Projektordner, listet seine VMs und zeigt Live-Logs. Ein Swift-Client kapselt REST über api.sock, Loopback-TCP mit Bearer-Token und Ereignisströme.",
    check: "projekt/vm bleibt im URL-Pfad korrekt kodiert. Nach einem Neustart des Test-Supervisors lädt die App den aktuellen Zustand und setzt den Stream einmal fort. Zwei Fenster behalten ihre eigene VM-Auswahl. Startzeit und RAM mit M0 vergleichen.",
    result: "Entscheidung über die Portierung der Betriebsansichten. Voraussetzung sind der vollständige Bedienablauf und ein erklärbarer Ressourcenverbrauch.",
  },
  {
    id: "M2", title: "Web-Komponenten im nativen Fenster erproben", days: "3–5", needs: "M1",
    build: "X6 und xterm.js als lokale Web-Bundles in zwei WKWebViews laden. Tauri-Aufrufe hinter typisierten Adaptern bündeln. Swift prüft Nachrichtentyp, Herkunft und zugehöriges Projekt oder Terminal. Zugangstoken liegen im Host.",
    check: "Einen Knoten verschieben und nach Fensterwechsel wiederfinden. Im Terminal Eingabe, Resize und Ausgabe prüfen. Nach Schließen des Fensters sind Streams und Sitzungen freigegeben. Unbekannte Nachrichten werden abgewiesen.",
    result: "Entscheidung über beide Einbettungen einzeln. Scheitert eine, bleibt die betreffende Funktion im Tauri-Client, bis ein Ersatz separat bewertet ist.",
  },
  {
    id: "M3", title: "Projektbetrieb und Host-Verwaltung", days: "8–13", needs: "M1 · nach Entscheidung",
    build: "Dashboard, Projekte, VM-Details, Dienste, Mounts, Netze, Container, Images, Doctor, Debug und Fehlerhistorie in SwiftUI umsetzen. Plan, Diff, Apply, Down und Wiederaufnahme nutzen die bestehenden Supervisor-Jobs. Einstellungen, Sprache und kontextuelle Sidebar mitführen.",
    check: "Apply im Testprojekt einmal starten, Ansicht wechseln, Fortschritt und Ergebnis derselben Job-ID wiederfinden. Unterbrochenen Lauf fortsetzen oder abbrechen. Löschen und Purge verlangen Bestätigung. Gestoppte VMs erscheinen neutral, ein ausgefallener Dienst einer laufenden VM als Fehler.",
    result: "Jeder native Betriebsablauf ist mit seiner Referenz aus M0 abgeglichen, einschließlich Admin-Dialogen, DE/EN und Tastaturbedienung.",
  },
  {
    id: "M4", title: "Terminal und Topologie vervollständigen", days: "8–14", needs: "M2 · parallel zu M3 möglich",
    build: "Swift verwaltet Console-UDS und Exec-TTY mit Resize, Detach und Sitzungsende. X6 behält Auswahl, Palette, Verbindungen, Firewall-Regeln und Layout. Der Editor schreibt fachliche Änderungen über die Stack-API in hypernetwork.config.yaml, das Layout in .vzctl/diagram.json.",
    check: "Console und Exec getrennt prüfen, einschließlich Ctrl-P Ctrl-Q, Scrollback und erneutem Öffnen. Projekt mit Kommentaren und unbekannten YAML-Feldern bearbeiten und mit vzctl validate prüfen. Bei Schreibfehler bleiben die Änderungen zur Wiederholung erhalten. Fit View nach Hintergrundwechsel mit sichtbaren Knoten prüfen.",
    result: "Beide Werkzeuge bestehen ihre bisherigen Fachtests und einen Test im installierten Mac-Fenster.",
  },
  {
    id: "M5", title: "Beta, Datenübernahme und Rückweg", days: "4–7", needs: "M3 + M4",
    build: "Beta mit eigener Bundle-ID neben Tauri installieren. Die bisherige App exportiert auf Wunsch zuletzt geöffnete Projekte, Sprache und Theme aus ihrem Web-Speicher. Swift importiert die Werte einmalig und wiederholbar. Beide Clients lesen dieselben Projektdateien.",
    check: "Upgrade mit bestehenden sowie fehlenden Einstellungen prüfen. Dasselbe Projekt abwechselnd in beiden Clients öffnen und speichern. Zur Tauri-App zurückwechseln und einen gestarteten Job über den Supervisor wiederfinden. Alle Zeilen der M0-Matrix erhalten einen Abnahmebeleg oder eine explizite Entscheidung.",
    result: "Freigabe für den Wechsel, sobald Bedienabläufe, Datenübernahme und Rückkehr zur bisherigen App im Testlabor funktionieren.",
  },
  {
    id: "M6", title: "Als Standard ausliefern", days: "3–5", needs: "M5",
    build: "make package auf das native App-Bundle umstellen. Produktname, produktive Bundle-ID dev.vzctl.ui, Lizenzhinweise, Installationspfad und CLI-Artefakte prüfen. Die zuletzt kompatible Tauri-App für eine Übergangsversion als Rückfallpaket vorhalten.",
    check: "Auf einem sauberen macOS-26-System DMG-Erststart und PKG-Installation prüfen, auf einem bestehenden System Update und Rückwechsel. Signatur und gegebenenfalls Notarisierung nach Releaseprofil prüfen. Supervisor, Helpers und CLI bestehen ihren bisherigen Pakettest.",
    result: "Tauri nach erfolgreicher Übergangsversion aus dem Standard-Build entfernen. Die Web-Builds und Tests für X6 und xterm.js laufen weiter.",
  },
];

const sources = [
  ["UI-Routen", "apps/vzctl-ui/src/routes.tsx"],
  ["Tauri-Kommandos", "apps/vzctl-ui/src-tauri/src/lib.rs"],
  ["REST und Ereignisse", "docs/specs/supervisor-rest-v1.md"],
  ["Terminaltransport", "apps/vzctl-ui/src-tauri/src/terminal.rs"],
  ["Projektdateien", "apps/vzctl-ui/src/features/persistence/projectIo.ts"],
  ["WebKit-Abnahme", "docs/planing/ui-native-rendering-2026-10-20.md"],
  ["Apply-Abnahme", "docs/planing/ui-native-apply-2026-10-20.md"],
  ["Paketbau", "scripts/package-macos.sh"],
];

const style = `
.vz-mac-plan {font: 14px/1.5 var(--font-sans,system-ui);color:inherit;max-width:900px;margin:auto}
.vz-mac-plan h1 {font-size:clamp(23px,4vw,32px);line-height:1.15;margin:0 0 8px}
.vz-mac-plan h2 {font-size:18px;margin:20px 0 6px}
.vz-mac-plan p {margin:5px 0 10px}
.vz-mac-plan .meta {color:var(--muted-foreground,inherit);font-size:13px}
.vz-mac-plan details {border-top:1px solid var(--border,#81818166)}
.vz-mac-plan summary {cursor:pointer;padding:10px 0;font-weight:600}
.vz-mac-plan summary:focus-visible {outline:2px solid var(--ring,currentColor);outline-offset:2px}
.vz-mac-plan summary small {font-weight:400;white-space:nowrap}
.vz-mac-plan .phase {color:var(--chart-1,inherit);margin-right:7px}
.vz-mac-plan dl {margin:0 0 16px 18px}
.vz-mac-plan dt {font-weight:650;margin:6px 0 1px}
.vz-mac-plan dd {margin:0}
.vz-mac-plan .sources {display:flex;flex-wrap:wrap;gap:4px 15px}
.vz-mac-plan a {color:inherit;text-underline-offset:3px}
.vz-mac-plan figure {margin:12px 0}
.vz-mac-plan figcaption {font-weight:600}
.vz-mac-plan .metric {display:grid;grid-template-columns:5rem minmax(40px,190px) auto;align-items:center;gap:8px;margin:3px 0}
.vz-mac-plan .bar {height:7px;background:var(--chart-1,#3773ad);border-radius:4px}
.vz-mac-plan .metric:last-of-type .bar {background:var(--chart-2,#38846d)}
.vz-mac-plan .metric:first-of-type .bar {background:var(--muted-foreground,#80858a)}
`;

export default function NativeMacMigrationCanvas() {
  return (
    <article className="vz-mac-plan" lang="de">
      <style>{style}</style>
      <header>
        <h1>vzctl als native Mac-App</h1>
        <p>SwiftUI für Projektfenster, Navigation und Betrieb. X6 und xterm.js bleiben als eingebettete Werkzeuge. CLI und Supervisor führen Änderungen aus und verwalten den Zustand.</p>
        <p className="meta">Stand 3. Dezember 2026 · Mindestversion macOS 26</p>
        <nav className="sources" aria-label="GitHub-Planung">
          <a href={github + "/milestone/9"}>Milestone NativeApp</a>
          <a href={github + "/issues/116"}>Epic #116</a>
          <a href={github + "/blob/6ecfd64/apps/vzctl-macos/README.md#bauen-und-starten"}>Gemeinsame SwiftUI-Beta ausprobieren</a>
          <a href={github + "/issues/124"}>Diagnose und Einstellungen</a>
          <a href={github + "/issues/122"}>VM-Verwaltung</a>
          <a href={github + "/pull/150"}>Abgenommenes VM-Terminal</a>
          <a href={github + "/issues/126"}>Topologie</a>
        </nav>
      </header>
      <h2>Entscheidung für den nativen Ausbau</h2>
      <p>Projektbetrieb, VM-Verwaltung, Diagnose und Terminal sind einzeln abgenommen. Der Editor speichert YAML und Layout im signierten Fenster. Die Beta-Prüfung verbindet diese Ansichten und prüft den Wechsel zwischen Tauri und SwiftUI. Auf main baut die Paketierung die native App als Standard. Das Tauri-Rückfallpaket ist auf macOS 26 geprüft. Die Veröffentlichung der Übergangsversion steht aus.</p>
      <p>Alle 39 Punkte der ursprünglichen Funktionsmatrix haben einen Beleg im Fenster, im Labor oder in automatisierten Tests. Sie decken 22 Routen, vier Projekttabs und 13 Tauri-Kommandos ab. Beim Wechsel zwischen beiden Apps blieb die Job-ID erhalten. Der Worker erhielt genau einen Apply. <a href={github + "/blob/b968a63/docs/planing/native-app-funktionsmatrix.md"}>Funktionsmatrix</a> · <a href={github + "/issues/128"}>Beta-Abnahme</a></p>
      <p>Beim Ersetzen einer laufenden VM bestätigte der macOS-26-Einzeltest den regulären Stop. Vor dem Löschen prüft der Supervisor die bestätigte Instanz und ihren Stillstand. PR #199 bindet auch den Stop an die bestätigte Instanz, Helper-PID und Prozessstartzeit. Nach einem Instanz- oder Helperwechsel blieb im privaten Prozesslabor der aktuelle Helper am Leben. Zwei Ubuntu-24.04.4-Gäste bestätigten den Poweroff im späten systemd-Hook mit der Boot-ID des jeweils gestarteten Gasts. Beide Ersatz-VMs hatten eine neue Identität. Im Fenster von #200 behielt Abbrechen den laufenden Gast. Bestätigen führte zur neuen Identität und drei vCPUs. <a href={github + "/actions/runs/47042087556/job/144032684982#step:13:1"}>Instanzgebundener Ersatz im Fenster</a> · <a href={github + "/pull/195"}>Bedingtes Löschen</a> · <a href={github + "/pull/199"}>Stop der bestätigten Instanz</a> · <a href={github + "/pull/200"}>Gastshutdown beim Ersetzen</a></p>
      <p>Im macOS-26-Fenster nannte ⌘Q beide Projekte mit Änderungen. Abbrechen erhielt beide Entwürfe. Verwerfen beendete die App regulär und ließ YAML und Layouts bytegleich. Der gemeinsame Beta-PR enthält diesen Test, die instanzgebundene VM-Ersetzung, die Lesepause und den vollständigen Bundle-Austausch. Im gemeinsamen Fensterlauf blieb die deutsche Logansicht während der Pause stabil. Der englische Test brach vor dem Tastendruck ab. Der Fenstertreiber vergleicht jetzt die Zeilen an festen Stellen vor und nach Bild↑. Die Freigabe steht aus. Die VoiceOver-Hörprüfung ist als Zusatz dokumentiert. Developer-ID-Signaturen und Notartickets gehören zur Paketabnahme. <a href={github + "/actions/runs/47042087556/job/144032684982#step:18:1"}>Zwei Projekte bei ⌘Q</a> · <a href={github + "/actions/runs/47049047863/job/144056011119#step:17:1"}>Prüfung der Lesepause</a> · <a href={github + "/pull/203"}>Erste Fokuskorrektur</a> · <a href={github + "/pull/190"}>Gemeinsamer Beta-PR</a> · <a href={github + "/issues/129"}>Paketfreigabe</a></p>
      <h2>Etappen und Abnahme</h2>
      {phases.map((phase, index) => (
        <details key={phase.id} open={index === 0}>
          <summary><span className="phase">{phase.id}</span>{phase.title} <small>· {phase.days} PT</small></summary>
          <dl>
            <dt>Voraussetzung</dt><dd>{phase.needs}</dd>
            <dt>Umsetzung</dt><dd>{phase.build}</dd>
            <dt>Abnahme</dt><dd>{phase.check}</dd>
            <dt>Ergebnis</dt><dd>{phase.result}</dd>
            <dt>GitHub-Issues</dt>
            <dd className="sources">{issuesByPhase[phase.id].map(number => (
              <a key={number} href={github + "/issues/" + number}>#{number}</a>
            ))}</dd>
          </dl>
        </details>
      ))}
      <h2>Stand der Referenzaufnahme</h2>
      <p>Die <a href={github + "/blob/375f4c3/docs/planing/native-app-funktionsmatrix.md"}>Funktionsmatrix</a> deckt 22 Router-Einträge, vier Projekt-Tabs und 13 Tauri-Kommandos ab. Fünf Starts auf dem M1 Pro ergaben im Median 830 ms bis zur bedienbaren VM-Liste und 170,21 MiB für App und WebKit. Bei 20 Logzeilen/s nutzten sie 40,60 % eines CPU-Kerns.</p>
      <p>Nach dem Supervisor-Neustart stand die Anzeige acht Sekunden still. Erst das erneute Öffnen der Quelle brachte laufende Zeilen zurück. M1 übernimmt den Bedienablauf und prüft die automatische Wiederverbindung im selben Labor.</p>
      <nav className="sources" aria-label="Abnahme M0">
        <a href={github + "/blob/81e6b43/docs/planing/native-app-labor.md"}>Labor nachbauen</a>
        <a href={github + "/blob/021189a/docs/planing/native-app-referenzmessung.md"}>Messprotokoll mit Einzelwerten</a>
      </nav>
      <h2>M1 · Betriebsansichten nativ fortsetzen</h2>
      <p>Nach mehr als vier Sekunden Ausfall verband sich die native Logansicht selbstständig wieder. Zwei Fenster behielten unterschiedliche Projekte und Logquellen. Beim Schließen eines Fensters endete nur dessen Stream.</p>
      {results.map(metric => (
        <figure key={metric.title}>
          <figcaption>{metric.title}</figcaption>
          {([["Tauri", metric.tauri], ["SwiftUI M1", metric.native], ["Beta M5", metric.beta]] as const).map(([name, value]) => (
            <div className="metric" key={name}>
              <span>{name}</span>
              <span className="bar" aria-hidden="true" style={{width: (value / metric.tauri * 100) + "%"}} />
              <span>{value.toLocaleString("de-DE")} {metric.unit}</span>
            </div>
          ))}
        </figure>
      ))}
      <p className="meta">Median aus je fünf Prozessstarts mit warmen Dateicaches auf demselben M1 Pro. Der M1-Prototyp öffnet die VM-Liste direkt. Tauri und die integrierte Beta starten im Dashboard. <a href={github + "/blob/b3c5f7e/docs/planing/native-app-m1-abnahme.md"}>Einzelwerte und Abnahme</a></p>
      <h2>M2 · X6 und xterm.js im signierten Fenster</h2>
      <p>Der X6-Knoten ließ sich von (64, 64) nach (144, 128) ziehen und blieb nach einem Fensterwechsel dort. Das zweite Fenster behielt seine eigene Position. Beide Werkzeuge liefen aus dem lokalen Bundle bei gesperrtem IP-Netz.</p>
      <p>Zwei Terminals zeigten jeweils das Echo ihrer eigenen Tastatureingabe. Eine Größenänderung von 54 × 20 auf 62 × 24 erreichte Swift. Nach dem Schließen des zweiten Fensters war das erste weiterhin bedienbar. Der Test verwendete lokale Echo-Sitzungen. <a href={github + "/blob/01d67a2/docs/planing/native-app-m2-web-tools.md"}>Befunde und Reproduktion</a></p>
      <h2>M3 · Ressourcenansichten abgenommen</h2>
      <p>Im signierten Fenster blieben gleichnamige Netze und die Docker-Inventare zweier Projekte getrennt. Das Abbrechen der Netzlöschung und des Tag-Ersatzes ließ beide Ressourcen bestehen. Ein bestätigter Rebake behielt beim Wechsel zur Netzansicht seine Job-ID. Nach der Rückkehr zeigte das Fenster das letzte Builder-Log und den erfolgreichen Abschluss.</p>
      <p className="meta">Der Test nutzte den echten Supervisor mit SQLite und Jobrunner. Docker und der Image-Bau liefen über einen kontrollierten Worker. <a href={github + "/blob/bc7c494/docs/planing/native-app-m3-ressourcen.md"}>Prüfschritte und Laboraufbau</a></p>
      <p>Auf macOS 26 behielt der Laborcontainer beim Anlegen, Stoppen, Starten und Neustarten dieselbe ID. Im Image-Fenster war ein ungültiger Tag gesperrt. Pull, Bake und Seal lieferten je eine eigene Job-ID. Nach Seal erschien <code>ubuntu-22.04@lab-v2</code> als versiegelt. Der Worker simulierte den Image-Bau. <a href={github + "/actions/runs/47009282441/job/143922621196"}>Image- und Containerlauf</a></p>
      <h2>M3 · Projektbetrieb und Wiederaufnahme abgenommen</h2>
      <p>Der Apply blieb auch nach dem Wechsel zum Dashboard bei derselben Job-ID. Eine aktive Lease sperrte Resume und Abort. Nach ihrem Ablauf zeigte die App den Resume-Fehler der geänderten Konfiguration. Der bestätigte Abort schloss das Journal. Eine in der App angelegte Projektdatei bestand <code>vzctl validate</code>. <a href={github + "/blob/1ed2be2/docs/planing/native-app-m3-abnahme.md"}>Bediennachweis mit Testdaten</a></p>
      <p>Im signierten Fenster liefen Up, Down, Up und Purge unter vier verschiedenen Job-IDs durch. Down stoppte den Laborprozess mit SIGTERM und erhielt das VM-Bundle. Purge stoppte ihn mit SIGKILL und entfernte nur <code>cycle/web</code>. Beide Kontroll-VMs blieben gestoppt. Gastprozesse waren simuliert. <a href={github + "/actions/runs/47000866308/job/143892819195"}>Job- und Dateinachweis auf macOS 26</a></p>
      <h2>M3 · VM-Verwaltung am echten Gast</h2>
      <p>Im zweiten Ubuntu-Labor bestätigte <code>nproc</code> nach einem Neustart den Wechsel von zwei auf drei vCPUs und zurück. Nach Live-Mount und Unmount blieb die Datei im bestehenden Mount lesbar. Die native App unterschied zwei gleichnamige VMs aus verschiedenen Projekten. <a href={github + "/pull/154"}>VM-Verwaltung und Dienstaktionen</a></p>
      <p>In der nativen Diensteliste lassen sich Name oder Beschreibung mit „Aktiv“ und „Inaktiv“ kombinieren. Die Zähler beziehen sich auf alle Units des gewählten Typs. Bei 620 Punkten Breite schaltete der AppKit-Regler auf Deutsch und Englisch zwischen vier Diensten und zwei inaktiven Diensten um. Der Fensterlauf auf macOS 26.7.2 bestätigte Such- und Zustandsfilter, Zähler und den Wechsel auf Timer und Sockets. Ein abgebrochener Stop ließ den Dienst aktiv. <a href={github + "/actions/runs/47024436293/job/143973754646#step:15:1"}>Dienstefilter im Fenster</a> · <a href={github + "/blob/7c393cc/docs/planing/design/native-dienste-hell.png"}>Diensteliste ansehen</a></p>
      <h2>M4 · Konsole und Shell am echten Gast</h2>
      <p>Die signierte Beta öffnete Konsole und Shell auf einem eigens geklonten Ubuntu-24.04-Gast. Unicode-Einfügen, Scrollback und Ctrl-P Ctrl-Q funktionierten. Nach dem Vergrößern meldete der Gast 104 statt 87 Spalten bei 19 Zeilen. Zwei Fenster konnten unabhängig arbeiten. Nach dem letzten Fenster waren alle Exec-Sockets freigegeben. <a href={github + "/pull/150"}>Implementierung und Abnahme</a></p>
      <h2>M3 · Diagnose und Einstellungen</h2>
      <p>Die signierte App wechselte Sprache und Theme in zwei Fenstern. Der Abbruch des Admin-Dialogs war im Fenster sichtbar. Der SQL-Fehler erschien genau einmal in der Historie. Die kopierte Diagnose enthielt den Secret-Testwert nicht. Rollen und Beschriftungen wurden über die macOS-Bedienungshilfen geprüft. Eine Hörprüfung mit VoiceOver steht aus. <a href={github + "/pull/151"}>Diagnose-Abnahme</a></p>
      <h2>M4 · Topologie</h2>
      <p>Im Inspektor führt Tab zum Feld „Element“. Dort lassen sich vorhandene VMs und Netze mit den Pfeiltasten auswählen und mit Eingabe umbenennen. WebKit und Chromium trennten auch gleichnamige VMs und Netze. Im unsichtbaren nativen WebKit-Fenster wurde aus „host“ die VM „host2“. Die Swift-Bridge übergab dem Testspeicher die vollständige YAML mit genau dieser Änderung. <a href={github + "/pull/193"}>Tastaturbedienung und Tests</a></p>
      <p>Wer ein Projektfenster mit ungespeicherter Topologie schließt, kann weiterarbeiten oder den Entwurf verwerfen. Das gilt auch für eine noch nicht übernommene Firewall-Regel. Beim Beenden nennt ein Dialog alle betroffenen Projekte. Im signierten Fenster blieben nach Abbrechen bei ⌘Q beide Fenster und der Regelentwurf erhalten. Beim Verwerfen über den Fensterschluss blieben die Projektdateien bytegleich. Dieser Lauf enthielt einen Entwurf. <a href={github + "/actions/runs/47024436293/job/143973754646#step:16:1"}>Fensterlauf auf macOS 26.7.2</a></p>
      <p>Der signierte Editor speicherte Netz und Firewall-Regel in einer gültigen Projektdatei. Kommentare, unbekannte Felder und Layout blieben erhalten. Schreibfehler in YAML und Layout ließen sich getrennt beheben. Der macOS-Fenstertest bestätigte je zwei Wechsel von Debug zur Topologie in edge-dmz und loopback. In beiden Projekten waren Netz, Web-Gast und Verbindung sichtbar. YAML und Layout blieben unverändert. <a href={github + "/pull/153"}>Editor-Abnahme</a> · <a href={github + "/actions/runs/46995846697/job/143874914130"}>Fensterlauf mit beiden Projekten</a></p>
      <h2>M5 · Übernahme des Tauri-Profils</h2>
      <p>Die laufende Tauri-App exportierte Projekte, Öffnungszeitpunkte, Sprache und Theme in eine JSON-Datei. Abbrechen ließ das Ziel unverändert. Die signierte Beta importierte die Datei über den Dateidialog. Eine erneute Übernahme bewahrte die native Sprachwahl und einen neu zugeordneten Ordner. Danach öffnete Tauri das Projekt mit seinem ursprünglichen Theme und seiner Sprache. <a href={github + "/pull/152"}>Profilexport</a> · <a href={github + "/pull/156"}>Import und Rückkehr</a></p>
      <h2>M5 · Gemeinsame Beta im Test</h2>
      <p>Unter „Alle VMs“ ließ sich die Einzel-VM <code>solo</code> anlegen und starten. Nach Abbruch von Stop lief dieselbe Helper-PID weiter. Bestätigtes Stoppen sendete SIGTERM. Liste und erneut geöffnetes Detail zeigten die gestoppte VM. Erst bestätigtes Löschen entfernte ihr Bundle. Die gleichnamige Projekt-VM lief weiter, die zweite Kontroll-VM blieb gestoppt. Der Runner verwendete einen eigenen Labor-Helper. <a href={github + "/actions/runs/47001941124/job/143896656158"}>Einzel-VM unter macOS 26</a></p>
      <p>Das Dashboard zeigte die fünf zuletzt geöffneten Projekte in der richtigen Reihenfolge. Abbrechen und Escape behielten beim Vergessen Registrierung und Verlauf. Erst die Bestätigung entfernte beide Einträge. Die YAML blieb bytegleich. <a href={github + "/actions/runs/47007533626/job/143916567999"}>Dashboard auf macOS 26</a></p>
      <p>In der Verwaltung und nach erneutem Öffnen zeigte die Labor-VM <code>1.536 MiB</code>. Der Abbruch beim Ersetzen ließ ihr Manifest bytegleich. Nach Bestätigung hatte sie das gewählte Image, einen neuen Agent-Token und drei vCPUs. Auch Abbrechen und Bestätigen beim Aushängen des schreibgeschützten Mounts stimmten mit dem Supervisor überein. <a href={github + "/actions/runs/47024436293/job/143973754646#step:11:1"}>VM-Verwaltung im Fenster</a></p>
      <p>Gestaltung, beide Topologie-Beispiele und der Projekt-Secret-Endpunkt sind in derselben Beta enthalten. 96 native Swift- und 273 Daemon-Tests bestanden lokal. Ein eigener macOS-26-Lauf prüft die Fenster unabhängig vom allgemeinen Build. <a href={github + "/pull/168"}>Gemeinsamer Abnahme-PR</a> · <a href={github + "/actions/runs/46995846697"}>Fensterlauf</a></p>
      <p>Die integrierte App startet im Dashboard. Eine offene Shell behielt ihren Scrollback über Images, Dashboard und Projekt hinweg. Zwei identische Container-IDs aus verschiedenen Projekten wurden im Fenster an die jeweilige Docker-VM geleitet. Die Tests verwendeten private Unix-Sockets mit simuliertem Gast. Beide Clients speicherten nacheinander je ein Netz. Die gemeinsame YAML bestand die CLI-Prüfung. Bei drei Clientwechseln blieb die Job-ID identisch. Der Worker erhielt genau einen Apply. <a href={github + "/pull/155"}>Integration und Prüfliste</a></p>
      <p>Die neue Logansicht filtert nach Text und Stufe. Bei iwatch lässt sich die Historie nachladen, während neue Zeilen eintreffen. Details, Kopieren und Teilen verwenden die gewählte Zeile. <a href={github + "/pull/157"}>Fenstertest in Deutsch und Englisch</a></p>
      <p>Die Fensterprüfung auf Deutsch und Englisch umfasst jetzt auch die Projekt- und VM-Verwaltung. Bei konkurrierenden Topologieänderungen erhält der zweite Editor einen Konflikthinweis. VM-Liste und Projektbetrieb teilen einen Ereignisstream. Im Sockettest erkannten beide Fenster den Neustart des Supervisors und verfolgten denselben Job weiter. <a href={github + "/pull/158"}>Sprachprüfung</a> · <a href={github + "/pull/160"}>Gleichzeitiges Speichern</a> · <a href={github + "/pull/161"}>Ereignisse und Wiederverbindung</a></p>
      <p className="meta">Bei 20 Logzeilen pro Sekunde nutzte die integrierte Beta im Median 24,58 % eines Kerns. Nach einem Supervisor-Neustart lief genau ein Stream wieder an. <a href={github + "/blob/17fa64b/docs/planing/native-app-beta-abnahme.md"}>Fünf Einzelmessungen und Testaufbau</a></p>
      <p>Wer in einer VM ältere Logzeilen liest, kann die Anzeige anhalten. Die Quelle bleibt verbunden. Im Modelltest blieb der Ausschnitt bei 405 neuen Zeilen stehen, während das zweite Fenster weiterlief. „Zurück zu Live“ zeigt die neuesten 400 Zeilen. <a href={github + "/pull/198"}>Lesepause für iwatch und Journald</a></p>
      <h2>M5 · Gestaltung des Projektfensters</h2>
      <p>Der ImageGen-Entwurf ordnet Projekt, Aktionen und laufenden Auftrag. Das Fenster zeigt Arbeitsschritt, Fortschritt und Log direkt unter den Aktionen. Im Dashboard benennt der kritische Status jetzt die fehlgeschlagene Host-DNS-Prüfung. Ein regulär gestoppter Vergleichsstack behält sein neutrales Pausensymbol. Hell, Dunkel und schmale Fenster wurden mit privaten Testdaten gerendert. <a href={github + "/blob/a785896/docs/planing/design/native-workspace.md"}>Entwurf und echte Ansichten</a> · <a href={github + "/pull/175"}>Statusanzeige in Deutsch und Englisch</a></p>
      <p>Terminal und Topologie folgen dem Farbschema des Fensters. Beim Wechsel blieben Terminalausgabe, ungespeicherte Änderung und Knotenposition erhalten. Drei Starts auf macOS 26 bestätigten Englisch und Dunkel nach regulärem Beenden und anschließend die Rückkehr zur Systemsprache. Beim Speichern der Host- und Projekt-OIDC-Einstellungen stimmten Bestätigung und gespeicherte Dateien überein. <a href={github + "/pull/179"}>Darstellung der Werkzeuge</a> · <a href={github + "/actions/runs/47015549170/job/143944001575"}>Neustart und OIDC im Fenster</a></p>
      <h2>M6 · Paketprüfung vor dem Standardwechsel</h2>
      <p>Am 3. Dezember wurden auf macOS 27.2.1 der Tauri-Standard und das optionale Paketpaar aus demselben Stand gebaut. Alle neun SHA-256-Prüfsummen stimmten. In jedem DMG entsprachen App und eingebetteter Installer der vorgesehenen Variante. Die Apps waren ad hoc signiert, die Installer unsigniert. <a href={github + "/commit/6ecfd64d9d6a66d2dbdb47c1e8dc01948f68c68e"}>Geprüfter Quellstand</a></p>
      <p>Der Paketkandidat weist die Signaturen von App und Installer getrennt aus. Liegen beide Developer-ID-Signaturen und alle Notartickets vor, prüft der Release-Workflow die App, den Installer und das DMG jeder gebauten Variante vor dem Upload. Bei der nativen Übergangsversion umfasst das auch den Tauri-Rückfall. Eine Ablehnung stoppt den Upload. Die schlüssellosen Pakettests decken auch eine Ablehnung beim Tauri-Rückfall ab. Die Prüfung mit echten Zertifikaten und Tickets auf macOS 26 steht aus. <a href={github + "/pull/189"}>Gatekeeper und Signaturstatus</a></p>
      <p>Für den gemeinsamen Stand wurden TAR, PKG und DMG jeweils für Native und Tauri gebaut. Die Prüfung gleicht die App und den eingebetteten Installer in beiden DMGs mit der vorgesehenen Variante ab. Ein vertauschtes Tauri-DMG wurde trotz passender Prüfsumme erkannt. Die Projekte aus Alpha 3 und Alpha 4 bestanden die Validierung. Der Standardaufruf baut die native App. Für die Version 0.3.0-alpha4 bestanden die Prüfungen aller sechs Artefakte. Auf macOS 26 bestanden der Start vom DMG, die Installation sowie der Wechsel zu Tauri und zurück zur nativen App. <a href={github + "/actions/runs/47044706789/job/144041488103"}>Paketprüfung des Standardwechsels</a> · <a href={github + "/pull/202"}>Paketstandard</a> · <a href={github + "/pull/186"}>Inhaltsprüfung und integrierter Paketkandidat</a> · <a href={github + "/pull/185"}>Gleichversioniertes Rückfallpaket</a></p>
      <p>Die native Beta und die Produktions-App enthalten die Originaltexte für Yams und das eingebaute LibYAML. Der Pakettest bestätigte die Lizenzsammlungen im TAR, im PKG und im DMG. <a href={github + "/pull/201"}>LibYAML im Paket</a></p>
      <p>Alpha 3 und Alpha 4 erhalten den Profilexport über das Tauri-Kompatibilitätspaket. Dessen Dashboard bewahrt auch offline gemerkte Ordner. In der fensterlosen Probe erreichten beide Projektpfade, Öffnungszeiten, Sprache und Farbschema den nativen Import. Ein zweiter Import ergab weiterhin zwei Projekte. <a href={github + "/pull/204"}>Profilübernahme aus beiden Alphas</a></p>
      <p>Beim Rückwechsel einer Entwicklerinstallation ersetzt <code>make install</code> das vollständige App-Bundle. Im Test verschwanden die Dateien der vorherigen Variante. Bei Kopierfehler oder fehlgeschlagener Veröffentlichung blieb die vorherige App gültig signiert. <a href={github + "/pull/197"}>Rückwechsel im Benutzerordner</a></p>
      <p>Zwei frische macOS-26.7.2-Runner installierten das jeweilige Tauri-Originalpaket und anschließend Native, den Tauri-Rückfall und erneut Native. Nach jedem Wechsel blieben die beiden registrierten Projekte, ihre Öffnungszeitpunkte, YAML und Diagramme erhalten. Beide Labore hatten ein leeres VM-Inventar. <a href={github + "/actions/runs/47006240294/job/143935668967"}>Upgrade ab Alpha 3</a> · <a href={github + "/actions/runs/47006240294/job/143935669044"}>Upgrade ab Alpha 4</a></p>
      <p>Auf macOS 26.7.2 startete die native App aus dem DMG. Nach nativer Erstinstallation, Rückwechsel zu Tauri und erneutem nativen Upgrade waren CLI, Supervisor und alle drei LaunchAgents verfügbar. Die Projektdatei blieb bytegleich. Getestet wurde mit ad-hoc-signierten Apps. Developer-ID-Signierung, Notarisierung und die abschließende Fensterabnahme stehen aus. <a href={github + "/actions/runs/46989243389/job/143851356623"}>Installationsprotokoll</a> · <a href={github + "/pull/159"}>Paketkandidat</a> · <a href={github + "/pull/163"}>Anleitung für den Rückwechsel</a></p>
      <h2>Referenzen im Repository</h2>
      <nav className="sources" aria-label="Quellen">
        {sources.map(([name, path]) => <a href={repo + path} key={path}>{name}</a>)}
      </nav>
    </article>
  );
}
