import { useQuery } from "@tanstack/react-query";
import { useEffect, useMemo, useState } from "react";
import { api, ApiError, encodeId } from "@/lib/api";
import type { JobResponse } from "@/lib/vzctl";

type ActiveJob = {
  jobId: string;
  projectId: string;
  projectPath: string;
  operation: "apply" | "up" | "down" | "resume" | "abort" | "purge";
  status: "running" | "queued";
};

export function activeStackJob(raw: string | undefined, path: string): ActiveJob | null {
  if (!raw) return null;
  try {
    const job = JSON.parse(raw)?.activeJob;
    if (job?.projectPath === path && typeof job.projectId === "string" && job.projectId &&
        typeof job.jobId === "string" && job.jobId && ["queued", "running"].includes(job.status) &&
        ["apply", "up", "down", "resume", "abort", "purge"].includes(job.operation)) return job;
  } catch { /* Older snapshots may omit job discovery. */ }
  return null;
}

function terminal(job?: JobResponse) {
  return job?.status === "succeeded" || job?.status === "failed";
}

export function useObservedStackJob(path: string, projectId: string | undefined, raw: string | undefined) {
  const announced = useMemo(() => activeStackJob(raw, path), [raw, path]);
  const [last, setLast] = useState<ActiveJob | null>(null);
  const current = announced?.projectId === projectId ? announced : null;
  const target = current ?? (last?.projectId === projectId && last?.projectPath === path ? last : null);
  useEffect(() => {
    // Keep polling the specific accepted ID through its final state after activeJob becomes null.
    if (current) setLast(current);
    else setLast((old) => old?.projectId === projectId && old?.projectPath === path ? old : null);
  }, [path, projectId, current]);
  const query = useQuery({
    queryKey: ["stack-observed-job", path, projectId, target?.jobId],
    enabled: Boolean(target),
    retry: false,
    queryFn: async () => {
      if (!target) throw new Error("Missing job ID");
      const job = await api.get<JobResponse>(`/v1/jobs/${encodeId(target.jobId)}`);
      const expected = { purge: "down", resume: "apply", abort: "apply", up: "up", down: "down", apply: "apply" }[target.operation];
      if (job.jobId !== target.jobId || job.kind !== "stack." + expected ||
          !["running", "queued", "succeeded", "failed"].includes(job.status)) throw new Error("Unexpected supervisor job");
      return job;
    },
    refetchInterval: (entry) => terminal(entry.state.data) ||
      (entry.state.error instanceof ApiError && entry.state.error.status === 404) ? false : 1000,
  });
  const missing = query.error instanceof ApiError && query.error.status === 404;
  return target ? { target, job: query.data, error: query.error, active: !missing && !terminal(query.data) } : null;
}
