import { beforeEach, describe, expect, it, vi } from "vitest";

const mocks = vi.hoisted(() => ({ get: vi.fn(), post: vi.fn() }));
vi.mock("@/lib/api", () => ({
  api: { get: mocks.get, post: mocks.post },
  encodeId: encodeURIComponent,
}));
import { ensureStackId, invalidateStackId, waitForJob } from "@/lib/vzctl";

beforeEach(() => {
  vi.resetAllMocks();
  invalidateStackId();
});

describe("ensureStackId", () => {
  it("caches the id per path and dedupes concurrent lookups", async () => {
    mocks.get.mockResolvedValue({ stacks: [{ id: "s1", path: "/p" }] });
    const [a, b] = await Promise.all([ensureStackId("/p"), ensureStackId("/p")]);
    expect(await ensureStackId("/p")).toBe("s1");
    expect([a, b]).toEqual(["s1", "s1"]);
    expect(mocks.get).toHaveBeenCalledTimes(1);
    invalidateStackId("/p");
    await ensureStackId("/p");
    expect(mocks.get).toHaveBeenCalledTimes(2);
  });

  it("does not cache failures", async () => {
    mocks.get.mockRejectedValueOnce(new Error("down")).mockResolvedValue({ stacks: [{ id: "s2", path: "/q" }] });
    await expect(ensureStackId("/q")).rejects.toThrow("down");
    await expect(ensureStackId("/q")).resolves.toBe("s2");
  });
});

describe("waitForJob", () => {
  it("stops polling when aborted", async () => {
    mocks.get.mockResolvedValue({ jobId: "j", status: "running" });
    const controller = new AbortController();
    const pending = waitForJob("j", { signal: controller.signal });
    await vi.waitFor(() => expect(mocks.get).toHaveBeenCalledTimes(1));
    controller.abort();
    await expect(pending).rejects.toMatchObject({ name: "AbortError" });
    const calls = mocks.get.mock.calls.length;
    await new Promise((r) => setTimeout(r, 600));
    expect(mocks.get.mock.calls.length).toBe(calls);
  });

  it("returns the job envelope on success", async () => {
    mocks.get.mockResolvedValue({ jobId: "j", status: "succeeded", result: { status: "ok", exit_code: 0 } });
    await expect(waitForJob("j")).resolves.toMatchObject({ status: "ok" });
  });
});
