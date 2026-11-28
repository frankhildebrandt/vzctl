import { useNavigate } from "@tanstack/react-router";
import { useMutation, useQueryClient } from "@tanstack/react-query";
import { useState } from "react";
import { forgetProject, projectKeys } from "@/lib/projects";
import type { StackConfirmKind, StackRunRequest } from "./types";

/**
 * Confirm-modal flow for stack actions. Lifecycle commands are handed to
 * `run`; "remove" forgets the project and navigates back to the list.
 */
export function useStackConfirm(path: string, run: (request: StackRunRequest) => void) {
  const navigate = useNavigate({ from: "/env" });
  const queryClient = useQueryClient();
  const [kind, setKind] = useState<StackConfirmKind | null>(null);

  const removeMutation = useMutation({
    mutationFn: async () => forgetProject(path),
    onSuccess: async () => {
      setKind(null);
      await queryClient.invalidateQueries({ queryKey: projectKeys.all });
      await navigate({ to: "/projects" });
    },
  });

  function confirm() {
    if (kind === "up") run({ command: "up", force: true });
    else if (kind === "apply") run({ command: "apply", force: true });
    else if (kind === "down") run({ command: "down" });
    else if (kind === "purge") run({ command: "down", purge: true });
    else if (kind === "remove") removeMutation.mutate();
    if (kind !== "remove") setKind(null);
  }

  return {
    kind,
    request: setKind,
    cancel: () => setKind(null),
    confirm,
    removePending: removeMutation.isPending,
  };
}
