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

    func close() { try? FileManager.default.removeItem(at: root) }
}

@Test func hostAndProjectUplinksUseSeparateFilesAndPrivateSecrets() throws {
    let f = try SettingsFixture()
    defer { f.close() }
    let store = f.store
    let original = try String(contentsOf: f.config, encoding: .utf8)
    let stack = UplinkScope.stack(f.folder)
    let initialStack = try store.load(stack)
    var host = Uplink()
    host.type = .github
    host.clientID = "host-id"
    let hostSnapshot = try store.load(.host)
    #expect(throws: SettingsError.missingSecret) { try store.save(host, secret: "", replacing: hostSnapshot) }
    #expect(!FileManager.default.fileExists(atPath: f.state.appending(path: "config/oidc-uplink.yaml").path))
    let savedHost = try store.save(host, secret: "host-fixture", replacing: hostSnapshot)
    #expect(savedHost.secretPresent)
    #expect(try String(contentsOf: f.config, encoding: .utf8) == original)
    var override = Uplink()
    override.clientID = "stack-id"
    override.clientSecretFile = "uplink-secret"
    let saved = try store.save(override, secret: "stack-fixture", replacing: initialStack)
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
    #expect(throws: SettingsError.changed) { try store.save(nil, secret: "", replacing: initialStack) }
    _ = try store.save(nil, secret: "", replacing: saved)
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

@Test func externalLinksAndIssuersValidateBeforeAnyWrite() throws {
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
    #expect(throws: SettingsError.invalidURL) { try f.store.save(value, secret: "fixture", replacing: original) }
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

@Test func secretRotationRepairsModeAndANewCustomReferenceIsRejected() throws {
    let f = try SettingsFixture()
    defer { f.close() }
    let initial = try f.store.load(.stack(f.folder))
    var override = Uplink()
    override.clientSecretFile = "/other/secret"
    #expect(throws: SettingsError.invalidPath) { try f.store.save(override, secret: "", replacing: initial) }
    override.clientSecretFile = "uplink-secret"
    let existing = try f.store.save(override, secret: "first", replacing: initial)
    let url = f.state.appending(path: "projects/real-project/oidc/uplink-secret")
    try FileManager.default.setAttributes([.posixPermissions: 0o644], ofItemAtPath: url.path)
    _ = try f.store.save(override, secret: "second", replacing: existing)
    #expect(try String(contentsOf: url, encoding: .utf8) == "second\n")
    #expect(try FileManager.default.attributesOfItem(atPath: url.path)[.posixPermissions] as? Int == 0o600)
}
