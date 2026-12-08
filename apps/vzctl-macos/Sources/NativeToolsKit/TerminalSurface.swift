import AppKit
import SupervisorKit
import SwiftTerm

/// The screen of one session. Everything the guest prints is untrusted: it can
/// neither reach the clipboard, host files and notifications nor decode images.
@MainActor
final class TerminalSurface: TerminalView, TerminalViewDelegate {
    static let defaultFontSize: CGFloat = 13
    private nonisolated let owner: Owner
    private var session: TerminalSession? { owner.session }
    private(set) var palette: TerminalPalette?

    init(session: TerminalSession) {
        owner = Owner(session)
        let options = TerminalOptions(
            scrollback: 5000, enableSixelReported: false,
            kittyGraphics: .init(storageLimitBytesPerScreen: 0, localMediaPolicy: []),
            inlineImages: .init(maximumPixelDimension: 0, maximumDecodedBytes: 0, downsampleOversizedImages: false),
            featureReport: nil, maximumOscBytes: 64 * 1024, kittyClipboardPolicy: [],
            enableRectangularAreaChecksum: false)
        super.init(frame: .zero, font: Self.font(Self.defaultFontSize), options: options)
        // Option composes characters such as | and @ on many keyboard layouts.
        optionAsMetaKey = false
        bellStyle = .none
        minimumContrastRatio = 4.5
        setAccessibilityIdentifier("terminal.screen")
        terminalDelegate = self
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { nil }

    /// Reachable from SwiftTerm's nonisolated callbacks.
    @MainActor private final class Owner {
        weak var session: TerminalSession?
        var receiving = false
        init(_ session: TerminalSession) { self.session = session }
    }

    // MARK: Output

    func receive(_ bytes: Data) {
        owner.receiving = true
        defer { owner.receiving = false }
        feed(byteArray: [UInt8](bytes)[...])
    }

    /// The whole buffer including its scrollback.
    var transcript: String { String(decoding: getBufferAsData(), as: UTF8.self) }

    // MARK: Appearance

    func apply(_ new: TerminalPalette) {
        guard new != palette else { return }
        palette = new
        installColors(TerminalPalette.ansi)
        nativeBackgroundColor = TerminalPalette.color(new.background)
        nativeForegroundColor = TerminalPalette.color(new.foreground)
        caretColor = TerminalPalette.color(new.accent)
        caretTextColor = TerminalPalette.color(new.background)
        selectedTextBackgroundColor = TerminalPalette.color(new.accent)
        selectedTextForegroundColor = TerminalPalette.color(new.selectedText)
        updateColorScheme(new.isDark ? .dark : .light)
    }

    private static func font(_ size: CGFloat) -> NSFont {
        NSFont(name: "Menlo", size: size) ?? .monospacedSystemFont(ofSize: size, weight: .regular)
    }

    func setFontSize(_ size: CGFloat) {
        let size = min(max(size, 9), 32)
        if size != font.pointSize { font = Self.font(size) }
    }

    // MARK: Terminal callbacks

    // Pastes and replies arrive here under the terminal lock. Handling them at
    // once keeps their order with key presses, which SwiftTerm delivers directly.
    nonisolated override func send(source: Terminal, data: ArraySlice<UInt8>) {
        let bytes = Array(data), owner = owner
        guard Thread.isMainThread else {
            Task { @MainActor in owner.session?.transmit(bytes) }
            return
        }
        MainActor.assumeIsolated {
            if owner.receiving { owner.session?.transmit(bytes) } else { owner.session?.input(bytes[...]) }
        }
    }

    func send(source: TerminalView, data: ArraySlice<UInt8>) {
        session?.input(data, keyRelease: NSApp?.currentEvent?.type == .keyUp)
    }

    func sizeChanged(source: TerminalView, newCols: Int, newRows: Int) {
        session?.resize(columns: newCols, rows: newRows)
    }

    func requestOpenLink(source: TerminalView, request: TerminalLinkRequest) { session?.openLink(request.link) }
    override func pointerShowsHand(overLink link: String, isExplicit: Bool) -> Bool { TerminalSession.webURL(link) != nil }

    // Denied on purpose, also where SwiftTerm's default already does nothing.
    func clipboardCopy(source: TerminalView, content: Data) {}
    func clipboardRead(source: TerminalView) -> Data? { nil }
    func kittyClipboardCapabilities(source: TerminalView) -> KittyClipboardCapabilities { [] }
    func iTermContent(source: TerminalView, content: ArraySlice<UInt8>) {}
    func notification(source: TerminalView, title: String, body: String) {}
    func bell(source: TerminalView) {}
    func setTerminalTitle(source: TerminalView, title: String) {}
    func hostCurrentDirectoryUpdate(source: TerminalView, directory: String?) {}
    func scrolled(source: TerminalView, position: Double) {}
    func rangeChanged(source: TerminalView, startY: Int, endY: Int) {}
    func progressReport(source: TerminalView, report: Terminal.ProgressReport) {}

    // MARK: Editing

    override func validateUserInterfaceItem(_ item: any NSValidatedUserInterfaceItem) -> Bool {
        switch item.action {
        case #selector(paste(_:)): session?.closed == false
        case #selector(copy(_:)): selectionActive
        case #selector(NSResponder.selectAll(_:)): true
        case #selector(performFindPanelAction(_:)), #selector(performTextFinderAction(_:)):
            super.validateUserInterfaceItem(item)
        default: false
        }
    }

    override func paste(_ sender: Any) {
        if session?.closed == false { super.paste(sender) }
    }

    // MARK: Accessibility

    override func isAccessibilityElement() -> Bool { true }
    override func accessibilityRole() -> NSAccessibility.Role? { .textArea }
    override func accessibilityLabel() -> String? { "Terminal" }
    override func accessibilityValue() -> Any? { lines.joined(separator: "\n") }
    override func accessibilityNumberOfCharacters() -> Int { text.length }
    override func accessibilitySelectedText() -> String? { getSelection() ?? "" }
    override func accessibilityVisibleCharacterRange() -> NSRange { NSRange(location: 0, length: text.length) }
    override func isAccessibilityFocused() -> Bool { window?.firstResponder === self }
    override func setAccessibilityFocused(_ focused: Bool) {
        if focused { window?.makeFirstResponder(self) }
    }

    override func accessibilityString(for range: NSRange) -> String? {
        let text = text
        guard range.location >= 0, NSMaxRange(range) <= text.length else { return nil }
        return text.substring(with: range)
    }

    override func accessibilityRange(forLine line: Int) -> NSRange {
        let lines = lines
        guard lines.indices.contains(line) else { return NSRange(location: NSNotFound, length: 0) }
        let start = lines[..<line].reduce(0) { $0 + $1.utf16.count + 1 }
        return NSRange(location: start, length: lines[line].utf16.count)
    }

    override func accessibilityLine(for index: Int) -> Int {
        var remaining = index
        for (line, text) in lines.enumerated() {
            remaining -= text.utf16.count + 1
            if remaining < 0 { return line }
        }
        return max(0, lines.count - 1)
    }

    override func accessibilityInsertionPointLineNumber() -> Int { terminalStateSnapshot().cursor.row }

    override func accessibilitySelectedTextRange() -> NSRange {
        let cursor = terminalStateSnapshot().cursor
        let line = accessibilityRange(forLine: cursor.row)
        guard line.location != NSNotFound else { return NSRange(location: text.length, length: 0) }
        return NSRange(location: line.location + min(cursor.col, line.length), length: 0)
    }

    /// Screen readers see the visible rows; scrolling brings older output into view.
    private var lines: [String] { visibleRowsText(0..<terminalDimensions.rows) }
    private var text: NSString { lines.joined(separator: "\n") as NSString }
}
