import Darwin
import Foundation
import Testing
@testable import SupervisorKit

private struct SettingsFixture {
    let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
    var state: URL { root.appending(path: "state") }
    var folder: URL { root.appending(path: "checkout") }
    var config: URL { folder.appending(path: "hypernetwork.config.yaml") }
    var store: UplinkSettings { UplinkSettings(state: state) }

    init() throws {
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        try """
        # existing comment
        spec:
          project: real-project
          oidc:
            enabled: true
          extension: {untouched: "007"} # keep this
        """.write(to: config, atomically: true, encoding: .utf8)
    }

    func secretServer(afterUpload: @escaping @Sendable () throws -> Void = {}) throws -> WireFixture {
        try WireFixture { request, _ in
            let path = "/v1/projects/real-project/oidc/secret"
            switch (request.method, request.path) {
            case ("GET", path + "/capabilities"): return .http(200, #"{"staging":1}"#)
            case ("POST", path):
                do {
                    let upload = try JSONDecoder().decode(ProjectSecretUpload.self, from: request.body)
                    try ScopedDirectory.projectSecrets(state: state, project: "real-project", create: false).fill(upload)
                    try afterUpload()
                    return .http(200, #"{"slot":"\#(upload.slot.uuidString)"}"#)
                } catch { return .http(400, #"{"error":{"code":"bad_request"}}"#) }
            default: return .http(404, "{}")
            }
        }
    }

    func close() { try? FileManager.default.removeItem(at: root) }
}

@Test func finishingAnEditReleasesTheLockEvenIfAChildInheritedTheDescriptor() throws {
    let f = try SettingsFixture()
    defer { f.close() }
    let dir = try ScopedDirectory(root: f.folder)
    let name = ".hypernetwork.config.yaml.lock"
    let edit = try dir.lock(name)
    let inherited = dup(edit.fileDescriptor)
    try #require(inherited >= 0)
    defer { close(inherited) }
    #expect(throws: SettingsError.busy) { try dir.withLock(name) {} }
    ScopedDirectory.unlock(edit)
    try dir.withLock(name) {}
}

@Test func hostAndProjectUplinksUseSeparateFilesAndPrivateSecrets() async throws {
    let f = try SettingsFixture()
    defer { f.close() }
    let store = f.store
    let original = try String(contentsOf: f.config, encoding: .utf8)
    let stack = UplinkScope.stack(f.folder)
    let server = try f.secretServer()
    defer { server.close() }
    let client = SupervisorClient(endpoint: try .resolve(environment: server.environment))
    let initialStack = try store.load(stack)
    var host = Uplink()
    host.type = .github
    host.clientID = "host-id"
    let hostSnapshot = try store.load(.host)
    await #expect(throws: SettingsError.missingSecret) { try await store.save(host, secret: "", replacing: hostSnapshot) }
    #expect(!FileManager.default.fileExists(atPath: f.state.appending(path: "config/oidc-uplink.yaml").path))
    let savedHost = try await store.save(host, secret: "host-fixture", replacing: hostSnapshot)
    #expect(savedHost.secretPresent)
    #expect(try String(contentsOf: f.config, encoding: .utf8) == original)
    var override = Uplink()
    override.clientID = "stack-id"
    override.clientSecretFile = "uplink-secret"
    let saved = try await store.save(override, secret: "stack-fixture", replacing: initialStack, client: client)
    #expect(saved.uplink == override)
    let yaml = try String(contentsOf: f.config, encoding: .utf8)
    #expect(yaml.contains("extension: {untouched: \"007\"} # keep this"))
    #expect(!yaml.contains("stack-fixture"))
    #expect(try store.load(.host).uplink?.clientID == "host-id")
    for (path, value) in [("config/oidc/client-secret", "host-fixture"),
                          ("projects/real-project/oidc/uplink-secret", "stack-fixture")] {
        let url = f.state.appending(path: path)
        #expect(try String(contentsOf: url, encoding: .utf8) == value + "\n")
        #expect(try FileManager.default.attributesOfItem(atPath: url.path)[.posixPermissions] as? Int == 0o600)
    }
    await #expect(throws: SettingsError.changed) { try await store.save(nil, secret: "", replacing: initialStack) }
    let kept = try await store.save(override, secret: "  ", replacing: saved, client: client)
    #expect(kept.secretPresent)
    _ = try await store.save(nil, secret: "", replacing: kept, client: client)
    #expect(try String(contentsOf: f.state.appending(path: "projects/real-project/oidc/uplink-secret"), encoding: .utf8) == "stack-fixture\n")
    #expect(server.requests.map { $0.method + " " + $0.path } == [
        "GET /v1/projects/real-project/oidc/secret/capabilities", "POST /v1/projects/real-project/oidc/secret"
    ])
    #expect(try String(contentsOf: f.config, encoding: .utf8) == original)
}

@Test func secretsRejectTraversalAndSymlinksIncludingMissingTargets() throws {
    let f = try SettingsFixture()
    defer { f.close() }
    let fm = FileManager.default
    let outside = f.root.appending(path: "outside")
    let config = f.state.appending(path: "config")
    try fm.createDirectory(at: outside, withIntermediateDirectories: true)
    try fm.createDirectory(at: config, withIntermediateDirectories: true)
    try fm.createSymbolicLink(at: config.appending(path: "oidc"), withDestinationURL: outside)
    #expect(throws: (any Error).self) { try f.store.load(.host) }
    try fm.removeItem(at: config.appending(path: "oidc"))
    try fm.createDirectory(at: config.appending(path: "oidc"), withIntermediateDirectories: false)
    let missing = outside.appending(path: "missing")
    try fm.createSymbolicLink(at: config.appending(path: "oidc/client-secret"), withDestinationURL: missing)
    #expect(throws: (any Error).self) { try f.store.load(.host) }
    #expect(!fm.fileExists(atPath: missing.path))
    let yaml = try String(contentsOf: f.config, encoding: .utf8)
    try yaml.replacingOccurrences(of: "real-project", with: "../outside").write(to: f.config, atomically: true, encoding: .utf8)
    #expect(throws: SettingsError.invalidPath) { try f.store.load(.stack(f.folder)) }
}

@Test func externalLinksAndIssuersValidateBeforeAnyWrite() async throws {
    for invalid in ["file:///etc/hosts", "javascript:void(0)", "http://", "https://abc\nx", "custom://host"] {
        #expect(throws: SettingsError.invalidURL) { try HostLinks.webURL(invalid) }
    }
    #expect(try HostLinks.webURL("https://example.test/a").host == "example.test")
    #expect(try HostLinks.webURL("http://example.test/a").scheme == "http")
    let f = try SettingsFixture()
    defer { f.close() }
    let original = try f.store.load(.host)
    var value = Uplink()
    value.type = .oidc
    value.issuer = "http://example.test"
    value.clientID = "app"
    await #expect(throws: SettingsError.invalidURL) { try await f.store.save(value, secret: "fixture", replacing: original) }
    #expect(!FileManager.default.fileExists(atPath: f.state.path))
}

@Test @MainActor func preferencesRoundTripEveryTauriValueAndDefaultToSystem() throws {
    let name = "dev.vzctl.fixture." + UUID().uuidString
    let defaults = try #require(UserDefaults(suiteName: name))
    defer { defaults.removePersistentDomain(forName: name) }
    defaults.set(["theme": "future", "locale": "invalid"], forKey: NativePreferences.key)
    let initial = NativePreferences(defaults: defaults)
    #expect(initial.theme == .system && initial.language == .system)
    defaults.set(["theme": 1, "locale": "deDE"], forKey: NativePreferences.key)
    let mixed = NativePreferences(defaults: defaults)
    #expect(mixed.theme == .system && mixed.language == .deDE)
    for locale in NativeLanguage.allCases {
        for theme in NativeTheme.allCases {
            initial.language = locale
            initial.theme = theme
            let loaded = NativePreferences(defaults: defaults)
            #expect(loaded.language == locale && loaded.theme == theme)
            #expect(defaults.dictionary(forKey: NativePreferences.key) as? [String: String] ==
                    ["locale": locale.rawValue, "theme": theme.rawValue])
        }
    }
}

@Test(arguments: [
    (["fr-CH", "de-CH", "en-US"], NativeLanguage.deDE),
    (["en-GB", "de-DE"], NativeLanguage.enUS),
    (["fr-CH"], NativeLanguage.enUS),
    ([], NativeLanguage.enUS),
])
func systemLanguageUsesTheFirstSupportedPreference(languages: [String], expected: NativeLanguage) {
    #expect(NativeLanguage.preferred(for: languages) == expected)
}

@Test func secretRotationRepairsModeAndANewCustomReferenceIsRejected() async throws {
    let f = try SettingsFixture()
    defer { f.close() }
    let initial = try f.store.load(.stack(f.folder))
    var override = Uplink()
    override.clientSecretFile = "/other/secret"
    await #expect(throws: SettingsError.invalidPath) { try await f.store.save(override, secret: "", replacing: initial) }
    override.clientSecretFile = "uplink-secret"
    let server = try f.secretServer()
    defer { server.close() }
    let client = SupervisorClient(endpoint: try .resolve(environment: server.environment))
    let existing = try await f.store.save(override, secret: "first", replacing: initial, client: client)
    let url = f.state.appending(path: "projects/real-project/oidc/uplink-secret")
    try FileManager.default.setAttributes([.posixPermissions: 0o644], ofItemAtPath: url.path)
    #expect(existing.secretPresent)
    let annotated = try String(contentsOf: f.config, encoding: .utf8)
        .replacingOccurrences(of: "clientSecretFile: uplink-secret",
                              with: "clientSecretFile: uplink-secret # chosen here\n      futureField: {code: '007'}")
    try annotated.write(to: f.config, atomically: true, encoding: .utf8)
    let loaded = try f.store.load(.stack(f.folder))
    _ = try await f.store.save(override, secret: "second", replacing: loaded, client: client)
    #expect(try String(contentsOf: f.config, encoding: .utf8) == annotated)
    var edited = override
    edited.clientID = "new-id"
    _ = try await f.store.save(edited, secret: "", replacing: loaded, client: client)
    let editedYAML = try String(contentsOf: f.config, encoding: .utf8)
    #expect(editedYAML.contains("clientSecretFile: uplink-secret # chosen here"))
    #expect(editedYAML.contains("futureField: {code: '007'}"))
    #expect(try String(contentsOf: url, encoding: .utf8) == "second\n")
    #expect(try FileManager.default.attributesOfItem(atPath: url.path)[.posixPermissions] as? Int == 0o600)
}

@Test func olderSupervisorStopsBeforeCreatingALockDirectoryOrFile() async throws {
    let f = try SettingsFixture()
    defer { f.close() }
    let server = try WireFixture { _, _ in .http(404, #"{"error":{"code":"not_found"}}"#) }
    defer { server.close() }
    let client = SupervisorClient(endpoint: try .resolve(environment: server.environment))
    let stack = try f.store.load(.stack(f.folder))
    let before = try Data(contentsOf: f.config)
    var value = Uplink()
    value.clientSecretFile = "uplink-secret"
    await #expect(throws: SettingsError.secretStagingUnsupported) {
        try await f.store.save(value, secret: "fixture", replacing: stack, client: client)
    }
    #expect(server.requests.map(\.method) == ["GET"])
    #expect(server.requests.allSatisfy { $0.body.isEmpty })
    #expect(try Data(contentsOf: f.config) == before)
    #expect(try FileManager.default.contentsOfDirectory(atPath: f.folder.path) == ["hypernetwork.config.yaml"])
    #expect(!FileManager.default.fileExists(atPath: f.state.path))
    let message = NativeMessage(SettingsError.secretStagingUnsupported)
    #expect(message.text(.deDE).contains("aktualisiere den Supervisor"))
    #expect(message.text(.enUS).contains("Update the supervisor"))
}

@Test func concurrentEditorsPublishOnlyTheWinningPair() async throws {
    let f = try SettingsFixture()
    defer { f.close() }
    let server = try f.secretServer()
    defer { server.close() }
    let client = SupervisorClient(endpoint: try .resolve(environment: server.environment))
    let stack = try f.store.load(.stack(f.folder))
    @Sendable func edit(_ id: String) async throws -> Bool {
        var value = Uplink()
        value.clientSecretFile = "uplink-secret"
        value.clientID = id
        do {
            _ = try await f.store.save(value, secret: id + "-secret", replacing: stack, client: client)
            return true
        } catch SettingsError.busy { return false }
        catch SettingsError.changed { return false }
    }
    async let a = edit("a")
    async let b = edit("b")
    let (first, second) = try await (a, b)
    #expect(first != second)
    let winner = first ? "a" : "b"
    #expect(try f.store.load(.stack(f.folder)).uplink?.clientID == winner)
    let secret = f.state.appending(path: "projects/real-project/oidc/uplink-secret")
    #expect(try String(contentsOf: secret, encoding: .utf8) == winner + "-secret\n")
    #expect(server.requests.filter { $0.method == "POST" }.count == 1)
}

@Test(arguments: [false, true])
func failedYAMLPublicationRollsBackNewAndRotatedSecrets(previous: Bool) async throws {
    let f = try SettingsFixture()
    defer { f.close() }
    let dir = try ScopedDirectory.projectSecrets(state: f.state, project: "real-project", create: true)
    if previous { try dir.stage("prior", as: "uplink-secret").commit() }
    let original = try Data(contentsOf: f.config)
    let stack = try f.store.load(.stack(f.folder))
    let server = try f.secretServer {
        // Remove the staged YAML after the upload, before renameat publishes the pair.
        let files = try FileManager.default.contentsOfDirectory(atPath: f.folder.path)
        let temp = try #require(files.first { $0.hasPrefix(".vzctl-") })
        try FileManager.default.removeItem(at: f.folder.appending(path: temp))
    }
    defer { server.close() }
    var value = Uplink()
    value.clientSecretFile = "uplink-secret"
    let client = SupervisorClient(endpoint: try .resolve(environment: server.environment))
    await #expect(throws: POSIXError.self) {
        try await f.store.save(value, secret: "replacement", replacing: stack, client: client)
    }
    #expect(try Data(contentsOf: f.config) == original)
    #expect(try dir.exists("uplink-secret") == previous)
    if previous { #expect(try dir.read("uplink-secret") == "prior") }
    let files = try FileManager.default.contentsOfDirectory(atPath: f.state.appending(path: "projects/real-project/oidc").path)
    #expect(!files.contains { $0.hasPrefix(".vzctl-") })
}

@Test func externalYAMLEditDuringUploadWinsWithoutPublishingTheSecret() async throws {
    let f = try SettingsFixture()
    defer { f.close() }
    let snapshot = try f.store.load(.stack(f.folder))
    let changed = try String(contentsOf: f.config, encoding: .utf8) + "\n# external edit"
    let server = try f.secretServer { try changed.write(to: f.config, atomically: true, encoding: .utf8) }
    defer { server.close() }
    let client = SupervisorClient(endpoint: try .resolve(environment: server.environment))
    var value = Uplink()
    value.clientSecretFile = "uplink-secret"
    await #expect(throws: SettingsError.changed) {
        try await f.store.save(value, secret: "fixture", replacing: snapshot, client: client)
    }
    #expect(try String(contentsOf: f.config, encoding: .utf8) == changed)
    #expect(try !f.store.load(.stack(f.folder)).secretPresent)
}

@Test func rejectedUploadLeavesEarlierConfigurationAndSecretIntact() async throws {
    let f = try SettingsFixture()
    defer { f.close() }
    let dir = try ScopedDirectory.projectSecrets(state: f.state, project: "real-project", create: true)
    try dir.stage("prior", as: "uplink-secret").commit()
    let yaml = try Data(contentsOf: f.config)
    let stack = try f.store.load(.stack(f.folder))
    let server = try f.secretServer { throw POSIXError(.EIO) }
    defer { server.close() }
    let client = SupervisorClient(endpoint: try .resolve(environment: server.environment))
    var value = Uplink()
    value.clientSecretFile = "uplink-secret"
    await #expect(throws: SettingsError.secretSaveFailed) {
        try await f.store.save(value, secret: "replacement", replacing: stack, client: client)
    }
    #expect(try Data(contentsOf: f.config) == yaml && dir.read("uplink-secret") == "prior")
    #expect(server.requests.map(\.method) == ["GET", "POST"])
}

@Test func inlineOIDCMapKeepsAdjacentFieldsAndComments() async throws {
    let f = try SettingsFixture()
    defer { f.close() }
    let original = "# before\nspec: {project: real-project, oidc: {}, future: '007'} # after\n"
    try original.write(to: f.config, atomically: true, encoding: .utf8)
    let stack = try f.store.load(.stack(f.folder))
    let server = try f.secretServer()
    defer { server.close() }
    var value = Uplink()
    value.clientSecretFile = "uplink-secret"
    let client = SupervisorClient(endpoint: try .resolve(environment: server.environment))
    let saved = try await f.store.save(value, secret: "fixture", replacing: stack, client: client)
    let yaml = try String(contentsOf: f.config, encoding: .utf8)
    #expect(yaml.hasPrefix("# before\nspec: {project: real-project, oidc: {"))
    #expect(yaml.hasSuffix("future: '007'} # after\n"))
    _ = try await f.store.save(nil, secret: "", replacing: saved, client: client)
    #expect(try String(contentsOf: f.config, encoding: .utf8) == original)
}

@Test func multilineFlowFallbackPreservesCommentsWithoutCopyingScalarContents() async throws {
    let f = try SettingsFixture()
    defer { f.close() }
    let source = """
    # header
    spec:
      project: real-project
      oidc: {enabled: true, # first annotation
        extension: "literal # data"} # second annotation
      extension: | # scalar annotation
        # literal scalar content
    """
    try source.write(to: f.config, atomically: true, encoding: .utf8)
    let stack = try f.store.load(.stack(f.folder))
    var value = Uplink()
    value.clientID = "fixture"
    _ = try await f.store.save(value, secret: "", replacing: stack)
    let yaml = try String(contentsOf: f.config, encoding: .utf8)
    for expected in ["# header", "# first annotation", "# second annotation", "# scalar annotation",
                     "# literal scalar content", "# data"] {
        #expect(yaml.components(separatedBy: expected).count == 2)
    }
}
