import AppKit
import SwiftUI
import SupervisorKit
import Testing
@testable import VzctlMacApp

/// Renders into an unordered window; nothing appears on screen.
/// VZCTL_TOPOLOGY_PREVIEW_OUTPUT=/private/tmp/… swift test --filter exportTopologyPreviews
@MainActor private func render(_ content: some View, theme: NativeTheme, size: CGSize, to file: URL, language: NativeLanguage = .deDE) async throws {
    let appearance = try #require(NSAppearance(named: theme == .dark ? .darkAqua : .aqua))
    let previous = NSApplication.shared.appearance
    NSApplication.shared.appearance = appearance
    defer { NSApplication.shared.appearance = previous }
    let view = content
        .workspaceAppearance(theme)
        .environment(\.language, language)
        .environment(\.controlActiveState, .key)
        .environment(\.locale, Locale(identifier: language.usesGerman ? "de_DE" : "en_US"))
        .environment(\.colorScheme, theme == .dark ? .dark : .light)
        .frame(width: size.width, height: size.height)
    let host = NSHostingView(rootView: view)
    let rect = CGRect(origin: .zero, size: size)
    let window = NSWindow(contentRect: rect, styleMask: [.borderless], backing: .buffered, defer: true)
    window.isReleasedWhenClosed = false
    window.appearance = appearance
    host.appearance = appearance
    window.contentView = host
    defer { window.contentView = nil; window.close() }
    host.frame = rect
    host.layoutSubtreeIfNeeded()
    try await Task.sleep(for: .milliseconds(450))
    host.layoutSubtreeIfNeeded()
    host.displayIfNeeded()
    try #require(!window.isVisible && host.bounds.size == size)
    let pixels = try #require(host.bitmapImageRepForCachingDisplay(in: rect))
    appearance.performAsCurrentDrawingAppearance { host.cacheDisplay(in: rect, to: pixels) }
    try #require(pixels.representation(using: .png, properties: [:])).write(to: file, options: .atomic)
}

@MainActor @Test(.enabled(if: ProcessInfo.processInfo.environment["VZCTL_TOPOLOGY_PREVIEW_OUTPUT"] != nil))
func exportTopologyPreviews() async throws {
    let output = URL(fileURLWithPath: ProcessInfo.processInfo.environment["VZCTL_TOPOLOGY_PREVIEW_OUTPUT"]!, isDirectory: true)
    try FileManager.default.createDirectory(at: output, withIntermediateDirectories: true)
    let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().appendingPathComponent("../../../../examples/edge-dmz").standardizedFileURL
    let demo = try DemoProject(yaml: String(contentsOf: root.appendingPathComponent("hypernetwork.config.yaml"), encoding: .utf8),
                               diagram: String(contentsOf: root.appendingPathComponent(".vzctl/diagram.json"), encoding: .utf8))
    let states = Dictionary(uniqueKeysWithValues: [("router", "running"), ("web", "running"), ("docker", "stopped"), ("host", "stopped")].map {
        ("edge-dmz/" + $0, ProjectVM(id: "edge-dmz/" + $0, state: $1))
    })
    func editor() async -> TopologyEditorModel {
        let model = TopologyEditorModel(project: demo.project, windowID: UUID(), files: demo)
        await model.load()
        return model
    }
    func export(_ name: String, _ size: CGSize, _ model: TopologyEditorModel, _ theme: NativeTheme, _ language: NativeLanguage = .deDE) async throws {
        try await render(TopologyEditorView(model: model, states: states), theme: theme, size: size, to: output.appending(path: name + ".png"), language: language)
    }
    for theme in [NativeTheme.light, .dark] {
        for width in [CGFloat(1100), 725] {
            // The workspace sidebar takes its share of the window.
            let size = CGSize(width: width - 225, height: 680)
            for view in TopologyView.allCases {
                let model = await editor()
                model.view = view
                try await export("\(view.rawValue)-\(theme.rawValue)-\(Int(width))", size, model, theme)
                switch view {
                case .map: model.select(.vm("router"))
                case .access: model.pair = .init(source: "dmz", target: "lan")
                case .list: model.select(.network("lan"))
                }
                try await export("\(view.rawValue)-selected-\(theme.rawValue)-\(Int(width))", size, model, theme)
            }
        }
        let wide = await editor()
        wide.select(.network("dmz"))
        try await export("map-wide-\(theme.rawValue)", CGSize(width: 1400, height: 800), wide, theme, .enUS)
        let broken = await editor()
        broken.createVM(in: "dmz", roles: ["router"])
        broken.change { try $0.attach("router-2", to: "lan") }
        broken.change { try $0.createNetwork("guest", cidr: "10.90.0.0/25", natEgress: false) }
        broken.change { try $0.setRoute(.init(name: "broken", from: "lan", to: "guest", via: "router")) }
        broken.clearSelection()
        try await export("map-issues-\(theme.rawValue)", CGSize(width: 1100, height: 760), broken, theme)
        broken.view = .access
        broken.pair = .init(source: "dmz", target: "lan")
        try await export("access-issues-\(theme.rawValue)", CGSize(width: 1100, height: 760), broken, theme)
        try await render(TopologySaveReview(model: broken), theme: theme, size: CGSize(width: 460, height: 420), to: output.appending(path: "save-\(theme.rawValue).png"))
        try await render(TopologyDeletionSheet(model: broken, deletion: .elements([.network("dmz")])), theme: theme, size: CGSize(width: 380, height: 260),
                         to: output.appending(path: "delete-\(theme.rawValue).png"))
    }
}
