// Lifecycle of one app launched by a lab runner. Never discover a cleanup target by name.
import AppKit
import Darwin

struct LabAppError: LocalizedError {
    let message: String
    init(_ message: String) { self.message = message }
    var errorDescription: String? { message }
}

private func canonical(_ url: URL) -> String {
    url.standardizedFileURL.resolvingSymlinksInPath().path
}

private func processInfo(_ pid: pid_t) throws -> proc_bsdinfo? {
    var info = proc_bsdinfo()
    let size = Int32(MemoryLayout.size(ofValue: info))
    let read = proc_pidinfo(pid, PROC_PIDTBSDINFO, 0, &info, size)
    if read == size { return info }
    if read == 0, errno == ESRCH { return nil }
    throw LabAppError("Cannot verify process \(pid) (errno \(errno))")
}

private func started(_ info: proc_bsdinfo) -> UInt64 { info.pbi_start_tvsec * 1_000_000 + info.pbi_start_tvusec }

private func auditToken(_ pid: pid_t) throws -> audit_token_t {
    var port: mach_port_name_t = 0
    guard task_name_for_pid(mach_task_self_, pid, &port) == KERN_SUCCESS else {
        throw LabAppError("Cannot identify lab PID \(pid) through its task name")
    }
    defer { mach_port_deallocate(mach_task_self_, port) }
    var token = audit_token_t()
    let words = MemoryLayout.size(ofValue: token) / MemoryLayout<integer_t>.size
    var count = mach_msg_type_number_t(words)
    let result = withUnsafeMutablePointer(to: &token) {
        $0.withMemoryRebound(to: integer_t.self, capacity: words) {
            task_info(port, task_flavor_t(TASK_AUDIT_TOKEN), $0, &count)
        }
    }
    guard result == KERN_SUCCESS, count == words else { throw LabAppError("Missing audit token for lab PID \(pid)") }
    return token
}

private func executable(_ pid: pid_t) throws -> String {
    var path = [CChar](repeating: 0, count: Int(MAXPATHLEN))
    guard proc_pidpath(pid, &path, UInt32(path.count)) > 0 else {
        throw LabAppError("Cannot verify executable of PID \(pid) (errno \(errno))")
    }
    return canonical(URL(fileURLWithPath: String(decoding: path.prefix { $0 != 0 }.map { UInt8(bitPattern: $0) }, as: UTF8.self)))
}

/// Snapshot before launch. A returned pre-existing instance can never become ours.
struct LabLaunch {
    let executablePath: String
    private let existing: Set<pid_t>
    private let earliest: UInt64

    init(executable: URL) throws {
        executablePath = canonical(executable)
        var capacity = max(128, Int(proc_listallpids(nil, 0)) + 128)
        while true {
            var pids = [pid_t](repeating: 0, count: capacity)
            let count = pids.withUnsafeMutableBytes { proc_listallpids($0.baseAddress, Int32($0.count)) }
            guard count > 0 else { throw LabAppError("Cannot snapshot PIDs before launching the lab app") }
            if count < capacity { existing = Set(pids.prefix(Int(count))); break }
            capacity *= 2
        }
        var time = timeval()
        gettimeofday(&time, nil)
        earliest = UInt64(time.tv_sec) * 1_000_000 + UInt64(time.tv_usec)
    }

    /// The PID must come directly from this launch's Process or NSWorkspace result.
    func capture(_ pid: pid_t, quit: (() -> Bool)? = nil) throws -> OwnedLabApp {
        guard pid > 1, !existing.contains(pid), let info = try processInfo(pid),
              started(info) >= earliest, info.pbi_uid == getuid() else {
            throw LabAppError("Refusing ownership of PID \(pid) from another launch")
        }
        // A denied task-name lookup must not strand an otherwise verified app.
        // Normal Quit can still succeed. Signalling always requires a valid token.
        guard try executable(pid) == executablePath else { throw LabAppError("Unexpected executable for lab PID \(pid)") }
        let token = try? auditToken(pid)
        guard try executable(pid) == executablePath, let check = try processInfo(pid), started(check) == started(info) else {
            throw LabAppError("PID \(pid) does not match the launched bundle executable")
        }
        return OwnedLabApp(pid: pid, birth: started(info), path: executablePath, token: token, quit: quit)
    }
}

// A terminal interrupt can arrive while LaunchServices is still returning the PID.
// Remember it until ownership is verified. An installed handler (unlike SIG_IGN)
// is reset by exec, so subprocesses keep their normal signal behavior.
private final class LabInterrupt {
    private let lock = NSLock()
    private var cleanup: (() -> Void)?
    private var pending: Int32?
    private var handlers: [(DispatchSourceSignal, Int32, sigaction)] = []

    init() {
        for number in [SIGHUP, SIGINT, SIGTERM] {
            var previous = sigaction()
            var action = sigaction()
            action.__sigaction_u.__sa_handler = { _ in }
            guard sigaction(number, &action, &previous) == 0 else { continue }
            let source = DispatchSource.makeSignalSource(signal: number, queue: .global())
            source.setEventHandler { [weak self] in self?.receive(number) }
            handlers.append((source, number, previous))
            source.resume()
        }
    }

    private func receive(_ number: Int32) {
        lock.lock()
        pending = number
        let close = cleanup
        lock.unlock()
        if let close { close(); exit(128 + number) }
    }

    func attach(_ app: OwnedLabApp) {
        lock.lock()
        cleanup = { [weak app] in app?.closeAfterError() }
        let number = pending
        lock.unlock()
        if let number { receive(number) }
    }

    deinit {
        for (source, number, previous) in handlers {
            source.cancel()
            var restore = previous
            sigaction(number, &restore, nil)
        }
    }
}

final class OwnedLabApp {
    private let pid: pid_t
    private let birth: UInt64
    private let path: String
    private let token: audit_token_t?
    private let quit: (() -> Bool)?
    private var closed = false
    private let closeLock = NSLock()
    private var interrupts: LabInterrupt?

    private func protect(_ interrupts: LabInterrupt) -> Self {
        self.interrupts = interrupts
        interrupts.attach(self)
        return self
    }

    fileprivate init(pid: pid_t, birth: UInt64, path: String, token: audit_token_t?, quit: (() -> Bool)?) {
        self.pid = pid
        self.birth = birth
        self.path = path
        self.token = token
        self.quit = quit
    }

    @MainActor static func open(_ url: URL, configuration: NSWorkspace.OpenConfiguration) async throws -> (NSRunningApplication, OwnedLabApp) {
        guard let binary = Bundle(url: url)?.executableURL, configuration.createsNewApplicationInstance,
              canonical(binary).hasPrefix(canonical(url) + "/Contents/MacOS/") else {
            throw LabAppError("Expected a new instance of the lab bundle")
        }
        let launch = try LabLaunch(executable: binary)
        let interrupts = LabInterrupt()
        let app = try await NSWorkspace.shared.openApplication(at: url, configuration: configuration)
        if let bundle = app.bundleURL, canonical(bundle) != canonical(url) {
            throw LabAppError("LaunchServices returned a different bundle (PID \(app.processIdentifier))")
        }
        let owned = try launch.capture(app.processIdentifier) { app.terminate() }.protect(interrupts)
        // The kernel executable proves ownership even if LaunchServices loses
        // the bundle record halfway through launch. Clean that verified PID.
        guard app.bundleURL != nil else {
            try owned.close()
            throw LabAppError("LaunchServices lost the lab bundle during launch")
        }
        return (app, owned)
    }

    static func start(_ process: Process, executable expected: URL) throws -> OwnedLabApp {
        let launch = try LabLaunch(executable: expected)
        let interrupts = LabInterrupt()
        try process.run()
        let pid = process.processIdentifier
        let childBirth = (try? processInfo(pid)).map(started)
        // sandbox-exec in the WebKit check execs the bundle in the original child PID.
        let deadline = ProcessInfo.processInfo.systemUptime + 3
        while process.isRunning {
            if let app = try? launch.capture(pid) {
                return app.protect(interrupts)
            }
            if ProcessInfo.processInfo.systemUptime >= deadline { break }
            Thread.sleep(forTimeInterval: 0.02)
        }
        let failure = "Could not verify launched child PID \(pid) at \(launch.executablePath)"
        do {
            try withExtendedLifetime(interrupts) { try reapFailedStart(process, birth: childBirth) }
        } catch {
            throw LabAppError("\(failure). Cleanup failed: \(error.localizedDescription)")
        }
        throw LabAppError(failure)
    }

    private static func reapFailedStart(_ process: Process, birth: UInt64?) throws {
        let pid = process.processIdentifier
        var signalError: Error?
        for number in [SIGTERM, SIGKILL] where process.isRunning {
            do {
                // exec can change the audit token while keeping this child's birth time.
                // Bind each signal to its current token, then recheck direct parentage and birth.
                var token = try auditToken(pid)
                guard process.isRunning else { break }
                guard let birth, let info = try processInfo(pid), started(info) == birth,
                      info.pbi_ppid == getpid(), info.pbi_uid == getuid() else {
                    throw LabAppError("Cannot confirm direct child PID \(pid)")
                }
                let result = proc_signal_with_audittoken(&token, number)
                guard result == 0 else { throw LabAppError("Signal \(number) failed for child PID \(pid) (\(result))") }
                signalError = nil
            } catch {
                // The child may already be exiting during lookup or delivery.
                signalError = error
            }
            let deadline = ProcessInfo.processInfo.systemUptime + 1
            while process.isRunning, ProcessInfo.processInfo.systemUptime < deadline {
                Thread.sleep(forTimeInterval: 0.02)
            }
        }
        guard !process.isRunning else { throw signalError ?? LabAppError("Child PID \(pid) is still running") }
        process.waitUntilExit()
    }

    private func exited() throws -> Bool {
        guard let info = try processInfo(pid) else { return true }
        return started(info) != birth || info.pbi_status == SZOMB
    }

    private func waitForExit(_ seconds: TimeInterval) throws -> Bool {
        let deadline = ProcessInfo.processInfo.systemUptime + seconds
        repeat {
            if try exited() { return true }
            Thread.sleep(forTimeInterval: 0.05)
        } while ProcessInfo.processInfo.systemUptime < deadline
        return try exited()
    }

    private func matchesExecutable() throws -> Bool {
        if try exited() { return false }
        do {
            guard try executable(pid) == path else { throw LabAppError("Executable changed for lab PID \(pid)") }
        } catch {
            if try exited() { return false }
            throw error
        }
        // Recheck the birth time after reading the path.
        return try !exited()
    }

    func close(grace: TimeInterval = 2, signalWait: TimeInterval = 3, requireNormalQuit: Bool = false) throws {
        closeLock.lock()
        defer { closeLock.unlock() }
        guard !closed else { return }
        // Hold the AppKit instance before the last identity check. It cannot
        // become a different NSRunningApplication if this PID is recycled.
        let requestQuit = quit ?? { [app = NSRunningApplication(processIdentifier: pid)] in app?.terminate() ?? false }
        if try matchesExecutable() {
            let accepted = requestQuit()
            if requireNormalQuit && !accepted { throw LabAppError("Normal Quit refused for lab PID \(pid)") }
            if try !waitForExit(grace) {
                if requireNormalQuit { throw LabAppError("Lab PID \(pid) did not exit after normal Quit") }
                try sendTermAndWait(signalWait)
            }
        } else if requireNormalQuit {
            throw LabAppError("Lab PID \(pid) exited before normal Quit")
        }
        closed = true
        interrupts = nil
    }

    private func sendTermAndWait(_ seconds: TimeInterval) throws {
        do {
            var captured = try token ?? auditToken(pid)
            guard try matchesExecutable() else { return }
            // The kernel checks the PID version as part of signalling, even if the PID was reused.
            let result = proc_signal_with_audittoken(&captured, SIGTERM)
            guard result == 0 else { throw LabAppError("SIGTERM failed for lab PID \(pid) (\(result))") }
        } catch {
            if try exited() { return }
            throw error
        }
        guard try waitForExit(seconds) else { throw LabAppError("Lab PID \(pid) is still running after SIGTERM: \(path)") }
        FileHandle.standardError.write(Data("Lab cleanup: confirmed exit after SIGTERM, PID \(pid)\n".utf8))
    }

    /// The normal path calls throwing close() before the next launch. Run the same
    /// bounded cleanup when an AX assertion throws, preserving the original error.
    func closeAfterError() {
        do { try close() } catch { FileHandle.standardError.write(Data(("Lab cleanup: " + error.localizedDescription + "\n").utf8)) }
    }
}
