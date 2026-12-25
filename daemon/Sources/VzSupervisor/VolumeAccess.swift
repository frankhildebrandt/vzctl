import Darwin
import Foundation
import Synchronization

/// Whether this process may use files on an external volume. The first access
/// makes macOS ask the user, and it holds that `open` back until the answer.
enum VolumeAccess {
    enum Answer { case granted, denied, waiting }

    /// Opens `path` on a thread of its own, because nothing can interrupt it.
    /// The thread outlives a timeout, so the question stays on the screen.
    static func ask(for path: String, timeout: TimeInterval = 5) -> Answer {
        let answered = DispatchSemaphore(value: 0)
        let answer = Shared()
        Thread.detachNewThread {
            answer.value.withLock { $0 = awaitAnswer(for: path) }
            answered.signal()
        }
        guard answered.wait(timeout: .now() + timeout) == .success else { return .waiting }
        return answer.value.withLock { $0 }
    }

    /// Returns once macOS let the access through or refused it.
    @discardableResult
    static func awaitAnswer(for path: String) -> Answer {
        let descriptor = open(path, O_RDONLY | O_CLOEXEC)
        guard descriptor < 0 else {
            close(descriptor)
            return .granted
        }
        return errno == EPERM || errno == EACCES ? .denied : .granted
    }

    private final class Shared: Sendable {
        let value = Mutex(Answer.waiting)
    }
}
