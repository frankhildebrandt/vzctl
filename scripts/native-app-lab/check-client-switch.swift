import AppKit
import ApplicationServices

private func log(_ text: String) {
    FileHandle.standardError.write(Data((text + "\n").utf8))
}

private func labels(_ item: AXUIElement) -> [String] {
    [kAXValueAttribute, kAXTitleAttribute, kAXDescriptionAttribute].compactMap { attribute(item, $0) as? String }
        .map { $0.replacingOccurrences(of: "\u{a0}", with: " ") }
}

private func bounds(_ node: AXUIElement) -> CGRect? {
    var position = CGPoint.zero
    var size = CGSize.zero
    guard let p = attribute(node, kAXPositionAttribute), let s = attribute(node, kAXSizeAttribute),
          CFGetTypeID(p) == AXValueGetTypeID(), CFGetTypeID(s) == AXValueGetTypeID(),
          AXValueGetValue(p as! AXValue, .cgPoint, &position), AXValueGetValue(s as! AXValue, .cgSize, &size),
          size.width > 1, size.height > 1 else { return nil }
    return CGRect(origin: position, size: size)
}

private struct Window {
    let root: AXUIElement
    let lab: URL
    let native: Bool

    func control(_ id: String) throws {
        let button = try wait(id) {
            find(root) { attribute($0, kAXIdentifierAttribute) as? String == id &&
                attribute($0, kAXEnabledAttribute) as? Bool != false }
        }
        try press(button)
    }

    func button(_ options: [String]) throws {
        let target = try wait(options.joined(separator: "/")) {
            find(root) { item in
                attribute(item, kAXRoleAttribute) as? String == "AXButton" &&
                    attribute(item, kAXEnabledAttribute) as? Bool != false &&
                    labels(item).contains { text in options.contains { text == $0 || text.hasPrefix($0 + " CIDR") } }
            }
        }
        try press(target)
    }

    func text(_ expected: String, in subtree: AXUIElement? = nil) throws {
        _ = try wait(expected) { find(subtree ?? root) { labels($0).contains { $0.contains(expected) } } }
    }

    func graph(_ cidr: String) throws {
        let canvas = try wait("topology") {
            find(root) { item in
                native ? attribute(item, kAXIdentifierAttribute) as? String == "topology.map"
                    : labels(item).contains { ["Topology canvas", "Topologie-Canvas"].contains($0) }
            }
        }
        // The native map names a network and its CIDR in one label, X6 draws the CIDR as text.
        _ = try wait("visible network " + cidr) {
            guard let viewport = bounds(canvas) else { return nil }
            return find(canvas) { item in
                labels(item).contains { native ? $0.contains(cidr) : $0 == cidr } && bounds(item)?.intersects(viewport) == true
            }
        }
    }

    func route(_ path: String, tab: String? = nil) throws {
        let target = try wait(path + " " + (tab ?? "")) {
            find(root) { item in
                guard attribute(item, kAXRoleAttribute) as? String == "AXLink",
                      let url = attribute(item, kAXURLAttribute) as? URL,
                      let parts = URLComponents(url: url, resolvingAgainstBaseURL: false), parts.path == path else { return false }
                guard path == "/env" else { return true }
                let params = parts.queryItems ?? []
                let project = lab.appendingPathComponent("project/edge-dmz").path
                return params.contains { $0.name == "path" && $0.value == project } &&
                    (tab == nil || params.contains { $0.name == "tab" && $0.value == tab })
            }
        }
        try press(target)
    }

    func openTauriProject() throws {
        try route("/projects")
        try route("/env")
    }

    func addNetwork(_ cidr: String) throws {
        func saved() throws {
            _ = try wait("saved " + cidr) {
                let config = lab.appendingPathComponent("project/edge-dmz/hypernetwork.config.yaml")
                guard (try? String(contentsOf: config, encoding: .utf8))?.contains(cidr) == true else { return nil }
                return root
            }
        }
        if native {
            try control("topology.add.net")
            try control("topology.save")
            try press(node(root, id: "topology.save.confirm"), dismissesSheet: true, verifyTransition: saved)
        } else {
            try button(["Network", "Netzwerk"])
            try button(["Save*", "Speichern*"])
            try saved()
        }
        try graph(cidr)
    }
}

private final class FixtureApp {
    let owned: OwnedLabApp
    let ui: Window

    init(_ url: URL, lab: URL, native: Bool) throws {
        guard let bundle = Bundle(url: url), let id = bundle.bundleIdentifier,
              native ? id.hasPrefix("dev.vzctl.fixture.switch.") : id == "dev.vzctl.ui.switchtest",
              NSRunningApplication.runningApplications(withBundleIdentifier: id).isEmpty,
              let binary = bundle.executableURL else { throw Failure("Expected an idle private test bundle at " + url.path) }
        let proc = Process()
        let state = lab.appendingPathComponent("state").path
        proc.executableURL = binary
        proc.environment = ["PATH": "/usr/bin:/bin", "VZCTL_STATE_DIR": state, "VZCTL_API_LISTEN": "unix:" + state + "/api.sock"]
        proc.arguments = ["-ApplePersistenceIgnoreState", "YES", "-NSQuitAlwaysKeepsWindows", "NO", "-AppleLanguages", "(de)"]
        proc.standardOutput = FileHandle.nullDevice
        // Some GUI frameworks report benign platform diagnostics here.
        let errorLog = lab.appendingPathComponent(native ? "native-window.log" : "tauri-window.log")
        if !FileManager.default.fileExists(atPath: errorLog.path) { FileManager.default.createFile(atPath: errorLog.path, contents: nil) }
        let output = try FileHandle(forWritingTo: errorLog)
        try output.seekToEnd()
        proc.standardError = output
        owned = try OwnedLabApp.start(proc, executable: binary)
        let root = AXUIElementCreateApplication(proc.processIdentifier)
        AXUIElementSetAttributeValue(root, "AXEnhancedUserInterface" as CFString, kCFBooleanTrue)
        do {
            ui = Window(root: try window(root), lab: lab, native: native)
        } catch { try owned.close(); throw error }
    }

    func close() throws { try owned.close() }

    deinit { owned.closeAfterError() }
}

private func rest(_ lab: URL, _ route: String) throws -> [String: Any] {
    let curl = Process()
    curl.executableURL = URL(fileURLWithPath: "/usr/bin/curl")
    curl.arguments = ["-qfsS", "--noproxy", "*", "--max-time", "5", "--unix-socket", lab.appendingPathComponent("state/api.sock").path,
                      "http://localhost" + route]
    let output = Pipe()
    curl.standardOutput = output
    try curl.run()
    let bytes = output.fileHandleForReading.readDataToEndOfFile()
    curl.waitUntilExit()
    guard curl.terminationStatus == 0, let result = try JSONSerialization.jsonObject(with: bytes) as? [String: Any] else {
        throw Failure("Lab GET failed: " + route)
    }
    return result
}

private func check(native: URL, tauri: URL, lab: URL) throws {
    let fm = FileManager.default
    let marker = try String(contentsOf: lab.appendingPathComponent(".vzctl-native-app-lab"), encoding: .utf8)
    guard lab.path.hasPrefix("/tmp/vzn-"), lab.deletingLastPathComponent().path == "/tmp",
          marker.trimmingCharacters(in: .newlines) == lab.path,
          let id = Bundle(url: native)?.bundleIdentifier, id.hasPrefix("dev.vzctl.fixture.switch.") else { throw Failure("Invalid M0 lab") }
    defer { UserDefaults.standard.removePersistentDomain(forName: id) }

    let config = lab.appendingPathComponent("project/edge-dmz/hypernetwork.config.yaml")
    let original = try Data(contentsOf: config)
    let nativeNet = "10.110.0.0/24", tauriNet = "10.120.0.0/24"
    do {
        let app = try FixtureApp(native, lab: lab, native: true)
        try app.ui.control("workspace.project.edge-dmz")
        try app.ui.control("workspace.topology-nav")
        try app.ui.graph("10.80.1.0/24")
        try app.ui.addNetwork(nativeNet)
        try app.close()
        log("Native saved the first network and closed.")
    }
    let first = try Data(contentsOf: config)
    guard first != original, !String(decoding: first, as: UTF8.self).contains(tauriNet) else { throw Failure("Expected first YAML edit") }
    do {
        let app = try FixtureApp(tauri, lab: lab, native: false)
        try app.ui.openTauriProject()
        try app.ui.route("/env", tab: "topology")
        try app.ui.graph(nativeNet)
        try app.ui.addNetwork(tauriNet)
        try app.close()
        log("Tauri displayed the native edit, saved the second network and closed.")
    }
    let second = try Data(contentsOf: config)
    guard second != first else { throw Failure("Expected a second YAML edit") }
    let jobID: String
    do {
        let app = try FixtureApp(native, lab: lab, native: true)
        try app.ui.control("workspace.project.edge-dmz")
        try app.ui.control("workspace.topology-nav")
        try app.ui.graph(nativeNet)
        try app.ui.graph(tauriNet)
        try app.ui.control("workspace.project.edge-dmz")
        try app.ui.control("stack.apply")
        try app.ui.control("stack.confirm.run")
        try app.ui.text("Lab-Phase")
        guard let active = try rest(lab, "/v1/stacks/edge-dmz/status")["activeJob"] as? [String: Any],
              active["projectId"] as? String == "edge-dmz", active["projectPath"] as? String == config.deletingLastPathComponent().path,
              active["operation"] as? String == "apply", let id = active["jobId"] as? String,
              UUID(uuidString: id) != nil else { throw Failure("Missing project-scoped active job") }
        jobID = id
        try app.ui.text(jobID, in: node(app.ui.root, id: "stack.job-id"))
        try app.close()
        log("Native saw both edits, started Apply once, showed job " + jobID + " and closed.")
    }
    func checkpoint() throws {
        let snapshot = try rest(lab, "/v1/jobs/" + jobID)
        guard snapshot["jobId"] as? String == jobID, snapshot["status"] as? String == "running",
              (snapshot["progress"] as? [String: Any])?["percent"] as? Int == 25 else { throw Failure("Expected the same job at 25%") }
    }
    do {
        let app = try FixtureApp(tauri, lab: lab, native: false)
        try app.ui.openTauriProject()
        try app.ui.text(jobID)
        try app.ui.text("apply · running")
        try app.ui.text("25%")
        try checkpoint()
        try app.close()
        log("Fresh Tauri observed the same project job at 25% and closed.")
    }
    do {
        let app = try FixtureApp(native, lab: lab, native: true)
        try app.ui.control("workspace.project.edge-dmz")
        try app.ui.text(jobID, in: node(app.ui.root, id: "stack.job-id"))
        try app.ui.text("Lab-Phase")
        try checkpoint()
        try app.close()
        log("Fresh native client reattached at the same checkpoint and closed.")
    }
    do {
        let app = try FixtureApp(tauri, lab: lab, native: false)
        try app.ui.openTauriProject()
        try app.ui.text(jobID)
        try app.ui.text("apply · running")
        try app.ui.text("25%")
        try checkpoint()
        try Data().write(to: lab.appendingPathComponent("release-worker"))
        try app.ui.text("apply · failed")
        try app.ui.text("Lab-Worker unterbrochen")
        try app.close()
        log("Tauri displayed the fixture's terminal failure and final worker message.")
    }
    guard try rest(lab, "/v1/jobs/" + jobID)["status"] as? String == "failed",
          try String(contentsOf: lab.appendingPathComponent("calls"), encoding: .utf8) == "apply\n",
          !fm.fileExists(atPath: lab.appendingPathComponent("unexpected-call").path),
          try Data(contentsOf: config) == second else { throw Failure("Final job, worker audit or project YAML mismatch") }
    print("Topology round trip: \(nativeNet), \(tauriNet). Job \(jobID): native → Tauri → native → Tauri, 25% → failed, one worker invocation.")
}

@main private struct CheckClientSwitch {
    static func main() {
        do {
            guard CommandLine.arguments.count == 4, AXIsProcessTrusted() else { throw Failure("Expected two fixture bundles, M0 lab and macOS Accessibility permission") }
            let urls = CommandLine.arguments.dropFirst().map { URL(fileURLWithPath: $0).standardizedFileURL }
            try check(native: urls[0], tauri: urls[1], lab: urls[2])
        } catch {
            log("check-client-switch: " + error.localizedDescription)
            exit(1)
        }
    }
}
