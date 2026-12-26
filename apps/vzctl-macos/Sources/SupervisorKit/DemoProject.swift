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

    public func startStackOperation(_ operation: StackOperation, projectID: String, force: Bool,
                                    journalID: String? = nil) throws -> String {
        try checkProject(projectID)
        switch operation {
        case .apply, .up:
            running = Dictionary(uniqueKeysWithValues: desired.map { ($0, true) })
            appliedYAML = yaml
        case .down:
            running = running.mapValues { _ in false }
        case .purge:
            running.removeAll()
            appliedYAML = nil
        case .abort, .resume:
            throw DemoIssue.noJournal
        case .sourcesUpdate:
            throw DemoIssue.noSources
        }
        let id = "demo-" + UUID().uuidString.lowercased()
        lastJob = SupervisorJob(jobId: id, status: .succeeded, kind: "stack." + operation.rawValue,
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
