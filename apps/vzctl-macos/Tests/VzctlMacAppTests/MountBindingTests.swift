import Foundation
import SupervisorKit
import Testing
@testable import VzctlMacApp

private func decode<T: Decodable>(_ json: String) throws -> T { try JSONDecoder().decode(T.self, from: Data(json.utf8)) }

@Test func declaredMountsMergeWithLiveMountsByVolumeAndTarget() throws {
    let declared: [DeclaredMount] = try decode("""
    [{"source":"src","target":"/srv/src","readOnly":false},{"source":"cache","target":"/var/cache/app","readOnly":true}]
    """)
    let live: [VMMount] = try decode("""
    [{"name":"src","source":"/Users/me/src","target":"/srv/src","read_only":true},
     {"name":"stray","source":"/tmp/stray","target":"/mnt/stray","read_only":false}]
    """)
    let rows = MountBinding.merge(declared: declared, volumes: ["src": "/declared/src", "cache": "/declared/cache"], live: live)

    #expect(rows.map(\.tag) == ["src", "cache", "stray"])
    #expect(rows.map(\.status) == [.active, .pending, .undeclared])
    #expect(rows.map(\.hostPath) == ["/Users/me/src", "/declared/cache", "/tmp/stray"])
    #expect(rows.map(\.readOnly) == [true, true, false])
    #expect(rows.map(\.removableTag) == ["src", "cache", nil])
}

@Test func runtimeMountsAreActiveAndRemovableWithoutDeclaration() throws {
    let live: [VMMount] = try decode("""
    [{"name":"share","source":"/Users/me/share","target":"/mnt/share","read_only":false}]
    """)
    let rows = MountBinding.merge(declared: nil, volumes: [:], live: live)
    #expect(rows.map(\.status) == [.active])
    #expect(rows.first?.removableTag == "share")
}

@Test func droppedFoldersResolveToProjectVolumesAndSuggestTargets() {
    let volumes = ["code": "/Users/me/project/sub/..", "data": "/Users/me/data"]
    #expect(MountBinding.volume(for: URL(fileURLWithPath: "/Users/me/project"), in: volumes) == "code")
    #expect(MountBinding.volume(for: URL(fileURLWithPath: "/Users/me/other"), in: volumes) == nil)
    #expect(MountBinding.suggestedTarget(for: "/Users/me/Projects/neti") == "/mnt/neti")
    #expect(MountBinding.suggestedTarget(for: "code") == "/mnt/code")
    #expect(MountBinding.suggestedTarget(for: "/") == "/mnt/data")
}

@Test func hostPathsAreShownWithoutDotSegmentsAndWithTilde() {
    #expect(MountBinding.displayPath("/Users/me/Projects/neti/vzctl/..", home: "/Users/me") == "~/Projects/neti")
    #expect(MountBinding.displayPath("/Users/me", home: "/Users/me") == "~")
    #expect(MountBinding.displayPath("/Users/meta/x", home: "/Users/me") == "/Users/meta/x")
}
