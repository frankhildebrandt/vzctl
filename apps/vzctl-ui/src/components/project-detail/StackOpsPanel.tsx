import { ApplyJournalPanel } from "@/components/ApplyJournalPanel";
import { ApplyProgress, ConsoleLog } from "@/components/ApplyProgress";
import { IngressLinksCard } from "@/components/IngressLinks";
import { ResultPanel } from "@/components/ResultPanel";
import { StackStatusCard } from "@/components/StackStatus";
import { ApplyFinishedBanner } from "./ApplyFinishedBanner";
import type { StackOperations } from "./useStackOperations";

/** "ops" tab: status, apply journal, ingress, live progress and results. */
export function StackOpsPanel({
  title,
  path,
  openedAt,
  ops,
}: {
  title: string;
  path: string;
  openedAt: number | null;
  ops: StackOperations;
}) {
  const { progress, statusQuery, stack, ingress, result } = ops;
  return (
    <>
      <StackStatusCard
        title={title}
        path={path}
        openedAt={openedAt}
        phase={stack.phase}
        label={stack.label}
        inventory={stack.inventory}
        loading={statusQuery.isFetching && !stack.inventory}
      />

      <ApplyJournalPanel
        raw={statusQuery.data}
        path={path}
        disabled={progress.state.active}
        onDone={ops.refreshAfterRecovery}
      />

      <IngressLinksCard
        ingress={ingress}
        loading={statusQuery.isLoading && !ingress}
      />

      {progress.state.active ? (
        <ApplyProgress
          visible
          ordered={progress.ordered}
          percent={progress.percent}
          mode={progress.state.mode}
          error={progress.state.error}
        />
      ) : null}

      {progress.state.finished && !progress.state.active ? (
        <ApplyFinishedBanner
          mode={progress.state.mode}
          failed={Boolean(progress.state.error)}
          logOpen={ops.logOpen}
          onToggleLog={ops.toggleLog}
          onClose={ops.closeProgress}
        />
      ) : null}

      {progress.state.active || ops.logOpen ? (
        <ConsoleLog visible lines={progress.state.lines} />
      ) : null}

      {!progress.state.active || result.sticky ? (
        <ResultPanel
          result={result}
          busyLabel={ops.busyLabel}
          stackPath={path}
          onJournalRecovered={ops.refreshAfterRecovery}
        />
      ) : null}
    </>
  );
}
