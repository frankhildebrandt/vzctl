import Foundation
import Testing
@testable import SupervisorKit

private let first = SupervisorProject(id: "one", path: "/lab/one", name: "One")
private let second = SupervisorProject(id: "two", path: "/lab/two", name: "Two")
private let firstVM = "one/host"
private let secondVM = "two/host"

private func record(_ index: Int, session: Int = 1) -> GuestLogLine {
    GuestLogLine(text: "line \(index)", index: index, session: session)
}

private actor WindowAPI: ProjectAPI {
    typealias Listener = @Sendable (GuestLogLine) async throws -> Void
    typealias Stream = AsyncThrowingStream<GuestLogLine, Error>
    var inventory = [ProjectVM(id: firstVM, state: "running"), ProjectVM(id: secondVM, state: "running")]
    var reads: [String] = []
    var attempts: [String: Int] = [:]
    private var streams: [String: [UUID: Stream.Continuation]] = [:]
    var page: [GuestLogLine] = []
    private var snapshots: [String: [GuestLogLine]] = [:]
    private var delayed: Set<String> = []
    private var waiting: [String: CheckedContinuation<Void, Never>] = [:]
    private var online = true

    func listProjects() async throws -> [SupervisorProject] { try connected(); return [first, second] }
    func openProject(folder: URL) async throws -> SupervisorProject {
        await pause("open:" + folder.path)
        if folder.path == "/lab/empty" { throw ProjectReadError.invalidFolder }
        return folder.path == first.path ? first : second
    }

    func listVMs(project: SupervisorProject?) async throws -> [ProjectVM] {
        try connected()
        guard let project else { return inventory }
        return inventory.filter { $0.id.hasPrefix(project.id + "/") }
    }

    func inspectVM(_ id: String) async throws -> VMInspection {
        reads.append("inspect:" + id)
        await pause("inspect:" + id)
        try connected()
        guard let vm = inventory.first(where: { $0.id == id && $0.present }) else {
            throw WindowTestFailure("inspect requested for missing VM")
        }
        return VMInspection(vm: vm, journalUnits: ["z.service"])
    }

    func logSources(vmID: String) async throws -> [GuestLogSource] {
        reads.append("sources:" + vmID)
        try connected()
        return [GuestLogSource(name: "main"), GuestLogSource(name: "other")]
    }

    func setPage(_ lines: [GuestLogLine]) { page = lines }

    func olderLogLines(vmID: String, source: String, before: Int) async throws -> [GuestLogLine] {
        let key = "page:\(vmID)/\(source)/\(before)"
        reads.append(key)
        await pause(key)
        reads.append((Task.isCancelled ? "cancelled:" : "returned:") + key)
        return page
    }

    func subscribeLogs(vmID: String, source: String,
                       onDisconnect: @Sendable (any Error) async -> Void,
                       onOpen: @Sendable () async throws -> Void,
                       onLine: Listener) async throws {
        let key = vmID + "/" + source
        attempts[key, default: 0] += 1
        await pause("subscribe:" + key)
        try connected()
        let id = UUID()
        let (stream, continuation) = Stream.makeStream()
        streams[key, default: [:]][id] = continuation
        defer { streams[key]?.removeValue(forKey: id) }
        try await onOpen()
        // Like the publisher's SSE endpoint, each connection replays its tail first.
        for line in snapshots[key] ?? [record(1)] { try await onLine(line) }
        do {
            for try await line in stream {
                await pause("line:" + key)
                try await onLine(line)
            }
            try Task.checkCancellation()
        } catch {
            if !Task.isCancelled { await onDisconnect(error) }
            throw error
        }
    }

    func setInventory(_ rows: [ProjectVM]) { inventory = rows }
    func setSnapshot(_ value: [GuestLogLine], for key: String) { snapshots[key] = value }
    func subscriberCount(_ key: String) -> Int { streams[key]?.count ?? 0 }
    func publish(_ line: GuestLogLine, to key: String) {
        for subscriber in streams[key, default: [:]].values { subscriber.yield(line) }
    }
    func endLogStream(_ key: String, with error: SupervisorProtocolError) {
        for subscriber in streams[key, default: [:]].values { subscriber.finish(throwing: error) }
    }
    func setOnline(_ value: Bool) {
        online = value
        if !value {
            for group in streams.values {
                for subscriber in group.values { subscriber.finish(throwing: SupervisorProtocolError.streamClosed) }
            }
        }
    }
    func delay(_ read: String) { delayed.insert(read) }
    func suspended(_ read: String) -> Bool { waiting[read] != nil }
    func release(_ read: String) { waiting.removeValue(forKey: read)?.resume() }
    private func pause(_ read: String) async {
        if delayed.remove(read) != nil {
            // Deliberately ignores cancellation to mimic a late reply on the wire.
            await withCheckedContinuation { waiting[read] = $0 }
        }
    }
    private func connected() throws {
        if !online { throw SupervisorProtocolError.streamClosed }
    }
}

private struct WindowTestFailure: Error {
    let message: String
    init(_ message: String) { self.message = message }
}

@MainActor private func waitFor(
    _ label: String, _ predicate: @MainActor () async -> Bool
) async throws {
    // Generous: only a failing wait reaches it, and CI runners are slow.
    let deadline = ContinuousClock.now.advanced(by: .seconds(10))
    while !(await predicate()) {
        guard ContinuousClock.now < deadline else { throw WindowTestFailure("Timed out: " + label) }
        try await Task.sleep(for: .milliseconds(5))
    }
}

@MainActor @Test func independentWindowsKeepTheirSelectionsAndStopOnlyTheirOwnStreams() async throws {
    let api = WindowAPI()
    let a = ProjectWindowModel(api: api)
    let b = ProjectWindowModel(api: api)
    defer { a.close(); b.close() }
    a.start(); b.start()
    try await waitFor("global inventory") { a.vms.count == 2 && b.vms.count == 2 }
    a.selectProject(first)
    b.selectProject(second)
    try await waitFor("separate projects") { a.vms.map(\.id) == [firstVM] && b.vms.map(\.id) == [secondVM] }
    a.selectVM(firstVM)
    b.selectVM(secondVM)
    try await waitFor("live in both windows") { a.logState == .ready && b.logState == .ready }
    await api.publish(record(2), to: secondVM + "/main")
    try await waitFor("independent log") { b.lines.last?.index == 2 }
    #expect(a.lines.last?.index == 1)

    let oldLine = "line:" + firstVM + "/main"
    await api.delay(oldLine)
    await api.publish(record(99), to: firstVM + "/main")
    try await waitFor("old line delayed") { await api.suspended(oldLine) }
    a.selectSource("other")
    try await waitFor("new source") { a.logState == .ready }
    await api.release(oldLine)
    try await waitFor("old source disconnected") { await api.subscriberCount(firstVM + "/main") == 0 }
    #expect(a.lines.last?.index == 1)
    #expect(a.selectedSource == "other")
    a.close()
    try await waitFor("closed window disconnected") { await api.subscriberCount(firstVM + "/other") == 0 }
    await api.publish(record(3), to: secondVM + "/main")
    try await waitFor("remaining window still live") { b.lines.last?.index == 3 }
    #expect(a.lines.isEmpty)
    #expect(await api.subscriberCount(secondVM + "/main") == 1)
}

@MainActor @Test func lateRegistrationAndInspectCannotOverrideNavigation() async throws {
    let api = WindowAPI()
    let model = ProjectWindowModel(api: api)
    defer { model.close() }
    model.start()
    try await waitFor("inventory") { model.vms.count == 2 }
    let opening = "open:" + first.path
    await api.delay(opening)
    model.openProject(folder: URL(fileURLWithPath: first.path))
    try await waitFor("open blocked") { await api.suspended(opening) }
    model.selectProject(second)
    await api.release(opening)
    try await waitFor("later project active") { model.inventoryState == .ready && model.vms.first?.id == secondVM }
    #expect(model.selectedProject == second)

    model.selectProject(nil)
    try await waitFor("back to global") { model.vms.count == 2 }
    let inspecting = "inspect:" + firstVM
    await api.delay(inspecting)
    model.selectVM(firstVM)
    try await waitFor("inspect blocked") { await api.suspended(inspecting) }
    model.selectVM(secondVM)
    try await waitFor("next detail ready") { model.logState == .ready }
    await api.release(inspecting)
    model.selectVM(nil)
    try await waitFor("back closes stream") { await api.subscriberCount(secondVM + "/main") == 0 }
    #expect(model.inspection == nil)
    #expect(model.detailState == .idle)
    #expect(model.selectedVMID == nil)
    #expect(!(await api.reads).contains("sources:" + firstVM))
}

@MainActor @Test func rejectedFolderReportsItsErrorAndKeepsTheInventoryLive() async throws {
    let api = WindowAPI()
    let model = ProjectWindowModel(api: api, pollInterval: .milliseconds(20), retryInterval: .milliseconds(15))
    defer { model.close() }
    model.start()
    try await waitFor("inventory") { model.vms.count == 2 }
    var rejection: (any Error)?
    model.openProject(folder: URL(fileURLWithPath: "/lab/empty"), onError: { rejection = $0 })
    try await waitFor("rejection") { rejection != nil }
    #expect(rejection as? ProjectReadError == .invalidFolder)
    await api.setInventory([ProjectVM(id: firstVM, state: "stopped")])
    try await waitFor("inventory still polled") { model.vms.map(\.state) == ["stopped"] && model.inventoryState == .ready }
}

@MainActor @Test func stoppedAndMissingVMsAreNeutralAndCanLaterBecomeReady() async throws {
    let api = WindowAPI()
    await api.setInventory([ProjectVM(id: firstVM, state: "stopped"),
                            ProjectVM(id: secondVM, state: "missing", present: false)])
    let model = ProjectWindowModel(api: api, pollInterval: .milliseconds(35), retryInterval: .milliseconds(15))
    defer { model.close() }
    model.start()
    try await waitFor("inventory") { model.vms.count == 2 }
    model.selectVM(firstVM)
    try await waitFor("stopped") { model.inspection?.vm.state == "stopped" && model.detailState == .ready }
    #expect(model.logState == .idle)
    model.selectVM(secondVM)
    try await waitFor("missing") { model.inspection?.vm.present == false && model.detailState == .ready }
    #expect(!(await api.reads).contains("inspect:" + secondVM))
    #expect(!(await api.reads).contains(where: { $0.hasPrefix("sources:") }))
    await api.setInventory([ProjectVM(id: firstVM, state: "stopped"), ProjectVM(id: secondVM, state: "running")])
    try await waitFor("newly provisioned VM") { model.inspection?.vm.state == "running" && model.logState == .ready }
}

@MainActor @Test func longOutageRecoversWithOneBoundedDeduplicatedLogWindow() async throws {
    let api = WindowAPI()
    let key = firstVM + "/main"
    await api.setSnapshot((1...500).map { record($0) }, for: key)
    let model = ProjectWindowModel(api: api, pollInterval: .seconds(5), retryInterval: .milliseconds(15))
    defer { model.close() }
    model.start()
    model.selectVM(firstVM)
    try await waitFor("first replay") { model.lines.last?.index == 500 }
    #expect(model.lines.first?.index == 101)
    await api.publish(record(2), to: key)
    await api.publish(record(500), to: key)
    await api.publish(record(501), to: key)
    try await waitFor("first live event") { model.lines.last?.index == 501 }
    #expect(model.lines.compactMap(\.index) == Array(102...501))

    await api.setOnline(false)
    try await waitFor("offline and still retrying") {
        if case .offline = model.logState { return await api.attempts[key, default: 0] >= 3 }
        return false
    }
    await api.setSnapshot((201...600).map { record($0) }, for: key)
    await api.setOnline(true)
    try await waitFor("recovery snapshot") { model.logState == .ready && model.lines.last?.index == 600 }
    await api.publish(record(600), to: key)
    await api.publish(record(601), to: key)
    try await waitFor("recovered stream") { model.lines.last?.index == 601 }
    #expect(model.lines.compactMap(\.index) == Array(202...601))
    #expect(await api.subscriberCount(key) == 1)
    // A publisher may restart its own index at zero in a new session.
    await api.publish(record(1, session: 2), to: key)
    try await waitFor("new publisher session") { model.lines.last?.session == 2 }
    #expect(model.lines.count == 400)
}

@MainActor @Test func repeatedGuestLogErrorsAreReportedOnceUntilLiveDeliveryRecovers() async throws {
    let api = WindowAPI()
    let key = firstVM + "/main"
    let reconnect = "subscribe:" + key
    let failure = SupervisorProtocolError.invalidLogEvent
    let model = ProjectWindowModel(api: api, pollInterval: .milliseconds(20), retryInterval: .milliseconds(10))
    var reported: [DiagnosticIssue] = []
    model.reportFailure = { operation, issue in
        if operation == .liveLogs { reported.append(issue) }
    }
    defer { model.close() }
    model.start()
    model.selectVM(firstVM)

    for attempt in 1...3 {
        try await waitFor("subscription started") {
            guard model.logState == .ready else { return false }
            return await api.attempts[key, default: 0] >= attempt
        }
        // A fast reconnect can otherwise replace the failure before this task resumes.
        await api.delay(reconnect)
        await api.endLogStream(key, with: failure)
        try await waitFor("reconnect pending") { await api.suspended(reconnect) }
        #expect(model.logState == .failed("invalidLogEvent"))
        await api.release(reconnect)
    }
    #expect(reported == [DiagnosticIssue(failure)])

    try await waitFor("recovery subscription") { model.logState == .ready }
    await api.publish(record(2), to: key)
    try await waitFor("live event delivered") { model.lines.last?.index == 2 }
    await api.endLogStream(key, with: failure)
    try await waitFor("new live failure reported") { reported.count == 2 }
    #expect(reported == [DiagnosticIssue(failure), DiagnosticIssue(failure)])
}

@MainActor @Test func historyPagesStayBoundedAndLiveKeepsReceiving() async throws {
    let api = WindowAPI()
    let model = ProjectWindowModel(api: api)
    defer { model.close() }
    let stream = firstVM + "/main"
    await api.setSnapshot((101...500).map { record($0) }, for: stream)
    model.start()
    model.selectVM(firstVM)
    try await waitFor("live replay") { model.canLoadOlder && model.lines.last?.index == 500 }

    // One request despite repeated clicks. Its response overlaps the snapshot,
    // repeats a row and includes a stale publisher session.
    let page = "page:" + stream + "/101"
    await api.setPage([record(7, session: 9)] + (1...101).map { record($0) } + [record(100)])
    await api.delay(page)
    model.loadOlder()
    model.loadOlder()
    try await waitFor("page request") { await api.suspended(page) }
    await api.publish(record(501), to: stream)
    try await waitFor("live advance during read") { model.lines.last?.index == 501 }
    #expect(!model.isFollowingLogs && model.unseenLogCount == 1)
    #expect(model.displayedLines.first?.index == 101)
    await api.release(page)
    try await waitFor("older page visible") { model.history != nil }
    #expect(model.displayedLines.compactMap(\.index) == Array(1...400))
    #expect(await api.reads.filter { $0 == page }.count == 1)

    await api.setPage([record(1)]) // Publisher ignores before=1.
    model.loadOlder()
    try await waitFor("no cursor progress") { model.historyState == .ready }
    #expect(!model.canLoadOlder)
    #expect(model.displayedLines.first?.index == 1)
    model.pauseLogFollowing()
    #expect(model.displayedLines.first?.index == 1 && model.unseenLogCount == 1)
    model.returnToLive()
    #expect(model.isFollowingLogs && model.unseenLogCount == 0)
    #expect(model.displayedLines.compactMap(\.index) == Array(102...501))
    #expect(await api.attempts[stream] == 1)
    model.selectSource("z.service")
    try await waitFor("journald snapshot") { model.logState == .ready }
    #expect(!model.canLoadOlder)
}

@MainActor @Test(arguments: ["main", "z.service"])
func pausingLogFollowKeepsTheReadingWindowWithABoundedLiveTail(source: String) async throws {
    let api = WindowAPI()
    let reader = ProjectWindowModel(api: api)
    let follower = ProjectWindowModel(api: api)
    defer { reader.close(); follower.close() }
    let key = firstVM + "/" + source
    // Both windows watch the same source. Only one of them stops following.
    for model in [reader, follower] {
        model.start()
        model.selectVM(firstVM)
        try await waitFor("source discovered") { model.sources.contains { $0.name == source } }
        model.selectSource(source)
        // Ready opens the stream; its replayed tail may still be on the way.
        try await waitFor("source ready") { model.logState == .ready && model.lines.last?.index == 1 }
    }
    reader.pauseLogFollowing()
    #expect(reader.history == nil && !reader.isFollowingLogs)
    #expect(reader.canLoadOlder == (source == "main"))
    let original = reader.displayedLines
    let connections = await api.attempts[key]

    for index in 1...405 { await api.publish(record(index), to: key) }
    await api.publish(record(1), to: key) // Already evicted from the live tail.
    await api.publish(record(405), to: key)
    await api.publish(record(406), to: key)
    try await waitFor("both streams advanced") { reader.lines.last?.index == 406 && follower.lines.last?.index == 406 }
    #expect(reader.displayedLines == original)
    #expect(reader.unseenLogCount == 405)
    #expect(follower.isFollowingLogs && follower.unseenLogCount == 0)
    #expect(follower.displayedLines.compactMap(\.index) == Array(7...406))
    reader.returnToLive()
    #expect(reader.isFollowingLogs && reader.unseenLogCount == 0)
    #expect(reader.displayedLines == follower.displayedLines)
    #expect(await api.attempts[key] == connections)
    #expect(await api.subscriberCount(key) == 2)
}

@MainActor @Test func pausedJournalKeepsItsPlaceAcrossReconnectAndResetsOnNavigation() async throws {
    let api = WindowAPI()
    let model = ProjectWindowModel(api: api, pollInterval: .seconds(5), retryInterval: .milliseconds(10))
    defer { model.close() }
    let key = firstVM + "/z.service"
    model.start()
    model.selectVM(firstVM)
    try await waitFor("journal available") { model.sources.contains { $0.name == "z.service" } }
    model.selectSource("z.service")
    try await waitFor("journal snapshot") { model.logState == .ready && model.lines.last?.index == 1 }
    model.pauseLogFollowing()
    let reading = model.displayedLines
    await api.publish(record(2), to: key)
    try await waitFor("unseen live row") { model.unseenLogCount == 1 }
    await api.setOnline(false)
    try await waitFor("disconnected") { if case .offline = model.logState { true } else { false } }
    await api.setSnapshot([record(2), record(3)], for: key)
    await api.setOnline(true)
    try await waitFor("resynchronized live buffer") { model.lines.last?.index == 3 && model.logState == .ready }
    await api.publish(record(3), to: key)
    await api.publish(record(4), to: key)
    try await waitFor("post-reconnect live row") { model.lines.last?.index == 4 }
    #expect(model.displayedLines == reading)
    // Replayed rows already shown are not new. Row 3 arrived during the outage.
    #expect(model.unseenLogCount == 3)
    // Two journal events can have identical text and omit an index.
    await api.publish(GuestLogLine(text: "service tick"), to: key)
    await api.publish(GuestLogLine(text: "service tick"), to: key)
    try await waitFor("both unindexed events received") { model.unseenLogCount == 5 }
    #expect(model.lines.suffix(2).map(\.text) == ["service tick", "service tick"])
    #expect(model.displayedLines == reading)
    model.selectSource("main")
    try await waitFor("other source ready") { model.logState == .ready }
    #expect(model.isFollowingLogs && model.unseenLogCount == 0)
    model.pauseLogFollowing()
    model.selectVM(secondVM)
    try await waitFor("other VM ready") { model.logState == .ready }
    #expect(model.isFollowingLogs && model.unseenLogCount == 0)
    model.pauseLogFollowing()
    model.selectProject(second)
    #expect(model.isFollowingLogs && model.displayedLines.isEmpty)
    model.selectVM(secondVM)
    try await waitFor("project VM ready") { model.logState == .ready }
    model.pauseLogFollowing()
    model.close()
    #expect(model.isFollowingLogs && model.displayedLines.isEmpty && model.unseenLogCount == 0)
}

@MainActor @Test(arguments: ["source", "vm", "close", "reconnect", "resume"])
func latePageCannotReplaceANewLogSelection(action: String) async throws {
    let api = WindowAPI()
    let model = ProjectWindowModel(api: api, pollInterval: .seconds(5), retryInterval: .milliseconds(10))
    defer { model.close() }
    model.start()
    model.selectVM(firstVM)
    try await waitFor("live") { model.canLoadOlder }
    let page = "page:" + firstVM + "/main/1"
    await api.delay(page)
    await api.setPage([record(0)])
    model.loadOlder()
    try await waitFor("pending page") { await api.suspended(page) }
    switch action {
    case "source":
        model.selectSource("other")
    case "vm":
        model.selectVM(secondVM)
    case "resume":
        model.returnToLive()
    case "reconnect":
        await api.setOnline(false)
        try await waitFor("offline") { if case .offline = model.logState { true } else { false } }
        await api.setOnline(true)
    default:
        model.close()
    }
    if action != "close" { try await waitFor("replacement snapshot") { model.logState == .ready } }
    await api.release(page)
    try await waitFor("cancelled page returned") { await api.reads.contains("cancelled:" + page) }
    #expect(model.historyState == .idle)
    #expect(model.history == nil)
    #expect(model.isFollowingLogs == (action != "reconnect"))
    #expect(model.lines.map(\.index) == (action == "close" ? [] : [1]))
}

@MainActor @Test func journalReplayIsDeduplicatedByCursorAcrossReconnects() async throws {
    let api = WindowAPI()
    let model = ProjectWindowModel(api: api, pollInterval: .seconds(5), retryInterval: .milliseconds(10))
    defer { model.close() }
    let key = firstVM + "/z.service"
    // Journald numbers lines per connection; only the cursor is stable.
    func entry(_ cursor: String, index: Int) -> GuestLogLine {
        GuestLogLine(text: cursor, index: index, fields: ["__CURSOR": cursor])
    }
    await api.setSnapshot([entry("a", index: 0), entry("b", index: 1)], for: key)
    model.start()
    model.selectVM(firstVM)
    try await waitFor("journal available") { model.sources.contains { $0.name == "z.service" } }
    model.selectSource("z.service")
    try await waitFor("journal replay") { model.lines.map(\.text) == ["a", "b"] }
    await api.publish(entry("b", index: 2), to: key) // `journalctl -f` repeats the tail.
    await api.publish(entry("c", index: 3), to: key)
    try await waitFor("live row") { model.lines.last?.text == "c" }
    await api.setOnline(false)
    try await waitFor("disconnected") { if case .offline = model.logState { true } else { false } }
    await api.setSnapshot([entry("b", index: 0), entry("c", index: 1)], for: key)
    await api.setOnline(true)
    try await waitFor("reconnected") { model.logState == .ready }
    await api.publish(entry("d", index: 2), to: key)
    try await waitFor("post-reconnect row") { model.lines.last?.text == "d" }
    #expect(model.lines.map(\.text) == ["a", "b", "c", "d"])
}
