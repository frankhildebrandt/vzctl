import Foundation

/// State changes carried inside the JSON data of a /v1/events SSE message.
public struct SupervisorChange: Decodable, Sendable {
    public enum Kind: String, Decodable, Sendable {
        case vmState = "vm.state"
        case applyStarted = "apply.started"
        case applyStep = "apply.step"
        case applyFailed = "apply.failed"
        case applyFinished = "apply.finished"
        case defaultDockerStatus = "docker.default.status.changed"
        case storageStatus = "storage.status.changed"
        case stackRegistry = "stack.registry.changed"
        case sourcesStatusChanged = "stack.sources.status_changed"
        case sourcesUpdateAvailable = "stack.sources.update_available"
        case sourcesUpdateFinished = "stack.sources.update_finished"

        var isStackSources: Bool {
            self == .sourcesStatusChanged || self == .sourcesUpdateAvailable || self == .sourcesUpdateFinished
        }
    }

    public let type: Kind
    public struct Payload: Decodable, Sendable {
        public let vm_id, stack_id, invocation_id: String?
        /// Stack of a `stack.sources.*` event.
        public let stackId: String?
    }
    public let data: Payload
    fileprivate let v: Int

    var affectsInventory: Bool {
        [.vmState, .applyFinished, .applyFailed, .storageStatus, .stackRegistry].contains(type)
    }
}

/// Read the initial snapshot immediately. Each wait then consumes one pending
/// invalidation, or expires when the caller's ordinary polling interval elapses.
@MainActor public final class SupervisorEventSubscription {
    fileprivate let signals = AsyncStream<Void>.makeStream(bufferingPolicy: .bufferingNewest(1))
    fileprivate var remove: (() -> Void)?

    public func waitForRefresh(upTo interval: Duration) async {
        let timer = Task {
            try await Task.sleep(for: interval)
            signal()
        }
        defer { timer.cancel() }
        var iterator = signals.stream.makeAsyncIterator()
        _ = await iterator.next()
    }

    func signal() { signals.continuation.yield(()) }

    public func cancel() {
        signals.continuation.finish()
        remove?()
        remove = nil
    }

    isolated deinit { cancel() }
}

extension SupervisorClient {
    /// Each consumer owns its snapshot and selection. Concurrent clients for the
    /// same endpoint share the wire subscription until the last consumer leaves.
    @MainActor public func subscribeEvents(
        matching: @escaping @MainActor (SupervisorChange) -> Bool
    ) -> SupervisorEventSubscription {
        EventFeed.subscribe(client: self, matching: matching)
    }
}

@MainActor private final class EventFeed {
    private struct Consumer {
        let matches: @MainActor (SupervisorChange) -> Bool
        let signal: AsyncStream<Void>.Continuation
    }

    private static var feeds: [SupervisorEndpoint: EventFeed] = [:]
    private let client: SupervisorClient
    private var consumers: [UUID: Consumer] = [:]
    private var reader: Task<Void, Never>?
    private var pending: Set<UUID> = []
    private var flush: Task<Void, Never>?

    private init(client: SupervisorClient) { self.client = client }

    static func subscribe(client: SupervisorClient, matching: @escaping @MainActor (SupervisorChange) -> Bool)
        -> SupervisorEventSubscription {
        let endpoint = client.transport.endpoint
        let feed = feeds[endpoint] ?? EventFeed(client: client)
        feeds[endpoint] = feed
        let id = UUID()
        let subscription = SupervisorEventSubscription()
        feed.consumers[id] = Consumer(matches: matching, signal: subscription.signals.continuation)
        subscription.remove = { feed.remove(id) }
        feed.startIfNeeded()
        return subscription
    }

    private func remove(_ id: UUID) {
        consumers.removeValue(forKey: id)
        pending.remove(id)
        if consumers.isEmpty {
            flush?.cancel()
            flush = nil
            reader?.cancel()
        }
    }

    private func startIfNeeded() {
        guard reader == nil else { return }
        reader = Task {
            while !Task.isCancelled {
                var retryInterval: Duration = .seconds(2)
                do {
                    try await client.subscribe(path: "/v1/events?filter=apply.*,vm.state,docker.default.*,stack.sources.*,stack.registry.*,storage.*", onSnapshot: {
                        await self.connected()
                    }, onEvent: { event in
                        guard event.type == "message",
                              let change = try? JSONDecoder().decode(SupervisorChange.self, from: Data(event.data.utf8)),
                              change.v == 1 else { return }
                        await self.invalidate(change)
                    })
                } catch {
                    guard !Task.isCancelled else { break }
                    // A missing event route or invalid bearer can change after
                    // a supervisor upgrade. Keep polling snapshots in the meantime.
                    if !SupervisorClient.isTransient(error) { retryInterval = .seconds(30) }
                }
                // The transport already retried short interruptions. Keep attending
                // a longer supervisor restart while there are visible consumers.
                do { try await Task.sleep(for: retryInterval) } catch { break }
            }
            reader = nil
            if consumers.isEmpty { Self.feeds.removeValue(forKey: client.transport.endpoint) }
            else { startIfNeeded() } // Reattached during socket teardown.
        }
    }

    private func connected() {
        guard !Task.isCancelled else { return }
        for consumer in consumers.values { consumer.signal.yield(()) }
    }

    private func invalidate(_ change: SupervisorChange) {
        guard !Task.isCancelled else { return }
        for (id, consumer) in consumers where consumer.matches(change) { pending.insert(id) }
        guard !pending.isEmpty, flush == nil else { return }
        flush = Task {
            do { try await Task.sleep(for: .milliseconds(120)) } catch { return }
            for id in pending { consumers[id]?.signal.yield(()) }
            pending.removeAll(keepingCapacity: true)
            flush = nil
        }
    }
}
