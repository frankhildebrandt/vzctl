// Compile with the native WireFixture. Only drives the signed, disposable bundle passed by the wrapper.
import AppKit
import ApplicationServices

private func strings(_ node: AXUIElement) -> [String] {
    [kAXTitleAttribute, kAXValueAttribute, kAXDescriptionAttribute, kAXPlaceholderValueAttribute]
        .compactMap { attribute(node, $0) as? String }
}

private func activate(_ item: AXUIElement, line: Int = #line) throws {
    let role = attribute(item, kAXRoleAttribute) as? String ?? ""
    let id = attribute(item, kAXIdentifierAttribute) as? String ?? ""
    do { try press(item) } catch {
        throw Failure("AX press at verify-diagnostics.swift:\(line) failed: \(role) \(id) \(strings(item).prefix(1))")
    }
}

private func label(_ node: AXUIElement, _ name: String) -> Bool {
    if strings(node).contains(name) { return true }
    guard let title = attribute(node, kAXTitleUIElementAttribute), CFGetTypeID(title) == AXUIElementGetTypeID() else { return false }
    return strings(title as! AXUIElement).contains(name)
}

private func control(_ root: AXUIElement, _ name: String, _ roles: [String] = ["AXButton"]) throws -> AXUIElement {
    try wait(name) {
        find(root) { item in
            roles.contains(attribute(item, kAXRoleAttribute) as? String ?? "") && label(item, name) &&
                attribute(item, kAXEnabledAttribute) as? Bool != false
        }
    }
}

private func text(_ root: AXUIElement, _ fragment: String) throws {
    _ = try wait(fragment) { find(root) { strings($0).contains { $0.contains(fragment) } } }
}

private func type(_ root: AXUIElement, _ name: String, _ value: String, pid: pid_t) throws {
    let field = try control(root, name, ["AXTextField","AXTextArea"])
    guard AXUIElementSetAttributeValue(field, kAXFocusedAttribute as CFString, kCFBooleanTrue) == .success else {
        throw Failure("Could not focus " + name)
    }
    shortcut(pid, key: 0) // select all within the target field
    for down in [true, false] {
        let event = CGEvent(keyboardEventSource: nil, virtualKey: 0, keyDown: down)
        event?.keyboardSetUnicodeString(stringLength: value.utf16.count, unicodeString: Array(value.utf16))
        event?.postToPid(pid)
    }
    for down in [true, false] {
        CGEvent(keyboardEventSource: nil, virtualKey: 48, keyDown: down)?.postToPid(pid)
    }
    Thread.sleep(forTimeInterval: 0.1)
}

private func picker(_ root: AXUIElement, label name: String, option: String) throws {
    let menu = try control(root, name, ["AXPopUpButton"])
    try activate(menu)
    try activate(named(menu, option))
    _ = try wait("selected " + option) {
        let picker = find(root) { item in
            attribute(item, kAXRoleAttribute) as? String == "AXPopUpButton" && label(item, name) &&
                attribute(item, kAXValueAttribute) as? String == option
        }
        return picker
    }
}

private func sheet(_ root: AXUIElement) throws -> AXUIElement {
    try wait("confirmation sheet") { find(root) { attribute($0, kAXRoleAttribute) as? String == "AXSheet" } }
}

private func answer(_ owner: AXUIElement, _ name: String) throws {
    let modal = try sheet(owner)
    let button = try control(modal, name)
    // AppKit sometimes invalidates the AX button as the sheet dismisses, before AXPress returns.
    _ = AXUIElementPerformAction(button, kAXPressAction as CFString)
    _ = try wait("dismiss " + name) {
        find(owner) { $0 == modal } == nil ? owner : nil
    }
}

private let initialYAML = """
# shared fixture document
apiVersion: hypernetwork/v1
kind: Environment
metadata: {name: fixture}
spec:
  project: fixture
  oidc:
    enabled: true # preserve neighbour
  networks: {}
"""

/// Restore the clipboard after the copy check, unless another app changed it in the meantime.
@MainActor private func verifyCopy(_ button: AXUIElement) throws -> String {
    let board = NSPasteboard.general
    let previous: [[NSPasteboard.PasteboardType: Data]] = board.pasteboardItems?.map { item in
        Dictionary(uniqueKeysWithValues: item.types.compactMap { type in item.data(forType: type).map { (type, $0) } })
    } ?? []
    let before = board.changeCount
    try activate(button)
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

private let projectSecretRoute = "/v1/projects/fixture/oidc/secret"

private func readProjectConfig(_ fixture: WireFixture) throws -> String {
    let response = Pipe()
    let curl = Process()
    curl.executableURL = URL(fileURLWithPath: "/usr/bin/curl")
    curl.arguments = ["-qfsS", "--noproxy", "*", "--max-time", "3", "--unix-socket",
                      fixture.state.appendingPathComponent("api.sock").path, "http://localhost/v1/stacks/fixture/config"]
    curl.standardOutput = response
    try curl.run()
    let data = response.fileHandleForReading.readDataToEndOfFile()
    curl.waitUntilExit()
    guard curl.terminationStatus == 0, let yaml = String(data: data, encoding: .utf8) else {
        throw Failure("Could not read the project document through the fixture socket")
    }
    return yaml
}

private func checkRequests(_ requests: [WireRequest], projectSecret: String) throws {
    let debug = "/v1/stacks/fixture/debug/"
    let expectedPosts = [
        "/v1/dns/bind-helper":2, "/v1/certs/ca/init":1, "/v1/certs/ca/install":1,
        "/v1/services/edge/restart":1, debug + "postgres/query":2, debug + "mysql/query":1,
        debug + "nats/sub":1, debug + "nats/kv/get":1, projectSecretRoute:1,
    ]
    let writes = requests.filter { $0.method != "GET" }
    guard writes.allSatisfy({ $0.method == "POST" }), Dictionary(grouping: writes, by: \.path).mapValues(\.count) == expectedPosts,
          !requests.contains(where: { $0.path.hasPrefix("/v1/stacks/other/debug/") }),
          requests.contains(where: { $0.method == "GET" && $0.path == debug + "nats/streams?source=nats%2Fmain" }) else {
        throw Failure("Unexpected request method, count or project")
    }
    let secretTraffic = requests.filter { $0.path.hasPrefix("/v1/projects/") && $0.path.contains("/oidc/secret") }
    guard secretTraffic.map({ $0.method + " " + $0.path }) == [
        "GET " + projectSecretRoute + "/capabilities", "POST " + projectSecretRoute,
    ], let upload = try? JSONDecoder().decode(ProjectSecretUpload.self, from: secretTraffic[1].body),
       upload.content == projectSecret + "\n" else { throw Failure("Unexpected project secret traffic") }
    for req in writes where req.path.hasPrefix(debug) {
        let values = try JSONSerialization.jsonObject(with: req.body) as? [String:Any]
        let source = values?["source"] as? String
        switch req.path {
        case debug + "postgres/query", debug + "mysql/query":
            guard source == (req.path.contains("postgres") ? "pg-read" : "mysql-read"),
                  values?["sql"] as? String == "SELECT 1", values?["maxRows"] as? Int == 100 else { throw Failure("SQL request mismatch") }
        case debug + "nats/sub":
            guard source == "nats/main", values?["subject"] as? String == "orders.fixture", values?["count"] as? Int == 10 else {
                throw Failure("NATS subject mismatch")
            }
        case debug + "nats/kv/get":
            guard source == "nats/main", values?["bucket"] as? String == "sessions", values?["key"] as? String == "one" else {
                throw Failure("NATS KV mismatch")
            }
        default: throw Failure("Unexpected debug request")
        }
    }
}

@MainActor private func openSettingsInSecondWindow(_ app: NSRunningApplication, root: AXUIElement,
                                                   first: AXUIElement) throws -> (AXUIElement, AXUIElement) {
    let second = try wait("second workspace with a settings sidebar") {
        (attribute(root, kAXWindowsAttribute) as? [AXUIElement])?.first { window in
            window != first && find(window) { attribute($0, kAXIdentifierAttribute) as? String == "nav.settings" } != nil
        }
    }
    func hasFocus() -> Bool {
        guard attribute(root, kAXFrontmostAttribute) as? Bool == true,
              let focused = attribute(root, kAXFocusedWindowAttribute) else { return false }
        return CFEqual(focused, second)
    }
    if !hasFocus() {
        _ = app.activate()
        let main = AXUIElementSetAttributeValue(second, kAXMainAttribute as CFString, kCFBooleanTrue)
        let raise = AXUIElementPerformAction(second, kAXRaiseAction as CFString)
        _ = try wait("second workspace to gain keyboard focus (AXMain \(main.rawValue), AXRaise \(raise.rawValue))") {
            hasFocus() ? second : nil
        }
    }
    let menu = try wait("application menu bar") { attribute(root, kAXMenuBarAttribute).map { $0 as! AXUIElement } }
    _ = try wait("enabled Settings command in the focused second workspace") {
        guard hasFocus() else { return nil }
        return find(menu) { item in
            attribute(item, kAXRoleAttribute) as? String == kAXMenuItemRole &&
                attribute(item, kAXEnabledAttribute) as? Bool == true &&
                (label(item, "Einstellungen …") || label(item, "Settings…"))
        }
    }
    shortcut(app.processIdentifier, key: 43) // ⌘, once, in the second workspace
    do {
        let picker = try node(second, id: "settings.language")
        _ = try node(first, id: "workspace.vm.fixture/vm")
        return (second, picker)
    } catch {
        let firstOpenedSettings = find(first) { attribute($0, kAXIdentifierAttribute) as? String == "settings.language" } != nil
        throw Failure("After ⌘, in workspace 2: \(error.localizedDescription); workspace 2 focused=\(hasFocus()), workspace 1 shows Settings=\(firstOpenedSettings)")
    }
}

@main private struct Verify {
    @MainActor static func main() async {
        do { try await run() } catch {
            FileHandle.standardError.write(Data((error.localizedDescription + "\n").utf8))
            exit(1)
        }
    }

    @MainActor static func run() async throws {
        let arguments = CommandLine.arguments
        let settingsRestart = arguments.count == 4 && arguments[3] == "settings-restart"
        guard arguments.count == 3 || settingsRestart else {
            throw Failure("Usage: verify BUNDLE LAB [settings-restart]")
        }
        guard AXIsProcessTrusted() else { throw Failure("Allow Accessibility for the runner.") }
        let url = URL(fileURLWithPath: arguments[1])
        guard let id = Bundle(url: url)?.bundleIdentifier, id.hasPrefix("dev.vzctl.fixture.") else {
            throw Failure("Expected an isolated fixture bundle ID")
        }
        defer { UserDefaults.standard.removePersistentDomain(forName: id) }
        let dir = URL(fileURLWithPath: arguments[2])
        let folders = ["project-a","project-b"].map { dir.appendingPathComponent($0) }
        let configs = folders.map { $0.appendingPathComponent("hypernetwork.config.yaml") }
        let otherYAML = initialYAML.replacingOccurrences(of: "project: fixture", with: "project: other")
        for (folder, source) in zip(folders, [initialYAML, otherYAML]) {
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
            try source.write(to: folder.appendingPathComponent("hypernetwork.config.yaml"), atomically: true, encoding: .utf8)
        }
        let state = dir.appendingPathComponent("state")
        let replies = DiagnosticsFixture(folders: folders, state: state)
        let fixture = try WireFixture(stateDirectory: state) { request, attempt in replies.reply(request, attempt) }
        var closed = false
        defer {
            if !closed {
                let paths = fixture.requests.map { $0.method + " " + $0.path }
                FileHandle.standardError.write(Data(("Fixture routes: " + paths.suffix(24).joined(separator: ", ") + "\n").utf8))
                fixture.close()
            }
        }
        if settingsRestart {
            try await verifySettingsRestarts(url, fixture: fixture)
            fixture.close()
            closed = true
            return
        }
        let launch = NSWorkspace.OpenConfiguration()
        launch.createsNewApplicationInstance = true
        launch.environment = fixture.environment
        launch.arguments = ["-ApplePersistenceIgnoreState", "YES", "-NSQuitAlwaysKeepsWindows", "NO"]
        let (app, owned) = try await OwnedLabApp.open(url, configuration: launch)
        defer { owned.closeAfterError() }
        let root = AXUIElementCreateApplication(app.processIdentifier)
        let first = try window(root)
        try activate(node(first, id: "workspace.show-vms"))
        _ = try node(first, id: "workspace.vm.fixture/vm")

        shortcut(app.processIdentifier, key: 45) // Cmd-N
        let (second, language) = try openSettingsInSecondWindow(app, root: root, first: first)
        try activate(named(language, "Deutsch"))
        _ = try named(first, "Virtuelle Maschinen")
        let menu = try wait("menu bar") { attribute(root, kAXMenuBarAttribute).map { $0 as! AXUIElement } }
        _ = try named(menu, "Projektordner öffnen …")
        try activate(named(language, "English"))
        _ = try named(first, "Virtual machines")
        _ = try named(second, "Host OIDC defaults")
        _ = try named(menu, "Open Project Folder…")
        _ = try named(menu, "Diagnostics")
        let theme = try node(second, id: "settings.theme")
        try activate(theme)
        try activate(named(theme, "Dark"))
        _ = try wait("dark theme") { attribute(theme, kAXValueAttribute) as? String == "Dark" ? theme : nil }
        try activate(theme)
        try activate(named(theme, "System default"))
        try activate(named(language, "System default"))
        try activate(named(language, "English"))
        print("DE/EN/system and dark/system: two live windows and app commands; Cmd-N and Cmd-comma OK")

        try type(second, "Issuer (HTTPS)", "https://host.fixture.invalid", pid: app.processIdentifier)
        try type(second, "Client ID", "fixture-host-client", pid: app.processIdentifier)
        try type(second, "New client secret", "fixture-only-host-secret", pid: app.processIdentifier)
        try activate(control(second, "Save"))
        _ = try named(second, "Saved")
        let hostConfig = fixture.state.appendingPathComponent("config/oidc-uplink.yaml")
        let hostSecret = fixture.state.appendingPathComponent("config/oidc/client-secret")
        let hostYAML = try Data(contentsOf: hostConfig)
        guard String(decoding: hostYAML, as: UTF8.self).contains("fixture-host-client"),
              !String(decoding: hostYAML, as: UTF8.self).contains("fixture-only-host-secret"),
              try String(contentsOf: hostSecret, encoding: .utf8) == "fixture-only-host-secret\n",
              try FileManager.default.attributesOfItem(atPath: hostSecret.path)[.posixPermissions] as? Int == 0o600 else {
            throw Failure("Host OIDC profile or secret mismatch")
        }
        try activate(node(second, id: "nav.doctor"))
        try activate(node(second, id: "nav.settings"))
        _ = try named(second, "fixture-host-client")
        _ = try named(second, "Secret configured. Leave empty to keep it.")
        try activate(node(second, id: "nav.doctor"))
        try activate(node(second, id: "doctor.bind"))
        _ = try named(second, "Administrator dialog cancelled.")
        try activate(control(second, "Install bind helper"))
        try text(second, "fixture bind ready")
        try activate(control(second, "Initialize CA"))
        try activate(control(second, "Trust CA"))
        try text(second, "fixture CA trusted")
        try activate(control(second, "Restart vz-edge"))
        try text(second, "fixture edge ready")
        _ = try named(second, "doctor · ok=3 warnings=0 failures=0")
        print("Doctor: bind cancellation + success, CA initialize/trust, edge restart, all three refreshed checks OK.")

        try activate(node(second, id: "workspace.project.fixture"))
        try activate(node(second, id: "nav.uplink"))
        let projectSecret = UUID().uuidString
        try type(second, "Issuer (HTTPS)", "https://issuer.fixture.invalid", pid: app.processIdentifier)
        try type(second, "Client ID", "fixture-client", pid: app.processIdentifier)
        try activate(control(second, "Use host secret", ["AXCheckBox","AXSwitch"]))
        try type(second, "New client secret", projectSecret, pid: app.processIdentifier)
        try activate(control(second, "Save"))
        _ = try named(second, "Saved")
        let updated = try readProjectConfig(fixture)
        let secretPath = fixture.state.appendingPathComponent("projects/fixture/oidc/uplink-secret")
        guard updated.contains("fixture-client"), updated.contains("https://issuer.fixture.invalid"), updated.contains("# preserve neighbour"),
              updated.contains("uplink-secret"), !updated.contains(projectSecret),
              try String(contentsOf: secretPath, encoding: .utf8) == projectSecret + "\n",
              try FileManager.default.attributesOfItem(atPath: secretPath.path)[.posixPermissions] as? Int == 0o600 else {
            throw Failure("Project YAML/secret mismatch")
        }
        try activate(node(second, id: "nav.debug"))
        try activate(node(second, id: "nav.uplink"))
        _ = try named(second, "fixture-client")
        _ = try named(second, "Secret configured. Leave empty to keep it.")
        try type(second, "Client ID", "fixture-client-updated", pid: app.processIdentifier)
        try activate(control(second, "Save"))
        _ = try named(second, "Saved")
        let kept = try readProjectConfig(fixture)
        guard kept.contains("fixture-client-updated"), kept.contains("uplink-secret"), !kept.contains(projectSecret),
              try String(contentsOf: secretPath, encoding: .utf8) == projectSecret + "\n" else {
            throw Failure("Saving a different client ID with an empty secret field did not preserve the secret")
        }
        try activate(node(second, id: "nav.debug"))
        try activate(node(second, id: "nav.uplink"))
        _ = try named(second, "fixture-client-updated")
        _ = try named(second, "Secret configured. Leave empty to keep it.")
        try activate(control(second, "Remove overrides…"))
        try answer(second, "Cancel")
        guard try readProjectConfig(fixture) == kept else { throw Failure("Cancelled remove changed YAML") }
        try activate(control(second, "Remove overrides…"))
        try answer(second, "Remove")
        _ = try named(second, "Saved")
        let restored = try readProjectConfig(fixture)
        guard restored == initialYAML, try String(contentsOf: configs[1], encoding: .utf8) == otherYAML,
              !FileManager.default.fileExists(atPath: fixture.state.appendingPathComponent("projects/other/oidc/uplink-secret").path),
              try Data(contentsOf: hostConfig) == hostYAML,
              try String(contentsOf: hostSecret, encoding: .utf8) == "fixture-only-host-secret\n",
              try String(contentsOf: secretPath, encoding: .utf8) == projectSecret + "\n" else {
            throw Failure("Removing the override changed adjacent YAML or a different project")
        }
        try activate(node(second, id: "nav.debug"))
        try activate(node(second, id: "nav.uplink"))
        let inherit = try control(second, "Use host secret", ["AXCheckBox", "AXSwitch"])
        let clientID = try control(second, "Client ID", ["AXTextField"])
        guard (attribute(inherit, kAXValueAttribute) as? NSNumber)?.boolValue == true,
              attribute(clientID, kAXValueAttribute) as? String == "" else {
            throw Failure("Reopened project did not select host defaults after override removal")
        }
        print("Project OIDC: project-scoped upload, 0600 secret retained on edit, cancel and confirm removal, host defaults on reopen.")
        try activate(node(second, id: "nav.debug"))
        let sql = try node(second, id: "debug.sql")
        guard AXUIElementSetAttributeValue(sql, kAXFocusedAttribute as CFString, kCFBooleanTrue) == .success else {
            throw Failure("SQL field must accept keyboard/VoiceOver focus")
        }
        let run = try node(second, id: "debug.run")
        guard attribute(run, kAXRoleAttribute) as? String == kAXButtonRole else { throw Failure("Missing button semantics") }
        _ = try named(second, "Run query")
        try activate(run)
        try text(second, "fixture-postgres-row")
        _ = try node(second, id: "diagnostics.copy")
        try activate(run)
        _ = try node(second, id: "diagnostics.notice")
        try picker(second, label: "Type", option: "mysql")
        _ = try named(second, "mysql-read")
        try activate(control(second, "Run query"))
        try text(second, "fixture-mysql-row")
        try picker(second, label: "Type", option: "nats")
        try activate(control(second, "List streams"))
        try text(second, "fixture-orders-stream")
        try type(second, "Subject", "orders.fixture", pid: app.processIdentifier)
        try activate(control(second, "Read messages"))
        try text(second, "fixture-order-event")
        try type(second, "Bucket", "sessions", pid: app.processIdentifier)
        try type(second, "Key", "one", pid: app.processIdentifier)
        try activate(control(second, "Read value"))
        try text(second, "fixture-stored-value")
        try activate(node(second, id: "nav.errors"))
        let postgresRow = try wait("Postgres error entry") {
            find(second) { row in
                attribute(row, kAXRoleAttribute) as? String == "AXRow" && find(row) { label($0, "postgresQuery") } != nil
            }
        }
        let single = try verifyCopy(node(postgresRow, id: "diagnostics.copy"))
        guard single.contains("postgresQuery"), single.contains("HTTP 400"), !single.contains("private-sentinel"),
              !single.contains("adminCancelled") else { throw Failure("Unexpected single clipboard entry") }
        let report = try verifyCopy(node(second, id: "diagnostics.copy"))
        guard !report.contains("private-sentinel"), report.components(separatedBy: "postgresQuery").count == 2,
              report.contains("HTTP 400"), report.contains("adminCancelled") else { throw Failure("Unexpected exported diagnosis") }
        try activate(control(second, "Clear"))
        try answer(second, "Cancel")
        _ = try named(second, "postgresQuery")
        try activate(control(second, "Clear"))
        try answer(second, "Clear")
        _ = try named(second, "No errors")
        try checkRequests(fixture.requests, projectSecret: projectSecret)
        print("Postgres, MySQL, NATS streams/subject/KV in the selected project; single/all clipboard reports redacted; clear cancel/confirm OK.")

        fixture.close()
        closed = true
        _ = try node(first, id: "workspace.offline")
        _ = try named(first, "Supervisor unavailable. Check that it is running.")
        print("Unreachable supervisor visible; all requests used fixture socket")
        try owned.close()
    }
}
