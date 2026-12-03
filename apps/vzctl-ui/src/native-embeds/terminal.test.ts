// @vitest-environment happy-dom
import { expect, test, vi } from "vitest";
import { readFileSync } from "node:fs";
import { join } from "node:path";

const xterm = vi.hoisted(() => ({
  text: (_data: string) => {},
  binary: (_data: string) => {},
  options: {} as { theme?: { foreground: string; background: string; cursor: string } },
}));
vi.mock("@xterm/xterm", () => ({
  Terminal: class {
    options = xterm.options;
    open() {}
    focus() {}
    loadAddon() {}
    onResize() {}
    onData(callback: (data: string) => void) { xterm.text = callback; }
    onBinary(callback: (data: string) => void) { xterm.binary = callback; }
  },
}));
vi.mock("@xterm/addon-fit", () => ({ FitAddon: class { proposeDimensions() {} } }));

test("xterm forwards UTF-8 paste and binary data in order before detaching", async () => {
  document.body.innerHTML = '<main id="terminal"></main><button id="detach"></button><output id="status"></output>';
  const style = document.createElement("style");
  style.textContent = readFileSync(join(import.meta.dirname, "theme.css"), "utf8");
  document.head.append(style);
  const context = { v: 1, tool: "terminal", windowID: "one", scopeID: "vm", sessionID: "tty" };
  const packets: { type: string; payload: { bytes?: number[] } }[] = [];
  Object.assign(window, {
    vzctlEmbed: context,
    vzctlLocale: "deDE",
    vzctlTheme: "dark",
    webkit: { messageHandlers: { vzctlEmbed: { postMessage: (packet: typeof packets[number]) => packets.push(packet) } } },
  });
  await import("./terminal");
  const detach = document.getElementById("detach")!;
  const receive = (window as Window & { vzctlReceive?: (m: unknown) => void }).vzctlReceive!;
  expect(xterm.options.theme).toMatchObject({ background: "#191b26", foreground: "#f0f0f6", cursor: "#bda2ff" });
  expect(detach.textContent).toBe("Trennen");
  receive({ ...context, sessionID: "other", type: "ui.locale", payload: { locale: "enUS" } });
  expect(detach.textContent).toBe("Trennen");
  receive({ ...context, type: "ui.locale", payload: { locale: "enUS" } });
  expect(detach.textContent).toBe("Detach");
  expect(document.documentElement.lang).toBe("en");
  const paste = "a".repeat(4095) + "€";
  xterm.text(paste + "\x10");
  for (const [theme, background, foreground, cursor] of [
    ["light", "#f3f3f8", "#262836", "#6040b2"],
    ["crt", "#191b26", "#f0f0f6", "#86df99"],
    ["hot-pink", "#191b26", "#f0f0f6", "#ff96c2"],
    ["business-gray", "#f3f3f8", "#262836", "#435369"],
  ]) {
    receive({ ...context, type: "ui.theme", payload: { theme } });
    expect(xterm.options.theme).toMatchObject({ background, foreground, cursor });
  }
  xterm.binary("\xff\x00\x11");
  xterm.text("z\x10");
  xterm.text("\x11ignored");
  xterm.binary("ignored");
  const writes = packets.filter((p) => p.type === "terminal.input").map((p) => p.payload.bytes!);
  expect(writes.every((bytes) => bytes.length <= 4096)).toBe(true);
  expect(writes.flat()).toEqual([...new TextEncoder().encode(paste), 0x10, 0xff, 0, 0x11, 0x7a]);
  expect(packets.at(-1)?.type).toBe("terminal.close");
  expect(packets.filter((p) => p.type === "terminal.close")).toHaveLength(1);
});
