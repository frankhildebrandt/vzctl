import { describe, expect, it } from "vitest";
import { parseDocument } from "yaml";
import {
  parseEnvironmentYaml,
  serializeEnvironmentYaml,
} from "@/application/services/yaml";
import { scaffoldFiles } from "@/application/services/scaffold";

function sourceWithExtras(): string {
  const base = scaffoldFiles({ name: "lossless" }).yaml;
  const doc = parseDocument(base);
  doc.commentBefore = " managed by hand – keep this header";
  doc.setIn(["spec", "futureFeature"], doc.createNode({ enabled: true, level: 3 }));
  const networks = doc.getIn(["spec", "networks"]) as { items: Array<{ key: { commentBefore?: string } }> };
  networks.items[0]!.key.commentBefore = " primary network";
  return doc.toString().replace("enabled: true", "enabled: true # keep me");
}

describe("lossless topology save", () => {
  it("keeps comments and unknown keys while applying edits", () => {
    const source = sourceWithExtras();
    const env = parseEnvironmentYaml(source);
    const [netName] = Object.keys(env.spec.networks);
    const next = structuredClone(env);
    next.spec.networks[netName!]!.cidr = "10.99.0.0/24";

    const yaml = serializeEnvironmentYaml(next, source);
    expect(yaml).toContain("# managed by hand – keep this header");
    expect(yaml).toContain("# primary network");
    expect(yaml).toContain("enabled: true # keep me");
    expect(yaml).toContain("futureFeature:");
    expect(yaml).toContain("10.99.0.0/24");
    const reparsed = parseEnvironmentYaml(yaml);
    expect(reparsed.spec.networks[netName!]!.cidr).toBe("10.99.0.0/24");
    expect((parseDocument(yaml).toJS() as { spec: { futureFeature: unknown } }).spec.futureFeature)
      .toEqual({ enabled: true, level: 3 });
  });

  it("deletes keys the user removed but not unknown ones", () => {
    const source = sourceWithExtras();
    const env = parseEnvironmentYaml(source);
    const [netName] = Object.keys(env.spec.networks);
    const next = structuredClone(env);
    next.spec.networks.extra = { ...structuredClone(next.spec.networks[netName!]!), cidr: "10.98.0.0/24" };
    const withExtra = serializeEnvironmentYaml(next, source);
    expect(parseEnvironmentYaml(withExtra).spec.networks.extra?.cidr).toBe("10.98.0.0/24");

    const removed = structuredClone(parseEnvironmentYaml(withExtra));
    delete removed.spec.networks.extra;
    const yaml = serializeEnvironmentYaml(removed, withExtra);
    expect(parseEnvironmentYaml(yaml).spec.networks.extra).toBeUndefined();
    expect(yaml).toContain("futureFeature:");
    expect(yaml).toContain("# managed by hand – keep this header");
  });

  it("leaves an unchanged document byte-identical", () => {
    const source = sourceWithExtras();
    expect(serializeEnvironmentYaml(parseEnvironmentYaml(source), source)).toBe(source);
  });

  it("falls back to canonical output for unparsable sources", () => {
    const env = parseEnvironmentYaml(scaffoldFiles({ name: "lossless" }).yaml);
    expect(serializeEnvironmentYaml(env, "spec: [unterminated")).toBe(serializeEnvironmentYaml(env));
  });

  it("localizes schema issues", async () => {
    const { useSettingsStore } = await import("@/store/settingsStore");
    const raw = scaffoldFiles({ name: "lossless" }).yaml.replace(/domain: .*/, "domain: example.com");
    useSettingsStore.setState({ locale: "enUS" });
    expect(() => parseEnvironmentYaml(raw)).toThrow(/Invalid hypernetwork\.config\.yaml: spec\.domain: domain must end with \.vz\.test/);
    useSettingsStore.setState({ locale: "deDE" });
    expect(() => parseEnvironmentYaml(raw)).toThrow(/Ungültige hypernetwork\.config\.yaml: spec\.domain: domain muss auf \.vz\.test enden/);
  });
});
