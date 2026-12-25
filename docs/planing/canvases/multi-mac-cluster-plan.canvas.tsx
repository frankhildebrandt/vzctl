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
          <Pill>Nichts implementiert</Pill>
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
        Zwei vmnet-Netze auf einem Mac simulieren zwei Macs. TCP läuft Ende zu Ende durch den Tunnel über Loopback;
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
          ["Ping durch den ganzen Tunnel", "im Mittel 0,8–2,2 ms, Prototyp nicht auf Latenz optimiert"],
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
          ["Mac A will VM auf Mac B erreichen (Browser, Port-Forward, SSH)", "Antwort ginge sonst an Mac B. Daher bekommt jeder Mac eine eigene Adresse aus .3–.9 (heute frei); vz-mesh schreibt .254 im Tunnel um. Grenze: 7 Macs je Netz"],
          ["DNS kennt nur lokale VMs", "Peers tauschen ihre Einträge aus; vz-edge löst alle auf"],
          ["Router .2 gibt es nur einmal", "Bleibt so: Router läuft auf einem Mac, alle seine Netze müssen dort existieren"],
          ["Schleifen und Broadcast-Sturm", "Vollvermaschung; aus dem Tunnel Empfangenes geht nie in einen anderen Tunnel. ARP wird aus der VM-Liste beantwortet"],
          ["MTU 1400 kommt nicht automatisch in den Gast (statisches Netz)", "Guest-Utils setzen sie; TCP-MSS am Tunnel begrenzen, damit Docker im Gast funktioniert; große Frames als Fallback teilen"],
          ["Doppelte IPs oder abweichende Config", "IPs sind statisch in der YAML; Peers vergleichen einen Hash der Netze und verweigern bei Abweichung"],
          ["vz-net-Absturz sperrt CIDRs bis zum Reboot", "Deshalb Tunnel in vz-mesh statt in vz-net"],
          ["Local-Network-Freigabe von macOS gilt für LaunchAgents", "Einmaliger Dialog; stabile Developer-ID-Signatur und AssociatedBundleIdentifiers nötig (Apple TN3179)"],
          ["Jeder Mac hat eigene CA und eigenes Dex", "Ingress bleibt lokal gültig. Login über Mac-Grenzen braucht einen festen OIDC-Mac je Stack (später)"],
        ]}
      />

      <H2>Config-Skizze</H2>
      <Callout tone="info">
        {`# einmalig je Mac:
#   vzctl cluster pair        (zeigt Code / nimmt Code an)
#   vzctl cluster status
spec:
  networks:
    lan: { cidr: 10.90.0.0/24, span: cluster }   # Default: local
  vms:
    web: { host: macbook }
    db:  { host: studio }                        # ohne host: wie heute, lokal`}
      </Callout>

      <H2>Offene Entscheidung</H2>
      <Table
        headers={["Wie wird angewendet?", "Vorteil", "Nachteil"]}
        rows={[
          ["A · Jeder Mac wendet dieselbe Config an und startet nur seine VMs (Empfehlung)", "Klein, passt zu Git-Sources mit Auto-Apply, keine Fernsteuerung nötig", "Config muss auf beiden Macs liegen"],
          ["B · Ein Mac steuert die anderen fern", "Ein vzctl apply für alles", "Fernzugriff auf Host-Pfade, Secrets und Löschen: deutlich mehr Sicherheitsarbeit"],
        ]}
      />
      <Text>A schließt B nicht aus: B kann später auf derselben Kopplung aufsetzen.</Text>

      <H2>Slices (Vorschlag)</H2>
      <TodoList
        items={[
          { label: "S0 Machbarkeit auf einem Mac: Port, Tunnel, Adress-Umschreibung, Durchsatz", done: true },
          { label: "S1 Abnahme mit zwei echten Macs und echten Gästen (LAN + WLAN, Sleep/Wake, Local-Network-Dialog) – Go/No-Go", done: false },
          { label: "S2 Loser Cluster: vzctl cluster pair|status|leave, gepinnte Schlüssel, Bonjour, Status in der App", done: false },
          { label: "S3 vz-mesh: Tunnel, MAC-/ARP-Tabelle, MTU, Verschlüsselung, Spec vz-mesh-v1", done: false },
          { label: "S4 Config: networks.*.span und vms.*.host, validate, plan/apply nur für eigene VMs", done: false },
          { label: "S5 Gemeinsames DNS, Port-Forwards und Ingress zu VMs auf anderen Macs", done: false },
          { label: "S6 App: Cluster-Seite, VM-Ort in Topology, Peer offline als neutraler Zustand", done: false },
          { label: "S7 Optional: fester OIDC-Mac, Fernsteuerung (B)", done: false },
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
