import AppKit
import SwiftUI
import Testing
@testable import VzctlMacApp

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
