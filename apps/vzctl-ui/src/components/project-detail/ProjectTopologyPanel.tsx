import { lazy, Suspense } from "react";
import { Alert } from "@/components/ui";
import { saveProjectFlexible } from "@/features/persistence/projectIo";
import { runVzctl, parseEnvelope } from "@/lib/vzctl";
import { useT } from "@/lib/i18n";

const TopologyEditor = lazy(() => import("@/features/topology-editor/TopologyEditor").then((module) => ({ default: module.TopologyEditor })));

/** "topology" tab: lazy topology editor, or the config load error. */
export function ProjectTopologyPanel({
  path,
  loadError,
  toolbarHost,
}: {
  path: string;
  loadError: string | null;
  toolbarHost: HTMLDivElement | null;
}) {
  const t = useT();
  if (loadError) {
    return <Alert title={t("stack.topologyLoadFail")}>{loadError}</Alert>;
  }
  return (
    <Suspense fallback={<p>{t("common.loading")}</p>}>
      <TopologyEditor projectPath={path} toolbarHost={toolbarHost}
        save={(env, diagram) => saveProjectFlexible(path, env, diagram)}
        validate={async () => {
          const result = parseEnvelope(await runVzctl(path, "validate"));
          return result.status !== "fail" && (result.exit_code ?? 0) === 0;
        }} />
    </Suspense>
  );
}
