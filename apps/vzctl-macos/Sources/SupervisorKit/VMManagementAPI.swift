import Darwin
import Foundation

public struct DeclaredMount: Decodable, Sendable {
    public let source, target: String
    public let readOnly: Bool
}

public struct VMDeclaration: Decodable, Sendable {
    public let revision, from, disk: String
    public let memory: String?
    public let cpus: Int?
    public let graphics: Bool?
    public let mounts: [DeclaredMount]
}

public struct VMConfiguration: Decodable, Sendable {
    public let project: String
    public let images, networks: [String]
    /// Includes Docker bridges, which are excluded from the single-NIC editor.
    public let declaredNetworks: [String]?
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
    public var graphics: Bool?
    public init() {}

    /// Stack disks are whole GiB or TiB and must fit a signed file offset.
    public static func acceptsDisk(_ text: String) -> Bool {
        guard let match = text.wholeMatch(of: /([1-9][0-9]*)([GTgt])[Ii]?[Bb]?/),
              let size = UInt64(match.1) else { return false }
        let shift = match.2.lowercased() == "t" ? 40 : 30
        return size <= UInt64(Int64.max) >> shift
    }

    /// Stack spelling and CLI size limits. A bare integer is in MiB.
    public static func acceptsMemory(_ text: String) -> Bool {
        guard let match = text.wholeMatch(of: /([1-9][0-9]*)([MGT]i?B?|[mgt]i?b?)?/),
              let size = UInt64(match.1) else { return false }
        let unit = match.2?.lowercased().first
        let shift = unit == "t" ? 20 : unit == "g" ? 10 : 0
        return size <= UInt64.max >> shift && size << shift >= 256
    }
}

/// Polling continues while the sheet is open. Capture the original declaration
/// and instance here so a later refresh cannot change what the user confirms.
public struct VMRemovalConfirmation: Identifiable, Sendable {
    public enum Action: Sendable { case delete, unmount(tag: String, target: String) }

    public let id = UUID()
    public let action: Action
    public let vmID: String
    private let stack: VMStack?
    private let present: Bool
    private let instanceID: String?

    public init(action: Action, stack: VMStack?, inspection: VMInspection) {
        self.action = action
        self.stack = stack
        vmID = inspection.vm.id
        present = inspection.vm.present
        instanceID = inspection.instanceID
    }

    public func submit(using client: SupervisorClient) async throws -> NativeMessage {
        var fields = VMEditFields()
        let edit: VMEditAction
        switch action {
        case .delete: edit = .delete
        case .unmount(let tag, let target):
            edit = .unmount
            fields.tag = tag
            fields.target = target
        }
        return try await client.editVM(edit, id: vmID, stack: stack, fields: fields, present: present, expectedInstanceID: instanceID)
    }
}

extension SupervisorClient {
    public func vmConfiguration(_ registry: SupervisorProject) async throws -> VMStack {
        let config = try await get("/v1/stacks/\(Self.segment(registry.id))/vm-config", as: VMConfiguration.self)
        return VMStack(registry: registry, config: config)
    }

    /// The registry key and display name can both differ from spec.project.
    /// A namespaced manual VM may also live alongside declared VMs. An unreadable
    /// project, e.g. a deleted folder, only matters when no other one matches.
    public func vmStack(id: String, in selected: SupervisorProject?) async throws -> VMStack? {
        guard let slash = id.firstIndex(of: "/") else { return nil }
        let namespace = String(id[..<slash])
        if let selected {
            let stack = try await vmConfiguration(selected)
            guard stack.config.project == namespace else { throw SupervisorProtocolError.unexpectedResponse }
            return stack
        }
        var result: VMStack?
        var unreadable: SupervisorAPIError?
        for entry in try await listProjects() {
            let stack: VMStack
            do { stack = try await vmConfiguration(entry) }
            catch let error as SupervisorAPIError { unreadable = error; continue }
            if stack.config.project == namespace {
                guard result == nil else {
                    throw NativeMessage("Mehrere Projekte verwenden diesen VM-Namensraum. Bitte das Projekt öffnen.", "Multiple projects use this VM namespace. Open the project first.")
                }
                result = stack
            }
        }
        if result == nil, let unreadable { throw unreadable }
        return result
    }

    private static func vmPath(_ id: String) -> String { "/v1/vms/" + segment(id) }

    public func lifecycle(_ action: VMAction, id: String) async throws {
        do {
            _ = try await request(.post, path: Self.vmPath(id) + "/" + action.rawValue)
        } catch {
            throw await missingVolume(of: id) ?? error
        }
    }

    /// Explains a refused action when the VM's disks are out of reach.
    private func missingVolume(of id: String) async -> NativeMessage? {
        try? await inspectVM(id).vm.storage?.remedy
    }

    public func openDisplay(id: String) async throws {
        struct Display: Decodable { let opened: Bool; let vm_id: String }
        guard case let .json(data) = try await request(.post, path: Self.vmPath(id) + "/display") else {
            throw SupervisorProtocolError.unexpectedResponse
        }
        let display = try JSONDecoder().decode(Display.self, from: data)
        guard display.opened, display.vm_id == id else { throw SupervisorProtocolError.unexpectedResponse }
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
                       present: Bool, expectedInstanceID: String? = nil) async throws -> NativeMessage {
        let parts = id.components(separatedBy: "/")
        guard (1...2).contains(parts.count), parts.allSatisfy(Self.validVMName), let key = parts.last else {
            throw NativeMessage("Ungültiger VM- oder Projektname.", "Invalid VM or project name.")
        }
        let namespace = parts.count == 2 ? parts[0] : nil
        guard stack == nil || stack?.config.project == namespace else { throw SupervisorProtocolError.unexpectedResponse }
        let declaration = stack?.config.vms[key]
        let removal = action == .delete || action == .unmount
        if removal && !present && declaration == nil { throw SupervisorProtocolError.unexpectedResponse }
        var payload = try JSONSerialization.jsonObject(with: JSONEncoder().encode(fields)) as? [String: Any] ?? [:]
        let path = Self.vmPath(id)
        var saved = false
        if let stack, declaration != nil || action == .create {
            // Check before touching the declaration. Its revision protects
            // the YAML, but does not identify a bundle recreated under the same ID.
            if removal {
                try await checkRemovalTarget(id: id, present: present, instanceID: expectedInstanceID)
                if present, action == .unmount { _ = try await matchingMount(id: id, fields: fields) }
            }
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
            if action == .replace {
                try Self.checkReplacementCommand(data, command: "stack.vm.edit")
                guard updated.project == namespace, updated.vms[key] != nil else { throw SupervisorProtocolError.unexpectedResponse }
            }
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
            // A config edit or ownership lookup may have taken time.
            if removal { try await checkRemovalTarget(id: id, present: present, instanceID: expectedInstanceID) }
            switch action {
            case .create, .replace:
                if action == .replace {
                    if !saved {
                        try await checkCreation(id: id, namespace: namespace, fields: payload)
                    }
                    let instanceID = try await stopForReplacement(id: id, expectedInstanceID: expectedInstanceID)
                    let deletion = try await request(.post, path: path + "/delete-for-replacement",
                                                     body: JSONEncoder().encode(["instance_id": instanceID]))
                    let receipt = try Self.replacementReply(deletion, command: "vm.delete-for-replacement", id: id)
                    guard receipt.vm.deleted == true, receipt.identity?.instance_id == instanceID else {
                        throw SupervisorProtocolError.unexpectedResponse
                    }
                    if saved { return NativeMessage("Deklaration gespeichert und altes Bundle entfernt. Der nächste Stack-Apply erstellt die VM neu.", "Declaration saved and old bundle removed. The next stack apply will recreate the VM.") }
                }
                do {
                    let reply = try await createRuntime(id: id, namespace: namespace, fields: payload)
                    if action == .replace { _ = try Self.replacementReply(reply, command: "vm.create", id: id) }
                } catch where action == .replace {
                    throw NativeMessage("Das alte Bundle wurde entfernt. Bitte den Zustand der neuen VM prüfen.",
                                        "The old bundle was removed. Check the state of the new VM.").appending(NativeMessage(error))
                }
            case .delete:
                // Older supervisors ignore new query parameters on the ordinary
                // DELETE route. A separate route makes them fail closed.
                guard let expectedInstanceID else { throw SupervisorProtocolError.unexpectedResponse }
                _ = try await request(.delete, path: path + "/instance?instance_id=" + Self.segment(expectedInstanceID))
            case .resources:
                let reply = try await request(.patch, path: path, body: JSONSerialization.data(withJSONObject: payload))
                if case let .json(data) = reply,
                   (try JSONSerialization.jsonObject(with: data) as? [String: Any])?["restart_required"] as? Bool == true {
                    return NativeMessage("Ressourcen gespeichert. Die Änderung wird beim nächsten VM-Start wirksam.", "Resources saved. The change takes effect the next time the VM starts.")
                }
            case .mount:
                _ = try await request(.post, path: path + "/mounts", body: JSONSerialization.data(withJSONObject: payload))
            case .unmount:
                guard let live = try await matchingMount(id: id, fields: fields) else {
                    if saved { return NativeMessage("Mount aus hypernetwork.config.yaml entfernt.", "Mount removed from hypernetwork.config.yaml.") }
                    throw NativeMessage("Der Mount ist nicht mehr vorhanden.", "The mount no longer exists.")
                }
                _ = try await request(.delete, path: path + "/mounts/" + Self.segment(live.name))
            }
        } catch where saved {
            throw NativeMessage("hypernetwork.config.yaml wurde gespeichert. Laufzeitänderung fehlgeschlagen.", "hypernetwork.config.yaml was saved. The runtime change failed.").appending(NativeMessage(error))
        }
        return saved ? NativeMessage("Konfiguration und VM aktualisiert.", "Configuration and VM updated.") : NativeMessage("VM aktualisiert.", "VM updated.")
    }

    private func checkRemovalTarget(id: String, present: Bool, instanceID: String?) async throws {
        let changed = NativeMessage("Die bestätigte VM-Instanz lässt sich nicht mehr zuordnen. Bitte neu laden.",
                                    "Could not verify the confirmed VM instance. Reload and try again.")
        if present {
            guard let instanceID, !instanceID.isEmpty, !instanceID.hasPrefix("-"),
                  !instanceID.contains(where: \.isWhitespace), !instanceID.contains("\0"),
                  try await inspectVM(id).instanceID == instanceID else { throw changed }
        } else {
            // The RPC fallback omits stopped bundles and cannot prove absence.
            let inventory = try await runtimeVMs()
            guard inventory.includesBundles, !inventory.rows.contains(where: { $0.id == id }) else { throw changed }
        }
    }

    private func matchingMount(id: String, fields: VMEditFields) async throws -> VMMount? {
        guard let tag = fields.tag, let target = fields.target else { throw SupervisorProtocolError.unexpectedResponse }
        guard let live = try await mounts(id: id).first(where: { $0.name == tag }) else { return nil }
        guard live.target == target else { throw NativeMessage("Der aktive Mount hat ein anderes Ziel.", "The active mount has a different target.") }
        return live
    }

    public static func validVMName(_ name: String) -> Bool {
        name.wholeMatch(of: /[A-Za-z0-9][A-Za-z0-9._-]{0,62}/) != nil
    }

    private func createRuntime(id: String, namespace: String?, fields: [String: Any]) async throws -> SupervisorResponse {
        var body = fields
        body["id"] = id
        body["project"] = namespace
        return try await request(.post, path: "/v1/vms", body: JSONSerialization.data(withJSONObject: body))
    }

    private func checkCreation(id: String, namespace: String?, fields: [String: Any]) async throws {
        var body = fields
        body["id"] = id
        body["project"] = namespace
        guard case let .json(data) = try await request(.post, path: Self.vmPath(id) + "/check-replacement",
                                                       body: JSONSerialization.data(withJSONObject: body)) else {
            throw SupervisorProtocolError.unexpectedResponse
        }
        try Self.checkReplacementCommand(data, command: "vm.check-create")
        guard (try JSONSerialization.jsonObject(with: data) as? [String: Any])?["vm_id"] as? String == id else {
            throw NativeMessage("Die geprüfte Ersatz-VM hat eine andere ID.", "The validated replacement VM has a different ID.")
        }
    }
}

private extension SupervisorClient {
    static func checkReplacementCommand(_ data: Data, command: String) throws {
        struct Receipt: Decodable { let command, status: String; let exit_code: Int }
        let receipt = try JSONDecoder().decode(Receipt.self, from: data)
        guard receipt.command == command, receipt.exit_code == 0,
              receipt.status == "ok" || (command == "vm.inspect" && receipt.status == "warn") else {
            throw SupervisorProtocolError.unexpectedResponse
        }
    }

    struct ReplacementReply: Decodable {
        struct VM: Decodable {
            let id: String
            let state: String?
            let deleted: Bool?
            let pid: pid_t?
            let helper_start_us: UInt64?
            let explicitlyNoPID: Bool

            private enum CodingKeys: CodingKey { case id, state, deleted, pid, helper_start_us }
            init(from decoder: any Decoder) throws {
                let values = try decoder.container(keyedBy: CodingKeys.self)
                id = try values.decode(String.self, forKey: .id)
                state = try values.decodeIfPresent(String.self, forKey: .state)
                deleted = try values.decodeIfPresent(Bool.self, forKey: .deleted)
                pid = try values.decodeIfPresent(pid_t.self, forKey: .pid)
                helper_start_us = try values.decodeIfPresent(UInt64.self, forKey: .helper_start_us)
                explicitlyNoPID = values.contains(.pid) && pid == nil
            }
        }
        struct Identity: Decodable { let instance_id: String? }
        let status: String
        let vm: VM
        let warnings: [String]?
        let identity: Identity?

        // Inspect falls back to "stopped" plus a warning when vm.list is unreachable.
        func confirmsStopped(previousPID: pid_t? = nil) -> Bool {
            guard status == "ok", warnings == [], vm.state == "stopped" else { return false }
            if vm.explicitlyNoPID { return true }
            // A reconnected helper can leave its final state and old PID in the registry.
            guard let pid = vm.pid, pid > 0, previousPID == nil || previousPID == pid else { return false }
            return Darwin.kill(pid, 0) < 0 && errno == ESRCH
        }
    }

    static func replacementReply(_ response: SupervisorResponse, command: String, id: String) throws -> ReplacementReply {
        guard case let .json(bytes) = response else { throw SupervisorProtocolError.unexpectedResponse }
        try checkReplacementCommand(bytes, command: command)
        let reply = try JSONDecoder().decode(ReplacementReply.self, from: bytes)
        guard reply.vm.id == id else { throw SupervisorProtocolError.unexpectedResponse }
        return reply
    }

    func stopForReplacement(id: String, expectedInstanceID: String?) async throws -> String {
        let path = Self.vmPath(id)
        func inspect() async throws -> ReplacementReply {
            try Self.replacementReply(await requestOnce(.get, path: path), command: "vm.inspect", id: id)
        }
        let initial = try await inspect()
        guard let instanceID = initial.identity?.instance_id,
              !instanceID.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              expectedInstanceID == instanceID else {
            throw NativeMessage("Die bestätigte VM-Instanz lässt sich nicht zuordnen. Bitte den Editor erneut öffnen.",
                                "Could not match the confirmed VM instance. Reopen the editor.")
        }
        if initial.confirmsStopped() { return instanceID }
        let unconfirmed = NativeMessage("Der Stillstand von \(id) ist nicht bestätigt. Das Bundle bleibt erhalten.",
                                        "Could not confirm that \(id) is stopped. The bundle was kept.")
        guard initial.vm.state == "running", let pid = initial.vm.pid, pid > 0 else { throw unconfirmed }
        guard let start = initial.vm.helper_start_us, start > 0 else {
            throw NativeMessage("Die Prozessidentität des Helpers fehlt. Bitte Supervisor und CLI prüfen.",
                                "The helper process identity is missing. Check the supervisor and CLI.")
        }
        struct StopCondition: Encodable {
            let instance_id: String
            let pid: pid_t
            let helper_start_us: UInt64
        }
        let condition = StopCondition(instance_id: instanceID, pid: pid, helper_start_us: start)
        let stop = try await request(.post, path: path + "/stop-for-replacement", body: JSONEncoder().encode(condition))
        let receipt = try Self.replacementReply(stop, command: "vm.stop-for-replacement", id: id)
        guard receipt.vm.state == "stopping", receipt.vm.pid == pid, receipt.vm.helper_start_us == start,
              receipt.identity?.instance_id == instanceID else { throw unconfirmed }
        // A reconnected helper can disappear from the registry immediately after SIGTERM.
        // Wait for process exit as well as the supervisor's termination bookkeeping.
        let deadline = ContinuousClock.now + .seconds(30)
        while Darwin.kill(pid, 0) == 0 {
            guard ContinuousClock.now < deadline else { throw unconfirmed }
            try await Task.sleep(for: .milliseconds(100))
        }
        guard errno == ESRCH else { throw unconfirmed }
        while true {
            let final = try await inspect()
            guard final.identity?.instance_id == instanceID else { throw unconfirmed }
            if final.confirmsStopped(previousPID: pid) { return instanceID }
            guard final.vm.state == "running", final.vm.pid == pid, final.vm.helper_start_us == start,
                  ContinuousClock.now < deadline else { throw unconfirmed }
            try await Task.sleep(for: .milliseconds(100))
        }
    }
}
