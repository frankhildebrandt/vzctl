import Foundation
import Testing
@testable import VzEdge

@Test func edgeServiceConfigsAreStableImmutableAndPrivate() throws {
    let root = FileManager.default.temporaryDirectory
        .appendingPathComponent("vzctl-config-test-\(UUID().uuidString)")
    defer { try? FileManager.default.removeItem(at: root) }
    let first = try EdgeServiceConfiguration.write("one", directory: root, prefix: "Caddyfile")
    let repeated = try EdgeServiceConfiguration.write("one", directory: root, prefix: "Caddyfile")
    let changed = try EdgeServiceConfiguration.write("two", directory: root, prefix: "Caddyfile")
    #expect(first == repeated)
    #expect(changed != first)
    #expect(try String(contentsOfFile: first, encoding: .utf8) == "one")
    #expect(try String(contentsOfFile: changed, encoding: .utf8) == "two")
    #expect(try FileManager.default.contentsOfDirectory(atPath: root.path).count == 2)
    let mode = try FileManager.default.attributesOfItem(atPath: first)[.posixPermissions] as? NSNumber
    #expect(mode?.intValue == 0o600)
}

@Test func pruneDeletesOnlyUnusedConfigsInRootAndProjectFolders() throws {
    let root = FileManager.default.temporaryDirectory
        .appendingPathComponent("vzctl-config-prune-\(UUID().uuidString)")
    defer { try? FileManager.default.removeItem(at: root) }
    let project = root.appendingPathComponent("neti", isDirectory: true)
    let active = try [root, project].map {
        try EdgeServiceConfiguration.write("active", directory: $0, prefix: "Caddyfile")
    }
    for directory in [root, project] {
        _ = try EdgeServiceConfiguration.write("old", directory: directory, prefix: "Caddyfile")
        for name in ["Caddyfile.45379", "Caddyfile.bak", "Caddyfile", "caddy.pid"] {
            try Data().write(to: directory.appendingPathComponent(name))
        }
    }

    EdgeServiceConfiguration.prune(root: root, prefix: "Caddyfile", active: Set(active))

    let kept = ["Caddyfile", "Caddyfile.bak", "caddy.pid"]
    for (directory, path) in zip([root, project], active) {
        let names = try FileManager.default.contentsOfDirectory(atPath: directory.path)
        let expected = kept + [URL(fileURLWithPath: path).lastPathComponent]
        #expect(Set(names).subtracting(["neti"]) == Set(expected))
    }
}

@Test func pruneStopsAtItsLimit() throws {
    let root = FileManager.default.temporaryDirectory
        .appendingPathComponent("vzctl-config-limit-\(UUID().uuidString)")
    defer { try? FileManager.default.removeItem(at: root) }
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    for index in 0..<5 { try Data().write(to: root.appendingPathComponent("Caddyfile.\(index)")) }
    EdgeServiceConfiguration.prune(root: root, prefix: "Caddyfile", active: [], limit: 3)
    #expect(try FileManager.default.contentsOfDirectory(atPath: root.path).count == 2)
}
