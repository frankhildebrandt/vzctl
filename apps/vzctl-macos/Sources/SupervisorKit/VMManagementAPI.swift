import Foundation

public struct DeclaredMount: Decodable, Sendable {
    public let source, target: String
    public let readOnly: Bool
}

public struct VMDeclaration: Decodable, Sendable {
    public let revision, from, disk: String
    public let memory: String?
    public let cpus: Int?
    public let mounts: [DeclaredMount]
}

public struct VMConfiguration: Decodable, Sendable {
    public let project: String
    public let images, networks: [String]
    public let volumes: [String: String]
    public let vms: [String: VMDeclaration]
}

public struct VMStack: Sendable {
    public let registry: SupervisorProject
    public let config: VMConfiguration
}

public struct VMMount: Decodable, Identifiable, Sendable {
    public let name, source, target: String
    public let readOnly: Bool
    public var id: String { name }
    private enum CodingKeys: String, CodingKey { case name, source, target, readOnly = "read_only" }
}

public enum VMAction: String, Sendable { case start, stop, restart }

public struct VMUnit: Decodable, Identifiable, Sendable {
    public let name, active, sub: String
    public let description: String?
    public let fragment, unit_file: String?
    public var id: String { name }
}

public struct VMStats: Decodable, Sendable {
    public struct CPU: Decodable, Sendable { public let percent: Double? }
    public struct Memory: Decodable, Sendable { public let used_mib, total_mib: Double? }
    public struct Disk: Decodable, Sendable { public let read_iops, write_iops: Double? }
    public let cpu: CPU
    public let memory: Memory
    public let disk: Disk?
}

public enum VMEditAction: String, Sendable { case create, resources, replace, delete, mount, unmount }

/// The ID and registry entry are supplied separately from editable form fields.
public struct VMEditFields: Encodable, Sendable {
    public var from, memory, disk, network, rootPassword, source, target, tag: String?
    public var cpus, diskGib: Int?
    public var roles: [String]?
    public var readOnly: Bool?
    public init() {}
}

extension SupervisorClient {
    public func vmConfiguration(_ registry: SupervisorProject) async throws -> VMStack {
        let config = try await get("/v1/stacks/\(Self.segment(registry.id))/vm-config", as: VMConfiguration.self)
        return VMStack(registry: registry, config: config)
    }

    /// The registry key and display name can both differ from spec.project.
    /// A namespaced manual VM may also live alongside declared VMs.
    public func vmStack(id: String, in selected: SupervisorProject?) async throws -> VMStack? {
        guard let slash = id.firstIndex(of: "/") else { return nil }
        let namespace = String(id[..<slash])
        if let selected {
            let stack = try await vmConfiguration(selected)
            guard stack.config.project == namespace else { throw SupervisorProtocolError.unexpectedResponse }
            return stack
        }
        var result: VMStack?
        for entry in try await listProjects() {
            let stack = try await vmConfiguration(entry)
            if stack.config.project == namespace {
                guard result == nil else {
                    throw NativeMessage("Mehrere Projekte verwenden diesen VM-Namensraum. Bitte das Projekt öffnen.", "Multiple projects use this VM namespace. Open the project first.")
                }
                result = stack
            }
        }
        return result
    }

    private static func vmPath(_ id: String) -> String { "/v1/vms/" + segment(id) }

    public func lifecycle(_ action: VMAction, id: String) async throws {
        _ = try await request(.post, path: Self.vmPath(id) + "/" + action.rawValue)
    }

    public func mounts(id: String) async throws -> [VMMount] {
        struct Rows: Decodable { let mounts: [VMMount] }
        return try await get(Self.vmPath(id) + "/mounts", as: Rows.self).mounts
    }

    public func serialLog(id: String) async throws -> [String] {
        struct Tail: Decodable { let lines: [String] }
        return try await get(Self.vmPath(id) + "/logs/serial", as: Tail.self).lines
    }

    public func stats(id: String) async throws -> VMStats {
        try await get(Self.vmPath(id) + "/stats", as: VMStats.self)
    }

    public func systemdAvailable(id: String) async throws -> Bool {
        struct Status: Decodable { let available: Bool }
        return try await get(Self.vmPath(id) + "/systemd", as: Status.self).available
    }

    public func units(id: String, type: String) async throws -> [VMUnit] {
        struct Rows: Decodable { let units: [VMUnit] }
        return try await get(Self.vmPath(id) + "/systemd/units?type=" + Self.segment(type) + "&all=1",
                             as: Rows.self).units
    }

    public func unit(id: String, name: String) async throws -> VMUnit {
        struct Detail: Decodable { let unit: VMUnit }
        let detail = try await get(Self.vmPath(id) + "/systemd/units/" + Self.segment(name), as: Detail.self).unit
        guard detail.name == name else { throw SupervisorProtocolError.unexpectedResponse }
        return detail
    }

    public func controlUnit(_ action: VMAction, id: String, name: String) async throws {
        _ = try await request(.post, path: Self.vmPath(id) + "/systemd/units/" + Self.segment(name) + "/" + action.rawValue)
    }

    public func editVM(_ action: VMEditAction, id: String, stack: VMStack?, fields: VMEditFields,
                       present: Bool) async throws -> NativeMessage {
        let parts = id.components(separatedBy: "/")
        guard (1...2).contains(parts.count), parts.allSatisfy(Self.validVMName), let key = parts.last else {
            throw NativeMessage("Ungültiger VM- oder Projektname.", "Invalid VM or project name.")
        }
        let namespace = parts.count == 2 ? parts[0] : nil
        guard stack == nil || stack?.config.project == namespace else { throw SupervisorProtocolError.unexpectedResponse }
        let declaration = stack?.config.vms[key]
        var payload = try JSONSerialization.jsonObject(with: JSONEncoder().encode(fields)) as? [String: Any] ?? [:]
        let path = Self.vmPath(id)
        var saved = false
        if let stack, declaration != nil || action == .create {
            var edit = payload
            edit["action"] = action.rawValue
            edit["revision"] = declaration?.revision
            edit.removeValue(forKey: "diskGib")
            edit.removeValue(forKey: "tag")
            let route = "/v1/stacks/\(Self.segment(stack.registry.id))/vm-config/\(Self.segment(id))"
            guard case let .json(data) = try await request(.patch, path: route, body: JSONSerialization.data(withJSONObject: edit)) else {
                throw SupervisorProtocolError.unexpectedResponse
            }
            let updated = try JSONDecoder().decode(VMConfiguration.self, from: data)
            saved = true
            if !present || action == .create {
                return NativeMessage("In hypernetwork.config.yaml gespeichert. Änderungen über den Stack anwenden.", "Saved in hypernetwork.config.yaml. Apply the stack to activate the changes.")
            }
            if action == .mount {
                guard let source = fields.source, let volume = updated.volumes[source], volume.hasPrefix("/") else {
                    throw NativeMessage("Deklaration gespeichert. Der Supervisor lieferte keinen aufgelösten Volume-Pfad.", "Declaration saved. The supervisor did not return a resolved volume path.")
                }
                payload["source"] = volume
                payload["tag"] = source
            }
        } else if namespace != nil {
            // A form can outlive a registry refresh. Never silently mutate a
            // runtime bundle that has since become managed by a declaration.
            let latest = try await vmStack(id: id, in: stack?.registry)
            if action == .create, latest != nil {
                throw NativeMessage("Dieses Projekt ist registriert. Bitte in der Seitenleiste öffnen und die VM dort anlegen.", "This project is registered. Open it in the sidebar and create the VM there.")
            }
            if latest?.config.vms[key] != nil {
                throw NativeMessage("Die Projektzuordnung hat sich geändert. Bitte den Editor erneut öffnen.", "The project assignment changed. Reopen the editor.")
            }
        }

        do {
            switch action {
            case .create, .replace:
                if action == .replace {
                    if !saved {
                        try await checkCreation(id: id, namespace: namespace, fields: payload)
                    }
                    _ = try await request(.delete, path: path)
                    if saved { return NativeMessage("Deklaration gespeichert und altes Bundle entfernt. Der nächste Stack-Apply erstellt die VM neu.", "Declaration saved and old bundle removed. The next stack apply will recreate the VM.") }
                }
                do {
                    try await createRuntime(id: id, namespace: namespace, fields: payload)
                } catch where action == .replace {
                    throw NativeMessage("Das alte Bundle wurde entfernt. Neu anlegen ist fehlgeschlagen.", "The old bundle was removed. Recreation failed.").appending(NativeMessage(error))
                }
            case .delete:
                _ = try await request(.delete, path: path)
            case .resources:
                let reply = try await request(.patch, path: path, body: JSONSerialization.data(withJSONObject: payload))
                if case let .json(data) = reply,
                   (try JSONSerialization.jsonObject(with: data) as? [String: Any])?["restart_required"] as? Bool == true {
                    return NativeMessage("Ressourcen gespeichert. Die Änderung wird beim nächsten VM-Start wirksam.", "Resources saved. The change takes effect the next time the VM starts.")
                }
            case .mount:
                _ = try await request(.post, path: path + "/mounts", body: JSONSerialization.data(withJSONObject: payload))
            case .unmount:
                guard let tag = fields.tag else { throw SupervisorProtocolError.unexpectedResponse }
                // Desired and live mounts may have drifted. Do not remove a
                // different binding with the same tag.
                if saved {
                    guard let live = try await mounts(id: id).first(where: { $0.name == tag }) else {
                        return NativeMessage("Mount aus hypernetwork.config.yaml entfernt.", "Mount removed from hypernetwork.config.yaml.")
                    }
                    guard live.target == fields.target else { throw NativeMessage("Der aktive Mount hat ein anderes Ziel.", "The active mount has a different target.") }
                }
                _ = try await request(.delete, path: path + "/mounts/" + Self.segment(tag))
            }
        } catch where saved {
            throw NativeMessage("hypernetwork.config.yaml wurde gespeichert. Laufzeitänderung fehlgeschlagen.", "hypernetwork.config.yaml was saved. The runtime change failed.").appending(NativeMessage(error))
        }
        return saved ? NativeMessage("Konfiguration und VM aktualisiert.", "Configuration and VM updated.") : NativeMessage("VM aktualisiert.", "VM updated.")
    }

    public static func validVMName(_ name: String) -> Bool {
        name.wholeMatch(of: /[A-Za-z0-9][A-Za-z0-9._-]{0,62}/) != nil
    }

    private func createRuntime(id: String, namespace: String?, fields: [String: Any]) async throws {
        var body = fields
        body["id"] = id
        body["project"] = namespace
        _ = try await request(.post, path: "/v1/vms", body: JSONSerialization.data(withJSONObject: body))
    }

    private func checkCreation(id: String, namespace: String?, fields: [String: Any]) async throws {
        var body = fields
        body["id"] = id
        body["project"] = namespace
        guard case let .json(data) = try await request(.post, path: Self.vmPath(id) + "/check-replacement",
                                                       body: JSONSerialization.data(withJSONObject: body)),
              (try JSONSerialization.jsonObject(with: data) as? [String: Any])?["vm_id"] as? String == id else {
            throw NativeMessage("Die geprüfte Ersatz-VM hat eine andere ID.", "The validated replacement VM has a different ID.")
        }
    }
}
