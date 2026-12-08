import AppKit
import SupervisorKit
import SwiftUI

public struct TerminalSessionView: NSViewRepresentable {
    @Environment(\.nativeToolTheme) private var theme
    @Environment(\.colorScheme) private var colorScheme
    public let session: TerminalSession
    public let active: Bool

    public init(session: TerminalSession, active: Bool = true) {
        self.session = session
        self.active = active
    }

    public func makeNSView(context: Context) -> NSView {
        let slot = TerminalSlot()
        update(slot)
        return slot
    }

    public func updateNSView(_ nsView: NSView, context: Context) {
        if let slot = nsView as? TerminalSlot { update(slot) }
    }

    public static func dismantleNSView(_ nsView: NSView, coordinator: Void) {
        (nsView as? TerminalSlot)?.release()
    }

    private func update(_ slot: TerminalSlot) {
        slot.show(session, palette: TerminalPalette(theme: theme, colorScheme: colorScheme), active: active)
    }
}

/// A place in the window. SwiftUI may replace it at any time; the surface with
/// its buffer then moves to the next slot of the same session.
@MainActor
final class TerminalSlot: NSView {
    private static let padding: CGFloat = 8
    private(set) var session: TerminalSession?
    private var active = false
    private var wantsFocus = false

    override func accessibilityRole() -> NSAccessibility.Role? { .group }

    func show(_ new: TerminalSession, palette: TerminalPalette, active: Bool) {
        if session !== new {
            release()
            session = new
        }
        let surface = new.surface
        surface.apply(palette)
        wantsLayer = true
        layer?.backgroundColor = TerminalPalette.color(palette.background).cgColor
        if surface.superview !== self {
            addSubview(surface)
            needsLayout = true
        }
        isHidden = !active
        guard self.active != active else { return }
        self.active = active
        wantsFocus = active
        if active { focusIfReady() } else { resignFocus() }
    }

    func release() {
        if let surface = session?.surface, surface.superview === self {
            resignFocus()
            surface.removeFromSuperview()
        }
        session = nil
        active = false
        wantsFocus = false
    }

    override func layout() {
        super.layout()
        fit()
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        focusIfReady()
    }

    override func setFrameSize(_ newSize: NSSize) {
        super.setFrameSize(newSize)
        fit()
    }

    /// A collapsed slot keeps the last size, so hiding never shrinks the guest PTY.
    private func fit() {
        guard let session, session.surface.superview === self else { return }
        let area = bounds.insetBy(dx: Self.padding, dy: Self.padding)
        guard area.width >= 40, area.height >= 24 else { return }
        if session.surface.frame != area { session.surface.frame = area }
        let size = session.surface.terminalDimensions
        session.resize(columns: size.cols, rows: size.rows)
        focusIfReady()
    }

    private func focusIfReady() {
        guard wantsFocus, window != nil, let surface = session?.surface, !surface.frame.isEmpty else { return }
        wantsFocus = false
        // Changing the responder during a SwiftUI update is not allowed.
        Task { [weak self, weak surface] in
            guard let self, let surface, self.active, surface.superview === self else { return }
            self.window?.makeFirstResponder(surface)
        }
    }

    private func resignFocus() {
        guard let surface = session?.surface, let window, window.firstResponder === surface else { return }
        window.makeFirstResponder(nil)
    }

    // AppKit offers Command and Control combinations to the view tree first.
    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        guard event.type == .keyDown, let session, window?.firstResponder === session.surface else {
            return super.performKeyEquivalent(with: event)
        }
        return handle(event, session) || super.performKeyEquivalent(with: event)
    }

    func handle(_ event: NSEvent, _ session: TerminalSession) -> Bool {
        let surface = session.surface
        switch event.modifierFlags.intersection([.command, .control, .option]) {
        case .control where event.characters == "\u{10}":
            // Enhanced keyboard modes encode Ctrl-P differently, so the detach
            // sequence is recognized by its keys as well as by its bytes.
            session.holdPrefix { surface.keyDown(with: event) }
            return !session.closed
        case .control where event.characters == "\u{11}":
            return session.detachAfterPrefix()
        case .command:
            switch event.charactersIgnoringModifiers {
            case "+", "=": surface.setFontSize(surface.font.pointSize + 1)
            case "-": surface.setFontSize(surface.font.pointSize - 1)
            case "0": surface.setFontSize(TerminalSurface.defaultFontSize)
            default: return false
            }
            return true
        default: return false
        }
    }
}
