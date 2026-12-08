import {
  isMap,
  isScalar,
  isSeq,
  parse,
  parseDocument,
  stringify,
  type Document,
} from "yaml";
import {
  EnvironmentSchema,
  type Environment,
} from "@/domain/hypernetwork/schema";
import {
  DiagramStateSchema,
  emptyDiagramState,
  type DiagramState,
} from "@/domain/diagram/types";
import { getT, type MessageKey } from "@/lib/i18n";
import { catalogs } from "@/lib/i18n/messages";

// Keep the source alongside immutable undo/redo snapshots without adding
// editor metadata to the environment, YAML, or diagram sidecar.
const sources = new WeakMap<Environment, string>();

export function editorYamlSource(env: Environment): string | undefined {
  return sources.get(env);
}

export function rememberYamlSource(env: Environment, yaml: string): void {
  sources.set(env, yaml);
}

export function cloneEditorEnvironment(env: Environment): Environment {
  const copy = structuredClone(env);
  const source = sources.get(env);
  if (source !== undefined) sources.set(copy, source);
  return copy;
}

export function renameYamlResource(env: Environment, group: "vms" | "networks", oldName: string, newName: string) {
  const source = sources.get(env);
  if (!source || oldName === newName) return;
  const doc = parseDocument(source);
  const resources = doc.getIn(["spec", group], true);
  if (!isMap(resources)) return;
  const pair = resources.items.find(pair => isScalar(pair.key) && pair.key.value === oldName);
  if (pair && isScalar(pair.key)) {
    resources.delete(newName);
    pair.key.value = newName;
    sources.set(env, doc.toString({ lineWidth: 100 }));
  }
}

function localizeIssue(message: string): string {
  return message in catalogs.enUS ? getT()(message as MessageKey) : message;
}

export function parseEnvironmentYaml(raw: string): Environment {
  const data = parse(raw) as unknown;
  const result = EnvironmentSchema.safeParse(data);
  if (!result.success) {
    const details = result.error.issues
      .slice(0, 5)
      .map((i) => `${i.path.join(".")}: ${localizeIssue(i.message)}`)
      .join("; ");
    throw new Error(getT()("yaml.invalidConfig", { details }));
  }
  rememberYamlSource(result.data, raw);
  return result.data;
}

/** Canonical object shape (stable key order, empty optionals omitted). */
function orderedEnvironment(env: Environment): Record<string, unknown> {
  return {
    apiVersion: env.apiVersion,
    kind: env.kind,
    metadata: { name: env.metadata.name },
    spec: {
      project: env.spec.project,
      domain: env.spec.domain,
      dns: env.spec.dns,
      images: env.spec.images,
      networks: env.spec.networks,
      routes: env.spec.routes,
      policies: env.spec.policies,
      ...(Object.keys(env.spec.volumes).length > 0
        ? { volumes: env.spec.volumes }
        : {}),
      ...(env.spec.ports.length > 0 ? { ports: env.spec.ports } : {}),
      ...(env.spec.certs !== undefined ? { certs: env.spec.certs } : {}),
      ...(env.spec.ingress !== undefined ? { ingress: env.spec.ingress } : {}),
      ...(env.spec.oidc !== undefined ? { oidc: env.spec.oidc } : {}),
      ...(env.spec.resilience !== undefined
        ? { resilience: env.spec.resilience }
        : {}),
      ...(env.spec.observability !== undefined
        ? { observability: env.spec.observability }
        : {}),
      ...(env.spec.kubernetes !== undefined
        ? { kubernetes: env.spec.kubernetes }
        : {}),
      ...(env.spec.serviceProviders !== undefined ? { serviceProviders: env.spec.serviceProviders } : {}),
      ...(env.spec.serviceClaims !== undefined ? { serviceClaims: env.spec.serviceClaims } : {}),
      vms: env.spec.vms,
    },
  };
}

/**
 * Serializes an environment. With `source` (the YAML text the environment was
 * loaded from), the change is applied to the parsed YAML Document instead:
 * comments, formatting, key order and keys the schema does not know survive
 * the round trip. Without `source` (or if it cannot be parsed) a canonical
 * document with stable key order is written.
 */
export function serializeEnvironmentYaml(env: Environment, source?: string): string {
  const next = orderedEnvironment(env);
  if (source !== undefined) {
    const preserved = applyToSource(source, next);
    if (preserved !== null) return preserved;
  }
  return stringify(next, {
    lineWidth: 100,
  });
}

function applyToSource(source: string, next: Record<string, unknown>): string | null {
  const doc = parseDocument(source);
  if (doc.errors.length > 0 || !isMap(doc.contents)) return null;
  let base: Record<string, unknown>;
  try {
    // Baseline = what the editor saw for this source. Keys present in the
    // baseline but missing in `next` were removed by the user; keys absent
    // from the baseline (unknown to the schema) are left untouched.
    base = orderedEnvironment(EnvironmentSchema.parse(doc.toJS()));
  } catch {
    return null;
  }
  if (deepEqual(base, next)) return source;
  mergeInto(doc, [], base, next);
  return doc.toString({ lineWidth: 100 });
}

type PathKey = string | number;

function isPlainObject(value: unknown): value is Record<string, unknown> {
  return typeof value === "object" && value !== null && !Array.isArray(value);
}

function deepEqual(a: unknown, b: unknown): boolean {
  if (a === b) return true;
  if (Array.isArray(a) && Array.isArray(b)) {
    return a.length === b.length && a.every((item, index) => deepEqual(item, b[index]));
  }
  if (isPlainObject(a) && isPlainObject(b)) {
    const aKeys = Object.keys(a).filter((key) => a[key] !== undefined);
    const bKeys = Object.keys(b).filter((key) => b[key] !== undefined);
    return aKeys.length === bKeys.length && aKeys.every((key) => deepEqual(a[key], b[key]));
  }
  return false;
}

function mergeInto(doc: Document, path: PathKey[], base: unknown, next: unknown): void {
  const node = path.length === 0 ? doc.contents : doc.getIn(path, true);
  if (isPlainObject(next) && isMap(node)) {
    const baseObject = isPlainObject(base) ? base : {};
    for (const [key, value] of Object.entries(next)) {
      if (value === undefined) continue;
      if (deepEqual(baseObject[key], value)) continue;
      // The VM schema accepts the legacy dataDisk spelling as disk. Keep its
      // original scalar (and comments) even when the size is edited.
      const sourceKey = key === "disk" && path.length === 3 && path[0] === "spec" && path[1] === "vms"
        && !node.has("disk") && node.has("dataDisk") ? "dataDisk" : key;
      mergeInto(doc, [...path, sourceKey], baseObject[key], value);
    }
    for (const key of Object.keys(baseObject)) {
      if (baseObject[key] !== undefined && (next[key] === undefined || !(key in next))) {
        doc.deleteIn([...path, key]);
      }
    }
    return;
  }
  if (Array.isArray(next) && isSeq(node)) {
    const baseArray = Array.isArray(base) ? base : [];
    const shared = Math.min(next.length, node.items.length);
    for (let index = 0; index < shared; index += 1) {
      if (!deepEqual(baseArray[index], next[index])) {
        mergeInto(doc, [...path, index], baseArray[index], next[index]);
      }
    }
    for (let index = shared; index < next.length; index += 1) {
      node.add(doc.createNode(next[index]));
    }
    for (let index = node.items.length - 1; index >= next.length; index -= 1) {
      node.delete(index);
    }
    return;
  }
  if (
    isScalar(node)
    && (next === null || typeof next !== "object")
    && typeof node.value === typeof next
  ) {
    // Same scalar kind: keep the node (comments, quoting); replace the value.
    node.value = next;
    return;
  }
  doc.setIn(path, doc.createNode(next));
}

export function parseDiagramState(raw: string | null): DiagramState {
  if (raw === null) return emptyDiagramState();
  try {
    return DiagramStateSchema.parse(JSON.parse(raw));
  } catch {
    throw new Error(getT()("yaml.invalidDiagram"));
  }
}

export function serializeDiagramState(state: DiagramState): string {
  return `${JSON.stringify(state, null, 2)}\n`;
}

export const CONFIG_FILENAME = "hypernetwork.config.yaml";
export const DIAGRAM_RELATIVE_PATH = ".vzctl/diagram.json";

export function configPath(projectDir: string): string {
  return joinPath(projectDir, CONFIG_FILENAME);
}

export function diagramPath(projectDir: string): string {
  return joinPath(projectDir, DIAGRAM_RELATIVE_PATH);
}

function joinPath(base: string, rel: string): string {
  const sep = base.includes("\\") && !base.includes("/") ? "\\" : "/";
  return `${base.replace(/[/\\]+$/, "")}${sep}${rel.replace(/^[/\\]+/, "")}`;
}
