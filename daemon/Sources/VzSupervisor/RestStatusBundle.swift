import Foundation
import VzDaemonKit

enum RestStatusBundle {
    static func build(path: String, jobs: RestJobRunner, rpcVMs: () throws -> JSONValue,
                      inspectStack: ((String) throws -> StackStateRecord)? = nil) throws -> JSONValue {
        var sections: [String: JSONValue] = [:]

        let configURL = RestStackStore.configURL(for: path)
        let configText = (try? String(contentsOf: configURL, encoding: .utf8)) ?? ""
        let healthResult = try? jobs.runSync(arguments: ["stack", "status", "-C", path, "--format", "json"])
        let health = section(healthResult)
        sections["health"] = health
        // Even a degraded report contains the CLI's parsed project identity.
        // An unscoped OIDC query can select a different project on this host.
        let report = health.objectFields?["data"]?.objectFields
        let stack = report?["stack"]?.objectFields
        let canonicalProject = stack?["project"]?.stringValue.flatMap { $0.isEmpty ? nil : $0 }
        let projectName = canonicalProject ?? fallbackProject(from: configText)

        sections["dns"] = section(try? jobs.runSync(arguments: ["dns", "status", "--format", "json"]))
        sections["certs"] = section(try? jobs.runSync(arguments: ["certs", "fingerprint", "--format", "json"]))
        if stack?["oidc"]?.objectFields?["enabled"] == .bool(false) {
            sections["oidc"] = .object([
                "ok": .bool(true), "data": .object(["enabled": .bool(false), "status": .string("disabled")]),
            ])
        } else if let canonicalProject {
            sections["oidc"] = section(try? jobs.runSync(arguments: [
                "oidc", "status", "--format", "json", "--project", canonicalProject,
            ]))
        } else {
            sections["oidc"] = section(nil)
        }
        sections["diff"] = section(try? jobs.runSync(arguments: ["diff", "-C", path, "--format", "json"]))

        let allVMs: [JSONValue]
        let desired: [String]
        let inventoryAvailable: Bool
        if canonicalProject != nil, case let .array(vms)? = report?["vms"] {
            allVMs = vms
            desired = vms.compactMap { $0.objectFields?["name"]?.stringValue }
            inventoryAvailable = desired.count == vms.count
        } else if projectName != nil, let rpc = try? rpcVMs(), case let .array(vms) = rpc {
            allVMs = vms
            desired = desiredVMIds(from: configText)
            inventoryAvailable = !desired.isEmpty
        } else {
            allVMs = []
            desired = []
            inventoryAvailable = false
        }

        var byID: [String: [String: JSONValue]] = [:]
        for vm in allVMs {
            guard case let .object(fields) = vm,
                  let id = stringField(fields, "id") ?? stringField(fields, "vm_id") else { continue }
            byID[id] = fields
        }
        var items: [JSONValue] = []
        var running = 0
        var starting = 0
        var stopping = 0
        var stopped = 0
        var missing = 0
        var other = 0

        for shortId in desired {
            let runtimeId = projectName.map { "\($0)/\(shortId)" } ?? shortId
            let found = byID[runtimeId]
            let state = stringField(found, "state") ?? "missing"
            switch state {
            case "running": running += 1
            case "starting": starting += 1
            case "stopping": stopping += 1
            case "stopped": stopped += 1
            case "missing": missing += 1
            default: other += 1
            }
            var item: [String: JSONValue] = [
                "id": .string(runtimeId),
                "name": .string(shortId),
                "state": .string(state),
                "present": .bool(state != "missing"),
            ]
            item["storage"] = found?["storage"]
            items.append(.object(item))
        }

        let desiredN = desired.count
        let phase = inventoryAvailable ? inventoryPhase(
            desired: desiredN,
            running: running,
            starting: starting,
            stopping: stopping,
            stopped: stopped,
            missing: missing,
            other: other
        ) : "unknown"

        // A legacy stack can still be stopped or recovered when its settings
        // prevent a new apply plan. Only use IDs supplied by the CLI. If the
        // config changed between the two reads, wait for a consistent refresh.
        let statusID = stack?["stack_id"]?.stringValue
        let diffID = sections["diff"]?.objectFields?["data"]?.objectFields?["stack_id"]?.stringValue
        let stackID = statusID != nil && diffID != nil && statusID != diffID ? nil : (statusID ?? diffID)
        sections["apply"] = applySection(stackID: stackID, inspect: inspectStack)

        sections["stack"] = .object([
            "ok": .bool(inventoryAvailable),
            "data": .object([
                "phase": .string(phase),
                "label": .string(phaseLabel(phase)),
                "stack_id": stackID.map(JSONValue.string) ?? .null,
                "project": projectName.map(JSONValue.string) ?? .null,
                "vms": .object([
                    "desired": .number(Double(desiredN)),
                    "running": .number(Double(running)),
                    "starting": .number(Double(starting)),
                    "stopping": .number(Double(stopping)),
                    "stopped": .number(Double(stopped)),
                    "missing": .number(Double(missing)),
                    "other": .number(Double(other)),
                ]),
                "items": .array(items),
            ]),
        ])

        sections["ingress"] = .object([
            "ok": .bool(configText.contains("ingress:")),
            "data": ingressFromConfig(configText, project: projectName),
        ])

        return .object([
            "apiVersion": .string("vzctl.dev/v1"),
            "command": .string("status.bundle"),
            "observed_at": .string(ISO8601DateFormatter().string(from: Date())),
            "status": .string("ok"),
            "sections": .object(sections),
        ])
    }

    /// Replaces the journal and lease of a cached bundle with the current ones.
    static func refreshApply(in bundle: inout [String: JSONValue], inspect: (String) throws -> StackStateRecord) {
        guard case var .object(sections)? = bundle["sections"], case let .object(stack)? = sections["stack"],
              case let .object(data)? = stack["data"], case let .string(stackID)? = data["stack_id"] else { return }
        sections["apply"] = withoutActuallyEscaping(inspect) { applySection(stackID: stackID, inspect: $0) }
        bundle["sections"] = .object(sections)
    }

    /// Reuse the canonical apply state without publishing journal payload/resources.
    /// An unavailable identity or database read must not masquerade as no journal.
    static func applySection(stackID: String?, inspect: ((String) throws -> StackStateRecord)?) -> JSONValue {
        let unavailable: JSONValue = .object(["ok": .bool(false), "data": .null])
        guard let stackID, !stackID.isEmpty, let inspect,
              let state = try? inspect(stackID) else { return unavailable }
        var journal: JSONValue = .null
        if let current = state.journal {
            guard current.stackID == stackID,
                  ["pending", "running", "failed"].contains(current.status) else { return unavailable }
            let mode = current.operationMode.flatMap { ["up", "apply", "down"].contains($0) ? $0 : nil }
            journal = .object([
                "id": .string(current.id), "generation": .number(Double(current.generation)),
                "status": .string(current.status), "step": .string(String(current.step.prefix(128))),
                "mode": mode.map(JSONValue.string) ?? .null,
                "purge": current.purge.map(JSONValue.bool) ?? .null,
                "error": current.error.map { .string(String($0.prefix(4096))) } ?? .null,
                "updated_at": .string(current.updatedAt),
            ])
        }
        return .object(["ok": .bool(true), "data": .object([
            "stack_id": .string(stackID), "journal": journal,
            "lease": state.lease.map { .object([
                "holder": .string(String($0.holder.prefix(256))),
                "expires_at": .string($0.expiresAtText),
            ]) } ?? .null,
        ])])
    }

    private static func section(_ result: (exitCode: Int32, stdout: String, stderr: String)?) -> JSONValue {
        guard let result else {
            return .object([
                "ok": .bool(false),
                "exit_code": .null,
                "data": .null,
                "stderr": .string("unavailable"),
            ])
        }
        return .object([
            "ok": .bool(result.exitCode == 0),
            "exit_code": .number(Double(result.exitCode)),
            "data": decodeJSON(result.stdout) ?? .null,
            "stderr": .string(result.stderr.trimmingCharacters(in: .whitespacesAndNewlines)),
        ])
    }

    private static func decodeJSON(_ text: String) -> JSONValue? {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let data = trimmed.data(using: .utf8) else { return nil }
        return try? JSONDecoder().decode(JSONValue.self, from: data)
    }

    private static func desiredVMIds(from yaml: String) -> [String] {
        var ids: [String] = []
        var seenVMs = false
        for rawLine in yaml.split(separator: "\n") {
            let line = String(rawLine)
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            if trimmed == "vms:" || trimmed.hasPrefix("vms:") {
                seenVMs = true
                continue
            }
            guard seenVMs else { continue }
            // Sibling key at 2-space indent (spec-level) ends the block.
            if line.range(of: #"^[a-zA-Z]"#, options: .regularExpression) != nil {
                break
            }
            if line.range(of: #"^\s{2}[a-zA-Z]"#, options: .regularExpression) != nil,
               !line.hasPrefix("    ")
            {
                break
            }
            if let regex = try? NSRegularExpression(pattern: #"^\s{4}([A-Za-z0-9_-]+):\s*(#.*)?$"#),
               let match = regex.firstMatch(in: line, range: NSRange(line.startIndex..., in: line)),
               let nameRange = Range(match.range(at: 1), in: line)
            {
                ids.append(String(line[nameRange]))
            }
        }
        return ids
    }

    // Best-effort inventory only. Never use a display name to select a project.
    private static func fallbackProject(from yaml: String) -> String? {
        var inSpec = false
        for rawLine in yaml.split(separator: "\n") {
            let line = rawLine.prefix { $0 != "#" }
            if line.first?.isWhitespace == false {
                inSpec = line.trimmingCharacters(in: .whitespaces) == "spec:"
            } else if inSpec, line.hasPrefix("  project:") {
                let value = line.dropFirst("  project:".count).trimmingCharacters(in: .whitespaces)
                    .trimmingCharacters(in: CharacterSet(charactersIn: "\"'"))
                return value.isEmpty ? nil : value
            }
        }
        return nil
    }

    private static func stringField(_ obj: [String: JSONValue]?, _ key: String) -> String? {
        guard let obj, case let .string(value)? = obj[key] else { return nil }
        return value
    }

    private static func inventoryPhase(
        desired: Int,
        running: Int,
        starting: Int,
        stopping: Int,
        stopped: Int,
        missing: Int,
        other: Int
    ) -> String {
        if desired == 0 { return "down" }
        if starting > 0 { return "starting" }
        if stopping > 0 { return "stopping" }
        if running == desired { return "running" }
        if running > 0 { return "partial" }
        if missing == desired || stopped == desired { return "down" }
        if other > 0 { return "failed" }
        return "unknown"
    }

    private static func phaseLabel(_ phase: String) -> String {
        switch phase {
        case "down": return "Down"
        case "starting": return "Starting"
        case "stopping": return "Stopping"
        case "running": return "Up (Running)"
        case "partial": return "Up (Partial)"
        case "failed": return "Failed"
        default: return "Unknown"
        }
    }
}
