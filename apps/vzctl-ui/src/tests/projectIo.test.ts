import { beforeEach, describe, expect, it, vi } from "vitest";
import { serializeEnvironmentYaml } from "@/application/services/yaml";
import { ApiError } from "@/lib/api";
import { scaffoldFiles } from "@/application/services/scaffold";

const mocks = vi.hoisted(() => ({
  demo: false,
  getTextFile: vi.fn(),
  putText: vi.fn(),
  post: vi.fn(),
}));
vi.mock("@/lib/demo", () => ({ isDemoMode: () => mocks.demo }));
vi.mock("@/lib/api", () => ({
  api: { getTextFile: mocks.getTextFile, putText: mocks.putText, post: mocks.post },
  encodeId: encodeURIComponent,
  ApiError: class extends Error { constructor(public status: number, public code: string, message: string) { super(message); } },
}));
vi.mock("@/lib/vzctl", () => ({ ensureStackId: async () => "test" }));
import { createProjectFlexible, loadProject } from "@/features/persistence/projectIo";

beforeEach(() => {
  mocks.demo = false;
  vi.resetAllMocks();
  const memory = new Map<string, string>();
  vi.stubGlobal("sessionStorage", {
    getItem: (key: string) => memory.get(key) ?? null,
    setItem: (key: string, value: string) => memory.set(key, value),
  });
});

const revision = "a".repeat(64);
const file = (body: string) => ({ body, etag: '"' + revision + '"' });
const missing = () => new ApiError(404, "not_found", "not found: /test/.vzctl/diagram.json");

async function openProject() {
  const { yaml } = scaffoldFiles({ name: "test" });
  mocks.getTextFile.mockResolvedValueOnce(file(yaml)).mockRejectedValueOnce(missing());
  return loadProject("/test");
}

describe("project persistence", () => {
  it("propagates config write failure instead of reporting a memory-only save", async () => {
    const { env, diagram, save } = await openProject();
    mocks.putText.mockRejectedValueOnce(new Error("Permission denied"));
    await expect(save(env, diagram)).rejects.toThrow("Permission denied");
    expect(mocks.putText).toHaveBeenCalledTimes(1);
    expect(sessionStorage.getItem("vzctl.ui.topology.memory.v1")).toBeNull();
  });

  it("propagates diagram write failure after config was saved", async () => {
    const { env, diagram, save } = await openProject();
    mocks.putText.mockResolvedValueOnce({ ok: true, revision }).mockRejectedValueOnce(new Error("disk full"));
    await expect(save(env, diagram)).rejects.toThrow("disk full");
    expect(mocks.putText).toHaveBeenCalledTimes(2);
  });

  it("creates new project files only while they are missing", async () => {
    mocks.post.mockResolvedValue({ id: "created" });
    mocks.putText.mockResolvedValue({ ok: true, revision });
    await createProjectFlexible("/test", "test");
    expect(mocks.post).toHaveBeenCalledWith("/v1/stacks", { path: "/test", name: "test" });
    expect(mocks.putText.mock.calls.map(([path]) => path)).toEqual([
      "/v1/stacks/created/config/if-current?revision=missing", "/v1/stacks/created/diagram/if-current?revision=missing",
    ]);
  });

  it("does not invent a new project after a failed create", async () => {
    mocks.post.mockRejectedValueOnce(new Error("already exists"));
    await expect(createProjectFlexible("/test", "test")).rejects.toThrow("already exists");
    expect(mocks.putText).not.toHaveBeenCalled();
    expect(sessionStorage.getItem("vzctl.ui.topology.memory.v1")).toBeNull();
  });

  it("does not mask a real load error with an old demo snapshot", async () => {
    mocks.demo = true;
    await createProjectFlexible("/test", "test");
    mocks.demo = false;
    mocks.getTextFile.mockRejectedValueOnce(new Error("unavailable"));
    await expect(loadProject("/test")).rejects.toThrow("unavailable");
  });

  it("does not turn a diagram read failure into an empty layout", async () => {
    const { env } = scaffoldFiles({ name: "test" });
    mocks.getTextFile.mockResolvedValueOnce(file(serializeEnvironmentYaml(env))).mockRejectedValueOnce(new Error("unavailable"));
    await expect(loadProject("/test")).rejects.toThrow("unavailable");
  });

  it.each(["", "{invalid", '{"schemaVersion":2}'])("rejects an unreadable sidecar (%s)", async raw => {
    const { yaml } = scaffoldFiles({ name: "test" });
    mocks.getTextFile.mockResolvedValueOnce(file(yaml)).mockResolvedValueOnce(file(raw));
    await expect(loadProject("/test")).rejects.toThrow("diagram.json");
    expect(mocks.putText).not.toHaveBeenCalled();
  });

  it("allows a missing optional diagram", async () => {
    const { env } = scaffoldFiles({ name: "test" });
    mocks.getTextFile.mockResolvedValueOnce(file(serializeEnvironmentYaml(env))).mockRejectedValueOnce(missing());
    expect((await loadProject("/test")).diagram.nodes).toEqual({});
  });

  it("accepts only the exact legacy missing-sidecar error", async () => {
    const { env } = scaffoldFiles({ name: "test" });
    mocks.getTextFile.mockResolvedValueOnce(file(serializeEnvironmentYaml(env))).mockRejectedValueOnce(
      new ApiError(500, "internal", "not found: /test/.vzctl/diagram.json"),
    );
    expect((await loadProject("/test")).diagram.nodes).toEqual({});
    mocks.getTextFile.mockResolvedValueOnce(file(serializeEnvironmentYaml(env))).mockRejectedValueOnce(
      new ApiError(500, "internal", "not found: /another/file"),
    );
    await expect(loadProject("/test")).rejects.toThrow("not found: /another/file");
  });

  it("keeps each load's revisions, advancing only acknowledged files", async () => {
    const first = await openProject();
    const newer = "b".repeat(64);
    mocks.getTextFile.mockResolvedValueOnce({ body: scaffoldFiles({ name: "test" }).yaml, etag: '"' + newer + '"' })
      .mockRejectedValueOnce(missing());
    const second = await loadProject("/test");
    mocks.putText.mockResolvedValueOnce({ ok: true, revision: newer }).mockRejectedValueOnce(new Error("lost ACK"))
      .mockResolvedValue({ ok: true, revision: newer });
    await expect(first.save(first.env, first.diagram)).rejects.toThrow("lost ACK");
    await first.save(first.env, first.diagram);
    await second.save(second.env, second.diagram);
    expect(mocks.putText.mock.calls.map(([path]) => path)).toEqual([
      "/v1/stacks/test/config/if-current?revision=" + revision, "/v1/stacks/test/diagram/if-current?revision=missing",
      "/v1/stacks/test/config/if-current?revision=" + newer, "/v1/stacks/test/diagram/if-current?revision=missing",
      "/v1/stacks/test/config/if-current?revision=" + newer, "/v1/stacks/test/diagram/if-current?revision=missing",
    ]);
  });

  it("opens legacy files read-only and refuses an incomplete acknowledgment", async () => {
    mocks.getTextFile.mockResolvedValueOnce({ body: scaffoldFiles({ name: "test" }).yaml }).mockRejectedValueOnce(missing());
    const legacy = await loadProject("/test");
    await expect(legacy.save(legacy.env, legacy.diagram)).rejects.toThrow(/Supervisor/i);
    expect(mocks.putText).not.toHaveBeenCalled();
    const modern = await openProject();
    mocks.putText.mockResolvedValueOnce({ ok: true });
    await expect(modern.save(modern.env, modern.diagram)).rejects.toThrow();
    expect(mocks.putText).toHaveBeenCalledTimes(1);
  });

  it("keeps explicit demo create/save/load entirely in memory", async () => {
    mocks.demo = true;
    const { env, diagram, save } = await createProjectFlexible("/test", "test");
    env.spec.observability = { probes: [{ name: "web", from: "web", target: "https://web.test", expect: "http2xx" }] };
    await save(env, diagram);
    expect((await loadProject("/test")).env).toEqual(env);
    expect(mocks.post).not.toHaveBeenCalled();
    expect(mocks.putText).not.toHaveBeenCalled();
    expect(mocks.getTextFile).not.toHaveBeenCalled();
  });
});
