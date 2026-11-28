import type { TFunction } from "@/lib/i18n";
import type { StackConfirmKind } from "./types";

export type StackConfirmCopy = {
  title: string;
  message: string;
  confirmLabel: string;
  tone: "danger" | "default";
};

/** Texts for the stack confirm modal; `null` falls back to the remove copy. */
export function stackConfirmCopy(
  kind: StackConfirmKind | null,
  stackTitle: string,
  t: TFunction,
): StackConfirmCopy {
  switch (kind) {
    case "up":
      return {
        title: t("stack.confirmUpTitle"),
        message: t("stack.confirmUpMessage"),
        confirmLabel: t("stack.confirmUpLabel"),
        tone: "default",
      };
    case "apply":
      return {
        title: t("stack.confirmApplyTitle"),
        message: t("stack.confirmApplyMessage"),
        confirmLabel: t("stack.confirmApplyLabel"),
        tone: "default",
      };
    case "down":
      return {
        title: t("stack.confirmDownTitle"),
        message: t("stack.confirmDownMessage"),
        confirmLabel: t("stack.confirmDownLabel"),
        tone: "danger",
      };
    case "purge":
      return {
        title: t("stack.confirmPurgeTitle"),
        message: t("stack.confirmPurgeMessage"),
        confirmLabel: t("stack.confirmPurgeLabel"),
        tone: "danger",
      };
    case "remove":
    default:
      return {
        title: t("stack.confirmRemoveTitle"),
        message: t("stack.confirmRemoveMessage", { name: stackTitle }),
        confirmLabel: t("stack.confirmRemoveLabel"),
        tone: "danger",
      };
  }
}
