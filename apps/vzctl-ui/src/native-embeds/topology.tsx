import { useEffect, useState } from "react";
import { createRoot } from "react-dom/client";
import { ProjectDocument } from "@/features/persistence/projectDocument";
import { TopologyEditor } from "@/features/topology-editor/TopologyEditor";
import { useEditorStore } from "@/store/editorStore";
import { useSettingsStore } from "@/store/settingsStore";
import { getT, useT } from "@/lib/i18n";
import { bind } from "./bridge";
import "../styles.css";
import "./topology.css";

type Reply = Record<string, unknown>;
type Request =
  | { type: "load" | "validate" }
  | { type: "writeConfig" | "writeDiagram"; text: string };

let serial = 0;
let pending: { id: number; resolve: (value: Reply) => void; reject: (error: Error) => void } | undefined;
let hasDraft = false;
let lastReportedChanges = false;

function hasChanges() {
  return hasDraft || useEditorStore.getState().ui.dirty;
}

function reportChanges() {
  const value = hasChanges();
  if (value === lastReportedChanges) return;
  lastReportedChanges = value;
  bridge.send("topology.changes", { value });
}

function onDraftChange(dirty: boolean) {
  hasDraft = dirty;
  reportChanges();
}

const bridge = bind("topology", (type, payload) => {
  if (type === "topology.hasChanges") return hasChanges();
  if (type === "topology.fit") {
    window.dispatchEvent(new Event("vzctl-topology-fit"));
  } else if (type === "topology.reply" && pending && payload.id === pending.id) {
    const { resolve, reject } = pending;
    pending = undefined;
    if (typeof payload.error === "string") reject(new Error(payload.error));
    else resolve(payload);
  }
}, (locale) => {
  useSettingsStore.getState().setLocale(locale);
  const title = getT()("nav.topology");
  document.title = title;
  document.getElementById("toolbar")?.setAttribute("aria-label", title);
}, (theme) => {
  useSettingsStore.setState({ theme });
});

useEditorStore.subscribe(reportChanges);

function request(operation: Request): Promise<Reply> {
  const { type, ...fields } = operation;
  return new Promise((resolve, reject) => {
    if (pending) throw new Error(getT()("topo.fileBusy"));
    const id = ++serial;
    pending = { id, resolve, reject };
    bridge.send("topology." + type, { id, ...fields });
  });
}

const project = new ProjectDocument();
const writer = {
  writeConfig: (text: string) => request({ type: "writeConfig", text }),
  writeDiagram: (text: string) => request({ type: "writeDiagram", text }),
};

function ProjectTopology() {
  const t = useT();
  const [attempt, setAttempt] = useState(0);
  const [failure, setFailure] = useState("");
  const env = useEditorStore(s => s.env);
  useEffect(() => {
    setFailure("");
    void (async () => {
      const { yaml, layout } = await request({ type: "load" });
      if (typeof yaml !== "string" || (layout !== null && typeof layout !== "string")) {
        throw new Error(getT()("topo.fileReadFailed"));
      }
      const { env, diagram } = project.load(yaml, layout);
      useEditorStore.getState().load(bridge.scopeID, env, diagram);
    })().catch((error: Error) => setFailure(error.message));
  }, [attempt]);

  if (failure) return <div role="alert">{failure} <button onClick={() => setAttempt(n => n + 1)}>{t("topo.reload")}</button></div>;
  if (!env) return <p role="status">{t("common.loading")}</p>;
  return <TopologyEditor projectPath={bridge.scopeID} toolbarHost={document.getElementById("toolbar")}
    onDraftChange={onDraftChange}
    save={async (env, diagram) => {
      bridge.send("topology.saving", { value: true });
      try { await project.save(env, diagram, writer); }
      finally { bridge.send("topology.saving", { value: false }); }
    }}
    validate={async () => {
      const { valid } = await request({ type: "validate" });
      if (typeof valid !== "boolean") throw new Error(getT()("topo.validationUnavailable"));
      return valid;
    }} />;
}

bridge.send("ready");
createRoot(document.getElementById("editor")!).render(<ProjectTopology />);
