import {
  editorYamlSource,
  parseDiagramState,
  parseEnvironmentYaml,
  rememberYamlSource,
  serializeDiagramState,
  serializeEnvironmentYaml,
} from "@/application/services/yaml";
import { layoutByNetwork } from "@/diagram/projections/layout";
import type { Environment } from "@/domain/hypernetwork/schema";
import type { DiagramState } from "@/domain/diagram/types";
import { getT } from "@/lib/i18n";

export interface ProjectWriter {
  writeConfig(yaml: string): Promise<unknown>;
  writeDiagram(json: string): Promise<unknown>;
}

/** One source document per editor. Advance the YAML baseline as soon as its PUT succeeds. */
export class ProjectDocument {
  private source?: string;

  load(yaml: string, layout: string | null) {
    const env = parseEnvironmentYaml(yaml);
    const diagram = parseDiagramState(layout);
    this.source = yaml;
    return { env, diagram };
  }

  async save(env: Environment, diagram: DiagramState, writer: ProjectWriter) {
    const yaml = serializeEnvironmentYaml(env, editorYamlSource(env) ?? this.source);
    try {
      await writer.writeConfig(yaml);
    } catch (error) {
      throw new Error(getT()("yaml.saveFailed", { details: message(error) }), { cause: error });
    }
    this.source = yaml;
    rememberYamlSource(env, yaml);
    try {
      await writer.writeDiagram(serializeDiagramState({ ...diagram, nodes: layoutByNetwork(env, diagram.nodes) }));
    } catch (error) {
      throw new Error(getT()("yaml.layoutSaveFailed", { details: message(error) }), { cause: error });
    }
  }
}

function message(error: unknown) {
  return error instanceof Error ? error.message : String(error);
}
