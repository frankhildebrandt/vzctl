import AppKit
import SupervisorKit
import SwiftUI
import Testing
@testable import VzctlMacApp

actor TopologyFixture: TopologyFiles {
    struct Write: Equatable, Sendable {
        let file: ProjectTopologyFiles.File
        let text: String
        let expected: String?
    }

    static let yaml = """
    # project
    apiVersion: hypernetwork/v1
    kind: Environment
    metadata: { name: t }
    spec:
      project: t
      images: { base: { from: ubuntu-latest, role: base, tag: v1 } }
      networks:
        lan: { cidr: 10.0.0.0/24, mode: shared }
      vms:
        a: { from: base, disk: 4G, networks: [ { name: lan, ip: 10.0.0.10 } ], x-note: kept } # mine
        b: { from: base, disk: 4G, networks: [ { name: lan, ip: 10.0.0.11 } ], dependsOn: [a] }

    """
    static let diagram = #"{"schemaVersion":1,"nodes":{"vm:a":{"x":1,"y":2}},"edges":{},"future":true}"#

    private(set) var yaml = TopologyFixture.yaml
    private(set) var layout: String? = TopologyFixture.diagram
    private(set) var writes: [Write] = []
    private var failing: Set<ProjectTopologyFiles.File> = []
    private var validation: Bool? = true
    private var paused = false
    private var waiting: [CheckedContinuation<Void, Never>] = []

    func config() -> String { yaml }
    func diagram() -> String? { layout }

    func write(_ file: ProjectTopologyFiles.File, text: String, expected: String?) async throws {
        writes.append(.init(file: file, text: text, expected: expected))
        if paused { await withCheckedContinuation { waiting.append($0) } }
        if failing.contains(file) { throw NativeMessage("Schreibfehler", "Write failure") }
        guard (file == .config ? yaml : layout) == expected else { throw NativeMessage("Konflikt", "Conflict") }
        if file == .config { yaml = text } else { layout = text }
    }

    func validate() throws -> Bool {
        guard let validation else { throw NativeMessage("aus", "off") }
        return validation
    }

    func fail(_ files: Set<ProjectTopologyFiles.File>) { failing = files }
    func setValidation(_ result: Bool?) { validation = result }
    func replace(yaml: String, layout: String?) { self.yaml = yaml; self.layout = layout }
    func pauseWrites() { paused = true }
    func resumeWrites() {
        paused = false
        waiting.forEach { $0.resume() }
        waiting = []
    }
}

@MainActor struct TopologyEditorTests {
    private let files = TopologyFixture()

    private func editor() async -> TopologyEditorModel {
        let model = TopologyEditorModel(project: .init(id: "t", path: "/t", name: "t"), windowID: UUID(), files: files)
        await model.load()
        return model
    }

    @Test func savesConfigThenLayoutThenValidates() async {
        let model = await editor()
        #expect(!model.hasChanges && model.scopeID == "t")
        model.select(.vm("a"))
        #expect(model.change { try $0.renameVM("a", to: "web") })
        #expect(model.hasChanges)
        model.requestSave()
        #expect(model.reviewing)
        #expect(model.changes.map { $0.message.text(.deDE) } == ["VM a heißt jetzt web", "VM b: dependsOn [web]"])
        await model.save()
        let writes = await files.writes
        #expect(writes.map(\.file) == [.config, .diagram])
        #expect(writes.map(\.expected) == [TopologyFixture.yaml, TopologyFixture.diagram])
        #expect(writes[0].text == TopologyFixture.yaml.replacing("    a:", with: "    web:").replacing("[a]", with: "[web]"))
        #expect(writes[1].text == TopologyFixture.diagram.replacing("vm:a", with: "vm:web"))
        #expect(!model.hasChanges && model.notice?.text(.deDE) == "Gespeichert und validiert.")
        await model.save()
        #expect(await files.writes.count == 2)
    }

    @Test func followsTheFilesButKeepsADraft() async {
        let model = await editor()
        let edited = TopologyFixture.yaml.replacing("10.0.0.11", with: "10.0.0.12")
        await files.replace(yaml: edited, layout: TopologyFixture.diagram)
        await model.follow()
        #expect(model.document?.yaml == edited && !model.hasChanges && !model.changedOutside)

        #expect(model.change { try $0.renameVM("a", to: "web") })
        let draft = model.document
        await files.replace(yaml: TopologyFixture.yaml, layout: TopologyFixture.diagram)
        await model.follow()
        #expect(model.document == draft && model.changedOutside)
        await model.reload()
        #expect(model.document?.yaml == TopologyFixture.yaml && !model.changedOutside)
    }

    @Test func unchangedLayoutIsNeitherWrittenNorCreated() async {
        await files.replace(yaml: TopologyFixture.yaml, layout: nil)
        let model = await editor()
        model.createVM()
        await files.setValidation(false)
        await model.save()
        #expect(await files.writes.map(\.file) == [.config])
        #expect(await files.layout == nil)
        #expect(model.notice?.text(.enUS) == "Saved. CLI validation reported errors.")
        model.createVM()
        #expect(model.notice == nil)
        await files.setValidation(nil)
        await model.save()
        #expect(model.notice?.text(.enUS) == "Saved (CLI validate unavailable).")
    }

    @Test func conflictKeepsTheDraftAndReloadTakesTheNewFile() async {
        let model = await editor()
        model.createNetwork()
        let foreign = TopologyFixture.yaml + "# elsewhere\n"
        await files.replace(yaml: foreign, layout: TopologyFixture.diagram)
        await model.save()
        #expect(model.error?.text(.deDE) == "hypernetwork.config.yaml konnte nicht gespeichert werden. Konflikt")
        #expect(model.hasChanges && model.document?.network("net") != nil)
        #expect(await files.yaml == foreign)
        await model.reload()
        #expect(!model.hasChanges && model.error == nil && model.document?.yaml == foreign)
    }

    @Test func retryAfterAFailedLayoutWritesOnlyTheLayout() async {
        let model = await editor()
        model.change { try $0.renameVM("a", to: "web") }
        await files.fail([.diagram])
        await model.save()
        #expect(model.error?.text(.enUS) == "YAML saved. Could not save the layout. Write failure")
        #expect(model.hasChanges && !model.saving)
        await files.fail([])
        model.change { try $0.updateVM("web", .init(cpus: 3)) }
        await model.save()
        let writes = await files.writes
        #expect(writes.map(\.file) == [.config, .diagram, .config, .diagram])
        #expect(writes[2].expected == writes[0].text)
        #expect(writes[3].expected == TopologyFixture.diagram)
        #expect(!model.hasChanges && model.error == nil)
    }

    @Test func undoReturnsToTheSavedBytes() async {
        let model = await editor()
        model.createNetwork()
        model.createVM(in: "net")
        #expect(model.selected == .vm("host") && model.document?.vm("host")?.nics.first?.network == "net")
        #expect(model.canUndo && !model.canRedo)
        model.undo()
        #expect(model.selection.isEmpty)
        model.undo()
        #expect(!model.hasChanges && !model.canUndo && model.canRedo)
        model.redo()
        #expect(model.hasChanges && model.document?.network("net") != nil)
    }

    @Test func fieldDraftsCountAsChangesAndAreCommittedOrKept() async {
        let model = await editor()
        model.select(.vm("a"))
        let field = TopologyField(element: .vm("a"), key: "name")
        func type(_ text: String) { model.type(text, in: field, stored: "a") { try model.rename(.vm("a"), to: $0) } }
        type("b")
        #expect(model.hasChanges && model.isTyping)
        model.requestSave()
        #expect(!model.reviewing)
        #expect(model.error(of: field)?.text(.deDE) == "VM b existiert bereits")
        #expect(model.text(of: field, stored: "a") == "b")
        await model.save()
        #expect(await files.writes.isEmpty)
        type("a")
        #expect(!model.hasChanges && !model.isTyping)
        type("web")
        #expect(model.commit(field))
        #expect(model.selected == .vm("web") && model.document?.vm("web") != nil)
        model.undo()
        #expect(!model.hasChanges)

        model.type("8", in: .init(element: .vm("b"), key: "cpus"), stored: "") { text in try model.edit { try $0.updateVM("b", .init(cpus: Int(text))) } }
        model.select(.network("lan"))
        #expect(model.document?.vm("b")?.cpus == 8)
    }

    /// Text whose field is gone could neither be fixed nor committed and would block saving.
    @Test func invalidDraftsLeaveWithTheirField() async {
        let model = await editor()
        model.createNetwork()
        model.change { try $0.attach("a", to: "net") }
        func typeInvalid(_ element: TopologyElement, _ key: String) {
            model.type("?", in: .init(element: element, key: key), stored: "") { _ in throw NativeMessage("ungültig", "invalid") }
        }
        typeInvalid(.vm("a"), "ip:net")
        model.confirmDeletion(.interface(vm: "a", network: "net"))
        #expect(!model.isTyping)

        model.allow(from: "lan", to: "internet")
        model.allow(from: "lan", to: "net")
        typeInvalid(.policy("lan-default"), "ports:0")
        model.confirmDeletion(.rule(policy: "lan-default", index: 0))
        #expect(!model.isTyping)

        typeInvalid(.policy("lan-default"), "ports:0")
        model.updateRule("lan-default", 0) { $0.proto = "icmp"; $0.ports = [] }
        #expect(!model.isTyping)
        model.requestSave()
        #expect(model.reviewing)
    }

    @Test func choosingACellKeepsItWhenATypedNameIsApplied() async {
        let model = await editor()
        model.createNetwork()
        model.select(.vm("a"))
        model.type("web", in: .init(element: .vm("a"), key: "name"), stored: "a") { try model.rename(.vm("a"), to: $0) }
        let cell = TopologyEditorModel.Pair(source: "lan", target: "net")
        model.pair = cell
        #expect(model.document?.vm("web") != nil)
        #expect(model.pair == cell && model.selection.isEmpty)
    }

    @Test func deletionAlwaysWaitsForConfirmation() async {
        let model = await editor()
        model.selectAll()
        #expect(model.selection.count == 3)
        model.deleteSelection()
        #expect(model.document?.vms.count == 2)
        let deletion = model.deletion
        #expect(deletion == .elements([.network("lan"), .vm("a"), .vm("b")]))
        model.confirmDeletion(deletion!)
        #expect(model.document?.vms.isEmpty == true && model.selection.isEmpty)
        model.undo()
        model.change { try $0.setAllow($0.ensurePolicy(for: "lan"), [.init(to: "internet", proto: "icmp")]) }
        model.requestDeletion(rule: 0, of: "lan-default")
        #expect(model.document?.policy("lan-default")?.allow.count == 1)
        model.confirmDeletion(model.deletion!)
        #expect(model.document?.policy("lan-default")?.allow.isEmpty == true)
        model.requestDetach("a", from: "lan")
        model.confirmDeletion(model.deletion!)
        #expect(model.error?.text(.deDE) == "Letztes Interface kann nicht entfernt werden")
    }

    @Test func savingLocksEditingAndClosedEditorsHaveNoChanges() async {
        let model = await editor()
        model.createNetwork()
        await files.pauseWrites()
        let save = Task { await model.save() }
        while !model.saving { await Task.yield() }
        let before = model.document
        model.createNetwork()
        model.undo()
        model.selectAll()
        model.deleteSelection()
        #expect(model.document == before && model.deletion == nil)
        await files.resumeWrites()
        await save.value
        model.createNetwork()
        model.close()
        #expect(!model.hasChanges && model.closed)
    }

    @Test func loadErrorsCanBeRetried() async {
        await files.replace(yaml: "spec: [", layout: nil)
        let model = await editor()
        #expect(model.document == nil && model.loadFailed && model.error != nil)
        await files.replace(yaml: TopologyFixture.yaml, layout: "{}")
        await model.reload()
        #expect(model.error?.text(.enUS) == ".vzctl/diagram.json is damaged or has an unknown version.")
        await files.replace(yaml: TopologyFixture.yaml, layout: String(repeating: " ", count: 8 * 1024 * 1024 + 1))
        await model.reload()
        #expect(model.error?.text(.deDE) == "Die Datei überschreitet das REST-Limit von 8 MiB.")
        await files.replace(yaml: TopologyFixture.yaml, layout: nil)
        await model.reload()
        #expect(model.document != nil && model.error == nil && !model.loadFailed)
    }

    @Test func accessMatrixCreatesRulesForOneCell() async {
        let model = await editor()
        model.createNetwork()
        model.allow(from: "lan", to: "net")
        model.pair = .init(source: "lan", target: "net")
        #expect(model.selection.isEmpty)
        #expect(model.document?.policy("lan-default")?.allow == [.init(to: "net", proto: "tcp", ports: [443])])
        #expect(model.document?.access(from: "lan", to: "net").state == .incomplete)
        model.createRoute(from: "lan", to: "net")
        #expect(model.error != nil)
        model.createVM(in: "lan", roles: ["router"])
        model.change { try $0.attach("router", to: "net") }
        #expect(model.document?.access(from: "lan", to: "net").state == .allowed)
        model.createRoute(from: "lan", to: "net")
        #expect(model.document?.route("lan-to-net")?.via == "router")
        model.updateRule("lan-default", 0) { $0.proto = "udp" }
        #expect(model.document?.policy("lan-default")?.allow.first?.proto == "udp")
    }

    @Test func zoomStaysInRange() async {
        let model = await editor()
        model.effectiveZoom = 1
        model.zoomIn()
        #expect(model.zoom == .scale(1.2))
        model.setZoom(9)
        #expect(model.zoom == .scale(2))
        model.actualSize()
        #expect(model.zoom == .scale(1))
        model.zoomToFit()
        #expect(model.zoom == .fit)
    }

    @Test func keyboardSelectionWalksAllElements() async {
        let model = await editor()
        model.selectNext(1)
        #expect(model.selected == .network("lan"))
        model.selectNext(-1)
        #expect(model.selected == .vm("b"))
        model.focusName()
        #expect(model.nameFocusRequest == 1)
        model.clearSelection()
        model.focusName()
        #expect(model.nameFocusRequest == 1)
    }

    /// Elements by identifier, from a window that is never shown.
    private func controls(_ content: some View, _ check: ([String: AnyObject]) throws -> Void) throws {
        _ = NSApplication.shared
        let host = NSHostingView(rootView: content.environment(\.language, .deDE).environment(\.accessibilityEnabled, true).frame(width: 1100, height: 700))
        let window = NSWindow(contentRect: CGRect(x: 0, y: 0, width: 1100, height: 700), styleMask: [.borderless], backing: .buffered, defer: true)
        window.isReleasedWhenClosed = false
        window.contentView = host
        defer { window.contentView = nil; window.close() }
        host.layoutSubtreeIfNeeded()
        var found: [String: AnyObject] = [:]
        func visit(_ element: AnyObject) {
            if let id = element.accessibilityIdentifier?(), !id.isEmpty { found[id] = element }
            let children: [Any]? = element.accessibilityChildren?()
            for child in children ?? [] { visit(child as AnyObject) }
        }
        visit(host)
        #expect(!window.isVisible)
        try check(found)
    }

    /// Title bar items by identifier: the hosting view bridges its toolbar into
    /// a titled window that is never shown.
    private func toolbarControls(_ content: some View, _ check: ([String: AnyObject]) throws -> Void) throws {
        _ = NSApplication.shared
        let host = NSHostingView(rootView: content.environment(\.language, .deDE).environment(\.accessibilityEnabled, true).frame(width: 1400, height: 700))
        host.sceneBridgingOptions = [.toolbars]
        let window = NSWindow(contentRect: CGRect(x: 0, y: 0, width: 1400, height: 700), styleMask: [.titled], backing: .buffered, defer: true)
        window.isReleasedWhenClosed = false
        window.contentView = host
        defer { window.contentView = nil; window.close() }
        host.layoutSubtreeIfNeeded()
        var found: [String: AnyObject] = [:]
        func visit(_ element: AnyObject) {
            if let id = element.accessibilityIdentifier?(), !id.isEmpty { found[id] = element }
            let children: [Any]? = element.accessibilityChildren?()
            for child in children ?? [] { visit(child as AnyObject) }
        }
        for item in window.toolbar?.items ?? [] { if let view = item.view { visit(view) } }
        visit(window)
        #expect(!window.isVisible)
        try check(found)
    }

    /// The title bar carries every editor action. An unshown window does not
    /// dispatch toolbar presses, so the actions run through the model here.
    @Test func toolbarExposesEditorActions() async throws {
        let model = await editor()
        // The segmented view picker is not bridged into an unshown test window.
        let ids = ["topology.add.net", "topology.add.vm", "topology.undo", "topology.redo",
                   "topology.zoom.in", "topology.zoom.out", "topology.zoom.fit", "topology.inspector-toggle", "topology.save"]
        try toolbarControls(TopologyEditorView(model: model)) { found in
            for id in ids { #expect(found[id] != nil, "\(id)") }
            #expect(found["topology.save"]?.accessibilityLabel?() == "Speichern")
        }
        model.createNetwork()
        #expect(model.selected == .network("net"))
        model.requestSave()
        #expect(model.reviewing)
        try controls(TopologySaveReview(model: model)) { found in
            #expect(found["topology.save.cancel"] != nil)
            #expect(found["topology.save.confirm"]?.accessibilityPerformPress?() == true)
        }
        while model.saving { await Task.yield() }
        #expect(await files.writes.map(\.file) == [.config])
    }

    @Test func mapElementsActThroughAccessibility() async throws {
        let model = await editor()
        var opened: [String] = []
        let document = try #require(model.document)
        let states = ["t/a": ProjectVM(id: "t/a", state: "running")]
        let map = TopologyMapView(model: model, document: document, states: states) { opened.append($0) }
        // content() is called outside the view tree and therefore uses the system language.
        let l = NativeLanguage.system
        try controls(map.content(TopologyMapLayout(document), nil)) { found in
            for id in ["topology.node.internet", "topology.node.net:lan", "topology.node.vm:b", "topology.add.vm.lan", "topology.add.net.lane"] { #expect(found[id] != nil, "\(id)") }
            let card = try #require(found["topology.node.vm:a"])
            #expect(card.accessibilityLabel?() == "a, lan 10.0.0.10, " + l("Läuft", "Running"))
            #expect(card.accessibilityPerformPress?() == true)
            #expect(model.selected == .vm("a"))
            let custom: [NSAccessibilityCustomAction]? = card.accessibilityCustomActions?() ?? nil
            let open = try #require(custom?.first { $0.name == l("VM öffnen", "Open VM") })
            _ = open.handler?()
        }
        #expect(opened == ["a"])
        try controls(TopologyDeletionSheet(model: model, deletion: .elements([.vm("a")]))) { found in
            #expect(found["topology.confirm-delete.cancel"] != nil)
            #expect(model.document?.vm("a") != nil)
            #expect(found["topology.confirm-delete.accept"]?.accessibilityPerformPress?() == true)
        }
        #expect(model.document?.vm("a") == nil)
    }
}

struct TopologyMapLayoutTests {
    private func document(_ spec: String) throws -> TopologyDocument {
        try TopologyDocument(yaml: "apiVersion: hypernetwork/v1\nkind: Environment\nmetadata: { name: t }\nspec:\n  project: t\n" + spec, diagram: nil)
    }

    @Test func lanesAndCardsNeverOverlap() throws {
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().appendingPathComponent("../../../../examples/edge-dmz/hypernetwork.config.yaml")
        var document = try TopologyDocument(yaml: String(contentsOf: root, encoding: .utf8), diagram: nil)
        for index in 0..<6 { try document.createVM("m\(index)", network: ["dmz", "lan"][index % 2]) }
        try document.attach("m0", to: "lan")
        try document.setRoute(.init(name: "back", from: "lan", to: "dmz", via: "router"))
        let layout = TopologyMapLayout(document, minimumWidth: 2000)
        #expect(layout.lanes.map(\.network) == ["dmz", "lan", "containers"])
        #expect(layout.size.width >= 2000)
        for (index, card) in layout.cards.enumerated() {
            for other in layout.cards.dropFirst(index + 1) {
                #expect(!card.frame.intersects(other.frame))
                if let trunk = card.trunk, abs(card.frame.midX - other.frame.midX) < 1 {
                    #expect(!trunk.overlaps(other.frame.minY...other.frame.maxY))
                }
            }
            #expect(layout.lane(document.vm(card.vm)!.nics[0].network)!.frame.contains(card.frame))
        }
        for (index, link) in layout.links.enumerated() {
            for other in layout.links.dropFirst(index + 1) {
                #expect(abs(link.center.x - other.center.x) > TopologyMapLayout.linkWidth || abs(link.center.y - other.center.y) >= TopologyMapLayout.linkHeight)
            }
        }
        #expect(layout.links.first { $0.route == "back" }?.pointsDown == false)
        #expect(layout == TopologyMapLayout(document, minimumWidth: 2000))
        for lane in layout.lanes { #expect(!layout.cards.contains { $0.frame.contains(lane.slot) }) }
    }

    @Test func mapScrollsOnlyAsFarAsNeeded() {
        let visible = CGRect(x: 100, y: 100, width: 400, height: 300)
        func scroll(_ x: CGFloat, _ y: CGFloat, _ width: CGFloat = 50, _ height: CGFloat = 50) -> CGPoint? {
            TopologyMapLayout.scroll(to: CGRect(x: x, y: y, width: width, height: height), visible: visible)
        }
        #expect(scroll(200, 200) == nil)
        #expect(scroll(200, 500) == CGPoint(x: 100, y: 250))
        #expect(scroll(20, 10) == CGPoint(x: 20, y: 10))
        #expect(scroll(0, 600, 900, 100) == CGPoint(x: 0, y: 400))
    }

    @Test func showsBrokenAndLooseParts() throws {
        let layout = try TopologyMapLayout(document("""
          networks: { a: { cidr: 10.0.0.0/24 } }
          routes: [ { name: r, from: a, to: gone, via: x } ]
          vms: { x: { from: b, disk: 1G, networks: [] }, y: { from: b, disk: 1G, networks: [ { name: gone, ip: 10.0.0.2 } ] } }
        """))
        #expect(layout.links.map(\.isBroken) == [true])
        #expect(layout.loose.map(\.vm) == ["x", "y"] && layout.cards.isEmpty)
        #expect(layout.addNetwork.minY > layout.loose[0].frame.maxY)
        let empty = try TopologyMapLayout(document("  networks: {}\n"))
        #expect(empty.lanes.isEmpty && empty.size.height > 0)
    }

    @Test func focusCoversRelatedPaths() throws {
        let document = try document("""
          networks: { a: { cidr: 10.0.0.0/24 }, b: { cidr: 10.1.0.0/24, natEgress: false }, c: { cidr: 10.2.0.0/24, natEgress: false } }
          ports: ["80:m:80"]
          routes: [ { name: ab, from: a, to: b, via: r } ]
          vms:
            r: { from: b, disk: 1G, roles: [router], networks: [ { name: a, ip: 10.0.0.2 }, { name: b, ip: 10.1.0.2 } ] }
            m: { from: b, disk: 1G, networks: [ { name: c, ip: 10.2.0.10 } ] }
        """)
        let router = try #require(TopologyFocus([.vm("r")], in: document))
        #expect(router.networks == ["a", "b"] && router.routes == ["ab"] && !router.vms.contains("m"))
        #expect(TopologyFocus([.vm("m")], in: document)?.internet == true)
        #expect(TopologyFocus([.network("a")], in: document)?.networks == ["a", "b"])
        #expect(TopologyFocus([], in: document) == nil)
    }
}
