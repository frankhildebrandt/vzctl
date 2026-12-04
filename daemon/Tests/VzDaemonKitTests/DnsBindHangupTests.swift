import Darwin
import Foundation
import Testing
import VzDaemonKit

private final class BundleAnchor {}

/// Locates the `vz-dns-bind` product next to the running test bundle.
private func dnsBindBinary() -> URL? {
    let url = Bundle(for: BundleAnchor.self).bundleURL
        .deletingLastPathComponent()
        .appendingPathComponent("vz-dns-bind")
    return FileManager.default.isExecutableFile(atPath: url.path) ? url : nil
}

/// Connects, sends one request line and hangs up before the helper answers.
private func sendAndHangUp(_ path: String) throws {
    let fd = Darwin.socket(AF_UNIX, SOCK_STREAM, 0)
    guard fd >= 0, var address = SocketIO.unixAddress(path: path) else {
        throw POSIXError(.EINVAL)
    }
    defer { Darwin.close(fd) }
    let connected = withUnsafePointer(to: &address) {
        $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
            Darwin.connect(fd, $0, socklen_t(MemoryLayout<sockaddr_un>.size))
        }
    }
    guard connected == 0 else { throw POSIXError(.ECONNREFUSED) }
    let request = Array("{\"bogus\":true}\n".utf8)
    _ = request.withUnsafeBytes { Darwin.write(fd, $0.baseAddress, $0.count) }
}

/// Waits until `path` accepts connections or the deadline passes.
private func waitForSocket(_ path: String, seconds: TimeInterval = 5) {
    let deadline = Date().addingTimeInterval(seconds)
    while !FileManager.default.fileExists(atPath: path), Date() < deadline {
        Thread.sleep(forTimeInterval: 0.02)
    }
}

@Test(.enabled(if: dnsBindBinary() != nil, "vz-dns-bind product not built"))
func dnsBindSurvivesClientsThatHangUpBeforeTheResponse() throws {
    let binary = try #require(dnsBindBinary())
    let socketPath = "/tmp/vzt-db-\(UUID().uuidString.prefix(8)).sock"
    let process = Process()
    process.executableURL = binary
    process.arguments = ["serve", "--allow-uid", "\(getuid())", "--socket", socketPath]
    process.standardOutput = FileHandle.nullDevice
    process.standardError = FileHandle.nullDevice
    try process.run()
    defer {
        if process.isRunning { process.terminate() }
        process.waitUntilExit()
        unlink(socketPath)
    }
    waitForSocket(socketPath)

    // Regression: a write to a hung-up caller raised SIGPIPE and killed the
    // helper, dropping every privileged listener until launchd restarted it.
    for _ in 0 ..< 3 {
        try sendAndHangUp(socketPath)
        Thread.sleep(forTimeInterval: 0.1)
    }
    Thread.sleep(forTimeInterval: 0.2)
    #expect(process.isRunning)
}
