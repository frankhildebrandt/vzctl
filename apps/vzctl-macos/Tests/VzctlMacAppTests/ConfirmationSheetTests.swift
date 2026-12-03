import AppKit
import SwiftUI
import Testing
@testable import VzctlMacApp

@MainActor @Test func forgetSheetExposesSeparateCancelAndAcceptActions() throws {
    _ = NSApplication.shared
    let window = NSWindow(contentRect: CGRect(x: 0, y: 0, width: 380, height: 160),
                          styleMask: [.borderless], backing: .buffered, defer: true)
    window.isReleasedWhenClosed = false
    defer { window.close() }
    var accepted = 0
    let sheet = ConfirmationSheet(id: "dashboard.confirm-forget", title: "Projekt vergessen?",
                                  message: "picker-project", action: "Vergessen") { accepted += 1 }
        .environment(\.language, .deDE)
        .environment(\.accessibilityEnabled, true)
    let host = NSHostingView(rootView: sheet)
    window.contentView = host
    host.layoutSubtreeIfNeeded()

    let children = (host.accessibilityChildren() ?? []).map { $0 as AnyObject }
    func button(_ id: String, _ label: String) throws -> AnyObject {
        let control = try #require(children.first { $0.accessibilityIdentifier?() == id })
        #expect(control.accessibilityRole?() == .button)
        #expect(control.accessibilityLabel?() == label)
        return control
    }
    let cancel = try button("dashboard.confirm-forget.cancel", "Abbrechen")
    let accept = try button("dashboard.confirm-forget.accept", "Vergessen")
    #expect(cancel.accessibilityPerformPress?() == true)
    #expect(accepted == 0)
    #expect(accept.accessibilityPerformPress?() == true)
    #expect(accepted == 1)
    #expect(!window.isVisible)
}
