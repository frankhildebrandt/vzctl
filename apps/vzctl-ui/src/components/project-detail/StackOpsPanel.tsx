import { Card } from "@/components/ui";
import { useT } from "@/lib/i18n";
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
  const t = useT();
  const { observed, progress, statusQuery, stack, ingress, result } = ops;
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

      {observed && (
        <Card title={t("stack.observedJob")} data-testid="stack-observed-job">
          <p><code>{observed.target.jobId}</code> · {observed.target.operation} · {observed.job?.status ?? observed.target.status}</p>
          {!ops.runPending && (
            <>
              {observed.job?.progress && <p>{observed.job.progress.percent}% {observed.job.progress.label}</p>}
              {observed.job?.log?.length ? <pre>{observed.job.log.join("\n")}</pre> : null}
              {(observed.error || observed.job?.error) && <p role="alert">{String(observed.error ?? observed.job?.error)}</p>}
            </>
          )}
        </Card>
      )}

      <ApplyJournalPanel
        raw={statusQuery.data}
        path={path}
        disabled={progress.state.active || observed?.active}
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
