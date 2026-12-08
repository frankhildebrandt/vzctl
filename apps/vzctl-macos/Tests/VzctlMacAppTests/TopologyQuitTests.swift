import AppKit
import SupervisorKit
import Testing
@testable import VzctlMacApp

@MainActor struct TopologyQuitTests {
    private let delegate = TopologyQuitDelegate()

    private func editor(_ project: String, window: UUID = UUID(), files: TopologyFixture = TopologyFixture()) async -> TopologyEditorModel {
        let model = TopologyEditorModel(project: .init(id: project, path: "/unused", name: project), windowID: window, files: files)
        await model.load()
        delegate.track(model)
        return model
    }

    private func edit(_ model: TopologyEditorModel) { model.createNetwork(); #expect(model.hasChanges) }

    private func quit(confirm: Bool) -> (NSApplication.TerminateReply, [TopologyQuitDelegate.Prompt]) {
        var prompts: [TopologyQuitDelegate.Prompt] = []
        let decision = delegate.terminationReply { prompts.append($0); return confirm }
        return (decision, prompts)
    }

    @Test func cancelPreservesAllWindowDraftsAndDiscardRequiresOneDecision() async {
        let editors = [await editor("z"), await editor("a"), await editor("a")]
        editors.forEach(edit)

        let canceled = quit(confirm: false)
        #expect(canceled.0 == .terminateCancel)
        #expect(canceled.1 == [.discard(["a", "z"])])
        for model in editors { #expect(model.hasChanges && !model.closed) }
        let accepted = quit(confirm: true)
        #expect(accepted.0 == .terminateNow)
        #expect(accepted.1 == [.discard(["a", "z"])])
    }

    @Test func savedClosedReleasedAndReplacedEditorsDoNotPrompt() async {
        let closed = await editor("closed")
        edit(closed)
        closed.close()
        weak var released: TopologyEditorModel?
        do {
            let temporary = await editor("released")
            edit(temporary)
            released = temporary
        }
        #expect(released == nil)
        let previous = await editor("previous")
        edit(previous)
        let current = await editor("current", window: previous.windowID)
        let saved = await editor("saved")
        edit(saved)
        await saved.save()
        let result = quit(confirm: false)
        #expect(result.0 == .terminateNow)
        #expect(result.1.isEmpty)
        #expect(!current.closed && !saved.closed && previous.hasChanges)
    }

    @Test func includesTextThatIsStillBeingTyped() async {
        let model = await editor("typing")
        model.type("renamed", in: .init(element: .vm("a"), key: "name"), stored: "a") { try model.rename(.vm("a"), to: $0) }
        #expect(quit(confirm: false).1 == [.discard(["typing"])])
    }

    @Test func writingPreventsQuitEvenWhenDiscardWouldBeAccepted() async {
        let files = TopologyFixture()
        let writer = await editor("writer", files: files)
        let other = await editor("draft")
        edit(other)
        edit(writer)
        await files.pauseWrites()
        let saving = Task { await writer.save() }
        while !writer.saving { await Task.yield() }
        let blocked = quit(confirm: true)
        #expect(blocked.0 == .terminateCancel)
        #expect(blocked.1 == [.saving(["writer"])])
        await files.resumeWrites()
        await saving.value
        #expect(quit(confirm: false).1 == [.discard(["draft"])])
        #expect(other.hasChanges)
    }

    @Test func saveStartingDuringDiscardConfirmationBlocksQuit() async {
        let files = TopologyFixture()
        let model = await editor("busy", files: files)
        edit(model)
        await files.pauseWrites()
        var prompts: [TopologyQuitDelegate.Prompt] = []
        var saving: Task<Void, Never>?
        let result = delegate.terminationReply { prompt in
            prompts.append(prompt)
            // ⌘S inside the alert's modal loop.
            if case .discard = prompt { saving = model.startSave() }
            return true
        }
        #expect(result == .terminateCancel)
        #expect(prompts == [.discard(["busy"]), .saving(["busy"])])
        await files.resumeWrites()
        await saving?.value
    }
}
