import SupervisorKit
import SwiftUI

struct QuickEntry: Identifiable {
    enum Group: Int, CaseIterable {
        case actions, vms, projects, pages

        func label(_ l: NativeLanguage) -> String {
            switch self {
            case .actions: l("Aktionen", "Actions")
            case .vms: l("Virtuelle Maschinen", "Virtual machines")
            case .projects: l("Projekte", "Projects")
            case .pages: l("Gehe zu", "Go to")
            }
        }
    }

    let id: String
    let group: Group
    let title: String
    var detail: String?
    let symbol: String
    var keywords = ""
    var tone: ProjectTone?
    /// Hidden until something has been typed.
    var searchOnly = false
    let run: () -> Void
}

enum QuickOpenIndex {
    /// Every word has to match somewhere. Titles beat details and keywords.
    static func matches(_ query: String, in entries: [QuickEntry]) -> [QuickEntry] {
        let words = fold(query).split(whereSeparator: \.isWhitespace).map(String.init)
        guard !words.isEmpty else { return entries.filter { !$0.searchOnly } }
        return entries.enumerated().compactMap { offset, entry -> (Int, Int, QuickEntry)? in
            let title = fold(entry.title)
            let other = fold([entry.detail ?? "", entry.keywords].joined(separator: " "))
            var score = 0
            for word in words {
                if title.hasPrefix(word) { score += 0 }
                else if title.split(whereSeparator: { !$0.isLetter && !$0.isNumber }).contains(where: { $0.hasPrefix(word) }) { score += 1 }
                else if title.contains(word) { score += 2 }
                else if other.contains(word) { score += 4 }
                else { return nil }
            }
            return (score, offset, entry)
        }
        .sorted { ($0.0, $0.1) < ($1.0, $1.1) }
        .map(\.2)
    }

    private static func fold(_ text: String) -> String {
        text.folding(options: [.caseInsensitive, .diacriticInsensitive], locale: nil)
    }
}

@MainActor enum QuickEntries {
    static func build(_ l: NativeLanguage, projects: [SupervisorProject], project: SupervisorProject?, vms: [ProjectVM],
                      monitor: HostMonitor, readPlan: @escaping (Bool) -> Void,
                      send: @escaping @MainActor (WorkspaceIntent) -> Void) -> [QuickEntry] {
        var entries: [QuickEntry] = []
        if let project {
            let operations = monitor.operations(for: project)
            entries.append(QuickEntry(id: "plan", group: .actions, title: "Plan", detail: project.name,
                                      symbol: "list.bullet.rectangle") { readPlan(false) })
            for action in [StackOperation.up, .apply, .down] where operations.allows(action) {
                entries.append(QuickEntry(id: "stack." + action.rawValue, group: .actions, title: action.menuLabel(l),
                                          detail: project.name, symbol: action.symbol) { send(.stack(action, project)) })
            }
            entries.append(QuickEntry(id: "config", group: .actions, title: l("Konfiguration bearbeiten", "Edit Configuration"),
                                      detail: project.name, symbol: "doc.text", keywords: "hypernetwork.config.yaml yaml") {
                ProjectFolder.edit(project)
            })
        }
        entries.append(QuickEntry(id: "create", group: .actions, title: l("Projekt anlegen …", "Create Project…"),
                                  symbol: "plus.square", keywords: "new neu") { send(.createProject) })
        entries.append(QuickEntry(id: "open", group: .actions, title: l("Projektordner öffnen …", "Open Project Folder…"),
                                  symbol: "folder") { send(.openFolder) })

        var seen = Set<String>()
        func add(_ vm: ProjectVM, _ owner: SupervisorProject?) {
            guard seen.insert(vm.id).inserted else { return }
            entries.append(QuickEntry(id: "vm." + vm.id, group: .vms, title: vm.name,
                                      detail: [owner?.name, vm.stateLabel(l)].compactMap { $0 }.joined(separator: " · "),
                                      symbol: vm.stateSymbol(), keywords: vm.id) { send(.showVM(vm.id, owner)) })
            for action in vm.powerActions {
                entries.append(QuickEntry(id: "vm.\(action.rawValue)." + vm.id, group: .vms,
                                          title: vm.name + ": " + action.menuLabel(l), detail: owner?.name,
                                          symbol: action.symbol, keywords: vm.id, searchOnly: true) { send(.vm(action, vm.id, owner)) })
            }
        }
        for owner in projects {
            for vm in monitor.operations(for: owner).status?.runtimeVMs ?? [] { add(vm, owner) }
        }
        for vm in vms { add(vm, project) }

        for item in projects {
            entries.append(QuickEntry(id: "project." + item.id, group: .projects, title: item.name, detail: item.path,
                                      symbol: "square.3.layers.3d", tone: monitor.operations(for: item).tone) {
                send(.show(.project(item.id), item))
            })
        }
        if let project {
            for item in ProjectDestination.all(project) {
                entries.append(QuickEntry(id: "page." + item.id, group: .pages, title: l(item.german, item.english),
                                          detail: project.name, symbol: item.symbol) { send(.show(item.page, project)) })
            }
        }
        let host: [(String, String, String, WorkspacePage, SupervisorProject?)] = [
            ("dashboard", "Dashboard", "square.3.layers.3d", .dashboard, nil),
            ("inventory", l("Alle VMs", "All VMs"), "desktopcomputer", .inventory, nil),
            ("networks", l("Alle Netze", "All Networks"), "network", .networks, nil),
            ("images", "Images", "externaldrive", .images, project),
            ("default-docker", "Default-Docker", WorkspaceSymbol.container, .defaultDocker, project),
            ("recent", l("Zuletzt geöffnet", "Recent projects"), "clock", .recent, nil),
            ("doctor", "Doctor", "stethoscope", .doctor, project),
            ("errors", l("Sitzungsfehler", "Session errors"), "exclamationmark.triangle", .errors, project),
            ("settings", l("Einstellungen", "Settings"), "gearshape", .settings, project)]
        for (id, title, symbol, page, owner) in host {
            entries.append(QuickEntry(id: "page." + id, group: .pages, title: title, symbol: symbol) { send(.show(page, owner)) })
        }
        return entries
    }
}

/// ⌘K. One field for projects, VMs, pages and the actions of the current project.
struct QuickOpenView: View {
    let entries: [QuickEntry]
    /// Runs after the sheet has gone, so that an entry may open its own.
    let choose: (QuickEntry) -> Void
    @Environment(\.language) private var l
    @Environment(\.workspacePalette) private var palette
    @Environment(\.dismiss) private var dismiss
    @State private var query = ""
    @State private var selection: String?
    @FocusState private var focused: Bool

    private var rows: [QuickEntry] { QuickOpenIndex.matches(query, in: entries) }

    var body: some View {
        let rows = self.rows
        VStack(spacing: 0) {
            HStack(spacing: 10) {
                Image(systemName: "magnifyingglass").foregroundStyle(palette.muted)
                TextField(l("Projekt, VM, Seite oder Aktion", "Project, VM, page or action"), text: $query)
                    .textFieldStyle(.plain).font(.title3)
                    .focused($focused)
                    .onSubmit { run(rows) }
                    .onKeyPress(.downArrow) { move(1, rows); return .handled }
                    .onKeyPress(.upArrow) { move(-1, rows); return .handled }
                    .accessibilityIdentifier("quick.query")
            }
            .padding(16)
            Divider()
            if rows.isEmpty {
                ContentUnavailableView.search(text: query).frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                ScrollViewReader { proxy in
                    ScrollView {
                        LazyVStack(alignment: .leading, spacing: 1) {
                            ForEach(rows) { entry in
                                if query.isEmpty, entry.id == rows.first(where: { $0.group == entry.group })?.id {
                                    Text(entry.group.label(l)).font(.caption.weight(.semibold)).foregroundStyle(palette.muted)
                                        .padding(.horizontal, 10).padding(.top, 8).padding(.bottom, 2)
                                        .accessibilityAddTraits(.isHeader)
                                }
                                row(entry, selected: entry.id == current(rows)).id(entry.id)
                            }
                        }.padding(8)
                    }
                    .onChange(of: selection) { if let selection { proxy.scrollTo(selection) } }
                }
            }
            Divider()
            HStack(spacing: 16) {
                Text(l("↑↓ auswählen", "↑↓ select")); Text(l("↩ ausführen", "↩ run")); Text(l("esc schließen", "esc close"))
                Spacer()
            }
            .font(.caption).foregroundStyle(palette.muted).padding(.horizontal, 16).padding(.vertical, 8)
            .accessibilityHidden(true)
        }
        .frame(width: 560, height: 430)
        .background(palette.surface)
        .onAppear { focused = true }
        .onChange(of: query) { selection = nil }
        .onExitCommand { dismiss() }
        .accessibilityIdentifier("quick.open")
    }

    private func row(_ entry: QuickEntry, selected: Bool) -> some View {
        Button { choose(entry); dismiss() } label: {
            HStack(spacing: 10) {
                Image(systemName: entry.symbol).frame(width: 20).foregroundStyle(selected ? palette.accent : palette.muted)
                Text(entry.title).foregroundStyle(palette.ink).lineLimit(1)
                if let tone = entry.tone { ProjectToneDot(tone: tone) }
                Spacer(minLength: 8)
                if let detail = entry.detail {
                    Text(detail).font(.callout).foregroundStyle(palette.muted).lineLimit(1).truncationMode(.middle)
                }
            }
            .padding(.horizontal, 10).padding(.vertical, 6)
            .background(selected ? palette.accent.opacity(0.16) : .clear, in: RoundedRectangle(cornerRadius: 7))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(selected ? .isSelected : [])
        .accessibilityIdentifier("quick." + entry.id)
    }

    private func current(_ rows: [QuickEntry]) -> String? {
        rows.contains { $0.id == selection } ? selection : rows.first?.id
    }

    private func move(_ step: Int, _ rows: [QuickEntry]) {
        guard !rows.isEmpty else { return }
        let index = rows.firstIndex { $0.id == current(rows) } ?? 0
        selection = rows[min(max(index + step, 0), rows.count - 1)].id
    }

    private func run(_ rows: [QuickEntry]) {
        guard let entry = rows.first(where: { $0.id == current(rows) }) else { return }
        choose(entry)
        dismiss()
    }
}
