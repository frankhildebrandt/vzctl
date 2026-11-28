// @vitest-environment happy-dom
import { act, type ReactNode } from "react";
import { createRoot, type Root } from "react-dom/client";
import { afterEach, beforeEach, describe, expect, it, vi } from "vitest";
import { ApplyFinishedBanner } from "@/components/project-detail/ApplyFinishedBanner";
import { ProjectDetailHeading } from "@/components/project-detail/ProjectDetailHeading";
import { ProjectDetailToolbar } from "@/components/project-detail/ProjectDetailToolbar";
import { stackConfirmCopy } from "@/components/project-detail/stackConfirmCopy";
import type { ProjectTab } from "@/components/project-detail/types";
import { createTranslator } from "@/lib/i18n";
import { useSettingsStore } from "@/store/settingsStore";

let root: Root;
let host: HTMLDivElement;
beforeEach(() => {
  vi.stubGlobal("IS_REACT_ACT_ENVIRONMENT", true);
  useSettingsStore.getState().setLocale("enUS");
  host = document.createElement("div"); document.body.append(host); root = createRoot(host);
});
afterEach(async () => { await act(async () => root.unmount()); host.remove(); });
async function render(node: ReactNode) { await act(async () => root.render(node)); }
const button = (label: string) => host.querySelector<HTMLButtonElement>(`button[aria-label="${label}"]`);
async function click(el: HTMLElement | null) { expect(el).not.toBeNull(); await act(async () => el!.click()); }

describe("stackConfirmCopy", () => {
  const t = createTranslator("enUS");
  it("maps lifecycle actions to their copy and tone", () => {
    expect(stackConfirmCopy("up", "s", t)).toMatchObject({ title: "Stack up", confirmLabel: "Run up", tone: "default" });
    expect(stackConfirmCopy("apply", "s", t)).toMatchObject({ confirmLabel: "Run apply", tone: "default" });
    expect(stackConfirmCopy("down", "s", t)).toMatchObject({ confirmLabel: "Run down", tone: "danger" });
    expect(stackConfirmCopy("purge", "s", t)).toMatchObject({ title: "Remove stack", tone: "danger" });
  });
  it("names the stack on remove and falls back to remove copy when closed", () => {
    const remove = stackConfirmCopy("remove", "edge-dmz", t);
    expect(remove).toMatchObject({ title: "Remove project", confirmLabel: "Remove", tone: "danger" });
    expect(remove.message).toContain("\"edge-dmz\"");
    expect(stackConfirmCopy(null, "edge-dmz", t)).toEqual(remove);
  });
});

describe("ProjectDetailToolbar", () => {
  function props(tab: ProjectTab, busy = false) {
    return { tab, busy, onDiff: vi.fn(), onStatus: vi.fn(), onConfirm: vi.fn(), topologyToolbarRef: vi.fn() };
  }
  it("routes ops actions through the confirm flow, diff/status directly", async () => {
    const p = props("ops");
    await render(<ProjectDetailToolbar {...p} />);
    expect(host.querySelector('[role="toolbar"]')?.getAttribute("aria-label")).toBe("Project actions");
    await click(button("Up"));
    await click(button("Apply"));
    await click(button("Down"));
    await click(button("Remove stack"));
    await click(button("Remove from list"));
    expect(p.onConfirm.mock.calls.map(([kind]) => kind)).toEqual(["up", "apply", "down", "purge", "remove"]);
    await click(button("Diff"));
    await click(button("DNS / OIDC / CA status"));
    expect(p.onDiff).toHaveBeenCalledOnce();
    expect(p.onStatus).toHaveBeenCalledOnce();
  });
  it("disables every action while busy", async () => {
    await render(<ProjectDetailToolbar {...props("ops", true)} />);
    const buttons = [...host.querySelectorAll("button")];
    expect(buttons).toHaveLength(7);
    expect(buttons.every((b) => b.disabled)).toBe(true);
  });
  it("only offers remove-from-list on config", async () => {
    const p = props("config");
    await render(<ProjectDetailToolbar {...p} />);
    expect(host.querySelectorAll("button")).toHaveLength(1);
    await click(button("Remove from list"));
    expect(p.onConfirm).toHaveBeenCalledWith("remove");
  });
  it("hands the topology toolbar slot to the editor", async () => {
    const p = props("topology");
    await render(<ProjectDetailToolbar {...p} />);
    const slot = host.querySelector(".detail-toolbar-slot");
    expect(slot).not.toBeNull();
    expect(p.topologyToolbarRef).toHaveBeenCalledWith(slot);
    expect(host.querySelectorAll("button")).toHaveLength(1);
  });
});

describe("ProjectDetailHeading", () => {
  it("renders nothing on ops/debug", async () => {
    await render(<ProjectDetailHeading tab="ops" title="s" path="/p" openedAt={1} />);
    expect(host.innerHTML).toBe("");
    await render(<ProjectDetailHeading tab="debug" title="s" path="/p" openedAt={1} />);
    expect(host.innerHTML).toBe("");
  });
  it("shows last-opened on topology only for remembered projects", async () => {
    await render(<ProjectDetailHeading tab="topology" title="edge" path="/p/edge" openedAt={0} />);
    expect(host.querySelector(".detail-title")?.textContent).toBe("edge");
    expect(host.querySelector(".detail-path")?.textContent).toBe("/p/edge");
    expect(host.querySelector(".detail-meta")).not.toBeNull();
    await render(<ProjectDetailHeading tab="topology" title="edge" path="/p/edge" />);
    expect(host.querySelector(".detail-meta")).toBeNull();
  });
  it("labels the config tab", async () => {
    await render(<ProjectDetailHeading tab="config" title="edge" path="/p/edge" />);
    expect(host.querySelector(".detail-meta")?.textContent).toBe("Stack configuration");
  });
});

describe("ApplyFinishedBanner", () => {
  it("reports success with the default mode and toggles the log", async () => {
    const onToggleLog = vi.fn();
    const onClose = vi.fn();
    await render(<ApplyFinishedBanner mode={null} failed={false} logOpen={false} onToggleLog={onToggleLog} onClose={onClose} />);
    expect(host.querySelector('[role="status"] span')?.textContent).toBe("apply done");
    const [toggle, close] = [...host.querySelectorAll("button")];
    expect(toggle.textContent).toBe("Log");
    await click(toggle);
    await click(close);
    expect(onToggleLog).toHaveBeenCalledOnce();
    expect(onClose).toHaveBeenCalledOnce();
  });
  it("reports failure for the given mode", async () => {
    await render(<ApplyFinishedBanner mode="down" failed logOpen onToggleLog={vi.fn()} onClose={vi.fn()} />);
    expect(host.querySelector('[role="status"] span')?.textContent).toBe("down failed");
    expect(host.querySelector("button")?.textContent).toBe("Hide log");
  });
});
