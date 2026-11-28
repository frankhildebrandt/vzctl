import Dispatch
import Foundation

/// Fan-out of events to subscribers without blocking the emitter.
///
/// Every subscriber owns a bounded queue and a serial writer. `emit` only enqueues
/// under the lock; slow or stuck consumers overflow their queue and are dropped
/// (their `onDrop` closes the transport) instead of stalling the control plane.
public final class EventFanout: @unchecked Sendable {
    public typealias Deliver = @Sendable (EventEnvelope, Data) -> Bool

    private final class Subscriber: @unchecked Sendable {
        let filter: EventFilter
        let deliver: Deliver
        let onDrop: @Sendable () -> Void
        let queue: DispatchQueue
        var pending = 0
        var closed = false

        init(filter: EventFilter, deliver: @escaping Deliver, onDrop: @escaping @Sendable () -> Void, label: String) {
            self.filter = filter
            self.deliver = deliver
            self.onDrop = onDrop
            queue = DispatchQueue(label: label)
        }
    }

    public let maxPendingPerSubscriber: Int
    private let lock = NSLock()
    private var subscribers: [UUID: Subscriber] = [:]

    public init(maxPendingPerSubscriber: Int = 1_024) {
        self.maxPendingPerSubscriber = max(1, maxPendingPerSubscriber)
    }

    public var count: Int { lock.withLock { subscribers.count } }

    /// `deliver` runs on the subscriber's own serial queue; returning false drops it.
    @discardableResult
    public func add(
        filter: EventFilter,
        onDrop: @escaping @Sendable () -> Void = {},
        deliver: @escaping Deliver
    ) -> UUID {
        let id = UUID()
        let subscriber = Subscriber(
            filter: filter, deliver: deliver, onDrop: onDrop,
            label: "vzctl.events.\(id.uuidString.prefix(8))"
        )
        lock.withLock { subscribers[id] = subscriber }
        return id
    }

    /// Removes the subscriber and waits until an in-flight delivery finished, so the
    /// caller may close the underlying descriptor afterwards.
    public func remove(_ id: UUID) {
        let subscriber = lock.withLock { () -> Subscriber? in
            guard let subscriber = subscribers.removeValue(forKey: id) else { return nil }
            subscriber.closed = true
            return subscriber
        }
        subscriber?.queue.sync {}
    }

    public func hasSubscriber(matching type: String) -> Bool {
        lock.withLock { subscribers.values.contains { $0.filter.matches(type) } }
    }

    public func emit(_ event: EventEnvelope, encoded: Data) {
        var dropped: [Subscriber] = []
        lock.withLock {
            for (id, subscriber) in subscribers where subscriber.filter.matches(event.type) {
                guard subscriber.pending < maxPendingPerSubscriber else {
                    subscriber.closed = true
                    subscribers.removeValue(forKey: id)
                    dropped.append(subscriber)
                    continue
                }
                subscriber.pending += 1
                subscriber.queue.async { [self] in
                    let active = lock.withLock { () -> Bool in
                        subscriber.pending -= 1
                        return !subscriber.closed
                    }
                    guard active else { return }
                    if !subscriber.deliver(event, encoded) {
                        drop(subscriber)
                    }
                }
            }
        }
        for subscriber in dropped { subscriber.onDrop() }
    }

    /// Drops every subscriber (daemon shutdown).
    public func closeAll() {
        let all = lock.withLock { () -> [Subscriber] in
            let all = Array(subscribers.values)
            for subscriber in all { subscriber.closed = true }
            subscribers.removeAll()
            return all
        }
        for subscriber in all { subscriber.onDrop() }
    }

    private func drop(_ subscriber: Subscriber) {
        let removed = lock.withLock { () -> Bool in
            guard let entry = subscribers.first(where: { $0.value === subscriber }) else {
                return false
            }
            subscribers.removeValue(forKey: entry.key)
            subscriber.closed = true
            return true
        }
        if removed { subscriber.onDrop() }
    }
}
