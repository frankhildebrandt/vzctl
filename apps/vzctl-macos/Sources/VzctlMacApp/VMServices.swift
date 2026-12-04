import SupervisorKit
import SwiftUI

enum VMUnitStateFilter: CaseIterable {
    case all, running, inactive

    func title(_ l: NativeLanguage) -> String {
        switch self {
        case .all: l("Alle", "All")
        case .running: l("Aktiv", "Running")
        case .inactive: l("Inaktiv", "Inactive")
        }
    }
}

extension VMUnit {
    var isRunning: Bool {
        active.lowercased() == "active" && ["running", "listening", "waiting"].contains(sub.lowercased())
    }
}

struct VMUnitInventory {
    let units: [VMUnit]
    private let runningCount: Int

    init(_ units: [VMUnit] = []) {
        self.units = units.sorted { lhs, rhs in
            if lhs.isRunning != rhs.isRunning { return lhs.isRunning }
            return lhs.name.localizedCompare(rhs.name) == .orderedAscending
        }
        runningCount = units.count(where: \.isRunning)
    }

    func count(_ filter: VMUnitStateFilter) -> Int {
        switch filter {
        case .all: units.count
        case .running: runningCount
        case .inactive: units.count - runningCount
        }
    }

    func matching(_ filter: VMUnitStateFilter, query: String) -> [VMUnit] {
        let term = query.trimmingCharacters(in: .whitespacesAndNewlines)
        return units.filter { unit in
            if filter == .running && !unit.isRunning { return false }
            if filter == .inactive && unit.isRunning { return false }
            return term.isEmpty || unit.name.localizedCaseInsensitiveContains(term)
                || unit.description?.localizedCaseInsensitiveContains(term) == true
        }
    }
}

struct VMServices: View {
    @Environment(\.language) private var l
    @Environment(\.workspacePalette) private var palette
    let id: String
    let client: SupervisorClient
    @State private var type = "service"
    @State private var query = ""
    @State private var filter = VMUnitStateFilter.all
    @State private var inventory = VMUnitInventory()
    @State private var available: Bool?
    @State private var error: NativeMessage?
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

    var body: some View {
        let rows = inventory.matching(filter, query: query)
        VStack(alignment: .leading) {
            Picker(l("Typ", "Type"), selection: $type) {
                Text(l("Dienste", "Services")).tag("service")
                Text(l("Timer", "Timers")).tag("timer")
                Text("Sockets").tag("socket")
            }.pickerStyle(.segmented)
            .onChange(of: type) { resetFilters() }
            HStack {
                TextField(l("Name oder Beschreibung suchen", "Search name or description"), text: $query)
                    .textFieldStyle(.roundedBorder)
                    .accessibilityIdentifier("vm.services.search")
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
                Button(l("Filter zurücksetzen", "Clear filters"), systemImage: "xmark.circle", action: resetFilters)
                    .labelStyle(.iconOnly)
                    .buttonStyle(.borderless)
                    .help(l("Filter zurücksetzen", "Clear filters"))
                    .disabled(query.isEmpty && filter == .all)
            }
            if let error { Label(error.text(l), systemImage: "exclamationmark.triangle").textSelection(.enabled) }
            if available == false {
                Text(l("systemd ist auf diesem Gast nicht verfügbar.", "systemd is unavailable on this guest."))
            } else if available == nil && error == nil { ProgressView() }
            else if inventory.units.isEmpty && error == nil { Text(l("Keine Units vorhanden.", "No units available.")) }
            else if rows.isEmpty && error == nil {
                Text(l("Keine Units passen zu den Filtern.", "No units match the current filters."))
                    .foregroundStyle(.secondary)
                    .accessibilityIdentifier("vm.services.no-matches")
            }
            List(rows) { unit in
                HStack {
                    Button { show(unit) } label: {
                        VStack(alignment: .leading) {
                            Text(unit.name).fontWeight(.medium)
                            if let description = unit.description { Text(description).foregroundStyle(.secondary).lineLimit(1) }
                        }
                    }
                    .buttonStyle(.plain)
                    .accessibilityIdentifier("vm.services.unit." + unit.name)
                    Spacer()
                    statusPill(unit)
                    if unit.isRunning {
                        Button(l("Stoppen …", "Stop…")) { pending = Control(action: .stop, unit: unit.name) }
                            .accessibilityIdentifier("vm.services.stop." + unit.name)
                        Button(l("Neustarten …", "Restart…")) { pending = Control(action: .restart, unit: unit.name) }
                            .accessibilityIdentifier("vm.services.restart." + unit.name)
                    } else {
                        Button(l("Starten", "Start")) { control(Control(action: .start, unit: unit.name)) }
                    }
                }
                .alignmentGuide(.listRowSeparatorLeading) { $0[.leading] }
            }
        }
        .disabled(busy)
        .task(id: Request(type: type, revision: revision)) {
            inventory = VMUnitInventory(); available = nil; error = nil
            let selectedType = type
            do {
                while !Task.isCancelled {
                    let enabled = try await client.systemdAvailable(id: id)
                    let rows = enabled ? try await client.units(id: id, type: selectedType) : []
                    try Task.checkCancellation()
                    available = enabled
                    inventory = VMUnitInventory(rows)
                    try await Task.sleep(for: .seconds(5))
                }
            } catch { if !Task.isCancelled { self.error = NativeMessage(error) } }
        }
        .sheet(item: $pending) { item in
            ConfirmationSheet(id: "vm.confirm", title: l("Dienst steuern?", "Control service?"),
                              message: l("\(item.unit) auf \(id)", "\(item.unit) on \(id)"),
                              action: item.action == .stop ? l("Stoppen", "Stop") : l("Neustarten", "Restart")) { control(item) }
        }
        .sheet(item: $detail) { unit in
            VStack(alignment: .leading, spacing: 12) {
                Text(unit.name).font(.headline)
                if let description = unit.description { Text(description) }
                Text(Self.state(unit, l) + " (\(unit.active)/\(unit.sub))")
                if let path = unit.fragment { Text(path).textSelection(.enabled) }
                if let file = unit.unit_file { Text(file) }
                Button(l("Schließen", "Close")) { detail = nil }.keyboardShortcut(.cancelAction)
            }.padding(20)
        }
    }

    private func resetFilters() {
        query = ""
        filter = .all
    }

    private func statusPill(_ unit: VMUnit) -> some View {
        let style: (String, Color)
        switch (unit.active.lowercased(), unit.sub.lowercased()) {
        case ("failed", _), (_, "failed"): style = ("exclamationmark.octagon", palette.danger)
        case _ where unit.isRunning: style = ("checkmark.circle", palette.positive)
        case ("inactive", _), ("active", "exited"): style = ("pause.circle", palette.muted)
        case ("activating", _), ("deactivating", _), ("reloading", _): style = ("clock", palette.accent)
        default: style = ("questionmark.circle", palette.warning)
        }
        let raw = "\(unit.active)/\(unit.sub)"
        return WorkspaceStatusPill(title: Self.state(unit, l), symbol: style.0, color: style.1)
            .help(raw)
            .accessibilityValue(raw)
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

    private func show(_ unit: VMUnit) {
        busy = true
        Task {
            defer { busy = false }
            do { detail = try await client.unit(id: id, name: unit.name) }
            catch { self.error = NativeMessage(error) }
        }
    }

    private func control(_ item: Control) {
        busy = true
        Task {
            defer { busy = false }
            do { try await client.controlUnit(item.action, id: id, name: item.unit); revision += 1 }
            catch { self.error = NativeMessage(error) }
        }
    }
}
