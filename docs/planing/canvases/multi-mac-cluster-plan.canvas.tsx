import {
  Callout, Card, CardBody, CardHeader, Grid, H1, H2, Pill, Row, Stack, Table, Text, TodoList,
} from "cursor/canvas";

/**
 * Feasibility + plan: several Macs form a loose vzctl cluster on one LAN and
 * share stack networks (L2 overlay), so VMs on different Macs see one network.
 */
export default function MultiMacClusterPlan() {
  return (
    <Stack gap={24} style={{ padding: 24, maxWidth: 1100 }}>
      <Stack gap={8}>
        <H1>Mehrere Macs · loser Cluster mit gemeinsamem Netz</H1>
        <Text tone="secondary">
          Macs im selben LAN werden gekoppelt. Ein Stack-Netz kann sich über alle gekoppelten Macs spannen. Für die
          VMs ist es ein Netz: gleiche CIDR, gleiche IPs, gleiche DNS-Namen, egal auf welchem Mac sie laufen.
        </Text>
        <Row gap={8}>
          <Pill tone="info">Stand 2026-12-25</Pill>
          <Pill tone="success">Machbar: Prototyp läuft auf einem Mac</Pill>
          <Pill tone="warning">Zweiter Mac und echte Gäste noch ungetestet</Pill>
          <Pill tone="success">Entschieden: Variante A</Pill>
          <Pill tone="info">S2 umgesetzt, Tunnel noch nicht</Pill>
        </Row>
      </Stack>

      <H2>Idee in zwei Ebenen</H2>
      <Grid columns={2} gap={16}>
        <Card>
          <CardHeader>Ebene 1 · Loser Cluster</CardHeader>
          <CardBody>
            <Text>
              Macs finden sich per Bonjour und werden einmalig per Code gekoppelt. Kein Leader, kein Quorum: jeder Mac
              bleibt Chef über seine VMs. Ausgetauscht werden nur Status, VM-Adressen und Dienste. Fällt ein Mac aus
              oder schläft, läuft der andere normal weiter.
            </Text>
          </CardBody>
        </Card>
        <Card>
          <CardHeader>Ebene 2 · Gemeinsames Netz</CardHeader>
          <CardBody>
            <Text>
              Neuer Prozess vz-mesh hängt sich als zusätzlicher Port an das vmnet, liest Ethernet-Frames und schickt sie
              verschlüsselt per UDP zum anderen Mac. Dort werden sie ins gleichnamige Netz geschrieben. Kein Root und
              kein neues Entitlement nötig.
            </Text>
          </CardBody>
        </Card>
      </Grid>

      <H2>Gemessen (Prototyp, MacBook Pro M1 Pro, macOS 27.2.1)</H2>
      <Text tone="secondary">
        Zwei vmnet-Netze auf einem Mac simulieren zwei Macs. TCP läuft Ende zu Ende durch den Tunnel über Loopback (Code: spikes/multi-mac-tunnel);
        beide Seiten teilen sich also eine CPU. Je 2 s (erste Zeile 4 s), 1 und 4 Streams, Spannen über 1–2 Läufe.
      </Text>
      <Table
        headers={["Variante", "TCP", "Aussage"]}
        rows={[
          ["AES-GCM, MTU 1500, jeder große Frame in 2 UDP-Paketen", "0,66 Gbit/s", "Naive Version"],
          ["AES-GCM, innere MTU 1400, 1 Frame = 1 UDP-Paket", "0,90–0,94 Gbit/s", "Kleinere MTU lohnt sich"],
          ["Zusätzlich UDP gebündelt (sendmsg_x/recvmsg_x)", "1,11–1,29 Gbit/s", "Reicht rechnerisch für Gigabit-LAN"],
          ["Gebündelt, ohne Krypto", "1,55–1,62 Gbit/s", "Obergrenze dieses einfachen Aufbaus"],
        ]}
      />
      <Table
        headers={["Prüfpunkt", "Ergebnis"]}
        rows={[
          ["Eigener Prozess hängt sich per net.serialize-Blob an ein bestehendes Netz", "Ja. vz-net muss den Datenpfad nicht tragen"],
          ["Fremde MAC hinter dem Tunnel-Port erreichbar (simulierter Gast und Mac)", "Ja, 1000/1000 Pings, ca. 0,05 ms im selben Netz"],
          ["Ping durch den ganzen Tunnel", "im Mittel 0,8–2,8 ms, Prototyp nicht auf Latenz optimiert"],
          ["Adress-Umschreibung für den Mac selbst (gemessen mit .0 und .1), inkl. Prüfsummen", "Ja, TCP stabil"],
          ["Paketverlust im Tunnel", "0 in allen ausgewerteten Läufen"],
          ["CPU", "gut 1 Kern je Seite bei Volllast; Großteil im Kernel-UDP, nicht in der Krypto"],
          ["AES-GCM vs. ChaCha20 bei 1514 Byte", "8,7 vs. 3,3 Gbit/s je Kern → AES-GCM"],
        ]}
      />
      <Callout tone="info">
        Erwartung (gerechnet, nicht gemessen): Gigabit-LAN ca. 0,89 Gbit/s nutzbar. Bei 2,5/10 GbE oder Thunderbolt
        bremst der Tunnel; dort helfen mehrere Threads. WLAN hängt vom Funk ab und bringt die meiste Latenz.
      </Callout>

      <H2>Knackpunkte und Lösung</H2>
      <Table
        headers={["Problem", "Lösung"]}
        rows={[
          ["Beide Macs haben im Netz .254 (Gateway/DNS) und .253 (Ingress)", "Bleibt lokal: ARP für .254/.253 geht nie durch den Tunnel. Jede VM nutzt Internet, DNS und Ingress ihres eigenen Macs"],
          ["Mac A will VM auf Mac B erreichen (Browser, Port-Forward, SSH)", "Antwort ginge sonst an Mac B. Daher bekommt jeder Mac eine eigene Adresse aus .3–.9 (heute frei), nach seiner Position in spec.hosts; vz-mesh schreibt .254 im Tunnel um. Grenze: 7 Macs je Stack"],
          ["DNS kennt nur lokale VMs", "Kein Austausch nötig: IPs sind statisch und stehen in derselben Config. Apply trägt die VMs der anderen Macs als feste Einträge ein"],
          ["Router .2 gibt es nur einmal", "Bleibt so: Router läuft auf einem Mac, alle seine Netze müssen dort existieren"],
          ["Schleifen und Broadcast-Sturm", "Vollvermaschung; aus dem Tunnel Empfangenes geht nie in einen anderen Tunnel. ARP wird aus der VM-Liste beantwortet"],
          ["MTU 1400 kommt nicht automatisch in den Gast (statisches Netz)", "Guest-Utils setzen sie; TCP-MSS am Tunnel begrenzen, damit Docker im Gast funktioniert; große Frames als Fallback teilen"],
          ["Doppelte IPs oder abweichende Config", "IPs sind statisch in der YAML; Peers vergleichen einen Hash der Netze und verweigern bei Abweichung"],
          ["vz-net-Absturz sperrt CIDRs bis zum Reboot", "Deshalb Tunnel in vz-mesh statt in vz-net"],
          ["Local-Network-Freigabe von macOS gilt für LaunchAgents", "Dialog einmal je Signatur. Ad hoc signiert kam er nach jeder Installation neu (beobachtet 2026-12-25); daher Zertifikat und AssociatedBundleIdentifiers nötig (Apple TN3179)"],
          ["Jeder Mac hat eigene CA und eigenes Dex", "Ingress bleibt lokal gültig. Login über Mac-Grenzen braucht einen festen OIDC-Mac je Stack (S6)"],
        ]}
      />

      <H2>Entscheidung: Variante A</H2>
      <Text>
        Jeder Mac wendet dieselbe Config an und verwaltet nur seine eigenen VMs. Kein Mac steuert einen anderen. Eine
        spätere Fernsteuerung (B) könnte auf derselben Kopplung aufsetzen.
      </Text>
      <Callout tone="info">
        {`# einmalig je Mac
vzctl cluster init --name macbook     # Name dieses Macs, unabhängig vom macOS-Hostnamen
vzctl cluster pair                    # beide Macs zeigen denselben Code, auf beiden bestätigen
vzctl cluster status

# hypernetwork.config.yaml, auf allen Macs gleich (z. B. über Git-Sources)
spec:
  hosts: [macbook, studio]            # Reihenfolge = Mac-Adresse .3, .4 ...; nur hinten anhängen
  networks:
    lan: { cidr: 10.90.0.0/24, mode: shared, span: cluster }   # Default: local
  vms:
    web: { host: macbook, ... }
    db:  { host: studio, ... }`}
      </Callout>
      <Table
        headers={["Regel (validate)", "Grund"]}
        rows={[
          ["Ohne spec.hosts ändert sich nichts", "Bestehende Stacks bleiben unberührt"],
          ["Mit spec.hosts braucht jede VM ein host aus der Liste", "Ohne Angabe würde jeder Mac die VM mit derselben IP anlegen"],
          ["Netz mit VMs von mehreren Macs braucht span: cluster", "Sonst sind die VMs still getrennt"],
          ["Router-VM: alle ihre Netze gibt es auf ihrem Mac", "Weiterleiten kann nur, wer in beiden Netzen hängt"],
          ["backend: docker bleibt span: local", "Die Docker-Bridge gehört genau einer VM; andere Macs erreichen sie über deren Route"],
          ["OIDC, Kubernetes und Service-Claims werden bei mehreren Macs vorerst abgelehnt", "Jeder Mac hätte eigene Schlüssel und Daten. Lösung für OIDC in S6"],
          ["span: cluster: mindestens /28, .3 bis .9 sind für die Macs reserviert", "Sonst kollidiert später eine VM mit einer Mac-Adresse"],
        ]}
      />

      <H2>Schutz vor Datenverlust</H2>
      <Callout tone="warning">
        Heute löscht apply jede VM samt Platte, die nicht mehr im Soll steht. Ohne Schutz würde ein geändertes host die
        Daten auf dem alten Mac vernichten. Diese Regeln kommen deshalb vor allem anderen (S2).
      </Callout>
      <Table
        headers={["Fall", "Verhalten"]}
        rows={[
          ["host einer VM wechselt von A nach B", "A stoppt die VM und behält das Bundle (neue Aktion retain). Löschen nur ausdrücklich mit vm delete. Beides ist breaking"],
          ["VM kommt zurück zu A", "Die behaltene Platte wird weiterverwendet. Passt sie nicht mehr zur Config, bricht apply ab"],
          ["Nur host oder span wird ergänzt", "Keine Änderung an VM oder Netz. Sonst würde schon das Umstellen auf mehrere Macs VMs neu anlegen"],
          ["B soll die VM neu anlegen", "Plan ist breaking: neue leere Platte. Auto-Apply wartet auf Bestätigung. Daten ziehen in v1 nicht mit um. B erkennt den Umzug nur, wenn es den Stack vorher schon einmal angewendet hat"],
          ["Dieser Mac hat keinen Cluster-Namen oder steht nicht in spec.hosts", "apply bricht vor jeder Änderung ab. Sonst gälten alle VMs als fremd"],
          ["Mac wird aus spec.hosts entfernt", "Auf diesem Mac ebenfalls Abbruch; abbauen dort mit down --purge"],
          ["down und down --purge", "Alle VMs, die laut letztem Apply hier laufen. Andere Macs und behaltene Platten bleiben unberührt"],
          ["Dieselbe IP läuft auf zwei Macs", "vz-mesh leitet für diese IP nichts weiter, beide Macs melden den Konflikt"],
          ["Configs unterscheiden sich", "Vergleich je Netz (CIDR, hosts, VM → IP/host). Bei Abweichung bleibt der Tunnel dieses Netzes zu, lokal läuft alles weiter"],
        ]}
      />

      <H2>Was jeder Apply-Schritt tut</H2>
      <Table
        headers={["Schritt", "Eigene VMs", "VMs auf anderen Macs"]}
        rows={[
          ["ensure_nets", "wie heute", "span: cluster-Netze immer anlegen; Netze ohne eigene VM und ohne span weglassen"],
          ["ensure_dns", "aus Attachments", "feste Einträge aus der Config über den vorhandenen Weg dns.records.ensure"],
          ["ensure_images, ensure_vms, ensure_attachments", "wie heute", "überspringen"],
          ["dependsOn", "Reihenfolge wie heute", "nicht warten, nur Hinweis. Sonst blockiert ein schlafender Mac"],
          ["ensure_guest_utils, ensure_ca_rollout, Docker, Container, Kubernetes, Claims", "wie heute", "überspringen"],
          ["apply_routes", "Router und Mitglieds-Routen eigener VMs", "überspringen; der Router-Mac setzt seine Policies selbst"],
          ["ensure_ingress, ensure_ports", "IP aus Attachments", "IP aus der Config; der Weg läuft über den Tunnel"],
          ["stack status", "wie heute", "eigene Gruppe je Mac; Mac offline ist neutral, nicht rot"],
        ]}
      />
      <Text tone="secondary">
        Umsetzung: eine gemeinsame Funktion teilt die VMs in eigene und fremde. Ingress, Ports, DNS und Attachments lesen
        heute die IP aus den lokalen Attachments; für fremde VMs kommt sie künftig aus der Config.
      </Text>

      <H2>vz-mesh</H2>
      <Table
        headers={["Teil", "Festlegung"]}
        rows={[
          ["Prozess", "Eigener LaunchAgent, nur aktiv nach der Kopplung. Start nach vz-net, Stop vor vz-net. Absturz trennt nur den Tunnel"],
          ["Anschluss", "Ein Port je span: cluster-Netz über net.serialize, wie ein VM-Helper"],
          ["Weiterleitung", "Je Netz: MAC → Peer. Aus dem Tunnel nie in einen anderen Tunnel. ARP für .254/.253 bleibt lokal"],
          ["Filter", "Aus dem Tunnel nur IPv4/ARP mit Absender-IPs, die laut Config zum Peer gehören. IPv6 bleibt in v1 lokal"],
          ["Verschlüsselung", "Fertiges Protokoll, keine eigene Krypto. Auswahl nach Messung in S1"],
          ["Kopplung", "Schlüssel im Schlüsselbund, Peer gepinnt. Beide Macs zeigen denselben Vergleichscode"],
          ["Peers finden", "Bonjour; feste Adresse als Alternative. Funktioniert nur im selben LAN"],
          ["Vertrag", "docs/specs/vz-mesh-v1.md, Socket mesh.sock (0600), JSON-RPC wie vz-net"],
        ]}
      />

      <H2>Slices</H2>
      <Table
        headers={["Slice", "Inhalt", "Fertig, wenn", "Braucht"]}
        rows={[
          ["S0 ✓", "Machbarkeit auf einem Mac", "Prototyp misst 0,9 bis 1,3 Gbit/s", "–"],
          ["S1", "Prototyp auf zwei echten Macs mit echten VMs. Go/No-Go", "Checkliste unten bestanden", "zweiten Mac"],
          ["S2 ✓", "Config und Schutzregeln: hosts, host, span, Aktion retain, Abbruch ohne Namen, vzctl cluster init", "Host-Wechsel in Tests ohne Datenverlust; Stacks ohne hosts liefern unveränderte Pläne", "–"],
          ["S3", "Kopplung: pair, status, leave; Schlüssel, Bonjour", "Unbekannter und entfernter Peer werden abgewiesen", "S1"],
          ["S4", "vz-mesh samt Spec, Installer, doctor", "VMs auf zwei Macs erreichen sich per IP; nach Sleep/Wake ohne Eingriff wieder", "S1, S3"],
          ["S5", "DNS, Ports, Ingress und Routen zu VMs auf anderen Macs", "Browser auf A öffnet Dienst auf B; Name löst auf beiden Macs gleich auf", "S2, S4"],
          ["S6", "Ein fester OIDC-Mac je Stack", "Login auf A gilt für App auf B", "S5"],
          ["S7", "App: Cluster-Seite, Ort der VM in Listen und Topologie", "Peer offline erscheint neutral", "S3, S5"],
        ]}
      />
      <Text tone="secondary">S2 braucht keinen zweiten Mac und kann parallel zu S1 laufen.</Text>

      <H2>S1 · Checkliste für zwei Macs</H2>
      <TodoList
        items={[
          { label: "Zwei echte VMs, eine je Mac, im selben Netz: Ping, TCP, DNS-Name, SSH in beide Richtungen", done: false },
          { label: "Kabel-LAN (Gigabit): mindestens 0,8 Gbit/s, Ping höchstens 2 ms über dem Ping zwischen den Macs", done: false },
          { label: "WLAN: messen und dokumentieren, kein fester Grenzwert", done: false },
          { label: "Browser auf Mac A öffnet Webseite in VM auf Mac B (Adress-Umschreibung)", done: false },
          { label: "Sleep/Wake, WLAN aus/an, Mac wechselt das Netz: Tunnel kommt in höchstens 10 s zurück", done: false },
          { label: "1 Stunde Dauerlast ohne Abbruch; vz-net und lokale VMs laufen ungestört", done: false },
          { label: "MTU: großer Download aus einem Docker-Container über den Tunnel", done: false },
          { label: "Dialog Lokales Netzwerk mit Zertifikat: Freigabe übersteht eine zweite Installation", done: false },
          { label: "Protokolle vergleichen: Durchsatz, CPU und Wiederaufbau. Danach Entscheidung", done: false },
        ]}
      />

      <H2>Risiken und Grenzen</H2>
      <Table
        headers={["Thema", "Einordnung"]}
        rows={[
          ["Mac schläft oder verlässt das LAN", "Seine VMs sind weg; der Rest läuft weiter. Keine Live-Migration, kein Failover"],
          ["Dauerhaft offener UDP-Port im LAN", "Nur aktiv, wenn gekoppelt; unbekannte Peers werden verworfen. Fertiges Protokoll (DTLS/QUIC oder WireGuard) statt eigener Krypto, in S1 gegenmessen"],
          ["sendmsg_x ist keine öffentliche Apple-API", "Nur als Beschleuniger; ohne sie 0,90–0,94 Gbit/s"],
          ["Gäste-WLAN mit Client-Isolation", "Macs sehen sich nicht; Status muss das klar melden"],
          ["Datenbank auf Mac A, App auf Mac B", "Mehr Latenz als lokal; viele kleine Queries merken das"],
        ]}
      />
    </Stack>
  );
}
