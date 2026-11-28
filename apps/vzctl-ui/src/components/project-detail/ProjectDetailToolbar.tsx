import {
  IconApply,
  IconButton,
  IconDiff,
  IconPlay,
  IconPurge,
  IconStatus,
  IconStop,
  IconTrash,
} from "@/components/IconButton";
import { useT } from "@/lib/i18n";
import type { ProjectTab, StackConfirmKind } from "./types";

export function ProjectDetailToolbar({
  tab,
  busy,
  onDiff,
  onStatus,
  onConfirm,
  topologyToolbarRef,
}: {
  tab: ProjectTab;
  busy: boolean;
  onDiff: () => void;
  onStatus: () => void;
  onConfirm: (kind: StackConfirmKind) => void;
  /** Slot the topology editor portals its own toolbar into. */
  topologyToolbarRef: (host: HTMLDivElement | null) => void;
}) {
  const t = useT();
  const removeButton = (
    <IconButton
      label={t("stack.removeFromList")}
      disabled={busy}
      tone="quiet"
      onClick={() => onConfirm("remove")}
    >
      <IconTrash />
    </IconButton>
  );

  if (tab === "ops") {
    return (
      <div
        className="detail-toolbar"
        role="toolbar"
        aria-label={t("stack.toolbarAria")}
      >
        <IconButton
          label={t("stack.diff")}
          showLabel
          disabled={busy}
          tone="quiet"
          onClick={onDiff}
        >
          <IconDiff />
        </IconButton>
        <IconButton
          label={t("stack.up")}
          showLabel
          disabled={busy}
          tone="quiet"
          onClick={() => onConfirm("up")}
        >
          <IconPlay />
        </IconButton>
        <IconButton
          label={t("stack.apply")}
          showLabel
          disabled={busy}
          tone="primary"
          onClick={() => onConfirm("apply")}
        >
          <IconApply />
        </IconButton>
        <IconButton
          label={t("stack.down")}
          showLabel
          disabled={busy}
          tone="danger"
          onClick={() => onConfirm("down")}
        >
          <IconStop />
        </IconButton>
        <IconButton
          label={t("stack.remove")}
          showLabel
          disabled={busy}
          tone="danger"
          onClick={() => onConfirm("purge")}
        >
          <IconPurge />
        </IconButton>
        <IconButton
          label={t("stack.statusBtn")}
          disabled={busy}
          tone="quiet"
          onClick={onStatus}
        >
          <IconStatus />
        </IconButton>
        <span className="toolbar-sep" aria-hidden />
        {removeButton}
      </div>
    );
  }

  if (tab === "config") {
    return (
      <div
        className="detail-toolbar"
        role="toolbar"
        aria-label={t("stack.configToolbarAria")}
      >
        {removeButton}
      </div>
    );
  }

  return (
    <div
      className="detail-toolbar"
      role="toolbar"
      aria-label={t("stack.topologyToolbarAria")}
    >
      <div className="detail-toolbar-slot" ref={topologyToolbarRef} />
      <span className="toolbar-sep" aria-hidden />
      {removeButton}
    </div>
  );
}
