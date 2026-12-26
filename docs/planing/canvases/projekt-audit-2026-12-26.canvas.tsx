import { Callout, H1, H2, Link, Pill, Row, Stack, Table, Text } from "cursor/canvas";

export default function ProjektAudit() {
  return (
    <Stack gap={20} style={{ padding: 24, maxWidth: 1100 }}>
      <Stack gap={8}>
        <H1>vzctl · Projektprüfung vom 26. Dezember 2026</H1>
        <Text tone="secondary">
          Geprüft wurden CLI, Swift-Dienste, Mac-App, Linux-Gast, KI-Zugriff, Dokumentation und Installation.
          Grundlage der Prüfung war dd12e2f.
        </Text>
        <Link href="https://github.com/frankhildebrandt/vzctl/commit/ba4fe11d7afc8afd713b412fbfc4a747966a1598">Korrekturen und Regressionstests · ba4fe11</Link>
        <Row gap={8}>
          <Pill tone="info">Lokal geprüft</Pill>
          <Pill>Keine Installation</Pill>
          <Pill>Keine Nutzer-VM gestartet</Pill>
        </Row>
      </Stack>

      <Callout tone="warning" title="Größtes Risiko vor dem Update">
        „vzctl vm delete lab --force“ konnte den Projektordner lab samt lab/web löschen.
        Bei älteren Versionen immer die vollständige VM-ID prüfen. Der neue Code verweigert
        die Löschung eines vorhandenen Ordners ohne gültiges VM-Manifest.
        Das Verhalten wurde mit künstlichen Dateien vor und nach der Korrektur geprüft.
      </Callout>

      <H2>Was jetzt anders läuft</H2>
      <Table
        headers={["Bereich", "Korrektur", "Woran man sie erkennt"]}
        rows={[
          ["Löschen", "Die App übermittelt die bestätigte Instanz-ID. CLI und MCP können sie ebenfalls vorgeben.", "Bei einer zwischenzeitlich ersetzten VM bleibt die neue Instanz erhalten."],
          ["Stack entfernen", "Fehlt eine zuvor lokal verwaltete VM in der YAML, prüft Purge zuerst Bundle und Laufzeit.", "Ist sie noch vorhanden, nennt Exitcode 3 die ID. Kein Stopp und kein Verlust des Inventars."],
          ["Apply", "Die Journal-ID bindet Fortsetzen und Abbrechen an den geprüften Auftrag. Vor einem VM-Ersatz werden Eingaben und Images geprüft.", "Ein gewechseltes Journal oder fehlende Gastdateien stoppen den Lauf vor dem Eingriff. Alte Supervisoren lehnen die neuen Aufrufe ab, ohne einen anderen Auftrag auszuführen."],
          ["Netz und Diagnose", "Fehlgeschlagene Netzfreigaben bleiben wiederholbar. HTTP prüft 2xx, DNS die Auflösung. Der Gast prüft DNS und IP parallel.", "Ein offener Port mit HTTP 500 gilt als Fehler. Nach erfolgreicher DNS-Antwort darf der SSH-Port geschlossen sein."],
          ["Daten und Logs", "Große Job-Eingaben blockieren den Prozess nicht mehr. Transfers bis 256 KiB und das Ende eines Log-Streams werden geprüft.", "Der Client erkennt abgebrochene Übertragungen und bei aktuellem Helper auch späte Fehler im CLI-Logstream."],
          ["App und Dateien", "Neue Stacks verwenden dieselbe Vorlage. Gleichzeitige Schreibzugriffe, Größenangaben, Netzwerkadressen und OIDC-Sperren werden geprüft.", "Die zweite Anlage überschreibt keine YAML. Eine vom Kindprozess geerbte Dateikopie blockiert das nächste Speichern nicht."],
          ["Betrieb", "Installer erkennen aktive Dienste über deren Sockets und melden Kopierfehler. Dienste prüfen verwaiste Socket-Dateien vor dem Entfernen.", "Ein laufender Dienst behält seinen Socket. vz-net wird weiterhin nur geordnet beendet."],
        ]}
      />

      <H2>KI-Setup</H2>
      <Table
        headers={["Ort", "Änderung"]}
        rows={[
          ["AGENTS.md", "Von 9.972 auf 4.466 Byte gekürzt. Projektspezifische Regeln, Wege zum Code und Prüfziele bleiben direkt auffindbar. Die Details stehen bei den Verträgen."],
          ["Fünf Skills", "Beispiele für CLI, MCP und YAML abgeglichen. Die lokale und globale Installation ersetzt nur geänderte Dateien atomar. MCP bietet die fünf mitgelieferten Skills der laufenden Version an."],
          ["MCP", "stack_apply mit force oder resume braucht admin. Folgenschwere Aufrufe können journal_id und instance_id mitgeben. container_remove erzwingt die Entfernung nur auf ausdrücklichen Wunsch. Fehler bleiben auch bei HTTP 200 sichtbar."],
        ]}
      />

      <H2>Prüfnachweise</H2>
      <Text>
        Das einmal pro Prozess kompilierte YAML-Schema verkürzt die Laufzeit der 71 seriellen Konfigurationstests
        von 2,09 auf 0,72 Sekunden im Median. Drei Läufe je Variante, ohne Kompilierzeit, auf demselben Mac.
        Dateien und Pfade werden weiterhin einzeln geprüft. Die Messung gilt nur für diese Testgruppe.
      </Text>
      <Table
        headers={["Prüfung", "Umfang"]}
        rows={[
          ["Kernprüfungen", "897 Rust-Tests, 669 Swift-Tests (395 Dienste, 274 App), drei MCP-Prüfungen und vier Go-Pakete mit Race-Detector bestanden. Compilerwarnungen von Rust und Swift gelten als Fehler."],
          ["Pakete", "39 Pakettests, darunter der verschobene Release-Build mit dem eingebetteten Gast-Agenten. Die Installer-Tests verwenden simulierte Systemdienste."],
          ["KI und Dokumentation", "Alle fünf Skills mit CLI und MCP abgeglichen. Stack-Beispiel bis validate geprüft. Astro baut 16 Seiten. 120 relative Verweise und 32 Links in den generierten CLI- und MCP-Anleitungen sind gültig."],
          ["Grenzen", "Kein Zugriff auf echte Gastdaten. Live-Tests für den externen Image-Katalog und einen isolierten K3s-Namespace blieben ausgelassen."],
        ]}
      />
      <Text tone="secondary">
        Gesamtlauf mit VZCTL_TEST_RELOCATION=1 make ci lint GO_TEST_FLAGS="-race -count=1".
        Die Auswahl der CI-Prüfungen wurde zusätzlich mit acht Dateikombinationen getestet.
      </Text>

      <H2>Vor der Auslieferung</H2>
      <Table
        headers={["Priorität", "Was offen bleibt"]}
        rows={[
          ["1 · Versionen", "App, CLI, Supervisor, Helper und MCP gemeinsam aktualisieren. Für bestätigte Löschungen und Journale sind die neuen Routen /instance und /recover erforderlich. Parallele Gastprüfungen brauchen Guest-Agent 0.1.10."],
          ["2 · Abnahme", "In einem Wegwerfprojekt auf macOS 26 Neuinstallation, Update, Abbruch, Fortsetzung und App-Bestätigungen testen. Absturz oder Datenträgerfehler während eines VM-Ersatzes haben noch kein vollständiges Rollback."],
          ["3 · Fehleranzeige", "Bei einem Konflikt nach dem YAML-Schreiben kann die Laufzeit abweichen. Die App meldet diesen Teilfehler. Ein laufender REST-Logstream kann spätere Fehler nicht über den anfänglichen HTTP-Status melden."],
          ["4 · Paketbeilagen", "Der native Lizenzbericht erfasst 268 Komponenten. Neun Rust-Pakete liefern keinen Text mit. Die Quellen für asn1-rs-impl 0.2.0, block2 0.6.2, dispatch2 0.3.1, jsonschema-regex und jsonschema-value 0.61.2, objc2 0.6.4, objc2-encode 4.1.0, uuid-simd und vsimd 0.8.0 vor Veröffentlichung prüfen."],
        ]}
      />

      <H2>Sechs Erweiterungen auf GitHub</H2>
      <Text tone="secondary">
        Die ersten beiden Aufgaben haben Priorität P1, die weiteren P2. Alle sechs sind Vorschläge für die nächste Entwicklung.
      </Text>
      <Stack gap={4}>
        <Link href="https://github.com/frankhildebrandt/vzctl/issues/338">#338 · down --purge --dry-run</Link>
        <Text>Die Vorschau nennt betroffene Instanzen, Platten und ungeklärte Zuordnungen. Eine geänderte YAML oder Instanz macht die vorherige Bestätigung ungültig.</Text>
      </Stack>
      <Stack gap={4}>
        <Link href="https://github.com/frankhildebrandt/vzctl/issues/339">#339 · Projektgebundene MCP-Lesetokens</Link>
        <Text>Ein Lesetoken gilt für genau einen Stack und läuft automatisch ab. Listen, Einzelzugriffe, Jobs und Ereignisse beachten die gleiche Grenze.</Text>
      </Stack>
      <Stack gap={4}>
        <Link href="https://github.com/frankhildebrandt/vzctl/issues/340">#340 · stack wait</Link>
        <Text>CI-Läufe warten mit einer Frist auf ausgewählte Dienste und Claims. Der Bericht unterscheidet bereit, fehlgeschlagen und übersprungen.</Text>
      </Stack>
      <Stack gap={4}>
        <Link href="https://github.com/frankhildebrandt/vzctl/issues/341">#341 · stack logs</Link>
        <Text>Die letzten 200 Einträge aus Gästen und Containern erscheinen in einer gemeinsamen Zeitleiste mit Quelle. Fehlende Daten und abweichende Uhren bleiben sichtbar.</Text>
      </Stack>
      <Stack gap={4}>
        <Link href="https://github.com/frankhildebrandt/vzctl/issues/342">#342 · stack lock</Link>
        <Text>Git-Stände und Image-Digests machen einen Stack auf einem zweiten Mac reproduzierbar. Abweichungen werden vor Apply gemeldet.</Text>
      </Stack>
      <Stack gap={4}>
        <Link href="https://github.com/frankhildebrandt/vzctl/issues/343">#343 · stack fork</Link>
        <Text>Ein zweiter Stack für einen Feature-Branch erhält eine eigene Projekt-ID, freie Netzbereiche und Ports. Die Vorschau kopiert keine Secrets oder Platten und startet keine VM.</Text>
      </Stack>
      <Callout tone="info" title="Folgeprompt">
        Setze zuerst Issue #338 um. Beginne mit einer rein lesenden Vorschau für vzctl down --purge --dry-run.
        Nutze die bestehende Besitzprüfung und unterscheide Löschen, Behalten und ungeklärte Zuordnung.
        Gib Instanz-IDs und Pfade als JSON und lesbaren Text aus. Erweitere danach die App-Bestätigung
        und verweigere die Ausführung bei geänderten Eingaben. Teste mit künstlichen Bundles, auch bei
        Hostwechsel und wiederverwendeter VM-ID. Halte Vertrag, Tests und Canvas aktuell.
      </Callout>
    </Stack>
  );
}
