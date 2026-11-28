import type { VzctlCommand } from "@/lib/vzctl";

/** Tabs of the stack detail page (`/env?tab=…`). */
export type ProjectTab = "topology" | "ops" | "config" | "debug";

/** Actions on the stack detail page that go through the confirm modal. */
export type StackConfirmKind = "up" | "apply" | "down" | "purge" | "remove";

/** One stack command run via the supervisor (`up`/`apply`/`down`/…). */
export type StackRunRequest = {
  command: VzctlCommand;
  force?: boolean;
  purge?: boolean;
};
