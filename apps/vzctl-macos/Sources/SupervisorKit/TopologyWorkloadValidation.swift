import Foundation

extension TopologyDocument {
    /// Local workload checks with the rules of `vzctl validate`. File and
    /// directory existence stays with the CLI validation after saving.
    func validateWorkloads(_ add: Add) {
        for vm in vms where vm.hasWorkloads {
            let element = TopologyElement.vm(vm.name)
            guard vm.isDocker else {
                add("DOCKER_ROLE_REQUIRED", .error, element, vm.name, "\(vm.name): Container und Compose-Dateien brauchen die Rolle docker",
                    "\(vm.name): containers and Compose files need the docker role")
                continue
            }
            validateCompose(vm, element, add)
            for container in vm.containers { validate(container, of: vm.name, element, add) }
        }
    }

    private func validateCompose(_ vm: VM, _ element: TopologyElement, _ add: Add) {
        var projects: Set<String> = []
        for compose in vm.composeFiles {
            let key = vm.name + "/" + compose.file
            let project = compose.projectName(vm: vm.name)
            if !projects.insert(project).inserted {
                add("COMPOSE_PROJECT", .error, element, key, "\(vm.name): Compose-Projekt \(project) ist doppelt – Datei umbenennen",
                    "\(vm.name): Compose project \(project) is used twice – rename the file")
            }
            for profile in compose.profiles where !Self.isValidComposeProfile(profile) {
                add("COMPOSE_PROFILE", .error, element, key + "/" + profile, "\(compose.file): ungültiges Profil \(profile)",
                    "\(compose.file): invalid profile \(profile)")
            }
        }
    }

    private func validate(_ container: Container, of vm: String, _ element: TopologyElement, _ add: Add) {
        let key = vm + "/" + container.name
        let label = key
        if !Self.isValidContainerName(container.name) {
            add("CONTAINER_NAME", .error, element, key, "\(label): Name nur aus a–z, 0–9 und -, nicht svc",
                "\(label): name may only use a–z, 0–9 and -, not svc")
        }
        switch (container.image, container.build) {
        case (.some, .some):
            add("CONTAINER_IMAGE", .error, element, key, "\(label): entweder Image oder Dockerfile, nicht beides",
                "\(label): either image or Dockerfile, not both")
        case (nil, nil):
            add("CONTAINER_IMAGE", .error, element, key, "\(label): Image oder Dockerfile fehlt", "\(label): image or Dockerfile missing")
        case let (image?, nil) where image.trimmingCharacters(in: .whitespaces).isEmpty:
            add("CONTAINER_IMAGE", .error, element, key, "\(label): Image ist leer", "\(label): image is empty")
        case let (nil, build?) where build.context.trimmingCharacters(in: .whitespaces).isEmpty:
            add("CONTAINER_BUILD", .error, element, key, "\(label): Build-Kontext fehlt", "\(label): build context missing")
        default: break
        }
        for port in container.ports where !Self.isValidPublish(port) {
            add("CONTAINER_PORT", .error, element, key + "/" + port, "\(label): ungültiger Port \(port)", "\(label): invalid port \(port)")
        }
        if let restart = container.restart, !Self.isValidRestart(restart) {
            add("CONTAINER_RESTART", .error, element, key, "\(label): Restart-Policy \(restart) unbekannt",
                "\(label): unknown restart policy \(restart)")
        }
    }

    static let restartPolicies = ["no", "always", "on-failure", "unless-stopped"]

    static func isValidRestart(_ policy: String) -> Bool { restartPolicies.contains(policy) || policy.hasPrefix("on-failure:") }

    static func isValidComposeProfile(_ profile: String) -> Bool {
        profile.range(of: #"^[A-Za-z0-9][A-Za-z0-9_.-]*$"#, options: .regularExpression) != nil
    }

    /// Docker `-p`: `PORT`, `HOST:PORT` or `IPv4|localhost:HOST:PORT`, optional `/proto`.
    static func isValidPublish(_ text: String) -> Bool {
        let spec = text.split(separator: "/", maxSplits: 1, omittingEmptySubsequences: false).first.map(String.init) ?? ""
        let parts = spec.split(separator: ":", omittingEmptySubsequences: false).map(String.init)
        guard (1...3).contains(parts.count), parts.suffix(2).allSatisfy({ UInt16($0) != nil }) else { return false }
        return parts.count < 3 || parts[0] == "localhost" || TopologyCIDR.address(parts[0]) != nil
    }
}
