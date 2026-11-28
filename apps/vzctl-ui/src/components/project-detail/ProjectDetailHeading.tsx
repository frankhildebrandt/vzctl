import { useT } from "@/lib/i18n";
import { formatOpenedAt } from "@/lib/projects";
import type { ProjectTab } from "./types";

/** Title block of the detail header; the ops/debug tabs show none. */
export function ProjectDetailHeading({
  tab,
  title,
  path,
  openedAt,
}: {
  tab: ProjectTab;
  title: string;
  path: string;
  /** `openedAt` of the remembered project, if it is remembered. */
  openedAt?: number;
}) {
  const t = useT();
  if (tab === "topology") {
    return (
      <>
        <h2 className="detail-title">{title}</h2>
        <p className="path detail-path">{path}</p>
        {openedAt !== undefined ? (
          <p className="muted detail-meta">
            {t("stack.lastOpened", { date: formatOpenedAt(openedAt) })}
          </p>
        ) : null}
      </>
    );
  }
  if (tab === "config") {
    return (
      <>
        <h2 className="detail-title">{title}</h2>
        <p className="path detail-path">{path}</p>
        <p className="muted detail-meta">{t("stack.configMeta")}</p>
      </>
    );
  }
  return null;
}
