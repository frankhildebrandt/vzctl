// @vitest-environment happy-dom
import { act } from "react";
import { createRoot } from "react-dom/client";
import { afterEach, beforeEach, expect, it, vi } from "vitest";
import { invoke } from "@tauri-apps/api/core";
import { SettingsPage } from "@/components/SettingsPage";
import { api } from "@/lib/api";
import * as oidc from "@/lib/oidcUplink";
import { forgetProject, listProjects, PROJECTS_STORAGE_KEY } from "@/lib/projects";
import { SETTINGS_STORAGE_KEY } from "@/lib/settings";
import { exportUIProfile } from "@/lib/uiProfile";
import { useSettingsStore } from "@/store/settingsStore";

vi.mock("@tauri-apps/api/core", () => ({ invoke: vi.fn() }));
const empty = { version: 1, projects: [], settings: {} };
const recent = { path: "/Volumes/Équipe/../Démo 🖥", name: "  Démo 🖥  ", openedAt: 1740000000000 };

beforeEach(() => {
  localStorage.clear();
  vi.mocked(invoke).mockReset().mockResolvedValue(true);
});
afterEach(() => vi.restoreAllMocks());

it("exports an empty offline profile without materializing defaults", async () => {
  await expect(exportUIProfile()).resolves.toBe(true);
  expect(invoke).toHaveBeenCalledExactlyOnceWith("export_ui_profile", { profile: empty });
});

it("keeps projects remembered offline in the legacy profile when the dashboard refreshes", async () => {
  const offline = { path: "/offline", name: "Offline", openedAt: 3000 };
  const shared = { path: "/registered", name: "Registered", openedAt: 1000 };
  localStorage.setItem(PROJECTS_STORAGE_KEY, JSON.stringify([
    { path: "/removed", name: "Removed", openedAt: 5000, id: "removed-id" },
    { ...shared, name: "Old name", openedAt: 4000 },
    offline,
  ]));
  const get = vi.spyOn(api, "get").mockResolvedValue({
    stacks: [{ ...shared, id: "registered-id", openedAt: new Date(shared.openedAt).toISOString() }],
  });

  await expect(listProjects()).resolves.toEqual([offline, { ...shared, id: "registered-id" }]);
  await exportUIProfile();
  expect(vi.mocked(invoke).mock.calls).toEqual([
    ["export_ui_profile", { profile: { ...empty, projects: [offline, shared] } }],
  ]);
  expect(get).toHaveBeenCalledExactlyOnceWith("/v1/stacks");

  await forgetProject(offline.path);
  await listProjects();
  await exportUIProfile();
  expect(invoke).toHaveBeenCalledTimes(2);
  expect(invoke).toHaveBeenLastCalledWith("export_ui_profile", { profile: { ...empty, projects: [shared] } });
});

it("preserves another window's offline addition while forgetting a registered project", async () => {
  const removed = { path: "/removed", name: "Removed", openedAt: 1000, id: "registry-id" };
  const offline = { path: "/offline", name: "Offline", openedAt: 2000 };
  localStorage.setItem(PROJECTS_STORAGE_KEY, JSON.stringify([removed]));
  vi.spyOn(api, "get").mockResolvedValue({ stacks: [] });
  const remove = vi.spyOn(api, "delete").mockResolvedValue(undefined);

  const result = forgetProject(removed.path);
  expect(remove).toHaveBeenCalledExactlyOnceWith("/v1/stacks/registry-id");
  localStorage.setItem(PROJECTS_STORAGE_KEY, JSON.stringify([offline, removed]));

  await expect(result).resolves.toEqual([offline]);
  await exportUIProfile();
  expect(invoke).toHaveBeenCalledExactlyOnceWith("export_ui_profile", { profile: { ...empty, projects: [offline] } });
});

it("reads exactly the two v1 keys and forwards only the portable fields in MRU order", async () => {
  const projectJSON = JSON.stringify([
    { ...recent, id: "registry-id", apiToken: "private" },
    { ...recent, openedAt: 0 },
  ]);
  localStorage.setItem(PROJECTS_STORAGE_KEY, projectJSON);
  localStorage.setItem(SETTINGS_STORAGE_KEY, JSON.stringify({
    locale: "deDE", theme: "business-gray", oidc: { clientSecret: "private" },
  }));
  localStorage.setItem("vzctl.ui.errors.v1", "private");
  localStorage.setItem("api.token", "private");
  const read = vi.spyOn(localStorage, "getItem");
  const write = vi.spyOn(localStorage, "setItem");
  const remove = vi.spyOn(localStorage, "removeItem");
  const clear = vi.spyOn(localStorage, "clear");

  await exportUIProfile();

  expect(read.mock.calls).toEqual([["vzctl.ui.projects.v1"], ["vzctl.ui.settings.v1"]]);
  expect(invoke).toHaveBeenCalledExactlyOnceWith("export_ui_profile", { profile: {
    version: 1, projects: [recent, { ...recent, openedAt: 0 }],
    settings: { theme: "business-gray", locale: "deDE" },
  } });
  expect(write).not.toHaveBeenCalled();
  expect(remove).not.toHaveBeenCalled();
  expect(clear).not.toHaveBeenCalled();
});

it.each([{ locale: "enUS" }, { theme: "hot-pink" }, {}])(
  "retains only the stored subset of preferences %j", async (settings) => {
    localStorage.setItem(SETTINGS_STORAGE_KEY, JSON.stringify({ ...settings, oldField: 42 }));
    await exportUIProfile();
    expect(invoke).toHaveBeenCalledExactlyOnceWith("export_ui_profile", {
      profile: { ...empty, settings },
    });
  },
);

it.each([
  "", "{", "null", "{}", JSON.stringify([null]),
  ...[
    { path: "relative/name" }, { path: "~" }, { path: "/a\0b" }, { path: "/\uDFFF" },
    { name: "" }, { name: "  " }, { name: null },
    { openedAt: 1.25 }, { openedAt: "12" }, { openedAt: -1 }, { openedAt: 2 ** 53 },
  ].map((patch) => JSON.stringify([recent, { ...recent, ...patch }])),
])("reports an invalid project cache as a whole (%#)", async (raw) => {
  localStorage.setItem(PROJECTS_STORAGE_KEY, raw);
  await expect(exportUIProfile()).rejects.toMatchObject({ messageKey: "settings.profileInvalidProjects" });
  expect(invoke).not.toHaveBeenCalled();
  expect(localStorage.getItem(PROJECTS_STORAGE_KEY)).toBe(raw);
});

it.each(["", "{", "null", "[]", '{"theme":"unknown"}', '{"locale":"de-DE"}', '{"locale":null}'])(
  "reports an invalid settings cache (%#)", async (raw) => {
    localStorage.setItem(SETTINGS_STORAGE_KEY, raw);
    await expect(exportUIProfile()).rejects.toMatchObject({ messageKey: "settings.profileInvalidSettings" });
    expect(invoke).not.toHaveBeenCalled();
  },
);

it("reports unreadable storage and the 4 MiB UTF-8 limit", async () => {
  vi.spyOn(localStorage, "getItem").mockImplementationOnce(() => { throw new Error("unavailable"); });
  await expect(exportUIProfile()).rejects.toMatchObject({ messageKey: "settings.profileUnreadable" });
  localStorage.setItem(PROJECTS_STORAGE_KEY, JSON.stringify([{ ...recent, name: "é".repeat(2 * 1024 * 1024) }]));
  await expect(exportUIProfile()).rejects.toMatchObject({ messageKey: "settings.profileTooLarge" });
  expect(invoke).not.toHaveBeenCalled();
});

it("allows export from Settings offline and distinguishes cancellation, saving and errors", async () => {
  vi.stubGlobal("IS_REACT_ACT_ENVIRONMENT", true);
  useSettingsStore.setState({ locale: "enUS" });
  vi.spyOn(oidc, "loadHostOidcUplink").mockRejectedValue(new Error("offline"));
  const host = document.createElement("div");
  const root = createRoot(host);
  try {
    await act(async () => root.render(<SettingsPage />));
    const button = [...host.querySelectorAll("button")].find((item) => item.textContent === "Export profile…")!;
    const section = button.closest("section")!;
    expect(invoke).not.toHaveBeenCalled();
    vi.mocked(invoke).mockResolvedValueOnce(false);
    await act(async () => button.click());
    expect(section.querySelector('[role="status"]')?.textContent).toBe("Export cancelled.");
    expect(section.querySelector('[role="alert"]')).toBeNull();
    expect(localStorage.getItem(SETTINGS_STORAGE_KEY)).toBeNull();

    await act(async () => button.click());
    expect(section.querySelector('[role="status"]')?.textContent).toBe("Profile file saved.");
    vi.mocked(invoke).mockRejectedValueOnce("save failed");
    await act(async () => button.click());
    expect(section.querySelector('[role="alert"]')?.textContent).toContain("write permissions");
    localStorage.setItem(PROJECTS_STORAGE_KEY, "{");
    await act(async () => button.click());
    expect(section.querySelector('[role="alert"]')?.textContent).toContain("recent projects contains invalid data");
    expect(section.querySelector('[role="status"]')).toBeNull();
    expect(button.disabled).toBe(false);
    expect(invoke).toHaveBeenCalledTimes(3);
  } finally {
    await act(async () => root.unmount());
    vi.unstubAllGlobals();
  }
});
