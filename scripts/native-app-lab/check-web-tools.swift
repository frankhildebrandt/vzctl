// swiftc -warnings-as-errors owned-app.swift check-web-tools.swift -o check-web-tools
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

func activate(_ win: AXUIElement) throws {
    if attr(win, kAXMainAttribute) as? Bool == true { return }
    _ = AXUIElementPerformAction(win, kAXRaiseAction as CFString)
    _ = AXUIElementSetAttributeValue(win, kAXMainAttribute as CFString, kCFBooleanTrue)
    _ = try wait("activate own window") { (attr(win, kAXMainAttribute) as? Bool) == true ? true : nil }
}

func closeWindow(_ win: AXUIElement) throws {
    guard let b = attr(win, kAXCloseButtonAttribute), CFGetTypeID(b) == AXUIElementGetTypeID(),
          AXUIElementPerformAction(b as! AXUIElement, kAXPressAction as CFString) == .success else {
        throw CheckFailure("Cannot close test window")
    }
}

// Hidden tabs are not part of the AX tree, so this is the selected session's screen.
func findTerminal(_ window: AXUIElement) -> AXUIElement? {
    tree(window) { node in
        attr(node, kAXIdentifierAttribute) as? String == "terminal.screen"
            && attr(node, kAXRoleAttribute) as? String == kAXTextAreaRole
    }
}

func terminalScreen(_ window: AXUIElement) throws -> AXUIElement {
    try wait("native terminal") { findTerminal(window) }
}

func terminalShows(_ window: AXUIElement, _ text: String) throws {
    _ = try wait("terminal shows " + text) { () -> Bool? in
        guard let screen = findTerminal(window) else { return nil }
        return strings(screen).contains { $0.contains(text) } ? true : nil
    }
}

// Production-window check on a private, already running lab VM whose serial
// console has a shell. No VM lifecycle operation is issued by this probe.
func checkGuest(_ app: NSRunningApplication, state: URL, vm: String) throws {
    let pid = app.processIdentifier
    let root = AXUIElementCreateApplication(pid)
    func windows() -> [AXUIElement] { attr(root, kAXWindowsAttribute) as? [AXUIElement] ?? [] }
    func press(_ window: AXUIElement, _ id: String) throws {
        let control = try wait(id) { tree(window) { attr($0, kAXIdentifierAttribute) as? String == id } }
        guard attr(control, kAXEnabledAttribute) as? Bool != false,
              AXUIElementPerformAction(control, kAXPressAction as CFString) == .success else {
            throw CheckFailure("Could not press " + id)
        }
    }
    func focus(_ win: AXUIElement) throws {
        try activate(win)
        let screen = try terminalScreen(win)
        guard AXUIElementSetAttributeValue(screen, kAXFocusedAttribute as CFString, kCFBooleanTrue) == .success
        else { throw CheckFailure("Could not focus the terminal") }
    }
    func paste(_ win: AXUIElement, _ command: String) throws {
        try focus(win)
        let board = NSPasteboard.general
        // Restore the previous clipboard only while this probe still owns it.
        let saved = (board.pasteboardItems ?? []).map { item in
            let copy = NSPasteboardItem()
            for type in item.types {
                if let data = item.data(forType: type) { copy.setData(data, forType: type) }
            }
            return copy
        }
        board.clearContents()
        board.setString(command, forType: .string)
        let version = board.changeCount
        defer {
            if board.changeCount == version {
                board.clearContents()
                if !saved.isEmpty { board.writeObjects(saved) }
            }
        }
        keyboard(pid, key: 9, flags: [.maskCommand])
        Thread.sleep(forTimeInterval: 0.3)
        keyboard(pid, key: 36)
    }
    func guestSize(_ win: AXUIElement, marker: String) throws -> String {
        try paste(win, "printf '\(marker)-%s-END\\n' \"$(stty size)\"")
        let screen = try terminalScreen(win)
        return try wait("guest stty size") { () -> String? in
            for text in strings(screen) {
                if let range = text.range(of: marker + "-[0-9]+ [0-9]+-END", options: .regularExpression) {
                    return String(text[range].dropFirst(marker.count + 1).dropLast(4))
                }
            }
            return nil
        }
    }
    let helpers = state.appendingPathComponent("helpers")
    func sockets() throws -> Set<String> {
        Set(try FileManager.default.contentsOfDirectory(atPath: helpers.path).filter { $0.hasPrefix("e-") && $0.hasSuffix(".sock") })
    }
    let initial = try sockets()
    func socketCount(_ expected: Int) throws {
        _ = try wait("\(expected) private TTY sockets") {
            guard let live = try? sockets() else { return nil as Bool? }
            return live.subtracting(initial).count == expected ? true : nil
        }
    }
    func connected(_ win: AXUIElement) throws {
        _ = try label(win, "terminal.status") { $0 == "Verbunden" }
    }
    let one = try wait("VM window") { windows().first }
    try press(one, "workspace.show-vms")
    try press(one, "workspace.vm." + vm)
    try press(one, "terminal.shell")
    try connected(one)
    try paste(one, "printf 'M4-%s\\n' 'Grüße'")
    try terminalShows(one, "M4-Grüße")
    let before = try guestSize(one, marker: "OLD")
    try press(one, "terminal.console")
    try connected(one)
    try paste(one, "printf 'SER-%s\\n' eins")
    try terminalShows(one, "SER-eins")
    try press(one, "terminal.tab.Shell 1")
    try terminalShows(one, "M4-Grüße")
    let shell = try terminalScreen(one)
    guard !strings(shell).contains(where: { $0.contains("SER-eins") }) else {
        throw CheckFailure("Console output leaked into exec")
    }
    var resized = try frame(one).size
    resized.width = resized.width > 1000 ? resized.width - 130 : resized.width + 130
    guard let value = AXValueCreate(.cgSize, &resized),
          AXUIElementSetAttributeValue(one, kAXSizeAttribute as CFString, value) == .success else {
        throw CheckFailure("Could not resize VM window")
    }
    Thread.sleep(forTimeInterval: 0.4)
    let after = try guestSize(one, marker: "NEW")
    guard before != after else { throw CheckFailure("Guest PTY did not resize: " + before) }
    try press(one, "workspace.back")
    try press(one, "workspace.images")
    try press(one, "workspace.dashboard")
    if let project = tree(one, { (attr($0, kAXIdentifierAttribute) as? String)?.hasPrefix("workspace.project.") == true }) {
        guard AXUIElementPerformAction(project, kAXPressAction as CFString) == .success else {
            throw CheckFailure("Could not open the lab project")
        }
    }
    try socketCount(1)
    try press(one, "workspace.show-vms")
    try press(one, "workspace.vm." + vm)
    try terminalShows(one, "M4-Grüße")
    try focus(one)
    keyboard(pid, key: 35, flags: [.maskControl])
    keyboard(pid, key: 12, flags: [.maskControl])
    _ = try label(one, "terminal.status") { $0 == "Getrennt" }
    try socketCount(0)
    try press(one, "terminal.tab.Konsole")
    try terminalShows(one, "SER-eins")
    try press(one, "terminal.shell")
    try connected(one)
    try socketCount(1)
    keyboard(pid, key: 45, flags: [.maskCommand])
    let two = try wait("second VM window") { windows().first { !CFEqual($0, one) } }
    try press(two, "workspace.show-vms")
    try press(two, "workspace.vm." + vm)
    try press(two, "terminal.shell")
    try connected(two)
    try socketCount(2)
    try closeWindow(one)
    try socketCount(1)
    try paste(two, "printf 'SECOND-%s\\n' lebt")
    try terminalShows(two, "SECOND-lebt")
    try closeWindow(two)
    try socketCount(0)
    print("Guest \(vm): console + exec, UTF-8 paste, stty \(before) → \(after), scrollback after navigation, Ctrl-P Ctrl-Q, reopen, two windows, all TTY sockets released")
}

func run() async throws {
    guard CommandLine.arguments.count == 4, AXIsProcessTrusted() else {
        throw CheckFailure("usage: check-web-tools APP PRIVATE_LAB_STATE VM_ID (requires Accessibility)")
    }
    let bundle = URL(fileURLWithPath: CommandLine.arguments[1]).standardizedFileURL
    guard Bundle(url: bundle)?.bundleIdentifier == "dev.vzctl.ui.native-beta",
          let binary = Bundle(url: bundle)?.executableURL else { throw CheckFailure("Expected native beta bundle") }
    let state = URL(fileURLWithPath: CommandLine.arguments[2]).resolvingSymlinksInPath()
    let lab = state.deletingLastPathComponent()
    let temporary = URL(fileURLWithPath: "/tmp", isDirectory: true).resolvingSymlinksInPath()
    let attrs = try FileManager.default.attributesOfItem(atPath: lab.path)
    guard lab.deletingLastPathComponent().path == temporary.path,
          attrs[.ownerAccountID] as? UInt32 == getuid(),
          let mode = attrs[.posixPermissions] as? Int, mode & 0o077 == 0,
          state.lastPathComponent == "state" else { throw CheckFailure("Expected a private lab state below /tmp") }

    let process = Process()
    process.executableURL = URL(fileURLWithPath: "/usr/bin/sandbox-exec")
    process.arguments = ["-p", "(version 1)(allow default)(deny network-outbound (remote ip \"*:*\") )",
                         binary.path, "-ApplePersistenceIgnoreState", "YES", "-NSQuitAlwaysKeepsWindows", "NO"]
    process.environment = ["PATH": "/usr/bin:/bin", "VZCTL_STATE_DIR": state.path,
                           "VZCTL_API_LISTEN": "unix:" + state.appendingPathComponent("api.sock").path]
    let owned = try OwnedLabApp.start(process, executable: binary)
    defer { owned.closeAfterError() }
    let app: NSRunningApplication = try wait("running native beta") {
        guard let app = NSRunningApplication(processIdentifier: process.processIdentifier),
              app.bundleIdentifier == "dev.vzctl.ui.native-beta", app.isFinishedLaunching else { return nil }
        return app
    }
    _ = app.activate()
    try checkGuest(app, state: state, vm: CommandLine.arguments[3])
    try owned.close()
}

@main private enum Runner {
    static func main() async {
        do { try await run() } catch {
            FileHandle.standardError.write(Data("check-web-tools: \(error.localizedDescription)\n".utf8))
            exit(1)
        }
    }
}
