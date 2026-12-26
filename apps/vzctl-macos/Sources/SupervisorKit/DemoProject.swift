import CryptoKit
import Foundation
import Yams

/// One window's copy of the bundled example. The actor has no filesystem or
/// transport dependency, including when a simulated operation is confirmed.
public actor DemoProject: StackOperationsAPI, TopologyFiles {
    public nonisolated let project: SupervisorProject
    private var yaml: String
    private var layout: String
    private var desired: Set<String>
    private var running: [String: Bool]
    private var appliedYAML: String?
    private var lastJob: SupervisorJob?
    private let session = UUID().uuidString

    public init(yaml: String, diagram: String) throws {
        let declaration = try Self.parse(yaml)
        try Self.checkDiagram(diagram)
        let name = declaration.spec.project
        project = SupervisorProject(id: name, path: "/demo/" + name, name: name)
        self.yaml = yaml
        layout = diagram
        desired = declaration.ids
        running = Dictionary(uniqueKeysWithValues: declaration.ids.map { ($0, true) })
        appliedYAML = yaml
    }

    public func config() -> String { yaml }
    public func diagram() -> String? { layout }

    public func write(_ file: ProjectTopologyFiles.File, text: String, expected: String?) throws {
        let current = file == .config ? yaml : layout
        if current.utf8.elementsEqual(text.utf8) { return }
        guard let expected, current.utf8.elementsEqual(expected.utf8) else { throw TopologyWriteError.conflict }
        switch file {
        case .config:
            let declaration = try Self.parse(text)
            desired = declaration.ids
            yaml = text
        case .diagram:
            try Self.checkDiagram(text)
            layout = text
        }
    }

    public func validate() -> Bool { (try? Self.parse(yaml)) != nil }

    public func stackStatus(_ id: String) throws -> StackStatus {
        try checkProject(id)
        let active = running.values.contains(true)
        let items: [[String: Any]] = desired.union(running.keys).sorted().map { id in
            ["id": id, "present": running[id] != nil,
             "state": running[id].map { $0 ? "running" : "stopped" } ?? "missing"]
        }
        let sections: [String: Any] = [
            "stack": ["data": ["phase": active ? "running" : "down", "items": items]],
            "health": ["data": ["summary": ["health": "ok", "checks": active ? "ok" : "skipped"]]],
            "apply": ["ok": true, "data": ["journal": NSNull(), "lease": NSNull()]],
        ]
        return try JSONDecoder().decode(StackStatus.self, from: JSONSerialization.data(withJSONObject: ["sections": sections]))
    }

    public func stackPlan(_ id: String) throws -> StackPlan {
        try checkProject(id)
        var actions: [StackPlan.Action] = []
        for vm in desired.union(running.keys).sorted() {
            let action: String
            if !desired.contains(vm) { action = "remove" }
            else if running[vm] == nil { action = "create" }
            else if running[vm] == false { action = "start" }
            else { continue }
            actions.append(.init(action: action, kind: "vm", name: vm, reason: "Demo · " + vm, breaking: action == "remove"))
        }
        if actions.isEmpty && appliedYAML != yaml {
            actions.append(.init(action: "update", kind: "stack", name: project.name, reason: "hypernetwork.config.yaml", breaking: false))
        }
        return StackPlan(actions: actions)
    }

    public func stackPurgePlan(_ id: String) throws -> StackPurgePlan {
        try checkProject(id)
        func hash(_ text: String) -> String {
            SHA256.hash(data: Data(text.utf8)).map { String(format: "%02x", $0) }.joined()
        }
        let revision = hash(yaml)
        let generation = lastJob?.jobId ?? session
        let actions: [StackPurgePlan.Item] = desired.union(running.keys).sorted().map { vm in
            .init(action: running[vm] == nil ? .keep : .delete, kind: "vm", name: vm, owner: "Demo",
                  reason: running[vm] == nil ? "Already absent" : "Simulated VM and disk",
                  vm_id: vm, instance_id: running[vm] == nil ? nil : "demo-" + String(hash(generation + vm).prefix(12)),
                  state: running[vm].map { $0 ? "running" : "stopped" }, host: nil, path: "/demo/" + vm,
                  cidr: nil, external: nil, read_only: nil)
        }
        return try StackPurgePlan(registryID: id, envelope: .init(
            apiVersion: "vzctl.dev/v1", command: "down", status: "ok", plan_id: hash(generation + revision),
            stack_id: id + ":" + id, config_revision: revision, exit_code: 0, dry_run: true,
            executable: !running.isEmpty, actions: actions, summary: .init(changed: false, actions: actions.count)
        ))
    }

    public func startStackOperation(_ operation: StackOperation, projectID: String, force: Bool,
                                    journalID: String? = nil, purgePlan: StackPurgePlan? = nil) throws -> String {
        try checkProject(projectID)
        switch operation {
        case .apply, .up:
            running = Dictionary(uniqueKeysWithValues: desired.map { ($0, true) })
            appliedYAML = yaml
        case .down:
            running = running.mapValues { _ in false }
        case .purge:
            guard let purgePlan, purgePlan.permitsRemoval(of: projectID),
                  purgePlan.planID == (try stackPurgePlan(projectID)).planID else {
                throw NativeMessage("Löschvorschau erneut laden.", "Reload the purge preview.")
            }
            running.removeAll()
            appliedYAML = nil
        case .abort, .resume:
            throw DemoIssue.noJournal
        case .sourcesUpdate:
            throw DemoIssue.noSources
        }
        let id = "demo-" + UUID().uuidString.lowercased()
        lastJob = SupervisorJob(jobId: id, status: .succeeded, kind: operation.jobKind,
                                progress: .init(percent: 100, label: "Demo"), log: ["Demo · \(operation.rawValue) · \(project.name)"],
                                error: nil, result: nil)
        return id
    }

    public func job(_ id: String) throws -> SupervisorJob {
        guard let lastJob, lastJob.jobId == id else { throw DemoIssue.unknownJob }
        return lastJob
    }

    private func checkProject(_ id: String) throws {
        guard id == project.id else { throw DemoIssue.unknownProject }
    }

    private struct Declaration: Decodable {
        struct Spec: Decodable {
            struct VM: Decodable { let from: String }
            let project: String
            let vms: [String: VM]
        }
        let apiVersion, kind: String
        let spec: Spec
        var ids: Set<String> { Set(spec.vms.keys.map { spec.project + "/" + $0 }) }
    }

    private static func parse(_ yaml: String) throws -> Declaration {
        let doc = try YAMLDecoder().decode(Declaration.self, from: yaml)
        guard doc.apiVersion == "hypernetwork/v1", doc.kind == "Environment",
              !doc.spec.project.isEmpty, !doc.spec.vms.keys.contains("") else { throw DemoIssue.invalidConfig }
        return doc
    }

    private static func checkDiagram(_ json: String) throws {
        guard try JSONSerialization.jsonObject(with: Data(json.utf8)) is [String: Any] else { throw DemoIssue.invalidDiagram }
    }

    private enum DemoIssue: Error { case invalidConfig, invalidDiagram, noJournal, noSources, unknownJob, unknownProject }
}
