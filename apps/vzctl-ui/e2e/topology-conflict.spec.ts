import { execFileSync } from "node:child_process";
import { readFileSync, unlinkSync } from "node:fs";
import { request } from "node:http";
import { join, resolve } from "node:path";
import { expect, test, type Page } from "@playwright/test";

type Args = { method: string; path: string; headers: Array<[string, string]>; body: string | null };
type Reply = { status: number; body: string; etag?: string };

// Replaces only the Tauri invoke transport. File reads and conditional writes go
// through the real supervisor serving the lab's disposable edge-dmz copy.
function relay(socketPath: string, args: Args): Promise<Reply> {
  return new Promise((resolve, reject) => {
    const headers = Object.fromEntries(args.headers);
    if (args.body != null) headers["Content-Length"] = String(Buffer.byteLength(args.body));
    const req = request({ socketPath, path: args.path, method: args.method, headers }, res => {
      const chunks: Buffer[] = [];
      res.on("data", chunk => chunks.push(chunk));
      res.on("error", reject);
      res.on("end", () => resolve({
        status: res.statusCode!, body: Buffer.concat(chunks).toString(), etag: res.headers.etag,
      }));
    });
    req.on("error", reject);
    req.end(args.body);
  });
}

test("two editor windows race from the loaded files and retry lost acknowledgments", async ({ context }) => {
  test.skip(!process.env.VZCTL_LAB_SUPERVISOR_BIN, "Requires the isolated macOS supervisor lab");
  test.setTimeout(60_000);
  const lifecycle = resolve("../../scripts/native-app-lab/lab.sh");
  const lab = execFileSync(lifecycle, ["create"], { encoding: "utf8" }).trim();
  const project = join(lab, "project/edge-dmz");
  const layout = join(project, ".vzctl/diagram.json");
  try {
    unlinkSync(layout);
    execFileSync(lifecycle, ["start", lab], {
      env: { ...process.env, VZCTL_LAB_CLI_BIN: "/usr/bin/false" },
    });
    let configStarts = 0;
    let release!: () => void;
    const bothSaving = new Promise<void>(resolve => { release = resolve; });
    let winner: Page | undefined;
    let loser: Page | undefined;
    let dropLayoutAck = true;
    const deliveries: Array<{ path: string; status: number; text: string | null }> = [];
    await context.exposeBinding("labInvoke", async ({ page }, command: string, payload: { args: Args }) => {
      if (command !== "api_request") return null;
      const args = payload.args;
      const config = args.method === "PUT" && args.path.includes("/config/if-current?");
      if (config && ++configStarts <= 2) {
        if (configStarts === 2) release();
        await bothSaving;
      }
      const reply = await relay(join(lab, "state/api.sock"), args);
      if (args.method === "PUT") deliveries.push({ path: args.path, status: reply.status, text: args.body });
      if (config && reply.status === 409) loser = page;
      if (config && reply.status === 200 && !winner) {
        winner = page;
        throw new Error("Lost YAML acknowledgment");
      }
      if (args.method === "PUT" && args.path.includes("/diagram/if-current?") && reply.status === 200 && dropLayoutAck) {
        dropLayoutAck = false;
        throw new Error("Lost layout acknowledgment");
      }
      return reply;
    });
    await context.addInitScript(() => {
      const w = window as unknown as { labInvoke: unknown; __TAURI_INTERNALS__: unknown };
      w.__TAURI_INTERNALS__ = { invoke: w.labInvoke };
      localStorage.setItem("vzctl.ui.settings.v1", JSON.stringify({ locale: "enUS" }));
    });
    const pages = await Promise.all([context.newPage(), context.newPage()]);
    await Promise.all(pages.map(page => page.goto("/env?path=" + encodeURIComponent(project) + "&tab=topology")));
    await Promise.all(pages.map((page, i) => page.locator(".topology-palette-item", { hasText: i ? "Compute" : "Network" }).click()));
    const save = (page: Page) => page.getByRole("button", { name: "Save*", exact: true }).click();
    await Promise.all(pages.map(save));
    await expect.poll(() => !!winner && !!loser).toBe(true);
    await expect(loser!.getByText(/Could not save hypernetwork.config.yaml.*changed since you opened it/)).toBeVisible();
    await expect(winner!.getByText(/Could not save hypernetwork.config.yaml.*Lost YAML acknowledgment/)).toBeVisible();
    const configWrites = deliveries.slice();
    expect(configWrites.map(d => d.status).sort()).toEqual([200, 409]);
    expect(configWrites[0].path).toBe(configWrites[1].path);
    const saved = readFileSync(join(project, "hypernetwork.config.yaml"), "utf8");
    expect(saved).toBe(configWrites.find(d => d.status === 200)!.text);
    await save(winner!);
    await expect(winner!.getByText(/YAML saved.*Lost layout acknowledgment/)).toBeVisible();
    expect(deliveries[2].path).toBe(configWrites[0].path);
    expect(deliveries[3].path).toContain("/diagram/if-current?revision=missing");
    expect(readFileSync(layout, "utf8")).toBe(deliveries[3].text);
    await save(winner!);
    await expect(winner!.getByRole("button", { name: "Save", exact: true })).toBeEnabled();
    expect(deliveries[5]).toEqual(deliveries[3]);
    await save(loser!);
    await expect.poll(() => deliveries.at(-1)?.status).toBe(409);
    expect(readFileSync(join(project, "hypernetwork.config.yaml"), "utf8")).toBe(saved);
  } finally {
    execFileSync(lifecycle, ["destroy", lab]);
  }
});
