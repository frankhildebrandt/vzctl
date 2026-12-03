import { FitAddon } from "@xterm/addon-fit";
import { Terminal } from "@xterm/xterm";
import "@xterm/xterm/css/xterm.css";
import { bind } from "./bridge";
import "./terminal.css";

const container = document.getElementById("terminal")!;
const detach = document.getElementById("detach") as HTMLButtonElement;
const status = document.getElementById("status")!;
const terminal = new Terminal({
  fontFamily: 'Menlo, monospace', fontSize: 13, screenReaderMode: true,
  minimumContrastRatio: 4.5,
});
const fit = new FitAddon();
terminal.loadAddon(fit);
terminal.open(container);
const limit = 4096;
let closing = false;
let closed = false;
let disconnected = "";
let pendingControlP = false;
let lastSize = "";

function integer(value: unknown, min: number, max: number): value is number {
  return typeof value === "number" && Number.isInteger(value) && value >= min && value <= max;
}
const bridge = bind("terminal", (type, payload) => {
  if (closed) return;
  switch (type) {
    case "terminal.output": {
      const { bytes } = payload;
      if (Array.isArray(bytes) && bytes.length <= limit && bytes.every((byte) => integer(byte, 0, 255))) {
        return new Promise<void>((done) => terminal.write(Uint8Array.from(bytes), done));
      }
      break;
    }
    case "terminal.size":
      if (!closing && integer(payload.cols, 2, 1000) && integer(payload.rows, 1, 500)) {
        terminal.resize(payload.cols, payload.rows);
      }
      break;
    case "terminal.closed":
      closed = true;
      terminal.options.disableStdin = true;
      observer.disconnect();
      detach.disabled = true;
      status.textContent = disconnected;
      break;
  }
}, (locale) => {
  const de = locale === "deDE";
  disconnected = de ? "Getrennt" : "Disconnected";
  detach.textContent = de ? "Trennen" : "Detach";
  detach.title = de ? "Sitzung trennen (Ctrl-P Ctrl-Q)" : "Detach session (Ctrl-P Ctrl-Q)";
  if (closed) status.textContent = disconnected;
}, () => {
  // xterm paints its own cells and needs concrete colors after the stylesheet changes.
  const style = getComputedStyle(document.documentElement);
  const background = style.getPropertyValue("--bg").trim();
  const foreground = style.getPropertyValue("--ink").trim();
  const accent = style.getPropertyValue("--accent").trim();
  terminal.options.theme = {
    background, foreground, cursor: accent, cursorAccent: background,
    selectionBackground: accent, selectionForeground: style.getPropertyValue("--button-fg").trim(),
  };
});

function closeSession() {
  if (closed || closing) return;
  closing = true;
  terminal.options.disableStdin = true;
  detach.disabled = true;
  bridge.send("terminal.close");
}
function sendBytes(bytes: Uint8Array) {
  for (let offset = 0; offset < bytes.length; offset += limit) {
    bridge.send("terminal.input", { bytes: Array.from(bytes.subarray(offset, offset + limit)) });
  }
}
terminal.onData((text) => {
  if (closed || closing) return;
  const output: number[] = [];
  for (const byte of new TextEncoder().encode(text)) {
    if (pendingControlP) {
      pendingControlP = false;
      if (byte === 0x11) {
        sendBytes(Uint8Array.from(output));
        closeSession();
        return;
      }
      output.push(0x10);
    }
    if (byte === 0x10) pendingControlP = true;
    else output.push(byte);
  }
  sendBytes(Uint8Array.from(output));
});
terminal.onBinary((raw) => {
  if (closed || closing) return;
  if (pendingControlP) {
    sendBytes(Uint8Array.of(0x10));
    pendingControlP = false;
  }
  sendBytes(Uint8Array.from(raw, (byte) => byte.charCodeAt(0)));
});
detach.addEventListener("click", closeSession);

function reportSize() {
  const { cols, rows } = terminal;
  const key = cols + "x" + rows;
  if (closed || closing || lastSize === key) return;
  lastSize = key;
  bridge.send("terminal.resize", { cols, rows });
}
function fitToHost() {
  const size = fit.proposeDimensions();
  if (!size || !container.clientWidth || !container.clientHeight || closed || closing) return;
  terminal.resize(Math.min(size.cols, 1000), Math.min(size.rows, 500));
  reportSize();
}
terminal.onResize(reportSize);
const observer = new ResizeObserver(fitToHost);
observer.observe(container);
window.addEventListener("pagehide", () => {
  observer.disconnect();
  bridge.dispose();
  terminal.dispose();
}, { once: true });
bridge.send("ready");
fitToHost();
terminal.focus();
