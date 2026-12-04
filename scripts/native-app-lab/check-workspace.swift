import AppKit
import ApplicationServices

private typealias JSON = [String: Any]

private func step<T>(_ name: String, _ body: () throws -> T) throws -> T {
    do { return try body() } catch { throw Failure("Workspace [\(name)]: \(error.localizedDescription)") }
}

private func ensure(_ message: String, _ match: () throws -> Bool) throws {
    let deadline = Date().addingTimeInterval(10)
    repeat {
        if try match() { return }
        Thread.sleep(forTimeInterval: 0.1)
    } while Date() < deadline
    throw Failure(message)
}

private func command(_ executable: String, _ arguments: [String]) throws -> Data {
    let p = Process(), pipe = Pipe()
    p.executableURL = URL(fileURLWithPath: executable)
    p.arguments = arguments
    p.standardOutput = pipe
    try p.run()
    let output = pipe.fileHandleForReading.readDataToEndOfFile()
    p.waitUntilExit()
    guard p.terminationStatus == 0 else { throw Failure("Command failed: " + executable) }
    return output
}

private struct Lab {
    let dir: URL
    let seed: String
    var folder: URL { dir.appending(path: "project/picker-project") }
    var manifest: URL { dir.appending(path: "state/vms/solo/vm.json") }
    func setup(_ mode: String) throws { _ = try command("/usr/bin/env", ["python3", seed, dir.path, mode]) }
    func verifySolo(_ phase: String) throws { _ = try command("/usr/bin/env", ["python3", seed, dir.path, "verify-solo", phase]) }
    func get(_ path: String) throws -> JSON {
        let args = ["-qfsS", "--noproxy", "*", "--max-time", "5", "--unix-socket", dir.appending(path: "state/api.sock").path]
        let bytes = try command("/usr/bin/curl", args + ["http://localhost/v1/" + path])
        return (try JSONSerialization.jsonObject(with: bytes)) as? JSON ?? [:]
    }
    func projects() throws -> [[String: String]] {
        guard let rows = try get("stacks")["stacks"] as? [[String: String]] else { throw Failure("Missing project registry") }
        return rows
    }
    func networkCount() throws -> Int {
        guard let networks = try get("nets")["networks"] as? [JSON] else { throw Failure("Missing network inventory") }
        return networks.count
    }
    func image(_ key: String) throws -> String { try String(contentsOf: dir.appending(path: key + ".path"), encoding: .utf8) }
}

private struct UI {
    let app: NSRunningApplication
    let root, win: AXUIElement

    func control(_ id: String) throws -> AXUIElement { try node(root, id: id) }
    func enabled(_ id: String) throws -> AXUIElement {
        try wait("enabled " + id) {
            find(root) { attribute($0, kAXIdentifierAttribute) as? String == id && attribute($0, kAXEnabledAttribute) as? Bool != false }
        }
    }
    func click(_ id: String) throws {
        let item = try enabled(id)
        if AXUIElementPerformAction(item, kAXPressAction as CFString) != .success {
            guard AXUIElementSetAttributeValue(item, kAXSelectedAttribute as CFString, kCFBooleanTrue) == .success else { throw Failure(id) }
        }
    }
    func labels(_ item: AXUIElement) -> [String] {
        [kAXValueAttribute, kAXTitleAttribute, kAXDescriptionAttribute, kAXHelpAttribute, kAXPlaceholderValueAttribute]
            .compactMap { attribute(item, $0) as? String }
    }
    func text(_ label: String, under parent: AXUIElement? = nil) throws -> AXUIElement {
        try wait(label) { find(parent ?? root) { labels($0).contains { $0.contains(label) } } }
    }
    // macOS may expose a sheet under its owner, or as the focused window itself.
    private var activeSurface: AXUIElement? {
        guard var surface = attribute(root, kAXFocusedWindowAttribute) as! AXUIElement? else { return nil }
        // The mount editor and unmount confirmation are sheets on the workspace window.
        while attribute(surface, kAXIdentifierAttribute) as? String != "OpenPanel",
              let child = (attribute(surface, "AXSheets") as? [AXUIElement])?.last ?? find(surface, matching: {
            $0 != surface && (attribute($0, kAXRoleAttribute) as? String == kAXSheetRole ||
                attribute($0, kAXIdentifierAttribute) as? String == "OpenPanel")
        }), child != surface { surface = child }
        return surface
    }

    // A native sheet belongs to the fixture. The system folder picker may use a remote AX surface.
    private var activeLabSurface: AXUIElement? {
        guard let surface = activeSurface, accessibilityPID(of: surface) == app.processIdentifier else { return nil }
        return surface
    }

    func sheet(containing id: String, above parent: AXUIElement) throws -> AXUIElement {
        do {
            return try wait("active sheet containing " + id) {
                guard let sheet = activeLabSurface else { return nil }
                // VM management is part of the workspace window.
                guard id == "vm.section.logs" ? sheet == win : sheet != win && sheet != parent,
                      find(sheet, matching: { attribute($0, kAXIdentifierAttribute) as? String == id }) != nil else { return nil }
                return sheet
            }
        } catch {
            let surface = activeSurface
            let role = surface.flatMap { attribute($0, kAXRoleAttribute) as? String } ?? "none"
            let hasMarker = surface.flatMap { find($0) { attribute($0, kAXIdentifierAttribute) as? String == id } } != nil
            let frontmost = attribute(root, kAXFrontmostAttribute) as? Bool == true
            let keyboardInFixture = focusedApplicationPID() == app.processIdentifier
            throw Failure("\(error.localizedDescription) (frontmost=\(frontmost), keyboardInFixture=\(keyboardInFixture), role=\(role), parentFocused=\(surface == parent), markerOnSurface=\(hasMarker))")
        }
    }

    func openVMManagement(for id: String) throws -> AXUIElement {
        requestLabAppFocus(app, root: root)
        _ = try wait("focused fixture workspace showing VM " + id) {
            guard activeLabSurface == win else { return nil }
            return find(win) { labels($0).contains(id) }
        }
        return try press(activeControl("vm.manage", in: win)) {
            let management = try sheet(containing: "vm.section.logs", above: win)
            _ = try named(management, id)
            return management
        }
    }

    func activeControl(_ id: String, in surface: AXUIElement) throws -> AXUIElement {
        try wait("AXPress control \(id) in active window or sheet") {
            guard activeSurface == surface else { return nil }
            return find(surface) { item in
                guard attribute(item, kAXIdentifierAttribute) as? String == id,
                      attribute(item, kAXEnabledAttribute) as? Bool != false else { return false }
                var actions: CFArray?
                return AXUIElementCopyActionNames(item, &actions) == .success &&
                    (actions as? [String])?.contains(kAXPressAction) == true
            }
        }
    }

    func check(_ id: String, in sheet: AXUIElement) throws {
        let control = try activeControl(id, in: sheet)
        func value(_ control: AXUIElement) throws -> Int {
            let role = attribute(control, kAXRoleAttribute) as? String
            let state = attribute(control, kAXValueAttribute) as? Int
            guard role == kAXCheckBoxRole, let state, state == 0 || state == 1 else {
                throw Failure("Expected AXCheckBox with value 0 or 1 for \(id), got \(role ?? "?") / \(String(describing: state))")
            }
            return state
        }
        guard try value(control) == 0 else { return }
        try press(control) {
            try ensure(id + " did not become checked") { try value(activeControl(id, in: sheet)) == 1 }
        }
    }

    private func waitForWorkspace(after sheet: AXUIElement) throws {
        try ensure("sheet still open or workspace did not regain focus") {
            activeLabSurface == win && find(win, matching: { $0 == sheet }) == nil
        }
    }

    private func dismiss(_ button: AXUIElement, sheet: AXUIElement) throws {
        try press(button, dismissesSheet: true) { try waitForWorkspace(after: sheet) }
    }

    enum ForgetAnswer { case cancel, escape, accept }

    /// Forgetting is an item of the project row's ellipsis menu.
    func answerForget(id: String, folder: URL, with answer: ForgetAnswer) throws {
        let more = try activeControl("dashboard.more." + id, in: win)
        let forget = try menuItem(["dashboard.forget." + id, "Projekt vergessen …"], opening: more, in: root)
        let dialog = try press(forget) {
            try wait("active forget confirmation for " + folder.path) {
                guard let surface = activeLabSurface, surface != win,
                      find(surface, matching: { labels($0).contains("Projekt vergessen?") }) != nil,
                      find(surface, matching: { labels($0).contains { $0.contains(folder.path) } }) != nil else { return nil }
                return surface
            }
        }
        let accept = answer == .accept
        let button = try activeControl(accept ? "dashboard.confirm-forget.accept" : "dashboard.confirm-forget.cancel", in: dialog)
        guard attribute(button, kAXRoleAttribute) as? String == kAXButtonRole,
              attribute(button, kAXEnabledAttribute) as? Bool == true,
              labels(button).contains(accept ? "Vergessen" : "Abbrechen"),
              activeLabSurface == dialog else {
            throw Failure("Expected enabled forget action in focused project confirmation")
        }
        if answer == .escape {
            try key(53, in: dialog) // Escape, addressed only to the fixture application.
            try waitForWorkspace(after: dialog)
        } else {
            try dismiss(button, sheet: dialog)
        }
    }
    func key(_ code: CGKeyCode, flags: CGEventFlags = [], text: String? = nil,
             in surface: AXUIElement? = nil, systemPicker: Bool = false) throws {
        if systemPicker {
            guard NSWorkspace.shared.frontmostApplication?.processIdentifier == app.processIdentifier else { throw Failure("Native folder picker lost focus") }
        } else if activeLabSurface != (surface ?? win) {
            throw Failure("Expected the target window or sheet to have focus inside the fixture")
        }
        for down in [true, false] {
            let event = CGEvent(keyboardEventSource: nil, virtualKey: code, keyDown: down)
            event?.flags = flags
            if let text {
                let utf16 = Array(text.utf16)
                event?.keyboardSetUnicodeString(stringLength: utf16.count, unicodeString: utf16)
            }
            if systemPicker { event?.post(tap: .cghidEventTap) } else { event?.postToPid(app.processIdentifier) }
        }
    }
    func change(_ label: String, to value: String, in surface: AXUIElement) throws {
        let item = try wait("editor field " + label) {
            guard activeLabSurface == surface else { return nil }
            return find(surface) { field in
                guard attribute(field, kAXRoleAttribute) as? String == kAXTextFieldRole else { return false }
                if attribute(field, kAXIdentifierAttribute) as? String == label || labels(field).contains(label) { return true }
                guard let title = attribute(field, kAXTitleUIElementAttribute) else { return false }
                return labels(title as! AXUIElement).contains(label)
            }
        }
        func focusedField() -> AXUIElement? {
            guard let focus = attribute(root, kAXFocusedUIElementAttribute),
                  CFGetTypeID(focus) == AXUIElementGetTypeID() else { return nil }
            return (focus as! AXUIElement)
        }
        let result = AXUIElementSetAttributeValue(item, kAXFocusedAttribute as CFString, kCFBooleanTrue)
        try ensure("Could not focus editor field \(label), AX=\(result.rawValue)") {
            activeLabSurface == surface && focusedField() == item
        }
        try key(0, flags: .maskCommand, in: surface)
        // The sealed image path is longer than a single keyboard event's text payload.
        var remaining = value[...]
        while !remaining.isEmpty {
            let part = remaining.prefix(8)
            try key(0, text: String(part), in: surface)
            remaining = remaining[part.endIndex...]
        }
        try ensure("Could not edit " + label) { attribute(item, kAXValueAttribute) as? String == value }
    }
    /// Opens the folder picker from the global "+" menu in the title bar.
    func openFolder(_ url: URL?) throws {
        let add = try toolbarControl(win, "Hinzufügen")
        let item = try menuItem(["Projektordner öffnen …"], opening: add, in: root)
        let panel = try press(item) {
            try wait("active NSOpenPanel") {
                guard let surface = activeSurface, surface != win,
                      find(surface, matching: { attribute($0, kAXIdentifierAttribute) as? String == "OKButton" }) != nil else { return nil }
                return surface
            }
        }
        guard let url else {
            try dismiss(activeControl("CancelButton", in: panel), sheet: panel)
            return
        }
        _ = try wait("ready picker") { find(panel) { attribute($0, kAXSubroleAttribute) as? String == kAXSearchFieldSubrole } }
        Thread.sleep(forTimeInterval: 0.3)
        try key(5, flags: [.maskCommand, .maskShift], systemPicker: true)
        let field = try node(panel, id: "PathTextField")
        guard AXUIElementSetAttributeValue(field, kAXValueAttribute as CFString, (url.path + " ") as CFString) == .success else { throw Failure("Cannot enter directory") }
        var end = CFRange(location: url.path.utf16.count + 1, length: 0)
        if let range = AXValueCreate(.cfRange, &end) { AXUIElementSetAttributeValue(field, kAXSelectedTextRangeAttribute as CFString, range) }
        try key(51, systemPicker: true)
        try ensure("Go to Folder did not receive the fixture path") { attribute(field, kAXValueAttribute) as? String == url.path }
        let go = try node(panel, id: "GoToWindow")
        _ = try wait("directory completion") { find(go) { attribute($0, kAXRoleAttribute) as? String == kAXStaticTextRole && labels($0).contains { $0.contains(url.lastPathComponent) } } }
        try key(36, systemPicker: true)
        try ensure("Go to Folder still open") { find(panel, matching: { $0 == go }) == nil }
        try dismiss(activeControl("OKButton", in: panel), sheet: panel)
    }
    func dashboardIDs() -> [String] {
        var result: [String] = []
        _ = find(win) { item in
            if let id = attribute(item, kAXIdentifierAttribute) as? String, id.hasPrefix("dashboard.open.") {
                result.append(String(id.dropFirst("dashboard.open.".count)))
            }
            return false
        }
        return result
    }
    /// The window title names the page; the operations page heads with the project.
    func showsOperations(of project: String) -> Bool {
        attribute(win, kAXTitleAttribute) as? String == "Betrieb" &&
            find(win) { attribute($0, kAXRoleAttribute) as? String == kAXStaticTextRole && labels($0).contains(project) } != nil
    }

    func metric(_ key: String, _ value: String) throws {
        _ = try wait("dashboard." + key + " = " + value) {
            find(win) { attribute($0, kAXIdentifierAttribute) as? String == "dashboard." + key
                && attribute($0, kAXValueAttribute) as? String == value }
        }
    }

    func checkInspect(id: String, expected: JSON) throws {
        guard (expected["vm"] as? JSON)?["id"] as? String == id else { throw Failure("REST inspect ID: " + id) }
        _ = try wait("Inspect JSON for " + id) {
            find(root) { item in
                labels(item).contains { value in
                    guard value.hasPrefix("{"), let data = value.data(using: .utf8),
                          let shown = try? JSONSerialization.jsonObject(with: data) as? NSDictionary else { return false }
                    return ["vm", "networks", "logs", "agent", "warnings"].allSatisfy {
                        expected[$0] != nil && (shown[$0] as? NSObject) == (expected[$0] as? NSObject)
                    }
                }
            }
        }
    }
}

private func dashboard(_ ui: UI, _ lab: Lab) throws {
    let yaml = lab.folder.appending(path: "hypernetwork.config.yaml")
    let original = try Data(contentsOf: yaml)
    try ui.metric("projects", "0")
    try ui.metric("vms", "0 · 0 aktiv")
    try ui.metric("networks", String(lab.networkCount()))
    try ui.metric("images", "0")
    _ = try ui.text("Noch keine Projekte")
    try step("cancel folder picker") {
        try ui.openFolder(nil)
        try ui.metric("projects", "0")
        guard try lab.projects().isEmpty, try Data(contentsOf: yaml) == original else { throw Failure("Cancel changed registry or YAML") }
    }
    let id = try step("open picker-project") {
        try ui.openFolder(lab.folder)
        _ = try node(ui.win, id: "workspace.project-vms")
        let rows = try lab.projects()
        guard rows.count == 1, rows[0]["path"] == lab.folder.path, let id = rows[0]["id"] else { throw Failure("Folder not registered") }
        return id
    }
    let recentID = "recent.open." + lab.folder.path
    guard let domain = ui.app.bundleIdentifier else { throw Failure("Missing fixture preferences domain") }
    func storedRecentProjects() -> [NSDictionary]? {
        CFPreferencesAppSynchronize(domain as CFString)
        let store = CFPreferencesCopyAppValue("vzctl.ui.projects.v1" as CFString, domain as CFString) as? NSDictionary
        return store?["projects"] as? [NSDictionary]
    }
    func checkRecentProject() throws {
        try press(ui.activeControl("nav.recent", in: ui.win)) { _ = try node(ui.win, id: recentID) }
        try press(ui.activeControl("workspace.dashboard", in: ui.win)) { try ui.metric("projects", "1") }
    }
    try step("registered project in recent list") { try checkRecentProject() }
    try ensure("Opened folder missing from stored recent projects") {
        storedRecentProjects()?.first?["path"] as? String == lab.folder.path
    }
    guard let recent = storedRecentProjects(), recent.count == 1 else { throw Failure("Expected one recent project") }
    let registered = try lab.projects()
    for answer in [UI.ForgetAnswer.cancel, .escape] {
        try step("cancel forgetting picker-project (\(answer))") {
            try ui.answerForget(id: id, folder: lab.folder, with: answer)
            try ui.metric("projects", "1")
            try checkRecentProject()
            guard try lab.projects() == registered, storedRecentProjects() == recent,
                  try Data(contentsOf: yaml) == original else { throw Failure("Cancel changed registry, MRU or YAML") }
        }
    }
    try step("confirm forgetting picker-project") {
        try ui.answerForget(id: id, folder: lab.folder, with: .accept)
        try ui.metric("projects", "0")
        try press(ui.activeControl("nav.recent", in: ui.win)) {
            _ = try ui.text("Keine zuletzt geöffneten Projekte", under: ui.win)
        }
        try ensure("Confirmed project still in stored recent projects") { storedRecentProjects()?.isEmpty == true }
        guard find(ui.win, matching: { attribute($0, kAXIdentifierAttribute) as? String == recentID }) == nil,
              try lab.projects().isEmpty, try Data(contentsOf: yaml) == original else { throw Failure("Forget left registry/MRU entry or changed YAML") }
    }
    print("Registry: cancel button and Escape preserve registration and MRU; confirmed forget removes both; YAML byte-identical throughout")
    try lab.setup("populate")
    try press(ui.activeControl("workspace.dashboard", in: ui.win))
    try ui.key(15, flags: .maskCommand)
    try ui.metric("projects", "6")
    try ui.metric("vms", "2 · 1 aktiv")
    let networks = try lab.networkCount()
    guard networks >= 3 else { throw Failure("Missing populated fixture networks") }
    try ui.metric("networks", String(networks))
    try ui.metric("images", "2")
    let latest = (2...6).reversed().map { "project-\($0)" }
    try ensure("Dashboard recent order: " + ui.dashboardIDs().joined(separator: ",")) { ui.dashboardIDs() == latest }
    try press(ui.activeControl("dashboard.projects", in: ui.win)) {
        try ensure("All projects did not show six") { Set(ui.dashboardIDs()) == Set((1...6).map { "project-\($0)" }) }
    }
    try press(ui.activeControl("dashboard.back", in: ui.win)) {
        try ensure("Dashboard did not restore the five recent projects") { ui.dashboardIDs() == latest }
    }
    try step("open project-6 from dashboard") {
        try press(ui.activeControl("dashboard.open.project-6", in: ui.win)) {
            _ = try node(ui.win, id: "workspace.project-vms")
            try ensure("expected the operations page of project-6") { ui.showsOperations(of: "project-6") }
        }
    }
    print("Dashboard: empty and populated network counts match REST; 6 projects, 2 VMs (1 active), \(networks) networks, 2 images; latest 6/5/4/3/2; six in all; recent opens")
}

private func compareVMRoutes(_ ui: UI, _ lab: Lab) throws {
    let vmID = "project-1/solo"
    let expected = try lab.get("vms/project-1%2Fsolo")

    for inProject in [true, false] {
        if inProject {
            try ui.click("workspace.project.project-1")
            try ensure("project-1 was not selected") { ui.showsOperations(of: "project-1") }
            try ui.click("workspace.project-vms")
        } else {
            try ui.click("workspace.show-vms")
        }
        // The declared-only router belongs to the project list; standby is global.
        let included = inProject ? "project-1/router" : "standby"
        let excluded = inProject ? "standby" : "project-1/router"
        func checkList() throws {
            _ = try ui.control("workspace.vm." + included)
            _ = try ui.control("workspace.vm." + vmID)
            guard find(ui.win, matching: { attribute($0, kAXIdentifierAttribute) as? String == "workspace.vm." + excluded }) == nil
            else { throw Failure("VM from another list is visible: " + excluded) }
        }
        try checkList()
        try ui.click("workspace.vm." + vmID)
        _ = try ui.control("vm.manage")
        _ = try named(ui.win, vmID)
        for label in ["Läuft", "3 vCPU", "768 MiB", "10.230.3.23"] { _ = try ui.text(label) }
        try ui.click("vm.manage")
        // SwiftUI number formatting follows the runner locale (decimal point/comma).
        for value in ["CPU 12.5 %", "RAM 137 / 768 MiB", "IOPS ↓ 3.5 ↑ 4.5"] {
            _ = try wait(value) {
                find(ui.root) { item in
                    ui.labels(item).contains { $0.replacingOccurrences(of: ",", with: ".").contains(value) }
                }
            }
        }
        try ui.click("vm.section.inspect")
        try ui.checkInspect(id: vmID, expected: expected)
        try ui.click("vm.section.logs")
        try ui.click("workspace.back")
        try checkList()
        print("VM route \(inProject ? "project" : "global"): \(vmID), running, 3 vCPU/768 MiB, 10.230.3.23; 12.5% CPU, 137/768 MiB, 3.5/4.5 IOPS; Inspect matches REST; back to list with \(included)")
    }
}

private func createSolo(_ ui: UI, _ lab: Lab) throws {
    try press(ui.activeControl("workspace.show-vms", in: ui.win)) { _ = try ui.activeControl("vm.create", in: ui.win) }
    _ = try ui.activeControl("workspace.vm.project-1/solo", in: ui.win)
    let editor = try press(ui.activeControl("vm.create", in: ui.win)) {
        try ui.sheet(containing: "vm.editor.name", above: ui.win)
    }
    try ui.change("vm.editor.name", to: "solo", in: editor)
    try ui.change("vm.editor.image", to: lab.image("one"), in: editor)
    try ui.change("vm.editor.disk", to: "1", in: editor)
    try press(ui.activeControl("vm.editor.save", in: editor), dismissesSheet: true) {
        _ = try ui.activeControl("vm.manage", in: ui.win)
    }
    try lab.verifySolo("created")
    let initial = try Data(contentsOf: lab.manifest)
    let created = try JSONSerialization.jsonObject(with: initial) as? JSON
    guard let base = created?["base"] as? JSON, base["path"] as? String == (try lab.image("one")),
          let disks = created?["disks"] as? JSON, (disks["root"] as? JSON)?["clone"] as? String == "linked",
          FileManager.default.fileExists(atPath: lab.manifest.deletingLastPathComponent().appending(path: "cidata.iso").path)
    else { throw Failure("Expected an APFS linked clone with NoCloud seed") }
    _ = try ui.text("10.230.1.10")
    _ = try ui.text("10.230.2.10")
    print("Global create: real bundle, 2 NICs visible, project-1/solo still exists")
}

// From the open VM detail, return to the global list and reopen the same row.
private func reopenSolo(_ ui: UI, state: String) throws {
    try press(ui.enabled("vm.section.logs")) { _ = try ui.activeControl("workspace.back", in: ui.win) }
    let row = try press(ui.activeControl("workspace.back", in: ui.win)) {
        let row = try ui.activeControl("workspace.vm.solo", in: ui.win)
        _ = try ui.text(state, under: row)
        return row
    }
    try press(row) {
        _ = try named(ui.win, "solo")
        _ = try ui.text(state, under: ui.win)
        _ = try ui.activeControl("vm.manage", in: ui.win)
    }
}

private func startSolo(_ ui: UI, _ lab: Lab) throws {
    try press(ui.enabled("vm.start")) { _ = try ui.enabled("vm.stop") }
    try lab.verifySolo("running")
    try reopenSolo(ui, state: "Läuft")
    let panel = try ui.openVMManagement(for: "solo")
    _ = try ui.activeControl("vm.stop", in: panel)
}

private func stopSolo(_ ui: UI, _ lab: Lab) throws {
    let token = lab.manifest.deletingLastPathComponent().appending(path: "agent.token")
    let identity = try Data(contentsOf: token)
    let before = try Data(contentsOf: lab.manifest)
    for confirm in [false, true] {
        let message = "Die laufenden Dienste von solo werden unterbrochen."
        try press(ui.enabled("vm.stop")) { _ = try named(ui.root, message) }
        try lab.verifySolo("running")
        let answer = confirm ? "vm.confirm.accept" : "vm.confirm.cancel"
        try press(ui.enabled(answer)) {
            try ensure("Stop confirmation still visible") {
                find(ui.root, matching: { ui.labels($0).contains(message) }) == nil
            }
            _ = try ui.enabled(confirm ? "vm.start" : "vm.stop")
        }
        try lab.verifySolo(confirm ? "stopped" : "running")
    }
    try reopenSolo(ui, state: "Gestoppt")
    try lab.verifySolo("stopped")
    guard try Data(contentsOf: token) == identity, try Data(contentsOf: lab.manifest) == before else {
        throw Failure("Stop/reopen changed the standalone VM")
    }
    print("AX solo: Start → running; cancel Stop → same live PID; confirm Stop → SIGTERM, stopped. List and reopened detail agree; identity retained.")
}

private func checkSoloMount(_ ui: UI, _ lab: Lab, in management: AXUIElement) throws {
    let share = lab.dir.appending(path: "project").path
    try press(ui.activeControl("vm.section.inspect", in: management))
    try ui.checkInspect(id: "solo", expected: lab.get("vms/solo"))
    try press(ui.activeControl("vm.section.mounts", in: management)) { _ = try ui.activeControl("vm.mount", in: management) }
    let editor = try press(ui.activeControl("vm.mount", in: management)) {
        try ui.sheet(containing: "vm.editor.target", above: management)
    }
    try ui.change("vm.editor.source", to: share, in: editor)
    try ui.change("vm.editor.tag", to: "src", in: editor)
    try ui.change("vm.editor.target", to: "/mnt/src", in: editor)
    try ui.check("vm.editor.read-only", in: editor)
    // Saving stays on the Mounts tab, which then shows the new card.
    try press(ui.activeControl("vm.editor.save", in: editor), dismissesSheet: true) {
        _ = try ui.activeControl("vm.unmount.src", in: management)
    }
    for cancel in [true, false] {
        let unmount = try ui.activeControl("vm.unmount.src", in: management)
        // The lab lies outside the home folder, so the card shows the full host path.
        _ = try ui.text("Mac · src", under: management)
        _ = try ui.text(share, under: management)
        _ = try named(management, "/mnt/src")
        _ = try named(management, "nur lesen")
        _ = try named(management, "Eingehängt")
        guard let mounts = try lab.get("vms/solo/mounts")["mounts"] as? [JSON], mounts.count == 1,
              let mount = mounts.first, mount["name"] as? String == "src", mount["source"] as? String == share,
              mount["target"] as? String == "/mnt/src", mount["read_only"] as? Bool == true
        else { throw Failure("Expected one read-only src mount at /mnt/src for solo") }
        let dialog = try press(unmount) { try ui.sheet(containing: "vm.confirm.cancel", above: management) }
        _ = try named(dialog, "/mnt/src von solo aushängen?")
        let answer = cancel ? "vm.confirm.cancel" : "vm.confirm.accept"
        try press(ui.activeControl(answer, in: dialog), dismissesSheet: true) {
            _ = try ui.activeControl("vm.mount", in: management)
        }
    }
    try ensure("Unmount kept the live mount") { (try lab.get("vms/solo/mounts")["mounts"] as? [JSON])?.isEmpty == true }
    _ = try named(management, "Noch keine geteilten Ordner")
    try press(ui.activeControl("vm.manage", in: management)) { _ = try ui.activeControl("vm.resources", in: management) }
    try lab.verifySolo("created")
    print("AX solo: src at /mnt/src is read-only in the mount card and REST. Cancel retained it. Confirm removed it and the overview reopened.")
}

private func changeSoloMemory(_ ui: UI, _ lab: Lab) throws {
    let management = try ui.sheet(containing: "vm.section.logs", above: ui.win)
    _ = try named(management, "solo")
    let editor = try press(ui.activeControl("vm.resources", in: management)) {
        try ui.sheet(containing: "vm.editor.memory", above: management)
    }
    try ui.change("vm.editor.memory", to: "1536", in: editor)
    try press(ui.activeControl("vm.editor.save", in: editor), dismissesSheet: true) {
        _ = try ui.activeControl("vm.resources", in: management)
        _ = try named(management, "Ressourcen gespeichert. Die Änderung wird beim nächsten VM-Start wirksam.")
    }
    let vm = try lab.get("vms/solo")["vm"] as? JSON
    let manifest = try JSONSerialization.jsonObject(with: Data(contentsOf: lab.manifest)) as? JSON
    let expected = ["cpus": 2, "memory_mib": 1536]
    guard vm?["id"] as? String == "solo", vm?["resources"] as? [String: Int] == expected,
          manifest?["resources"] as? [String: Int] == expected else {
        throw Failure("Expected 2 vCPU and 1536 MiB in both REST and the manifest for solo")
    }
    _ = try named(management, "2 vCPU · 1.536 MiB")
}

private func replaceSolo(_ ui: UI, _ lab: Lab, running: Bool) throws {
    let management = try ui.sheet(containing: "vm.section.logs", above: ui.win)
    let token = lab.manifest.deletingLastPathComponent().appending(path: "agent.token")
    let initialToken = try Data(contentsOf: token)
    let beforeReplace = try Data(contentsOf: lab.manifest)
    let editor = try press(ui.activeControl("vm.replace", in: management)) {
        try ui.sheet(containing: "vm.editor.image", above: management)
    }
    try ui.change("vm.editor.image", to: lab.image("two"), in: editor)
    try ui.change("vm.editor.disk", to: "1", in: editor)
    try ui.change("vm.editor.cpus", to: "3", in: editor)
    func confirmation() throws -> AXUIElement {
        try press(ui.activeControl("vm.editor.save", in: editor)) {
            let sheet = try ui.sheet(containing: "vm.confirm.cancel", above: editor)
            _ = try named(sheet, "VM ersetzen?")
            return sheet
        }
    }
    let dialog = try confirmation()
    try press(ui.activeControl("vm.confirm.cancel", in: dialog), dismissesSheet: true) {
        _ = try ui.activeControl("vm.editor.save", in: editor)
    }
    try lab.verifySolo(running ? "running" : "stopped")
    guard try Data(contentsOf: lab.manifest) == beforeReplace, try Data(contentsOf: token) == initialToken
    else { throw Failure("Cancelled replacement changed bundle") }
    try press(ui.activeControl("vm.confirm.accept", in: confirmation()), dismissesSheet: true) {
        _ = try ui.activeControl("vm.section.logs", in: management)
    }
    try ensure("Replacement kept previous identity") { (try? Data(contentsOf: token)).map { $0 != initialToken } == true }
    try lab.verifySolo("stopped")
    try reopenSolo(ui, state: "Gestoppt")
    _ = try ui.text("3 vCPU", under: ui.win)
    let replacement = try Data(contentsOf: lab.manifest)
    let replaced = try JSONSerialization.jsonObject(with: replacement) as? JSON
    guard let base = replaced?["base"] as? JSON, base["path"] as? String == (try lab.image("two"))
    else { throw Failure("Replacement did not use the requested image") }
    print("AX solo replacement from \(running ? "running" : "stopped"): cancel retained the bundle and state; confirmed replacement reopened with a new identity, image two and 3 vCPU.")
}

private func deleteSolo(_ ui: UI, _ lab: Lab) throws {
    let before = try Data(contentsOf: lab.manifest)
    try ui.click("vm.manage")
    let message = "solo und die zugehörigen VM-Daten werden gelöscht."
    try press(ui.enabled("vm.delete")) { _ = try named(ui.root, message) }
    try press(ui.enabled("vm.confirm.cancel")) {
        try ensure("Delete confirmation still visible") { find(ui.root, matching: { ui.labels($0).contains(message) }) == nil }
    }
    guard try Data(contentsOf: lab.manifest) == before else { throw Failure("Cancelled delete changed bundle") }
    try lab.verifySolo("stopped")
    try press(ui.enabled("vm.delete")) { _ = try named(ui.root, message) }
    try press(ui.enabled("vm.confirm.accept")) {
        try ensure("Standalone bundle survives confirmed delete") { !FileManager.default.fileExists(atPath: lab.manifest.deletingLastPathComponent().path) }
    }
    _ = try ui.activeControl("workspace.vm.project-1/solo", in: ui.win)
    try press(ui.activeControl("workspace.dashboard", in: ui.win)) { _ = try ui.activeControl("dashboard.vms", in: ui.win) }
    try press(ui.activeControl("workspace.show-vms", in: ui.win)) {
        for (id, state) in [("project-1/solo", "Läuft"), ("standby", "Gestoppt")] {
            _ = try ui.text(state, under: ui.activeControl("workspace.vm." + id, in: ui.win))
        }
    }
    guard find(ui.win, matching: { attribute($0, kAXIdentifierAttribute) as? String == "workspace.vm.solo" }) == nil else {
        throw Failure("Deleted solo still listed")
    }
    try lab.verifySolo("deleted")
    print("AX solo: cancel Delete retained the bundle; confirm Delete removed only solo. Reopened inventory retains running project-1/solo and stopped standby.")
}

private func management(_ ui: UI, _ lab: Lab, lifecycleOnly: Bool) throws {
    try createSolo(ui, lab)
    let panel = try ui.openVMManagement(for: "solo")
    if !lifecycleOnly { try checkSoloMount(ui, lab, in: panel) }
    try startSolo(ui, lab)
    if !lifecycleOnly { try step("save memory for running solo") { try changeSoloMemory(ui, lab) } }
    try stopSolo(ui, lab)
    if !lifecycleOnly {
        try step("read memory after reopening stopped solo") {
            _ = try named(ui.win, "1.536 MiB")
        }
        try step("replace stopped solo") {
            _ = try ui.openVMManagement(for: "solo")
            try replaceSolo(ui, lab, running: false)
        }
    }
    try deleteSolo(ui, lab)
}

private enum WorkspaceSuite: String {
    case all, dashboard
    case vmManagement = "vm-management"
    case standaloneVM = "standalone-vm"
    case runningReplacement = "running-replacement"
}

@main private struct CheckWorkspace {
    @MainActor static func main() async {
        do { try await run() }
        catch { FileHandle.standardError.write(Data((error.localizedDescription + "\n").utf8)); exit(1) }
    }
    @MainActor static func run() async throws {
        guard CommandLine.arguments.count == 5, let suite = WorkspaceSuite(rawValue: CommandLine.arguments[4]),
              AXIsProcessTrusted() else { throw Failure("Expected fixture app, marked lab, helper, suite and Accessibility access") }
        let runsDashboard = suite == .all || suite == .dashboard
        let url = URL(fileURLWithPath: CommandLine.arguments[1])
        let lab = Lab(dir: URL(fileURLWithPath: CommandLine.arguments[2]).resolvingSymlinksInPath(), seed: CommandLine.arguments[3])
        guard let id = Bundle(url: url)?.bundleIdentifier, id.hasPrefix("dev.vzctl.fixture.workspace."),
              (try String(contentsOf: lab.dir.appending(path: ".vzctl-native-app-lab"), encoding: .utf8)).trimmingCharacters(in: .whitespacesAndNewlines) == CommandLine.arguments[2] else { throw Failure("Expected private fixture") }
        // The dashboard scenario starts empty and populates the registry after the picker checks.
        if !runsDashboard { try lab.setup("populate") }
        UserDefaults.standard.setPersistentDomain(["vzctl.ui.settings.v1": ["locale": "deDE"], "NSNavLastRootDirectory": lab.dir.appending(path: "project").path], forName: id)
        defer { UserDefaults.standard.removePersistentDomain(forName: id) }
        let cfg = NSWorkspace.OpenConfiguration()
        cfg.activates = true
        cfg.createsNewApplicationInstance = true
        cfg.arguments = ["-ApplePersistenceIgnoreState", "YES", "-NSQuitAlwaysKeepsWindows", "NO"]
        if !runsDashboard {
            cfg.arguments += ["-AppleLanguages", "(de)", "-AppleLocale", "de_DE", "-vzctl.ui.settings.v1", "{ locale = deDE; }"]
        }
        cfg.environment = ["VZCTL_STATE_DIR": lab.dir.appending(path: "state").path,
                           "VZCTL_API_LISTEN": "unix:" + lab.dir.appending(path: "state/api.sock").path]
        let (app, owned) = try await OwnedLabApp.open(url, configuration: cfg)
        defer { owned.closeAfterError() }
        let root = AXUIElementCreateApplication(app.processIdentifier)
        let win = try wait("focused workspace window with workspace.dashboard") {
            guard let focused = focusedLabWindow(root, pid: app.processIdentifier),
                  find(focused, matching: { attribute($0, kAXIdentifierAttribute) as? String == "workspace.dashboard" }) != nil
            else { return nil }
            return focused
        }
        var size = CGSize(width: 1050, height: 760)
        if let value = AXValueCreate(.cgSize, &size) { AXUIElementSetAttributeValue(win, kAXSizeAttribute as CFString, value) }
        let ui = UI(app: app, root: root, win: win)
        do {
            if runsDashboard { try dashboard(ui, lab) }
            if suite == .all || suite == .vmManagement {
                try step("compare project and global VM details") { try compareVMRoutes(ui, lab) }
            }
            if suite == .runningReplacement {
                try step("replace running solo") {
                    try createSolo(ui, lab)
                    _ = try ui.openVMManagement(for: "solo")
                    try startSolo(ui, lab)
                    try replaceSolo(ui, lab, running: true)
                }
            } else if suite != .dashboard {
                try step("manage standalone VM") { try management(ui, lab, lifecycleOnly: suite == .standaloneVM) }
            }
        } catch {
            var entries = [String]()
            // A system picker may contain personal filenames. Only report app-owned controls.
            _ = find(root) { item in
                var owner: pid_t = -1
                AXUIElementGetPid(item, &owner)
                guard owner == app.processIdentifier else { return false }
                guard let role = attribute(item, kAXRoleAttribute) as? String, [kAXSheetRole, kAXButtonRole, kAXTextFieldRole, kAXStaticTextRole, kAXRadioButtonRole].contains(role) else { return false }
                let description = ui.labels(item).joined(separator: " / ")
                if !description.isEmpty { entries.append(String(description.prefix(150))) }
                return false
            }
            FileHandle.standardError.write(Data(("Fixture controls: " + entries.suffix(70).joined(separator: " | ") + "\n").utf8))
            throw error
        }
        try owned.close()
    }
}
