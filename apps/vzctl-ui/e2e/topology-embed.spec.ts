import { execFileSync } from "node:child_process";
import { readFileSync } from "node:fs";
import { join } from "node:path";
import { expect, test } from "@playwright/test";
import { parse } from "yaml";

test("edits the German native topology bundle by keyboard and writes the selected VM to YAML", async ({ page }, testInfo) => {
  const bundle = testInfo.outputPath("embed");
  execFileSync(process.execPath, ["src/native-embeds/build.mjs", "--outDir", bundle]);
  await page.route(/^http:\/\/embed\.test\/topology\.(html|js|css)$/, (route) =>
    route.fulfill({ path: join(bundle, new URL(route.request().url()).pathname.slice(1)) }));
  const yaml = readFileSync("../../examples/edge-dmz/hypernetwork.config.yaml", "utf8");
  let saved = "";
  await page.exposeFunction("captureConfig", (text: string) => { saved = text; });
  await page.addInitScript((yaml) => {
    const host = window as any;
    host.vzctlLocale = "deDE";
    host.vzctlEmbed = { v: 1, tool: "topology", windowID: "test", scopeID: "edge-dmz", sessionID: "test" };
    host.webkit = { messageHandlers: { vzctlEmbed: { postMessage({ type, payload }: { type: string; payload: any }) {
      if (!payload.id) return;
      if (type === "topology.writeConfig") void host.captureConfig(payload.text);
      host.vzctlReceive({ ...host.vzctlEmbed, type: "topology.reply", payload: {
        id: payload.id, ...(type === "topology.load" ? { yaml, layout: null } : { valid: true }),
      } });
    } } } };
  }, yaml);
  await page.setViewportSize({ width: 800, height: 520 });
  await page.goto("http://embed.test/topology.html");
  const hasChanges = () => page.evaluate(() => {
    const host = window as any;
    return host.vzctlReceive({ ...host.vzctlEmbed, type: "topology.hasChanges", payload: {} });
  });
  const picker = page.getByRole("combobox", { name: "Element", exact: true });
  await expect(picker.locator("option:checked")).toHaveText("Element auswählen");
  await expect(picker.locator('optgroup[label="Netze"] option')).toHaveCount(3);
  for (let i = 0; i < 24 && !await picker.evaluate(el => el === document.activeElement); i++) {
    await page.keyboard.press("Tab");
  }
  await expect(picker).toBeFocused();
  await page.keyboard.press("ArrowDown");
  await page.keyboard.press("ArrowDown");
  await expect(picker).toHaveValue("vm:host");
  expect(await hasChanges()).toBe(false);
  const fields = page.locator(".topology-inspector-fields");
  await fields.evaluate(el => { el.scrollTop = el.scrollHeight; });
  expect(await fields.evaluate(el => el.scrollTop)).toBeGreaterThan(0);
  await expect(picker).toBeInViewport();
  await page.keyboard.press("Enter");
  const name = page.getByRole("textbox", { name: "Name", exact: true });
  await expect(name).toBeFocused();
  await page.keyboard.type("arbeitsplatz");
  expect(await hasChanges()).toBe(true);
  await page.keyboard.press("Enter");
  await expect(picker).toHaveValue("vm:arbeitsplatz");
  await page.getByRole("button", { name: "Speichern*", exact: true }).click();
  await expect.poll(() => !!saved).toBe(true);
  await expect.poll(hasChanges).toBe(false);
  const original = parse(yaml).spec.vms;
  const { host, ...otherVMs } = original;
  expect(parse(saved).spec.vms).toEqual({ ...otherVMs, arbeitsplatz: host });
});
