// Compile with the native WireFixture. Only drives the signed, disposable bundle passed by the wrapper.
import AppKit
import ApplicationServices

private struct Failure: LocalizedError {
    let reason: String
    init(_ reason: String) { self.reason = reason }
    var errorDescription: String? { reason }
}

private func attribute(_ node: AXUIElement, _ key: String) -> AnyObject? {
    var value: CFTypeRef?
    guard AXUIElementCopyAttributeValue(node, key as CFString, &value) == .success else { return nil }
    return value
}

private func find(_ node: AXUIElement, matching: (AXUIElement) -> Bool) -> AXUIElement? {
    if matching(node) { return node }
    for child in attribute(node, kAXChildrenAttribute) as? [AXUIElement] ?? [] {
        if let match = find(child, matching: matching) { return match }
    }
    return nil
}

private func wait(_ description: String, _ match: () -> AXUIElement?) throws -> AXUIElement {
    let limit = Date.now.addingTimeInterval(8)
    repeat {
        if let element = match() { return element }
        Thread.sleep(forTimeInterval: 0.06)
    } while Date.now < limit
    throw Failure("AX timeout: " + description)
}

private func node(_ root: AXUIElement, id: String) throws -> AXUIElement {
    try wait(id) { find(root) { attribute($0, kAXIdentifierAttribute) as? String == id } }
}

private func named(_ root: AXUIElement, _ label: String) throws -> AXUIElement {
    try wait(label) {
        find(root) { item in
            [kAXTitleAttribute, kAXDescriptionAttribute, kAXValueAttribute].contains { attribute(item, $0) as? String == label }
        }
    }
}

private func press(_ node: AXUIElement) throws {
    guard attribute(node, kAXEnabledAttribute) as? Bool != false,
          AXUIElementPerformAction(node, kAXPressAction as CFString) == .success else { throw Failure("AX press failed") }
}

private func shortcut(_ pid: pid_t, key: CGKeyCode) {
    for down in [true, false] {
        let event = CGEvent(keyboardEventSource: nil, virtualKey: key, keyDown: down)
        event?.flags = [.maskCommand]
        event?.postToPid(pid)
    }
}

private func window(_ root: AXUIElement, otherThan first: AXUIElement? = nil) throws -> AXUIElement {
    try wait("workspace window") {
        (attribute(root, kAXWindowsAttribute) as? [AXUIElement])?.first { $0 != first }
    }
}

private func reply(_ request: WireRequest, _ attempt: Int) -> WireReply {
    switch (request.method, request.path) {
    case ("GET", "/v1/stacks"):
        .http(200, #"{"stacks":[{"id":"fixture","name":"Fixture","path":"/tmp/vz124-fixture"}]}"#)
    case ("GET", "/v1/vms"): .http(200, #"{"vms":[{"id":"fixture/vm","state":"running"}]}"#)
    case ("GET", "/v1/stacks/fixture/status"): .http(200, #"{"sections":{"stack":{"data":{"project":"fixture","items":[]}}}}"#)
    case ("GET", "/v1/doctor"):
        .http(200, #"{"command":"doctor","status":"warn","summary":{"ok":0,"warnings":1,"failures":0},"checks":[{"id":"dns.bind_helper","status":"warn","message":"fixture","details":{"requires_helper":true}}]}"#)
    case ("POST", "/v1/dns/bind-helper"):
        .http(500, #"{"error":{"code":"internal","message":"User canceled. (-128)"}}"#)
    case ("GET", "/v1/stacks/fixture/debug/sources"):
        .http(200, #"{"sources":{"dataSources":{"postgres":{"default":"test-db","via":"fixture/vm","entries":["test-db"]}}}}"#)
    case ("GET", "/v1/stacks/fixture/debug/doctor"): .http(200, #"{"doctor":{"ok":true,"checks":[]}}"#)
    case ("POST", "/v1/stacks/fixture/debug/postgres/query"):
        attempt == 1 ? .http(200, #"{"result":{"rowCount":1,"rows":[["42"]]}}"#)
                     : .http(400, #"{"error":{"code":"bad_request","message":"password=private-sentinel"}}"#)
    default: .http(404, #"{"error":{"code":"not_found"}}"#)
    }
}

/// Restore the clipboard after the copy check, unless another app changed it in the meantime.
@MainActor private func verifyCopy(_ button: AXUIElement) throws -> String {
    let board = NSPasteboard.general
    let previous: [[NSPasteboard.PasteboardType: Data]] = board.pasteboardItems?.map { item in
        Dictionary(uniqueKeysWithValues: item.types.compactMap { type in item.data(forType: type).map { (type, $0) } })
    } ?? []
    let before = board.changeCount
    try press(button)
    _ = try wait("clipboard") { board.changeCount != before ? button : nil }
    let read = board.changeCount
    let report = board.string(forType: .string) ?? ""
    if report.contains("postgresQuery"), board.changeCount == read {
        board.clearContents()
        let items = previous.map { content in
            let item = NSPasteboardItem()
            for (type, data) in content { item.setData(data, forType: type) }
            return item
        }
        if !items.isEmpty { board.writeObjects(items) }
    }
    return report
}

@main private struct Verify {
    @MainActor static func main() async throws {
        guard CommandLine.arguments.count == 2, AXIsProcessTrusted() else {
            throw Failure("Supply the test bundle and allow Accessibility for the runner.")
        }
        let url = URL(fileURLWithPath: CommandLine.arguments[1])
        guard let id = Bundle(url: url)?.bundleIdentifier, id.hasPrefix("dev.vzctl.fixture.") else {
            throw Failure("Expected an isolated fixture bundle ID")
        }
        defer { UserDefaults.standard.removePersistentDomain(forName: id) }
        let fixture = try WireFixture { request, attempt in reply(request, attempt) }
        var closed = false
        defer { if !closed { fixture.close() } }
        let launch = NSWorkspace.OpenConfiguration()
        launch.createsNewApplicationInstance = true
        launch.environment = fixture.environment
        launch.arguments = ["-ApplePersistenceIgnoreState", "YES", "-NSQuitAlwaysKeepsWindows", "NO"]
        let app = try await NSWorkspace.shared.openApplication(at: url, configuration: launch)
        defer { app.terminate() }
        let root = AXUIElementCreateApplication(app.processIdentifier)
        let first = try window(root)
        _ = try node(first, id: "workspace.vm.fixture/vm")

        shortcut(app.processIdentifier, key: 45) // Cmd-N
        let second = try window(root, otherThan: first)
        shortcut(app.processIdentifier, key: 43) // Cmd-comma
        let language = try node(second, id: "settings.language")
        try press(named(language, "Deutsch"))
        _ = try named(first, "Virtuelle Maschinen")
        let menu = try wait("menu bar") { attribute(root, kAXMenuBarAttribute).map { $0 as! AXUIElement } }
        _ = try named(menu, "Projektordner öffnen …")
        try press(named(language, "English"))
        _ = try named(first, "Virtual machines")
        _ = try named(second, "Host OIDC defaults")
        _ = try named(menu, "Open Project Folder…")
        _ = try named(menu, "Diagnostics")
        let theme = try node(second, id: "settings.theme")
        try press(theme)
        try press(named(theme, "Dark"))
        _ = try wait("dark theme") { attribute(theme, kAXValueAttribute) as? String == "Dark" ? theme : nil }
        try press(theme)
        try press(named(theme, "System default"))
        try press(named(language, "System default"))
        try press(named(language, "English"))
        print("DE/EN/system and dark/system: two live windows and app commands; Cmd-N and Cmd-comma OK")

        try press(node(second, id: "nav.doctor"))
        try press(node(second, id: "doctor.bind"))
        _ = try named(second, "Administrator dialog cancelled.")
        try press(node(second, id: "workspace.project.fixture"))
        try press(node(second, id: "nav.debug"))
        let sql = try node(second, id: "debug.sql")
        guard AXUIElementSetAttributeValue(sql, kAXFocusedAttribute as CFString, kCFBooleanTrue) == .success else {
            throw Failure("SQL field must accept keyboard/VoiceOver focus")
        }
        let run = try node(second, id: "debug.run")
        guard attribute(run, kAXRoleAttribute) as? String == kAXButtonRole else { throw Failure("Missing button semantics") }
        _ = try named(second, "Run query")
        try press(run)
        _ = try node(second, id: "diagnostics.copy")
        try press(run)
        _ = try node(second, id: "diagnostics.notice")
        try press(node(second, id: "nav.errors"))
        let report = try verifyCopy(node(second, id: "diagnostics.copy"))
        guard !report.contains("private-sentinel"), report.components(separatedBy: "postgresQuery").count == 2,
              report.contains("HTTP 400"), report.contains("adminCancelled") else { throw Failure("Unexpected exported diagnosis") }
        guard fixture.requests.filter({ $0.path.hasSuffix("/postgres/query") }).count == 2,
              fixture.requests.filter({ $0.path == "/v1/dns/bind-helper" }).count == 1 else { throw Failure("Unexpected request count") }
        print("Simulated Admin cancellation; SQL success + failure; AX role, focus and redacted clipboard OK")

        fixture.close()
        closed = true
        _ = try node(first, id: "workspace.offline")
        _ = try named(first, "Supervisor unavailable. Check that it is running.")
        print("Unreachable supervisor visible; all requests used fixture socket")
    }
}
