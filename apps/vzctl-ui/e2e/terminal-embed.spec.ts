import { execFileSync } from "node:child_process";
import { join } from "node:path";
import { expect, test } from "@playwright/test";

test("the native terminal keeps its accessible output across a theme change and disconnect", async ({ page }, testInfo) => {
  const bundle = testInfo.outputPath("embed");
  execFileSync(process.execPath, ["src/native-embeds/build.mjs", "--outDir", bundle]);
  await page.route(/^http:\/\/embed\.test\/terminal\.(html|js|css)$/, (route) =>
    route.fulfill({ path: join(bundle, new URL(route.request().url()).pathname.slice(1)) }));

  const context = { v: 1, tool: "terminal", windowID: "test", scopeID: "guest", sessionID: "console" };
  await page.addInitScript((context) => {
    Object.assign(window, {
      vzctlEmbed: context,
      vzctlLocale: "enUS",
      vzctlTheme: "light",
      webkit: { messageHandlers: { vzctlEmbed: { postMessage() {} } } },
    });
  }, context);
  const send = (type: string, payload: Record<string, unknown> = {}) => page.evaluate((message) => {
    const host = window as Window & { vzctlReceive(message: unknown): Promise<void> | void };
    return host.vzctlReceive(message);
  }, { ...context, type, payload });
  const output = (text: string) => send("terminal.output", { bytes: Array.from(Buffer.from(text)) });

  await page.goto("http://embed.test/terminal.html");
  const rows = page.getByRole("list");
  const screen = page.locator(".xterm-scrollable-element");
  const light = await screen.evaluate(el => getComputedStyle(el).backgroundColor);
  await output("before-theme");
  await expect(rows).toMatchAriaSnapshot(`
    - list:
      - listitem: before-theme
  `);

  await send("ui.theme", { theme: "crt" });
  await expect(page.locator("html")).toHaveAttribute("data-theme", "crt");
  await expect(screen).not.toHaveCSS("background-color", light);
  await output("\r\nafter-theme");
  const completedRows = `
    - list:
      - listitem: before-theme
      - listitem: after-theme
  `;
  await expect(rows).toMatchAriaSnapshot(completedRows);

  await send("terminal.closed");
  await expect(page.getByRole("status")).toHaveText("Disconnected");
  await expect(page.getByRole("button", { name: "Detach" })).toBeDisabled();
  await expect(rows).toMatchAriaSnapshot(completedRows);
});
