import Foundation
import Testing
@testable import SupervisorKit

private let examples = URL(fileURLWithPath: #filePath).deletingLastPathComponent().appendingPathComponent("../../../../examples").standardizedFileURL

private func edgeDMZ() throws -> TopologyDocument {
    let root = examples.appendingPathComponent("edge-dmz")
    return try TopologyDocument(yaml: String(contentsOf: root.appendingPathComponent("hypernetwork.config.yaml"), encoding: .utf8),
                                diagram: String(contentsOf: root.appendingPathComponent(".vzctl/diagram.json"), encoding: .utf8))
}

private func small(_ spec: String, diagram: String? = nil) throws -> TopologyDocument {
    let indented = spec.split(separator: "\n", omittingEmptySubsequences: false).map { $0.isEmpty ? "" : "  " + $0 }.joined(separator: "\n")
    return try TopologyDocument(yaml: "apiVersion: hypernetwork/v1\nkind: Environment\nmetadata: { name: t }\nspec:\n  project: t\n" + indented + "\n", diagram: diagram)
}

private func message(_ change: () throws -> Void) -> String? {
    do { try change(); return nil } catch let error as NativeMessage { return error.text(.deDE) } catch { return String(describing: error) }
}

/// Lines only found in one of the texts.
private func difference(_ old: String, _ new: String) -> (removed: [String], added: [String]) {
    let change = new.components(separatedBy: "\n").difference(from: old.components(separatedBy: "\n"))
    func text(_ change: CollectionDifference<String>.Change) -> String {
        switch change { case let .insert(_, element, _), let .remove(_, element, _): element }
    }
    return (change.removals.map(text), change.insertions.map(text))
}

@Suite struct TopologyDocumentTests {
    @Test func sizesMatchTheCLIAndFailedEditsPreserveYAML() throws {
        for value in ["8G", "8gb", "8Gi", "1T", "2tIb", "8589934591G"] {
            #expect(VMEditFields.acceptsDisk(value))
        }
        for value in ["", "8", "08G", "0GiB", "512M", "2P", "8G\n", "8589934592G", "8388608T"] {
            #expect(!VMEditFields.acceptsDisk(value))
        }
        for value in ["256", "256MiB", "512m", "1GiB", "2gib", "3Gi", "1T"] {
            #expect(VMEditFields.acceptsMemory(value))
        }
        for value in ["255", "1K", "0M", "2P", "0256", "0256MiB", "2GIB", "2Gib", "2giB", "18446744073709551615T"] {
            #expect(!VMEditFields.acceptsMemory(value))
        }
        var document = try edgeDMZ()
        let before = document.yaml
        #expect(throws: NativeMessage.self) { try document.updateVM("host", .init(cpus: 3, disk: "512M")) }
        #expect(throws: NativeMessage.self) { try document.createVM("tiny", memory: "128MiB") }
        #expect(throws: NativeMessage.self) { try document.updateVM("host", .init(memory: "0256MiB")) }
        #expect(throws: NativeMessage.self) { try document.createVM("invalid", memory: "2GIB") }
        #expect(document.yaml == before)
    }

    @Test func allocationUsesTheFullSubnet() throws {
        let guests = (10...255).map {
            "  vm\($0): {from: b, disk: 8G, networks: [{name: lan, ip: 10.1.0.\($0)}]}"
        }.joined(separator: "\n")
        let document = try small("networks: {lan: {cidr: 10.1.0.0/23}}\nvms:\n" + guests)
        #expect(try document.nextIP(on: "lan") == "10.1.1.0")
    }

    @Test func checksLocalPrefixesAndHostOffsets() throws {
        let document = try small("""
        networks: { a: {cidr: 10.0.0.0/7}, b: {cidr: 10.100.0.0/30}, c: {cidr: 192.168.10.128/25} }
        vms:
          web: {from: b, disk: 8G, networks: [{name: c, ip: 192.168.10.137}]}
        """)
        let codes = document.validate().map(\.code)
        #expect(codes.filter { $0 == "CIDR_INVALID" }.count == 2)
        #expect(codes.contains("IP_RESERVED"))
    }

    @Test func extendsFlowStyleProjects() throws {
        let fixture = examples.appendingPathComponent("../crates/vzctl/tests/fixtures/validate/valid-data-sources-loopback.yaml")
        let text = try String(contentsOf: fixture, encoding: .utf8)
            .replacingOccurrences(of: "    web:\n", with: "    web:\n      x-future-setting: unchanged # preserve me\n")
        var document = try TopologyDocument(yaml: text, diagram: nil)
        try document.createNetwork("net", cidr: "10.110.0.0/24")
        try document.createVM("host")
        #expect(document.networks.map(\.name) == ["lan", "net"])
        #expect(document.vms.count == 2)
        #expect(document.yaml.contains("x-future-setting: unchanged # preserve me"))
        #expect(document.diagram == nil)
    }

    @Test func reservesTheDefaultDockerProject() throws {
        let yaml = "apiVersion: hypernetwork/v1\nkind: Environment\nmetadata: { name: d }\nspec:\n  project: default\n"
        #expect(try TopologyDocument(yaml: yaml, diagram: nil).validate().contains { $0.code == "PROJECT_RESERVED" })
        #expect(try small("networks: {}").validate().allSatisfy { $0.code != "PROJECT_RESERVED" })
    }

    @Test func readsTheReferenceProject() throws {
        let document = try edgeDMZ()
        #expect(document.project == "edge-dmz")
        #expect(document.networks.map(\.name) == ["dmz", "lan", "containers"])
        #expect(document.vms.map(\.name) == ["router", "web", "docker", "host"])
        #expect(document.vm("docker")?.nics.map(\.ip) == ["10.90.0.10", "10.95.0.2"])
        #expect(document.policy("lan-to-internet")?.via == "router")
        #expect(document.policy("lan-to-containers")?.allow.last == .init(to: "containers", proto: "icmp"))
        #expect(document.entrances.map(\.label) == ["web.svc.edge-dmz.vz.test", "auth.svc.edge-dmz.vz.test", ":8080"])
        #expect(document.entrances.map(\.vm) == ["web", nil, "web"])
        #expect(document.validate().filter { $0.severity == .error }.isEmpty)
    }

    @Test func createsNetworksAndMachinesWithSafeDefaults() throws {
        let original = try edgeDMZ()
        var document = original
        #expect(document.suggestedCIDR() == "10.110.0.0/24")
        try document.createNetwork("net", cidr: document.suggestedCIDR())
        #expect(difference(original.yaml, document.yaml).removed.isEmpty)
        #expect(difference(original.yaml, document.yaml).added == ["    net:", "      cidr: 10.110.0.0/24", "      mode: shared", "      dhcp: false", "      natEgress: true", "      backend: vmnet"])
        #expect(document.policies(of: "net").isEmpty)
        try document.createVM("host-2", network: "net")
        #expect(document.vm("host-2") == .init(name: "host-2", from: "ubuntu-base", disk: "20G", cpus: 2, memory: "2048MiB",
                                               nics: [.init(network: "net", ip: "10.110.0.10")]))
        #expect(document.yaml.contains("clone: linked"))
        try document.createNetwork("inner", cidr: "10.120.0.0/24", natEgress: false)
        #expect(document.policy("inner-default") == .init(name: "inner-default", network: "inner"))
        try document.createNetwork("pods", cidr: "10.130.0.0/24", natEgress: true, backend: "docker")
        #expect(document.network("pods")?.natEgress == false)
        #expect(document.policies(of: "pods").count == 1)
        #expect(document.diagram == original.diagram)
        #expect(message { try document.createNetwork("net", cidr: "10.1.0.0/24") } == "Netz net existiert")
        #expect(message { try document.createVM("web") } == "VM web existiert")
        #expect(message { try document.createVM("-x") } == "Name: 1–63 Zeichen, startet alphanumerisch ([A-Za-z0-9._-])")
        #expect(message { try document.createVM("a\n") } != nil)
        #expect(message { var empty = try small("networks: {}\nvms: {}"); try empty.createVM("a") } == "Kein Netzwerk vorhanden — zuerst Netz anlegen")
    }

    @Test func assignsFreeAddresses() throws {
        var document = try edgeDMZ()
        #expect(try document.nextIP(on: "lan") == "10.90.0.12")
        #expect(message { _ = try document.nextIP(on: "containers") } == "Docker-Netz containers hat bereits einen Owner (.2)")
        #expect(message { _ = try document.nextIP(on: "x") } == "Netz x fehlt")
        try document.updateNetwork("lan", .init(cidr: "10.90.0.0/28"))
        // .10 and .11 are taken; .13 and .14 belong to the Mac.
        try document.createVM(document.uniqueVMName("vm"), network: "lan")
        #expect(message { _ = try document.nextIP(on: "lan") } == "Kein freier IP-Slot in lan")
        try document.updateNetwork("lan", .init(cidr: "nonsense"))
        #expect(message { _ = try document.nextIP(on: "lan") } == "Ungültiges CIDR nonsense")
    }

    @Test func movesInterfacesAndDropsTheirRoutes() throws {
        var document = try edgeDMZ()
        #expect(message { try document.attach("web", to: "dmz") } == "Attachment existiert bereits")
        #expect(message { try document.detach("web", from: "dmz") } == "Letztes Interface kann nicht entfernt werden")
        try document.attach("web", to: "lan")
        #expect(document.vm("web")?.nics == [.init(network: "dmz", ip: "10.80.1.10"), .init(network: "lan", ip: "10.90.0.12")])
        try document.assignPrimary("web", to: "lan")
        #expect(document.vm("web")?.nics.map(\.network) == ["lan", "dmz"])
        try document.detach("web", from: "dmz")
        try document.reassign("web", from: "lan", to: "dmz")
        #expect(document.vm("web")?.nics == [.init(network: "dmz", ip: "10.80.1.10")])
        try document.assignPrimary("host", to: "dmz")
        #expect(document.vm("host")?.nics == [.init(network: "dmz", ip: "10.80.1.11")])
        #expect(document.route("dmz-to-lan") != nil)
        try document.detach("router", from: "dmz")
        #expect(document.routes.map(\.name) == ["lan-to-containers"])
        #expect(message { try document.reassign("host", from: "lan", to: "lan-x") } == "Netz lan-x fehlt")
        #expect(message { try document.reassign("host", from: "lan", to: "containers") } == "Interface lan fehlt")
        try document.updateIP("host", on: "dmz", ip: "10.80.1.77")
        #expect(document.vm("host")?.ip(on: "dmz") == "10.80.1.77")
        #expect(message { try document.updateIP("host", on: "lan", ip: "1") } == "NIC lan fehlt")
    }

    @Test func renamesAMachineEverywhere() throws {
        let spec = """
        networks: { lan: { cidr: 10.0.0.0/24, mode: shared } }
        ports: ["8080:web:80", "127.0.0.1:8081:web:81", "9:webx:80"]
        ingress: { routes: [ { host: a, to: "web:80" }, { host: b, to: webx:80 } ] }
        routes: [ { name: r, from: lan, to: lan, via: web } ]
        policies: [ { name: p, network: lan, via: web, forward: deny-all } ]
        observability:
          probes: [ { name: a, from: web, target: x }, { name: b, from: host, target: y } ]
          dataSources: { postgres: { default: a, via: web, entries: { a: { via: web } } } }
        kubernetes: { clusters: { k: { server: web, agents: [web, other], network: lan } } }
        serviceProviders: { s: { kind: s3, via: web } }
        serviceClaims: { c: { kind: ingress, backend: { vm: web, port: 1 }, consumers: [ { vm: web } ] } }
        vms:
          "web": # primary
            from: base
            disk: 1G
            networks: [ { name: lan, ip: 10.0.0.10 } ]
            x-setting: web # manual
          other: { from: base, disk: 1G, dependsOn: [web], networks: [ { name: lan, ip: 10.0.0.11 } ] }
        """
        let diagram = #"{"schemaVersion":1,"nodes":{"vm:web":{"x":1,"y":2,"future":true},"vm:app":{"x":9,"y":9}},"edges":{"attach:web:lan":{"vertices":[]}},"future":[1]}"#
        var document = try small(spec, diagram: diagram)
        let before = document.yaml
        #expect(document.remainingReferences(toVM: "web") == [
            "policies.1.via", "observability.dataSources.postgres.via", "observability.dataSources.postgres.entries.a.via",
            "kubernetes.clusters.k.server", "kubernetes.clusters.k.agents.1", "serviceProviders.s.via", "serviceClaims.c.backend.vm",
            "serviceClaims.c.consumers.1.vm", "ports.1", "ports.2", "ingress.routes.1.to"])
        try document.renameVM("web", to: "app")
        let expected = before.replacing("web", with: "app").replacing("appx", with: "webx").replacing("x-setting: app", with: "x-setting: web")
        #expect(document.yaml == expected)
        #expect(document.diagram == #"{"schemaVersion":1,"nodes":{"vm:app":{"x":1,"y":2,"future":true}},"edges":{"attach:app:lan":{"vertices":[]}},"future":[1]}"#)
        #expect(message { try document.renameVM("app", to: "other") } == "VM other existiert bereits")
        #expect(message { try document.renameVM("gone", to: "x") } == "VM gone fehlt")
        try document.renameVM("other", to: "host")
        #expect(document.yaml.contains("agents: [app, host]"))
        try document.renameVM("host", to: "last")
        #expect(document.yaml.contains("from: host, target: y"), "\"host\" names this Mac in probes")
    }

    @Test func renamesANetworkEverywhere() throws {
        let original = try edgeDMZ()
        var document = original
        try document.renameNetwork("lan", to: "office")
        #expect(!document.yaml.contains(" lan\n") && document.yaml.contains("lan-to-containers"))
        #expect(document.vm("host")?.nics == [.init(network: "office", ip: "10.90.0.11")])
        #expect(document.routes.map(\.from) == ["dmz", "office"] && document.routes[0].to == "office")
        #expect(document.policies.map(\.network) == ["dmz", "office", "office", "containers"])
        #expect(document.policy("containers-default")?.allow.first?.to == "office")
        #expect(document.diagram == original.diagram?.replacing("net:lan", with: "net:office").replacing("igw:lan", with: "igw:office"))
        #expect(document.validate().filter { $0.severity == .error }.isEmpty)
        #expect(message { try document.renameNetwork("office", to: "dmz") } == "Netz dmz existiert bereits")
        try document.renameNetwork("office", to: "lan")
        #expect(document == original)
    }

    @Test func deletingTakesDependentsAlong() throws {
        let original = try edgeDMZ()
        var document = original
        #expect(document.vmsLost(deleting: [.network("dmz")]) == ["web"])
        try document.delete([.network("dmz")])
        #expect(document.vms.map(\.name) == ["router", "docker", "host"])
        #expect(document.routes.map(\.name) == ["lan-to-containers"])
        #expect(document.policies.map(\.name) == ["lan-to-containers", "lan-to-internet", "containers-default"])
        let layout = try #require(document.diagram)
        for key in ["net:dmz", "igw:dmz", "vm:web"] { #expect(!layout.contains("\"\(key)\"")) }
        for key in ["net:lan", "vm:router"] { #expect(layout.contains("\"\(key)\"")) }

        document = original
        try document.delete([.vm("router")])
        #expect(document.routes.map(\.name) == ["lan-to-containers"])
        #expect(document.vms.allSatisfy { $0.dependsOn.isEmpty })
        try document.delete([.route("lan-to-containers"), .policy("dmz-default")])
        #expect(document.routes.isEmpty && document.yaml.contains("routes: []"))
        #expect(document.policy("dmz-default") == nil)

        document = original
        try document.delete([.network("dmz"), .network("lan"), .network("containers")])
        #expect(document.networks.isEmpty && document.vms.isEmpty && document.routes.isEmpty && document.policies.isEmpty)
        #expect(document.yaml.contains("issuer: https://auth.svc.edge-dmz.vz.test"))
    }

    @Test func graphicsToggleOnlyChangesTheSelectedVM() throws {
        let original = try edgeDMZ()
        var document = original
        #expect(document.vm("host")?.graphics == false)
        try document.updateVM("host", .init(graphics: true))
        #expect(difference(original.yaml, document.yaml).removed.isEmpty)
        #expect(difference(original.yaml, document.yaml).added == ["      graphics: true"])
        #expect(document.vm("host")?.graphics == true)
        #expect(document.vm("web")?.graphics == false)
        try document.updateVM("host", .init(graphics: false))
        #expect(document.vm("host") == original.vm("host"))
    }

    @Test func fieldChangesTouchOneLine() throws {
        let original = try edgeDMZ()
        var document = original
        try document.updateVM("host", .init(cpus: 4, memory: "4096", disk: "20G", roles: ["router"]))
        #expect(difference(original.yaml, document.yaml).removed == ["      cpus: 2", "      memory: 2048MiB", "      roles: []"])
        #expect(difference(original.yaml, document.yaml).added == ["      cpus: 4", "      memory: \"4096\"", "      roles:", "        - router"])
        #expect(document.vm("host")?.memory == "4096")
        try document.updateVM("host", .init(cpus: 2, memory: "2048MiB", roles: []))
        #expect(document.vm("host") == original.vm("host"))
        try document.updateVM("web", .init(cpus: 3, dependsOn: []))
        #expect(document.vm("web")?.cpus == 3 && document.yaml.contains("          - caddy.service"))

        document = original
        try document.updateNetwork("dmz", .init(dhcp: false, natEgress: true))
        #expect(document == original)
        try document.updateNetwork("dmz", .init(natEgress: false))
        #expect(difference(original.yaml, document.yaml).added == ["      natEgress: false"])
        #expect(document.diagram?.contains("igw:dmz") == false)
        try document.updateNetwork("lan", .init(backend: "docker"))
        #expect(document.network("lan")?.natEgress == false)
        try document.updateNetwork("lan", .init(natEgress: true))
        #expect(document.network("lan")?.natEgress == false)
    }

    @Test func routesAndRulesKeepTheirNeighbours() throws {
        let original = try edgeDMZ()
        var document = original
        try document.setRoute(.init(name: "lan-to-dmz", from: "lan", to: "dmz", via: "router"))
        #expect(difference(original.yaml, document.yaml).added == ["    - name: lan-to-dmz", "      from: lan", "      to: dmz", "      via: router"])
        try document.setRoute(.init(name: "back", from: "lan", to: "dmz", via: "router"), replacing: "lan-to-dmz")
        #expect(document.routes.map(\.name) == ["dmz-to-lan", "lan-to-containers", "back"])
        #expect(message { try document.setRoute(.init(name: "dmz-to-lan", from: "a", to: "b", via: "c"), replacing: "back") } == "Route dmz-to-lan existiert bereits")
        try document.delete([.route("back")])
        #expect(document == original)

        var rules = try #require(document.policy("dmz-default")).allow
        rules[0].ports = [5432, 6432]
        rules.append(.init(to: "lan", proto: "icmp"))
        try document.setAllow("dmz-default", rules)
        #expect(difference(original.yaml, document.yaml).removed.isEmpty)
        #expect(difference(original.yaml, document.yaml).added == ["            - 6432", "        - to: lan", "          proto: icmp", "          ports: []"])
        rules.remove(at: 1)
        rules.remove(at: 1)
        rules[0].ports = [5432]
        try document.setAllow("dmz-default", rules)
        #expect(difference(original.yaml, document.yaml).removed == ["        - to: dmz", "          proto: tcp", "          ports:", "            - 80"])
        #expect(message { try document.setAllow("x", []) } == "Policy x fehlt")

        document = original
        var policy = try #require(document.policy("lan-to-internet"))
        policy.via = nil
        try document.setPolicy(policy)
        #expect(difference(original.yaml, document.yaml).removed == ["      via: router"])
        policy.via = "router"
        try document.setPolicy(policy)
        #expect(document.policy("lan-to-internet") == original.policy("lan-to-internet"))
        #expect(try document.ensurePolicy(for: "dmz") == "dmz-default")
    }

    @Test func keepsDiskSpellingAndImplicitDefaults() throws {
        let spec = """
        networks: { lan: { cidr: 10.0.0.0/24, mode: shared } } # all
        vms:
          host:
            from: base
            dataDisk: 4G # operator
            x-setting: retained # manual
            memory: 4096
            networks: [{name: lan, ip: 10.0.0.10}]
        policies: [ { name: p, network: lan, forward: deny-all, allow: [ { to: internet, proto: icmp } ] } ]
        """
        var document = try small(spec)
        let before = document.yaml
        try document.updateVM("host", .init(disk: "8G"))
        #expect(document.yaml == before.replacing("4G # operator", with: "8G # operator"))
        try document.updateVM("host", .init(memory: "8192"))
        #expect(document.yaml.contains("memory: \"8192\""))
        try document.updateNetwork("lan", .init(dhcp: false, natEgress: true, backend: "vmnet"))
        #expect(document.yaml.contains("{ lan: { cidr: 10.0.0.0/24, mode: shared } } # all"))
        try document.setAllow("p", [.init(to: "internet", proto: "icmp"), .init(to: "internet", proto: "tcp", ports: [443])])
        #expect(document.yaml.contains("[ { to: internet, proto: icmp }, { to: internet, proto: tcp, ports: [443] } ]"))
        #expect(message { _ = try small(spec.replacing("dataDisk: 4G", with: "disk: 4G\n    dataDisk: 4G")) }?
            .contains("spec.vms.host.disk: nur eines der Felder disk und dataDisk") == true)
    }

    @Test func refusesUnreadableSources() throws {
        #expect(message { _ = try TopologyDocument(yaml: "a: [", diagram: nil) }?.hasPrefix("Ungültige hypernetwork.config.yaml:") == true)
        #expect(message { _ = try small("networks: { a: { cidr: 5 } }") } == "Ungültige hypernetwork.config.yaml: spec.networks.a.cidr")
        #expect(message { _ = try small("networks: { a: { cidr: x, mode: bridged } }") } == "Ungültige hypernetwork.config.yaml: spec.networks.a.mode")
        #expect(message { _ = try small("policies: [ { name: p, network: a, forward: allow-all } ]") } == "Ungültige hypernetwork.config.yaml: spec.policies.0.forward")
        for layout in ["", "[]", "{}", #"{"schemaVersion":2}"#, #"{"schemaVersion":1,"nodes":[]}"#, "{"] {
            #expect(message { _ = try small("vms: {}", diagram: layout) } == ".vzctl/diagram.json ist beschädigt oder hat eine unbekannte Version.")
        }
    }

    @Test func anchorsShieldOtherMachines() throws {
        let spec = """
        networks: { lan: { cidr: 10.0.0.0/24, mode: shared } }
        vms:
          a: &base
            from: base
            disk: 4G
            networks: [ { name: lan, ip: 10.0.0.10 } ]
          b: *base
        """
        var document = try small(spec)
        let before = document
        #expect(message { try document.updateVM("a", .init(disk: "8G")) }?.hasPrefix("Diese Änderung lässt sich nicht verlustfrei") == true)
        #expect(document == before)
        try document.updateVM("b", .init(disk: "8G"))
        #expect(document.vm("a")?.disk == "4G" && document.vm("b")?.disk == "8G")
    }

    @Test func layoutFallsBackToEquivalentJSON() throws {
        let diagram = "{\n\t\"schemaVersion\": 1,\n\t\"nodes\": {\n\t\t\"vm:a\": { \"x\": 1.5, \"note\": \"\\ud83d\\ude00\" }\n\t}\n}"
        var document = try small("networks: { lan: { cidr: 10.0.0.0/24 } }\nvms: { a: { from: b, disk: 1G, networks: [ { name: lan, ip: 10.0.0.10 } ] } }", diagram: diagram)
        try document.renameVM("a", to: "z")
        let object = try #require(JSONSerialization.jsonObject(with: Data(document.diagram!.utf8)) as? [String: Any])
        let node = try #require((object["nodes"] as? [String: [String: Any]])?["vm:z"])
        #expect(node["x"] as? Double == 1.5 && node["note"] as? String == "😀")
    }

    @Test func historyIsBoundedAndByteExact() throws {
        let original = try edgeDMZ()
        var history = TopologyHistory(original)
        try history.change { _ in }
        #expect(!history.canUndo)
        try history.change { try $0.delete([.vm("web")]) }
        try history.change { try $0.createVM("new") }
        #expect(throws: NativeMessage.self) { try history.change { try $0.delete([.vm("host")]); try $0.createVM("new") } }
        #expect(history.current.vm("host") != nil)
        history.undo()
        history.undo()
        #expect(history.current == original && !history.canUndo && history.canRedo)
        history.redo()
        #expect(history.current.vm("web") == nil)
        try history.change { try $0.createVM("other") }
        #expect(!history.canRedo)
        for index in 0..<90 { try history.change { try $0.updateVM("host", .init(cpus: index + 10)) } }
        var steps = 0
        while history.canUndo { history.undo(); steps += 1 }
        #expect(steps == 80)
    }

    @Test func summarizesChanges() throws {
        let original = try edgeDMZ()
        var document = original
        try document.renameVM("host", to: "client")
        try document.createNetwork("guest", cidr: "10.110.0.0/24")
        try document.updateNetwork("dmz", .init(cidr: "10.81.0.0/24"))
        try document.delete([.policy("lan-to-internet")])
        #expect(document.changes(since: original).map { $0.message.text(.deDE) } == [
            "Netz dmz: 10.80.1.0/24 → 10.81.0.0/24", "Netz guest neu · 10.110.0.0/24", "VM host heißt jetzt client", "Policy lan-to-internet entfernt"])
        #expect(original.changes(since: original).isEmpty)
    }
}

@Suite struct TopologyValidationTests {
    private func issues(_ spec: String) throws -> [String] {
        try small(spec).validate().map { "\($0.severity) " + $0.message.text(.deDE) }
    }

    @Test func networksAndAddresses() throws {
        #expect(try issues("networks: { a: { cidr: 10.0.0.0/8 }, b: { cidr: 10.1.0.0/16 }, c: { cidr: 300.0.0.0/8 }, d: { cidr: 10.0.0.0/33 } }") == [
            "error CIDR von a und b überlappen", "error Netz c: ungültiges CIDR 300.0.0.0/8", "error Netz d: ungültiges CIDR 10.0.0.0/33",
            "info Netz a hat keine VMs", "info Netz b hat keine VMs", "info Netz c hat keine VMs", "info Netz d hat keine VMs"])
        #expect(try issues("""
        networks: { a: { cidr: 10.0.0.0/24, dhcp: true } }
        vms:
          one: { from: b, disk: 1G, networks: [ { name: a, ip: 10.0.0.1 } ], roles: [gateway], dependsOn: [gone] }
          two: { from: b, disk: 1G, networks: [ { name: a, ip: 10.0.0.254 }, { name: x, ip: 10.0.0.9 } ] }
          three: { from: b, disk: 1G, networks: [ { name: a, ip: 10.0.1.9 } ] }
          four: { from: b, disk: 1G, networks: [ { name: a, ip: 10.0.1.9 } ] }
          five: { from: b, disk: 1G, networks: [] }
        """) == ["error VM one: IP 10.0.0.1 ist reserviert (.0/.1 oder Mac-Adresse am Netzende)", "error VM one: unbekannte Role gateway", "error VM one: dependsOn gone unbekannt",
                 "error VM two: IP 10.0.0.254 ist reserviert (.0/.1 oder Mac-Adresse am Netzende)", "error VM two: Netz x fehlt", "error VM three: IP 10.0.1.9 nicht in 10.0.0.0/24",
                 "error VM four: IP 10.0.1.9 nicht in 10.0.0.0/24", "error Doppelte IP 10.0.1.9 auf a (three, four)", "warning VM five hat kein Netzwerk",
                 "error Netz a: DHCP und statische IPs unzulässig"])
    }

    @Test func dockerNetworks() throws {
        #expect(try issues("""
        networks: { d: { cidr: 10.0.0.0/24, dhcp: true, backend: docker } }
        vms:
          one: { from: b, disk: 1G, networks: [ { name: d, ip: 10.0.0.2 } ], roles: [docker] }
          two: { from: b, disk: 1G, networks: [ { name: d, ip: 10.0.0.3 } ], roles: [docker, router] }
        """) == ["error Netz d: backend docker darf kein DHCP haben", "error Netz d: backend docker braucht natEgress: false",
                 "error Netz d: backend docker braucht genau eine Owner-VM (gefunden: 2)",
                 "error VM one: backend-docker-Netz braucht zusätzlich ein vmnet-Attachment", "error VM one: backend-docker-Netz braucht roles [docker, router]",
                 "error VM two: backend-docker-Netz braucht zusätzlich ein vmnet-Attachment", "error VM two: backend-docker-Netz d braucht Router-IP .2",
                 "error Netz d: DHCP und statische IPs unzulässig"])
    }

    @Test func routesAndPolicies() throws {
        let base = """
        networks: { a: { cidr: 10.0.0.0/24, natEgress: false }, b: { cidr: 10.1.0.0/24, natEgress: false } }
        vms:
          one: { from: b, disk: 1G, networks: [ { name: a, ip: 10.0.0.10 } ] }
          r: { from: b, disk: 1G, roles: [router], networks: [ { name: a, ip: 10.0.0.2 }, { name: b, ip: 10.1.0.2 } ] }

        """
        #expect(try issues(base + """
        routes: [ { name: x, from: q, to: p, via: gone }, { name: y, from: a, to: b, via: one }, { name: z, from: a, to: b, via: r } ]
        policies:
          - { name: p, network: nope, forward: deny-all }
          - { name: q, network: a, forward: deny-all, allow: [ { to: internet, proto: tcp }, { to: w, proto: icmp, ports: [1] } ] }
          - { name: s, network: a, via: one, forward: deny-all }
        """) == ["error Route x: from q unbekannt", "error Route x: to p unbekannt", "error Route x: via gone unbekannt",
                 "error Route y: via one braucht roles: [router]", "error Route y: Router muss an a und b hängen",
                 "error Policy p: Netz nope fehlt", "error Policy q: to:internet braucht Router an a mit natEgress-Netz",
                 "error Policy q Regel 1: tcp braucht Ports", "error Policy q Regel 2: Zielnetz w fehlt", "error Policy q Regel 2: ICMP ohne Ports",
                 "error Policy s: via one ist kein Router an a"])
        #expect(try small(base).validate().allSatisfy { !$0.message.text(.enUS).isEmpty })
    }

    @Test func explainsWhoReachesWhom() throws {
        var document = try edgeDMZ()
        func state(_ from: String, _ to: String) -> TopologyAccess.State { document.access(from: from, to: to).state }
        #expect(state("dmz", "dmz") == .direct)
        #expect(state("dmz", "internet") == .direct)
        #expect(state("dmz", "lan") == .allowed)
        #expect(document.access(from: "dmz", to: "lan").reason.text(.deDE) == "Erlaubt durch dmz-default, via router.")
        #expect(document.access(from: "lan", to: "containers").rules.map(\.rule.summary) == ["TCP 80, 443", "ICMP"])
        #expect(state("lan", "dmz") == .denied)
        #expect(document.access(from: "lan", to: "dmz").routers == ["router"])
        #expect(document.access(from: "dmz", to: "containers").reason.text(.deDE) == "Kein Router verbindet dmz mit containers.")
        #expect(state("containers", "internet") == .denied)
        try document.createVM("second", network: "dmz", roles: ["router"])
        try document.attach("second", to: "lan")
        #expect(state("dmz", "lan") == .incomplete)
        #expect(document.validate().contains { $0.code == "POLICY_VIA_REQUIRED" && $0.element == .policy("dmz-default") })
        var policy = try #require(document.policy("dmz-default"))
        policy.via = "second"
        try document.setPolicy(policy)
        #expect(state("dmz", "lan") == .allowed)
        try document.updateVM("second", .init(roles: []))
        #expect(state("dmz", "lan") == .incomplete)
        try document.updateNetwork("lan", .init(natEgress: false))
        #expect(state("lan", "internet") == .allowed)
    }
}
