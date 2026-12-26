// Drives a new instance of the signed beta. Call through check-resources.sh with a fresh M0 lab.
import AppKit
import ApplicationServices

struct Failure: LocalizedError {
    let message: String
    init(_ message: String) { self.message = message }
    var errorDescription: String? { message }
}

func read(_ element: AXUIElement, _ key: String) -> AnyObject? {
    var value: CFTypeRef?
    guard AXUIElementCopyAttributeValue(element, key as CFString, &value) == .success else { return nil }
    return value
}

func labels(_ node: AXUIElement) -> [String] {
    [kAXTitleAttribute, kAXValueAttribute, kAXDescriptionAttribute].compactMap { read(node, $0) as? String }
}

func nodes(_ root: AXUIElement) -> [AXUIElement] {
    var pending = [root]
    var visited = Set<AXUIElement>()
    var result: [AXUIElement] = []
    while let next = pending.popLast() {
        guard visited.insert(next).inserted else { continue }
        result.append(next)
        pending.append(contentsOf: read(next, kAXChildrenAttribute) as? [AXUIElement] ?? [])
    }
    return result
}

func wait<T>(_ description: String, _ match: () -> T?) throws -> T {
    let until = ProcessInfo.processInfo.systemUptime + 12
    repeat {
        if let result = autoreleasepool(invoking: match) { return result }
        Thread.sleep(forTimeInterval: 0.06)
    } while ProcessInfo.processInfo.systemUptime < until
    throw Failure("UI timeout: " + description)
}

struct Window {
    let app: AXUIElement

    var surface: AXUIElement? {
        guard let focused = read(app, kAXFocusedWindowAttribute) as! AXUIElement? else { return nil }
        return (read(focused, "AXSheets") as? [AXUIElement])?.last ?? focused
    }

    var elements: [AXUIElement] { surface.map(nodes) ?? [] }

    func find(_ id: String) -> AXUIElement? { elements.first { read($0, kAXIdentifierAttribute) as? String == id } }
    func control(_ id: String) throws -> AXUIElement { try wait(id) { find(id) } }

    func press(_ node: AXUIElement, _ description: String, transition: (() throws -> Void)? = nil) throws {
        let role = read(node, kAXRoleAttribute) as? String ?? "missing role"
        guard read(node, kAXEnabledAttribute) as? Bool != false else { throw Failure("Disabled: " + description) }
        let status = AXUIElementPerformAction(node, kAXPressAction as CFString)
        // A menu or sheet may replace its source before AXPress returns. Never retry
        // a mutation: only accept an ambiguous reply if we observe its UI transition.
        let changed = transition != nil && [.cannotComplete, .invalidUIElement, .attributeUnsupported].contains(status)
        guard status == .success || changed else { throw Failure("Cannot press " + description + " (" + role + ", AX " + String(status.rawValue) + ")") }
        try transition?()
    }

    func click(_ id: String, transition: (() throws -> Void)? = nil) throws {
        let button = try wait("pressable " + id) {
            elements.first { item in
                guard read(item, kAXIdentifierAttribute) as? String == id, read(item, kAXEnabledAttribute) as? Bool == true else { return false }
                var actions: CFArray?
                return AXUIElementCopyActionNames(item, &actions) == .success && (actions as? [String])?.contains(kAXPressAction) == true
            }
        }
        try press(button, id, transition: transition)
    }

    func edit(_ id: String, _ value: String) throws {
        let field = try wait("editable " + id) {
            guard let labeled = find(id) else { return nil as AXUIElement? }
            return nodes(labeled).first { ["AXTextField", "AXTextArea"].contains(read($0, kAXRoleAttribute) as? String ?? "") }
        }
        var pid: pid_t = 0
        guard AXUIElementGetPid(field, &pid) == .success,
              AXUIElementSetAttributeValue(field, kAXFocusedAttribute as CFString, kCFBooleanTrue) == .success
        else { throw Failure("Cannot focus " + id) }
        func key(_ code: CGKeyCode, flags: CGEventFlags = [], text: String? = nil) {
            for down in [true, false] {
                let event = CGEvent(keyboardEventSource: nil, virtualKey: code, keyDown: down)
                event?.flags = flags
                if let text {
                    let characters = Array(text.utf16)
                    event?.keyboardSetUnicodeString(stringLength: characters.count, unicodeString: characters)
                }
                event?.postToPid(pid)
            }
        }
        key(0, flags: .maskCommand)
        key(0, text: value)
        key(48) // Commit by tabbing out of the field.
        _ = try wait(id + " = " + value) { read(field, kAXValueAttribute) as? String == value ? true : nil }
    }

    /// Opens the trailing ellipsis menu of a list row and presses the item whose
    /// identifier or title is in `keys`. Menu items exist only while their menu is
    /// open; the ellipsis follows the row among its AX siblings.
    func rowMenuItem(_ row: String, _ keys: [String], transition: (() throws -> Void)? = nil) throws {
        let menuRoles = ["AXMenuButton", "AXPopUpButton"]
        let menu: AXUIElement = try wait("ellipsis menu of " + row) {
            guard let node = find(row), let parent = read(node, kAXParentAttribute),
                  CFGetTypeID(parent) == AXUIElementGetTypeID() else { return nil }
            let siblings = read(parent as! AXUIElement, kAXChildrenAttribute) as? [AXUIElement] ?? []
            guard let index = siblings.firstIndex(of: node) else { return nil }
            return siblings[index...].lazy.compactMap { nodes($0).first { menuRoles.contains(read($0, kAXRoleAttribute) as? String ?? "") } }.first
        }
        var item: AXUIElement?
        try press(menu, "ellipsis menu of " + row) { item = try wait("menu item " + keys[0]) { menuItem(keys, below: menu) } }
        guard let item else { throw Failure("Missing menu item " + keys[0]) }
        try press(item, keys[0], transition: transition)
    }

    private func menuItem(_ keys: [String], below menu: AXUIElement) -> AXUIElement? {
        nodes(menu).first { item in
            read(item, kAXRoleAttribute) as? String == "AXMenuItem" && read(item, kAXEnabledAttribute) as? Bool == true &&
                [kAXIdentifierAttribute, kAXTitleAttribute].contains { keys.contains(read(item, $0) as? String ?? "") }
        }
    }

    func chooseAlias(_ alias: String) throws {
        func option() -> AXUIElement? {
            nodes(app).first { read($0, kAXRoleAttribute) as? String == "AXMenuItem" && labels($0).contains(alias) }
        }
        try click("images.alias") { _ = try wait("catalog option " + alias, option) }
        try press(try wait(alias, option), alias) {
            _ = try wait("selected " + alias) { find("images.alias").flatMap { labels($0).contains(alias) ? true : nil } }
        }
    }

    func text(_ id: String, contains needle: String) throws -> String {
        try wait(id + " contains " + needle) {
            guard let node = find(id) else { return nil }
            let text = nodes(node).flatMap(labels).joined(separator: "\n")
            return text.localizedCaseInsensitiveContains(needle) ? text : nil
        }
    }

    /// Switches the open container to its Inspect tab and waits for `needle`.
    func inspect(contains needle: String) throws {
        let tab = try wait("Inspect tab") {
            elements.first { read($0, kAXRoleAttribute) as? String == kAXRadioButtonRole && labels($0).contains("Inspect") }
        }
        try press(tab, "Inspect tab")
        _ = try text("resources.container.inspect", contains: needle)
    }

    func dialog(_ button: String, id: String? = nil, expectedText: [String] = []) throws {
        let node: AXUIElement = try wait("confirmation: " + button) {
            for sheet in elements {
                let role = read(sheet, kAXRoleAttribute) as? String
                let subrole = read(sheet, kAXSubroleAttribute) as? String
                guard role == "AXSheet" || role == "AXDialog" || subrole == "AXDialog" || subrole == "AXSystemDialog" else { continue }
                let items = nodes(sheet)
                let message = items.flatMap(labels).joined(separator: " ")
                guard expectedText.allSatisfy({ message.localizedCaseInsensitiveContains($0) }) else { continue }
                if let button = items.first(where: { item in
                    let identifier = read(item, kAXIdentifierAttribute) as? String
                    return read(item, kAXRoleAttribute) as? String == "AXButton"
                        && ((id != nil && identifier == id) || labels(item).contains(button))
                }) { return button }
            }
            return nil
        }
        // AppKit can detach the sheet's AXButton during AXPress and report
        // attributeUnsupported after the action has already dismissed the sheet.
        let result = AXUIElementPerformAction(node, kAXPressAction as CFString)
        guard [.success, .attributeUnsupported, .cannotComplete, .invalidUIElement].contains(result) else {
            throw Failure("Cannot press confirmation " + button + " (AX " + String(result.rawValue) + ")")
        }
        _ = try wait("confirmation dismissed") { !elements.contains(node) ? true : nil }
    }

    func scoped(visible: String, absent: String) throws {
        _ = try control(visible)
        guard find(absent) == nil else { throw Failure("Foreign project row " + absent) }
    }
}

struct Lab {
    let root: URL
    func file(_ path: String) -> URL { root.appendingPathComponent(path) }
    func contents(_ name: String) throws -> String { try String(contentsOf: file(name), encoding: .utf8) }
    var actions: [String] { ((try? contents("actions")) ?? "").split(separator: "\n").map(String.init) }

    func request(_ path: String, post body: [String: Any]? = nil) throws -> [String: Any] {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/curl")
        var args = ["-q", "-fsS", "--noproxy", "*", "--unix-socket", file("state/api.sock").path,
                    "--max-time", "3", "http://localhost/v1/" + path]
        if let body {
            let data = try JSONSerialization.data(withJSONObject: body)
            args += ["-H", "Content-Type: application/json", "--data", String(decoding: data, as: UTF8.self)]
        }
        process.arguments = args
        let output = Pipe()
        process.standardOutput = output
        try process.run()
        let data = output.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        guard process.terminationStatus == 0,
              let json = try JSONSerialization.jsonObject(with: data) as? [String: Any] else { throw Failure("REST " + path) }
        return json
    }

    func networkIDs() throws -> Set<String> {
        guard let rows = try request("nets")["networks"] as? [[String: Any]] else { throw Failure("network snapshot missing") }
        return Set(rows.compactMap { $0["id"] as? String })
    }
}

func networks(_ ui: Window, lab: Lab) throws {
    try ui.click("workspace.project.edge-dmz")
    try ui.click("workspace.networks")
    try ui.scoped(visible: "resources.net.edge-dmz/lan", absent: "resources.net.edge-alt/lan")
    try ui.rowMenuItem("resources.net.edge-dmz/lan", ["resources.net.delete.edge-dmz/lan", "Löschen …"])
    try ui.dialog("Abbrechen", expectedText: ["lan", "edge-dmz"])
    let before = try lab.networkIDs()
    guard before == ["edge-dmz/lan", "edge-alt/lan"] else { throw Failure("delete cancel changed networks") }
    try ui.click("workspace.project.edge-alt")
    try ui.click("workspace.networks")
    try ui.scoped(visible: "resources.net.edge-alt/lan", absent: "resources.net.edge-dmz/lan")
    try ui.rowMenuItem("resources.net.edge-alt/lan", ["resources.net.delete.edge-alt/lan", "Löschen …"])
    try ui.dialog("Löschen", expectedText: ["lan", "edge-alt"])
    _ = try wait("only edge-dmz/lan remains in the supervisor and the deleted row disappears") {
        (try? lab.networkIDs()) == ["edge-dmz/lan"] && ui.find("resources.net.edge-alt/lan") == nil ? true : nil
    }
    print("networks: same short name, two scoped rows; cancel kept both; confirmed edge-alt deletion left edge-dmz/lan")
}

func containers(_ ui: Window, lab: Lab) throws {
    try ui.click("workspace.containers")
    try ui.scoped(visible: "resources.container.b22222222222", absent: "resources.container.a11111111111")
    try ui.click("resources.container.b22222222222")
    _ = try ui.text("resources.container.logs", contains: "fixture-log-edge-alt")
    try ui.inspect(contains: "inspect-edge-alt")
    try ui.click("workspace.project.edge-dmz")
    try ui.click("workspace.containers")
    try ui.scoped(visible: "resources.container.a11111111111", absent: "resources.container.b22222222222")
    try ui.click("resources.container.a11111111111")
    try ui.inspect(contains: "inspect-edge-dmz")
    try ui.click("resources.container.start.a11111111111")
    _ = try ui.text("resources.container.inspect", contains: "running")
    guard lab.actions == ["docker --project edge-dmz --format json start a11111111111"],
          !FileManager.default.fileExists(atPath: lab.file("started-b22222222222").path) else {
        throw Failure("unexpected Docker actions")
    }
    try Data().write(to: lab.file("edge-alt-inactive"))
    try ui.click("workspace.project.edge-alt")
    try ui.click("workspace.containers")
    _ = try wait("inactive Docker host message") { ui.elements.first { labels($0).contains("Docker-VM ist gestoppt") } }
    guard ui.find("resources.container.b22222222222") == nil, lab.actions.count == 1 else {
        throw Failure("inactive host requested Docker or showed stale containers")
    }
    try ui.click("workspace.project.edge-dmz")
    print("containers: two project-specific inspect results; edge-dmz exited -> running, one call; stopped edge-alt shows neutral status")
}

func images(_ ui: Window, lab: Lab) throws {
    try ui.click("workspace.images")
    try ui.click("images.rebake")
    try ui.dialog("Abbrechen", id: "images.replacement.cancel", expectedText: ["ubuntu", "v1"])
    guard try lab.contents("sealed.fixture") == "fixture-old", lab.actions.count == 1 else {
        throw Failure("image replace cancel changed content or started job")
    }
    try ui.click("images.rebake")
    try ui.dialog("Ersetzen", id: "images.replacement.confirm", expectedText: ["ubuntu", "v1"])
    let text = try ui.text("images.job.id", contains: "-")
    guard let range = text.range(of: #"[0-9a-fA-F]{8}(?:-[0-9a-fA-F]{4}){3}-[0-9a-fA-F]{12}"#, options: .regularExpression)
    else { throw Failure("missing supervisor job ID in " + text) }
    let id = String(text[range])
    _ = try ui.text("images.job.logs", contains: "[builder-serial] fixture preparing")
    guard try lab.request("jobs/" + id)["status"] as? String == "running" else { throw Failure("job not running") }
    try ui.click("workspace.networks")
    _ = try ui.control("resources.net.edge-dmz/lan")
    try ui.click("workspace.images")
    _ = try ui.text("images.job.id", contains: id)
    _ = try ui.text("images.job.logs", contains: "[builder-serial] fixture preparing")
    try Data().write(to: lab.file("finish-job"))
    _ = try ui.text("images.job.status", contains: "erfolgreich")
    _ = try ui.text("images.job.logs", contains: "[builder-serial] fixture sealed")
    let job = try lab.request("jobs/" + id)
    let images = try lab.request("images")["images"] as? [[String: Any]]
    let tags = images?.first?["tags"] as? [[String: Any]]
    guard job["status"] as? String == "succeeded", job["jobId"] as? String == id,
          (job["log"] as? [String])?.contains("[builder-serial] fixture sealed") == true,
          tags?.first?["agent_version"] as? String == "fixture-new",
          lab.actions == ["docker --project edge-dmz --format json start a11111111111", "image rebake ubuntu --tag v1 --format json"] else {
        throw Failure("unexpected terminal job, image, or mutation count")
    }
    print("images: cancelled unchanged; job=\(id) running -> succeeded; builder log survived navigation; one rebake; fixture-new")
}

func run() async throws {
    let args = CommandLine.arguments
    guard args.count == 4, ["all", "images", "containers"].contains(args[3]) else { throw Failure("usage: check-resources APP|--probe LAB all|images|containers") }
    let lab = Lab(root: URL(fileURLWithPath: args[2]).standardizedFileURL)
    guard try lab.contents(".vzctl-native-app-lab").trimmingCharacters(in: .whitespacesAndNewlines) == lab.root.path
    else { throw Failure("expected private laboratory") }
    if args[1] == "--probe" {
        if args[3] != "containers" { try checkImageSequence(nil, lab: lab) }
        if args[3] != "images" { try checkContainerSequence(nil, lab: lab) }
        return
    }
    let app = URL(fileURLWithPath: args[1]).standardizedFileURL
    guard Bundle(url: app)?.bundleIdentifier == "dev.vzctl.ui.native-beta",
          AXIsProcessTrusted() else { throw Failure("expected private lab, native beta and Accessibility permission") }
    let config = NSWorkspace.OpenConfiguration()
    config.createsNewApplicationInstance = true
    config.activates = true
    config.environment = ["VZCTL_STATE_DIR": lab.file("state").path, "VZCTL_API_LISTEN": "unix:" + lab.file("state/api.sock").path]
    config.arguments = ["-ApplePersistenceIgnoreState", "YES", "-NSQuitAlwaysKeepsWindows", "NO",
                        "-AppleLanguages", "(de)", "-AppleLocale", "de_DE", "-vzctl.ui.settings.v1", "{ locale = deDE; }"]
    let (instance, owned) = try await OwnedLabApp.open(app, configuration: config)
    defer { owned.closeAfterError() }
    let ui = Window(app: AXUIElementCreateApplication(instance.processIdentifier))
    do {
        if args[3] == "all" {
            try networks(ui, lab: lab)
            try containers(ui, lab: lab)
            try images(ui, lab: lab)
        }
        if args[3] != "containers" { try checkImageSequence(ui, lab: lab) }
        if args[3] != "images" { try checkContainerSequence(ui, lab: lab) }
    } catch {
        if instance.isTerminated { FileHandle.standardError.write(Data("Lab app terminated during window check\n".utf8)) }
        let diagnostics = ui.elements.compactMap { node in
            let role = read(node, kAXRoleAttribute) as? String ?? ""
            let id = read(node, kAXIdentifierAttribute) as? String ?? ""
            let label = labels(node).joined(separator: " ")
            return id.isEmpty && label.isEmpty ? nil : "\(role) \(id) \(label.prefix(160))"
        }
        FileHandle.standardError.write(Data(diagnostics.joined(separator: "\n").utf8))
        throw error
    }
    try owned.close()
}

@main private enum Runner {
    static func main() async {
        do { try await run() } catch {
            FileHandle.standardError.write(Data(("\n" + error.localizedDescription + "\n").utf8))
            exit(1)
        }
    }
}
