import Foundation
import SupervisorKit
import Testing

// The process fixture checks SIGTERM. A real guest can additionally attest its own shutdown.
private func verifyGuestShutdown(in lab: URL, during replace: () async throws -> Void) async throws {
    guard let runID = ProcessInfo.processInfo.environment["VZCTL_NATIVE_SHUTDOWN_RUN_ID"] else {
        try await replace()
        return
    }
    let compactUUID = runID.wholeMatch(of: /[0-9a-f]{32}/) != nil
    try #require(compactUUID || UUID(uuidString: runID)?.uuidString.lowercased() == runID, "Expected a lowercase run UUID")
    let logs = try FileManager.default.contentsOfDirectory(at: lab.appending(path: "logs"), includingPropertiesForKeys: nil)
    let serialLogs = logs.filter { $0.lastPathComponent.wholeMatch(of: /solo-[0-9a-f]{1,16}\.serial\.log/) != nil }
    try #require(serialLogs.count == 1, "Expected one private serial log for solo")
    let file = try FileHandle(forReadingFrom: serialLogs[0])
    defer { try? file.close() }

    func linesToEnd() throws -> [Substring] {
        let data = try file.readToEnd() ?? Data()
        return String(decoding: data, as: UTF8.self).split(whereSeparator: \.isNewline)
    }
    // getty can leave its prompt before a marker on the same line.
    let previous = try linesToEnd()
    let ready = "VZLAB-READY \(runID) "
    let bootIDs = Set(previous.compactMap { line -> String? in
        guard let marker = line.range(of: ready, options: .backwards) else { return nil }
        let fields = line[marker.upperBound...].split(whereSeparator: \.isWhitespace)
        guard fields.count == 2, fields[1] == "systemd" else { return nil }
        let bootID = String(fields[0])
        return UUID(uuidString: bootID)?.uuidString.lowercased() == bootID ? bootID : nil
    })
    try #require(bootIDs.count == 1, "Expected one ready Linux boot ID for run \(runID)")
    let bootID = try #require(bootIDs.first)
    let poweroff = "VZLAB-OFF \(runID) \(bootID)"
    try #require(!previous.contains { $0.hasSuffix(poweroff) }, "Guest poweroff marker predates replacement")
    let offset = try file.offset()

    try await replace()

    try file.seek(toOffset: offset)
    let appended = try linesToEnd()
    try #require(appended.contains { $0.hasSuffix(poweroff) }, "Missing guest poweroff marker for boot \(bootID)")
}

@Test(.enabled(if: ProcessInfo.processInfo.environment["VZCTL_NATIVE_REPLACEMENT_LAB"] != nil))
func replaceRunningStandaloneInLab() async throws {
    let raw = try #require(ProcessInfo.processInfo.environment["VZCTL_NATIVE_REPLACEMENT_LAB"])
    let lab = URL(fileURLWithPath: raw).resolvingSymlinksInPath()
    let tempRoot = URL(fileURLWithPath: "/tmp").resolvingSymlinksInPath()
    try #require(lab.deletingLastPathComponent().path == tempRoot.path && lab.lastPathComponent.hasPrefix("vzn-"))
    let marker = try String(contentsOf: lab.appending(path: ".vzctl-native-app-lab"), encoding: .utf8)
    try #require(URL(fileURLWithPath: marker.trimmingCharacters(in: .newlines)).resolvingSymlinksInPath().path == lab.path)
    let state = lab.appending(path: "state")
    let endpoint = try SupervisorEndpoint.resolve(environment: [
        "VZCTL_STATE_DIR": state.path, "VZCTL_API_LISTEN": "unix:" + state.appending(path: "api.sock").path,
    ])
    let api = SupervisorClient(endpoint: endpoint)
    let original = try await api.inspectVM("solo")
    try #require(original.vm.state == "running")
    let instanceID = try #require(original.instanceID)
    var fields = VMEditFields()
    let image = try String(contentsOf: lab.appending(path: "two.path"), encoding: .utf8)
        .trimmingCharacters(in: .newlines)
    fields.from = image
    fields.cpus = 3
    let replacementBase = try URL(fileURLWithPath: image).resourceValues(forKeys: [.fileSizeKey])
    let baseBytes = try #require(replacementBase.fileSize)
    try #require(baseBytes > 0)
    fields.diskGib = 1 + (baseBytes - 1) / (1024 * 1024 * 1024)
    fields.memory = "1536"
    try await verifyGuestShutdown(in: lab) {
        _ = try await api.editVM(.replace, id: "solo", stack: nil, fields: fields, present: true, expectedInstanceID: instanceID)
    }
    let replaced = try await api.inspectVM("solo")
    #expect(replaced.vm.state == "stopped" && replaced.cpus == 3 && replaced.memoryMiB == 1536)
    #expect(try #require(replaced.instanceID) != instanceID)
}
