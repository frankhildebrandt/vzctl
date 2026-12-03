// Build with swiftc measure.swift -o measure. Intended for a logged-in macOS session.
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

func find(in root: AXUIElement, where predicate: (AXUIElement) -> Bool) -> AXUIElement? {
    var pending = [root]
    var seen = Set<AXUIElement>()
    while let next = pending.popLast() {
        guard seen.insert(next).inserted else { continue }
        if predicate(next) { return next }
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

struct UI {
    let root: AXUIElement

    func link(_ path: String, query: String? = nil) throws -> AXUIElement {
        try waitFor(path) {
            find(in: root) { node in
                guard read(node, kAXRoleAttribute) as? String == "AXLink",
                      let url = read(node, kAXURLAttribute) as? URL,
                      let components = URLComponents(url: url, resolvingAgainstBaseURL: false) else { return false }
                let decoded = components.path.removingPercentEncoding ?? components.path
                guard decoded == path, read(node, kAXEnabledAttribute) as? Bool != false else { return false }
                return query.map { expected in components.queryItems?.contains { $0.value == expected } == true } ?? true
            }
        }
    }

    func route(_ path: String) throws {
        _ = try waitFor("WebArea " + path) {
            find(in: root) { node in
                guard read(node, kAXRoleAttribute) as? String == "AXWebArea",
                      let url = read(node, kAXURLAttribute) as? URL,
                      let components = URLComponents(url: url, resolvingAgainstBaseURL: false) else { return false }
                return (components.path.removingPercentEncoding ?? components.path) == path
            }
        }
    }

    func press(_ node: AXUIElement) throws {
        guard AXUIElementPerformAction(node, kAXPressAction as CFString) == .success else {
            throw Failure("AXPress failed for the measurement window")
        }
    }

    func logNumber(after previous: Int, seconds: Double = 25) throws -> Int {
        var result = -1
        _ = try waitFor("native-app-log after \(previous)", seconds: seconds) {
            find(in: root) { node in
                guard let text = read(node, kAXValueAttribute) as? String,
                      let range = text.range(of: "native-app-log "),
                      let number = Int(text[range.upperBound...].prefix(while: { $0.isNumber })),
                      number > previous else { return false }
                result = number
                return true
            }
        }
        return result
    }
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
    var hasWebContent = false
    for pid in pids.prefix(Int(found)) where pid > 0 && pid != appPID && responsible(pid) == appPID {
        var path = [CChar](repeating: 0, count: Int(MAXPATHLEN))
        guard proc_pidpath(pid, &path, UInt32(path.count)) > 0 else { continue }
        let name = URL(fileURLWithPath: String(decoding: path.prefix { $0 != 0 }.map { UInt8(bitPattern: $0) }, as: UTF8.self)).lastPathComponent
        if name.hasPrefix("com.apple.WebKit.") {
            group.insert(pid)
            hasWebContent = hasWebContent || name.hasPrefix("com.apple.WebKit.WebContent")
        }
    }
    guard hasWebContent else { throw Failure("no WebContent process attributed to measurement PID \(appPID)") }
    return group
}

func launch(_ url: URL, state: String) async throws -> NSRunningApplication {
    let configuration = NSWorkspace.OpenConfiguration()
    configuration.createsNewApplicationInstance = true
    configuration.activates = true
    configuration.environment = [
        "VZCTL_STATE_DIR": state,
        "VZCTL_API_LISTEN": "unix:\(state)/api.sock",
    ]
    return try await NSWorkspace.shared.openApplication(at: url, configuration: configuration)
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

// Previously rendered rows cannot satisfy the post-restart check.
func verifyRestart(ui: UI, lab: URL, project: String, vm: String) throws {
    let before = try latestServerIndex(lab: lab)
    let script = URL(fileURLWithPath: #filePath).deletingLastPathComponent().appendingPathComponent("lab.sh")
    _ = try command(script, ["restart", lab.path])
    var how = "automatisch"
    let resumed: Int
    do {
        resumed = try ui.logNumber(after: before + 20, seconds: 8)
    } catch {
        how = "Logansicht erneut geöffnet"
        try ui.press(ui.link("/env", query: project))
        try ui.route("/env")
        try ui.press(ui.link(vm + "/logs", query: "native-app-lab"))
        try ui.route(vm + "/logs")
        resumed = try ui.logNumber(after: before + 20)
    }
    let continued = try ui.logNumber(after: max(resumed + 40, try latestServerIndex(lab: lab)))
    FileHandle.standardError.write(Data("Reconnect: \(how), vor Restart \(before), danach \(resumed) → \(continued)\n".utf8))
}

func measure(app: URL, lab: URL, run: Int, lastRun: Bool) async throws {
    let start = ProcessInfo.processInfo.systemUptime
    let instance = try await launch(app, state: lab.appendingPathComponent("state").path)
    defer { instance.terminate() }
    let pid = instance.processIdentifier
    let ui = UI(root: AXUIElementCreateApplication(pid))
    // Ask only this instance's web view to publish its accessibility tree.
    AXUIElementSetAttributeValue(ui.root, "AXEnhancedUserInterface" as CFString, kCFBooleanTrue)
    try ui.press(ui.link("/vms"))
    try ui.route("/vms")
    let vm = "/vms/edge-dmz/host"
    _ = try ui.link(vm)
    let ready = ProcessInfo.processInfo.systemUptime - start
    let group = try appGroup(pid)
    let memory = try group.map { try usage($0).footprint }.reduce(0, +)

    let project = lab.appendingPathComponent("project/edge-dmz").path
    try ui.press(ui.link("/env", query: project))
    try ui.route("/env")
    try ui.press(ui.link(vm))
    try ui.route(vm)
    // The project sidebar lists streams discovered from the stack inventory.
    try ui.press(ui.link("/env", query: project))
    try ui.route("/env")
    try ui.press(ui.link(vm + "/logs", query: "native-app-lab"))
    try ui.route(vm + "/logs")
    _ = try ui.logNumber(after: 0)
    let first = try ui.logNumber(after: latestServerIndex(lab: lab))
    let beforeGroup = try appGroup(pid)
    let before = try beforeGroup.map { try usage($0).cpu }.reduce(0, +)
    let wallStart = ProcessInfo.processInfo.systemUptime
    try await Task.sleep(nanoseconds: 10_000_000_000)
    let wall = ProcessInfo.processInfo.systemUptime - wallStart
    let after = try beforeGroup.map { try usage($0).cpu }.reduce(0, +)
    guard try appGroup(pid) == beforeGroup else { throw Failure("WebKit process group changed during sample") }
    // Virtualized lists expose overlapping windows. Demand visible forward progress.
    let last = try ui.logNumber(after: first + 100)
    var timebase = mach_timebase_info_data_t()
    mach_timebase_info(&timebase)
    let cpuSeconds = Double(after - before) * Double(timebase.numer) / Double(timebase.denom) / 1e9
    print(String(format: "%d,%.0f,%.2f,%.2f,%d,%d,%d", run, ready * 1000, Double(memory) / 1048576,
                 100 * cpuSeconds / wall, group.count - 1, first, last))
    fflush(stdout)
    if lastRun { try verifyRestart(ui: ui, lab: lab, project: project, vm: vm) }
    guard instance.terminate() else { throw Failure("could not close measurement instance") }
    for _ in 0..<100 {
        if instance.isTerminated { return }
        try await Task.sleep(nanoseconds: 50_000_000)
    }
    throw Failure("measurement instance did not exit")
}

func main() async throws {
    guard CommandLine.arguments.count == 4, let runs = Int(CommandLine.arguments[3]), runs > 0 else {
        throw Failure("usage: measure /path/to/measurement.app /tmp/vzn-XXXXXX RUNS")
    }
    let app = URL(fileURLWithPath: CommandLine.arguments[1]).standardizedFileURL
    let lab = URL(fileURLWithPath: CommandLine.arguments[2]).standardizedFileURL
    let marker = try String(contentsOf: lab.appendingPathComponent(".vzctl-native-app-lab"), encoding: .utf8)
    guard marker.trimmingCharacters(in: .whitespacesAndNewlines) == lab.path,
          Bundle(url: app)?.bundleIdentifier == "dev.vzctl.ui.measurement" else {
        throw Failure("use the dedicated lab and measurement bundle")
    }
    guard AXIsProcessTrusted() else { throw Failure("Accessibility permission is required for the measurement tool") }
    print("run,ready_ms,footprint_mib,log_cpu_percent,webkit_count,first_visible_log,last_visible_log")
    for run in 1...runs { try await measure(app: app, lab: lab, run: run, lastRun: run == runs) }
}

do { try await main() } catch {
    FileHandle.standardError.write(Data("measure: \(error.localizedDescription)\n".utf8))
    exit(1)
}
