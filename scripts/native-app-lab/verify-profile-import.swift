import AppKit
import ApplicationServices

private func choose(_ button: AXUIElement, in root: AXUIElement, url: URL) throws {
    FileHandle.standardOutput.write(Data(("Picking " + url.lastPathComponent + "\n").utf8))
    try press(button)
    let sheet = try wait("file picker") { find(root) { attribute($0, kAXRoleAttribute) as? String == kAXSheetRole } }
    let ready = try wait("ready picker") { find(sheet) { attribute($0, kAXSubroleAttribute) as? String == kAXSearchFieldSubrole } }
    var pid: pid_t = -1, service: pid_t = -1
    AXUIElementGetPid(root, &pid)
    AXUIElementGetPid(ready, &service)
    func send(_ code: CGKeyCode, flags: CGEventFlags = []) throws {
        guard NSWorkspace.shared.frontmostApplication?.processIdentifier == pid else { throw Failure("Fixture lost focus") }
        for down in [true, false] {
            let event = CGEvent(keyboardEventSource: nil, virtualKey: code, keyDown: down)
            event?.flags = flags
            event?.post(tap: .cghidEventTap)
        }
    }
    Thread.sleep(forTimeInterval: 0.3)
    try send(5, flags: [.maskCommand, .maskShift])
    func focused() -> AXUIElement? {
        guard let item = attribute(AXUIElementCreateSystemWide(), kAXFocusedUIElementAttribute) else { return nil }
        return (item as! AXUIElement)
    }
    let field = try wait("Go to Folder field") {
        guard let field = focused() else { return nil }
        var owner: pid_t = 0
        AXUIElementGetPid(field, &owner)
        guard owner == service || owner == pid else { return nil }
        return attribute(field, kAXIdentifierAttribute) as? String == "PathTextField" ? field : nil
    }
    guard AXUIElementSetAttributeValue(field, kAXValueAttribute as CFString, (url.path + " ") as CFString) == .success else {
        throw Failure("Cannot enter the fixture path")
    }
    var end = CFRange(location: url.path.utf16.count + 1, length: 0)
    if let range = AXValueCreate(.cfRange, &end) {
        AXUIElementSetAttributeValue(field, kAXSelectedTextRangeAttribute as CFString, range)
    }
    try send(51) // Delete the trailing space to trigger path completion.
    _ = try wait("exact chosen path") { attribute(field, kAXValueAttribute) as? String == url.path ? field : nil }
    let go = try node(sheet, id: "GoToWindow")
    _ = try wait("completion for " + url.lastPathComponent) {
        find(go) { element in
            guard attribute(element, kAXRoleAttribute) as? String == kAXStaticTextRole else { return false }
            return [kAXValueAttribute, kAXDescriptionAttribute].contains { key in
                (attribute(element, key) as? String)?.contains(url.lastPathComponent) == true
            }
        }
    }
    try send(36)
    let accept = try wait("enabled picker button") {
        find(sheet) { attribute($0, kAXIdentifierAttribute) as? String == "OKButton" &&
                      attribute($0, kAXEnabledAttribute) as? Bool == true }
    }
    try press(accept)
}

@main private struct VerifyProfile {
    @MainActor static func main() async {
        do { try await run() }
        catch {
            FileHandle.standardError.write(Data((error.localizedDescription + "\n").utf8))
            exit(1)
        }
    }

    @MainActor static func run() async throws {
        guard CommandLine.arguments.count == 3, AXIsProcessTrusted() else {
            throw Failure("Supply the test bundle and allow Accessibility for the runner.")
        }
        let url = URL(fileURLWithPath: CommandLine.arguments[1])
        let dir = URL(fileURLWithPath: CommandLine.arguments[2], isDirectory: true)
        guard let id = Bundle(url: url)?.bundleIdentifier, id.hasPrefix("dev.vzctl.fixture.") else {
            throw Failure("Expected an isolated fixture bundle ID")
        }
        defer { UserDefaults.standard.removePersistentDomain(forName: id) }
        let profile = dir.appending(path: "profile.json")
        struct Profile: Decodable {
            struct Project: Decodable { let path: String }
            let projects: [Project]
        }
        let source = try JSONDecoder().decode(Profile.self, from: Data(contentsOf: profile))
        guard source.projects.count == 1, let project = source.projects.first else { throw Failure("Expected one real project") }
        let config = URL(fileURLWithPath: project.path).appending(path: "hypernetwork.config.yaml")
        let contents = try Data(contentsOf: config)
        let missing = dir.appending(path: "weg")
        let replacement = dir.appending(path: "neu")
        try FileManager.default.createDirectory(at: replacement, withIntermediateDirectories: false)
        try contents.write(to: replacement.appending(path: "hypernetwork.config.yaml"))
        let extra = dir.appending(path: "missing.json"), incompatible = dir.appending(path: "future.json")
        let row: [String: Any] = ["path": missing.path, "name": "Fehlendes Projekt", "openedAt": 3]
        try JSONSerialization.data(withJSONObject: ["version": 1, "projects": [row], "settings": [:]]).write(to: extra)
        try Data(#"{"version":2}"#.utf8).write(to: incompatible)

        let fixture = try WireFixture { request, _ in
            switch (request.method, request.path) {
            case ("GET", "/v1/stacks"): .http(200, #"{"stacks":[]}"#)
            case ("GET", "/v1/vms"): .http(200, #"{"vms":[]}"#)
            case ("POST", "/v1/stacks"): .http(200, String(decoding: request.body, as: UTF8.self))
            default: .http(404, "{}")
            }
        }
        defer { fixture.close() }
        let launch = NSWorkspace.OpenConfiguration()
        launch.createsNewApplicationInstance = true
        launch.environment = fixture.environment
        launch.arguments = ["-ApplePersistenceIgnoreState", "YES", "-NSQuitAlwaysKeepsWindows", "NO",
                            "-NSNavPanelFileListModeForOpenMode", "2"]
        let (app, owned) = try await OwnedLabApp.open(url, configuration: launch)
        defer { owned.closeAfterError() }
        let root = AXUIElementCreateApplication(app.processIdentifier)
        let win = try window(root)
        // The import lives in Settings; the recent projects page only lists the result.
        func importProfile(_ file: URL) throws {
            try press(node(win, id: "nav.settings"))
            try choose(node(win, id: "profile.import"), in: root, url: file)
        }
        func showRecent() throws {
            try press(node(win, id: "nav.recent"))
            _ = try node(win, id: "recent.open." + project.path)
        }
        try importProfile(profile)
        _ = try node(win, id: "profile.success")
        let language = try node(win, id: "settings.language"), theme = try node(win, id: "settings.theme")
        guard attribute(try named(language, "Deutsch"), kAXValueAttribute) as? Bool == true,
              attribute(theme, kAXValueAttribute) as? String == "Business Gray" else { throw Failure("Imported appearance mismatch") }
        try press(named(language, "English"))
        try showRecent()
        try importProfile(profile)
        _ = try named(win, "Profile imported.")
        try importProfile(incompatible)
        _ = try named(win, "Profile version 2 is unsupported. Expected version 1.")
        try importProfile(extra)
        try press(node(win, id: "nav.recent"))
        let locate = try node(win, id: "recent.locate." + missing.path)
        try choose(locate, in: root, url: replacement)
        _ = try wait("relocated project") {
            find(win) { element in
                let prefix = "recent.open."
                guard let id = attribute(element, kAXIdentifierAttribute) as? String, id.hasPrefix(prefix),
                      attribute(element, kAXEnabledAttribute) as? Bool == true else { return false }
                let folder = URL(fileURLWithPath: String(id.dropFirst(prefix.count)))
                return folder.resolvingSymlinksInPath().path == replacement.resolvingSymlinksInPath().path
            }
        }
        try importProfile(extra)
        _ = try node(win, id: "profile.success")
        try showRecent()
        // Rows start as "open" until their folder check finishes, so neither ID may name the missing folder.
        let missingIDs = ["recent.open.", "recent.locate."].map { $0 + missing.path }
        guard find(win, matching: { missingIDs.contains(attribute($0, kAXIdentifierAttribute) as? String ?? "") }) == nil,
              fixture.requests.allSatisfy({ $0.method == "GET" }), try Data(contentsOf: config) == contents,
              try FileManager.default.contentsOfDirectory(atPath: fixture.state.path) == ["api.sock"] else {
            throw Failure("Reimport restored the missing entry or changed external state")
        }
        try press(node(win, id: "recent.open." + project.path))
        _ = try wait("explicit registration") { fixture.requests.contains { $0.method == "POST" && $0.path == "/v1/stacks" } ? win : nil }
        print("Picker, DE/business-gray, EN after reimport, unsupported version, missing folder and reassignment OK")
        print("Only GETs before explicit open; project file and fixture state unchanged")
        try owned.close()
    }
}
