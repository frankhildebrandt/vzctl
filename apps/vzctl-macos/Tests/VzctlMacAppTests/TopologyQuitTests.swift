import AppKit
import SupervisorKit
import Testing
@testable import NativeToolsKit
@testable import VzctlMacApp

@MainActor struct TopologyQuitTests {
    private let delegate = TopologyQuitDelegate()

    private func editor(_ project: String, window: UUID = UUID()) throws -> NativeToolSession {
        let endpoint = try SupervisorEndpoint.resolve(environment: ["VZCTL_API_LISTEN": "unix:/unused"])
        let session = NativeToolSession(project: .init(id: project, path: "/unused", name: project),
                                        windowID: window, client: SupervisorClient(endpoint: endpoint))
        send("ready", to: session)
        delegate.track(session)
        return session
    }

    private func send(_ type: String, _ flag: Bool? = nil, to session: NativeToolSession) {
        var envelope = session.contextFields
        envelope["type"] = type
        envelope["payload"] = flag.map { ["value": $0] } ?? [:]
        #expect(session.receive(envelope))
    }

    private func quit(confirm: Bool) -> (NSApplication.TerminateReply, [TopologyQuitDelegate.Prompt]) {
        var prompts: [TopologyQuitDelegate.Prompt] = []
        let decision = delegate.terminationReply(present: { prompts.append($0); return confirm },
                                                 reply: { _ in Issue.record("Unexpected asynchronous reply") })
        return (decision, prompts)
    }

    @Test func cancelPreservesAllWindowDraftsAndDiscardRequiresOneDecision() throws {
        let first = try editor("z")
        let second = try editor("a")
        let duplicate = try editor("a")
        for session in [first, second, duplicate] { send("topology.changes", true, to: session) }

        let canceled = quit(confirm: false)
        #expect(canceled.0 == .terminateCancel)
        #expect(canceled.1 == [.discard(["a", "z"])])
        for session in [first, second, duplicate] {
            #expect(session.topology?.hasChanges == true)
            #expect(!session.closed)
        }
        let accepted = quit(confirm: true)
        #expect(accepted.0 == .terminateNow)
        #expect(accepted.1 == [.discard(["a", "z"])])
    }

    @Test func savedClosedReleasedAndReplacedEditorsDoNotPrompt() throws {
        let closed = try editor("closed")
        send("topology.changes", true, to: closed)
        closed.close()
        weak var released: NativeToolSession?
        do {
            let temporary = try editor("released")
            send("topology.changes", true, to: temporary)
            released = temporary
        }
        #expect(released == nil)
        let previous = try editor("previous")
        send("topology.changes", true, to: previous)
        let current = try editor("current", window: previous.windowID)
        let saved = try editor("saved")
        send("topology.changes", true, to: saved)
        send("topology.changes", false, to: saved)
        let result = quit(confirm: false)
        #expect(result.0 == .terminateNow)
        #expect(result.1.isEmpty)
        #expect(!current.closed && !saved.closed)
    }

    @Test func writingPreventsQuitEvenWhenDiscardWouldBeAccepted() throws {
        let writer = try editor("writer")
        let other = try editor("draft")
        send("topology.changes", true, to: other)
        send("topology.saving", true, to: writer)
        let blocked = quit(confirm: true)
        #expect(blocked.0 == .terminateCancel)
        #expect(blocked.1 == [.saving(["writer"])])
        send("topology.saving", false, to: writer)
        #expect(quit(confirm: false).1 == [.discard(["draft"])])
        #expect(other.topology?.hasChanges == true)
    }

    @Test func queriesBothWebViewsAndIncludesUnreportedDraftInOneReply() throws {
        let first = try editor("first")
        let second = try editor("second")
        var callbacks: [String: (Bool) -> Void] = [:]
        var prompts: [TopologyQuitDelegate.Prompt] = []
        var replies: [Bool] = []
        let result = delegate.terminationReply(check: { callbacks[$0.scopeID] = $1 },
                                               present: { prompts.append($0); return false },
                                               reply: { replies.append($0) })
        #expect(result == .terminateLater)
        #expect(quit(confirm: true).0 == .terminateCancel)
        let answerFirst = try #require(callbacks[first.scopeID])
        answerFirst(false)
        #expect(replies.isEmpty)
        let answerSecond = try #require(callbacks[second.scopeID])
        answerSecond(true)
        #expect(prompts == [.discard(["second"])])
        #expect(replies == [false])
    }

    @Test func saveStartingDuringDiscardConfirmationBlocksQuit() throws {
        let session = try editor("busy")
        send("topology.changes", true, to: session)
        var prompts: [TopologyQuitDelegate.Prompt] = []
        let result = delegate.terminationReply(present: { prompt in
            prompts.append(prompt)
            if case .discard = prompt { send("topology.saving", true, to: session) }
            return true
        }, reply: { _ in Issue.record("Unexpected asynchronous reply") })
        #expect(result == .terminateCancel)
        #expect(prompts == [.discard(["busy"]), .saving(["busy"])])
    }

    @Test func stalledWebViewPromptsInAppKitModalModeAndLateResponseIsIgnored() throws {
        let session = try editor("unresponsive")
        var lateAnswer: ((Bool) -> Void)?
        var prompts: [TopologyQuitDelegate.Prompt] = []
        var replies: [Bool] = []
        let result = delegate.terminationReply(check: { _, answer in lateAnswer = answer },
                                               present: { prompts.append($0); return false }) { answer in
            replies.append(answer)
            guard RunLoop.current.currentMode == .modalPanel else {
                Issue.record("Expected the reply on the modal run loop")
                return
            }
            // A timer firing does not end run(mode:before:) while AppKit input sources remain.
            CFRunLoopStop(CFRunLoopGetCurrent())
        }
        #expect(result == .terminateLater)
        let deadline = Date().addingTimeInterval(3)
        while replies.isEmpty && Date() < deadline {
            RunLoop.main.run(mode: .modalPanel, before: deadline)
        }
        #expect(prompts == [.discard([session.scopeID])])
        #expect(replies == [false])
        #expect(!session.closed && session.ready)
        lateAnswer?(true)
        #expect(replies == [false])
        send("topology.changes", true, to: session)
        #expect(quit(confirm: false).1 == [.discard(["unresponsive"])])
    }
}
