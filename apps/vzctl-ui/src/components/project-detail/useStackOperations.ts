import { useMutation, useQuery, useQueryClient } from "@tanstack/react-query";
import { useEffect, useMemo, useRef, useState } from "react";
import { useApplyProgress } from "@/components/ApplyProgress";
import type { ResultModel } from "@/components/ResultPanel";
import type { VmnetOrphanChoice } from "@/components/VmnetOrphanDialog";
import { useT } from "@/lib/i18n";
import { parseIngressInfo } from "@/lib/ingress";
import { projectKeys, rememberProject } from "@/lib/projects";
import { deriveStackStatus, parseStackInventory } from "@/lib/stackStatus";
import { parseVmnetOrphanError } from "@/lib/vmnetOrphan";
import {
  recoverOrphanByCidrChange,
  requestHostReboot,
} from "@/lib/vmnetOrphanRecovery";
import { queryKeys, runVzctl } from "@/lib/vzctl";
import { activeStackJob, useObservedStackJob } from "./useObservedStackJob";
import type { StackRunRequest } from "./types";
import { useVmnetOrphanState } from "./useVmnetOrphanState";

function isLifecycle(command: StackRunRequest["command"]): boolean {
  return command === "up" || command === "apply" || command === "down";
}

/**
 * Stack operations of the detail page: polled `status`, on-demand `diff`,
 * `up`/`apply`/`down` with live progress, result panel state and vmnet-orphan
 * recovery. All state resets when `path` changes.
 */
export function useStackOperations(path: string, projectId?: string) {
  const t = useT();
  const queryClient = useQueryClient();
  const [result, setResult] = useState<ResultModel>({ kind: "idle", raw: "" });
  const [busyLabel, setBusyLabel] = useState<string | null>(null);
  const progress = useApplyProgress(true);
  const [logOpen, setLogOpen] = useState(false);
  const orphanState = useVmnetOrphanState();
  const { orphan, setOrphan, orphanBusy, setOrphanBusy, setOrphanError, suggestedCidr } =
    orphanState;

  useEffect(() => {
    setResult({ kind: "idle", raw: "" });
    setBusyLabel(t("stack.statusLoading"));
    setLogOpen(false);
    progress.reset();
    // progress.reset is stable enough for path switches; omit from deps.
    // eslint-disable-next-line react-hooks/exhaustive-deps
  }, [path, queryClient]);

  const statusQuery = useQuery({
    queryKey: queryKeys.status(path),
    queryFn: () => runVzctl(path, "status"),
    enabled: Boolean(path),
    refetchInterval: progress.state.active ? 4000 : 8000,
  });

  const observed = useObservedStackJob(path, projectId, statusQuery.data);
  const recordedVisit = useRef<string | null>(null);
  useEffect(() => {
    if (!statusQuery.data || recordedVisit.current === path) return;
    recordedVisit.current = path;
    // Observing another client's running operation must not touch the registry or restart a job.
    if (!activeStackJob(statusQuery.data, path)) {
      void rememberProject(path).then(() => queryClient.invalidateQueries({ queryKey: projectKeys.all }));
    }
  }, [path, queryClient, statusQuery.data]);

  const inventory = useMemo(
    () => parseStackInventory(statusQuery.data ?? (result.kind === "status" ? result.raw : null)),
    [statusQuery.data, result.kind, result.raw],
  );

  const ingress = useMemo(
    () => parseIngressInfo(statusQuery.data ?? (result.kind === "status" ? result.raw : null)),
    [statusQuery.data, result.kind, result.raw],
  );

  const stack = useMemo(
    () =>
      deriveStackStatus({
        inventory,
        applyActive: progress.state.active,
        applyMode: progress.state.mode,
        applyFailed: Boolean(progress.state.finished && progress.state.error),
        t,
      }),
    [
      inventory,
      progress.state.active,
      progress.state.mode,
      progress.state.finished,
      progress.state.error,
      t,
    ],
  );

  const diffQuery = useQuery({
    queryKey: queryKeys.diff(path),
    queryFn: () => runVzctl(path, "diff"),
    enabled: false,
  });

  useEffect(() => {
    if (statusQuery.isLoading) {
      setBusyLabel(t("stack.statusLoading"));
      return;
    }
    if (statusQuery.isError) {
      setBusyLabel(null);
      setResult((previous) => previous.sticky ? previous : { kind: "error", raw: String(statusQuery.error) });
      return;
    }
    if (statusQuery.data) {
      setBusyLabel(null);
      setResult((previous) => previous.sticky ? previous : { kind: "status", raw: statusQuery.data });
    }
  }, [
    statusQuery.isLoading,
    statusQuery.isError,
    statusQuery.error,
    statusQuery.data,
    statusQuery.dataUpdatedAt,
    t,
  ]);

  const mutation = useMutation({
    mutationFn: ({ command, force, purge }: StackRunRequest) =>
      runVzctl(path, command, { force, purge }),
    onMutate: ({ command, purge }) => {
      setResult({ kind: "idle", raw: "" });
      setBusyLabel(purge ? t("apply.busy.down") : t("apply.busy.mode", { mode: command }));
      setOrphan(null);
      setOrphanError(null);
      if (isLifecycle(command)) {
        setLogOpen(true);
        progress.begin(command);
      }
    },
    onSuccess: (_data, { command }) => {
      setBusyLabel(null);
      rememberProject(path);
      if (isLifecycle(command)) {
        progress.end(true);
        setLogOpen(false);
        void queryClient.invalidateQueries({ queryKey: queryKeys.diff(path) });
        void queryClient.invalidateQueries({
          queryKey: queryKeys.status(path),
        });
      }
    },
    onError: (err, { command }) => {
      setBusyLabel(null);
      const info = parseVmnetOrphanError(err);
      if (info && (command === "up" || command === "apply")) {
        setOrphan(info);
        setResult({ kind: "error", raw: String(err), sticky: true });
        progress.end(false);
        setLogOpen(true);
        return;
      }
      setResult({ kind: "error", raw: String(err), sticky: true });
      if (isLifecycle(command)) {
        progress.end(false);
        // Keep log open on failure so the error stays visible.
        setLogOpen(true);
      }
    },
  });

  const busy =
    observed?.active === true ||
    mutation.isPending ||
    statusQuery.isFetching ||
    diffQuery.isFetching ||
    orphanBusy;

  async function runStatus() {
    setBusyLabel(t("stack.statusLoading"));
    try {
      const response = await statusQuery.refetch();
      if (response.error) throw response.error;
      setResult({ kind: "status", raw: response.data ?? "" });
      rememberProject(path);
    } catch (err) {
      setResult({ kind: "error", raw: String(err), sticky: true });
    } finally {
      setBusyLabel(null);
    }
  }

  async function runDiff() {
    setBusyLabel(t("stack.diffLoading"));
    try {
      const response = await diffQuery.refetch();
      if (response.error) throw response.error;
      setResult({ kind: "diff", raw: response.data ?? "" });
      rememberProject(path);
    } catch (err) {
      setResult({ kind: "error", raw: String(err), sticky: true });
    } finally {
      setBusyLabel(null);
    }
  }

  /** After an apply-journal resume/abort: refetch diff/status, clear result. */
  function refreshAfterRecovery() {
    void queryClient.invalidateQueries({ queryKey: queryKeys.diff(path) });
    void queryClient.invalidateQueries({ queryKey: queryKeys.status(path) });
    setResult({ kind: "idle", raw: "" });
  }

  async function chooseOrphanRecovery(choice: VmnetOrphanChoice) {
    if (!orphan) return;
    setOrphanBusy(true);
    setOrphanError(null);
    try {
      if (choice === "reboot") {
        await requestHostReboot();
        setOrphan(null);
        return;
      }
      const recovery = await recoverOrphanByCidrChange(path, orphan, suggestedCidr);
      setOrphan(null);
      setResult({
        kind: "text",
        raw: t("stack.orphanRecovery", {
          old: orphan.cidr,
          new: recovery.newCidr,
          nets: recovery.networkNames.join(", "),
        }),
      });
      mutation.mutate({ command: "up", force: true });
    } catch (err) {
      setOrphanError(String(err));
    } finally {
      setOrphanBusy(false);
    }
  }

  function dismissOrphan() {
    if (!orphanBusy && !mutation.isPending) {
      setOrphan(null);
      setOrphanError(null);
    }
  }

  return {
    result,
    busyLabel,
    busy,
    progress,
    observed,
    logOpen,
    toggleLog: () => setLogOpen((open) => !open),
    closeProgress: () => {
      progress.reset();
      setLogOpen(false);
    },
    statusQuery,
    inventory,
    ingress,
    stack,
    run: (request: StackRunRequest) => { if (!observed?.active) mutation.mutate(request); },
    runPending: mutation.isPending,
    runStatus,
    runDiff,
    refreshAfterRecovery,
    orphan: {
      info: orphan,
      busy: orphanBusy,
      error: orphanState.orphanError,
      suggestedCidr,
      choose: chooseOrphanRecovery,
      dismiss: dismissOrphan,
    },
  };
}

export type StackOperations = ReturnType<typeof useStackOperations>;
