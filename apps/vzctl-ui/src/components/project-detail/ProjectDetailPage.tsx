import { Link } from "@tanstack/react-router";
import { useState } from "react";
import { Breadcrumbs } from "@/components/Breadcrumbs";
import { ChromeCrumbs } from "@/components/Chrome";
import { ConfirmDialog } from "@/components/ConfirmDialog";
import { StackDebugPage } from "@/components/stack-debug/StackDebugPage";
import { VmnetOrphanDialog } from "@/components/VmnetOrphanDialog";
import { useT } from "@/lib/i18n";
import { ProjectConfigPanel } from "./ProjectConfigPanel";
import { ProjectDetailHeading } from "./ProjectDetailHeading";
import { ProjectDetailToolbar } from "./ProjectDetailToolbar";
import { ProjectTopologyPanel } from "./ProjectTopologyPanel";
import { StackOpsPanel } from "./StackOpsPanel";
import { stackConfirmCopy } from "./stackConfirmCopy";
import type { ProjectTab } from "./types";
import { useProjectEntry } from "./useProjectEntry";
import { useStackConfirm } from "./useStackConfirm";
import { useStackOperations } from "./useStackOperations";
import { useTopologyLoad } from "./useTopologyLoad";

export type { ProjectTab } from "./types";

/** Stack detail page (`/env?path=…&tab=…`). */
export function ProjectDetailPage({ path, tab }: { path: string; tab: ProjectTab }) {
  const t = useT();
  const { project, title } = useProjectEntry(path);
  const ops = useStackOperations(path, project?.id);
  const topology = useTopologyLoad(path);
  const confirm = useStackConfirm(path, ops.run);
  const [topologyToolbarHost, setTopologyToolbarHost] =
    useState<HTMLDivElement | null>(null);

  const busy = ops.busy || confirm.removePending;
  const copy = stackConfirmCopy(confirm.kind, title, t);

  return (
    <section className={`detail${tab === "topology" ? " detail-topology" : ""}`}>
      <ChromeCrumbs>
        <Breadcrumbs
          items={[
            {
              label: t("projects.title"),
              node: (
                <Link to="/projects" className="crumb-link">
                  {t("projects.title")}
                </Link>
              ),
            },
            { label: title },
          ]}
        />
      </ChromeCrumbs>
      <header className="detail-header">
        <div className="detail-heading">
          <ProjectDetailHeading
            tab={tab}
            title={title}
            path={path}
            openedAt={project?.openedAt}
          />
        </div>

        <div className="detail-actions">
          <ProjectDetailToolbar
            tab={tab}
            busy={busy}
            onDiff={() => void ops.runDiff()}
            onStatus={() => void ops.runStatus()}
            onConfirm={confirm.request}
            topologyToolbarRef={setTopologyToolbarHost}
          />
        </div>
      </header>

      {tab === "topology" ? (
        <ProjectTopologyPanel
          path={path}
          loadError={topology.error}
          save={topology.save}
          toolbarHost={topologyToolbarHost}
        />
      ) : tab === "config" ? (
        <ProjectConfigPanel path={path} />
      ) : tab === "debug" ? (
        <StackDebugPage stackPath={path} />
      ) : (
        <StackOpsPanel
          title={title}
          path={path}
          openedAt={project?.openedAt ?? null}
          ops={ops}
        />
      )}

      <ConfirmDialog
        open={confirm.kind != null}
        title={copy.title}
        message={copy.message}
        confirmLabel={copy.confirmLabel}
        tone={copy.tone}
        busy={confirm.kind === "remove" ? confirm.removePending : ops.runPending}
        onCancel={() => {
          if (!busy) confirm.cancel();
        }}
        onConfirm={confirm.confirm}
      />

      <VmnetOrphanDialog
        open={ops.orphan.info != null}
        orphanedCidr={ops.orphan.info?.cidr ?? ""}
        suggestedCidr={ops.orphan.suggestedCidr}
        busy={ops.orphan.busy || ops.runPending}
        error={ops.orphan.error}
        onCancel={ops.orphan.dismiss}
        onChoose={(choice) => void ops.orphan.choose(choice)}
      />
    </section>
  );
}
