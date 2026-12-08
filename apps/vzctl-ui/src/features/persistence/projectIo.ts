import { getT } from "@/lib/i18n";
import { isDemoMode } from "@/lib/demo";
import { ApiError, api, encodeId } from "@/lib/api";
import { configPath, diagramPath } from "@/application/services/yaml";
import { ProjectDocument } from "./projectDocument";
import type { Environment } from "@/domain/hypernetwork/schema";
import type { DiagramState } from "@/domain/diagram/types";
import { scaffoldFiles } from "@/application/services/scaffold";
import { ensureStackId } from "@/lib/vzctl";

const MEMORY_KEY = "vzctl.ui.topology.memory.v1";

type MemoryEntry = { env: Environment; diagram: DiagramState };

function readMemory(): Map<string, MemoryEntry> {
  if (typeof sessionStorage === "undefined") return new Map();
  try {
    const raw = sessionStorage.getItem(MEMORY_KEY);
    if (!raw) return new Map();
    const obj = JSON.parse(raw) as Record<string, MemoryEntry>;
    return new Map(Object.entries(obj));
  } catch {
    return new Map();
  }
}

function writeMemory(map: Map<string, MemoryEntry>): void {
  if (typeof sessionStorage === "undefined") return;
  const obj = Object.fromEntries(map.entries());
  sessionStorage.setItem(MEMORY_KEY, JSON.stringify(obj));
}

type SaveProject = (env: Environment, diagram: DiagramState) => Promise<void>;
export type LoadedProject = MemoryEntry & { save: SaveProject };

function demoSession(projectDir: string, model: MemoryEntry): LoadedProject {
  return {
    ...model,
    save: async (env, diagram) => {
      const map = readMemory();
      map.set(projectDir, { env, diagram });
      writeMemory(map);
    },
  };
}

function fileWriter(path: string, contentType: string, revision: string | undefined) {
  return async (text: string) => {
    if (!revision) throw new Error(getT()("yaml.updateSupervisor"));
    try {
      const ack = await api.putText<{ ok: boolean; revision: string }>(
        path + "/if-current?revision=" + revision, text, contentType + "; charset=utf-8",
      );
      if (ack?.ok !== true || !/^[0-9a-f]{64}$/.test(ack.revision)) throw new Error(getT()("yaml.noAcknowledgment"));
      revision = ack.revision;
    } catch (error) {
      if (error instanceof ApiError && error.status === 409 && error.code === "conflict") {
        throw new Error(getT()("yaml.conflict"), { cause: error });
      }
      if (error instanceof ApiError && error.status === 404 && error.message === "stack sub-route") {
        throw new Error(getT()("yaml.updateSupervisor"), { cause: error });
      }
      throw error;
    }
  };
}

async function readFile(path: string) {
  const { body, etag } = await api.getTextFile(path);
  return { text: body, revision: etag?.match(/^"([a-f0-9]{64})"$/)?.[1] };
}

function sessionSave(base: string, document: ProjectDocument, configRevision?: string, diagramRevision?: string): SaveProject {
  const writer = {
    writeConfig: fileWriter(base + "/config", "text/yaml", configRevision),
    writeDiagram: fileWriter(base + "/diagram", "application/json", diagramRevision),
  };
  return (env, diagram) => document.save(env, diagram, writer);
}

export async function loadProject(projectDir: string): Promise<LoadedProject> {
  if (isDemoMode()) {
    return demoSession(projectDir, readMemory().get(projectDir) ?? scaffoldFiles({ name: "demo", cidr: "10.80.0.0/24" }));
  }
  const base = `/v1/stacks/${encodeId(await ensureStackId(projectDir))}`;
  const yaml = await readFile(base + "/config");
  let layout: { text: string | null; revision?: string };
  try {
    layout = await readFile(base + "/diagram");
  } catch (error) {
    // Older supervisors used 500/internal for exactly this missing file.
    if (!(error instanceof ApiError) || error.message !== `not found: ${diagramPath(projectDir)}` ||
        !((error.status === 404 && error.code === "not_found") ||
          (error.status === 500 && error.code === "internal"))) throw error;
    layout = { text: null, revision: "missing" };
  }
  const document = new ProjectDocument();
  return {
    ...document.load(yaml.text, layout.text),
    save: sessionSave(base, document, yaml.revision, layout.revision),
  };
}

export async function createProjectFlexible(projectDir: string, name: string): Promise<LoadedProject> {
  const files = scaffoldFiles({ name });
  let project: LoadedProject;
  if (isDemoMode()) {
    project = demoSession(projectDir, files);
  } else {
    const stack = await api.post<{ id: string }>("/v1/stacks", { path: projectDir, name });
    // Claim new files with the same checked writer. A pre-existing project can be opened separately.
    const save = sessionSave(`/v1/stacks/${encodeId(stack.id)}`, new ProjectDocument(), "missing", "missing");
    project = { ...files, save };
  }
  await project.save(files.env, files.diagram);
  return project;
}

export { configPath, diagramPath };
