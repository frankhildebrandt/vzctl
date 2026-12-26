// Built by measure-native.sh. Intended for a logged-in macOS session.
import AppKit
import ApplicationServices
import Darwin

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

func find(in root: AXUIElement, skippingChildrenOf identifier: String? = nil,
          where predicate: (AXUIElement) -> Bool) -> AXUIElement? {
    var pending = [root]
    var seen = Set<AXUIElement>()
    while let next = pending.popLast() {
        guard seen.insert(next).inserted else { continue }
        if predicate(next) { return next }
        if let identifier, read(next, kAXIdentifierAttribute) as? String == identifier { continue }
        if let children = read(next, kAXChildrenAttribute) as? [AXUIElement] {
            pending.append(contentsOf: children.reversed())
        }
    }
    return nil
}

func waitFor(_ description: String, seconds: Double = 25, _ match: () -> AXUIElement?) throws -> AXUIElement {
    let deadline = ProcessInfo.processInfo.systemUptime + seconds
    repeat {
        if let node = autoreleasepool(invoking: match) { return node }
        Thread.sleep(forTimeInterval: 0.05)
    } while ProcessInfo.processInfo.systemUptime < deadline
    throw Failure("UI timeout: \(description)")
}

struct Sample {
    let footprint: UInt64
    let cpu: UInt64
}

func usage(_ pid: pid_t) throws -> Sample {
    var info = rusage_info_v0()
    let status = withUnsafeMutablePointer(to: &info) {
        $0.withMemoryRebound(to: rusage_info_t?.self, capacity: 1) {
            proc_pid_rusage(pid, RUSAGE_INFO_V0, $0)
        }
    }
    guard status == 0 else { throw Failure("proc_pid_rusage(\(pid)): \(errno)") }
    return Sample(footprint: info.ri_phys_footprint, cpu: info.ri_user_time + info.ri_system_time)
}

typealias ResponsiblePID = @convention(c) (pid_t) -> pid_t

func appGroup(_ appPID: pid_t) throws -> Set<pid_t> {
    guard let handle = dlopen(nil, RTLD_LAZY),
          let symbol = dlsym(handle, "responsibility_get_pid_responsible_for_pid") else {
        throw Failure("macOS does not expose responsible PID lookup")
    }
    defer { dlclose(handle) }
    let responsible = unsafeBitCast(symbol, to: ResponsiblePID.self)
    let count = proc_listallpids(nil, 0)
    var pids = [pid_t](repeating: 0, count: Int(count) + 128)
    let found = pids.withUnsafeMutableBytes { proc_listallpids($0.baseAddress, Int32($0.count)) }
    guard found > 0 else { throw Failure("cannot enumerate processes") }
    var group: Set = [appPID]
    for pid in pids.prefix(Int(found)) where pid > 0 && pid != appPID && responsible(pid) == appPID {
        var path = [CChar](repeating: 0, count: Int(MAXPATHLEN))
        guard proc_pidpath(pid, &path, UInt32(path.count)) > 0 else { continue }
        let name = URL(fileURLWithPath: String(decoding: path.prefix { $0 != 0 }.map { UInt8(bitPattern: $0) }, as: UTF8.self)).lastPathComponent
        if name.hasPrefix("com.apple.WebKit.") {
            group.insert(pid)
        }
    }
    return group
}

func launch(_ url: URL, state: String, language: String?) async throws -> (NSRunningApplication, OwnedLabApp) {
    let configuration = NSWorkspace.OpenConfiguration()
    configuration.createsNewApplicationInstance = true
    configuration.activates = true
    configuration.arguments = ["-ApplePersistenceIgnoreState", "YES", "-NSQuitAlwaysKeepsWindows", "NO"]
    if let language {
        configuration.arguments += ["-AppleLanguages", "(\(language))", "-AppleLocale", language == "de" ? "de_DE" : "en_US"]
        // NativePreferences reads this dictionary before consulting the system language.
        // The argument domain applies only to this test process.
        configuration.arguments += ["-vzctl.ui.settings.v1", "{ locale = \(language == "de" ? "deDE" : "enUS"); }"]
    }
    configuration.environment = [
        "VZCTL_STATE_DIR": state,
        "VZCTL_API_LISTEN": "unix:\(state)/api.sock",
    ]
    return try await OwnedLabApp.open(url, configuration: configuration)
}

func command(_ executable: URL, _ args: [String]) throws -> Data {
    let process = Process()
    process.executableURL = executable
    process.arguments = args
    let output = Pipe()
    process.standardOutput = output
    try process.run()
    let bytes = output.fileHandleForReading.readDataToEndOfFile()
    process.waitUntilExit()
    guard process.terminationStatus == 0 else { throw Failure("failed: " + executable.lastPathComponent) }
    return bytes
}

func latestServerIndex(lab: URL) throws -> Int {
    struct Snapshot: Decodable {
        struct Row: Decodable { let index: Int }
        let lines: [Row]
    }
    let bytes = try command(URL(fileURLWithPath: "/usr/bin/curl"), [
        "-q", "--noproxy", "*", "--unix-socket", lab.appendingPathComponent("state/api.sock").path,
        "--max-time", "3", "-fsS", "http://localhost/v1/vms/edge-dmz%2Fhost/guest-services/native-app-lab/api/logs",
    ])
    guard let index = try JSONDecoder().decode(Snapshot.self, from: bytes).lines.last?.index else {
        throw Failure("empty log snapshot")
    }
    return index
}

typealias RenderedLogRow = (index: Int, element: AXUIElement, frame: CGRect)

func logFrame(_ node: AXUIElement) -> CGRect? {
    var origin = CGPoint.zero
    var size = CGSize.zero
    guard let point = read(node, kAXPositionAttribute), CFGetTypeID(point) == AXValueGetTypeID(),
          let dimensions = read(node, kAXSizeAttribute), CFGetTypeID(dimensions) == AXValueGetTypeID(),
          AXValueGetValue(point as! AXValue, .cgPoint, &origin),
          AXValueGetValue(dimensions as! AXValue, .cgSize, &size), size.width > 0, size.height > 0 else { return nil }
    return CGRect(origin: origin, size: size)
}

func logIndex(of node: AXUIElement, prefix: String) -> Int? {
    let labels = [kAXDescriptionAttribute, kAXTitleAttribute, kAXValueAttribute]
    for label in labels {
        if let text = read(node, label) as? String, text.hasPrefix(prefix),
           let index = Int(text.dropFirst(prefix.count)) { return index }
    }
    return nil
}

// AX reads the scrolling LazyVStack across process boundaries. A stream event can
// rebuild its visible children mid-traversal. Only a complete, unique sample counts.
func waitForLogViewport(phase: String, seconds: Double = 20,
                        sample: () -> [RenderedLogRow],
                        diagnostic: () -> String = { "" }) throws -> [RenderedLogRow] {
    let deadline = ProcessInfo.processInfo.systemUptime + seconds
    var indices: [Int] = []
    repeat {
        let rows = autoreleasepool(invoking: sample)
        indices = rows.map(\.index)
        if indices.count >= 2, Set(indices).count == indices.count {
            return rows
        }
        if ProcessInfo.processInfo.systemUptime >= deadline { break }
        Thread.sleep(forTimeInterval: 0.05)
    } while true
    throw Failure("\(phase): expected at least two unique visible log buttons; last indices: \(indices); \(diagnostic())")
}

struct WindowUI {
    let root: AXUIElement

    func hasLabel(_ node: AXUIElement, _ label: String) -> Bool {
        [kAXValueAttribute, kAXTitleAttribute, kAXDescriptionAttribute].contains { read(node, $0) as? String == label }
    }

    func confirmationSheet(title: String, runLabel: String) throws -> WindowUI {
        let panel = try waitFor(title) {
            guard let window = read(root, kAXFocusedWindowAttribute) as! AXUIElement? else { return nil }
            let sheet = (read(window, "AXSheets") as? [AXUIElement])?.last ?? window
            return find(in: sheet, where: { hasLabel($0, title) }) != nil ? sheet : nil
        }
        let sheet = WindowUI(root: panel)
        guard hasLabel(try sheet.control("stack.confirm.run"), runLabel) else { throw Failure("Wrong action for " + title) }
        return sheet
    }

    func expectStackPhase(_ phase: String) throws {
        let expected = "Stack · " + phase
        var observed = "stack.phase missing"
        do {
            _ = try waitFor(expected) {
                find(in: root) { node in
                    guard read(node, kAXIdentifierAttribute) as? String == "stack.phase" else { return false }
                    let labels = [kAXValueAttribute, kAXTitleAttribute, kAXDescriptionAttribute].compactMap { read(node, $0) as? String }
                    observed = labels.joined(separator: " / ")
                    return labels.contains(expected)
                }
            }
        } catch { throw Failure("Expected visible phase '\(expected)', observed '\(observed)'") }
    }

    func control(_ identifier: String, seconds: Double = 20) throws -> AXUIElement {
        try waitFor(identifier, seconds: seconds) {
            find(in: root) { read($0, kAXIdentifierAttribute) as? String == identifier }
        }
    }

    func press(_ identifier: String) throws {
        let node = try waitFor("enabled " + identifier) {
            find(in: root) {
                read($0, kAXIdentifierAttribute) as? String == identifier && read($0, kAXEnabledAttribute) as? Bool != false
            }
        }
        let pressed = AXUIElementPerformAction(node, kAXPressAction as CFString)
        if pressed != .success {
            guard AXUIElementSetAttributeValue(node, kAXSelectedAttribute as CFString, kCFBooleanTrue) == .success else {
                throw Failure("Cannot select " + identifier)
            }
        }
    }

    func chooseProject(_ project: String) throws {
        try press("workspace.project." + project)
        try press("workspace.project-vms")
        _ = try control("workspace.vm-list")
    }

    func openLogs(_ project: String, source: String) throws {
        try press("workspace.vm." + project + "/host")
        try chooseSource(source)
        _ = try control("workspace.log")
    }

    /// The source is a pop-up button; its menu items carry the source names.
    func chooseSource(_ source: String) throws {
        try choose(source, in: control("logs.source"))
    }

    /// Opens a pop-up or pull-down menu and presses the item titled `title`.
    /// Items exist in AX only while the menu is open, below its button.
    func choose(_ title: String, in menu: AXUIElement) throws {
        let opened = AXUIElementPerformAction(menu, kAXPressAction as CFString)
        guard opened == .success || opened == .cannotComplete else { throw Failure("Cannot open the menu for " + title) }
        let item = try waitFor("menu item " + title) {
            find(in: menu) { read($0, kAXRoleAttribute) as? String == "AXMenuItem" && read($0, kAXTitleAttribute) as? String == title }
        }
        guard AXUIElementPerformAction(item, kAXPressAction as CFString) == .success else { throw Failure("Cannot choose " + title) }
    }

    /// Presses an item of the global "+" menu in the title bar.
    func add(_ title: String) throws {
        let menu = try waitFor("title bar add menu") {
            find(in: root) { node in
                ["AXMenuButton", "AXPopUpButton"].contains(read(node, kAXRoleAttribute) as? String ?? "")
                    && hasLabel(node, "Hinzufügen") && read(node, kAXEnabledAttribute) as? Bool != false
            }
        }
        try choose(title, in: menu)
    }

    func visibleLogRows(prefix: String, phase: String) throws -> [RenderedLogRow] {
        try waitForLogViewport(phase: phase) {
            guard let logs = find(in: root, where: { read($0, kAXIdentifierAttribute) as? String == "workspace.log" })
            else { return [] }
            return sampleLogRows(in: logs, prefix: prefix)
        }
    }

    func sampleLogRows(in logs: AXUIElement, prefix: String) -> [RenderedLogRow] {
        guard let viewport = logFrame(logs) else { return [] }
        var pending = [logs]
        var visited = Set<AXUIElement>()
        var rows: [RenderedLogRow] = []
        while let node = pending.popLast() {
            guard visited.insert(node).inserted else { continue }
            if read(node, kAXRoleAttribute) as? String == kAXButtonRole {
                // VMLogView exposes each row as a button. Its child text can repeat the label.
                if let index = logIndex(of: node, prefix: prefix),
                   let bounds = logFrame(node), viewport.intersects(bounds) {
                    rows.append((index, node, bounds))
                }
                continue
            }
            // Some SwiftUI containers return an empty AXVisibleChildren even when
            // AXChildren has on-screen buttons. The frame check above clips both paths.
            let visible = read(node, kAXVisibleChildrenAttribute) as? [AXUIElement] ?? []
            let children = visible.isEmpty ? (read(node, kAXChildrenAttribute) as? [AXUIElement] ?? []) : visible
            pending.append(contentsOf: children.reversed())
        }
        return rows
    }

    func logNumber(after threshold: Int, prefix: String = "native-app-log ",
                   phase: String = "live log", seconds: Double = 20) throws -> Int {
        var newest: Int?
        do {
            _ = try waitFor(phase, seconds: seconds) {
                guard let logs = find(in: root, where: { read($0, kAXIdentifierAttribute) as? String == "workspace.log" }),
                      let viewport = logFrame(logs) else { return nil }
                // SwiftUI can replace the accessibility subtree between samples.
                // Start at the live end and bound each scan so the app can render.
                var pending = [logs]
                var seen = Set<AXUIElement>()
                while let node = pending.popLast(), seen.count < 64 {
                    guard seen.insert(node).inserted else { continue }
                    if read(node, kAXRoleAttribute) as? String == kAXButtonRole {
                        guard let index = logIndex(of: node, prefix: prefix),
                              let frame = logFrame(node), viewport.intersects(frame) else { continue }
                        newest = max(newest ?? index, index)
                        if index > threshold { return node }
                    } else {
                        let visible = read(node, kAXVisibleChildrenAttribute) as? [AXUIElement] ?? []
                        let children = visible.isEmpty ? (read(node, kAXChildrenAttribute) as? [AXUIElement] ?? []) : visible
                        pending.append(contentsOf: children)
                    }
                }
                return nil
            }
        } catch {
            throw Failure("\(phase): expected visible \(prefix)after \(threshold), newest observed: \(newest.map(String.init) ?? "none")")
        }
        guard let newest else { throw Failure("\(phase): matched a log button without an index") }
        return newest
    }
}

func window(in app: AXUIElement, excluding earlier: AXUIElement? = nil) throws -> WindowUI {
    let root = try waitFor("window") {
        let windows = read(app, kAXWindowsAttribute) as? [AXUIElement] ?? []
        return windows.first { earlier == nil || !CFEqual($0, earlier!) }
    }
    return WindowUI(root: root)
}

func activeStreams(_ name: String, lab: URL, expected: Int) throws {
    let path = lab.appendingPathComponent(name + ".streams")
    let deadline = ProcessInfo.processInfo.systemUptime + 5
    repeat {
        if let text = try? String(contentsOf: path, encoding: .utf8), Int(text) == expected { return }
        Thread.sleep(forTimeInterval: 0.05)
    } while ProcessInfo.processInfo.systemUptime < deadline
    throw Failure("Expected \(expected) active \(name) subscriptions")
}

func confirmStopped(_ lab: URL) throws {
    struct Inspection: Decodable {
        struct VM: Decodable { let state: String }
        let vm: VM
    }
    let raw = try command(URL(fileURLWithPath: "/usr/bin/curl"), [
        "-q", "--noproxy", "*", "--unix-socket", lab.appendingPathComponent("state/api.sock").path,
        "--max-time", "3", "-fsS", "http://localhost/v1/vms/edge-dmz%2Fweb",
    ])
    guard try JSONDecoder().decode(Inspection.self, from: raw).vm.state == "stopped" else {
        throw Failure("Expected the test VM edge-dmz/web to remain stopped")
    }
}

func recover(_ ui: WindowUI, lab: URL, tool: URL) throws {
    try ui.chooseProject("edge-dmz")
    try ui.openLogs("edge-dmz", source: "native-app-lab")
    _ = try ui.logNumber(after: latestServerIndex(lab: lab))
    let watermark = try latestServerIndex(lab: lab)
    try confirmStopped(lab)
    _ = try command(tool, ["stop", lab.path])
    _ = try ui.control("workspace.offline", seconds: 12)
    Thread.sleep(forTimeInterval: 4)
    _ = try command(tool, ["start", lab.path])
    let resumed = try ui.logNumber(after: watermark + 60)
    let advancing = try ui.logNumber(after: max(resumed + 30, try latestServerIndex(lab: lab)))
    try activeStreams("primary", lab: lab, expected: 1)
    _ = try ui.visibleLogRows(prefix: "native-app-log ", phase: "recovery")
    try confirmStopped(lab)
    print("recovery,offline=visible,stopped=stopped,streams=1,log=\(watermark)->\(resumed)->\(advancing)")
}

func checkWindows(_ app: AXUIElement, instance: NSRunningApplication, first: WindowUI, lab: URL) throws {
    try first.chooseProject("edge-dmz")
    try first.openLogs("edge-dmz", source: "native-app-lab")
    let firstIndex = try first.logNumber(after: latestServerIndex(lab: lab))
    for down in [true, false] {
        let event = CGEvent(keyboardEventSource: nil, virtualKey: 45, keyDown: down)
        event?.flags = [.maskCommand]
        event?.postToPid(instance.processIdentifier)
    }
    let second = try window(in: app, excluding: first.root)
    try second.chooseProject("edge-alt")
    try second.openLogs("edge-alt", source: "native-app-alt")
    let other = try second.logNumber(after: 0, prefix: "second-app-log ")
    _ = try first.logNumber(after: firstIndex + 40)
    _ = try second.logNumber(after: other + 40, prefix: "second-app-log ")
    try activeStreams("primary", lab: lab, expected: 1)
    try activeStreams("second", lab: lab, expected: 1)

    try second.chooseProject("edge-dmz")
    try activeStreams("second", lab: lab, expected: 0)
    try second.chooseProject("edge-alt")
    try second.openLogs("edge-alt", source: "native-app-alt")
    try activeStreams("second", lab: lab, expected: 1)
    _ = try second.logNumber(after: other + 40, prefix: "second-app-log ")
    _ = try second.visibleLogRows(prefix: "second-app-log ", phase: "second window")
    var closeButton: CFTypeRef?
    guard AXUIElementCopyAttributeValue(second.root, kAXCloseButtonAttribute as CFString, &closeButton) == .success,
          let closeButton,
          AXUIElementPerformAction(closeButton as! AXUIElement, kAXPressAction as CFString) == .success else {
        throw Failure("Could not close the second lab window")
    }
    try activeStreams("second", lab: lab, expected: 0)
    try activeStreams("primary", lab: lab, expected: 1)
    _ = try first.logNumber(after: latestServerIndex(lab: lab))
    print("windows,independent=2,after-switch=1/0,after-close=1/0,first-stream=live")
}

func checkJournalFixture(lab: URL) throws {
    let data = try command(URL(fileURLWithPath: "/usr/bin/curl"), [
        "-q", "--noproxy", "*", "--unix-socket", lab.appendingPathComponent("state/api.sock").path,
        "--max-time", "10", "-fsS", "http://localhost/v1/stacks/edge-dmz/status",
    ])
    let status = try JSONSerialization.jsonObject(with: data) as? [String: Any]
    let sections = status?["sections"] as? [String: [String: Any]]
    let stack = sections?["stack"]?["data"] as? [String: Any]
    let items = stack?["items"] as? [[String: Any]]
    let health = sections?["health"]?["data"] as? [String: Any]
    let summary = health?["summary"] as? [String: Any]
    guard stack?["project"] as? String == "edge-dmz", stack?["phase"] as? String == "down",
          items?.count == 1, items?.first?["id"] as? String == "edge-dmz/fixture",
          items?.first?["state"] as? String == "stopped", summary?["checks"] as? String == "skipped" else {
        throw Failure("Unexpected initial journal fixture: " + String(decoding: data, as: UTF8.self))
    }
    print("operations REST edge-dmz phase=down VM=fixture/stopped guest-checks=skipped")
}

/// Drive only the new instance launched with the marked M0 state.
func checkOperations(_ ui: WindowUI, lab: URL) throws {
    func visible(_ text: String) throws {
        _ = try waitFor(text) {
            find(in: ui.root) { node in
                [kAXValueAttribute, kAXTitleAttribute, kAXDescriptionAttribute].contains {
                    (read(node, $0) as? String)?.contains(text) == true
                }
            }
        }
    }
    func enabled(_ control: String) throws -> Bool {
        read(try ui.control(control), kAXEnabledAttribute) as? Bool == true
    }
    func pressEnabled(_ identifier: String) throws {
        _ = try waitFor(identifier + " enabled") {
            find(in: ui.root) { node in
                read(node, kAXIdentifierAttribute) as? String == identifier && read(node, kAXEnabledAttribute) as? Bool == true
            }
        }
        try ui.press(identifier)
    }
    func confirm(_ control: String) throws {
        try pressEnabled(control)
        try ui.press("stack.confirm.run")
    }
    func cancelStackAction(_ control: String, title: String, explanation: String, runLabel: String) throws {
        try pressEnabled(control)
        let sheet = try ui.confirmationSheet(title: title, runLabel: runLabel)
        _ = try waitFor(explanation) { find(in: sheet.root) { ui.hasLabel($0, explanation) } }
        if control == "stack.purge" {
            _ = try waitFor("loaded purge preview") {
                find(in: sheet.root) {
                    read($0, kAXIdentifierAttribute) as? String == "stack.confirm.run" && read($0, kAXEnabledAttribute) as? Bool == true
                }
            }
        }
        try sheet.press("stack.confirm.cancel")
        _ = try waitFor("dismiss " + title) {
            find(in: ui.root, where: { ui.hasLabel($0, title) }) == nil ? ui.root : nil
        }
        guard !FileManager.default.fileExists(atPath: lab.appendingPathComponent("unexpected-call").path),
              !FileManager.default.fileExists(atPath: lab.appendingPathComponent("calls").path) else {
            throw Failure("Cancel dispatched a worker for " + title)
        }
    }
    func jobLabel() throws -> String {
        let node = try ui.control("stack.job-id")
        guard let value = read(node, kAXValueAttribute) as? String,
              value.hasPrefix("Job-ID · "), UUID(uuidString: String(value.dropFirst("Job-ID · ".count))) != nil else {
            throw Failure("Expected visible supervisor job ID")
        }
        return value
    }
    let project = "workspace.project.edge-dmz"
    try ui.press(project)
    _ = try ui.control("stack.ingress.web.svc.edge-dmz.vz.test")
    _ = try ui.control("stack.ingress.web.localhost")
    try ui.expectStackPhase("Gestoppt")
    try visible("Gastprüfungen pausiert")
    try ui.press("stack.plan")
    try visible("1 Änderung")
    try ui.press("stack.diff")
    try visible("VM is stopped")
    try cancelStackAction("stack.down", title: "Down · edge-dmz",
                          explanation: "Die VMs des Stacks geordnet herunterfahren. Ihre Daten bleiben erhalten.", runLabel: "Down")
    try cancelStackAction("stack.purge", title: "Stack entfernen … · edge-dmz",
                          explanation: "down --purge stoppt die ausgewählten VMs sofort und löscht die markierten Festplatten samt Daten unwiderruflich.",
                          runLabel: "Endgültig entfernen")
    try confirm("stack.apply")
    try visible("Lab-Worker gestartet")
    let before = try jobLabel()
    let jobID = String(before.dropFirst("Job-ID · ".count))
    let snapshot = try command(URL(fileURLWithPath: "/usr/bin/curl"), [
        "-q", "--noproxy", "*", "--unix-socket", lab.appendingPathComponent("state/api.sock").path,
        "--max-time", "3", "-fsS", "http://localhost/v1/jobs/" + jobID,
    ])
    struct Job: Decodable {
        struct Progress: Decodable { let percent: Int }
        let jobId, status: String
        let progress: Progress
    }
    let job = try JSONDecoder().decode(Job.self, from: snapshot)
    guard job.jobId == jobID, job.status == "running", job.progress.percent == 25 else {
        throw Failure("Displayed job does not match running supervisor job at checkpoint")
    }
    try ui.press("workspace.dashboard")
    _ = try ui.control("dashboard.vms")
    try ui.press(project)
    guard try jobLabel() == before, try !enabled("stack.apply") else { throw Failure("Lost or duplicated active job") }
    try visible("Lab-Phase")
    try Data().write(to: lab.appendingPathComponent("release-worker"))
    try visible("Lab-Worker unterbrochen")
    try visible("Labordienst in fixture ist eingeschränkt")
    try visible("Lease belegt")
    guard try !enabled("stack.resume"), try !enabled("stack.abort") else { throw Failure("Lease did not block recovery") }
    // Expire only this fixture's lease, instead of waiting five minutes.
    _ = try command(URL(fileURLWithPath: "/usr/bin/sqlite3"), [
        lab.appendingPathComponent("state/state.sqlite").path,
        "UPDATE locks SET expires_at='2000-01-01T00:00:00Z' WHERE stack_id='edge-dmz:lab';",
    ])
    try visible("Lease abgelaufen")
    try confirm("stack.resume")
    try visible("desired config changed")
    try pressEnabled("stack.abort")
    try ui.press("stack.confirm.cancel")
    try confirm("stack.abort")
    try visible("Abgeschlossen")
    try visible("Kein offener Vorgang")
    try ui.press("workspace.dashboard")
    try ui.add("Projekt anlegen …")
    var pid: pid_t = 0
    guard AXUIElementGetPid(ui.root, &pid) == .success else { throw Failure("Missing application PID") }
    func key(_ code: CGKeyCode, text: String? = nil) {
        for down in [true, false] {
            let event = CGEvent(keyboardEventSource: nil, virtualKey: code, keyDown: down)
            if let text { event?.keyboardSetUnicodeString(stringLength: text.utf16.count, unicodeString: Array(text.utf16)) }
            event?.postToPid(pid)
        }
    }
    func enter(_ value: String, in identifier: String) throws {
        let field = try ui.control(identifier)
        guard AXUIElementSetAttributeValue(field, kAXFocusedAttribute as CFString, kCFBooleanTrue) == .success else {
            throw Failure("Could not focus " + identifier)
        }
        key(0, text: value)
        key(48)
    }
    try enter("native-created", in: "project.name")
    try enter(lab.appendingPathComponent("project").path, in: "project.parent")
    let config = lab.appendingPathComponent("project/native-created/hypernetwork.config.yaml")
    try visible(config.path)
    try pressEnabled("project.create")
    _ = try ui.control("stack.apply")
    try visible(config.deletingLastPathComponent().path)
    guard try String(contentsOf: config, encoding: .utf8).contains("project: \"native-created\"") else {
        throw Failure("Missing native project scaffold")
    }
    let calls = try String(contentsOf: lab.appendingPathComponent("calls"), encoding: .utf8)
    guard !FileManager.default.fileExists(atPath: lab.appendingPathComponent("unexpected-call").path),
          calls == "apply\nresume\nabort\n" else { throw Failure("Unexpected worker calls: " + calls) }
    print("operations,\(before),same-after-navigation=true,progress=25%,cancelled=down/purge,worker-calls=apply/resume/abort,lease=blocked/expired,journal=aborted,health=stopped/degraded,created=native-created")
}

// Drive the shipped views through Accessibility and verify their effects with
// the independent REST reader. The M0 supervisor can only write inside the lab.
func management(_ ui: WindowUI, lab: URL, unitsOnly: Bool = false) throws {
    func get(_ route: String) throws -> [String: Any] {
        let data = try command(URL(fileURLWithPath: "/usr/bin/curl"), [
            "-q", "--noproxy", "*", "--unix-socket", lab.appendingPathComponent("state/api.sock").path,
            "-fsS", "--max-time", "5", "http://localhost" + route
        ])
        guard let json = try JSONSerialization.jsonObject(with: data) as? [String: Any],
              json["status"] as? String != "fail" else { throw Failure("Failed lab read: " + route) }
        return json
    }
    func config(_ project: String) throws -> [String: [String: Any]] {
        try get("/v1/stacks/" + project + "/vm-config")["vms"] as? [String: [String: Any]] ?? [:]
    }
    func waitUntil(_ name: String, _ condition: () throws -> Bool) throws {
        let deadline = Date().addingTimeInterval(10)
        repeat {
            if try condition() { return }
            Thread.sleep(forTimeInterval: 0.1)
        } while Date() < deadline
        throw Failure("State timeout: " + name)
    }
    var appPID: pid_t = 0
    guard AXUIElementGetPid(ui.root, &appPID) == .success else { throw Failure("Missing application PID") }
    let app = AXUIElementCreateApplication(appPID)
    func modalRoot() -> AXUIElement {
        let focused = read(app, kAXFocusedWindowAttribute) as! AXUIElement?
        var root = focused ?? ui.root
        while let sheet = (read(root, "AXSheets") as? [AXUIElement])?.last { root = sheet }
        return root
    }
    func pressTitle(_ title: String) throws {
        let node: AXUIElement
        do {
            node = try waitFor(title, seconds: 8) {
                find(in: modalRoot()) { node in
                    (read(node, kAXTitleAttribute) as? String == title || read(node, kAXDescriptionAttribute) as? String == title)
                    && read(node, kAXEnabledAttribute) as? Bool != false
                    && ["AXButton", "AXRadioButton", "AXCheckBox"].contains(read(node, kAXRoleAttribute) as? String ?? "")
                }
            }
        } catch {
            var controls: [String] = []
            _ = find(in: app) { element in
                if let role = read(element, kAXRoleAttribute) as? String, ["AXButton","AXWindow","AXSheet","AXRadioButton"].contains(role) {
                    let name = (read(element, kAXTitleAttribute) as? String) ?? (read(element, kAXDescriptionAttribute) as? String) ?? "?"
                    controls.append(name)
                }
                return false
            }
            throw Failure("Missing " + title + " in lab window. Controls: " + controls.joined(separator: ", "))
        }
        guard AXUIElementPerformAction(node, kAXPressAction as CFString) == .success else { throw Failure(title) }
        Thread.sleep(forTimeInterval: 0.3)
    }
    // The title bar shares "Stoppen …"/"Neustarten …" between VM and unit actions.
    func pressID(_ id: String) throws {
        let node = try waitFor(id, seconds: 8) {
            find(in: modalRoot()) { read($0, kAXIdentifierAttribute) as? String == id && read($0, kAXEnabledAttribute) as? Bool != false }
        }
        guard AXUIElementPerformAction(node, kAXPressAction as CFString) == .success else { throw Failure(id) }
        Thread.sleep(forTimeInterval: 0.3)
    }
    func setField(_ key: String, _ value: String, element: AXUIElement? = nil) throws {
        let node = try element ?? ui.control(key)
        var pid: pid_t = 0
        guard AXUIElementGetPid(node, &pid) == .success,
              AXUIElementSetAttributeValue(node, kAXFocusedAttribute as CFString, kCFBooleanTrue) == .success
        else { throw Failure("Cannot focus " + key) }
        func sendKey(_ code: CGKeyCode, flags: CGEventFlags = [], text: String? = nil) {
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
        sendKey(0, flags: .maskCommand)
        if value.isEmpty { sendKey(51) } else { sendKey(0, text: value) }
        sendKey(48) // Commit the edit by moving focus to the next control.
        try waitUntil("edit " + key) { read(node, kAXValueAttribute) as? String == value }
    }

    func checkUnits(_ project: String) throws {
        let path = "/v1/vms/" + project + "%2Fhost/systemd/units/"
        let audit = lab.appendingPathComponent((project == "edge-dmz" ? "primary" : "second") + ".unit-actions")
        func actions() throws -> String { try String(contentsOf: audit, encoding: .utf8) }
        func state(of name: String) throws -> String? { (try get(path + name)["unit"] as? [String: Any])?["active"] as? String }
        func hasText(_ text: String) -> Bool {
            find(in: modalRoot()) { node in
                [kAXValueAttribute, kAXTitleAttribute, kAXDescriptionAttribute].contains { key in
                    (read(node, key) as? String)?.contains(text) == true
                }
            } != nil
        }

        func searchField() throws -> AXUIElement {
            try waitFor("unit search field") {
                find(in: modalRoot()) { node in
                    guard read(node, kAXRoleAttribute) as? String == kAXTextFieldRole else { return false }
                    return read(node, kAXIdentifierAttribute) as? String == "vm.services.search"
                        || [kAXPlaceholderValueAttribute, kAXTitleAttribute, kAXDescriptionAttribute].contains {
                            read(node, $0) as? String == "Name oder Beschreibung suchen"
                        }
                }
            }
        }

        func expectUnits(_ names: Set<String>, total: Int, running: Int) throws {
            let counts: Set<String> = ["Alle (\(total))", "Aktiv (\(running))", "Inaktiv (\(total - running))"]
            let prefix = "vm.services.unit."
            var visible = Set<String>(), titles = Set<String>(), noMatches = false
            do {
                try waitUntil("unit filters") {
                    visible.removeAll()
                    titles.removeAll()
                    noMatches = false
                    _ = find(in: modalRoot()) { node in
                        let id = read(node, kAXIdentifierAttribute) as? String ?? ""
                        if id.hasPrefix(prefix) { visible.insert(String(id.dropFirst(prefix.count))) }
                        let role = read(node, kAXRoleAttribute) as? String ?? ""
                        let labels = [kAXTitleAttribute, kAXValueAttribute, kAXDescriptionAttribute].compactMap { read(node, $0) as? String }
                        if labels.contains("Keine Units passen zu den Filtern.") { noMatches = true }
                        if role == kAXButtonRole || role == kAXStaticTextRole {
                            for label in labels {
                                guard let first = label.split(whereSeparator: { $0 == "," || $0.isWhitespace }).first,
                                      [".service", ".timer", ".socket"].contains(where: first.hasSuffix) else { continue }
                                visible.insert(String(first))
                            }
                        }
                        if [kAXButtonRole, kAXRadioButtonRole, kAXCheckBoxRole].contains(role) {
                            titles.formUnion(counts.intersection(labels))
                        }
                        return false
                    }
                    return visible == names && titles == counts && noMatches == names.isEmpty
                }
            } catch {
                throw Failure("Expected units \(names.sorted()) and \(counts.sorted()); saw \(visible.sorted()), \(titles.sorted()), empty state \(noMatches)")
            }
        }

        // Unit actions act on the selected table row.
        func selectUnit(_ name: String) throws {
            let row = try waitFor("table row " + name, seconds: 8) {
                find(in: modalRoot()) { node in
                    read(node, kAXRoleAttribute) as? String == kAXRowRole
                        && find(in: node) { read($0, kAXIdentifierAttribute) as? String == "vm.services.unit." + name } != nil
                }
            }
            if AXUIElementSetAttributeValue(row, kAXSelectedAttribute as CFString, kCFBooleanTrue) == .success { return }
            var table: AXUIElement? = row
            while let node = table, ![kAXTableRole, kAXOutlineRole].contains(read(node, kAXRoleAttribute) as? String ?? "") {
                table = read(node, kAXParentAttribute).map { $0 as! AXUIElement }
            }
            guard let table, AXUIElementSetAttributeValue(table, kAXSelectedRowsAttribute as CFString, [row] as CFArray) == .success
            else { throw Failure("Cannot select unit " + name) }
        }
        func isEnabled(_ id: String) -> Bool {
            find(in: modalRoot()) { read($0, kAXIdentifierAttribute) as? String == id }
                .map { read($0, kAXEnabledAttribute) as? Bool == true } ?? false
        }
        func chooseType(_ title: String) throws {
            try ui.choose(title, in: waitFor("unit type menu") {
                find(in: modalRoot()) { read($0, kAXIdentifierAttribute) as? String == "vm.services.type" }
            })
            Thread.sleep(forTimeInterval: 0.3)
        }

        func answer(_ id: String) throws {
            let target = try waitFor("exact unit confirmation") {
                hasText("lab.service auf " + project + "/host")
                    ? find(in: modalRoot()) { read($0, kAXIdentifierAttribute) as? String == id } : nil
            }
            // AppKit sometimes destroys a dismissed sheet before AXPress returns.
            let result = AXUIElementPerformAction(target, kAXPressAction as CFString)
            guard result == .success || result == .cannotComplete else { throw Failure("Cannot press " + id) }
            try waitUntil("unit confirmation dismissed") { !hasText("Dienst steuern?") && hasText("lab.service") }
        }

        try pressID("vm.section.services")
        let services: Set<String> = ["lab.service", "other.service", "completed.service"]
        try expectUnits(services, total: 3, running: 2)
        try setField("unit search", "mEsSpRoBe", element: searchField())
        try expectUnits(["lab.service"], total: 3, running: 2)
        guard try actions().isEmpty else { throw Failure("Expected a fresh private unit fixture") }
        try selectUnit("lab.service")
        try pressID("vm.services.restart")
        try answer("vm.confirm.accept")
        let restarted = "restart lab.service\n"
        try waitUntil("confirmed unit restart") { try actions() == restarted }

        try selectUnit("lab.service")
        try pressID("vm.services.stop")
        try answer("vm.confirm.cancel")
        guard try actions() == restarted, try state(of: "lab.service") == "active" else { throw Failure("Cancel stopped the unit") }

        try selectUnit("lab.service")
        try pressID("vm.services.stop")
        try answer("vm.confirm.accept")
        try waitUntil("visible stopped unit") { hasText("inactive/dead") }
        try selectUnit("lab.service")
        try waitUntil("start offered for the stopped unit") { isEnabled("vm.services.start") && !isEnabled("vm.services.stop") }
        guard try actions() == restarted + "stop lab.service\n", try state(of: "lab.service") == "inactive",
              try state(of: "other.service") == "active" else { throw Failure("Unexpected unit controls in " + project) }
        try expectUnits(["lab.service"], total: 3, running: 1)
        try pressTitle("Aktiv (1)")
        try expectUnits([], total: 3, running: 1)
        try setField("unit search", "", element: searchField())
        try expectUnits(["other.service"], total: 3, running: 1)
        try pressTitle("Alle (3)")
        try expectUnits(services, total: 3, running: 1)
        try pressTitle("Inaktiv (2)")
        try expectUnits(["lab.service", "completed.service"], total: 3, running: 1)
        try setField("unit search", "mEsSpRoBe", element: searchField())
        try expectUnits(["lab.service"], total: 3, running: 1)
        try chooseType("Timer")
        try expectUnits(["interval.timer", "paused.timer"], total: 2, running: 1)
        guard try read(searchField(), kAXValueAttribute) as? String == "" else { throw Failure("Type switch retained the unit query") }
        try pressTitle("Aktiv (1)")
        try setField("unit search", "Labortimer", element: searchField())
        try expectUnits(["interval.timer"], total: 2, running: 1)
        // The reset action belongs to the no-match state.
        try setField("unit search", "mEsSpRoBe", element: searchField())
        try expectUnits([], total: 2, running: 1)
        try pressTitle("Filter zurücksetzen")
        try expectUnits(["interval.timer", "paused.timer"], total: 2, running: 1)
        guard try read(searchField(), kAXValueAttribute) as? String == "" else { throw Failure("Reset retained the unit query") }
        try chooseType("Sockets")
        try expectUnits(["listen.socket"], total: 1, running: 1)
        guard try actions() == restarted + "stop lab.service\n" else { throw Failure("Filtering dispatched a unit control action") }
        print("units,project=\(project),description-and-state=passed,counts=passed,no-matches=passed,type-reset=passed,timer=waiting,socket=listening,stop-cancel=active,stop-confirm=inactive,actions=restart+stop")
    }

    if unitsOnly {
        try ui.chooseProject("edge-dmz")
        try ui.press("workspace.vm.edge-dmz/host")
        try ui.press("vm.manage")
        try checkUnits("edge-dmz")
        try ui.press("vm.section.logs")
        return
    }

    try ui.chooseProject("edge-dmz")
    try ui.press("vm.create")
    try setField("vm.editor.name", "native-test")
    try ui.press("vm.editor.save")
    try waitUntil("declared create") { try config("edge-dmz")["native-test"] != nil }
    try ui.press("workspace.vm.edge-dmz/native-test")
    try ui.press("vm.manage")
    try ui.press("vm.replace")
    try ui.press("vm.editor.save")
    try ui.press("vm.confirm.cancel")
    try ui.press("vm.editor.cancel")
    try ui.press("vm.replace")
    try setField("vm.editor.cpus", "5")
    try ui.press("vm.editor.save")
    try ui.press("vm.confirm.accept")
    try waitUntil("declared replacement") { try config("edge-dmz")["native-test"]?["cpus"] as? Int == 5 }
    try ui.press("vm.delete")
    try ui.press("vm.confirm.cancel")
    guard try config("edge-dmz")["native-test"] != nil else { throw Failure("Cancelled delete mutated YAML") }
    try ui.press("vm.delete")
    try ui.press("vm.confirm.accept")
    try waitUntil("declared delete") { try config("edge-dmz")["native-test"] == nil }

    for (project, count) in [("edge-dmz", "3"), ("edge-alt", "4")] {
        try ui.chooseProject(project)
        try ui.press("workspace.vm." + project + "/host")
        try ui.press("vm.manage")
        try ui.press("vm.resources")
        try setField("vm.editor.cpus", count)
        try ui.press("vm.editor.save")
        try waitUntil("resource YAML and manifest for " + project) {
            let vm = try get("/v1/vms/" + project + "%2Fhost")["vm"] as? [String: Any]
            let resources = vm?["resources"] as? [String: Any]
            return try config(project)["host"]?["cpus"] as? Int == Int(count) && resources?["cpus"] as? Int == Int(count)
        }
        try checkUnits(project)
        try ui.press("vm.section.logs")
    }
    guard try config("edge-dmz")["host"]?["cpus"] as? Int == 3 else { throw Failure("Other host changed") }

    try ui.chooseProject("edge-dmz")
    try ui.press("workspace.vm.edge-dmz/web")
    try ui.press("vm.manage")
    try pressID("vm.section.mounts")
    try ui.press("vm.mount")
    try setField("vm.editor.target", "/mnt/native-test")
    try ui.press("vm.editor.save")
    try waitUntil("mount YAML and manifest") {
        let desired = try config("edge-dmz")["web"]?["mounts"] as? [[String: Any]]
        let actual = try get("/v1/vms/edge-dmz%2Fweb/mounts")["mounts"] as? [[String: Any]]
        return desired?.first?["target"] as? String == "/mnt/native-test" && actual?.first?["target"] as? String == "/mnt/native-test"
    }
    // Saving stays on the Mounts tab, which then shows the declared card.
    try ui.press("vm.unmount.lab-share")
    try ui.press("vm.confirm.accept")
    try waitUntil("unmount YAML and manifest") {
        let desired = try config("edge-dmz")["web"]?["mounts"] as? [[String: Any]]
        let actual = try get("/v1/vms/edge-dmz%2Fweb/mounts")["mounts"] as? [[String: Any]]
        return desired?.isEmpty == true && actual?.isEmpty == true
    }
    try confirmStopped(lab)
    try ui.press("vm.section.logs")
    try ui.press("workspace.back")
    print("management,create+replace+delete=YAML,confirm-cancel=preserved,resources=3/4,systemd=2,mount+unmount=YAML+manifest,web=stopped")
}

func pageUpInLogs(_ app: AXUIElement, ui: WindowUI, prefix: String) throws {
    var pid: pid_t = -1
    var windowPID: pid_t = -1
    guard AXUIElementGetPid(app, &pid) == .success, pid > 0,
          AXUIElementGetPid(ui.root, &windowPID) == .success, windowPID == pid else {
        throw Failure("Log window does not belong to the launched app")
    }
    guard let down = CGEvent(keyboardEventSource: nil, virtualKey: 116, keyDown: true),
          let up = CGEvent(keyboardEventSource: nil, virtualKey: 116, keyDown: false) else {
        throw Failure("Could not create the Page Up keyboard events")
    }

    func element(_ node: AXUIElement, _ key: String) -> AXUIElement? {
        guard let value = read(node, key), CFGetTypeID(value) == AXUIElementGetTypeID() else { return nil }
        return (value as! AXUIElement)
    }
    let system = AXUIElementCreateSystemWide()
    func targetWindowIsFocused() -> Bool {
        element(app, kAXFocusedWindowAttribute).map { CFEqual($0, ui.root) } == true
    }
    let instance = NSRunningApplication(processIdentifier: pid)
    if instance?.isActive == false { _ = instance?.activate() }
    if !targetWindowIsFocused(),
       AXUIElementSetAttributeValue(app, kAXFrontmostAttribute as CFString, kCFBooleanTrue) != .success {
        _ = instance?.activate()
    }
    _ = try waitFor("focused log window in the launched app", seconds: 4) {
        targetWindowIsFocused() ? ui.root : nil
    }
    let logs = try ui.control("workspace.log")
    guard let viewport = logFrame(logs), let window = logFrame(ui.root),
          !viewport.intersection(window).isEmpty else { throw Failure("No visible log viewport") }
    let bounds = viewport.intersection(window)
    // Check focus through AXParent so the last check before posting the key
    // does not traverse the changing list of log rows.
    func belongsToLog(_ start: AXUIElement) -> Bool {
        var owner: pid_t = -1
        guard AXUIElementGetPid(start, &owner) == .success, owner == pid else { return false }
        var seen = Set<AXUIElement>()
        var node: AXUIElement? = start
        var foundLog = false
        while let current = node, seen.insert(current).inserted {
            if CFEqual(current, logs) || read(current, kAXIdentifierAttribute) as? String == "workspace.log" {
                if let ownerWindow = element(current, kAXWindowAttribute) {
                    return CFEqual(ownerWindow, ui.root)
                }
                // The initial container was obtained from this exact window.
                if CFEqual(current, logs) { return true }
                foundLog = true
            }
            if CFEqual(current, ui.root) { return foundLog }
            node = element(current, kAXParentAttribute)
        }
        return false
    }
    func focusedLogControl(expected: AXUIElement? = nil) -> AXUIElement? {
        guard targetWindowIsFocused(), let focus = element(app, kAXFocusedUIElementAttribute),
              expected.map({ CFEqual(focus, $0) }) == true ||
                CFEqual(focus, logs) ||
                (read(focus, kAXRoleAttribute) as? String == kAXButtonRole && belongsToLog(focus)) else { return nil }
        return focus
    }
    func visibleRows() -> [RenderedLogRow] {
        guard targetWindowIsFocused(),
              let currentLog = find(in: ui.root, where: { read($0, kAXIdentifierAttribute) as? String == "workspace.log" })
        else { return [] }
        return ui.sampleLogRows(in: currentLog, prefix: prefix).filter { bounds.intersects($0.frame) }
    }
    var rowResult: AXError?
    func focusDiagnostic() -> String {
        let focus = element(app, kAXFocusedUIElementAttribute)
        let role = focus.flatMap { read($0, kAXRoleAttribute) as? String } ?? "unavailable"
        let id = focus.flatMap { read($0, kAXIdentifierAttribute) as? String } ?? "unavailable"
        let row = rowResult.map { String($0.rawValue) } ?? "unattempted"
        var foreground: pid_t = -1
        if let focusedApp = element(system, kAXFocusedApplicationAttribute) {
            _ = AXUIElementGetPid(focusedApp, &foreground)
        }
        return "role=\(role), id=\(id), target window=\(targetWindowIsFocused()), foreground=\(foreground), app=\(pid), row AX=\(row)"
    }
    // Tells missing accessibility rows from rows that moved or were not drawn.
    func viewportDiagnostic(_ ys: [CGFloat]) -> String {
        let hits = ys.map { y -> String in
            var hit: AXUIElement?
            let result = AXUIElementCopyElementAtPosition(app, Float(bounds.midX), Float(y), &hit)
            guard result == .success, let hit else { return "AX\(result.rawValue)" }
            return logIndex(of: hit, prefix: prefix).map(String.init) ?? (read(hit, kAXRoleAttribute) as? String ?? "?")
        }
        func scan(_ keys: [String]) -> String {
            var pending = [logs], seen = Set<AXUIElement>(), rows: [String] = []
            while let node = pending.popLast(), seen.count < 400 {
                guard seen.insert(node).inserted else { continue }
                if read(node, kAXRoleAttribute) as? String == kAXButtonRole {
                    let y = logFrame(node).map { String(Int($0.minY)) } ?? "-"
                    rows.append("\(logIndex(of: node, prefix: prefix) ?? -1)@\(y)")
                } else {
                    for key in keys { pending += (read(node, key) as? [AXUIElement] ?? []).reversed() }
                }
            }
            return "\(rows.count)[" + rows.prefix(40).joined(separator: " ") + "]"
        }
        return "viewport=\(Int(bounds.minY))..\(Int(bounds.maxY)), hits=\(hits), children=\(scan([kAXChildrenAttribute])), "
            + "visible=\(scan([kAXVisibleChildrenAttribute]))"
    }
    if focusedLogControl() == nil {
        _ = AXUIElementSetAttributeValue(logs, kAXFocusedAttribute as CFString, kCFBooleanTrue)
    }
    if focusedLogControl() == nil {
        let visible = try waitForLogViewport(phase: "choose a visible log button", sample: visibleRows, diagnostic: {
            "\(focusDiagnostic()); \(viewportDiagnostic([bounds.minY + 20, bounds.midY, bounds.maxY - 20]))"
        })
        guard targetWindowIsFocused(), let row = visible.first(where: { bounds.contains($0.frame) }) ?? visible.first else {
            throw Failure("Log window lost focus before selecting a row: \(focusDiagnostic())")
        }
        rowResult = AXUIElementSetAttributeValue(row.element, kAXFocusedAttribute as CFString, kCFBooleanTrue)
        guard (try? waitFor("keyboard focus in the log view", seconds: 2, {
            focusedLogControl(expected: row.element)
        })) != nil else {
            throw Failure("Visible log row did not receive keyboard focus: \(focusDiagnostic())")
        }
    }
    // Sample after establishing focus. The points remain fixed across the key
    // event even when AppKit changes which log buttons it exposes through AX.
    let before = try waitForLogViewport(phase: "before Page Up", sample: visibleRows)
    let points = before.prefix(5).map { (index: $0.index, y: bounds.intersection($0.frame).midY) }
    guard focusedLogControl() != nil else {
        throw Failure("Lost keyboard focus before Page Up: \(focusDiagnostic())")
    }
    down.postToPid(pid)
    up.postToPid(pid)
    var after = [Int?]()
    do {
        _ = try waitFor("earlier log rows after Page Up", seconds: 15) {
            let rows = visibleRows()
            // A point can fall into the spacing between two rows.
            after = points.map { point in rows.min { abs($0.frame.midY - point.y) < abs($1.frame.midY - point.y) }?.index }
            let earlier = zip(points, after).enumerated().compactMap { offset, pair -> (point: Int, old: Int, new: Int)? in
                let (old, new) = pair
                guard let new, new < old.index else { return nil }
                return (offset + 1, old.index, new)
            }
            guard Set(earlier.map(\.old)).count >= 2, Set(earlier.map(\.new)).count >= 2 else { return nil }
            print("logs,page-up," + earlier.map { "p\($0.point)=\($0.old)->\($0.new)" }.joined(separator: ","))
            return ui.root
        }
    } catch {
        let paused = find(in: ui.root, skippingChildrenOf: "workspace.log") {
            read($0, kAXIdentifierAttribute) as? String == "logs.live"
        } != nil
        throw Failure("After Page Up: \(points.map(\.index)) -> \(after); paused=\(paused); \(focusDiagnostic()); \(viewportDiagnostic(points.map(\.y)))")
    }
}

func checkLogPause(_ app: AXUIElement, ui: WindowUI, lab: URL, language: String) throws {
    let opens = lab.appendingPathComponent("primary.stream-opens")
    func subscriptionCount() throws -> Int {
        let text = try String(contentsOf: opens, encoding: .utf8)
        guard let count = Int(text), count >= 0 else { throw Failure("\(language): invalid log subscription count") }
        return count
    }
    func withHeldLog<T>(_ use: (Int) throws -> T) throws -> T {
        let hold = lab.appendingPathComponent("primary.hold-log")
        try Data().write(to: hold)
        defer { try? FileManager.default.removeItem(at: hold) }
        return try use(latestServerIndex(lab: lab))
    }

    try activeStreams("primary", lab: lab, expected: 0)
    let originalSubscription = try subscriptionCount() + 1
    func confirmSameSubscription(_ phase: String) throws {
        let count = try subscriptionCount()
        guard count == originalSubscription else {
            throw Failure("\(language) \(phase): log subscriptions changed from \(originalSubscription) to \(count)")
        }
    }
    func logToolbarControl(_ id: String) -> AXUIElement? {
        find(in: ui.root, skippingChildrenOf: "workspace.log") {
            read($0, kAXIdentifierAttribute) as? String == id
        }
    }
    // Let the viewport settle on the replay, then require a fresh live row
    // on that exact subscription once the producer is running again.
    let startWatermark = try withHeldLog { watermark in
        try ui.chooseProject("edge-dmz")
        try ui.openLogs("edge-dmz", source: "native-app-lab")
        try activeStreams("primary", lab: lab, expected: 1)
        try confirmSameSubscription("after opening logs")
        _ = try ui.logNumber(after: watermark - 1, phase: "\(language) replay at the live end")
        return watermark
    }
    let initial = try ui.logNumber(after: startWatermark, phase: "\(language) before pausing")
    try confirmSameSubscription("after initial live delivery")
    print("logs,language=\(language),initial-live=\(startWatermark)->\(initial)")
    let pause = try waitFor("\(language) enabled pause action") { logToolbarControl("logs.pause") }
    guard ui.hasLabel(pause, language == "de" ? "Ansicht anhalten" : "Pause view") else {
        throw Failure("Incorrect pause action in " + language)
    }
    let prefix = "native-app-log "
    if language == "de" {
        guard AXUIElementPerformAction(pause, kAXPressAction as CFString) == .success else {
            throw Failure("Could not press the log pause button")
        }
    } else {
        // Keep the live subscription open. Briefly hold delivery while AX
        // measures the before/after viewport, then resume the same feed.
        try withHeldLog { _ in try pageUpInLogs(app, ui: ui, prefix: prefix) }
    }

    func waitForPendingLines(_ minimum: Int) throws -> Int {
        var count = 0
        _ = try waitFor("at least \(minimum) pending log lines") {
            guard let node = logToolbarControl("logs.pending") else { return nil }
            let value = read(node, kAXValueAttribute)
            guard let pending = (value as? NSNumber)?.intValue ?? Int(value as? String ?? ""),
                  pending >= minimum else { return nil }
            count = pending
            return node
        }
        return count
    }
    let live = try waitFor("\(language) return-to-live action") { logToolbarControl("logs.live") }
    guard ui.hasLabel(live, language == "de" ? "Zurück zu Live" : "Back to live") else {
        throw Failure("Incorrect resume action in " + language)
    }
    // Sample the held viewport after the initial burst of pending lines.
    let firstPending = try waitForPendingLines(10)
    let frozen = try ui.visibleLogRows(prefix: prefix, phase: "\(language) paused").map(\.index)
    let lastPending = try waitForPendingLines(firstPending + 10)
    guard try ui.visibleLogRows(prefix: prefix, phase: "\(language) after pending lines").map(\.index) == frozen else {
        throw Failure("Displayed log rows changed during the reading pause")
    }
    try confirmSameSubscription("before returning to live")
    let watermark = try latestServerIndex(lab: lab)
    guard AXUIElementPerformAction(live, kAXPressAction as CFString) == .success else {
        throw Failure("Could not resume the live log")
    }
    _ = try waitFor("\(language) live toolbar with the pending count cleared") {
        guard logToolbarControl("logs.pending") == nil, logToolbarControl("logs.live") == nil else { return nil }
        return logToolbarControl("logs.pause")
    }
    let resumed = try ui.logNumber(after: watermark, phase: "\(language) after returning to live")
    try activeStreams("primary", lab: lab, expected: 1)
    try confirmSameSubscription("after the toolbar settled")
    print("logs,language=\(language),frozen-rows=\(frozen.count),pending=\(firstPending)->\(lastPending),same-stream-resumed=\(resumed)")
}

// Exercise history and native row actions with the exact row returned by the private guest.
func checkLogBrowser(_ app: AXUIElement, ui: WindowUI, lab: URL, language: String) throws {
    try checkLogPause(app, ui: ui, lab: lab, language: language)
    try ui.press("logs.older")
    _ = try ui.control("logs.live")
    let marker = try String(contentsOf: lab.appendingPathComponent("primary.older"), encoding: .utf8)

    let field = try ui.control("logs.filter")
    guard AXUIElementSetAttributeValue(field, kAXValueAttribute as CFString, marker as CFString) == .success
    else { throw Failure("Cannot set the log filter") }
    func labels(_ node: AXUIElement) -> [String] {
        [kAXValueAttribute, kAXTitleAttribute, kAXDescriptionAttribute].compactMap { read(node, $0) as? String }
    }
    func chooseLevel(_ title: String) throws {
        try ui.press("logs.level")
        let item = try waitFor(title) {
            find(in: app) { read($0, kAXRoleAttribute) as? String == "AXMenuItem" && labels($0).contains(title) }
        }
        guard AXUIElementPerformAction(item, kAXPressAction as CFString) == .success else { throw Failure(title) }
    }
    try chooseLevel("FATAL")
    _ = try waitFor("no fatal lines") {
        find(in: ui.root) { !Set(labels($0)).isDisjoint(with: ["Keine passenden Zeilen", "No matching lines"]) }
    }
    try chooseLevel("INFO")
    let logs = try ui.control("workspace.log")
    let row = try waitFor(marker) {
        find(in: logs) { read($0, kAXRoleAttribute) as? String == "AXButton" && labels($0).contains(marker) }
    }
    guard AXUIElementPerformAction(row, kAXPressAction as CFString) == .success else { throw Failure("Open row") }
    let modal = WindowUI(root: app)
    let detail = try modal.control("logs.detail.text")
    guard labels(detail).contains(marker) else { throw Failure("Detail text differs from selected row") }
    guard labels(try modal.control("logs.copy")).contains(language == "de" ? "Text kopieren" : "Copy text")
    else { throw Failure("Incorrect log language: " + language) }
    for id in ["logs.copy", "logs.share"] {
        let control = try modal.control(id)
        guard read(control, kAXEnabledAttribute) as? Bool == true else { throw Failure(id + " is disabled") }
    }
    try modal.press("logs.share")
    let picker = try waitFor("native sharing menu") {
        find(in: app) { read($0, kAXRoleAttribute) as? String == "AXMenu" }
    }
    guard AXUIElementPerformAction(picker, kAXCancelAction as CFString) == .success
    else { throw Failure("Cannot dismiss the native sharing menu") }
    try modal.press("logs.detail.close")
    try ui.press("logs.live")
    guard AXUIElementSetAttributeValue(field, kAXValueAttribute as CFString, "" as CFString) == .success
    else { throw Failure("Cannot clear log filter") }
    _ = try ui.logNumber(after: latestServerIndex(lab: lab))
    try activeStreams("primary", lab: lab, expected: 1)
    try confirmStopped(lab)
    print("logs,language=\(language),page-and-detail=\(marker),text-and-level=passed,copy=enabled,share-menu=opened,stream=live,stopped=stopped")
}

func run(app: URL, lab: URL, tool: URL, mode: String, number: Int, language: String? = nil) async throws {
    let start = ProcessInfo.processInfo.systemUptime
    let (instance, owned) = try await launch(app, state: lab.appendingPathComponent("state").path, language: language)
    defer { owned.closeAfterError() }
    let pid = instance.processIdentifier
    let target = AXUIElementCreateApplication(pid)
    let ui = try window(in: target)
    switch mode {
    case "operations":
        try checkOperations(WindowUI(root: target), lab: lab)
    case "lifecycle":
        try checkLifecycle(WindowUI(root: target), lab: lab)
    case "log-pause":
        guard let language else { throw Failure("Missing smoke-test language") }
        try checkLogPause(target, ui: ui, lab: lab, language: language)
    case "logs":
        guard let language else { throw Failure("Missing smoke-test language") }
        try checkLogBrowser(target, ui: ui, lab: lab, language: language)
    case "management", "units":
        try management(ui, lab: lab, unitsOnly: mode == "units")
    case "recovery":
        try recover(ui, lab: lab, tool: tool)
    case "windows":
        try checkWindows(target, instance: instance, first: ui, lab: lab)
    default:
        try ui.press("workspace.show-vms")
        _ = try ui.control("workspace.vm-list")
        let vm = try ui.control("workspace.vm.edge-dmz/host")
        guard read(vm, kAXEnabledAttribute) as? Bool != false else { throw Failure("disabled VM") }
        let ready = ProcessInfo.processInfo.systemUptime - start
        let group = try appGroup(pid)
        let footprint = try group.map { try usage($0).footprint }.reduce(0, +)
        try ui.chooseProject("edge-dmz")
        try ui.openLogs("edge-dmz", source: "native-app-lab")
        let first = try ui.logNumber(after: latestServerIndex(lab: lab))
        let workers = try appGroup(pid)
        let before = try workers.map { try usage($0).cpu }.reduce(0, +)
        let wallStart = ProcessInfo.processInfo.systemUptime
        try await Task.sleep(for: .seconds(10))
        let elapsed = ProcessInfo.processInfo.systemUptime - wallStart
        let after = try workers.map { try usage($0).cpu }.reduce(0, +)
        guard try appGroup(pid) == workers else { throw Failure("Changed process group during sample") }
        let last = try ui.logNumber(after: first + 100)
        var tb = mach_timebase_info_data_t()
        mach_timebase_info(&tb)
        let cpu = 100 * Double(after - before) * Double(tb.numer) / Double(tb.denom) / 1e9 / elapsed
        print(String(format: "%d,%.0f,%.2f,%.2f,%d,%d,%d", number, ready * 1000, Double(footprint) / 1048576,
                     cpu, group.count - 1, first, last))
        fflush(stdout)
    }
    try owned.close()
}

func runMeasurements() async throws {
    let args = CommandLine.arguments
    guard args.count == 5 else { throw Failure("usage: measure APP LAB LAB.SH {runs|operations|lifecycle|management|units|logs|log-pause|recovery|windows}") }
    let app = URL(fileURLWithPath: args[1]).standardizedFileURL
    let lab = URL(fileURLWithPath: args[2]).standardizedFileURL
    let marker = try String(contentsOf: lab.appendingPathComponent(".vzctl-native-app-lab"), encoding: .utf8)
    guard marker.trimmingCharacters(in: .whitespacesAndNewlines) == lab.path else { throw Failure("Expected private lab") }
    if args[4] == "operations" {
        try checkJournalFixture(lab: lab)
        if args[1] == "--probe" { return }
    }
    if args[1] == "--probe", args[4] == "lifecycle" {
        try checkLifecycle(nil, lab: lab)
        return
    }
    guard Bundle(url: app)?.bundleIdentifier == "dev.vzctl.ui.native-beta",
          AXIsProcessTrusted() else { throw Failure("Expected private lab, native beta and Accessibility permission") }
    let count = Int(args[4]) ?? 1
    let tool = URL(fileURLWithPath: args[3])
    guard count > 0 else { throw Failure("Invalid run count") }
    if Int(args[4]) != nil { print("run,ready_ms,footprint_mib,log_cpu_percent,webkit_count,first_visible_log,last_visible_log") }
    if ["logs", "log-pause"].contains(args[4]) {
        for language in ["de", "en"] { try await run(app: app, lab: lab, tool: tool, mode: args[4], number: 1, language: language) }
        return
    }
    for n in 1...count {
        try await run(app: app, lab: lab, tool: tool, mode: args[4], number: n, language: ["units", "operations", "lifecycle"].contains(args[4]) ? "de" : nil)
    }
}

@main private enum Runner {
    static func main() async {
        do { try await runMeasurements() } catch {
            FileHandle.standardError.write(Data("measure-native: \(error.localizedDescription)\n".utf8))
            exit(1)
        }
    }
}
