import AppKit
import SupervisorKit

/// One Quit decision covers the project editors in all workspace windows.
@MainActor final class TopologyQuitDelegate: NSObject, NSApplicationDelegate {
    private struct Editor {
        weak var model: TopologyEditorModel?
    }

    enum Prompt: Equatable {
        case saving([String])
        case discard([String])
    }

    private var editors: [UUID: Editor] = [:]
    private var deciding = false

    func track(_ model: TopologyEditorModel) {
        guard !model.closed else { return }
        editors = editors.filter { $0.value.model?.closed == false }
        editors[model.windowID] = Editor(model: model)
    }

    private var active: [TopologyEditorModel] {
        editors.values.compactMap(\.model).filter { !$0.closed }
    }

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        terminationReply { Self.present($0, language: NativePreferences().language) }
    }

    func terminationReply(present: (Prompt) -> Bool) -> NSApplication.TerminateReply {
        guard !deciding else { return .terminateCancel }
        deciding = true
        defer { deciding = false }
        func blockWhileSaving() -> Bool {
            let saving = Set(active.filter(\.saving).map(\.scopeID))
            guard !saving.isEmpty else { return false }
            _ = present(.saving(saving.sorted()))
            return true
        }
        guard !blockWhileSaving() else { return .terminateCancel }
        let projects = Set(active.filter(\.hasChanges).map(\.scopeID))
        guard !projects.isEmpty else { return .terminateNow }
        // A save can start inside the alert's modal loop.
        return present(.discard(projects.sorted())) && !blockWhileSaving() ? .terminateNow : .terminateCancel
    }

    private static func present(_ prompt: Prompt, language l: NativeLanguage) -> Bool {
        let alert = NSAlert()
        alert.alertStyle = .warning
        switch prompt {
        case .saving(let projects):
            alert.messageText = l("Topologie wird gespeichert", "Saving topology")
            alert.informativeText = l("Bitte warte, bis das Speichern abgeschlossen ist, und beende die App erneut.",
                                      "Wait for the save to finish, then quit the app again.")
                + "\n\n" + projects.joined(separator: "\n")
            alert.addButton(withTitle: "OK")
            alert.runModal()
            return false
        case .discard(let projects):
            alert.messageText = l("Topologieänderungen verwerfen und beenden?", "Discard topology changes and quit?")
            alert.informativeText = l("Beim Beenden gehen ungespeicherte Änderungen in diesen Projekten verloren.",
                                      "Quitting will discard any unsaved changes in these projects.")
                + "\n\n" + projects.joined(separator: "\n")
            alert.addButton(withTitle: l("Abbrechen", "Cancel")).keyEquivalent = "\u{1B}"
            let discard = alert.addButton(withTitle: l("Verwerfen und beenden", "Discard and Quit"))
            discard.hasDestructiveAction = true
            return alert.runModal() == .alertSecondButtonReturn
        }
    }
}
