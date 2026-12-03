// @vitest-environment happy-dom
import { expect, test, vi } from "vitest";
import { THEMES } from "@/lib/settings";
import { bind, type Tool } from "./bridge";

test.each<Tool>(["graph", "terminal", "topology"])("%s applies only its own resolved themes in place", (tool) => {
  const context = { v: 1, tool, windowID: "one", scopeID: "project", sessionID: "live" };
  const postMessage = vi.fn();
  const page = Object.assign(window, {
    vzctlEmbed: context, vzctlTheme: "hot-pink",
    vzctlReceive: undefined as ((packet: unknown) => void) | undefined,
    webkit: { messageHandlers: { vzctlEmbed: { postMessage } } },
  });
  const receive = vi.fn();
  const onTheme = vi.fn();
  const bridge = bind(tool, receive, vi.fn(), onTheme);
  const update = (theme: unknown, sessionID = context.sessionID) =>
    page.vzctlReceive?.({ ...context, sessionID, type: "ui.theme", payload: { theme } });
  expect(document.documentElement.dataset.theme).toBe("hot-pink");
  update("dark", "other");
  update("system");
  update("#f0f");
  update("hot-pink");
  expect(onTheme.mock.calls).toEqual([["hot-pink"]]);
  for (const theme of THEMES) {
    update(theme);
    expect(document.documentElement.dataset.theme).toBe(theme);
    expect(document.documentElement.style.colorScheme).toBe(["light", "business-gray"].includes(theme) ? "light" : "dark");
  }
  expect(postMessage).not.toHaveBeenCalled();
  expect(receive).not.toHaveBeenCalled();
  bridge.dispose();
});
