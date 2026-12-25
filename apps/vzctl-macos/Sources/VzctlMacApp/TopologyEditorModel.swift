import Foundation
import Observation
import SupervisorKit

enum TopologyView: String, CaseIterable, Identifiable {
    case map, access, list
    var id: Self { self }

    func label(_ l: NativeLanguage) -> String {
        switch self {
        case .map: l("Karte", "Map")
        case .access: l("Zugriff", "Access")
        case .list: l("Liste", "List")
        }
    }

    var symbol: String {
        switch self {
        case .map: "point.3.connected.trianglepath.dotted"
        case .access: "checkerboard.shield"
        case .list: "list.bullet"
        }
    }
}

/// One text field of the inspector. Its draft survives until it is committed,
/// undone or its element disappears.
struct TopologyField: Hashable {
    let element: TopologyElement
    let key: String
}

/// Draft, history and file state of one project's topology in one window.
@MainActor @Observable
final class TopologyEditorModel {
    struct Pair: Hashable { let source, target: String }

    enum Deletion: Equatable, Identifiable {
        case elements([TopologyElement])
        case rule(policy: String, index: Int)
        case interface(vm: String, network: String)
        case container(vm: String, name: String)
        case composeFile(vm: String, file: String)
        var id: String { String(describing: self) }
    }

    /// A VM card dropped onto another lane.
    struct Drop: Equatable, Identifiable {
        let vm, network: String
        var id: String { vm + ">" + network }
    }

    private struct Draft {
        var text: String
        let apply: (String) throws -> Void
        var error: NativeMessage?
    }

    nonisolated let sessionID = UUID()
    let project: SupervisorProject
    let windowID: UUID
    var scopeID: String { project.id }

    private(set) var loading = false
    private(set) var saving = false
    private(set) var closed = false
    /// The project could not be loaded, saved or changed.
    private(set) var error: NativeMessage?
    private(set) var loadFailed = false
    /// Set after a successful save until dismissed or edited again.
    private(set) var notice: NativeMessage?
    private(set) var history: TopologyHistory?
    private(set) var issues: [TopologyIssue] = []

    var view: TopologyView = .map
    var selection: Set<TopologyElement> = [] {
        didSet {
            guard selection != oldValue else { return }
            commitDrafts()
            if !selection.isEmpty { pair = nil }
        }
    }
    /// Cell selected in the access matrix.
    var pair: Pair? {
        didSet { if pair != nil, pair != oldValue { commitDrafts(); selection = [] } }
    }
    var deletion: Deletion?
    var drop: Drop?
    var reviewing = false
    var confirmingReload = false
    var inspectorVisible = true
    /// Increases to move the keyboard focus into the name field.
    private(set) var nameFocusRequest = 0

    enum Zoom: Equatable { case automatic, fit, scale(CGFloat) }
    /// Automatic fits the map as long as it stays readable.
    private(set) var zoom: Zoom = .automatic
    /// Scale currently shown; the map reports it while fitting.
    var effectiveZoom: CGFloat = 1

    private var drafts: [TopologyField: Draft] = [:]
    @ObservationIgnored private let files: any TopologyFiles
    private var saved: TopologyDocument?

    init(project: SupervisorProject, windowID: UUID, files: any TopologyFiles) {
        self.project = project
        self.windowID = windowID
        self.files = files
    }

    var document: TopologyDocument? { history?.current }
    var canEdit: Bool { document != nil && !saving && !loading && !closed }

    /// Includes text that is still being typed in an inspector field.
    var hasChanges: Bool {
        guard !closed, let document, let saved else { return false }
        return document != saved || !drafts.isEmpty
    }

    var changes: [TopologyChange] {
        guard let document, let saved else { return [] }
        return document.changes(since: saved)
    }

    // MARK: Loading and saving

    private static let byteLimit = 8 * 1024 * 1024

    func load() async {
        guard !loading, !saving, !closed, history == nil || loadFailed else { return }
        await read()
    }

    /// The files changed on disk while this window holds a draft.
    private(set) var changedOutside = false

    /// Shows changes made by the CLI, an editor or another window. A draft is
    /// never replaced; the user decides about it.
    func follow() async {
        guard canEdit, let saved, let yaml = try? await files.config() else { return }
        let diagram: String?
        do { diagram = try await files.diagram() } catch { return }
        guard canEdit, self.saved == saved else { return }
        guard yaml != saved.yaml || diagram != saved.diagram else { changedOutside = false; return }
        if hasChanges || reviewing || deletion != nil || drop != nil { changedOutside = true } else { await read() }
    }

    /// Discards the draft. Callers confirm first when `hasChanges`.
    func reload() async {
        guard !loading, !saving, !closed else { return }
        await read()
    }

    private func read() async {
        loading = true
        defer { loading = false }
        do {
            let yaml = try await files.config()
            let diagram = try await files.diagram()
            guard !closed else { return }
            guard yaml.utf8.count <= Self.byteLimit, (diagram?.utf8.count ?? 0) <= Self.byteLimit else { throw Self.tooLarge }
            let document = try TopologyDocument(yaml: yaml, diagram: diagram)
            saved = document
            history = TopologyHistory(document)
            drafts = [:]
            error = nil
            notice = nil
            loadFailed = false
            changedOutside = false
            refresh()
        } catch {
            guard !closed else { return }
            loadFailed = history == nil
            self.error = NativeMessage(error)
        }
    }

    /// Shows what would change. Intended for ⌘S and the Save button.
    func requestSave() {
        guard canEdit, hasChanges, commitDrafts(), document != saved else { return }
        error = nil
        reviewing = true
    }

    /// Config first, then layout, then validation, as agreed with the supervisor.
    func save() async { await startSave()?.value }

    /// Locks the draft before returning, so a save never competes with edits or Quit.
    @discardableResult
    func startSave() -> Task<Void, Never>? {
        guard canEdit, commitDrafts(), let document, let previous = saved, document != previous else { return nil }
        saving = true
        error = nil
        notice = nil
        return Task {
            await write(document, over: previous)
            saving = false
        }
    }

    private func write(_ document: TopologyDocument, over previous: TopologyDocument) async {
        do {
            guard document.yaml.utf8.count <= Self.byteLimit, (document.diagram?.utf8.count ?? 0) <= Self.byteLimit else { throw Self.tooLarge }
            if !document.yaml.utf8.elementsEqual(previous.yaml.utf8) {
                try await files.write(.config, text: document.yaml, expected: previous.yaml)
            }
        } catch {
            let detail = NativeMessage(error)
            self.error = NativeMessage("hypernetwork.config.yaml konnte nicht gespeichert werden. \(detail.text(.deDE))",
                                       "Could not save hypernetwork.config.yaml. \(detail.text(.enUS))")
            return
        }
        // From here on the YAML is current on disk, whatever happens to the layout.
        if let written = try? TopologyDocument(yaml: document.yaml, diagram: previous.diagram) { saved = written }
        do {
            if let layout = document.diagram, layout != previous.diagram {
                try await files.write(.diagram, text: layout, expected: previous.diagram)
            }
            saved = document
        } catch {
            let detail = NativeMessage(error)
            self.error = NativeMessage("YAML gespeichert. Das Layout konnte nicht gespeichert werden. \(detail.text(.deDE))",
                                       "YAML saved. Could not save the layout. \(detail.text(.enUS))")
            return
        }
        do {
            notice = try await files.validate()
                ? NativeMessage("Gespeichert und validiert.", "Saved and validated.")
                : NativeMessage("Gespeichert. CLI-Validate meldet Fehler.", "Saved. CLI validation reported errors.")
        } catch {
            notice = NativeMessage("Gespeichert (CLI-Validate nicht verfügbar).", "Saved (CLI validate unavailable).")
        }
    }

    private static let tooLarge = NativeMessage("Die Datei überschreitet das REST-Limit von 8 MiB.", "The file exceeds the 8 MiB REST limit.")

    func dismissMessages() { error = nil; notice = nil }

    func close() {
        closed = true
        drafts = [:]
    }

    // MARK: Editing

    /// Applies one undoable change. Failures are shown and change nothing.
    @discardableResult
    func change(_ edit: (inout TopologyDocument) throws -> Void) -> Bool {
        do {
            try apply(edit)
            error = nil
            return true
        } catch {
            self.error = NativeMessage(error)
            return false
        }
    }

    private func apply(_ edit: (inout TopologyDocument) throws -> Void) throws {
        guard canEdit else { return }
        try history?.change(edit)
        notice = nil
        refresh()
    }

    var canUndo: Bool { canEdit && (history?.canUndo == true || !drafts.isEmpty) }
    var canRedo: Bool { canEdit && history?.canRedo == true }
    /// While text is being typed, ⌘Z belongs to the text field.
    var isTyping: Bool { !drafts.isEmpty }

    func undo() {
        guard canEdit else { return }
        if drafts.isEmpty { history?.undo() } else { drafts = [:] }
        finishHistoryStep()
    }

    func redo() {
        guard canEdit else { return }
        drafts = [:]
        history?.redo()
        finishHistoryStep()
    }

    private func finishHistoryStep() {
        error = nil
        notice = nil
        refresh()
    }

    private func refresh() {
        guard let document else { return }
        issues = document.validate().sorted { $0.severity < $1.severity }
        drafts = drafts.filter { Self.offers($0.key, in: document) }
        let remaining = selection.filter(document.contains)
        if remaining != selection { selection = remaining }
        if let pair, document.network(pair.source) == nil || pair.target != "internet" && document.network(pair.target) == nil { self.pair = nil }
    }

    /// Whether the inspector still shows this field. Invalid text without its
    /// field could neither be fixed nor committed and would block saving.
    private static func offers(_ field: TopologyField, in document: TopologyDocument) -> Bool {
        let key = field.key.split(separator: ":", maxSplits: 1).map(String.init)
        switch (field.element, key.first, key.last) {
        case (.vm(let name), "ip", let network?):
            return document.vm(name)?.ip(on: network) != nil
        case (.policy(let name), "ports", let position?):
            guard let rules = document.policy(name)?.allow, let index = Int(position), rules.indices.contains(index) else { return false }
            return rules[index].proto != "icmp" || !rules[index].ports.isEmpty
        default:
            return document.contains(field.element)
        }
    }

    func createNetwork() {
        commitDrafts()
        guard let document else { return }
        let name = document.uniqueNetworkName()
        if change({ try $0.createNetwork(name, cidr: document.suggestedCIDR()) }) { reveal(.network(name)) }
    }

    /// Uses the given network, else the one that belongs to the selection.
    func createVM(in network: String? = nil, roles: [String] = []) {
        commitDrafts()
        guard let document else { return }
        let base = roles.contains("docker") ? "docker" : roles.contains("router") ? "router" : "host"
        let name = document.uniqueVMName(base)
        let target = network ?? selectedNetwork
        if change({ try $0.createVM(name, network: target, roles: roles) }) { reveal(.vm(name)) }
    }

    private var selectedNetwork: String? {
        guard let document, let element = selected else { return nil }
        return switch element {
        case .network(let name): name
        case .vm(let name): document.vm(name)?.nics.first?.network
        default: nil
        }
    }

    func createRoute(from source: String, to target: String) {
        commitDrafts()
        guard let document else { return }
        let via = document.routers(from: source, to: target).first?.name ?? document.vms.first(where: \.isRouter)?.name
        guard let via else {
            error = NativeMessage("Zuerst eine VM mit der Rolle router anlegen.", "Create a VM with the router role first.")
            return
        }
        let base = source + "-to-" + target
        var name = base
        var number = 2
        while document.route(name) != nil { name = "\(base)-\(number)"; number += 1 }
        change { try $0.setRoute(.init(name: name, from: source, to: target, via: via)) }
    }

    /// Adds a rule; with several routers the user still has to choose one.
    func allow(from source: String, to target: String) {
        commitDrafts()
        change { document in
            let name = try document.ensurePolicy(for: source)
            let rules = document.policy(name)?.allow ?? []
            try document.setAllow(name, rules + [.init(to: target, proto: "tcp", ports: [443])])
        }
    }

    func updateRule(_ policy: String, _ index: Int, _ update: (inout TopologyDocument.AllowRule) -> Void) {
        guard var rules = document?.policy(policy)?.allow, rules.indices.contains(index) else { return }
        update(&rules[index])
        change { try $0.setAllow(policy, rules) }
    }

    func setVia(_ policy: String, _ via: String?) {
        guard var value = document?.policy(policy) else { return }
        value.via = via
        change { try $0.setPolicy(value) }
    }

    // MARK: Selection

    /// The element shown in the inspector.
    var selected: TopologyElement? { selection.count == 1 ? selection.first : nil }

    func select(_ element: TopologyElement?, extending: Bool = false) {
        guard let element else { selection = []; pair = nil; return }
        if extending {
            if selection.contains(element) { selection.remove(element) } else { selection.insert(element) }
        } else { selection = [element] }
    }

    func reveal(_ element: TopologyElement) {
        select(element)
        inspectorVisible = true
    }

    func selectAll() {
        guard let document else { return }
        selection = Set(document.networks.map { .network($0.name) } + document.vms.map { .vm($0.name) })
    }

    func clearSelection() {
        selection = []
        pair = nil
    }

    func focusName() {
        guard selected != nil else { return }
        inspectorVisible = true
        nameFocusRequest += 1
    }

    /// Elements in inspector order, for arrow keys.
    func selectNext(_ offset: Int) {
        guard let elements = document?.elements, !elements.isEmpty else { return }
        let index = selected.flatMap(elements.firstIndex)
        let next = index.map { ($0 + offset + elements.count) % elements.count } ?? (offset > 0 ? 0 : elements.count - 1)
        select(elements[next])
    }

    // MARK: Deleting

    func deleteSelection() {
        requestDeletion(selection.filter { $0 != .internet }.sorted { $0.id < $1.id })
    }

    func requestDeletion(_ elements: [TopologyElement]) {
        guard canEdit, !elements.isEmpty else { return }
        deletion = .elements(elements)
    }

    func requestDeletion(rule index: Int, of policy: String) { if canEdit { deletion = .rule(policy: policy, index: index) } }
    func requestDetach(_ vm: String, from network: String) { if canEdit { deletion = .interface(vm: vm, network: network) } }
    /// Asks before a container or Compose entry leaves the draft.
    func requestRemoval(_ workload: Deletion) { if canEdit { deletion = workload } }

    func confirmDeletion(_ deletion: Deletion) {
        commitDrafts()
        switch deletion {
        case .elements(let elements): change { try $0.delete(elements) }
        case let .rule(policy, index):
            guard var rules = document?.policy(policy)?.allow, rules.indices.contains(index) else { return }
            rules.remove(at: index)
            discardPorts(of: policy)
            change { try $0.setAllow(policy, rules) }
        case let .interface(vm, network): change { try $0.detach(vm, from: network) }
        case let .container(vm, name): change { try $0.removeContainer(name, from: vm) }
        case let .composeFile(vm, file): change { try $0.removeComposeFile(file, from: vm) }
        }
    }

    // MARK: Field drafts

    func text(of field: TopologyField, stored: String) -> String { drafts[field]?.text ?? stored }
    func error(of field: TopologyField) -> NativeMessage? { drafts[field]?.error }

    func type(_ text: String, in field: TopologyField, stored: String, apply: @escaping (String) throws -> Void) {
        guard canEdit else { return }
        if text == stored { drafts[field] = nil; return }
        drafts[field] = Draft(text: text, apply: apply, error: nil)
    }

    @discardableResult
    func commit(_ field: TopologyField) -> Bool {
        guard let draft = drafts[field] else { return true }
        do {
            // A rename replaces the element, so its other drafts go first.
            if field.key == "name" {
                let others = drafts.keys.filter { $0.element == field.element && $0 != field }
                guard others.map({ commit($0) }).allSatisfy({ $0 }) else { return false }
            }
            try draft.apply(draft.text)
            drafts[field] = nil
            error = nil
            return true
        } catch {
            drafts[field]?.error = NativeMessage(error)
            self.error = NativeMessage(error)
            return false
        }
    }

    func discard(_ field: TopologyField) { drafts[field] = nil }

    /// Port drafts are keyed by position, which shifts when a rule is deleted.
    private func discardPorts(of policy: String) {
        drafts = drafts.filter { $0.key.element != .policy(policy) || !$0.key.key.hasPrefix("ports:") }
    }

    /// Applies text that is still being typed. Invalid text stays visible in its field.
    @discardableResult
    func commitDrafts() -> Bool {
        let names = drafts.keys.sorted { ($0.element.id, $0.key) < ($1.element.id, $1.key) }
        return names.map { commit($0) }.allSatisfy { $0 }
    }

    func edit(_ change: (inout TopologyDocument) throws -> Void) throws { try apply(change) }

    /// Renames and keeps the element selected, unless an access cell was chosen meanwhile.
    func rename(_ element: TopologyElement, to name: String) throws {
        let name = name.trimmingCharacters(in: .whitespaces)
        let next: TopologyElement
        switch element {
        case .internet: return
        case .network(let old): try apply { try $0.renameNetwork(old, to: name) }; next = .network(name)
        case .vm(let old): try apply { try $0.renameVM(old, to: name) }; next = .vm(name)
        case .route(let old):
            guard var route = document?.route(old) else { return }
            route.name = name
            try apply { try $0.setRoute(route, replacing: old) }
            next = .route(name)
        case .policy(let old):
            guard var policy = document?.policy(old) else { return }
            policy.name = name
            try apply { try $0.setPolicy(policy, replacing: old) }
            next = .policy(name)
        }
        drafts = drafts.filter { $0.key.element != element }
        if selection.isEmpty, pair == nil { selection = [next] }
    }

    // MARK: Zoom

    static let zoomRange: ClosedRange<CGFloat> = 0.4...2

    func setZoom(_ value: CGFloat) { zoom = .scale(min(max(value, Self.zoomRange.lowerBound), Self.zoomRange.upperBound)) }
    func zoomIn() { setZoom(effectiveZoom * 1.2) }
    func zoomOut() { setZoom(effectiveZoom / 1.2) }
    func actualSize() { setZoom(1) }
    func zoomToFit() { zoom = .fit }
}
