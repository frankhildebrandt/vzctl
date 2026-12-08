import Foundation
import Testing
@testable import SupervisorKit

private let fixtures = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
    .appendingPathComponent("../../../../crates/vzctl/tests/fixtures/validate").standardizedFileURL

private func fixture(_ name: String) throws -> TopologyDocument {
    try TopologyDocument(yaml: String(contentsOf: fixtures.appendingPathComponent(name), encoding: .utf8), diagram: nil)
}

private func codes(_ document: TopologyDocument) -> [String] { document.validate().filter { $0.severity == .error }.map(\.code) }

@Suite struct TopologyWorkloadTests {
    @Test func readsContainersAndBothComposeForms() throws {
        let document = try fixture("valid-docker-build.yaml")
        let vm = try #require(document.vm("docker"))
        #expect(vm.containers.contains { $0.build?.context == "build/api" && $0.image == nil })
        #expect(vm.composeFiles.contains { $0.isShortForm })
        #expect(vm.composeFiles.contains { $0.profiles == ["dev"] && $0.build == .always })
        #expect(codes(document).isEmpty)
    }

    @Test func addsEditsAndRemovesContainersWithoutTouchingOtherFields() throws {
        var document = try fixture("valid-docker-containers.yaml")
        let original = document.yaml
        try document.setContainer(.init(name: "api", build: .init(context: "build/api", args: [.init("A", "1")]), ports: ["8080:80"]), on: "docker")
        #expect(document.yaml.contains("context: build/api"))
        #expect(!document.yaml.contains("null"))

        var redis = try #require(document.vm("docker")?.containers.first { $0.name == "redis" })
        redis.image = "redis:8"
        redis.name = "cache"
        try document.setContainer(redis, on: "docker", replacing: "redis")
        #expect(document.yaml.contains("cache:"))
        #expect(document.yaml.contains("command: [\"redis-server\", \"--appendonly\", \"yes\"]"))
        #expect(document.yaml.contains("image: redis:8"))

        #expect(throws: NativeMessage.self) { try document.setContainer(.init(name: "api", image: "x"), on: "docker") }
        #expect(throws: NativeMessage.self) { try document.setContainer(.init(name: "Bad_Name", image: "x"), on: "docker") }

        try document.removeContainer("api", from: "docker")
        try document.removeContainer("cache", from: "docker")
        #expect(document.vm("docker")?.containers.isEmpty == true)
        #expect(!document.yaml.contains("\n      containers:"))
        #expect(document.yaml.count < original.count)
    }

    @Test func composeEntriesSwitchBetweenShortAndLongForm() throws {
        var document = try fixture("valid-docker-containers.yaml")
        try document.setComposeFile(.init(file: "compose.yaml", profiles: ["dev"], build: .never), on: "docker", replacing: "compose.yaml")
        #expect(document.vm("docker")?.composeFiles == [.init(file: "compose.yaml", profiles: ["dev"], build: .never)])
        #expect(document.yaml.contains("build: never"))
        try document.setComposeFile(.init(file: "compose.yaml"), on: "docker", replacing: "compose.yaml")
        #expect(document.vm("docker")?.composeFiles.first?.isShortForm == true)
        #expect(throws: NativeMessage.self) { try document.setComposeFile(.init(file: "other/compose.yaml"), on: "docker") }
        try document.removeComposeFile("compose.yaml", from: "docker")
        #expect(!document.yaml.contains("composeFiles"))
    }

    @Test func workloadsNeedTheDockerRole() throws {
        var document = try fixture("valid-docker-containers.yaml")
        try document.updateVM("docker", .init(roles: ["router"]))
        #expect(codes(document).contains("DOCKER_ROLE_REQUIRED"))
        #expect(throws: NativeMessage.self) { try document.setContainer(.init(name: "web", image: "nginx"), on: "docker") }
    }

    @Test func validationMirrorsTheCLIRules() throws {
        var document = try fixture("valid-docker-containers.yaml")
        try document.setContainer(.init(name: "both", image: "nginx", build: .init(context: "x"), ports: ["80:http"], restart: "sometimes"), on: "docker")
        let found = codes(document)
        #expect(found.contains("CONTAINER_IMAGE"))
        #expect(found.contains("CONTAINER_PORT"))
        #expect(found.contains("CONTAINER_RESTART"))
        for (spec, valid) in [("80", true), ("8080:80", true), ("127.0.0.1:8080:80/udp", true), ("localhost:1:2", true),
                              ("host:1:2", false), ("1:2:3:4", false), ("", false), ("70000", false)] {
            #expect(TopologyDocument.isValidPublish(spec) == valid, "\(spec)")
        }
    }

    @Test func composeProjectNamesMatchTheCLI() {
        #expect(TopologyDocument.ComposeFile(file: "apps/Api/compose.yaml").projectName(vm: "Docker") == "docker-compose")
        #expect(TopologyDocument.ComposeFile(file: "a b.yml").projectName(vm: "docker") == "docker-a-b")
        #expect(TopologyDocument.ComposeFile(file: "__.yml").projectName(vm: "-") == "__")
    }
}
