import SupervisorKit
import SwiftUI

/// Map, access matrix and list of one project's topology.
struct TopologyEditorView: View {
    @Bindable var model: TopologyEditorModel
    /// Live state by VM ID; stopped machines are a normal state.
    var states: [String: ProjectVM] = [:]
    var openVM: (String) -> Void = { _ in }
    var showPlan: () -> Void = {}

    @Environment(\.workspacePalette) private var palette
    @Environment(\.language) private var l
    @FocusState private var contentFocused: Bool
    private let inspectorWidth: CGFloat = 292

    var body: some View {
        Group {
            if let document = model.document { editor(document) }
            else if let error = model.error {
                ContentUnavailableView {
                    Label(l("Topologie nicht verfügbar", "Topology unavailable"), systemImage: "exclamationmark.triangle")
                } description: { Text(error.text(l)) } actions: {
                    Button(l("Erneut laden", "Reload")) { Task { await model.reload() } }
                        .accessibilityIdentifier("topology.reload")
                }
            } else { ProgressView().controlSize(.large) }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(palette.canvas)
        .task(id: model.sessionID) { await model.load() }
        .polling(id: model.sessionID, every: .seconds(2)) { await model.follow() }
        .sheet(isPresented: $model.reviewing) { TopologySaveReview(model: model) }
        .sheet(item: $model.deletion) { TopologyDeletionSheet(model: model, deletion: $0) }
        .sheet(item: $model.drop) { TopologyDropSheet(model: model, drop: $0) }
        .sheet(isPresented: $model.confirmingReload) {
            ConfirmationSheet(id: "topology.reload", title: l("Entwurf verwerfen?", "Discard draft?"),
                              message: l("Die ungespeicherten Änderungen gehen verloren und die Dateien werden neu geladen.",
                                         "Unsaved changes are lost and the files are loaded again."),
                              action: l("Verwerfen und laden", "Discard and reload")) { Task { await model.reload() } }
        }
    }

    private func editor(_ document: TopologyDocument) -> some View {
        VStack(spacing: 0) {
            TopologyMessages(model: model, showPlan: showPlan)
            GeometryReader { geometry in
                if geometry.size.width >= 700 {
                    HStack(spacing: 0) {
                        content(document)
                        if model.inspectorVisible {
                            Divider()
                            inspector(document).frame(width: inspectorWidth)
                        }
                    }
                } else {
                    VStack(spacing: 0) {
                        content(document)
                        if model.inspectorVisible, !model.selection.isEmpty || model.pair != nil {
                            Divider()
                            inspector(document).frame(height: min(geometry.size.height * 0.48, 320))
                        }
                    }
                }
            }
        }
        .toolbar { TopologyToolbar(model: model, l: l) }
    }

    private func inspector(_ document: TopologyDocument) -> some View {
        TopologyInspector(model: model, document: document, openVM: openVM)
    }

    private func content(_ document: TopologyDocument) -> some View {
        view(document).overlay(alignment: .bottomLeading) { TopologyCanvasControls(model: model) }
    }

    @ViewBuilder private func view(_ document: TopologyDocument) -> some View {
        switch model.view {
        case .list:
            keyboard(TopologyListView(model: model, document: document, states: states, openVM: openVM))
        case .map:
            keyboard(TopologyMapView(model: model, document: document, states: states, openVM: openVM).focusable().focusEffectDisabled(), arrows: true)
                .accessibilityElement(children: .contain)
                .accessibilityLabel(l("Topologie-Karte", "Topology map"))
                .accessibilityIdentifier("topology.map")
        case .access:
            keyboard(TopologyAccessView(model: model, document: document).focusable().focusEffectDisabled())
                .accessibilityElement(children: .contain)
                .accessibilityLabel(l("Zugriffsmatrix", "Access matrix"))
                .accessibilityIdentifier("topology.access")
        }
    }

    private func keyboard(_ content: some View, arrows: Bool = false) -> some View {
        content
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .focused($contentFocused)
            .onDeleteCommand { model.deleteSelection() }
            .onExitCommand { model.clearSelection() }
            .onCommand(#selector(NSResponder.selectAll(_:))) { model.selectAll() }
            .onKeyPress(.return) {
                guard model.selected != nil else { return .ignored }
                model.focusName()
                return .handled
            }
            .onKeyPress(keys: arrows ? [.upArrow, .downArrow, .leftArrow, .rightArrow] : []) { press in
                model.selectNext(press.key == .upArrow || press.key == .leftArrow ? -1 : 1)
                return .handled
            }
            .onAppear { contentFocused = true }
    }
}

private struct TopologyMessages: View {
    let model: TopologyEditorModel
    let showPlan: () -> Void
    @Environment(\.workspacePalette) private var palette
    @Environment(\.language) private var l

    var body: some View {
        if let error = model.error {
            banner(palette.danger, "exclamationmark.octagon.fill", error.text(l), id: "topology.error") {
                Button(l("Erneut laden", "Reload")) {
                    if model.hasChanges { model.confirmingReload = true } else { Task { await model.reload() } }
                }
                .accessibilityIdentifier("topology.reload")
            }
        } else if model.changedOutside {
            banner(palette.warning, "arrow.triangle.2.circlepath",
                   l("Die Projektdateien wurden außerhalb dieses Fensters geändert. Dein Entwurf beruht auf dem alten Stand.",
                     "The project files were changed outside this window. Your draft is based on the previous version."),
                   id: "topology.changed-outside", dismissable: false) {
                Button(l("Neu laden …", "Reload…")) { model.confirmingReload = true }
                    .accessibilityIdentifier("topology.reload")
            }
        } else if let notice = model.notice {
            banner(palette.positive, "checkmark.circle.fill",
                   notice.text(l) + " " + l("Mit Plan/Apply aktivieren.", "Activate with plan/apply."), id: "topology.notice") {
                Button(l("Plan anzeigen", "Show plan"), action: showPlan)
                    .accessibilityIdentifier("topology.show-plan")
            }
        }
    }

    private func banner(_ color: Color, _ symbol: String, _ text: String, id: String, dismissable: Bool = true,
                        @ViewBuilder actions: () -> some View) -> some View {
        HStack(spacing: 10) {
            Image(systemName: symbol).foregroundStyle(color).accessibilityHidden(true)
            Text(text).textSelection(.enabled).fixedSize(horizontal: false, vertical: true).accessibilityIdentifier(id)
            Spacer(minLength: 4)
            actions()
            if dismissable {
                Button(l("Schließen", "Dismiss"), systemImage: "xmark") { model.dismissMessages() }
                    .labelStyle(.iconOnly).buttonStyle(.borderless)
            }
        }
        .padding(.horizontal, 14).padding(.vertical, 8)
        .background(color.opacity(0.12))
        .overlay(alignment: .bottom) { Divider() }
    }
}

// MARK: - Sheets

struct TopologySaveReview: View {
    let model: TopologyEditorModel
    @Environment(\.dismiss) private var dismiss
    @Environment(\.workspacePalette) private var palette
    @Environment(\.language) private var l

    var body: some View {
        let changes = model.changes
        let blocking = model.issues.filter { $0.severity == .error }
        VStack(alignment: .leading, spacing: 12) {
            Text(l("Änderungen speichern", "Save changes")).font(.title3.weight(.semibold))
            ScrollView {
                VStack(alignment: .leading, spacing: 7) {
                    ForEach(changes) { change in
                        Label {
                            Text(change.message.text(l)).fixedSize(horizontal: false, vertical: true)
                        } icon: {
                            Image(systemName: symbol(change.kind)).foregroundStyle(color(change.kind))
                        }
                    }
                    if changes.isEmpty { Label(l("Anordnung in .vzctl/diagram.json", "Layout in .vzctl/diagram.json"), systemImage: "doc") }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(10)
            }
            .frame(minHeight: 60, maxHeight: 260)
            .background(palette.surface, in: RoundedRectangle(cornerRadius: 8))
            .overlay { RoundedRectangle(cornerRadius: 8).strokeBorder(palette.line) }
            if !blocking.isEmpty {
                VStack(alignment: .leading, spacing: 4) {
                    Label(blocking.count == 1 ? l("1 Fehler ist noch offen.", "1 error is unresolved.")
                          : l("\(blocking.count) Fehler sind noch offen.", "\(blocking.count) errors are unresolved."),
                          systemImage: "exclamationmark.octagon.fill")
                        .foregroundStyle(palette.danger)
                    ForEach(blocking.prefix(4)) { issue in
                        Text("• " + issue.message.text(l)).font(.callout).foregroundStyle(palette.ink)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    if blocking.count > 4 {
                        Text(l("… und \(blocking.count - 4) weitere", "… and \(blocking.count - 4) more")).font(.callout).foregroundStyle(palette.muted)
                    }
                    Text(l("vzctl validate lehnt die Datei mit diesen Fehlern ab.", "vzctl validate rejects the file with these errors."))
                        .font(.callout).foregroundStyle(palette.muted)
                }
                .accessibilityElement(children: .combine)
                .accessibilityIdentifier("topology.save.errors")
            }
            Text(l("Laufende VMs ändern sich erst mit Plan/Apply.", "Running VMs change only with plan/apply."))
                .font(.callout).foregroundStyle(palette.muted)
            HStack {
                Spacer()
                Button(l("Abbrechen", "Cancel")) { dismiss() }
                    .keyboardShortcut(.cancelAction)
                    .accessibilityIdentifier("topology.save.cancel")
                if blocking.isEmpty {
                    Button(l("Speichern", "Save")) { dismiss(); model.startSave() }
                        .keyboardShortcut(.defaultAction)
                        .accessibilityIdentifier("topology.save.confirm")
                } else {
                    // Saving an invalid file stays possible, but never by Return.
                    Button(l("Trotzdem speichern", "Save Anyway")) { dismiss(); model.startSave() }
                        .destructiveAction()
                        .accessibilityIdentifier("topology.save.confirm")
                    Button(l("Fehler ansehen", "Show Errors")) {
                        dismiss()
                        if let element = blocking.first(where: { $0.element != nil })?.element { model.reveal(element) }
                    }
                    .keyboardShortcut(.defaultAction)
                    .accessibilityIdentifier("topology.save.review")
                }
            }
        }
        .padding(20)
        .frame(width: 460)
    }

    private func symbol(_ kind: TopologyChange.Kind) -> String {
        switch kind { case .added: "plus.circle.fill"; case .removed: "minus.circle.fill"; case .changed: "pencil.circle.fill" }
    }
    private func color(_ kind: TopologyChange.Kind) -> Color {
        switch kind { case .added: palette.positive; case .removed: palette.danger; case .changed: palette.accent }
    }
}

struct TopologyDeletionSheet: View {
    let model: TopologyEditorModel
    let deletion: TopologyEditorModel.Deletion
    @Environment(\.language) private var l

    var body: some View {
        ConfirmationSheet(id: "topology.confirm-delete", title: title, message: message,
                          action: action) { model.confirmDeletion(deletion) }
    }

    private var action: String {
        switch deletion {
        case .interface: l("Trennen", "Detach")
        case .container, .composeFile: l("Entfernen", "Remove")
        case .elements, .rule: l("Löschen", "Delete")
        }
    }

    private var title: String {
        switch deletion {
        case .elements(let elements):
            elements.count == 1 ? l("\(TopologyStyle.kind(elements[0], l)) \(elements[0].name) löschen?", "Delete \(TopologyStyle.kind(elements[0], l)) \(elements[0].name)?")
                : l("\(elements.count) Elemente löschen?", "Delete \(elements.count) elements?")
        case .rule: l("Regel löschen?", "Delete rule?")
        case let .interface(vm, network): l("\(vm) von \(network) trennen?", "Detach \(vm) from \(network)?")
        case let .container(vm, name): l("Container \(name) von \(vm) entfernen?", "Remove container \(name) from \(vm)?")
        case let .composeFile(vm, file): l("\(file) von \(vm) entfernen?", "Remove \(file) from \(vm)?")
        }
    }

    private var message: String {
        guard let document = model.document else { return "" }
        var lines: [String] = []
        switch deletion {
        case .elements(let elements):
            if elements.count > 1 { lines.append(elements.map { TopologyStyle.kind($0, l) + " " + $0.name }.joined(separator: ", ")) }
            let vms = model.document?.vmsLost(deleting: elements) ?? []
            if !vms.isEmpty { lines.append(l("Diese VMs verlieren ihr letztes Netz und werden auch gelöscht: ", "These VMs lose their last network and are deleted too: ") + vms.joined(separator: ", ")) }
            var rest = document
            try? rest.delete(elements)
            let explicit = Set(elements)
            let routes = document.routes.filter { rest.route($0.name) == nil && !explicit.contains(.route($0.name)) }.map(\.name)
            let policies = document.policies.filter { rest.policy($0.name) == nil && !explicit.contains(.policy($0.name)) }.map(\.name)
            if !routes.isEmpty { lines.append(l("Routen: ", "Routes: ") + routes.joined(separator: ", ")) }
            if !policies.isEmpty { lines.append("Policies: " + policies.joined(separator: ", ")) }
            let left = (elements.compactMap { if case let .vm(name) = $0 { name } else { nil } } + vms).flatMap(document.remainingReferences(toVM:))
            if !left.isEmpty { lines.append(l("Verweise bleiben bestehen: ", "References remain: ") + left.joined(separator: ", ")) }
        case let .rule(policy, index):
            if let policy = document.policy(policy), policy.allow.indices.contains(index) {
                let rule = policy.allow[index]
                lines.append("\(policy.network) → \(rule.to) · \(rule.summary)")
            }
        case let .interface(vm, network):
            let routes = document.routes.filter { $0.via == vm && ($0.from == network || $0.to == network) }.map(\.name)
            if !routes.isEmpty { lines.append(l("Diese Routen werden auch gelöscht: ", "These routes are deleted too: ") + routes.joined(separator: ", ")) }
        case .container:
            lines.append(l("Apply stoppt und löscht den Container. Volumes bleiben erhalten.",
                           "Apply stops and deletes the container. Volumes are kept."))
        case let .composeFile(vm, file):
            let project = TopologyDocument.ComposeFile(file: file).projectName(vm: vm)
            lines.append(l("Apply fährt das Compose-Projekt \(project) herunter (ohne Volumes). Die Datei bleibt erhalten.",
                           "Apply takes the Compose project \(project) down (keeping volumes). The file stays."))
        }
        lines.append(l("Wirksam erst nach dem Speichern und Plan/Apply.", "Takes effect after saving and plan/apply."))
        return lines.joined(separator: "\n")
    }
}

struct TopologyDropSheet: View {
    let model: TopologyEditorModel
    let drop: TopologyEditorModel.Drop
    @Environment(\.dismiss) private var dismiss
    @Environment(\.language) private var l

    var body: some View {
        let vm = model.document?.vm(drop.vm)
        let attached = vm?.ip(on: drop.network) != nil
        let home = vm?.nics.first?.network ?? ""
        VStack(alignment: .leading, spacing: 14) {
            Text("\(drop.vm) → \(drop.network)").font(.headline)
            Text(attached ? l("\(drop.vm) ist bereits an \(drop.network) angeschlossen.", "\(drop.vm) is already attached to \(drop.network).")
                 : l("Anschließen behält die bisherigen Netze. Verschieben ersetzt \(home).", "Attach keeps the current networks. Move replaces \(home)."))
                .fixedSize(horizontal: false, vertical: true)
            HStack {
                Button(l("Abbrechen", "Cancel")) { dismiss() }
                    .keyboardShortcut(.cancelAction).accessibilityIdentifier("topology.drop.cancel")
                Spacer()
                if attached {
                    Button(l("Als erstes Netz verwenden", "Use as first network")) { act { try $0.assignPrimary(drop.vm, to: drop.network) } }
                        .accessibilityIdentifier("topology.drop.primary")
                } else {
                    Button(l("Verschieben", "Move")) { act { try $0.reassign(drop.vm, from: home, to: drop.network) } }
                        .accessibilityIdentifier("topology.drop.move")
                    Button(l("Anschließen", "Attach")) { act { try $0.attach(drop.vm, to: drop.network) } }
                        .keyboardShortcut(.defaultAction).accessibilityIdentifier("topology.drop.attach")
                }
            }
        }
        .padding(20)
        .frame(width: 380)
    }

    private func act(_ edit: @escaping (inout TopologyDocument) throws -> Void) {
        dismiss()
        if model.change(edit) { model.reveal(.vm(drop.vm)) }
    }
}
