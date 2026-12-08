import Foundation
import Testing
@testable import SupervisorKit

private func edit(_ source: String, _ change: (YAMLDocument) throws -> YAMLDocument) throws -> String {
    try change(YAMLDocument(source)).source
}

@Suite struct YAMLDocumentTests {
    @Test func scalarEditsKeepQuotesCommentsAndEverythingElse() throws {
        let source = """
        # header
        a:   "one"   # first
        b: 'two' # second
        c: three    # third
        d:
        e: &x !!str 5 # fifth
        """
        #expect(try edit(source) { try $0.setting(["a"], .string("eins")) } == source.replacing("\"one\"", with: "\"eins\""))
        #expect(try edit(source) { try $0.setting(["b"], .string("it's")) } == source.replacing("'two'", with: "'it''s'"))
        #expect(try edit(source) { try $0.setting(["c"], .string("no")) } == source.replacing("three", with: "\"no\""))
        #expect(try edit(source) { try $0.setting(["d"], .int(4)) } == source.replacing("d:\n", with: "d: 4\n"))
        #expect(try edit(source) { try $0.setting(["e"], .string("6")) } == source.replacing("&x !!str 5", with: "&x !!str \"6\""))
        #expect(try edit(source) { try $0.setting(["c"], .string("three")) } == source)
    }

    @Test func addsAndRemovesBlockEntriesWithTheirOwnComments() throws {
        let source = """
        nets:
          # about a
          a:
            cidr: 10.0.0.0/24
            # deep
          # about b
          b: # inline
            cidr: 10.1.0.0/24

        # unrelated
        vms: {}
        """
        #expect(try edit(source) { try $0.removing(["nets", "b"]) } == """
        nets:
          # about a
          a:
            cidr: 10.0.0.0/24
            # deep

        # unrelated
        vms: {}
        """)
        #expect(try edit(source) { try $0.setting(["nets", "c", "cidr"], .string("10.2.0.0/24")) } == """
        nets:
          # about a
          a:
            cidr: 10.0.0.0/24
            # deep
          # about b
          b: # inline
            cidr: 10.1.0.0/24
          c:
            cidr: 10.2.0.0/24

        # unrelated
        vms: {}
        """)
        let emptied = try edit(source) { try $0.removing(["nets", "a"]).removing(["nets", "b"]) }
        #expect(emptied.contains("nets: {}") && emptied.contains("# unrelated\nvms: {}"))
        #expect(try edit(source) { try $0.setting(["vms", "x"], .mapping([.init("roles", .strings(["router"])), .init("ips", .sequence([.mapping([.init("name", .string("a")), .init("ip", .string("10.0.0.2"))])]))])) }
            == source.replacing("vms: {}", with: """
        vms:
          x:
            roles:
              - router
            ips:
              - name: a
                ip: 10.0.0.2
        """))
    }

    @Test func flowCollectionsStayFlow() throws {
        let source = "vms: { a: {roles: [docker], ip: 10.0.0.1}, b: {} } # all\n"
        #expect(try edit(source) { try $0.setting(["vms", "a", "roles"], .strings(["docker", "router"])) }
            == "vms: { a: {roles: [docker, router], ip: 10.0.0.1}, b: {} } # all\n")
        #expect(try edit(source) { try $0.removing(["vms", "a"]) } == "vms: { b: {} } # all\n")
        #expect(try edit(source) { try $0.removing(["vms", "b"]) } == "vms: { a: {roles: [docker], ip: 10.0.0.1} } # all\n")
        #expect(try edit(source) { try $0.setting(["vms", "c", "x"], .string("{y}")) }
            == "vms: { a: {roles: [docker], ip: 10.0.0.1}, b: {}, c: { x: \"{y}\" } } # all\n")
        #expect(try edit(source) { try $0.setting(["vms", "a", "roles"], .sequence([])) }
            == "vms: { a: {roles: [], ip: 10.0.0.1}, b: {} } # all\n")
    }

    @Test func sequencesKeepOtherItemsAndTheirStyle() throws {
        let source = """
        list:
        - name: a # first
          x-keep: 1
        # about b
        - name: b
          ports: [80]

        - { name: c }
        after: 1
        """
        let document = try YAMLDocument(source)
        var items = try #require(document.value["list"]?.items)
        items[1] = .mapping([.init("name", .string("b")), .init("ports", .sequence([.int(80), .int(443)]))])
        #expect(try document.setting(["list"], .sequence(items)).source == source.replacing("[80]", with: "[80, 443]"))
        #expect(try document.setting(["list"], .sequence([items[0], items[2]])).source == """
        list:
        - name: a # first
          x-keep: 1

        - { name: c }
        after: 1
        """)
        let reordered = try document.setting(["list"], .sequence([items[2], items[0], document.value["list"]!.items![1]])).source
        #expect(reordered.hasPrefix("list:\n- { name: c }\n- name: a # first\n  x-keep: 1\n# about b\n- name: b"))
        #expect(reordered.hasSuffix("after: 1"))
        let appended = try document.setting(["list"], .sequence(document.value["list"]!.items! + [.mapping([.init("name", .string("d"))])])).source
        #expect(appended == source.replacing("- { name: c }\n", with: "- { name: c }\n- name: d\n"))
        #expect(try document.removing(["list"]).source == "after: 1")
    }

    @Test func renamesKeysInPlace() throws {
        let source = "vms:\n  \"host\": # primary\n    x-setting: retained # manual\n  other: {}\n"
        #expect(try edit(source) { try $0.applying(.rename(["vms", "host"], to: "web")) } == source.replacing("\"host\"", with: "\"web\""))
        #expect(throws: YAMLDocumentError.self) { try edit(source) { try $0.applying(.rename(["vms", "host"], to: "other")) } }
    }

    @Test func windowsLineBreaksAndByteOrderMarkSurvive() throws {
        let source = "\u{FEFF}a: 1 # é 😀\r\nb:\r\n  c: x\r\n"
        let added = try edit(source) { try $0.setting(["b", "d"], .string("z")) }
        #expect(added == source + "  d: z\r\n")
        #expect(try edit(source) { try $0.setting(["a"], .int(2)) } == source.replacing("a: 1", with: "a: 2"))
        #expect(try edit("a: {}") { try $0.setting(["a", "b"], .int(1)) } == "a:\n  b: 1")
        #expect(try edit("a: 1") { try $0.setting(["b"], .int(1)) } == "a: 1\nb: 1")
    }

    @Test func anchorsAreCopiedOrRefusedButNeverChangedElsewhere() throws {
        let source = "base: &b\n  cidr: x\na: *b\nc: *b # keep\n"
        let copied = try YAMLDocument(source).setting(["c", "cidr"], .string("y"))
        #expect(copied.value["a"]?["cidr"] == .string("x"))
        #expect(copied.value["c"]?["cidr"] == .string("y"))
        #expect(copied.source.contains("# keep"))
        #expect(throws: YAMLDocumentError.unsafeEdit("value")) { try YAMLDocument(source).setting(["base", "cidr"], .string("z")) }
        #expect(throws: YAMLDocumentError.self) { try YAMLDocument(source).removing(["base"]) }
    }

    @Test func refusesEditsThatWouldDropComments() throws {
        let source = "a: [1, # one\n  2]\nb: |\n  # text\n  more\n"
        #expect(throws: YAMLDocumentError.unsafeEdit("comment")) { try YAMLDocument(source).setting(["a"], .sequence([.int(1)])) }
        #expect(throws: YAMLDocumentError.unsafeEdit("block scalar")) { try YAMLDocument(source).setting(["b"], .string("x")) }
        #expect(try edit(source) { try $0.removing(["b"]) } == "a: [1, # one\n  2]\n")
    }

    @Test func rejectsDocumentsItCannotRepresent() {
        #expect(throws: YAMLDocumentError.multipleDocuments) { try YAMLDocument("a: 1\n---\nb: 2\n") }
        #expect(throws: YAMLDocumentError.duplicateKey("a")) { try YAMLDocument("a: 1\na: 2\n") }
        #expect(throws: YAMLDocumentError.unsupportedKey) { try YAMLDocument("? [a]\n: 1\n") }
        #expect(throws: YAMLDocumentError.self) { try YAMLDocument("spec: [unterminated") }
        #expect(throws: YAMLDocumentError.self) { try YAMLDocument("") }
    }

    @Test func stringsAreQuotedWhenAnyReaderCouldMisreadThem() throws {
        for text in ["4096", "1e3", "0x1f", "yes", "Off", "null", "~", "1:30", "2024-01-01", "a: b", "#x", "", " x", "1_000", ".5", "10.5", "é", "a\nb", "-", "*x", "&x", "[a]"] {
            let result = try YAMLDocument("a: x\n").setting(["a"], .string(text))
            #expect(result.value["a"] == .string(text))
            #expect(result.source.contains("\""), "\(text)")
        }
        for text in ["2048MiB", "10.80.1.0/24", "10.80.1.2", "ubuntu-base", "cloud-init/a.yaml", "20G", "web:80", "8080:web:80"] {
            #expect(try edit("a: x\n") { try $0.setting(["a"], .string(text)) } == "a: \(text)\n")
        }
    }

    /// Every removable and replaceable entry of every example keeps unrelated lines.
    @Test func editsOfTheExamplesAreLocal() throws {
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().appendingPathComponent("../../../../examples").standardizedFileURL
        let files = try #require(FileManager.default.enumerator(at: root, includingPropertiesForKeys: nil)?.compactMap { $0 as? URL })
            .filter { $0.lastPathComponent == "hypernetwork.config.yaml" }
        #expect(!files.isEmpty)
        for file in files {
            let source = try String(contentsOf: file, encoding: .utf8)
            let document = try YAMLDocument(source)
            let before = source.components(separatedBy: "\n")
            func visit(_ value: YAMLValue, _ path: YAMLPath) throws {
                for field in value.fields ?? [] {
                    let child = path + [.key(field.key)]
                    let renamed = try document.applying(.rename(child, to: field.key + "-2")).source.components(separatedBy: "\n")
                    #expect(zip(renamed, before).filter { $0 != $1 }.count == 1 && renamed.count == before.count)
                    let removed = try document.removing(child).source
                    #expect(removed.components(separatedBy: "\n").count <= before.count)
                    try visit(field.value, child)
                }
                for (index, item) in (value.items ?? []).enumerated() {
                    _ = try document.applying(.insert(path, index: index, .string("new")))
                    _ = try document.removing(path + [.index(index)])
                    try visit(item, path + [.index(index)])
                }
                if !value.isCollection, !path.isEmpty {
                    let changed = try document.setting(path, .string("changed")).source.components(separatedBy: "\n")
                    #expect(zip(changed, before).filter { $0 != $1 }.count == 1 && changed.count == before.count)
                }
            }
            try visit(document.value, [])
        }
    }
}
