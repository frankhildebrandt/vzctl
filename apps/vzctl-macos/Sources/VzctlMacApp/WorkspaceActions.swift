import AppKit
import SupervisorKit
import SwiftUI

/// Everything a menu command, the menu bar extra or quick open can ask of a
/// workspace. Confirmations always appear in the window itself.
enum WorkspaceIntent {
    case show(WorkspacePage, SupervisorProject?)
    case showVM(String, SupervisorProject?)
    case stack(StackOperation, SupervisorProject)
    case vm(VMAction, String, SupervisorProject?)
    case createProject, openFolder, quickOpen
    case open(RecentProject)
}

/// Delivers a request from outside a window to exactly one workspace window.
@MainActor @Observable
final class WorkspaceRouter {
    private struct Entry { weak var window: NSWindow? }
    struct Request: Equatable { let id: UUID; let target: UUID? }

    private(set) var request: Request?
    @ObservationIgnored private var intent: WorkspaceIntent?
    @ObservationIgnored private var windows: [UUID: Entry] = [:]
    @ObservationIgnored private var recent: [UUID] = []

    func register(_ id: UUID, window: NSWindow) {
        windows[id] = Entry(window: window)
        if !recent.contains(id) { recent.insert(id, at: 0) }
    }

    func activated(_ id: UUID) {
        recent.removeAll { $0 == id }
        recent.insert(id, at: 0)
    }

    func unregister(_ id: UUID) {
        windows[id] = nil
        recent.removeAll { $0 == id }
        // A new window can still pick up what the closing one did not handle.
        if let request, request.target == id { self.request = Request(id: request.id, target: nil) }
    }

    func send(_ intent: WorkspaceIntent, openWindow: () -> Void) {
        let target = recent.first { windows[$0]?.window != nil }
        self.intent = intent
        request = Request(id: UUID(), target: target)
        bringForward(target, openWindow: openWindow)
    }

    func showWorkspace(openWindow: () -> Void) {
        bringForward(recent.first { windows[$0]?.window != nil }, openWindow: openWindow)
    }

    private func bringForward(_ id: UUID?, openWindow: () -> Void) {
        NSApplication.shared.activate()
        guard let id, let window = windows[id]?.window else { openWindow(); return }
        if window.isMiniaturized { window.deminiaturize(nil) }
        window.makeKeyAndOrderFront(nil)
    }

    func take(for window: UUID) -> WorkspaceIntent? {
        guard let request, request.target == nil || request.target == window else { return nil }
        self.request = nil
        defer { intent = nil }
        return intent
    }
}

/// Finds the NSWindow that hosts a workspace.
struct WindowProbe: NSViewRepresentable {
    let found: (NSWindow) -> Void
    func makeNSView(context: Context) -> NSView { Probe(found: found) }
    func updateNSView(_ nsView: NSView, context: Context) {}

    private final class Probe: NSView {
        let found: (NSWindow) -> Void
        init(found: @escaping (NSWindow) -> Void) { self.found = found; super.init(frame: .zero) }
        @available(*, unavailable)
        required init?(coder: NSCoder) { nil }
        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            if let window { found(window) }
        }
    }
}

/// VM actions from lists, detail, menus and quick open share one busy state per window.
@MainActor @Observable
final class VMPower {
    struct Pending: Identifiable, Equatable {
        let id = UUID()
        let action: VMAction
        let vm: String
    }
    struct Failure: Equatable { let vm: String; let message: NativeMessage }

    var pending: Pending?
    private(set) var busy: Set<String> = []
    private(set) var failure: Failure?
    private let client: SupervisorClient
    @ObservationIgnored var changed: () -> Void = {}

    init(client: SupervisorClient) { self.client = client }

    /// Starting is harmless. Anything that interrupts services asks first.
    func request(_ action: VMAction, vm: String) {
        guard !busy.contains(vm) else { return }
        if action == .start { perform(action, vm: vm) } else { pending = Pending(action: action, vm: vm) }
    }

    func perform(_ action: VMAction, vm: String) {
        perform(vm: vm) { try await $0.lifecycle(action, id: vm) }
    }

    func openDisplay(vm: String) {
        perform(vm: vm) { try await $0.openDisplay(id: vm) }
    }

    private func perform(vm: String, operation: @escaping @MainActor (SupervisorClient) async throws -> Void) {
        guard busy.insert(vm).inserted else { return }
        failure = nil
        Task {
            do { try await operation(client) }
            catch { failure = Failure(vm: vm, message: NativeMessage(error)) }
            busy.remove(vm)
            changed()
        }
    }

    func dismissFailure() { failure = nil }
}

extension VMAction {
    func label(_ l: NativeLanguage) -> String {
        switch self {
        case .start: l("Starten", "Start")
        case .stop: l("Stoppen", "Stop")
        case .restart: l("Neustarten", "Restart")
        }
    }

    /// A trailing ellipsis announces the confirmation.
    func menuLabel(_ l: NativeLanguage) -> String {
        switch self {
        case .start: l("Starten", "Start")
        case .stop: l("Stoppen …", "Stop…")
        case .restart: l("Neustarten …", "Restart…")
        }
    }

    var symbol: String {
        switch self {
        case .start: "play.fill"
        case .stop: "stop.fill"
        case .restart: "arrow.clockwise"
        }
    }

    /// Icon-only power buttons: start green, stop neutral (as on the dashboard).
    func tint(_ palette: WorkspacePalette) -> Color {
        switch self {
        case .start: palette.positive
        case .stop: palette.ink
        case .restart: palette.accent
        }
    }
}

extension ProjectVM {
    var isRunning: Bool { present && state == "running" }
    var canStart: Bool { present && (state == "stopped" || state == "failed") }

    var powerActions: [VMAction] {
        if isRunning { return [.stop, .restart] }
        return canStart ? [.start] : []
    }

    func stateSymbol() -> String {
        if storage?.problem != nil { return "externaldrive.badge.xmark" }
        return switch present ? state : "absent" {
        case "running": "play.circle.fill"
        case "stopped": "pause.circle"
        case "failed": "exclamationmark.triangle.fill"
        case "starting", "stopping": "clock"
        default: "circle.dashed"
        }
    }
}

extension ProjectTone {
    func label(_ l: NativeLanguage) -> String {
        switch self {
        case .running: l("Läuft", "Running")
        case .partial: l("Läuft teilweise", "Partially running")
        case .stopped: l("Gestoppt", "Stopped")
        case .working: l("In Arbeit", "Working")
        case .attention: l("Braucht Aufmerksamkeit", "Needs attention")
        case .unknown: l("Zustand unbekannt", "Unknown state")
        }
    }

    var symbol: String {
        switch self {
        case .running: "circle.fill"
        case .partial: "circle.lefthalf.filled"
        case .stopped: "circle"
        case .working: "arrow.triangle.2.circlepath"
        case .attention: "exclamationmark.triangle.fill"
        case .unknown: "circle.dotted"
        }
    }

    func color(_ palette: WorkspacePalette) -> Color {
        switch self {
        case .running: palette.positive
        case .partial, .attention: palette.warning
        case .stopped, .unknown: palette.muted
        case .working: palette.accent
        }
    }
}

struct ProjectToneDot: View {
    let tone: ProjectTone
    @Environment(\.workspacePalette) private var palette
    @Environment(\.language) private var l

    var body: some View {
        Image(systemName: tone.symbol)
            .font(.system(size: tone == .working || tone == .attention ? 10 : 8, weight: .semibold))
            .foregroundStyle(tone.color(palette))
            .symbolEffect(.rotate, isActive: tone == .working)
            .frame(width: 14)
            .help(tone.label(l))
            .accessibilityLabel(tone.label(l))
    }
}

/// Finder, editor and terminal hand-off for a project folder.
@MainActor enum ProjectFolder {
    static func configuration(_ project: SupervisorProject) -> URL {
        URL(fileURLWithPath: project.path, isDirectory: true).appendingPathComponent("hypernetwork.config.yaml")
    }

    static func reveal(_ project: SupervisorProject) {
        NSWorkspace.shared.activateFileViewerSelecting([configuration(project)])
    }

    static func edit(_ project: SupervisorProject) {
        let file = configuration(project)
        guard NSWorkspace.shared.urlForApplication(toOpen: file) != nil, NSWorkspace.shared.open(file) else {
            reveal(project)
            return
        }
    }

    static func terminal(_ project: SupervisorProject) {
        guard let app = NSWorkspace.shared.urlForApplication(withBundleIdentifier: "com.apple.Terminal") else { return }
        NSWorkspace.shared.open([URL(fileURLWithPath: project.path, isDirectory: true)], withApplicationAt: app,
                                configuration: NSWorkspace.OpenConfiguration())
    }

    static func copy(_ text: String) {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(text, forType: .string)
    }
}

/// The same project commands in every context menu.
struct ProjectMenuItems: View {
    @Environment(\.language) private var l
    let project: SupervisorProject
    let operations: ProjectOperations
    let send: (WorkspaceIntent) -> Void

    var body: some View {
        Button(l("Öffnen", "Open"), systemImage: "square.3.layers.3d") { send(.show(.project(project.id), project)) }
        Divider()
        ForEach([StackOperation.up, .apply, .down], id: \.self) { action in
            Button(action.menuLabel(l), systemImage: action.symbol) { send(.stack(action, project)) }
                .disabled(!operations.allows(action))
        }
        Divider()
        Button(l("Konfiguration bearbeiten", "Edit Configuration"), systemImage: "doc.text") { ProjectFolder.edit(project) }
        Button(l("Im Finder zeigen", "Show in Finder"), systemImage: "folder") { ProjectFolder.reveal(project) }
        Button(l("Im Terminal öffnen", "Open in Terminal"), systemImage: "terminal") { ProjectFolder.terminal(project) }
        Button(l("Pfad kopieren", "Copy path"), systemImage: "doc.on.doc") { ProjectFolder.copy(project.path) }
    }
}

/// The same VM commands in every context menu.
struct VMMenuItems: View {
    @Environment(\.language) private var l
    let vm: ProjectVM
    let power: VMPower
    let open: () -> Void
    var shell: (() -> Void)?
    var console: (() -> Void)?

    var body: some View {
        Button(l("Öffnen", "Open"), systemImage: "desktopcomputer", action: open)
        Divider()
        if vm.powerActions.isEmpty {
            Text(vm.stateLabel(l))
        }
        ForEach(vm.powerActions, id: \.self) { action in
            Button(action.menuLabel(l), systemImage: action.symbol) { power.request(action, vm: vm.id) }
                .disabled(power.busy.contains(vm.id))
        }
        if vm.isRunning {
            Divider()
            VMDisplayButton(vm: vm, power: power)
            if let shell { Button(l("Shell öffnen", "Open shell"), systemImage: "terminal", action: shell) }
            if let console { Button(l("Konsole öffnen", "Open console"), systemImage: "apple.terminal", action: console) }
        }
        Divider()
        Button(l("VM-ID kopieren", "Copy VM ID"), systemImage: "doc.on.doc") { ProjectFolder.copy(vm.id) }
        if vm.isRunning {
            Button(l("CLI-Befehl für Shell kopieren", "Copy CLI shell command"), systemImage: "chevron.left.forwardslash.chevron.right") {
                ProjectFolder.copy("vzctl vm exec -it \(vm.id) -- /bin/sh")
            }
        }
    }
}

/// One heading for every page: what is this, and what can I do here?
struct PageHeader<Actions: View>: View {
    let title: String
    let symbol: String
    var detail: String?
    @ViewBuilder var actions: Actions
    @Environment(\.workspacePalette) private var palette

    var body: some View {
        ViewThatFits(in: .horizontal) {
            HStack(spacing: 14) { heading; Spacer(minLength: 12); HStack(spacing: 8) { actions } }
            VStack(alignment: .leading, spacing: 10) { heading; HStack(spacing: 8) { actions } }
        }
        .padding(.horizontal, 20).padding(.vertical, 16)
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private var heading: some View { PageHeading(title: title, symbol: symbol, detail: detail) }
}

/// The symbol tile, title and detail line every page starts with. Overview
/// pages (Dashboard, Betrieb) use the prominent size; the layout is the same.
struct PageHeading<Badge: View>: View {
    let title: String
    let symbol: String
    var detail: String?
    var monospacedDetail = false
    var prominent = false
    @ViewBuilder var badge: Badge
    @Environment(\.workspacePalette) private var palette

    var body: some View {
        HStack(spacing: prominent ? 14 : 12) {
            Image(systemName: symbol)
                .font(.system(size: prominent ? 26 : 20, weight: .medium)).foregroundStyle(palette.accent)
                .frame(width: prominent ? 50 : 38, height: prominent ? 50 : 38)
                .background(palette.accent.opacity(0.10), in: RoundedRectangle(cornerRadius: prominent ? 11 : 9))
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 10) {
                    Text(verbatim: title)
                        .font(prominent ? .largeTitle.bold() : .title2.bold()).foregroundStyle(palette.ink)
                        .lineLimit(1).truncationMode(.middle).textSelection(.enabled)
                        .accessibilityAddTraits(.isHeader)
                    badge
                }
                if let detail {
                    Text(verbatim: detail)
                        .font(monospacedDetail ? .callout.monospaced() : .callout).foregroundStyle(palette.muted)
                        .lineLimit(2).truncationMode(.middle).frame(maxWidth: 520, alignment: .leading)
                        .fixedSize(horizontal: false, vertical: true)
                        .textSelection(.enabled)
                }
            }
        }
    }
}

extension PageHeading where Badge == EmptyView {
    init(title: String, symbol: String, detail: String? = nil, monospacedDetail: Bool = false, prominent: Bool = false) {
        self.init(title: title, symbol: symbol, detail: detail, monospacedDetail: monospacedDetail, prominent: prominent) { EmptyView() }
    }
}

/// One symbol per kind of object, shared by sidebar, tiles, headers and lists.
enum WorkspaceSymbol {
    static let project = "square.3.layers.3d"
    static let vm = "desktopcomputer"
    static let network = "network"
    static let topology = "point.3.connected.trianglepath.dotted"
    static let image = "externaldrive"
    static let container = "shippingbox"
    static let ingress = "globe"
    static let sources = "arrow.triangle.branch"
}

extension PageHeader where Actions == EmptyView {
    init(title: String, symbol: String, detail: String? = nil) {
        self.init(title: title, symbol: symbol, detail: detail) { EmptyView() }
    }
}
