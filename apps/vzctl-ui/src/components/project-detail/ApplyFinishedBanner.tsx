import { Button } from "@/components/ui";
import { useT } from "@/lib/i18n";

/** Shown after an up/apply/down run ended; toggles or closes the run log. */
export function ApplyFinishedBanner({
  mode,
  failed,
  logOpen,
  onToggleLog,
  onClose,
}: {
  mode: string | null;
  failed: boolean;
  logOpen: boolean;
  onToggleLog: () => void;
  onClose: () => void;
}) {
  const t = useT();
  const modeLabel = mode ?? t("apply.modeDefault");
  return (
    <div className="apply-banner" role="status">
      <span>
        {failed
          ? t("apply.finished.fail", { mode: modeLabel })
          : t("apply.finished.ok", { mode: modeLabel })}
      </span>
      <div className="apply-banner-actions">
        <Button tone="secondary" className="debug-btn" onClick={onToggleLog}>
          {logOpen ? t("apply.logOff") : t("apply.logOn")}
        </Button>
        <Button tone="secondary" className="debug-btn" onClick={onClose}>
          {t("apply.close")}
        </Button>
      </div>
    </div>
  );
}
