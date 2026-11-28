import { useCallback } from "react";
import { translate, type MessageKey, type MessageParams } from "@/lib/i18n";
import { useSettingsStore } from "@/store/settingsStore";

export type TFunction = (
  key: MessageKey,
  params?: MessageParams,
) => string;

export function useT(): TFunction {
  const locale = useSettingsStore((s) => s.locale);
  // Stable per locale so `t` can be a hook dependency without re-running
  // effects on every render.
  return useCallback(
    (key: MessageKey, params?: MessageParams) => translate(locale, key, params),
    [locale],
  );
}

/** Read current locale translator outside React (event handlers, helpers). */
export function getT(): TFunction {
  const locale = useSettingsStore.getState().locale;
  return (key, params) => translate(locale, key, params);
}
