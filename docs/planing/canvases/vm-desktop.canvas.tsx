import {
  Callout, Card, CardBody, CardHeader, Code, H1, H2, Link, Pill, Row, Stack,
  Text, useCanvasState,
} from "cursor/canvas";

const paths = {
  linux: {
    label: "Linux im Mac-Fenster",
    title: "Debian 13 mit Xfce ist einsatzbereit",
    experience: "Öffne in der App „Alle VMs“, wähle linux-desktop/desk und klicke auf „Bildschirm öffnen“. Schließt du das Fenster, läuft deine Sitzung weiter.",
    guest: "Cloud-init installiert Xorg, LightDM, Xfce, Terminal und Mousepad. Der Testbenutzer desktop wird automatisch angemeldet. Sein Passwort ist gesperrt und er hat keine sudo-Rechte. Die Arbeitsfläche folgt der Fenstergröße.",
    host: "graphics: true aktiviert Virtio-Grafik und USB-Eingabe beim Start. Der Helper zeigt die VM in einem VZVirtualMachineView. Die serielle Konsole bleibt verfügbar. Ein Wechsel der Grafikoption lässt die Festplatte und die laufende Sitzung unangetastet.",
    test: "Maus und Tastatur im Terminal, Dateimanager, Fenstergröße und erneutes Öffnen mit erhaltener Sitzung geprüft. Nach einem Start ohne Grafik und einem weiteren mit Grafik blieb die Linux-Identität erhalten. Der Test lief isoliert mit Apple NAT.",
    source: "Apples Beispiel für grafisches Linux",
    url: "https://developer.apple.com/documentation/virtualization/running-gui-linux-in-a-virtual-machine-on-a-mac",
  },
  rdp: {
    label: "Ausblick · Linux per RDP",
    title: "Eine eigene Desktop-Sitzung nach dem Booten",
    experience: "Ein RDP-Client am Mac öffnet einen Linux-Desktop, sobald der Gast erreichbar ist. Bootmeldungen und die lokale Bildschirmsitzung siehst du darüber nicht.",
    guest: "Xfce, xrdp und xorgxrdp über cloudInit einrichten. Einen separaten Login verwenden und den Zugang auf den vorgesehenen Verbindungsweg beschränken.",
    host: "Für einen ersten Test reicht die bestehende VM ohne virtuelle Grafikkarte. Den Zugriff etwa über einen lokalen SSH-Tunnel zum Gast führen.",
    test: "Anmelden, eine Anwendung öffnen, die Verbindung trennen und dieselbe Sitzung wieder aufnehmen. Prüfen, dass der RDP-Dienst für andere VMs gesperrt bleibt.",
    source: "xrdp für Linux und macOS-Clients",
    url: "https://www.xrdp.org/",
  },
  windows: {
    label: "Zurückgestellt · Windows 11 ARM",
    title: "Windows bleibt vorerst offen",
    experience: "Ein inoffizieller Tart-Fork zeigt einen Windows-Desktop auf Apple Silicon. Apple dokumentiert für unser Framework Linux und macOS.",
    guest: "Der Versuch braucht eine eigene Windows-Installation, einen UEFI-Grafiktreiber und ARM64-Treiber für Virtio. Unser Linux-Setup mit cloud-init und Guest-Agent lässt sich nicht direkt übernehmen.",
    host: "Der Fork nutzt eine private Apple-Schnittstelle. Ein macOS-Update kann den Start verhindern. Für eine dauerhaft nutzbare Integration würde ich eine separate Windows-Lösung prüfen.",
    test: "Vor einer Integration erst Start, Neustart, Eingabe, Netzwerk und dauerhafte Speicherung mit einem eigenen Windows-Image prüfen.",
    source: "Erfahrungsbericht zum Windows-Prototyp",
    url: "https://mustafaakin.dev/blog/windows-on-tart/",
  },
};

type Path = keyof typeof paths;

export default function VMDesktop() {
  const [selected, select] = useCanvasState<Path>("vm-desktop-linux-v1", "linux");
  const path = paths[selected];

  return (
    <Stack gap={20} style={{ maxWidth: 840, margin: "0 auto", padding: 20 }}>
      <Stack gap={8}>
        <Text tone="secondary" size="small">vzctl · Umsetzung · 16. Dezember 2026</Text>
        <H1>Linux im eigenen Mac-Fenster</H1>
        <Text>
          Der Linux-Desktop läuft direkt mit Apples Virtualization.framework.
          Auch der Download über <Code>debian-13-raw</Code> kommt ohne QEMU aus.
        </Text>
      </Stack>
      <Callout tone="info" title="Start mit dem aktuellen Build aus dem Repository">
        <Stack gap={6}>
          <Code>vzctl validate -C examples/linux-desktop</Code>
          <Code>vzctl up -C examples/linux-desktop</Code>
          <Code>vzctl vm display linux-desktop/desk</Code>
          <Text>Die Ersteinrichtung braucht Internet. Zum Herunterfahren verwende <Code>vzctl down -C examples/linux-desktop</Code>.</Text>
        </Stack>
      </Callout>
      <Stack gap={12}>
        <Row wrap gap={8}>
          {(Object.keys(paths) as Path[]).map((id) => (
            <Pill key={id} active={selected === id} onClick={() => select(id)}>
              {paths[id].label}
            </Pill>
          ))}
        </Row>
        <H2>{path.title}</H2>
        <Text>{path.experience}</Text>
        <Card>
          <CardHeader>{selected === "linux" ? "So funktioniert es" : "Voraussetzungen"}</CardHeader>
          <CardBody>
            <Stack gap={12}>
              <Text><Text weight="semibold">Im Gast · </Text>{path.guest}</Text>
              <Text><Text weight="semibold">Auf dem Mac · </Text>{path.host}</Text>
            </Stack>
          </CardBody>
        </Card>
        <Text><Text weight="semibold">{selected === "linux" ? "Am Mac getestet · " : "Möglicher Test · "}</Text>{path.test}</Text>
        <Row gap={14} wrap>
          <Link href={path.url}>{path.source}</Link>
          <Link href="https://developer.apple.com/documentation/virtualization">Apple Virtualization</Link>
        </Row>
      </Stack>
    </Stack>
  );
}
