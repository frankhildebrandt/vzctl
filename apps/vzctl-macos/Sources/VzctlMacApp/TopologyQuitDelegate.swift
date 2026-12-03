import AppKit
import NativeToolsKit
import SupervisorKit

/// One Quit decision covers the project editors in all workspace windows.
@MainActor final class TopologyQuitDelegate: NSObject, NSApplicationDelegate {
    private struct Editor {
        weak var session: NativeToolSession?
    }

    enum Prompt: Equatable {
        case saving([String])
        case discard([String])
    }

    private var editors: [UUID: Editor] = [:]
    private var deciding = false

    func track(_ session: NativeToolSession) {
        guard session.topology != nil, !session.closed else { return }
        editors = editors.filter { $0.value.session?.closed == false }
        editors[session.windowID] = Editor(session: session)
    }

    private var active: [NativeToolSession] {
        editors.values.compactMap(\.session).filter { !$0.closed }
    }

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        terminationReply(present: { Self.present($0, language: NativePreferences().language) },
                         reply: sender.reply(toApplicationShouldTerminate:))
    }

    func terminationReply(
        check: (NativeToolSession, @escaping (Bool) -> Void) -> Void = { $0.checkTopologyChanges($1) },
        present: @escaping (Prompt) -> Bool,
        reply: @escaping (Bool) -> Void
    ) -> NSApplication.TerminateReply {
        guard !deciding else { return .terminateCancel }
        deciding = true
        let open = active
        // A web field may have changed just before Quit, ahead of the bridge notification.
        let toCheck = open.filter { $0.ready && $0.topology?.hasChanges == false }
        var outstanding = Set(toCheck.map(\.sessionID))
        var dirty: Set<UUID> = []
        var timeout: Timer?

        func decide() -> Bool {
            defer { deciding = false }
            func blockWhileSaving() -> Bool {
                let saving = Set(active.filter { $0.topology?.saving == true }.map(\.scopeID))
                guard !saving.isEmpty else { return false }
                _ = present(.saving(saving.sorted()))
                return true
            }
            guard !blockWhileSaving() else { return false }
            let projects = Set(active.filter {
                $0.topology?.hasChanges == true || dirty.contains($0.sessionID) || outstanding.contains($0.sessionID)
            }.map(\.scopeID))
            guard !projects.isEmpty else { return true }
            // WebKit can deliver a save notification inside the alert's modal loop.
            return present(.discard(projects.sorted())) && !blockWhileSaving()
        }

        if !open.contains(where: { $0.topology?.saving == true }) {
            for editor in toCheck {
                let id = editor.sessionID
                check(editor) { changed in
                    guard outstanding.remove(id) != nil else { return }
                    if changed { dirty.insert(id) }
                    if outstanding.isEmpty, let timer = timeout {
                        timeout = nil
                        timer.invalidate()
                        reply(decide())
                    }
                }
            }
            if !outstanding.isEmpty {
                // AppKit runs the modal-panel loop after terminateLater. A stalled
                // WebKit process counts as a possible draft and cannot hang Quit.
                let didExpire: @MainActor () -> Void = {
                    dirty.formUnion(outstanding)
                    outstanding.removeAll()
                    timeout = nil
                    reply(decide())
                }
                let timer = Timer(timeInterval: 1, repeats: false) { _ in
                    MainActor.assumeIsolated { didExpire() }
                }
                timeout = timer
                RunLoop.main.add(timer, forMode: .modalPanel)
                RunLoop.main.add(timer, forMode: .default)
                return .terminateLater
            }
        }
        return decide() ? .terminateNow : .terminateCancel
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
