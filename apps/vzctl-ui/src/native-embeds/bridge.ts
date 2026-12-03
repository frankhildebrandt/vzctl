import { detectSystemLocale, localeToHtmlLang } from "@/lib/i18n/detect";
import type { LocaleId } from "@/lib/i18n/types";
import { applyTheme, isThemeId, type ThemeId } from "@/lib/settings";

export type Tool = "graph" | "terminal" | "topology";

interface Context {
  v: 1;
  tool: Tool;
  windowID: string;
  scopeID: string;
  sessionID: string;
}

interface HostPage extends Window {
  vzctlLocale?: LocaleId;
  vzctlTheme?: ThemeId;
  vzctlEmbed?: Readonly<Context>;
  vzctlReceive?: (message: unknown) => unknown;
  webkit?: { messageHandlers?: { vzctlEmbed?: { postMessage: (message: unknown) => void } } };
}

export function record(value: unknown): value is Record<string, unknown> {
  return value !== null && typeof value === "object" && !Array.isArray(value);
}

export function bind(
  tool: Tool,
  receive: (type: string, payload: Record<string, unknown>) => unknown,
  onLocale: (locale: LocaleId) => void,
  onTheme: (theme: ThemeId) => void,
) {
  const page = window as HostPage;
  function setLocale(locale: LocaleId) {
    document.documentElement.lang = localeToHtmlLang(locale);
    onLocale(locale);
  }
  const initial = page.vzctlLocale ?? detectSystemLocale();
  setLocale(initial);
  const context = page.vzctlEmbed;
  const handler = page.webkit?.messageHandlers?.vzctlEmbed;
  if (!context || context.v !== 1 || context.tool !== tool || !handler ||
      ![context.windowID, context.scopeID, context.sessionID].every((id) => typeof id === "string" && id.length > 0)) {
    throw new Error(initial === "deDE" ? "Die lokale Verbindung zum App-Fenster fehlt." : "Missing local connection to the app window.");
  }
  const { windowID, scopeID, sessionID } = context;
  let currentTheme: ThemeId | undefined;
  function setTheme(theme: ThemeId) {
    if (theme === currentTheme) return;
    currentTheme = theme;
    applyTheme(theme);
    onTheme(theme);
  }
  setTheme(isThemeId(page.vzctlTheme) ? page.vzctlTheme :
    (window.matchMedia("(prefers-color-scheme: dark)").matches ? "dark" : "light"));
  page.vzctlReceive = (message) => {
    if (!record(message) || message.v !== 1 || message.tool !== tool || message.windowID !== windowID ||
        message.scopeID !== scopeID || message.sessionID !== sessionID ||
        typeof message.type !== "string" || !record(message.payload)) return;
    if (message.type === "ui.locale") {
      const { locale } = message.payload;
      if (locale === "deDE" || locale === "enUS") setLocale(locale);
      return;
    }
    if (message.type === "ui.theme") {
      if (isThemeId(message.payload.theme)) setTheme(message.payload.theme);
      return;
    }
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
