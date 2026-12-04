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
            TopologyBar(model: model)
            Divider()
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
    }

    private func inspector(_ document: TopologyDocument) -> some View {
        TopologyInspector(model: model, document: document, openVM: openVM)
    }

    @ViewBuilder private func content(_ document: TopologyDocument) -> some View {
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

// MARK: - Bar

private struct TopologyBar: View {
    @Bindable var model: TopologyEditorModel
    @Environment(\.workspacePalette) private var palette
    @Environment(\.language) private var l

    private enum Density { case full, medium, compact }

    var body: some View {
        ViewThatFits(in: .horizontal) {
            row(.full)
            row(.medium)
            row(.compact)
        }
        .padding(.horizontal, 12)
        .frame(height: 46)
        .background(palette.surface)
    }

    private func row(_ density: Density) -> some View {
        HStack(spacing: density == .compact ? 6 : 10) {
            picker(icons: density == .compact)
            Divider().frame(height: 18)
            button(l("Netz", "Network"), "network.badge.shield.half.filled", "plus.rectangle.on.rectangle", id: "topology.add.net",
                   help: l("Netz anlegen", "Create network"), titled: density == .full) { model.createNetwork() }
            button("VM", "desktopcomputer", "plus.square", id: "topology.add.vm",
                   help: l("VM anlegen", "Create VM"), titled: density == .full) { model.createVM() }
                .disabled(model.document?.networks.isEmpty != false)
            Divider().frame(height: 18)
            icon(l("Widerrufen", "Undo"), "arrow.uturn.backward", id: "topology.undo") { model.undo() }
                .keyboardShortcut("z", modifiers: .command)
                .disabled(!model.canUndo || model.isTyping)
            icon(l("Wiederholen", "Redo"), "arrow.uturn.forward", id: "topology.redo") { model.redo() }
                .keyboardShortcut("z", modifiers: [.command, .shift])
                .disabled(!model.canRedo || model.isTyping)
            Spacer(minLength: 4)
            problems(titled: density == .full)
            if model.view == .map { zoom(density) }
            icon(l("Eigenschaften ein- oder ausblenden", "Show or hide inspector"), "sidebar.trailing", id: "topology.inspector-toggle") {
                model.inspectorVisible.toggle()
            }
            save(titled: density != .compact)
        }
    }

    private func picker(icons: Bool) -> some View {
        Picker(l("Ansicht", "View"), selection: $model.view) {
            ForEach(TopologyView.allCases) { view in
                if icons { Image(systemName: view.symbol).accessibilityLabel(view.label(l)).help(view.label(l)).tag(view) }
                else { Text(view.label(l)).tag(view) }
            }
        }
        .pickerStyle(.segmented).labelsHidden().fixedSize()
        .accessibilityLabel(l("Ansicht", "View"))
        .accessibilityIdentifier("topology.view")
    }

    private func button(_ title: String, _ symbol: String, _ compactSymbol: String, id: String, help: String, titled: Bool,
                        action: @escaping () -> Void) -> some View {
        Button(action: action) {
            if titled { Label(title, systemImage: "plus").labelStyle(.titleAndIcon) }
            else { HStack(spacing: 2) { Image(systemName: "plus"); Text(title).fixedSize() }.font(.callout) }
        }
        .help(help)
        .accessibilityLabel(help)
        .disabled(!model.canEdit)
        .accessibilityIdentifier(id)
    }

    private func icon(_ title: String, _ symbol: String, id: String, action: @escaping () -> Void) -> some View {
        Button(title, systemImage: symbol, action: action)
            .labelStyle(.iconOnly).buttonStyle(.borderless)
            .help(title)
            .accessibilityIdentifier(id)
    }

    @ViewBuilder private func problems(titled: Bool) -> some View {
        let errors = model.issues.filter { $0.severity == .error }.count
        let warnings = model.issues.filter { $0.severity == .warning }.count
        if errors + warnings > 0 {
            Menu {
                ForEach(model.issues) { issue in
                    Button(issue.message.text(l)) { if let element = issue.element { model.reveal(element) } }
                }
            } label: {
                Label("\(errors + warnings)", systemImage: errors > 0 ? "exclamationmark.octagon.fill" : "exclamationmark.triangle.fill")
                    .foregroundStyle(errors > 0 ? palette.danger : palette.warning)
            }
            .menuStyle(.button).buttonStyle(.borderless).fixedSize()
            .help(l("Probleme", "Problems"))
            .accessibilityLabel(l("\(errors + warnings) Probleme", "\(errors + warnings) problems"))
            .accessibilityIdentifier("topology.problems")
        } else if titled {
            Label(l("Geprüft", "Checked"), systemImage: "checkmark.circle").font(.callout).foregroundStyle(palette.positive).fixedSize()
        }
    }

    @ViewBuilder private func zoom(_ density: Density) -> some View {
        if density == .full {
            HStack(spacing: 4) {
                icon(l("Verkleinern", "Zoom out"), "minus.magnifyingglass", id: "topology.zoom.out") { model.zoomOut() }
                Button("\(Int((model.effectiveZoom * 100).rounded())) %") { model.actualSize() }
                    .buttonStyle(.borderless).monospacedDigit().frame(minWidth: 44)
                    .help(l("Originalgröße", "Actual size"))
                    .accessibilityIdentifier("topology.zoom.actual")
                icon(l("Vergrößern", "Zoom in"), "plus.magnifyingglass", id: "topology.zoom.in") { model.zoomIn() }
                icon(l("Einpassen", "Fit"), "arrow.up.left.and.down.right.and.arrow.up.right.and.down.left", id: "topology.zoom.fit") { model.zoomToFit() }
            }
        } else {
            Menu {
                Button(l("Einpassen", "Fit")) { model.zoomToFit() }
                Button(l("Originalgröße", "Actual size")) { model.actualSize() }
                Button(l("Vergrößern", "Zoom in")) { model.zoomIn() }
                Button(l("Verkleinern", "Zoom out")) { model.zoomOut() }
            } label: { Image(systemName: "magnifyingglass") }
            .menuStyle(.button).buttonStyle(.borderless).fixedSize()
            .help("Zoom").accessibilityLabel("Zoom")
            .accessibilityIdentifier("topology.zoom")
        }
    }

    private func save(titled: Bool) -> some View {
        Button { model.requestSave() } label: {
            if model.saving { ProgressView().controlSize(.small) }
            else if titled { Text(l("Speichern", "Save")) }
            else { Image(systemName: "square.and.arrow.down") }
        }
        .buttonStyle(.borderedProminent)
        .keyboardShortcut("s", modifiers: .command)
        .disabled(!model.hasChanges || !model.canEdit)
        .fixedSize()
        .help(l("Änderungen ansehen und speichern", "Review and save changes"))
        .accessibilityLabel(l("Speichern", "Save"))
        .accessibilityIdentifier("topology.save")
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
        } else if let notice = model.notice {
            banner(palette.positive, "checkmark.circle.fill",
                   notice.text(l) + " " + l("Mit Plan/Apply aktivieren.", "Activate with plan/apply."), id: "topology.notice") {
                Button(l("Plan anzeigen", "Show plan"), action: showPlan)
                    .accessibilityIdentifier("topology.show-plan")
            }
        }
    }

    private func banner(_ color: Color, _ symbol: String, _ text: String, id: String, @ViewBuilder actions: () -> some View) -> some View {
        HStack(spacing: 10) {
            Image(systemName: symbol).foregroundStyle(color).accessibilityHidden(true)
            Text(text).textSelection(.enabled).fixedSize(horizontal: false, vertical: true).accessibilityIdentifier(id)
            Spacer(minLength: 4)
            actions()
            Button(l("Schließen", "Dismiss"), systemImage: "xmark") { model.dismissMessages() }
                .labelStyle(.iconOnly).buttonStyle(.borderless)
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
                          action: isDetach ? l("Trennen", "Detach") : l("Löschen", "Delete")) { model.confirmDeletion(deletion) }
    }

    private var isDetach: Bool { if case .interface = deletion { true } else { false } }

    private var title: String {
        switch deletion {
        case .elements(let elements):
            elements.count == 1 ? l("\(TopologyStyle.kind(elements[0], l)) \(elements[0].name) löschen?", "Delete \(TopologyStyle.kind(elements[0], l)) \(elements[0].name)?")
                : l("\(elements.count) Elemente löschen?", "Delete \(elements.count) elements?")
        case .rule: l("Regel löschen?", "Delete rule?")
        case let .interface(vm, network): l("\(vm) von \(network) trennen?", "Detach \(vm) from \(network)?")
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
