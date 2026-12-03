export type Tool = "graph" | "terminal" | "topology";

interface Context {
  v: 1;
  tool: Tool;
  windowID: string;
  scopeID: string;
  sessionID: string;
}

interface HostPage extends Window {
  vzctlEmbed?: Readonly<Context>;
  vzctlReceive?: (message: unknown) => unknown;
  webkit?: { messageHandlers?: { vzctlEmbed?: { postMessage: (message: unknown) => void } } };
}

export function record(value: unknown): value is Record<string, unknown> {
  return value !== null && typeof value === "object" && !Array.isArray(value);
}

export function bind(tool: Tool, receive: (type: string, payload: Record<string, unknown>) => unknown) {
  const page = window as HostPage;
  const context = page.vzctlEmbed;
  const handler = page.webkit?.messageHandlers?.vzctlEmbed;
  if (!context || context.v !== 1 || context.tool !== tool || !handler ||
      ![context.windowID, context.scopeID, context.sessionID].every((id) => typeof id === "string" && id.length > 0)) {
    throw new Error("Die lokale Verbindung zum App-Fenster fehlt.");
  }
  const { windowID, scopeID, sessionID } = context;
  page.vzctlReceive = (message) => {
    if (!record(message) || message.v !== 1 || message.tool !== tool || message.windowID !== windowID ||
        message.scopeID !== scopeID || message.sessionID !== sessionID ||
        typeof message.type !== "string" || !record(message.payload)) return;
    return receive(message.type, message.payload);
  };
  return {
    scopeID,
    send(type: string, payload: Record<string, unknown> = {}) {
      handler.postMessage({ v: 1, tool, windowID, scopeID, sessionID, type, payload });
    },
    dispose() { delete page.vzctlReceive; },
  };
}
