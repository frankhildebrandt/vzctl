import Foundation
import SupervisorKit
import Testing
import WebKit
@testable import NativeToolsKit

// CI supplies the actual signed app's resources after building the web assets.
@Suite(.enabled(if: ProcessInfo.processInfo.environment["VZCTL_NATIVE_TEST_RESOURCES"] != nil))
@MainActor struct BundledAppearanceTests {
    private let resources = URL(fileURLWithPath: ProcessInfo.processInfo.environment["VZCTL_NATIVE_TEST_RESOURCES"] ?? "")

    private func workspace() -> (NSWindow, NativeToolHost) {
        let host = NativeToolHost(directory: resources.appending(path: "NativeEmbeds"))
        host.frame = NSRect(x: 0, y: 0, width: 900, height: 600)
        let window = NSWindow(contentRect: host.frame, styleMask: [.borderless], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = host
        return (window, host)
    }

    private func waitFor(_ expression: String, in view: WKWebView) async throws {
        let deadline = ContinuousClock.now + .seconds(12)
        while try await view.evaluateJavaScript(expression) as? Bool != true {
            if ContinuousClock.now >= deadline {
                let state = try await view.evaluateJavaScript("""
                    JSON.stringify({theme: document.documentElement.dataset.theme, title: document.title,
                      nodes: document.querySelectorAll('.x6-node').length,
                      terminal: document.querySelector('.xterm-accessibility-tree')?.textContent?.trim().slice(-160)})
                    """)
                throw NSError(domain: "BundledAppearanceTests", code: 1, userInfo: [
                    NSLocalizedDescriptionKey: "WebKit timed out waiting for \(expression). Page: \(state ?? "unloaded")"
                ])
            }
            try await Task.sleep(for: .milliseconds(50))
        }
    }

    private func waitFor(_ description: String, until check: () -> Bool) async throws {
        let deadline = ContinuousClock.now + .seconds(10)
        while !check() {
            try #require(ContinuousClock.now < deadline, "Timed out waiting for \(description)")
            try await Task.sleep(for: .milliseconds(50))
        }
    }

    private func webView(in host: NativeToolHost) throws -> WKWebView {
        try #require(host.subviews.first as? WKWebView)
    }

    @Test func keyboardRenamesSelectedVMThroughTheBundledEditor() async throws {
        let files = try CountingTopologyFiles(demo: resources.appending(path: "Demo"))
        let original = await files.yaml
        let expected = original.replacingOccurrences(of: "\n    host:\n", with: "\n    host2:\n")
        try #require(expected != original)
        let project = SupervisorProject(id: "edge-dmz", path: "/demo/edge-dmz", name: "edge-dmz")
        let editor = NativeToolSession(project: project, windowID: UUID(), files: files)
        let (window, host) = workspace()
        defer { host.unmount(); window.close() }
        host.mount(editor, language: .deDE)
        let view = try webView(in: host)
        let picker = "document.querySelector('.topology-inspector select')"
        try await waitFor("\(picker)?.querySelector('option[value=\"vm:host\"]') != null", in: view)
        #expect(!window.isVisible)
        try #require(window.makeFirstResponder(view))
        _ = try await view.evaluateJavaScript("\(picker).focus()")
        try await waitFor("document.activeElement === \(picker)", in: view)

        // The DOM supplies only the initial focus. AppKit delivers keys to this unshown window.
        func key(_ code: UInt16, _ characters: String, flags: NSEvent.ModifierFlags = []) throws {
            for type in [NSEvent.EventType.keyDown, .keyUp] {
                let event = try #require(NSEvent.keyEvent(with: type, location: .zero, modifierFlags: flags,
                    timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber,
                    context: nil, characters: characters, charactersIgnoringModifiers: characters,
                    isARepeat: false, keyCode: code))
                window.sendEvent(event)
            }
        }

        for id in ["vm:docker", "vm:host"] {
            try key(125, "\u{F701}", flags: [.function, .numericPad])
            try await waitFor("\(picker).value === '\(id)'", in: view)
        }
        try key(36, "\r")
        try await waitFor("document.activeElement.matches('input[data-topology-name]') && document.activeElement.value === 'host'", in: view)
        #expect(await files.writes == 0)
        try key(124, "\u{F703}", flags: [.function, .numericPad])
        try key(19, "2")
        try await waitFor("document.activeElement.value === 'host2'", in: view)
        try key(36, "\r")
        try await waitFor("\(picker).value === 'vm:host2'", in: view)
        _ = try await view.evaluateJavaScript("""
            document.querySelector('#toolbar button[aria-label="Speichern*"]').click()
            """)
        try await waitFor("document.querySelector('#toolbar [aria-live]')?.textContent.includes('Gespeichert und validiert.')", in: view)
        #expect(await files.yaml == expected)
    }

    @Test func editorRetainsItsUnsavedNetwork() async throws {
        let files = try CountingTopologyFiles(demo: resources.appending(path: "Demo"))
        let project = SupervisorProject(id: "edge-dmz", path: "/demo/edge-dmz", name: "edge-dmz")
        let editor = NativeToolSession(project: project, windowID: UUID(), files: files)
        let (window, host) = workspace()
        defer { host.unmount(); window.close() }
        host.mount(editor, theme: .system, colorScheme: .dark)
        let view = try webView(in: host)
        try await waitFor("document.documentElement.dataset.theme === 'dark' && !!document.querySelector('.topology-palette-item')", in: view)
        let initialColor = try #require(try await view.evaluateJavaScript("getComputedStyle(document.body).backgroundColor") as? String)
        #expect(editor.topology?.hasChanges == false)
        _ = try await view.evaluateJavaScript("document.querySelector('.topology-palette-item').click()")
        try #require(await hasChanges(editor), "The network edit must exist before switching appearance")
        try await waitFor("window close protection after a network edit") { editor.topology?.hasChanges == true }

        host.mount(editor, theme: .system, colorScheme: .light)
        try await waitFor("document.documentElement.dataset.theme === 'light'", in: view)
        let currentColor = try #require(try await view.evaluateJavaScript("getComputedStyle(document.body).backgroundColor") as? String)
        #expect(initialColor != currentColor)
        #expect(host.subviews.first === view)
        #expect(await hasChanges(editor))
        #expect(await files.reads == 2)
        #expect(await files.writes == 0)
        _ = try await view.evaluateJavaScript("""
            window.originalReceiver = window.vzctlReceive;
            window.vzctlReceive = () => { throw new Error('injected read failure'); };
            true
            """)
        #expect(await hasChanges(editor))
        #expect(!editor.closed)
        _ = try await view.evaluateJavaScript("window.vzctlReceive = window.originalReceiver; true")
        _ = try await view.evaluateJavaScript("""
            [...document.querySelectorAll('#toolbar button')].find(button => button.textContent.includes('*')).click()
            """)
        try await waitFor("window close protection clears after saving") { editor.topology?.hasChanges == false }
        #expect(await files.writes > 0)
        #expect(await hasChanges(editor) == false)
    }

    private func hasChanges(_ editor: NativeToolSession) async -> Bool {
        await withCheckedContinuation { reply in editor.checkTopologyChanges { reply.resume(returning: $0) } }
    }

    @Test func terminalKeepsOutputWhenTheThemeChanges() async throws {
        let session = NativeToolSession(tool: .terminal, windowID: UUID(), scopeID: "preview")
        let (window, host) = workspace()
        defer { host.unmount(); window.close() }
        host.mount(session, theme: .light)
        let view = try webView(in: host)
        try await waitFor("terminal ready") { session.ready }
        try await waitFor("document.documentElement.dataset.theme === 'light' && !!document.querySelector('.xterm-accessibility-tree')", in: view)
        let background = "getComputedStyle(document.querySelector('.xterm-scrollable-element')).backgroundColor"
        let before = try #require(try await view.evaluateJavaScript(background) as? String)
        let copyBuffer = """
            (() => {
              const input = document.querySelector('.xterm-helper-textarea');
              input.dispatchEvent(new KeyboardEvent('keydown', {key: 'a', code: 'KeyA', keyCode: 65,
                which: 65, metaKey: true, bubbles: true, cancelable: true}));
              const data = new DataTransfer();
              input.dispatchEvent(new ClipboardEvent('copy', {clipboardData: data, bubbles: true, cancelable: true}));
              return data.getData('text/plain');
            })()
            """
        // Reading the selection works even when WebKit suspends painting in this unshown window.
        func copiedOutput() async throws -> String {
            let text = try #require(try await view.evaluateJavaScript(copyBuffer) as? String)
            return text.trimmingCharacters(in: .newlines)
        }
        try await host.writeOutput(Data("before-theme".utf8))
        #expect(try await copiedOutput() == "before-theme")
        host.mount(session, theme: .crt)
        try await waitFor("document.documentElement.dataset.theme === 'crt'", in: view)
        try #require(session.ready && !session.closed, "\(String(describing: session.error))")
        #expect(try await copiedOutput() == "before-theme")
        try await host.writeOutput(Data("\r\nafter-theme".utf8))
        let expected = "before-theme\nafter-theme"
        #expect(try await copiedOutput() == expected)
        let after = try #require(try await view.evaluateJavaScript(background) as? String)
        #expect(before != after)
        #expect(host.subviews.first === view && session.ready && !session.closed)
        session.close()
        host.mount(session, theme: .businessGray)
        try await waitFor("document.documentElement.dataset.theme === 'business-gray' && document.querySelector('#detach').disabled", in: view)
        #expect(try await copiedOutput() == expected)
    }

    @Test func graphKeepsItsNodePosition() async throws {
        let session = NativeToolSession(tool: .graph, windowID: UUID(), scopeID: "preview")
        let (window, host) = workspace()
        defer { host.unmount(); window.close() }
        host.mount(session, theme: .dark)
        // Change once while WebKit is loading, before its ready message.
        host.mount(session, theme: .hotPink)
        let view = try webView(in: host)
        try await waitFor("document.documentElement.dataset.theme === 'hot-pink'", in: view)
        try await waitFor("ready graph") { session.ready }
        session.moveNode(to: CGPoint(x: 200, y: 120))
        try await waitFor("X6 move from native host") { session.nodePosition == CGPoint(x: 200, y: 120) }
        let background = "getComputedStyle(document.body).backgroundColor"
        let initialColor = try #require(try await view.evaluateJavaScript(background) as? String)
        host.mount(session, theme: .businessGray)
        try await waitFor("document.documentElement.dataset.theme === 'business-gray'", in: view)
        let currentColor = try #require(try await view.evaluateJavaScript(background) as? String)
        #expect(initialColor != currentColor)
        _ = try await view.evaluateJavaScript("""
            document.getElementById('graph').dispatchEvent(new KeyboardEvent('keydown', {key: 'ArrowRight'}))
            """)
        try await waitFor("keyboard move relative to previous position") {
            session.nodePosition == CGPoint(x: 208, y: 120)
        }
        #expect(host.subviews.first === view)
    }
}

private actor CountingTopologyFiles: TopologyFiles {
    private(set) var yaml: String
    private(set) var layout: String
    private(set) var reads = 0
    private(set) var writes = 0

    init(demo: URL) throws {
        yaml = try String(contentsOf: demo.appending(path: "hypernetwork.config.yaml"), encoding: .utf8)
        layout = try String(contentsOf: demo.appending(path: "diagram.json"), encoding: .utf8)
    }

    func config() -> String { reads += 1; return yaml }
    func diagram() -> String? { reads += 1; return layout }
    func write(_ file: ProjectTopologyFiles.File, text: String, expected: String?) {
        writes += 1
        switch file {
        case .config: yaml = text
        case .diagram: layout = text
        }
    }
    func validate() -> Bool { true }
}
