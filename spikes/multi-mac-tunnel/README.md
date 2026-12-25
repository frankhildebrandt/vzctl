# Spike: Tunnel zwischen zwei Macs

Wegwerf-Prototyp zum Plan [Mehrere Macs](../../docs/planing/canvases/multi-mac-cluster-plan.canvas.tsx).
Er zeigt, dass ein eigener Prozess sich als zusätzlicher Port an ein vmnet hängen
und Frames per UDP in ein zweites vmnet tragen kann. **Nicht produktiv verwenden:**
Der Schlüssel steht fest im Code, und beide Enden laufen auf demselben Mac über
Loopback.

```sh
spikes/multi-mac-tunnel/run.sh                  # AES-GCM, MTU 1400
BATCH=1 spikes/multi-mac-tunnel/run.sh          # UDP gebündelt (private API sendmsg_x)
spikes/multi-mac-tunnel/run.sh none 1440 0 1400 # ohne Krypto
```

Das Skript baut, signiert ad hoc, belegt kurz `10.231.80.0/24` und
`10.231.81.0/24`, misst Ping und TCP und gibt die Netze wieder frei. Root ist
nicht nötig. Der erste Ping geht verloren, bis der Tunnel die MAC-Adresse des
Mac gelernt hat. Die Messwerte vom 25.12.2026 stehen im Plan.

Für den Test mit zwei Macs (S1) fehlen noch: Peer-Adresse statt `127.0.0.1`,
Weiterleitung echter Gast-Frames nach MAC-Adresse und ein ausgetauschter
Schlüssel.
