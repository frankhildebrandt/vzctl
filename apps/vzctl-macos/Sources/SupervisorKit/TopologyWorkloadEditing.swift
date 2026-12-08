import Foundation

public extension TopologyDocument {
    /// Adds a container, or replaces the one called `old` (renaming it when the
    /// name changed). Fields the app does not edit stay in the YAML.
    mutating func setContainer(_ container: Container, on vm: String, replacing old: String? = nil) throws {
        let current = try dockerVM(vm)
        let name = container.name.trimmingCharacters(in: .whitespaces)
        guard Self.isValidContainerName(name) else {
            throw NativeMessage("Containername: Kleinbuchstaben, Ziffern und -, 1–63 Zeichen (nicht svc)",
                                "Container name: lowercase letters, digits and -, 1–63 characters (not svc)")
        }
        let previous = old ?? name
        if name != previous || old == nil, current.containers.contains(where: { $0.name == name }) {
            throw NativeMessage("Container \(name) existiert bereits auf \(vm)", "Container \(name) already exists on \(vm)")
        }
        let containers: YAMLPath = ["spec", "vms", .key(vm), "containers"]
        var next = container
        next.name = name
        try edit { editor in
            if name != previous { try editor.rename(containers + [.key(previous)], to: name) }
            let path = containers + [.key(name)]
            let kept = editor.config.value(at: path)?.fields?.filter { !Container.editedKeys.contains($0.key) } ?? []
            try editor.set(path, .mapping(next.editedFields + kept))
        }
    }

    mutating func removeContainer(_ name: String, from vm: String) throws {
        let current = try requireWorkloadVM(vm)
        let containers: YAMLPath = ["spec", "vms", .key(vm), "containers"]
        try edit { editor in
            if current.containers.map(\.name) == [name] { try editor.remove(containers) } else { try editor.remove(containers + [.key(name)]) }
        }
    }

    /// Adds a Compose entry, or replaces the one for `old`. The short form is
    /// written whenever the entry has no options.
    mutating func setComposeFile(_ compose: ComposeFile, on vm: String, replacing old: String? = nil) throws {
        let current = try dockerVM(vm)
        var next = compose
        next.file = compose.file.trimmingCharacters(in: .whitespaces)
        guard !next.file.isEmpty else { throw NativeMessage("Compose-Datei angeben.", "Choose a Compose file.") }
        let project = next.projectName(vm: vm)
        if let clash = current.composeFiles.first(where: { $0.file != old && $0.projectName(vm: vm) == project }) {
            throw NativeMessage("\(clash.file) nutzt bereits das Compose-Projekt \(project)",
                                "\(clash.file) already uses the Compose project \(project)")
        }
        let path: YAMLPath = ["spec", "vms", .key(vm), "composeFiles"]
        try edit { editor in
            if let old, let index = current.composeFiles.firstIndex(where: { $0.file == old }) {
                try editor.set(path + [.index(index)], next.value)
            } else { try editor.append(path, next.value) }
        }
    }

    mutating func removeComposeFile(_ file: String, from vm: String) throws {
        let current = try requireWorkloadVM(vm)
        guard let index = current.composeFiles.firstIndex(where: { $0.file == file }) else { return }
        let path: YAMLPath = ["spec", "vms", .key(vm), "composeFiles"]
        try edit { editor in
            if current.composeFiles.count == 1 { try editor.remove(path) } else { try editor.remove(path + [.index(index)]) }
        }
    }

    /// Docker DNS name rules: lowercase a–z, 0–9 and inner `-`, never `svc`.
    static func isValidContainerName(_ name: String) -> Bool {
        name != "svc" && name.range(of: #"^[a-z0-9]([a-z0-9-]{0,61}[a-z0-9])?$"#, options: .regularExpression) != nil
    }

    private func requireWorkloadVM(_ name: String) throws -> VM {
        guard let vm = vm(name) else { throw NativeMessage("VM \(name) fehlt", "VM \(name) missing") }
        return vm
    }

    /// New workloads need the docker role, as `vzctl validate` does.
    private func dockerVM(_ name: String) throws -> VM {
        let vm = try requireWorkloadVM(name)
        guard vm.isDocker else {
            throw NativeMessage("VM \(name) braucht die Rolle docker", "VM \(name) needs the docker role")
        }
        return vm
    }
}
