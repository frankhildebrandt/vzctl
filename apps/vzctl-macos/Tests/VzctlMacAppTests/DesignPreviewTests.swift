import AppKit
import SwiftUI
import SupervisorKit
import Testing
@testable import VzctlMacApp

private struct RenderFailure: LocalizedError {
    let reason: String
    init(_ reason: String) { self.reason = reason }
    var errorDescription: String? { reason }
}

/// The real SwiftUI .task and native List/ScrollView require an attached host.
/// A deferred, unordered NSWindow provides layout without appearing on screen.
@MainActor private func render(_ content: some View, appearance: NativeTheme, width: CGFloat,
                               height: CGFloat, file: URL, logicalCopy: URL? = nil, language: NativeLanguage = .deDE,
                               afterCapture: ((NSView) async throws -> Void)? = nil) async throws {
    let size = CGSize(width: width, height: height)
    let appKitTheme = try #require(NSAppearance(named: appearance == .dark ? .darkAqua : .aqua))
    let previous = NSApplication.shared.appearance
    NSApplication.shared.appearance = appKitTheme
    defer { NSApplication.shared.appearance = previous }
    let view = content
        .workspaceAppearance(appearance)
        .environment(\.language, language)
        .environment(\.controlActiveState, .key)
        .environment(\.locale, Locale(identifier: language.usesGerman ? "de_DE" : "en_US"))
        .environment(\.colorScheme, appearance == .dark ? .dark : .light)
        .frame(width: width, height: height)
    let host = NSHostingView(rootView: view)
    let rect = CGRect(origin: .zero, size: size)
    let window = NSWindow(contentRect: rect, styleMask: [.borderless], backing: .buffered, defer: true)
    window.isReleasedWhenClosed = false
    window.appearance = appKitTheme
    host.appearance = appKitTheme
    window.contentView = host
    defer { window.contentView = nil; window.close() }
    host.frame = rect
    host.layoutSubtreeIfNeeded()
    try await Task.sleep(for: .milliseconds(500))
    host.layoutSubtreeIfNeeded()
    host.displayIfNeeded()
    guard !window.isVisible, !window.isKeyWindow, host.bounds.size == size,
          let pixels = host.bitmapImageRepForCachingDisplay(in: rect) else { throw RenderFailure("Offscreen layout failed") }
    func write(_ rep: NSBitmapImageRep, to url: URL) throws {
        appKitTheme.performAsCurrentDrawingAppearance { host.cacheDisplay(in: rect, to: rep) }
        guard let png = rep.representation(using: .png, properties: [:]) else { throw RenderFailure("Could not encode PNG") }
        try png.write(to: url, options: .atomic)
    }
    try write(pixels, to: file)
    if let logicalCopy {
        let rep = try #require(NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: Int(width), pixelsHigh: Int(height),
                                               bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
                                               colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0))
        rep.size = size
        try write(rep, to: logicalCopy)
    }
    try await afterCapture?(host)
}

@MainActor private func checkServiceFilters(in host: NSView, language: NativeLanguage) async throws {
    func descendants(_ view: NSView) -> [NSView] {
        [view] + view.subviews.flatMap(descendants)
    }
    let views = descendants(host)
    let all = language("Alle (4)", "All (4)")
    let control = try #require(views.compactMap { $0 as? NSSegmentedControl }.first {
        $0.segmentCount == 3 && $0.label(forSegment: 0) == all
    })
    let list = try #require(views.compactMap { $0 as? NSOutlineView }.first)
    #expect(control.label(forSegment: 1) == language("Aktiv (2)", "Running (2)"))
    #expect(control.label(forSegment: 2) == language("Inaktiv (2)", "Inactive (2)"))
    #expect(list.numberOfRows == 4)

    // The test window stays unordered. Send the AppKit control's own action
    // because clicking an accessibility segment requires an active window.
    for index in [2, 0] {
        control.selectedSegment = index
        try #require(control.sendAction(control.action, to: control.target))
        let count = index == 2 ? 2 : 4
        let deadline = ContinuousClock.now.advanced(by: .seconds(3))
        while list.numberOfRows != count {
            guard ContinuousClock.now < deadline else {
                throw RenderFailure("Expected \(count) service rows, got \(list.numberOfRows)")
            }
            try await Task.sleep(for: .milliseconds(50))
        }
    }
}

@MainActor private func checkRowAccessibility(_ operations: ProjectOperations, language: NativeLanguage) throws {
    let row = Button(action: {}) {
        DashboardProjectRow(project: operations.project, operations: operations, refreshID: 0, openedAt: nil, narrow: false)
    }
    .environment(\.language, language)
    .environment(\.accessibilityEnabled, true)
    .frame(width: 720, height: 85)
    let host = NSHostingView(rootView: row)
    let window = NSWindow(contentRect: CGRect(x: 0, y: 0, width: 720, height: 85),
                          styleMask: [.borderless], backing: .buffered, defer: true)
    window.isReleasedWhenClosed = false
    window.contentView = host
    defer { window.contentView = nil; window.close() }
    host.layoutSubtreeIfNeeded()
    let button = try #require(host.accessibilityChildren()?.first)
    let label = try #require((button as AnyObject).accessibilityLabel?())
    #expect(label.contains(language("Kritisch · Host-DNS-Prüfung fehlgeschlagen", "Critical · Host DNS check failed")))
    #expect(!window.isVisible)
}

/// The same sidebar and detail hierarchy used by the workspace, without
/// window-level actions, title bar or permission prompts.
@MainActor private func workspace(_ page: WorkspacePage, model: ProjectWindowModel, monitor: HostMonitor,
                                  detail: some View) -> some View {
    NavigationSplitView {
        WorkspaceSidebar(model: model, page: page, saving: false, monitor: monitor, navigate: { _, _ in })
            .navigationSplitViewColumnWidth(min: 185, ideal: 225, max: 300)
    } detail: {
        VStack(spacing: 0) {
            VolumeBanner(monitor: monitor)
            detail.frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        }
    }
}

@MainActor @Test(.enabled(if: ProcessInfo.processInfo.environment["VZCTL_DESIGN_PREVIEW_OUTPUT"] != nil))
func exportWorkspaceDesignPreviews() async throws {
    let env = ProcessInfo.processInfo.environment
    guard let state = env["VZCTL_DESIGN_PREVIEW_STATE"], state.hasPrefix("/private/tmp/vz-preview-"),
          let path = env["VZCTL_DESIGN_PREVIEW_OUTPUT"] else { throw RenderFailure("Run scripts/native-app-lab/render-design.py") }
    let output = URL(fileURLWithPath: path, isDirectory: true)
    let client = SupervisorClient(endpoint: try .resolve(environment: ["VZCTL_API_LISTEN": "unix:" + state + "/api.sock",
                                                                      "VZCTL_STATE_DIR": state]))
    let inventory = ProjectWindowModel(api: client)
    inventory.start(loadVMs: false)
    defer { inventory.close() }
    let store = ProjectOperationStore()
    let monitor = HostMonitor(client: client, operations: store)
    await monitor.refresh()
    let deadline = ContinuousClock.now.advanced(by: .seconds(5))
    while inventory.projects.count != 4 {
        guard ContinuousClock.now < deadline else { throw RenderFailure("The fixture registry did not load.") }
        try await Task.sleep(for: .milliseconds(20))
    }
    let project = try #require(inventory.projects.first { $0.id == "edge-dmz" })
    let selected = ProjectWindowModel(api: client)
    selected.start(loadVMs: false)
    selected.selectProject(project, loadVMs: false)
    defer { selected.close() }
    let job = store.operations(for: project, client: client)
    for project in inventory.projects {
        await store.operations(for: project, client: client).refreshStatus()
    }
    while job.job?.progress?.percent != 68 {
        guard ContinuousClock.now < deadline else { throw RenderFailure("The running fixture job did not load.") }
        try await Task.sleep(for: .milliseconds(20))
    }
    #expect(job.job?.log.count == 4)
    let picker = try #require(inventory.projects.first { $0.id == "picker-project" })
    for language in [NativeLanguage.deDE, .enUS] {
        try checkRowAccessibility(store.operations(for: picker, client: client), language: language)
    }
    for theme in [NativeTheme.light, .dark] {
        let german = theme == .light
        let services = VMServices(id: "edge-dmz/host", client: client)
            .environment(\.accessibilityEnabled, true)
            .padding(20).background(Color(nsColor: .windowBackgroundColor))
        try await render(services, appearance: theme, width: 620, height: 340,
                         file: output.appending(path: german ? "services-light-de.png" : "services-dark-en.png"),
                         language: german ? .deDE : .enUS) { host in
            try await checkServiceFilters(in: host, language: german ? .deDE : .enUS)
        }
        try await renderWorkspacePages(theme: theme, client: client, inventory: inventory, monitor: monitor, output: output)
        for width in [CGFloat(1100), 725] {
            let suffix = theme.rawValue + (width == 725 ? "-narrow" : "") + ".png"
            let dashboard = ProjectDashboard(model: inventory, operations: store, client: client, refreshID: 0,
                                            create: {}, open: {}, select: { _ in }, showVMs: {}, showNetworks: {},
                                            showImages: {}, didForget: { _ in }, send: { _ in })
            try await render(workspace(.dashboard, model: inventory, monitor: monitor, detail: dashboard), appearance: theme, width: width, height: 730,
                             file: output.appending(path: "dashboard-" + suffix),
                             logicalCopy: width == 1100 && theme == .light ? output.appending(path: "dashboard-light-1100.png") : nil)
            if width == 1100, theme == .light {
                try await render(workspace(.dashboard, model: inventory, monitor: monitor, detail: dashboard), appearance: theme, width: width, height: 730,
                                 file: output.appending(path: "dashboard-light-en.png"), language: .enUS)
            }
            let operations = ProjectOperationsView(model: job, refreshID: 0)
            try await render(workspace(.project(project.id), model: selected, monitor: monitor, detail: operations), appearance: theme,
                             width: width, height: 730, file: output.appending(path: "operations-" + suffix),
                             logicalCopy: width == 1100 && theme == .dark ? output.appending(path: "operations-dark-1100.png") : nil)
        }
    }
}

/// The pages around the dashboard and the running operation.
@MainActor private func renderWorkspacePages(theme: NativeTheme, client: SupervisorClient, inventory: ProjectWindowModel,
                                             monitor: HostMonitor, output: URL) async throws {
    let suffix = "-" + theme.rawValue + ".png"
    let project = try #require(inventory.projects.first { $0.id == "edge-dmz" })
    let stopped = try #require(inventory.projects.first { $0.id == "playground" })
    let machines = ProjectWindowModel(api: client)
    machines.start()
    machines.selectProject(project)
    defer { machines.close() }
    let power = VMPower(client: client)
    let dock = TerminalDock()
    func detail(_ section: VMSection) -> some View {
        WorkspaceDetail(model: machines, terminals: dock, client: client, power: power, section: .constant(section))
    }
    try await render(workspace(.projectVMs(project.id), model: machines, monitor: monitor, detail: detail(.logs)), appearance: theme,
                     width: 1100, height: 730, file: output.appending(path: "vms" + suffix))
    machines.selectVM("edge-dmz/host")
    try await Task.sleep(for: .milliseconds(300))
    #expect(machines.lines.count == 10)
    for (section, name, width) in [(VMSection.logs, "vm-live", CGFloat(725)), (.logs, "vm-live-wide", 1100),
                                   (.serial, "vm-serial", 1100), (.overview, "vm-overview", 1100)] {
        try await render(workspace(.projectVMs(project.id), model: machines, monitor: monitor, detail: detail(section)), appearance: theme,
                         width: width, height: 730, file: output.appending(path: name + suffix))
    }
    let idle = ProjectWindowModel(api: client)
    idle.start(loadVMs: false)
    idle.selectProject(stopped, loadVMs: false)
    defer { idle.close() }
    let operations = ProjectOperationsView(model: monitor.operations(for: stopped), refreshID: 0, openVM: { _ in }, navigate: { _ in })
    try await render(workspace(.project(stopped.id), model: idle, monitor: monitor, detail: operations), appearance: theme,
                     width: 1100, height: 730, file: output.appending(path: "operations-stopped" + suffix))
    let entries = QuickEntries.build(.deDE, projects: inventory.projects, project: project, vms: machines.vms, monitor: monitor,
                                     readPlan: { _ in }, send: { _ in })
    try await render(QuickOpenView(entries: entries, choose: { _ in }), appearance: theme, width: 560, height: 430,
                     file: output.appending(path: "quick-open" + suffix))
    try await render(ShortcutsWindow(), appearance: theme, width: 440, height: 700, file: output.appending(path: "shortcuts" + suffix))
    try await render(Form { StorageSettingsSection(client: client) }.workspaceForm(), appearance: theme, width: 760, height: 640,
                     file: output.appending(path: "storage" + suffix))
    let networks = NetworkResourcesView(project: nil, client: client, openTopology: { _ in })
    try await render(workspace(.networks, model: inventory, monitor: monitor, detail: networks), appearance: theme,
                     width: 1100, height: 730, file: output.appending(path: "networks" + suffix))
}
