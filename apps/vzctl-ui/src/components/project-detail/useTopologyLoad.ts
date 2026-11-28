import { useEffect, useState } from "react";
import { loadProjectFlexible } from "@/features/persistence/projectIo";
import { useEditorStore } from "@/store/editorStore";

/**
 * Loads `hypernetwork.config.yaml` (+ diagram) of `path` into the editor
 * store whenever the path changes. Returns the load error, if any.
 */
export function useTopologyLoad(path: string): string | null {
  const [topologyError, setTopologyError] = useState<string | null>(null);
  const loadEditor = useEditorStore((s) => s.load);
  const resetEditor = useEditorStore((s) => s.reset);

  useEffect(() => {
    setTopologyError(null);
    let cancelled = false;
    void (async () => {
      try {
        const { env, diagram } = await loadProjectFlexible(path);
        if (!cancelled) loadEditor(path, env, diagram);
      } catch (err) {
        if (!cancelled) {
          setTopologyError(String(err instanceof Error ? err.message : err));
          resetEditor();
        }
      }
    })();
    return () => {
      cancelled = true;
    };
  }, [path, loadEditor, resetEditor]);

  return topologyError;
}
