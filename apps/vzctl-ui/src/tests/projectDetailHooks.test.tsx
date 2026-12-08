// @vitest-environment happy-dom
import { act } from "react";
import { createRoot, type Root } from "react-dom/client";
import { QueryClient, QueryClientProvider } from "@tanstack/react-query";
import { afterEach, beforeEach, describe, expect, it, vi } from "vitest";
import { api } from "@/lib/api";
import { rememberProject } from "@/lib/projects";
import { useStackConfirm } from "@/components/project-detail/useStackConfirm";
import {
  useStackOperations,
  type StackOperations,
} from "@/components/project-detail/useStackOperations";
import { useSettingsStore } from "@/store/settingsStore";

const mocks = vi.hoisted(() => ({
  runVzctl: vi.fn(),
  navigate: vi.fn(),
  forgetProject: vi.fn(),
}));
vi.mock("@tauri-apps/api/event", () => ({ listen: vi.fn(async () => () => {}) }));
vi.mock("@tauri-apps/api/core", () => ({ invoke: vi.fn(async () => undefined) }));
vi.mock("@tanstack/react-router", () => ({ useNavigate: () => mocks.navigate }));
vi.mock("@/lib/vzctl", async (importOriginal) => ({
  ...(await importOriginal<typeof import("@/lib/vzctl")>()),
  runVzctl: mocks.runVzctl,
}));
vi.mock("@/lib/projects", async (importOriginal) => ({
  ...(await importOriginal<typeof import("@/lib/projects")>()),
  rememberProject: vi.fn(async () => []),
  forgetProject: mocks.forgetProject,
}));

let root: Root;
let host: HTMLDivElement;
let client: QueryClient;
beforeEach(() => {
  vi.stubGlobal("IS_REACT_ACT_ENVIRONMENT", true);
  useSettingsStore.getState().setLocale("enUS");
  client = new QueryClient({ defaultOptions: { queries: { retry: false } } });
  host = document.createElement("div"); document.body.append(host); root = createRoot(host);
  mocks.runVzctl.mockReset();
  mocks.navigate.mockReset().mockResolvedValue(undefined);
  mocks.forgetProject.mockReset().mockResolvedValue([]);
});
afterEach(async () => { await act(async () => root.unmount()); client.clear(); host.remove(); });
async function settle() { await act(async () => { await new Promise((resolve) => setTimeout(resolve, 20)); }); }

describe("useStackOperations", () => {
  let ops: StackOperations;
  function Probe({ path }: { path: string }) { ops = useStackOperations(path, "registry-" + path); return null; }
  async function mount(path = "/stacks/edge") {
    await act(async () => root.render(<QueryClientProvider client={client}><Probe path={path} /></QueryClientProvider>));
    await settle();
  }

  it("shows the polled status in the result panel", async () => {
    mocks.runVzctl.mockResolvedValue('{"status":"ok"}');
    await mount();
    expect(mocks.runVzctl).toHaveBeenCalledWith("/stacks/edge", "status");
    expect(ops.result).toEqual({ kind: "status", raw: '{"status":"ok"}' });
    expect(ops.busyLabel).toBeNull();
    expect(ops.busy).toBe(false);
  });

  it("follows only the exact active project job, through completion, with no second mutation", async () => {
    const path = "/lab/one";
    const announcement = { jobId: "job/1", projectId: "registry-" + path, projectPath: path,
      operation: "purge", status: "running" };
    const getJob = vi.spyOn(api, "get").mockResolvedValue({
      jobId: "job/1", kind: "stack.down", status: "running", progress: { percent: 40 }, log: ["worker"],
    });
    try {
      mocks.runVzctl.mockResolvedValue(JSON.stringify({ activeJob: announcement }));
      vi.mocked(rememberProject).mockClear();
      await mount(path);
      expect(getJob).toHaveBeenCalledExactlyOnceWith("/v1/jobs/job%2F1");
      expect(ops.observed?.job?.progress?.percent).toBe(40);
      expect(ops.observed?.active && ops.busy).toBe(true);
      await act(async () => ops.run({ command: "down" }));
      expect(mocks.runVzctl.mock.calls.every(([, cmd]) => cmd === "status")).toBe(true);
      expect(rememberProject).not.toHaveBeenCalled();
      getJob.mockResolvedValue({ jobId: "job/1", kind: "stack.down", status: "succeeded", log: ["finished"] });
      mocks.runVzctl.mockResolvedValue(JSON.stringify({ activeJob: null }));
      await act(async () => {
        await client.invalidateQueries({ queryKey: ["stack-observed-job"] });
        await ops.statusQuery.refetch();
      });
      await settle();
      expect(ops.observed?.active).toBe(false);
      expect(ops.observed?.job?.log).toEqual(["finished"]);
      await mount("/lab/two");
      expect(ops.observed).toBeNull();
      getJob.mockClear();
      mocks.runVzctl.mockResolvedValue(JSON.stringify({ activeJob: { ...announcement, projectPath: "/lab/two" } }));
      await act(async () => { await ops.statusQuery.refetch(); });
      await settle();
      expect(ops.observed).toBeNull();
      expect(getJob).not.toHaveBeenCalled();
    } finally { getJob.mockRestore(); }
  });

  it("rejects a job detail belonging to an image operation", async () => {
    const path = "/lab/one";
    mocks.runVzctl.mockResolvedValue(JSON.stringify({ activeJob: {
      jobId: "wrong", projectId: "registry-" + path, projectPath: path, operation: "apply", status: "queued",
    } }));
    const getJob = vi.spyOn(api, "get").mockResolvedValue({ jobId: "wrong", kind: "image.pull", status: "running" });
    try {
      await mount(path);
      expect(ops.observed?.error?.message).toContain("Unexpected supervisor job");
      expect(ops.observed?.job).toBeUndefined();
    } finally { getJob.mockRestore(); }
  });

  it("opens vmnet-orphan recovery when up fails on an orphaned CIDR", async () => {
    mocks.runVzctl.mockImplementation(async (_path: string, command: string) => {
      if (command === "status") return "{}";
      throw new Error("vmnet reserve 10.80.0.0/24 failed (1001): orphaned until reboot");
    });
    await mount();
    await act(async () => ops.run({ command: "up", force: true }));
    await settle();
    expect(mocks.runVzctl).toHaveBeenCalledWith("/stacks/edge", "up", { force: true, purge: undefined });
    expect(ops.orphan.info?.cidr).toBe("10.80.0.0/24");
    expect(ops.orphan.suggestedCidr).not.toBe("");
    expect(ops.result).toMatchObject({ kind: "error", sticky: true });
    expect(ops.logOpen).toBe(true);
    expect(ops.progress.state).toMatchObject({ active: false, finished: true, mode: "up" });
    await act(async () => ops.orphan.dismiss());
    expect(ops.orphan.info).toBeNull();
  });

  it("keeps the log closed after a successful down", async () => {
    mocks.runVzctl.mockResolvedValue("{}");
    await mount();
    await act(async () => ops.run({ command: "down", purge: true }));
    await settle();
    expect(mocks.runVzctl).toHaveBeenCalledWith("/stacks/edge", "down", { force: undefined, purge: true });
    expect(ops.logOpen).toBe(false);
    expect(ops.progress.state).toMatchObject({ finished: true, mode: "down", error: null });
  });
});

describe("useStackConfirm", () => {
  let confirm: ReturnType<typeof useStackConfirm>;
  const run = vi.fn();
  function Probe() { confirm = useStackConfirm("/stacks/edge", run); return null; }
  beforeEach(async () => {
    run.mockReset();
    await act(async () => root.render(<QueryClientProvider client={client}><Probe /></QueryClientProvider>));
  });

  it.each([
    ["up", { command: "up", force: true }],
    ["apply", { command: "apply", force: true }],
    ["down", { command: "down" }],
    ["purge", { command: "down", purge: true }],
  ] as const)("runs %s only after confirmation", async (kind, request) => {
    await act(async () => confirm.request(kind));
    expect(confirm.kind).toBe(kind);
    expect(run).not.toHaveBeenCalled();
    await act(async () => confirm.confirm());
    expect(run).toHaveBeenCalledExactlyOnceWith(request);
    expect(confirm.kind).toBeNull();
  });

  it("cancel closes without running", async () => {
    await act(async () => confirm.request("purge"));
    await act(async () => confirm.cancel());
    expect(confirm.kind).toBeNull();
    expect(run).not.toHaveBeenCalled();
  });

  it("remove forgets the project and returns to the list", async () => {
    await act(async () => confirm.request("remove"));
    await act(async () => confirm.confirm());
    await settle();
    expect(mocks.forgetProject).toHaveBeenCalledWith("/stacks/edge");
    expect(mocks.navigate).toHaveBeenCalledWith({ to: "/projects" });
    expect(confirm.kind).toBeNull();
    expect(run).not.toHaveBeenCalled();
  });
});
