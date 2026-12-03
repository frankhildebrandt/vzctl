import { describe, expect, it } from "vitest";
import { parseDocument } from "yaml";
import {
  editorYamlSource,
  parseEnvironmentYaml,
  serializeEnvironmentYaml,
} from "@/application/services/yaml";
import { applyRenameVm } from "@/application/commands/mutations";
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

  it("retains the original VM disk spelling, comments and implicit defaults", () => {
    const source = scaffoldFiles({ name: "legacy" }).yaml.replace("vms: {}", [
      "vms:", "    host:", "      from: ubuntu-base", "      dataDisk: 4G # operator",
      "      x-setting: retained # manual", "      networks: [{name: lan, ip: 10.80.0.10}]",
    ].join("\n"));
    const env = parseEnvironmentYaml(source);
    expect(serializeEnvironmentYaml(env, source)).toBe(source);
    const vm = Object.values(env.spec.vms)[0]!;
    vm.disk = "8G";
    const saved = serializeEnvironmentYaml(env, source);
    expect(saved).toContain("dataDisk: 8G # operator");
    expect(saved).toContain("x-setting: retained # manual");
    expect(saved).not.toMatch(/^ +disk:/m);
    expect(parseEnvironmentYaml(saved).spec.vms.host?.disk).toBe("8G");
  });

  it.each([
    ["disk: 4G", "dataDisk: 4G"],
    ["dataDisk: 8G", "disk: 4G"],
  ])("rejects ambiguous VM disk fields (%s, %s)", (first, second) => {
    const source = scaffoldFiles({ name: "legacy" }).yaml.replace("vms: {}", [
      "vms:", "    host:", "      from: ubuntu-base", `      ${first}`, `      ${second}`,
      "      networks: [{ name: lan, ip: 10.80.0.10 }]",
    ].join("\n"));
    expect(() => parseEnvironmentYaml(source)).toThrow(/spec\.vms\.host\.disk: .*disk.*dataDisk/);
  });

  it("keeps a renamed VM's hand-written fields on its original YAML node", () => {
    const { yaml, diagram } = scaffoldFiles({ name: "test" });
    const source = yaml.replace("vms: {}", [
      "vms:", "    host: # primary VM", "      from: ubuntu-base", "      disk: 4G",
      "      networks: [{ name: lan, ip: 10.80.0.10 }]", "      x-setting: retained # manual",
    ].join("\n"));
    const renamed = applyRenameVm({ env: parseEnvironmentYaml(source), diagram }, "host", "web");
    const result = serializeEnvironmentYaml(renamed.env, editorYamlSource(renamed.env));
    expect(result).toContain("x-setting: retained # manual");
    expect(result).toMatch(/web:\s+# primary VM/);
    expect(parseDocument(result).hasIn(["spec", "vms", "host"])).toBe(false);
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
