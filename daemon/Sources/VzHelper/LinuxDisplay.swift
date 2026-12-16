import AppKit
@preconcurrency import Virtualization

/// One reusable window per helper. Closing it leaves the guest and its session running.
@MainActor
final class LinuxDisplay {
    private let window: NSWindow
    private let view: VZVirtualMachineView

    init(vmID: String, machine: VZVirtualMachine) throws {
        guard let screen = NSScreen.main else {
            throw HelperError.invalid("Opening a display requires a logged-in macOS desktop session")
        }
        let visible = screen.visibleFrame
        let width = min(1280, visible.width * 0.9, visible.height * 0.85 * 16 / 9)
        let frame = NSRect(x: 0, y: 0, width: width, height: width * 9 / 16).integral
        window = NSWindow(
            contentRect: frame,
            styleMask: [.titled, .closable, .miniaturizable, .resizable],
            backing: .buffered,
            defer: true,
            screen: screen
        )
        window.title = "\(vmID) — vzctl"
        window.isReleasedWhenClosed = false
        window.collectionBehavior = [.fullScreenPrimary]
        window.contentMinSize = NSSize(width: 480, height: 300)
        window.backgroundColor = .black
        view = VZVirtualMachineView(frame: frame)
        view.virtualMachine = machine
        view.automaticallyReconfiguresDisplay = true
        window.contentView = view
        window.center()
    }

    func show() {
        if window.isMiniaturized { window.deminiaturize(nil) }
        window.makeKeyAndOrderFront(nil)
        window.makeFirstResponder(view)
        NSApp.activate()
    }
}
