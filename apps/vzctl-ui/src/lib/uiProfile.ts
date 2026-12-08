import { invoke } from "@tauri-apps/api/core";
import { z } from "zod";
import { LOCALES } from "@/lib/i18n/types";
import { PROJECTS_STORAGE_KEY } from "@/lib/projects";
import { SETTINGS_STORAGE_KEY, THEMES } from "@/lib/settings";

// JSON can represent unpaired UTF-16 surrogates, which are not valid UTF-8.
const profileText = z.string().refine((value) =>
  !value.includes("\0") && !/[\uD800-\uDFFF]/u.test(value));
const projectsSchema = z.array(z.object({
  path: profileText.refine((value) => value.startsWith("/")),
  name: profileText.refine((value) => value.trim().length > 0),
  openedAt: z.int().nonnegative(),
}));
const settingsSchema = z.object({
  locale: z.enum(LOCALES).optional(),
  theme: z.enum(THEMES).optional(),
});

type ExportErrorKey =
  | "settings.profileInvalidProjects"
  | "settings.profileInvalidSettings"
  | "settings.profileUnreadable"
  | "settings.profileTooLarge";

export class ProfileExportError extends Error {
  constructor(readonly messageKey: ExportErrorKey) {
    super(messageKey);
  }
}

function readStored<T>(
  key: string, schema: z.ZodType<T>, fallback: T, invalid: ExportErrorKey,
): T {
  let raw: string | null;
  try {
    raw = localStorage.getItem(key);
  } catch {
    throw new ProfileExportError("settings.profileUnreadable");
  }
  if (raw === null) return fallback;
  try {
    return schema.parse(JSON.parse(raw));
  } catch {
    throw new ProfileExportError(invalid);
  }
}

export async function exportUIProfile(): Promise<boolean> {
  // z.object selects the portable fields before anything crosses the Tauri bridge.
  const profile = {
    version: 1,
    projects: readStored(PROJECTS_STORAGE_KEY, projectsSchema, [], "settings.profileInvalidProjects"),
    settings: readStored(SETTINGS_STORAGE_KEY, settingsSchema, {}, "settings.profileInvalidSettings"),
  };
  // The exchange file is compact UTF-8 JSON followed by one newline.
  if (new TextEncoder().encode(JSON.stringify(profile)).byteLength + 1 > 4 * 1024 * 1024) {
    throw new ProfileExportError("settings.profileTooLarge");
  }
  return invoke<boolean>("export_ui_profile", { profile });
}
