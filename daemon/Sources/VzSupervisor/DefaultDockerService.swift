import Foundation
import VzDaemonKit

/// Keeps `vzctl docker default serve` running: the Mac's `docker.sock` and the
/// published ports of the default Docker VM. The child ends when its stdin
/// closes, so it never outlives the supervisor, even after a crash.
final class DefaultDockerService: @unchecked Sendable {
    struct Command: Sendable {
        let executable: String
        let arguments: [String]
        let environment: [String: String]
    }

    private let lock = NSLock()
    private let queue = DispatchQueue(label: "vzctl.default-docker.service")
    private let restartDelay: TimeInterval
    private let command: @Sendable () throws -> Command
    private var child: (process: Process, input: Pipe)?
    private var stopped = false

    init(restartDelay: TimeInterval = 5, command: @escaping @Sendable () throws -> Command) {
        self.restartDelay = restartDelay
        self.command = command
    }

    convenience init(stateDirectory: URL) {
        self.init {
            Command(
                executable: try RestJobRunner(stateDirectory: stateDirectory).resolveVzctl(),
                arguments: ["docker", "default", "serve"],
                environment: RestJobRunner.jobEnvironment(stateDirectory: stateDirectory)
            )
        }
    }

    func start() {
        queue.async { [self] in launch() }
    }

    /// Asks the child to end and waits briefly, so its ports are free again.
    func stop() {
        let running = lock.withLock { () -> (process: Process, input: Pipe)? in
            stopped = true
            defer { child = nil }
            return child
        }
        guard let running else { return }
        try? running.input.fileHandleForWriting.close()
        let deadline = Date().addingTimeInterval(3)
        while running.process.isRunning, Date() < deadline { usleep(20_000) }
        if running.process.isRunning { running.process.terminate() }
    }

    private func launch() {
        lock.withLock {
            guard !stopped, child == nil else { return }
            do {
                child = try spawn(command())
            } catch {
                DaemonLog.error("default Docker service: \(error)")
                scheduleRestart()
            }
        }
    }

    private func spawn(_ command: Command) throws -> (process: Process, input: Pipe) {
        let process = Process()
        let input = Pipe()
        process.executableURL = URL(fileURLWithPath: command.executable)
        process.arguments = command.arguments
        process.environment = command.environment
        process.standardInput = input
        process.terminationHandler = { [weak self] _ in self?.childEnded() }
        try process.run()
        return (process, input)
    }

    private func childEnded() {
        lock.withLock {
            child = nil
            scheduleRestart()
        }
    }

    private func scheduleRestart() {
        guard !stopped else { return }
        queue.asyncAfter(deadline: .now() + restartDelay) { [weak self] in self?.launch() }
    }
}
