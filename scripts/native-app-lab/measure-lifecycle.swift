// Shared assertions for the hosted AX run and the windowless REST probe.
import ApplicationServices
import Foundation

private func snapshot(_ directory: URL) throws -> [String: Data] {
    var files: [String: Data] = [:]
    for name in try FileManager.default.subpathsOfDirectory(atPath: directory.path) {
        let url = directory.appendingPathComponent(name)
        if try url.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile == true {
            files[name] = try Data(contentsOf: url)
        }
    }
    return files
}

private func waitUntil(_ name: String, _ condition: () throws -> Bool) throws {
    let deadline = ProcessInfo.processInfo.systemUptime + 25
    repeat {
        if try condition() { return }
        Thread.sleep(forTimeInterval: 0.1)
    } while ProcessInfo.processInfo.systemUptime < deadline
    throw Failure("Timeout: " + name)
}

private extension WindowUI {
    func label(_ text: String) throws {
        _ = try waitFor(text) { find(in: root) { hasLabel($0, text) } }
    }

    func confirmLifecycle(_ action: String, previousIDs: Set<String>, beforeConfirm: () throws -> Void) throws -> String {
        let title = action == "purge" ? "Stack entfernen …" : action.capitalized
        try press("stack." + action)
        let expected = action == "purge" ? "Endgültig entfernen" : title
        let sheet = try confirmationSheet(title: title + " · cycle", runLabel: expected)
        try beforeConfirm()
        let run = try waitFor("enabled confirmation " + expected) {
            find(in: sheet.root) {
                read($0, kAXIdentifierAttribute) as? String == "stack.confirm.run" && read($0, kAXEnabledAttribute) as? Bool == true
            }
        }
        // A dismissing sheet may disappear before AXPress returns. Never retry a mutation.
        let result = AXUIElementPerformAction(run, kAXPressAction as CFString)
        guard result == .success || result == .cannotComplete else { throw Failure("Could not confirm " + title) }
        let prefix = "Job-ID · "
        var jobID = ""
        _ = try waitFor("new job for " + action) {
            find(in: root) { node in
                guard read(node, kAXIdentifierAttribute) as? String == "stack.job-id",
                      let value = read(node, kAXValueAttribute) as? String, value.hasPrefix(prefix) else { return false }
                jobID = String(value.dropFirst(prefix.count))
                return UUID(uuidString: jobID) != nil && !previousIDs.contains(jobID)
            }
        }
        try label("Auftrag · " + title)
        return jobID
    }
}

func checkLifecycle(_ ui: WindowUI?, lab: URL) throws {
    let base = lab.resolvingSymlinksInPath()
    let projects = base.appendingPathComponent("project")
    let bundles = base.appendingPathComponent("state/vms")
    let vm = "cycle/web"
    let project = lab.appendingPathComponent("project/cycle")
    let originalProjects = try snapshot(projects)
    let originalVMs = try snapshot(bundles)
    for id in [vm, "edge-dmz/web", "cycle/unmanaged"] {
        guard originalVMs[id + "/vm.json"] != nil, originalVMs[id + "/disk.raw"] != nil else { throw Failure("Missing " + id) }
    }
    func rest(_ path: String, body: String? = nil) throws -> [String: Any] {
        var args = ["-q", "-fsS", "--noproxy", "*", "--unix-socket", base.appendingPathComponent("state/api.sock").path, "--max-time", "10"]
        if let body { args += ["-H", "Content-Type: application/json", "--data", body] }
        let data = try command(URL(fileURLWithPath: "/usr/bin/curl"), args + ["http://localhost/v1/" + path])
        guard let json = try JSONSerialization.jsonObject(with: data) as? [String: Any] else { throw Failure("Invalid REST response for " + path) }
        return json
    }
    func inventory(_ targetState: String?) throws {
        guard let rows = try rest("vms")["vms"] as? [[String: Any]] else { throw Failure("Invalid VM inventory") }
        var expected = ["cycle/unmanaged": "stopped", "edge-dmz/web": "stopped"]
        expected[vm] = targetState
        var actual: [String: String] = [:]
        for row in rows {
            guard let id = row["id"] as? String, let state = row["state"] as? String, actual[id] == nil else {
                throw Failure("Invalid or duplicate VM: " + row.description)
            }
            actual[id] = state
        }
        guard actual == expected else { throw Failure("Unexpected VM inventory: " + actual.description) }
    }

    let registry = try rest("stacks")["stacks"] as? [[String: String]]
    guard let registry, Set(registry.compactMap { $0["id"] }) == ["edge-dmz", "cycle"] else { throw Failure("Expected two registered projects") }
    try inventory("stopped")
    try ui?.press("workspace.project.cycle")
    try ui?.expectStackPhase("Gestoppt")

    var standIn: Process?
    defer {
        if let standIn, standIn.isRunning { standIn.terminate(); standIn.waitUntilExit() }
    }
    var ids = Set<String>()
    var expectedCalls: [[String]] = []
    func verifyArguments() throws {
        let lines = try Data(contentsOf: base.appendingPathComponent("lifecycle-argv.jsonl")).split(separator: 10)
        let calls = try lines.map { try JSONDecoder().decode([String].self, from: Data($0)) }
        guard calls == expectedCalls else { throw Failure("Unexpected worker calls: " + calls.description) }
    }
    for action in ["up", "down", "up", "purge"] {
        let route = action == "purge" ? "down" : action
        let up = action == "up"
        if up {
            let process = Process()
            process.executableURL = URL(fileURLWithPath: "/bin/sleep")
            process.arguments = ["300"]
            try process.run()
            standIn = process
            try String(process.processIdentifier).write(to: base.appendingPathComponent("stand-in.pid"), atomically: true, encoding: .utf8)
        }
        var planID: String?
        if action == "purge" {
            let plan = try rest("stacks/cycle/purge-plan")
            guard plan["dry_run"] as? Bool == true, plan["executable"] as? Bool == true,
                  let id = plan["plan_id"] as? String, id.count == 64,
                  let actions = plan["actions"] as? [[String: Any]],
                  actions.contains(where: { $0["action"] as? String == "delete" && $0["kind"] as? String == "disk"
                      && $0["vm_id"] as? String == vm && $0["instance_id"] as? String == "lab-" + vm }),
                  try snapshot(projects) == originalProjects, try snapshot(bundles) == originalVMs,
                  standIn?.isRunning == true else { throw Failure("Invalid or mutating preview: " + plan.description) }
            planID = id
            try verifyArguments()
        }
        let jobID: String
        if let ui {
            jobID = try ui.confirmLifecycle(action, previousIDs: ids, beforeConfirm: verifyArguments)
        } else {
            let response = try rest("stacks/cycle/" + action, body: planID.map { "{\"planId\":\"\($0)\"}" } ?? "{}")
            guard let id = response["jobId"] as? String, UUID(uuidString: id) != nil else { throw Failure("No job for " + action) }
            jobID = id
        }
        guard ids.insert(jobID).inserted else { throw Failure("Reused job " + jobID) }
        try waitUntil("job " + jobID) {
            let job = try rest("jobs/" + jobID)
            guard job["jobId"] as? String == jobID, job["kind"] as? String == "stack." + route,
                  job["status"] as? String != "failed" else { throw Failure("Wrong or failed job: " + job.description) }
            return job["status"] as? String == "succeeded"
        }
        let phase = up ? "running" : "down"
        let purged = action == "purge"
        try ui?.label("Abgeschlossen")
        try ui?.expectStackPhase(up ? "Läuft" : "Gestoppt")
        try ui?.label(up ? "1 von 1 VMs aktiv" : "0 von 1 VMs aktiv")
        try waitUntil("stack phase after " + action) {
            let status = try rest("stacks/cycle/status")
            let sections = status["sections"] as? [String: [String: Any]]
            let stack = sections?["stack"]?["data"] as? [String: Any]
            return stack?["project"] as? String == "cycle" && stack?["phase"] as? String == phase
        }

        var signal = ""
        if !up {
            guard let process = standIn else { throw Failure("Missing stand-in for " + action) }
            try waitUntil("stand-in exit") { !process.isRunning }
            guard process.terminationReason == .uncaughtSignal, process.terminationStatus == (purged ? SIGKILL : SIGTERM) else {
                throw Failure("Unexpected stand-in exit: \(process.terminationStatus)")
            }
            signal = " signal=\(process.terminationStatus)"
        }
        let vmState = purged ? nil : (up ? "running" : "stopped")
        try inventory(vmState)
        let retained = purged ? originalVMs.filter { !$0.key.hasPrefix(vm + "/") } : originalVMs
        guard try snapshot(projects) == originalProjects, try snapshot(bundles) == retained,
              !purged || !FileManager.default.fileExists(atPath: bundles.appendingPathComponent(vm).path),
              try rest("stacks")["stacks"] as? [[String: String]] == registry else {
            throw Failure("Unexpected project, registry or bundle change after " + action)
        }
        let argv = [route, "-C", project.path, "--format", "json", "--progress", "plain"]
            + (planID.map { ["--purge", "--plan-id", $0] } ?? [])
        expectedCalls.append(argv)
        try verifyArguments()
        print("lifecycle \(ui == nil ? "REST" : "AX") \(action) job=\(jobID) succeeded argv=\(argv) phase=\(phase) vm=\(vmState ?? "absent")\(signal) files=verified")
    }
}
