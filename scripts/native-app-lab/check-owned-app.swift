// Non-graphical lifecycle checks. Compile together with owned-app.swift.
import Foundation
import Darwin

@main private enum VerifyOwnedApp {
    static func checkStartTimeout(_ fixture: URL, ignoringTerm: Bool) throws {
        let control = Process()
        control.executableURL = fixture
        control.arguments = ["--timeout-fixture"]
        control.standardOutput = FileHandle.nullDevice
        try control.run()
        defer { if control.isRunning { control.terminate() }; control.waitUntilExit() }

        let child = Process()
        child.executableURL = URL(fileURLWithPath: "/usr/bin/sandbox-exec")
        let mode = ignoringTerm ? "--timeout-fixture-ignore-term" : "--timeout-fixture"
        child.arguments = ["-p", "(version 1)(allow default)", fixture.path, mode]
        let ready = Pipe()
        child.standardOutput = ready
        defer {
            if child.isRunning {
                child.terminate()
                child.waitUntilExit()
            }
        }
        let expected = URL(fileURLWithPath: "/bin/cat")
        let start = ProcessInfo.processInfo.systemUptime
        do {
            let app = try OwnedLabApp.start(child, executable: expected)
            try app.close()
            throw LabAppError("Captured the mismatched timeout fixture")
        } catch let error as LabAppError {
            guard error.message == "Could not verify launched child PID \(child.processIdentifier) at \(expected.path)" else { throw error }
        }

        guard ProcessInfo.processInfo.systemUptime - start >= 3 else { throw LabAppError("Expected the capture timeout") }
        guard !child.isRunning else { throw LabAppError("Startup timeout left its child running") }
        guard control.isRunning else { throw LabAppError("Startup timeout stopped the control") }
        guard child.terminationReason == .uncaughtSignal, child.terminationStatus == (ignoringTerm ? SIGKILL : SIGTERM) else {
            throw LabAppError("Unexpected termination status for the timeout fixture: \(child.terminationStatus)")
        }
        let marker = ready.fileHandleForReading.readDataToEndOfFile()
        guard String(decoding: marker, as: UTF8.self) == "\(child.processIdentifier)\n",
              waitpid(child.processIdentifier, nil, WNOHANG) == -1, errno == ECHILD else {
            throw LabAppError("Expected the sandbox fixture to start and its child to be reaped")
        }
    }

    static func main() throws {
        if let mode = CommandLine.arguments.last, ["--timeout-fixture", "--timeout-fixture-ignore-term"].contains(mode) {
            if mode == "--timeout-fixture-ignore-term" { signal(SIGTERM, SIG_IGN) }
            print(getpid())
            fflush(stdout)
            Thread.sleep(forTimeInterval: 12)
            return
        }

        if CommandLine.arguments.last == "--ignore-term" {
            signal(SIGTERM, SIG_IGN)
            print("ready")
            fflush(stdout)
            Thread.sleep(forTimeInterval: 1.5)
            return
        }

        if CommandLine.arguments.last == "--interrupt-runner" {
            let process = Process()
            process.executableURL = URL(fileURLWithPath: "/bin/sleep")
            process.arguments = ["10"]
            let app = try OwnedLabApp.start(process, executable: process.executableURL!)
            defer { app.closeAfterError() }
            print(process.processIdentifier)
            fflush(stdout)
            Thread.sleep(forTimeInterval: 12)
            throw LabAppError("Runner did not respond to SIGTERM")
        }

        let current = URL(fileURLWithPath: CommandLine.arguments[0])
        try checkStartTimeout(current, ignoringTerm: false)
        try checkStartTimeout(current, ignoringTerm: true)

        let binary = URL(fileURLWithPath: "/bin/sleep")
        func child(_ seconds: String) throws -> Process {
            let process = Process()
            process.executableURL = binary
            process.arguments = [seconds]
            try process.run()
            return process
        }
        let existing = try child("12")
        defer { if existing.isRunning { existing.terminate() }; existing.waitUntilExit() }
        func mustReject(_ launch: LabLaunch, _ pid: pid_t) throws {
            do {
                _ = try launch.capture(pid) { fatalError("Quit sent to unowned process") }
            } catch is LabAppError { return }
            throw LabAppError("Captured the wrong process")
        }
        try mustReject(LabLaunch(executable: binary), existing.processIdentifier)

        let launch = try LabLaunch(executable: binary)
        let wrongPath = try LabLaunch(executable: URL(fileURLWithPath: "/bin/cat"))
        let second = try child("10")
        defer { if second.isRunning { second.terminate() }; second.waitUntilExit() }
        try mustReject(wrongPath, second.processIdentifier)
        var requests = 0
        let owned = try launch.capture(second.processIdentifier) { requests += 1; return true }
        // A modal window ignores this normal quit request.
        do {
            try owned.close(grace: 0.1, requireNormalQuit: true)
            throw CocoaError(.fileReadUnknown)
        } catch is LabAppError {}
        guard second.isRunning else { throw LabAppError("Strict quit signalled the process") }
        try owned.close(grace: 0.1)
        try owned.close(grace: 0.1)
        second.waitUntilExit()
        guard requests == 2, second.terminationReason == .uncaughtSignal, second.terminationStatus == SIGTERM,
              existing.isRunning else { throw LabAppError("SIGTERM fallback or isolation failed") }

        let normalLaunch = try LabLaunch(executable: binary)
        let normal = try child("10")
        let closeInput = try normalLaunch.capture(normal.processIdentifier) { normal.interrupt(); return true }
        try closeInput.close(requireNormalQuit: true)
        normal.waitUntilExit()
        guard normal.terminationStatus == SIGINT, existing.isRunning else { throw LabAppError("Normal quit changed") }

        let failureLaunch = try LabLaunch(executable: binary)
        let failure = try child("8")
        do {
            let onError = try failureLaunch.capture(failure.processIdentifier) { failure.interrupt(); return true }
            defer { onError.closeAfterError() }
            throw CocoaError(.userCancelled)
        } catch is CocoaError {}
        failure.waitUntilExit()
        guard failure.terminationStatus == SIGINT, existing.isRunning else { throw LabAppError("Failed assertion leaked its child") }

        let ignoring = Process()
        let ignoringLaunch = try LabLaunch(executable: current)
        ignoring.executableURL = current
        ignoring.arguments = ["--ignore-term"]
        let pipe = Pipe()
        ignoring.standardOutput = pipe
        try ignoring.run()
        _ = pipe.fileHandleForReading.availableData
        let stalled = try ignoringLaunch.capture(ignoring.processIdentifier) { false }
        do {
            try stalled.close(grace: 0.05, signalWait: 0.1)
            throw CocoaError(.fileReadUnknown)
        } catch is LabAppError {}
        guard ignoring.isRunning, existing.isRunning else { throw LabAppError("Ignored SIGTERM did not stop the next run") }
        ignoring.waitUntilExit()
        try stalled.close()
        // A terminal interrupt of the runner must also clean its new child.
        let interrupted = Process()
        interrupted.executableURL = current
        interrupted.arguments = ["--interrupt-runner"]
        let childOutput = Pipe()
        interrupted.standardOutput = childOutput
        try interrupted.run()
        let childText = String(decoding: childOutput.fileHandleForReading.availableData, as: UTF8.self)
        guard let childPID = pid_t(childText.trimmingCharacters(in: .newlines)), childPID > 1 else {
            throw LabAppError("Missing signal-test child")
        }
        interrupted.terminate()
        interrupted.waitUntilExit()
        guard interrupted.terminationStatus == 128 + SIGTERM, kill(childPID, 0) < 0, errno == ESRCH,
              existing.isRunning else { throw LabAppError("Interrupted runner left its child alive") }
        print("Offline cleanup passed: startup timeout reaped its sandbox child and preserved the control, normal quit, failed assertion, modal SIGTERM fallback, bounded failure, runner interrupt, pre-existing PID and mismatched path.")
    }
}
