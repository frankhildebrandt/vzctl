import Foundation
import Synchronization
import Testing
@testable import SupervisorKit

private struct WaitExpired: Error {}

private func eventually(_ condition: () -> Bool) async throws {
    let clock = ContinuousClock()
    let deadline = clock.now + .seconds(2)
    while !condition() {
        guard clock.now < deadline else { throw WaitExpired() }
        try await Task.sleep(for: .milliseconds(5))
    }
}

@Test func fragmentedEventStreamDecodesUTF8AndIgnoresKeepalive() async throws {
    let fixture = try WireFixture { _, _ in
        let scalar = Array("ü".utf8)
        return .events([
            Data(": keep".utf8),
            Data("alive\r".utf8),
            Data("\n\r\nid: 21\r\nevent: update\r\ndata: gr".utf8) + Data([scalar[0]]),
            Data([scalar[1]]) + Data("n\r\ndata: line two\r\n\r".utf8),
            Data("\nevent: done\ndata: succeeded\n\n".utf8),
        ], idle: true)
    }
    defer { fixture.close() }
    let client = SupervisorClient(endpoint: try .resolve(environment: fixture.environment))
    let snapshots = Mutex(0)
    let events = Mutex<[SupervisorEvent]>([])
    try await client.subscribe(path: "/v1/jobs/test/log", onSnapshot: {
        snapshots.withLock { $0 += 1 }
    }, onEvent: { event in events.withLock { $0.append(event) } })
    #expect(snapshots.withLock { $0 } == 1)
    let received = events.withLock { $0 }
    #expect(received.map(\.type) == ["update", "done"])
    #expect(received.map(\.data) == ["grün\nline two", "succeeded"])
    #expect(received.map(\.id) == ["21", "21"])
    try await eventually { fixture.peerCloses == 1 }
    #expect(fixture.requests.count == 1)
}

@Test func reconnectionReloadsSnapshotBeforeDeliveringNewEvents() async throws {
    let fixture = try WireFixture { request, attempt in
        if request.path == "/v1/jobs/demo" { return .http(200, "snapshot-\(attempt)", mime: "text/plain") }
        if attempt == 1 {
            // Complete first event and a truncated frame at peer shutdown.
            return .events([Data("data: first\n\ndata: truncated".utf8)])
        }
        return .events([Data("data: second\n\nevent: done\ndata: succeeded\n\n".utf8)])
    }
    defer { fixture.close() }
    let client = SupervisorClient(endpoint: try .resolve(environment: fixture.environment))
    let callbacks = Mutex<[String]>([])
    try await client.subscribe(path: "/v1/jobs/demo/log", onSnapshot: {
        guard case .text(let snapshot) = try await client.request(path: "/v1/jobs/demo") else {
            Issue.record("Missing snapshot")
            return
        }
        callbacks.withLock { $0.append(snapshot) }
    }, onEvent: { event in callbacks.withLock { $0.append(event.data) } })
    #expect(callbacks.withLock { $0 } == ["snapshot-1", "first", "snapshot-2", "second", "succeeded"])
    #expect(fixture.requests.map(\.path) == ["/v1/jobs/demo/log", "/v1/jobs/demo", "/v1/jobs/demo/log", "/v1/jobs/demo"])
}

@Test func repeatedEOFStopsAfterBoundedReconnects() async throws {
    let fixture = try WireFixture { _, _ in .events([Data(": keepalive\n\n".utf8)]) }
    defer { fixture.close() }
    let client = SupervisorClient(endpoint: try .resolve(environment: fixture.environment))
    await #expect(throws: (any Error).self) {
        try await client.subscribe(path: "/v1/events", onSnapshot: {}, onEvent: { _ in
            Issue.record("Keepalives must not be delivered as events")
        })
    }
    #expect(fixture.requests.count == 3)
}

@Test func cancellingQuietSubscriptionClosesItsSocket() async throws {
    let fixture = try WireFixture { _, _ in .events(idle: true) }
    defer { fixture.close() }
    let client = SupervisorClient(endpoint: try .resolve(environment: fixture.environment))
    let snapshots = Mutex(0)
    let task = Task {
        try await client.subscribe(path: "/v1/events", onSnapshot: {
            snapshots.withLock { $0 += 1 }
        }, onEvent: { _ in Issue.record("Server did not send any events") })
    }
    defer { task.cancel() }
    try await eventually { snapshots.withLock { $0 } == 1 }
    task.cancel()
    // Assert a FIN/reset on the wire, so cancelling only the consumer cannot pass.
    try await eventually { fixture.peerCloses == 1 }
    switch await task.result {
    case .failure(let error): #expect(error is CancellationError)
    case .success: Issue.record("Expected subscription cancellation")
    }
    #expect(fixture.requests.count == 1)
}

@Test(.timeLimit(.minutes(1)), arguments: [false, true])
func eventBurstBacksUpWhileSnapshotIsLoading(cancel: Bool) async throws {
    let padding = String(repeating: "x", count: 16_384)
    let frames = (0..<96).map { Data("data: \($0)-\(padding)\n\n".utf8) }
    let fixture = try WireFixture { _, _ in
        .events(frames + [Data("event: done\ndata: succeeded\n\n".utf8)])
    }
    defer { fixture.close() }
    let client = SupervisorClient(endpoint: try .resolve(environment: fixture.environment))
    let snapshots = Mutex(0)
    let received = Mutex<[String]>([])
    let task = Task {
        try await client.subscribe(path: "/v1/events", onSnapshot: {
            snapshots.withLock { $0 += 1 }
            // The producer sends more than the transport buffer can hold
            // before the snapshot callback lets event consumption start.
            try await Task.sleep(for: .seconds(cancel ? 10 : 2))
        }, onEvent: { event in received.withLock { $0.append(event.data) } })
    }
    defer { task.cancel() }
    try await eventually { snapshots.withLock { $0 } == 1 }
    if cancel {
        try await Task.sleep(for: .seconds(2))
        task.cancel()
        await #expect(throws: CancellationError.self) { try await task.value }
        #expect(received.withLock { $0.isEmpty })
    } else {
        try await task.value
        #expect(received.withLock { $0 } == (0..<96).map { "\($0)-\(padding)" } + ["succeeded"])
    }
    #expect(snapshots.withLock { $0 } == 1)
    #expect(fixture.requests.count == 1)
}
