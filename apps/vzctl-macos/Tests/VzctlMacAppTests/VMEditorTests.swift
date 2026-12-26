import AppKit
import SupervisorKit
import SwiftUI
import Testing
@testable import VzctlMacApp

@MainActor @Test(arguments: ["", "web"])
func smallVMListKeepsAnActiveFilterEditable(query: String) throws {
    _ = NSApplication.shared
    // The model starts with an empty inventory and never connects.
    let client = SupervisorClient(endpoint: try .resolve(environment: ["VZCTL_STATE_DIR": "/tmp/vz-filter-\(UUID())"]))
    let view = VMListPage(model: ProjectWindowModel(api: client), terminals: TerminalDock(), client: client,
                          power: VMPower(client: client), query: .constant(query))
        .environment(\.accessibilityEnabled, true)
        .frame(width: 720, height: 480)
    let host = NSHostingView(rootView: view)
    let window = NSWindow(contentRect: CGRect(x: 0, y: 0, width: 720, height: 480),
                          styleMask: [.borderless], backing: .buffered, defer: true)
    window.isReleasedWhenClosed = false
    window.contentView = host
    defer { window.contentView = nil; window.close() }
    host.layoutSubtreeIfNeeded()
    func hasFilter(_ element: AnyObject) -> Bool {
        // AppKit may expose the field's native cell without SwiftUI's identifier.
        if element.accessibilityRole?() == .textField { return true }
        let children: [Any]? = element.accessibilityChildren?()
        return (children ?? []).contains { hasFilter($0 as AnyObject) }
    }
    #expect(hasFilter(host) == !query.isEmpty)
    #expect(!window.isVisible)
}

@MainActor @Test func mountEditorExposesReadOnlyCheckbox() throws {
    _ = NSApplication.shared
    let window = NSWindow(contentRect: CGRect(x: 0, y: 0, width: 240, height: 50),
                          styleMask: [.borderless], backing: .buffered, defer: true)
    window.isReleasedWhenClosed = false
    defer { window.close() }
    var readOnly = false
    let view = MountReadOnlyCheckbox(isOn: Binding(get: { readOnly }, set: { readOnly = $0 }))
        .environment(\.accessibilityEnabled, true)
    let host = NSHostingView(rootView: view)
    window.contentView = host
    host.layoutSubtreeIfNeeded()

    func checkbox() throws -> AnyObject {
        let children = (host.accessibilityChildren() ?? []).map { $0 as AnyObject }
        return try #require(children.first { $0.accessibilityIdentifier?() == "vm.editor.read-only" })
    }
    let control = try checkbox()
    #expect(control.accessibilityRole?() == .checkBox)
    let before: NSNumber? = control.accessibilityValue?()
    #expect(before == 0)
    #expect(control.accessibilityPerformPress?() == true)
    #expect(readOnly)
    host.rootView = view
    host.layoutSubtreeIfNeeded()
    let after: NSNumber? = try checkbox().accessibilityValue?()
    #expect(after == 1)
    #expect(!window.isVisible)
}
