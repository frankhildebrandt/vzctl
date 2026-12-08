import SupervisorKit
import SwiftUI

struct SourceBranchSheet: View {
    @Environment(\.language) private var l
    @Environment(\.workspacePalette) private var palette
    @Environment(\.dismiss) private var dismiss
    let source: StackSources.Source
    let model: StackSourcesModel
    @State private var branches: [StackSourceBranch]?
    @State private var loadError: NativeMessage?
    @State private var selection: String?
    @State private var search = ""
    @State private var reload = 0
    @State private var switching = false
    @State private var attemptedSwitch = false

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text(l("Branch temporär wechseln", "Temporarily switch branch")).font(.headline)
            Text(l("Die Stack-Konfiguration bleibt erhalten. Git-Updates pausieren bis zur Rückkehr.",
                   "The stack configuration is preserved. Git updates are paused until you switch back."))
                .fixedSize(horizontal: false, vertical: true)
            branchPicker
            if attemptedSwitch { ResourceMessage(error: model.actionError) }
            HStack {
                Spacer()
                Button(l("Abbrechen", "Cancel")) { dismiss() }
                    .keyboardShortcut(.cancelAction)
                    .disabled(switching)
                Button(l("Wechseln", "Switch")) { Task { await switchBranch() } }
                    .keyboardShortcut(.defaultAction)
                    .disabled(selectedBranch == nil || switching || model.busy || model.stackBusy)
                    .accessibilityIdentifier("sources.worktree.switch.confirm")
            }
        }
        .padding(20)
        .frame(width: 480)
        .interactiveDismissDisabled(switching)
        .task(id: reload) { await loadBranches() }
    }

    @ViewBuilder private var branchPicker: some View {
        if let branches {
            if branches.isEmpty {
                Text(l("Keine Branches vorhanden.", "No branches available.")).foregroundStyle(palette.muted)
            } else {
                TextField(l("Branches filtern", "Filter branches"), text: $search)
                    .textFieldStyle(.roundedBorder)
                    .accessibilityIdentifier("sources.worktree.branches.filter")
                List(filteredBranches, selection: $selection) { branch in
                    branchRow(branch).tag(branch.id)
                }
                .listStyle(.inset)
                .frame(height: 220)
                .overlay {
                    if filteredBranches.isEmpty {
                        Text(l("Keine passenden Branches.", "No matching branches.")).foregroundStyle(palette.muted)
                    }
                }
                .accessibilityIdentifier("sources.worktree.branches")
            }
        } else if let loadError {
            ResourceMessage(error: loadError)
            Button(l("Erneut laden", "Reload")) { reload += 1 }
        } else {
            ProgressView(l("Lade Branches …", "Loading branches…")).controlSize(.small)
        }
    }

    private func branchRow(_ branch: StackSourceBranch) -> some View {
        HStack(spacing: 8) {
            Label(branch.name, systemImage: branch.isRemote ? "network" : "arrow.triangle.branch")
                .lineLimit(1).truncationMode(.middle)
                .help(branch.name)
            if isCurrent(branch) {
                Spacer(minLength: 4)
                Image(systemName: "checkmark").accessibilityLabel(l("Aktiver Branch", "Current branch"))
            }
        }
    }

    private var filteredBranches: [StackSourceBranch] {
        (branches ?? []).filter { search.isEmpty || $0.name.localizedStandardContains(search) }
    }

    private var selectedBranch: StackSourceBranch? {
        filteredBranches.first { $0.id == selection && (source.temporaryBranch != nil || !isCurrent($0)) }
    }

    private func isCurrent(_ branch: StackSourceBranch) -> Bool {
        if let temporary = source.temporaryBranch {
            return branch.name == temporary && branches?.filter { $0.name == temporary }.count == 1
        }
        return !branch.isRemote && branch.name == source.branch
    }

    private func loadBranches() async {
        loadError = nil
        do {
            branches = try await model.branches(for: source.name)
        } catch {
            if !Task.isCancelled { loadError = NativeMessage(error) }
        }
    }

    private func switchBranch() async {
        guard let branch = selectedBranch else { return }
        switching = true
        attemptedSwitch = true
        defer { switching = false }
        if await model.switchBranch(branch, for: source.name) { dismiss() }
    }
}
