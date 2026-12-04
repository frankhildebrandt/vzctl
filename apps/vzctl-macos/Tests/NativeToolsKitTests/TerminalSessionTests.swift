import AppKit
import Foundation
import SupervisorKit
import SwiftTerm
import SwiftUI
import Synchronization
import Testing
@testable import NativeToolsKit

private struct Expired: Error {}
private let light = TerminalPalette(theme: .light, colorScheme: .light)

/// A session on a private helper socket. `serve` runs after the first resize frame.
@MainActor private struct Fixture {
    let lab: TerminalLab
    let session: TerminalSession
    let slot = TerminalSlot()

    init(_ serve: @Sendable @escaping (Peer) throws -> Void) throws {
        lab = try TerminalLab()
        let path = lab.state.appendingPathComponent("helpers/s.sock").path
        try lab.listen("vz.sock") { peer in
            _ = try peer.rpc()
            try peer.write(Data("{\"jsonrpc\":\"2.0\",\"id\":1,\"result\":{\"socket\":\"\(path)\"}}\n".utf8))
        }
        try lab.listen("helpers/s.sock") { peer in
            #expect(try peer.read(9).prefix(5) == Data([4,4,0,0,0]))
            try serve(peer)
        }
        session = TerminalSession(windowID: UUID(), transport: TerminalTransport(mode: .shell, vmID: "lab/host", state: lab.state))
    }

    func show(_ palette: TerminalPalette = light, active: Bool = true, size: NSSize = NSSize(width: 800, height: 400)) {
        slot.show(session, palette: palette, active: active)
        slot.setFrameSize(size)
    }

    func until(_ description: Comment, _ condition: () -> Bool) async throws {
        let deadline = ContinuousClock.now + .seconds(10)
        while !condition() {
            guard ContinuousClock.now < deadline else { Issue.record(description); throw Expired() }
            try await Task.sleep(for: .milliseconds(10))
        }
    }
}

private func output(_ bytes: [UInt8]) -> Data {
    let n = bytes.count
    return Data([2, UInt8(n & 255), UInt8(n >> 8 & 255), UInt8(n >> 16 & 255), 0] + bytes)
}
private func output(_ text: String) -> Data { output(Array(text.utf8)) }
private func exit(_ code: UInt8) -> Data { Data([5,4,0,0,0,code,0,0,0]) }
private func input(_ bytes: [UInt8]) -> Data { Data([1, UInt8(bytes.count), 0, 0, 0] + bytes) }
private let eof = Data([6,0,0,0,0])

private func key(_ characters: String, ignoring: String, code: UInt16, _ flags: NSEvent.ModifierFlags) throws -> NSEvent {
    try #require(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: flags, timestamp: 0, windowNumber: 0,
                                  context: nil, characters: characters, charactersIgnoringModifiers: ignoring,
                                  isARepeat: false, keyCode: code))
}

@Suite(.serialized) @MainActor struct TerminalSessionTests {
    @Test func rendersSplitUnicodeAndKeepsItsBufferAcrossSlotsThemesAndExit() async throws {
        let step = DispatchSemaphore(value: 0)
        let test = try Fixture { (peer: Peer) throws in
            let text = Array("Grüße € 🙂\r\n".utf8)
            for byte in text { try peer.write(output([byte])) }
            try peer.write(output((1...300).map { "row-\($0)\r\n" }.joined()))
            guard step.wait(timeout: .now() + 8) == .success else { throw WireFailure() }
            try peer.write(output("after-theme") + exit(7))
            #expect(peer.eof())
        }
        #expect(test.session.columns == nil)
        test.show()
        #expect((test.session.columns ?? 0) > 60 && (test.session.rows ?? 0) > 15)
        let surface = test.session.surface
        try await test.until("first output") { surface.transcript.contains("row-300") }
        #expect(test.session.connected && surface.transcript.contains("Grüße € 🙂"))
        #expect(surface.canScroll)

        // A tab switch hides the slot; a page change replaces it.
        let size = [test.session.columns, test.session.rows]
        test.show(active: false, size: .zero)
        #expect([test.session.columns, test.session.rows] == size && !test.session.closed)
        let second = TerminalSlot()
        second.show(test.session, palette: TerminalPalette(theme: .crt, colorScheme: .light), active: true)
        second.setFrameSize(NSSize(width: 800, height: 400))
        test.slot.release()
        #expect(surface.superview === second)
        #expect(test.session.surface === surface && surface.transcript.contains("Grüße € 🙂"))
        #expect(surface.nativeBackgroundColor == TerminalPalette.color(0x191b26))
        #expect(surface.caretColor == TerminalPalette.color(0x86df99))

        step.signal()
        try await test.until("exit") { test.session.closed }
        #expect(test.session.exitStatus == 7 && test.session.error == nil && !test.session.connected)
        #expect(surface.transcript.contains("row-1\n") && surface.transcript.contains("after-theme"))
        second.release()
        await test.lab.done()
    }

    @Test func detachSequenceMaySpanInputsAndDropsLaterBytes() async throws {
        let test = try Fixture { (peer: Peer) throws in
            #expect(try peer.read(8) == input([0x10, 0x41, 0xff]))
            #expect(try peer.read(6) == input([0x7a]))
            #expect(try peer.read(5) == eof)
            #expect(peer.eof())
        }
        test.show()
        try await test.until("connected") { test.session.connected }
        test.session.input([0x10])
        test.session.input([0x41, 0xff])
        test.session.input([0x7a, 0x10])
        #expect(!test.session.closed)
        test.session.input([0x11, 0x58])
        #expect(test.session.closed && test.session.exitStatus == nil && test.session.error == nil)
        test.session.input([0x59])
        await test.lab.done()
    }

    @Test func detachKeysWorkWhenTheGuestUsesEnhancedKeyEncoding() async throws {
        let test = try Fixture { (peer: Peer) throws in
            try peer.write(output("\u{1b}[>1u ready"))
            #expect(try peer.read(5) == eof)
            #expect(peer.eof())
        }
        test.show()
        let surface = test.session.surface
        try await test.until("enhanced keys") { surface.transcript.contains("ready") }
        #expect(!surface.keyboardEnhancementFlags.isEmpty)
        #expect(test.slot.handle(try key("\u{10}", ignoring: "p", code: 35, .control), test.session))
        // The guest would have received an escape sequence instead of byte 0x10.
        #expect((test.session.heldPrefix?.count ?? 0) > 1 && !test.session.closed)
        // A reply to the guest must not break the sequence.
        surface.receive(Data())
        #expect(test.slot.handle(try key("\u{11}", ignoring: "q", code: 12, .control), test.session))
        #expect(test.session.closed)
        await test.lab.done()
    }

    @Test func plainControlKeysReachTheGuestWithoutADetachPrefix() async throws {
        let test = try Fixture { (peer: Peer) throws in
            #expect(try peer.read(7) == input([0x10, 0x61]))
            #expect(try peer.read(6) == input([0x11]))
            #expect(try peer.read(5) == eof)
        }
        test.show()
        try await test.until("connected") { test.session.connected }
        #expect(test.slot.handle(try key("\u{10}", ignoring: "p", code: 35, .control), test.session))
        #expect(test.session.heldPrefix == [0x10])
        test.session.surface.keyDown(with: try key("a", ignoring: "a", code: 0, []))
        let quit = try key("\u{11}", ignoring: "q", code: 12, .control)
        #expect(!test.slot.handle(quit, test.session))
        test.session.surface.keyDown(with: quit)
        test.session.close()
        await test.lab.done()
    }

    @Test func repliesAndBracketedPasteKeepTheirOrderWithKeys() async throws {
        let reply = Array("\u{1b}[1;7R".utf8)
        let paste = Array("\u{1b}[200~Grüße\u{1b}[201~".utf8)
        let test = try Fixture { (peer: Peer) throws in
            try peer.write(output("\u{1b}[?2004hready!\u{1b}[6n\u{8}"))
            let frame = try peer.read(5 + reply.count)
            #expect(frame.prefix(1) == Data([1]) && frame.suffix(1) == Data("R".utf8))
            #expect(try peer.read(5 + paste.count) == input(paste))
            #expect(try peer.read(6) == input([13]))
            #expect(try peer.read(5) == eof)
        }
        test.show()
        let surface = test.session.surface
        try await test.until("bracketed paste") { surface.terminalStateSnapshot().bracketedPasteMode }
        surface.pasteText("Grüße")
        test.session.input([13])
        test.session.close()
        await test.lab.done()
    }

    @Test func resizeReachesTheGuestOnceAndRejectsUnusableSizes() async throws {
        let test = try Fixture { (peer: Peer) throws in
            #expect(try peer.read(9) == Data([4,4,0,0,0,120,0,40,0]))
            #expect(try peer.read(5) == eof)
        }
        test.show()
        try await test.until("connected") { test.session.connected }
        for (columns, rows) in [(120, 40), (120, 40), (0, 24), (1001, 24), (80, 0), (80, 501)] {
            test.session.resize(columns: columns, rows: rows)
        }
        #expect(test.session.columns == 120 && test.session.rows == 40)
        test.session.close()
        test.session.resize(columns: 90, rows: 20)
        #expect(test.session.columns == 120)
        await test.lab.done()
    }

    @Test func viewAndFontSizeChangesResizeTheGrid() async throws {
        let test = try Fixture { (peer: Peer) throws in
            while try peer.read(1) != Data([6]) { _ = try peer.read(8) }
        }
        test.show()
        try await test.until("connected") { test.session.connected }
        let before = try #require(test.session.columns)
        test.slot.setFrameSize(NSSize(width: 1000, height: 400))
        let wider = try #require(test.session.columns)
        #expect(wider > before)
        #expect(test.slot.handle(try key("+", ignoring: "+", code: 30, .command), test.session))
        #expect(test.session.surface.font.pointSize == 14)
        // Cells snap to whole pixels: on a 1x display Menlo has the same width at 13 and 14 points.
        #expect(test.slot.handle(try key("+", ignoring: "+", code: 30, .command), test.session))
        #expect(test.session.surface.font.pointSize == 15)
        #expect((test.session.columns ?? .max) < wider)
        #expect(test.slot.handle(try key("-", ignoring: "-", code: 27, .command), test.session))
        #expect(test.slot.handle(try key("0", ignoring: "0", code: 29, .command), test.session))
        #expect(test.session.surface.font.pointSize == 13 && test.session.columns == wider)
        test.session.close()
        await test.lab.done()
    }

    @Test func largeOutputArrivesCompletely() async throws {
        let block = (0..<2000).map { String(format: "%07d\r\n", $0) }.joined()
        let test = try Fixture { (peer: Peer) throws in
            for _ in 0..<100 { try peer.write(output(block)) }
            try peer.write(output("END-OF-OUTPUT") + exit(0))
            #expect(peer.eof())
        }
        test.show()
        try await test.until("all output") { test.session.closed }
        #expect(test.session.exitStatus == 0 && test.session.error == nil)
        let lines = test.session.surface.transcript.split(separator: "\n").map(String.init)
        #expect(lines.last == "END-OF-OUTPUT")
        #expect(Array(lines.suffix(2001).dropLast()) == (0..<2000).map { String(format: "%07d", $0) })
        await test.lab.done()
    }

    @Test func closingStopsOutputAndAConnectionFailureIsVisible() async throws {
        let step = DispatchSemaphore(value: 0)
        let test = try Fixture { (peer: Peer) throws in
            try peer.write(output("before"))
            #expect(try peer.read(5) == eof)
            try? peer.write(output("after"))
            step.signal()
        }
        test.show()
        let surface = test.session.surface
        try await test.until("output") { surface.transcript.contains("before") }
        test.session.close()
        await test.lab.done()
        try await Task.sleep(for: .milliseconds(50))
        #expect(!surface.transcript.contains("after") && test.session.error == nil)

        let missing = TerminalSession(windowID: UUID(), transport: TerminalTransport(
            mode: .console, vmID: "lab/none", state: URL(fileURLWithPath: "/tmp/vzty-missing")))
        missing.resize(columns: 80, rows: 24)
        try await test.until("failure") { missing.error != nil }
        #expect(missing.closed)
        let invalid = TerminalSession(terminal: .shell, windowID: UUID(), vmID: "")
        #expect(invalid.error != nil && invalid.closed)
    }

    @Test func releasingASessionClosesItsConnection() async throws {
        var test: Fixture? = try Fixture { (peer: Peer) throws in
            #expect(try peer.read(5) == eof)
            #expect(peer.eof())
        }
        let lab = try #require(test?.lab)
        test?.show()
        try await test?.until("connected") { test?.session.connected == true }
        weak var session: TerminalSession?
        session = test?.session
        test?.slot.release()
        test = nil
        await lab.done()
        #expect(session == nil)
    }

    @Test func guestEscapesReachNeitherClipboardNorHostNorTheInput() async throws {
        let secret = "osc52-" + UUID().uuidString
        let encoded = Data(secret.utf8).base64EncodedString()
        let png = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try Data("secret".utf8).write(to: png)
        defer { try? FileManager.default.removeItem(at: png) }
        let path = Data(png.path.utf8).base64EncodedString()
        let escapes = [
            "\u{1b}]52;c;\(encoded)\u{7}", "\u{1b}]52;c;?\u{7}",
            "\u{1b}]5522;type=write\u{1b}\\\u{1b}]5522;type=read\u{1b}\\\u{1b}[?5522h",
            "\u{1b}]777;notify;\(secret);body\u{7}\u{1b}]9;\(secret)\u{7}",
            "\u{1b}]0;\(secret)\u{7}\u{1b}[21t\u{1b}[20t",
            "\u{1b}_Ga=q,i=1,t=f,f=32,s=1,v=1;\(path)\u{1b}\\\u{1b}_Ga=T,t=t,f=100;\(path)\u{1b}\\",
            "\u{1b}]1337;File=inline=1:\(encoded)\u{7}\u{1b}]1337;Copy=:\(encoded)\u{7}\u{1b}]1337;Capabilities\u{7}",
            "\u{5}",
        ].joined()
        let test = try Fixture { (peer: Peer) throws in
            try peer.write(output(escapes + "done\u{1b}[5n"))
            var reply = Data()
            while !reply.suffix(4).elementsEqual(Data("\u{1b}[0n".utf8)) { reply += try peer.read(1) }
            // Only the closing status report may carry guest-visible data.
            for text in [secret, encoded, "secret", "]52;", "_G"] {
                #expect(reply.range(of: Data(text.utf8)) == nil, "\(text) in \(reply as NSData)")
            }
            #expect(try peer.read(5) == eof)
        }
        test.show()
        try await test.until("escapes") { test.session.surface.transcript.contains("done") }
        test.session.close()
        await test.lab.done()
        #expect(NSPasteboard.general.string(forType: .string) != secret)
        #expect(NSPasteboard(name: NSPasteboard.Name("NSSelectionPboard")).string(forType: .string) != secret)
        #expect(FileManager.default.fileExists(atPath: png.path))
        #expect(!test.session.surface.transcript.contains(secret))
    }

    @Test func onlyPlainWebLinksOpen() throws {
        let session = TerminalSession(terminal: .shell, windowID: UUID(), vmID: "lab/host")
        var opened: [String] = []
        session.openURL = { opened.append($0.absoluteString) }
        for link in ["https://example.test/a?b=1", "HTTP://example.test", "file:///etc/passwd", "ssh://host", "mailto:a@b.c",
                     "javascript:alert(1)", "/usr/bin/true", "main.swift:12", "https://", "vscode://x",
                     "https://example.test/\u{202e}txt", "https://example.test/a\nb", ""] {
            let request = TerminalLinkRequest(link: link, params: [:], isExplicit: true)
            session.surface.requestOpenLink(source: session.surface, request: request)
        }
        #expect(opened == ["https://example.test/a?b=1", "HTTP://example.test"])
    }

    @Test func everyThemeHasTheEmbeddedColorsAndSystemFollowsTheAppearance() {
        for (theme, scheme, background, foreground, accent, dark): (NativeTheme, ColorScheme, UInt32, UInt32, UInt32, Bool) in [
            (.light, .dark, 0xf3f3f8, 0x262836, 0x6040b2, false), (.dark, .light, 0x191b26, 0xf0f0f6, 0xbda2ff, true),
            (.crt, .light, 0x191b26, 0xf0f0f6, 0x86df99, true), (.hotPink, .light, 0x191b26, 0xf0f0f6, 0xff96c2, true),
            (.businessGray, .dark, 0xf3f3f8, 0x262836, 0x435369, false),
            (.system, .light, 0xf3f3f8, 0x262836, 0x6040b2, false), (.system, .dark, 0x191b26, 0xf0f0f6, 0xbda2ff, true),
        ] {
            let palette = TerminalPalette(theme: theme, colorScheme: scheme)
            #expect([palette.background, palette.foreground, palette.accent] == [background, foreground, accent], "\(theme.rawValue)")
            #expect(palette.isDark == dark, "\(theme.rawValue)")
        }
        #expect(TerminalPalette.ansi.count == 16)
    }

    @Test func accessibilityReadsTheVisibleScreen() throws {
        let session = TerminalSession(terminal: .shell, windowID: UUID(), vmID: "lab/host")
        let surface = session.surface
        surface.frame = NSRect(x: 0, y: 0, width: 600, height: 300)
        surface.receive(Data("Grüße\r\nzwei".utf8))
        #expect(surface.accessibilityRole() == .textArea && surface.accessibilityIdentifier() == "terminal.screen")
        #expect(surface.isAccessibilityElement())
        let value = try #require(surface.accessibilityValue() as? String)
        #expect(value.hasPrefix("Grüße\nzwei"))
        #expect(surface.accessibilityString(for: surface.accessibilityRange(forLine: 1)) == "zwei")
        #expect(surface.accessibilityLine(for: 6) == 1 && surface.accessibilityLine(for: 5) == 0)
        #expect(surface.accessibilitySelectedTextRange() == NSRange(location: 10, length: 0))
        surface.selectAll()
        #expect(surface.accessibilitySelectedText()?.contains("zwei") == true)
    }

    @Test func activatingFocusesTheTerminalInAnUnshownWindow() async throws {
        let test = try Fixture { (peer: Peer) throws in #expect(try peer.read(5) == eof) }
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 800, height: 400), styleMask: [.borderless],
                              backing: .buffered, defer: true)
        window.isReleasedWhenClosed = false
        defer { window.close() }
        window.contentView = test.slot
        test.show()
        try await test.until("focus") { window.firstResponder === test.session.surface }
        test.show(active: false)
        #expect(window.firstResponder !== test.session.surface && !window.isVisible)
        test.show()
        try await test.until("focus again") { window.firstResponder === test.session.surface }
        try await test.until("connected") { test.session.connected }
        test.session.close()
        await test.lab.done()
    }
}

@Test @MainActor func transportReadsOnlyAfterTheScreenProcessedTheLastChunk() async throws {
    let lab = try TerminalLab()
    let shell = TerminalTransport(mode: .shell, vmID: "lab", state: lab.state)
    let path = lab.state.appendingPathComponent("helpers/b.sock").path
    let finished = Mutex(false)
    try lab.listen("vz.sock") { peer in
        _ = try peer.rpc()
        try peer.write(Data("{\"jsonrpc\":\"2.0\",\"id\":1,\"result\":{\"socket\":\"\(path)\"}}\n".utf8))
    }
    try lab.listen("helpers/b.sock") { peer in
        _ = try peer.read(9)
        for _ in 0..<64 { try peer.write(output([UInt8](repeating: 65, count: 1_000_000))) }
        finished.withLock { $0 = true }
        try peer.write(exit(0))
        #expect(peer.eof())
    }
    var bytes = 0
    let status = try await shell.run(columns: 80, rows: 24, connected: {}) { chunk in
        #expect(chunk.count <= 4096)
        if bytes == 0 {
            try await Task.sleep(for: .milliseconds(300))
            // The peer must still be blocked: 64 MB do not fit into socket buffers.
            #expect(finished.withLock { !$0 })
        }
        bytes += chunk.count
    }
    #expect(status == 0 && bytes == 64_000_000)
    await lab.done()
}
