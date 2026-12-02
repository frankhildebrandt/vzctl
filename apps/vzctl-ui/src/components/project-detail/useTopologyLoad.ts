import { useEffect, useState } from "react";
import { loadProject, type LoadedProject } from "@/features/persistence/projectIo";
import { useEditorStore } from "@/store/editorStore";

/**
 * Loads `hypernetwork.config.yaml` (+ diagram) of `path` into the editor
 * store whenever the path changes. Returns the load error, if any.
 */
export function useTopologyLoad(path: string) {
  const [topologyError, setTopologyError] = useState<string | null>(null);
  const [session, setSession] = useState<{ path: string; project: LoadedProject } | null>(null);
  const loadEditor = useEditorStore((s) => s.load);
  const resetEditor = useEditorStore((s) => s.reset);

  useEffect(() => {
    setTopologyError(null);
    let cancelled = false;
    void (async () => {
      try {
        const project = await loadProject(path);
        if (!cancelled) {
          loadEditor(path, project.env, project.diagram);
          setSession({ path, project });
        }
      } catch (err) {
        if (!cancelled) {
          setTopologyError(String(err instanceof Error ? err.message : err));
          setSession(null);
          resetEditor();
        }
      }
    })();
    return () => {
      cancelled = true;
    };
  }, [path, loadEditor, resetEditor]);

  return { error: topologyError, save: session?.path === path ? session.project.save : undefined };
}
