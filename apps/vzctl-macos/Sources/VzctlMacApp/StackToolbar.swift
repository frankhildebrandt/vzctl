import SupervisorKit
import SwiftUI

/// Title bar actions of the „Betrieb“ page: read the plan, run the stack
/// lifecycle and, apart from the rest, remove the stack. Every lifecycle
/// action goes through the page's confirmation sheet.
struct StackToolbar: ToolbarContent {
    let l: NativeLanguage
    let model: ProjectOperations
    let read: (_ details: Bool) -> Void
    let run: (StackOperation) -> Void

    var body: some ToolbarContent {
        ToolbarSpacer(.fixed)
        ToolbarItemGroup {
            Button("Plan", systemImage: "list.bullet.rectangle") { read(false) }
                .help(l("Zeigt die geplanten Änderungen, ohne etwas zu verändern (⇧⌘P)", "Shows planned changes without applying them (⇧⌘P)"))
                .accessibilityIdentifier("stack.plan")
            Button("Diff", systemImage: "arrow.left.arrow.right") { read(true) }
                .help(l("Plan mit Gründen für jede Änderung (⇧⌘D)", "Plan including the reason for each change (⇧⌘D)"))
                .accessibilityIdentifier("stack.diff")
        }
        ToolbarSpacer(.fixed)
        ToolbarItemGroup {
            ForEach([StackOperation.up, .apply, .down], id: \.self, content: button)
        }
        ToolbarSpacer(.fixed)
        ToolbarItem { button(.purge) }
    }

    private func button(_ action: StackOperation) -> some View {
        Button(action.label(l), systemImage: action.symbol, role: action == .purge ? .destructive : nil) { run(action) }
            .disabled(!model.allows(action))
            .help(action.explanation(l) + (action.shortcutHint.map { " (\($0))" } ?? ""))
            .accessibilityIdentifier("stack." + action.rawValue)
    }
}
