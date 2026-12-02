// swiftc -warnings-as-errors check-web-tools.swift -o check-web-tools
import AppKit
import ApplicationServices

struct CheckFailure: LocalizedError {
    let line: String
    init(_ line: String) { self.line = line }
    var errorDescription: String? { line }
}

func attr(_ node: AXUIElement, _ key: String) -> CFTypeRef? {
    var result: CFTypeRef?
    AXUIElementCopyAttributeValue(node, key as CFString, &result)
    return result
}

func tree(_ root: AXUIElement, _ matches: (AXUIElement) -> Bool) -> AXUIElement? {
    var queue = [root]
    var seen = Set<AXUIElement>()
    while let node = queue.popLast() {
        guard seen.insert(node).inserted else { continue }
        if matches(node) { return node }
        queue.append(contentsOf: (attr(node, kAXChildrenAttribute) as? [AXUIElement] ?? []).reversed())
    }
    return nil
}

func wait<T>(_ message: String, _ match: () -> T?) throws -> T {
    let until = ProcessInfo.processInfo.systemUptime + 12
    repeat {
        if let result = autoreleasepool(invoking: match) { return result }
        Thread.sleep(forTimeInterval: 0.06)
    } while ProcessInfo.processInfo.systemUptime < until
    throw CheckFailure("Timeout: " + message)
}

func strings(_ node: AXUIElement) -> [String] {
    [kAXValueAttribute, kAXTitleAttribute, kAXDescriptionAttribute].compactMap { attr(node, $0) as? String }
}

func label(_ root: AXUIElement, _ id: String, where accepts: (String) -> Bool) throws -> String {
    var observed: [String] = []
    do {
        return try wait(id) {
            guard let node = tree(root, { attr($0, kAXIdentifierAttribute) as? String == id }) else { return nil }
            observed = strings(node)
            return observed.first(where: accepts)
        }
    } catch { throw CheckFailure("Unexpected " + id + " " + observed.description) }
}

func frame(_ node: AXUIElement) throws -> CGRect {
    var origin = CGPoint.zero
    var size = CGSize.zero
    guard let p = attr(node, kAXPositionAttribute), let s = attr(node, kAXSizeAttribute),
          CFGetTypeID(p) == AXValueGetTypeID(), CFGetTypeID(s) == AXValueGetTypeID(),
          AXValueGetValue(p as! AXValue, .cgPoint, &origin), AXValueGetValue(s as! AXValue, .cgSize, &size),
          size.width > 0, size.height > 0 else { throw CheckFailure("Missing AX geometry") }
    return CGRect(origin: origin, size: size)
}

func keyboard(_ pid: pid_t, key: CGKeyCode, flags: CGEventFlags = []) {
    for down in [true, false] {
        let event = CGEvent(keyboardEventSource: nil, virtualKey: key, keyDown: down)
        event?.flags = flags
        event?.postToPid(pid)
    }
}

// A physical drag uses WindowServer hit-testing. Refuse each event unless the
// front window at that exact point belongs to the freshly launched test PID.
func mouse(_ pid: pid_t, _ type: CGEventType, _ at: CGPoint) throws {
    var hit: AXUIElement?
    var owner: pid_t = -1
    let desktop = AXUIElementCreateSystemWide()
    guard AXUIElementCopyElementAtPosition(desktop, Float(at.x), Float(at.y), &hit) == .success, let hit,
          AXUIElementGetPid(hit, &owner) == .success else { throw CheckFailure("Could not identify pointer target") }
    if owner != pid {
        guard let handle = dlopen(nil, RTLD_LAZY) else { throw CheckFailure("Cannot check event owner") }
        defer { dlclose(handle) }
        guard let symbol = dlsym(handle, "responsibility_get_pid_responsible_for_pid"),
              unsafeBitCast(symbol, to: (@convention(c) (pid_t) -> pid_t).self)(owner) == pid else {
            throw CheckFailure("Test window is obscured at \(at); hit PID \(owner), expected \(pid)")
        }
    }
    let event = CGEvent(mouseEventSource: nil, mouseType: type, mouseCursorPosition: at, mouseButton: .left)
    event?.setIntegerValueField(.mouseEventClickState, value: 1)
    event?.post(tap: .cghidEventTap)
    Thread.sleep(forTimeInterval: 0.06)
}

func activate(_ win: AXUIElement) throws {
    if attr(win, kAXMainAttribute) as? Bool == true { return }
    _ = AXUIElementPerformAction(win, kAXRaiseAction as CFString)
    _ = AXUIElementSetAttributeValue(win, kAXMainAttribute as CFString, kCFBooleanTrue)
    _ = try wait("activate own tools window") { (attr(win, kAXMainAttribute) as? Bool) == true ? true : nil }
}

func newTools(_ pid: pid_t, app: AXUIElement, except first: AXUIElement? = nil) throws -> AXUIElement {
    keyboard(pid, key: 17, flags: [.maskCommand, .maskAlternate]) // ⌘⌥T
    let opened: AXUIElement = try wait("new tools window") {
        (attr(app, kAXWindowsAttribute) as? [AXUIElement] ?? []).first { window in
            if let first, CFEqual(first, window) { return false }
            return tree(window) { attr($0, kAXIdentifierAttribute) as? String == "tool.state" } != nil
        }
    }
    var size = CGSize(width: 980, height: 500)
    guard let requested = AXValueCreate(.cgSize, &size),
          AXUIElementSetAttributeValue(opened, kAXSizeAttribute as CFString, requested) == .success else {
        throw CheckFailure("Could not set the starting window size")
    }
    let screen = CGDisplayBounds(CGMainDisplayID())
    var point = CGPoint(x: screen.midX - size.width / 2, y: screen.midY - size.height / 2)
    if let position = AXValueCreate(.cgPoint, &point) {
        _ = AXUIElementSetAttributeValue(opened, kAXPositionAttribute as CFString, position)
    }
    try activate(opened)
    Thread.sleep(forTimeInterval: 0.3)
    return opened
}

func closeWindow(_ win: AXUIElement) throws {
    guard let b = attr(win, kAXCloseButtonAttribute), CFGetTypeID(b) == AXUIElementGetTypeID(),
          AXUIElementPerformAction(b as! AXUIElement, kAXPressAction as CFString) == .success else {
        throw CheckFailure("Cannot close test window")
    }
}

func dragNode(_ pid: pid_t, _ window: AXUIElement) throws -> String {
    let graph = try localPage(window, "graph")
    let rect = try frame(graph)
    let start = CGPoint(x: rect.minX + 144, y: rect.minY + 110)
    try mouse(pid, .leftMouseDown, start)
    var end = start
    for step in 1...8 {
        end = CGPoint(x: start.x + CGFloat(step * 10), y: start.y + CGFloat(step * 8))
        try mouse(pid, .leftMouseDragged, end)
    }
    try mouse(pid, .leftMouseUp, end)
    return try label(window, "tool.position") { $0.hasPrefix("Position ") && $0 != "Position 64, 64" }
}

func localPage(_ window: AXUIElement, _ name: String) throws -> AXUIElement {
    let url = "vzctl-embed://bundle/" + name + ".html"
    return try wait(url) {
        tree(window) { node in
            attr(node, kAXRoleAttribute) as? String == "AXWebArea"
                && (attr(node, kAXURLAttribute) as? URL)?.absoluteString == url
        }
    }
}

func textInWebView(_ window: AXUIElement, _ text: String) throws {
    let terminal = try localPage(window, "terminal")
    _ = try wait("xterm rendered " + text) {
        tree(terminal) { node in strings(node).contains { $0.contains(text) } }
    }
}

func typeEcho(_ pid: pid_t, window: AXUIElement, text: String) throws {
    let terminal = try localPage(window, "terminal")
    if let input = tree(terminal, { attr($0, kAXRoleAttribute) as? String == "AXTextArea" }) {
        _ = AXUIElementSetAttributeValue(input, kAXFocusedAttribute as CFString, kCFBooleanTrue)
    }
    let bounds = try frame(terminal)
    let p = CGPoint(x: bounds.minX + 55, y: bounds.minY + 35)
    try mouse(pid, .leftMouseDown, p)
    try mouse(pid, .leftMouseUp, p)
    for letter in text {
        // Key codes for the literal single-stroke probe strings below (ANSI keyboard).
        let keys: [Character: CGKeyCode] = ["a": 0, "b": 11, "c": 8, "d": 2, "e": 14, "f": 3]
        guard let key = keys[letter] else { throw CheckFailure("Unsupported sample character") }
        keyboard(pid, key: key)
        Thread.sleep(forTimeInterval: 0.06)
    }
    _ = try label(window, "tool.input") { $0.hasSuffix(text + "\"") }
    try textInWebView(window, text)
}

func verify(_ app: NSRunningApplication) throws {
    let pid = app.processIdentifier
    let root = AXUIElementCreateApplication(pid)
    _ = try wait("main window") { (attr(root, kAXWindowsAttribute) as? [AXUIElement])?.first }
    let one = try newTools(pid, app: root)
    _ = try label(one, "tool.state") { $0 == "Bereit" }
    _ = try label(one, "tool.position") { $0 == "Position 64, 64" }
    _ = try localPage(one, "graph")
    _ = try localPage(one, "terminal")
    let moved = try dragNode(pid, one)
    try typeEcho(pid, window: one, text: "abc")
    let oldSize = try label(one, "tool.size") { $0.contains("×") }
    var size = try frame(one).size
    size.width += 130
    size.height += 56
    guard let value = AXValueCreate(.cgSize, &size),
          AXUIElementSetAttributeValue(one, kAXSizeAttribute as CFString, value) == .success else {
        throw CheckFailure("Could not resize the tools window")
    }
    let changed = try label(one, "tool.size") { $0.contains("×") && $0 != oldSize }

    let two = try newTools(pid, app: root, except: one)
    _ = try label(two, "tool.state") { $0 == "Bereit" }
    _ = try label(two, "tool.position") { $0 == "Position 64, 64" }
    _ = try label(two, "tool.input") { $0 == "\"\"" }
    let secondPage = try localPage(two, "terminal")
    guard tree(secondPage, { strings($0).contains { $0.contains("abc") } }) == nil else {
        throw CheckFailure("First terminal output appeared in the second session")
    }
    try typeEcho(pid, window: two, text: "def")
    try activate(one)
    _ = try label(one, "tool.position") { $0 == moved }
    _ = try label(one, "tool.input") { $0 == "abc".debugDescription }
    try textInWebView(one, "abc")
    let firstPage = try localPage(one, "terminal")
    guard tree(firstPage, { strings($0).contains { $0.contains("def") } }) == nil else {
        throw CheckFailure("Second terminal output appeared in the first session")
    }
    try activate(two)
    let terminalPage = try localPage(two, "terminal")
    let close = try wait("web terminal detach") {
        tree(terminalPage) { node in
            attr(node, kAXRoleAttribute) as? String == "AXButton" && strings(node).contains("Trennen")
        }
    }
    guard AXUIElementPerformAction(close, kAXPressAction as CFString) == .success else {
        throw CheckFailure("Could not press the embedded terminal detach button")
    }
    _ = try label(two, "tool.state") { $0 == "Beendet" }
    try textInWebView(two, "Getrennt")
    try closeWindow(two)
    try activate(one)
    _ = try label(one, "tool.state") { $0 == "Bereit" }
    try typeEcho(pid, window: one, text: "cab")
    try closeWindow(one)
    print("X6: Position 64, 64 → \(moved); same after reactivation; second window at 64, 64")
    print("xterm: echo abc / def; size \(oldSize) → \(changed); second session closed; first echoed cab")
}

func run() async throws {
    guard CommandLine.arguments.count == 2, AXIsProcessTrusted() else {
        throw CheckFailure("usage: check-web-tools APP (requires Accessibility)")
    }
    let bundle = URL(fileURLWithPath: CommandLine.arguments[1]).standardizedFileURL
    guard Bundle(url: bundle)?.bundleIdentifier == "dev.vzctl.ui.native-beta",
          let binary = Bundle(url: bundle)?.executableURL else { throw CheckFailure("Expected native beta bundle") }
    let state = FileManager.default.temporaryDirectory.appendingPathComponent("vz-web-" + UUID().uuidString)
    try FileManager.default.createDirectory(at: state, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
    defer { try? FileManager.default.removeItem(at: state) }

    let process = Process()
    process.executableURL = URL(fileURLWithPath: "/usr/bin/sandbox-exec")
    process.arguments = ["-p", "(version 1)(allow default)(deny network-outbound (remote ip \"*:*\") )",
                         binary.path, "-ApplePersistenceIgnoreState", "YES", "-NSQuitAlwaysKeepsWindows", "NO"]
    process.environment = ["PATH": "/usr/bin:/bin", "VZCTL_STATE_DIR": state.path,
                           "VZCTL_API_LISTEN": "unix:" + state.appendingPathComponent("api.sock").path]
    try process.run()
    defer { if process.isRunning { process.terminate() }; process.waitUntilExit() }
    let app: NSRunningApplication = try wait("running native beta") {
        guard let app = NSRunningApplication(processIdentifier: process.processIdentifier),
              app.bundleIdentifier == "dev.vzctl.ui.native-beta", app.isFinishedLaunching else { return nil }
        return app
    }
    _ = app.activate()
    try verify(app)
}

do { try await run() } catch {
    FileHandle.standardError.write(Data("check-web-tools: \(error.localizedDescription)\n".utf8))
    exit(1)
}
