import {
  useCallback,
  useEffect,
  useLayoutEffect,
  useRef,
  useState,
} from "react";
import { createPortal } from "react-dom";
import type { Dnd, Graph } from "@antv/x6";
import { TopologyCanvas } from "@/features/topology-editor/TopologyCanvas";
import { TopologyPalette } from "@/features/topology-editor/TopologyPalette";
import { TopologyInspector } from "@/features/topology-editor/TopologyInspector";
import {
  TopologyContextMenu,
  type ContextMenuState,
} from "@/features/topology-editor/TopologyContextMenu";
import { useEditorStore } from "@/store/editorStore";
import { ConfirmDialog } from "@/components/ConfirmDialog";
import type { SelectionState } from "@/application/commands/mutations";
import type { Environment } from "@/domain/hypernetwork/schema";
import type { DiagramState } from "@/domain/diagram/types";
import { layoutByNetwork } from "@/diagram/projections/layout";
import { findNetworkAtPoint } from "@/diagram/projections/projectToGraph";
import {
  createPalettePreviewNode,
  paletteNameBase,
  paletteRoles,
} from "@/diagram/interactions/paletteDnd";
import type { PaletteKind } from "@/features/topology-editor/PaletteIcons";
import {
  IconButton,
  IconFit,
  IconLayout,
  IconRedo,
  IconSave,
  IconUndo,
} from "@/components/IconButton";
import { Alert } from "@/components/ui";
import { useT } from "@/lib/i18n";

type Props = {
  projectPath: string;
  save: (env: Environment, diagram: DiagramState) => Promise<void>;
  validate: () => Promise<boolean>;
  onDraftChange?: (dirty: boolean) => void;
  toolbarHost?: HTMLElement | null;
};

export function TopologyEditor({ projectPath, toolbarHost, save, validate, onDraftChange }: Props) {
  const t = useT();
  const graphRef = useRef<Graph | null>(null);
  const pickerRef = useRef<HTMLSelectElement>(null);
  const dndRef = useRef<Dnd | null>(null);
  const env = useEditorStore((s) => s.env);
  const diagram = useEditorStore((s) => s.diagram);
  const dirty = useEditorStore((s) => s.ui.dirty);
  const lastError = useEditorStore((s) => s.ui.lastError);
  const connectionHint = useEditorStore((s) => s.ui.connectionHint);
  const createNetwork = useEditorStore((s) => s.createNetwork);
  const createVm = useEditorStore((s) => s.createVm);
  const deleteSelection = useEditorStore((s) => s.deleteSelection);
  const selection = useEditorStore((s) => s.selection);
  const setSelection = useEditorStore((s) => s.setSelection);
  const undo = useEditorStore((s) => s.undo);
  const redo = useEditorStore((s) => s.redo);
  const markSaved = useEditorStore((s) => s.markSaved);
  const setLastError = useEditorStore((s) => s.setLastError);
  const replaceDiagram = useEditorStore((s) => s.replaceDiagram);
  const validation = useEditorStore((s) => s.validation);
  const pastLen = useEditorStore((s) => s.past.length);
  const futureLen = useEditorStore((s) => s.future.length);

  const [pendingDelete, setPendingDelete] = useState<{ items: string; perform: () => void } | null>(null);
  const confirmDelete = (items: string, perform: () => void) => setPendingDelete({ items, perform });
  const [policyDraft, setPolicyDraft] = useState(false);
  const [nameDraft, setNameDraft] = useState(false);
  const hasDraft = policyDraft || nameDraft;
  useLayoutEffect(() => onDraftChange?.(hasDraft), [onDraftChange, hasDraft]);

  const [busy, setBusy] = useState<string | null>(null);
  const [validateMsg, setValidateMsg] = useState<string | null>(null);
  const [contextMenu, setContextMenu] = useState<ContextMenuState | null>(
    null,
  );
  const [graphReady, setGraphReady] = useState(0);
  const [pendingSelection, setPendingSelection] = useState<SelectionState | null>(null);

  function focusInspectorName() {
    const input = pickerRef.current?.closest("aside")?.querySelector<HTMLInputElement>("input[data-topology-name]");
    input?.focus();
    input?.select();
  }

  const selectElements = (next: SelectionState) => {
    const current = useEditorStore.getState().selection;
    if (hasDraft) {
      // A context click can target the element whose form is already open.
      if (next.nodeIds.length === 1 && next.nodeIds[0] === current.nodeIds[0] && !next.edgeIds.length) return true;
      setPendingSelection(next);
      return false;
    }
    setSelection(next);
    return true;
  };

  const finishSelection = (discard: boolean) => {
    if (discard && pendingSelection) {
      setSelection(pendingSelection);
      setLastError(null);
    }
    setPendingSelection(null);
    pickerRef.current?.focus();
  };

  // X6 also changes its own selection on pointer input. Reflect the accepted
  // store selection after projection, including while a draft decision is open.
  useEffect(() => {
    graphRef.current?.resetSelection([...selection.nodeIds, ...selection.edgeIds], { fromEditor: true });
  }, [selection, env, graphReady, pendingSelection]);

  const fitOnceForPath = useRef<string | null>(null);

  useEffect(() => {
    fitOnceForPath.current = null;
  }, [projectPath]);

  useEffect(() => {
    const graph = graphRef.current;
    if (!env || !graph || graphReady === 0) return;
    if (fitOnceForPath.current === projectPath) return;
    fitOnceForPath.current = projectPath;
    requestAnimationFrame(() => {
      if (graph.container.isConnected) graph.zoomToFit({ padding: 32, maxScale: 1.2 });
    });
  }, [env, projectPath, diagram, graphReady]);

  const uniqueName = useCallback(
    (base: string, existing: Set<string>) => {
      if (!existing.has(base)) return base;
      let i = 2;
      while (existing.has(`${base}-${i}`)) i += 1;
      return `${base}-${i}`;
    },
    [],
  );

  const materializeAt = useCallback(
    (kind: PaletteKind, x: number, y: number) => {
      if (!env) return;
      if (kind === "network") {
        const name = uniqueName(
          "net",
          new Set(Object.keys(env.spec.networks)),
        );
        const octet = 80 + Object.keys(env.spec.networks).length * 10;
        createNetwork(name, `10.${octet}.0.0/24`, "shared", { x, y });
        return;
      }
      const name = uniqueName(
        paletteNameBase(kind),
        new Set(Object.keys(env.spec.vms)),
      );
      const graph = graphRef.current;
      const networkName = graph
        ? (findNetworkAtPoint(graph, x + 100, y + 50) ?? undefined)
        : undefined;
      createVm(name, {
        roles: paletteRoles(kind),
        networkName,
        position: { x, y },
      });
    },
    [env, createNetwork, createVm, uniqueName],
  );

  const createAtCenter = useCallback(
    (kind: PaletteKind) => {
      const graph = graphRef.current;
      if (!graph) {
        materializeAt(kind, 200, 200);
        return;
      }
      const area = graph.container.getBoundingClientRect();
      const local = graph.clientToLocal(
        area.left + area.width / 2,
        area.top + area.height / 2,
      );
      materializeAt(kind, local.x - 110, local.y - 60);
    },
    [materializeAt],
  );

  const onPaletteDragStart = useCallback(
    (kind: PaletteKind, event: MouseEvent) => {
      const graph = graphRef.current;
      const dnd = dndRef.current;
      if (!graph || !dnd) return;
      const preview = createPalettePreviewNode(graph, kind);
      dnd.start(preview, event);
    },
    [],
  );

  const onContextAdd = useCallback(
    (kind: PaletteKind) => {
      if (!contextMenu) return;
      materializeAt(kind, contextMenu.localX - 100, contextMenu.localY - 50);
    },
    [contextMenu, materializeAt],
  );

  const onContextDelete = useCallback(() => {
    const { nodeIds, edgeIds } = useEditorStore.getState().selection;
    const ids = [...nodeIds, ...edgeIds].filter(id => /^(vm|net|attach|route):/.test(id));
    if (ids.length) setPendingDelete({ items: ids.join(", "), perform: () => {
      setSelection({ nodeIds, edgeIds });
      deleteSelection();
    } });
  }, [setSelection, deleteSelection]);

  const onContextEdit = () => {
    if (!contextMenu) return;
    if (contextMenu.cellId?.startsWith("igw:")) {
      if (!selectElements({ nodeIds: [`net:${contextMenu.cellId.slice(4)}`], edgeIds: [] })) return;
    }
    requestAnimationFrame(focusInspectorName);
  };

  const onSave = async () => {
    const nameInput = pickerRef.current?.closest("aside")?.querySelector<HTMLInputElement>("input[data-topology-name]");
    // Retry an uncommitted rename even when the field already lost focus.
    if (nameDraft && nameInput) {
      nameInput.focus();
      nameInput.blur();
    }
    const snapshot = useEditorStore.getState();
    const { env, diagram } = snapshot;
    if (!env || snapshot.projectPath !== projectPath) return;
    if (nameDraft && nameInput?.value.trim() && snapshot.ui.lastError) return;
    if (policyDraft) { setLastError(t("topo.applyDraft")); return; }
    setBusy(t("topo.saveBusy"));
    setValidateMsg(null);
    try {
      await save(env, diagram);
      const current = useEditorStore.getState();
      if (current.projectPath !== projectPath) return;
      if (env === current.env && diagram === current.diagram) {
        markSaved();
        setLastError(null);
      }
      try {
        if (!await validate()) {
          setValidateMsg(t("topo.savedValidateFail"));
        } else {
          setValidateMsg(t("topo.savedValidated"));
        }
      } catch {
        setValidateMsg(t("topo.savedNoValidate"));
      }
    } catch (err) {
      const current = useEditorStore.getState();
      if (current.projectPath === projectPath) current.setSaveError(err instanceof Error ? err.message : String(err));
    } finally {
      setBusy(null);
    }
  };

  const onAutoLayout = () => {
    if (!env) return;
    const nodes = layoutByNetwork(env);
    replaceDiagram({
      ...diagram,
      nodes: { ...diagram.nodes, ...nodes },
    });
  };

  const onFit = () => {
    graphRef.current?.zoomToFit({ padding: 32, maxScale: 1.2 });
  };

  useEffect(() => {
    const fit = () => requestAnimationFrame(onFit);
    window.addEventListener("vzctl-topology-fit", fit);
    return () => window.removeEventListener("vzctl-topology-fit", fit);
  }, []);

  const errorCount = validation.filter((v) => v.severity === "error").length;
  const saveLabel = busy ?? (dirty ? t("topo.saveDirty") : t("topo.save"));
  const showHints = validation.length > 0 || Boolean(validateMsg);

  const toolbar = (
    <>
      <IconButton
        label={saveLabel}
        showLabel
        disabled={Boolean(busy)}
        tone="primary"
        onClick={() => void onSave()}
      >
        <IconSave />
      </IconButton>
      <IconButton
        label={t("topo.undo")}
        showLabel
        disabled={hasDraft || pastLen === 0}
        tone="quiet"
        onClick={() => undo()}
      >
        <IconUndo />
      </IconButton>
      <IconButton
        label={t("topo.redo")}
        showLabel
        disabled={hasDraft || futureLen === 0}
        tone="quiet"
        onClick={() => redo()}
      >
        <IconRedo />
      </IconButton>
      <IconButton label={t("topo.fitView")} showLabel tone="quiet" onClick={onFit}>
        <IconFit />
      </IconButton>
      <IconButton
        label={t("topo.autoLayout")}
        showLabel
        tone="quiet"
        onClick={onAutoLayout}
      >
        <IconLayout />
      </IconButton>
      {showHints ? (
        <span
          className={`topology-toolbar-meta${errorCount > 0 ? " has-errors" : ""}`}
          aria-live="polite"
        >
          {errorCount > 0
            ? t("topo.errorsCount", { n: errorCount })
            : validation.length > 0
              ? t("topo.hintsCount", { n: validation.length })
              : null}
          {validateMsg
            ? `${validation.length > 0 || errorCount > 0 ? " · " : ""}${validateMsg}`
            : null}
        </span>
      ) : null}
    </>
  );

  return (
    <div className="topology-editor">
      {toolbarHost ? createPortal(toolbar, toolbarHost) : null}
      {lastError ? (
        <Alert className="topology-banner">{lastError}</Alert>
      ) : null}
      {connectionHint ? (
        <div className="topology-banner warn" role="status">
          {t(connectionHint.key, connectionHint.params)}
        </div>
      ) : null}
      <div className="topology-body">
        <TopologyPalette
          onClickCreate={createAtCenter}
          onDragStart={onPaletteDragStart}
        />
        <TopologyCanvas
          onReady={(g, dnd) => {
            graphRef.current = g;
            dndRef.current = dnd;
            setGraphReady((n) => n + 1);
          }}
          onPaletteMaterialize={materializeAt}
          hasDraft={hasDraft}
          onSelect={selectElements}
          onDelete={onContextDelete}
          onContextMenu={setContextMenu}
        />
        <TopologyInspector
          pickerRef={pickerRef}
          onEditName={focusInspectorName}
          onSelect={selectElements}
          confirmDelete={confirmDelete}
          onPolicyDraft={setPolicyDraft}
          onNameDraft={setNameDraft}
        />
      </div>
      <ConfirmDialog open={pendingSelection !== null} title={t("topo.discardTitle")}
        message={t("topo.discardEdits")} confirmLabel={t("topo.discard")}
        onCancel={() => finishSelection(false)} onConfirm={() => finishSelection(true)} />
      <ConfirmDialog open={pendingDelete !== null} title={t("common.delete")}
        message={t("topo.confirmDeleteItems", { items: pendingDelete?.items ?? "" })}
        onCancel={() => setPendingDelete(null)}
        onConfirm={() => { pendingDelete?.perform(); setPendingDelete(null); }} />
      <TopologyContextMenu
        menu={contextMenu}
        onClose={() => setContextMenu(null)}
        onAdd={onContextAdd}
        onDelete={onContextDelete}
        onEdit={onContextEdit}
      />
    </div>
  );
}
