import SupervisorKit
import SwiftUI

struct VMServices: View {
    let id: String
    let client: SupervisorClient
    @State private var type = "service"
    @State private var query = ""
    @State private var units: [VMUnit] = []
    @State private var available: Bool?
    @State private var error: String?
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
        VStack(alignment: .leading) {
            Picker("Typ", selection: $type) {
                Text("Dienste").tag("service")
                Text("Timer").tag("timer")
                Text("Sockets").tag("socket")
            }.pickerStyle(.segmented)
            TextField("Name oder Beschreibung suchen", text: $query)
            if let error { Label(error, systemImage: "exclamationmark.triangle").textSelection(.enabled) }
            if available == false {
                Text("systemd ist auf diesem Gast nicht verfügbar.")
            } else if available == nil && error == nil { ProgressView() }
            else if units.isEmpty && error == nil { Text("Keine Units vorhanden.") }
            List(units.filter { query.isEmpty || ($0.name + " " + ($0.description ?? "")).localizedCaseInsensitiveContains(query) }) { unit in
                HStack {
                    Button { show(unit) } label: {
                        VStack(alignment: .leading) {
                            Text(unit.name).fontWeight(.medium)
                            if let description = unit.description { Text(description).foregroundStyle(.secondary).lineLimit(1) }
                        }
                    }.buttonStyle(.plain)
                    Spacer()
                    Text("\(unit.active)/\(unit.sub)")
                        .foregroundStyle(unit.active == "failed" ? Color.red : Color.secondary)
                    if unit.active == "active" {
                        Button("Stoppen") { pending = Control(action: .stop, unit: unit.name) }
                        Button("Neustarten") { pending = Control(action: .restart, unit: unit.name) }
                    } else {
                        Button("Starten") { control(Control(action: .start, unit: unit.name)) }
                    }
                }
            }
        }
        .disabled(busy)
        .task(id: Request(type: type, revision: revision)) {
            units = []; available = nil; error = nil
            let selectedType = type
            do {
                while !Task.isCancelled {
                    let enabled = try await client.systemdAvailable(id: id)
                    let rows = enabled ? try await client.units(id: id, type: selectedType) : []
                    try Task.checkCancellation()
                    available = enabled
                    units = rows.sorted { $0.name < $1.name }
                    try await Task.sleep(for: .seconds(5))
                }
            } catch { if !Task.isCancelled { self.error = error.localizedDescription } }
        }
        .sheet(item: $pending) { item in
            VMConfirmation(title: "Dienst steuern?", message: "\(item.unit) auf \(id)",
                           action: item.action == .stop ? "Stoppen" : "Neustarten") { control(item) }
        }
        .sheet(item: $detail) { unit in
            VStack(alignment: .leading, spacing: 12) {
                Text(unit.name).font(.headline)
                if let description = unit.description { Text(description) }
                Text("\(unit.active)/\(unit.sub)")
                if let path = unit.fragment { Text(path).textSelection(.enabled) }
                if let file = unit.unit_file { Text(file) }
                Button("Schließen") { detail = nil }.keyboardShortcut(.cancelAction)
            }.padding(20)
        }
    }

    private func show(_ unit: VMUnit) {
        busy = true
        Task {
            defer { busy = false }
            do { detail = try await client.unit(id: id, name: unit.name) }
            catch { self.error = error.localizedDescription }
        }
    }

    private func control(_ item: Control) {
        busy = true
        Task {
            defer { busy = false }
            do { try await client.controlUnit(item.action, id: id, name: item.unit); revision += 1 }
            catch { self.error = error.localizedDescription }
        }
    }
}
