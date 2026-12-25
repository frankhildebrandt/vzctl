import SupervisorKit
import SwiftUI

/// systemd units of one guest as a sortable table. The selected unit's
/// actions live in the title bar and in the row context menu.
struct VMServices: View {
    @Environment(\.language) private var l
    @Environment(\.workspacePalette) private var palette
    let id: String
    let client: SupervisorClient
    @State private var type = "service"
    @State private var query = ""
    @State private var filter = VMUnitStateFilter.all
    @State private var inventory = VMUnitInventory()
    @State private var selection: VMUnit.ID?
    @State private var available: Bool?
    @State private var readError: NativeMessage?
    @State private var actionError: NativeMessage?
    @State private var detail: VMUnit?
    @State private var pending: Control?
    @State private var busy = false
    @State private var revision = 0

    private struct Control: Identifiable {
        let action: VMAction
        let unit: String
        var id: String { unit }
    }
    private struct Request: Equatable { let type: String; let revision: Int }

    private var selected: VMUnit? { inventory.units.first { $0.id == selection } }

    var body: some View {
        let rows = inventory.matching(filter, query: query)
        VStack(alignment: .leading, spacing: 10) {
            filters
            if let error = actionError ?? readError { Label(error.text(l), systemImage: "exclamationmark.triangle").textSelection(.enabled) }
            if available == false {
                Text(l("systemd ist auf diesem Gast nicht verfügbar.", "systemd is unavailable on this guest."))
            } else if available == nil && readError == nil {
                ProgressView().frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                table(rows).overlay { emptyState(rows) }
            }
        }
        .disabled(busy)
        .toolbar { unitActions }
        .task(id: Request(type: type, revision: revision)) { await poll() }
        .sheet(item: $pending) { item in
            ConfirmationSheet(id: "vm.confirm", title: l("Dienst steuern?", "Control service?"),
                              message: l("\(item.unit) auf \(id)", "\(item.unit) on \(id)"),
                              action: item.action == .stop ? l("Stoppen", "Stop") : l("Neustarten", "Restart")) { control(item) }
        }
        .sheet(item: $detail) { VMUnitDetail(unit: $0) }
    }

    private var filters: some View {
        HStack(spacing: 10) {
            WorkspaceSearchField(prompt: l("Name oder Beschreibung suchen", "Search name or description"), text: $query,
                                 identifier: "vm.services.search")
                .frame(maxWidth: 320)
            Picker(l("Zustand", "State"), selection: $filter) {
                ForEach(VMUnitStateFilter.allCases, id: \.self) { state in
                    let label = state.title(l)
                    Text(available == true ? "\(label) (\(inventory.count(state)))" : label).tag(state)
                }
            }
            .pickerStyle(.segmented).labelsHidden().fixedSize()
            .accessibilityElement(children: .contain)
            .accessibilityLabel(l("Zustand", "State"))
            .accessibilityIdentifier("vm.services.state-filter")
            Spacer()
            Picker(l("Typ", "Type"), selection: $type) {
                Text(l("Dienste", "Services")).tag("service")
                Text(l("Timer", "Timers")).tag("timer")
                Text("Sockets").tag("socket")
            }
            .pickerStyle(.menu).fixedSize()
            .accessibilityIdentifier("vm.services.type")
            .onChange(of: type) { query = ""; filter = .all; selection = nil }
        }
    }

    private func table(_ rows: [VMUnit]) -> some View {
        Table(rows, selection: $selection) {
            TableColumn("Unit") { unit in
                Text(unit.name).fontWeight(.medium).accessibilityIdentifier("vm.services.unit." + unit.name)
            }
            .width(min: 160, ideal: 240)
            TableColumn(l("Beschreibung", "Description")) { unit in
                Text(unit.description ?? "").foregroundStyle(palette.muted)
            }
            TableColumn(l("Zustand", "State")) { unit in
                let style = Self.style(unit, palette)
                Label(Self.state(unit, l), systemImage: style.symbol).foregroundStyle(style.color)
                    .help("\(unit.active)/\(unit.sub)").accessibilityValue("\(unit.active)/\(unit.sub)")
            }
            .width(min: 110, ideal: 130, max: 160)
        }
        .workspaceTable()
        .background(palette.surface, in: RoundedRectangle(cornerRadius: 12))
        .overlay { RoundedRectangle(cornerRadius: 12).strokeBorder(palette.line).allowsHitTesting(false) }
        .contextMenu(forSelectionType: VMUnit.ID.self) { ids in
            if let unit = inventory.units.first(where: { ids.contains($0.id) }) { menuItems(unit) }
        } primaryAction: { ids in
            if let unit = inventory.units.first(where: { ids.contains($0.id) }) { show(unit) }
        }
        .accessibilityIdentifier("vm.services.table")
    }

    @ViewBuilder private func emptyState(_ rows: [VMUnit]) -> some View {
        if readError == nil && inventory.units.isEmpty {
            ContentUnavailableView(l("Keine Units vorhanden.", "No units available."), systemImage: "gearshape.2")
        } else if readError == nil && rows.isEmpty {
            ContentUnavailableView {
                Label(l("Keine Units passen zu den Filtern.", "No units match the current filters."), systemImage: "line.3.horizontal.decrease")
            } actions: {
                Button(l("Filter zurücksetzen", "Clear filters")) { query = ""; filter = .all }
            }
            .accessibilityIdentifier("vm.services.no-matches")
        }
    }

    /// Start, stop, restart and details of the selected unit.
    @ToolbarContentBuilder private var unitActions: some ToolbarContent {
        ToolbarSpacer(.fixed)
        ToolbarItemGroup {
            let unit = selected
            // Only the actions that fit the selected unit's state, to keep the
            // title bar short enough for a default-sized window.
            if unit?.isRunning == true {
                Button(l("Stoppen …", "Stop…"), systemImage: "stop.fill") { unit.map { ask(.stop, $0) } }
                    .disabled(busy)
                    .help(l("Ausgewählte Unit stoppen …", "Stop the selected unit…"))
                    .accessibilityIdentifier("vm.services.stop")
                Button(l("Neustarten …", "Restart…"), systemImage: "arrow.clockwise") { unit.map { ask(.restart, $0) } }
                    .disabled(busy)
                    .help(l("Ausgewählte Unit neu starten …", "Restart the selected unit…"))
                    .accessibilityIdentifier("vm.services.restart")
            } else {
                Button(l("Starten", "Start"), systemImage: "play.fill") { unit.map(start) }
                    .disabled(unit == nil || busy)
                    .help(l("Ausgewählte Unit starten", "Start the selected unit"))
                    .accessibilityIdentifier("vm.services.start")
            }
            Button(l("Details", "Details"), systemImage: "info.circle") { unit.map(show) }
                .disabled(unit == nil || busy)
                .help(l("Details der Unit", "Unit details"))
                .accessibilityIdentifier("vm.services.info")
        }
    }

    @ViewBuilder private func menuItems(_ unit: VMUnit) -> some View {
        if unit.isRunning {
            Button(l("Stoppen …", "Stop…"), systemImage: "stop.fill") { ask(.stop, unit) }
            Button(l("Neustarten …", "Restart…"), systemImage: "arrow.clockwise") { ask(.restart, unit) }
        } else {
            Button(l("Starten", "Start"), systemImage: "play.fill") { start(unit) }
        }
        Divider()
        Button(l("Details", "Details"), systemImage: "info.circle") { show(unit) }
        Button(l("Namen kopieren", "Copy name"), systemImage: "doc.on.doc") { ProjectFolder.copy(unit.name) }
    }

    /// Reloads the units every five seconds until the type or revision changes.
    /// A failed read keeps the last units and is retried.
    private func poll() async {
        inventory = VMUnitInventory(); available = nil; readError = nil
        let selectedType = type
        while !Task.isCancelled {
            do {
                let enabled = try await client.systemdAvailable(id: id)
                let rows = enabled ? try await client.units(id: id, type: selectedType) : []
                try Task.checkCancellation()
                available = enabled
                inventory = VMUnitInventory(rows)
                readError = nil
            } catch { if !Task.isCancelled { readError = NativeMessage(error) } }
            try? await Task.sleep(for: .seconds(5))
        }
    }

    static func style(_ unit: VMUnit, _ palette: WorkspacePalette) -> (symbol: String, color: Color) {
        switch (unit.active.lowercased(), unit.sub.lowercased()) {
        case ("failed", _), (_, "failed"): ("exclamationmark.octagon.fill", palette.danger)
        case _ where unit.isRunning: ("circle.fill", palette.positive)
        case ("inactive", _), ("active", "exited"): ("circle", palette.muted)
        case ("activating", _), ("deactivating", _), ("reloading", _): ("clock", palette.accent)
        default: ("questionmark.circle", palette.warning)
        }
    }

    /// systemd reports English states; the raw pair stays in the tooltip.
    static func state(_ unit: VMUnit, _ l: NativeLanguage) -> String {
        switch (unit.active.lowercased(), unit.sub.lowercased()) {
        case ("failed", _), (_, "failed"): l("Fehlgeschlagen", "Failed")
        case (_, "running"): l("Läuft", "Running")
        case ("active", "exited"): l("Beendet", "Exited")
        case ("active", "waiting"), ("active", "elapsed"): l("Wartet", "Waiting")
        case ("active", "listening"): l("Lauscht", "Listening")
        case ("active", "mounted"), ("active", "plugged"): l("Eingehängt", "Mounted")
        case ("active", _): l("Aktiv", "Active")
        case ("inactive", _): l("Inaktiv", "Inactive")
        case ("activating", _): l("Startet", "Starting")
        case ("deactivating", _): l("Stoppt", "Stopping")
        case ("reloading", _): l("Lädt neu", "Reloading")
        default: "\(unit.active)/\(unit.sub)"
        }
    }

    private func ask(_ action: VMAction, _ unit: VMUnit) { pending = Control(action: action, unit: unit.name) }
    private func start(_ unit: VMUnit) { control(Control(action: .start, unit: unit.name)) }

    private func show(_ unit: VMUnit) {
        busy = true
        actionError = nil
        Task {
            defer { busy = false }
            do { detail = try await client.unit(id: id, name: unit.name) }
            catch { actionError = NativeMessage(error) }
        }
    }

    private func control(_ item: Control) {
        busy = true
        actionError = nil
        Task {
            defer { busy = false }
            do { try await client.controlUnit(item.action, id: id, name: item.unit); revision += 1 }
            catch { actionError = NativeMessage(error) }
        }
    }
}

/// Read-only facts of one unit.
private struct VMUnitDetail: View {
    @Environment(\.language) private var l
    @Environment(\.dismiss) private var dismiss
    let unit: VMUnit

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text(unit.name).font(.title3.bold())
            Form {
                if let description = unit.description { LabeledContent(l("Beschreibung", "Description"), value: description) }
                LabeledContent(l("Zustand", "State"), value: VMServices.state(unit, l) + " (\(unit.active)/\(unit.sub))")
                if let path = unit.fragment { LabeledContent(l("Datei", "File"), value: path) }
                if let file = unit.unit_file { LabeledContent(l("Aktivierung", "Enablement"), value: file) }
            }
            .formStyle(.grouped).textSelection(.enabled)
            HStack { Spacer(); Button(l("Schließen", "Close")) { dismiss() }.keyboardShortcut(.cancelAction) }
        }
        .padding(20).frame(width: 460)
    }
}
