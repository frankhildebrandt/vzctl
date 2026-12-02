import SupervisorKit
import SwiftUI

private extension String {
    var nonEmpty: String? { isEmpty ? nil : self }
}

/// Every sheet keeps its original VM ID and registry entry for its entire life,
/// including while a confirmation or a worker request is pending.
struct VMManagementButton: View {
    let model: ProjectWindowModel
    let client: SupervisorClient
    let vmID: String?
    @State private var opened = false

    var body: some View {
        Button(vmID == nil ? "VM erstellen …" : "VM verwalten …") { opened = true }
            .accessibilityIdentifier(vmID == nil ? "vm.create" : "vm.manage")
            .sheet(isPresented: $opened) {
                if let vmID {
                    VMManagement(model: model, client: client, id: vmID, project: model.selectedProject)
                } else {
                    VMCreateSheet(model: model, client: client, project: model.selectedProject)
                }
            }
    }
}

private struct VMCreateSheet: View {
    let model: ProjectWindowModel
    let client: SupervisorClient
    let project: SupervisorProject?
    @State private var stack: VMStack?
    @State private var ready = false
    @State private var error: String?
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        Group {
            if ready {
                VMEditor(mode: .create, vmID: nil, stack: stack, inspection: nil) { id, fields in
                    guard !model.vms.contains(where: { $0.id == id }) else {
                        throw VMManagementError("Diese VM ist bereits vorhanden.")
                    }
                    _ = try await client.editVM(.create, id: id, stack: stack, fields: fields, present: false)
                    model.refresh()
                    // A declared VM appears as missing until its first Apply.
                    if stack == nil { model.selectVM(id) }
                }
            } else if let error {
                VStack { Text(error); Button("Schließen") { dismiss() } }.padding()
            } else { ProgressView().padding() }
        }
        .task {
            do {
                if let project { stack = try await client.vmConfiguration(project) }
                ready = true
            } catch { if !Task.isCancelled { self.error = error.localizedDescription } }
        }
    }
}

private struct VMManagement: View {
    let model: ProjectWindowModel
    let client: SupervisorClient
    let id: String
    let project: SupervisorProject?
    @Environment(\.dismiss) private var dismiss
    @State private var section = Section.overview
    @State private var stack: VMStack?
    @State private var contextReady = false
    @State private var mounts: [VMMount] = []
    @State private var stats: VMStats?
    @State private var serial: [String] = []
    private struct Editing: Identifiable {
        let mode: VMEditorMode
        let stack: VMStack?
        let inspection: VMInspection?
        var id: VMEditorMode { mode }
    }
    @State private var editor: Editing?
    @State private var confirm: Confirmation?
    @State private var busy = false
    @State private var message: String?
    @State private var error: String?
    @State private var dataError: String?
    @State private var contextError: String?
    @State private var revision = 0

    enum Section: String, CaseIterable { case overview = "Übersicht", mounts = "Mounts", services = "Dienste", inspect = "Inspect", serial = "Serielles Log" }
    enum Confirmation: Identifiable {
        var id: String { button }
        case lifecycle(VMAction), delete, unmount(tag: String, target: String)
        var button: String {
            switch self {
            case .lifecycle(.stop): "Stoppen"
            case .lifecycle: "Neustarten"
            case .delete: "Löschen"
            case .unmount: "Aushängen"
            }
        }
    }
    private var inspection: VMInspection? { model.inspection.flatMap { $0.vm.id == id ? $0 : nil } }
    private var declaration: VMDeclaration? { stack?.config.vms[String(id.split(separator: "/").last ?? "")] }
    private var present: Bool { inspection?.vm.present == true }
    private var stable: Bool { ["running", "stopped", "failed"].contains(inspection?.vm.state) }
    private var editable: Bool { contextReady && inspection != nil && (stable || !present) }
    private var revisionKey: String {
        [section.rawValue, String(revision), inspection?.vm.state ?? "", String(inspection?.supports("stats") == true)].joined(separator: "/")
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                VStack(alignment: .leading) {
                    Text(id).font(.title2.bold()).textSelection(.enabled)
                    if declaration != nil { Text("Deklariert in hypernetwork.config.yaml").foregroundStyle(.secondary) }
                }
                Spacer()
                Button("Schließen") { dismiss() }.keyboardShortcut(.cancelAction).accessibilityIdentifier("vm.manage.close")
            }
            Picker("VM-Bereich", selection: $section) {
                ForEach(Section.allCases, id: \.self) { Text($0.rawValue).tag($0) }
            }.pickerStyle(.segmented)
            if let message { Text(message).foregroundStyle(.secondary).textSelection(.enabled) }
            if let error { problem(error) }
            if let contextError {
                HStack { problem(contextError); Button("Erneut laden") { revision += 1 } }
            }
            if let dataError { problem(dataError) }
            switch section {
            case .overview: overview
            case .mounts: mountList
            case .services:
                if inspection?.supports("systemd") == true { VMServices(id: id, client: client) }
                else { Text(guestStatus("Der Gast unterstützt systemd nicht.")) }
            case .serial:
                if !present || (serial.isEmpty && dataError == nil) { Text("Keine seriellen Logzeilen vorhanden.") }
                else {
                    ScrollView {
                        Text(verbatim: serial.joined(separator: "\n")).textSelection(.enabled).font(.body.monospaced())
                            .frame(maxWidth: .infinity, alignment: .leading)
                    }
                }
            case .inspect:
                ScrollView {
                    Text(inspection?.inspectJSON.nonEmpty ?? "Keine Laufzeitdaten vorhanden.")
                        .font(.body.monospaced()).textSelection(.enabled).frame(maxWidth: .infinity, alignment: .leading)
                }
            }
            Spacer(minLength: 0)
        }
        .padding(20)
        .frame(minWidth: 620, minHeight: 420)
        .disabled(busy)
        .interactiveDismissDisabled(busy)
        .task(id: revision) {
            contextReady = false; contextError = nil
            do {
                let owner = try await client.vmStack(id: id, in: project)
                try Task.checkCancellation()
                stack = owner
                contextReady = true
            } catch { if !Task.isCancelled { contextError = error.localizedDescription } }
        }
        .task(id: revisionKey) {
            stats = nil; mounts = []; serial = []; dataError = nil
            do {
                if section == .mounts && present {
                    let rows = try await client.mounts(id: id)
                    try Task.checkCancellation()
                    mounts = rows
                }
                if section == .serial && present {
                    do {
                        let lines = try await client.serialLog(id: id)
                        try Task.checkCancellation()
                        serial = lines
                    } catch let error as SupervisorAPIError where inspection?.vm.state == "stopped" && error.message.hasPrefix("serial log missing:") {
                        serial = []
                    }
                }
                while section == .overview && inspection?.supports("stats") == true {
                    let latest = try await client.stats(id: id)
                    try Task.checkCancellation()
                    stats = latest
                    try await Task.sleep(for: .seconds(5))
                }
            } catch { if !Task.isCancelled { dataError = error.localizedDescription } }
        }
        .sheet(item: $editor) { editing in
            VMEditor(mode: editing.mode, vmID: id, stack: editing.stack, inspection: editing.inspection) { _, fields in
                do {
                    message = try await client.editVM(editing.mode.action, id: id, stack: editing.stack, fields: fields,
                                                      present: editing.inspection?.vm.present == true)
                    if editing.mode == .mount { section = .overview }
                    refresh()
                } catch {
                    refresh()
                    throw error
                }
            }
        }
        .sheet(item: $confirm) { choice in
            VMConfirmation(title: choice.button + "?", message: confirmationMessage(choice),
                           action: choice.button) { perform(choice) }
        }
    }

    private func confirmationMessage(_ choice: Confirmation) -> String {
        switch choice {
        case .delete: "\(id) und die zugehörigen VM-Daten werden gelöscht."
        case .unmount(_, let target): "\(target) von \(id) aushängen?"
        case .lifecycle: "Die laufenden Dienste von \(id) werden unterbrochen."
        }
    }

    private func problem(_ text: String) -> some View {
        Label(text, systemImage: "exclamationmark.triangle").textSelection(.enabled)
    }

    private func guestStatus(_ unsupported: String) -> String {
        guard present else { return "Die VM ist noch nicht angelegt." }
        if inspection?.vm.state == "stopped" { return "Die VM ist gestoppt." }
        if let error = inspection?.agentError { return error }
        if inspection?.guestReady != true { return "Guest-Agent nicht bereit (\(inspection?.agentState ?? "unbekannt"))." }
        return unsupported
    }

    private var overview: some View {
        VStack(alignment: .leading, spacing: 14) {
            LabeledContent("Zustand", value: inspection?.vm.state ?? "unbekannt")
            if let cpus = inspection?.cpus, let memory = inspection?.memoryMiB {
                LabeledContent("Ressourcen", value: "\(cpus) vCPU · \(memory) MiB")
            }
            if let agent = inspection?.agentState, inspection?.vm.state != "stopped" {
                LabeledContent("Guest-Agent", value: agent)
            }
            if let issue = inspection?.agentError, inspection?.vm.state != "stopped" { problem(issue) }
            if let caps = inspection?.capabilities, !caps.isEmpty {
                LabeledContent("Fähigkeiten", value: caps.sorted().joined(separator: ", ")).lineLimit(2)
            }
            if let stats {
                HStack {
                    if let cpu = stats.cpu.percent { Text("CPU \(cpu, specifier: "%.1f") %") }
                    if let used = stats.memory.used_mib, let total = stats.memory.total_mib {
                        Text("RAM \(Int(used)) / \(Int(total)) MiB")
                    }
                    if let read = stats.disk?.read_iops, let write = stats.disk?.write_iops {
                        Text("IOPS ↓ \(read, specifier: "%.1f") ↑ \(write, specifier: "%.1f")")
                    }
                }
            }
            HStack {
                if inspection?.vm.state == "running" {
                    Button("Stoppen …") { confirm = .lifecycle(.stop) }
                    Button("Neustarten …") { confirm = .lifecycle(.restart) }
                } else if present && stable { Button("Starten") { perform(.lifecycle(.start)) } }
                Button("Ressourcen ändern …") { edit(.resources) }.disabled(!editable)
                    .accessibilityIdentifier("vm.resources")
                Button("Ersetzen …") { edit(.replace) }.disabled(!editable).accessibilityIdentifier("vm.replace")
                Button("Löschen …", role: .destructive) { confirm = .delete }.disabled(!editable)
                    .accessibilityIdentifier("vm.delete")
            }
            if present && inspection?.vm.state == "running" {
                Divider()
                LabeledContent("Serielle Konsole") {
                    Text("vzctl vm attach \(id)").font(.body.monospaced()).textSelection(.enabled)
                    Button("Befehl kopieren") {
                        NSPasteboard.general.clearContents()
                        NSPasteboard.general.setString("vzctl vm attach \(id)", forType: .string)
                    }
                }
            }
        }
    }

    private var mountList: some View {
        VStack(alignment: .leading) {
            Button("Mount hinzufügen …") { edit(.mount) }.disabled(!editable).accessibilityIdentifier("vm.mount")
            if let declaration {
                Text("Projekt-Mounts").font(.headline)
                ForEach(declaration.mounts, id: \.target) { item in
                    mountRow(source: item.source, target: item.target, readOnly: item.readOnly, tag: item.source)
                }
                if declaration.mounts.isEmpty { Text("Keine Mounts deklariert.") }
            }
            if present {
                Text("Mounts der VM").font(.headline)
                ScrollView {
                    VStack(alignment: .leading) {
                        ForEach(mounts) { item in
                            mountRow(source: item.name + " · " + item.source, target: item.target,
                                     readOnly: item.readOnly, tag: declaration == nil ? item.name : nil)
                        }
                    }
                }
                if mounts.isEmpty && dataError == nil { Text("Keine Mounts vorhanden.") }
            }
        }
    }

    private func mountRow(source: String, target: String, readOnly: Bool, tag: String?) -> some View {
        HStack {
            Text(source + " → " + target).textSelection(.enabled)
            Text(readOnly ? "ro" : "rw").foregroundStyle(.secondary)
            Spacer()
            if let tag {
                Button("Aushängen …") { confirm = .unmount(tag: tag, target: target) }.disabled(!editable)
                    .accessibilityIdentifier("vm.unmount." + tag)
            }
        }
    }

    private func edit(_ mode: VMEditorMode) {
        editor = Editing(mode: mode, stack: stack, inspection: inspection)
    }

    private func refresh() {
        revision += 1
        if model.selectedVMID == id { model.refresh() }
    }

    private func perform(_ action: Confirmation) {
        guard !busy else { return }
        busy = true; error = nil; message = nil
        Task {
            defer { busy = false }
            do {
                switch action {
                case .lifecycle(let action): try await client.lifecycle(action, id: id)
                case .delete:
                    message = try await client.editVM(.delete, id: id, stack: stack, fields: VMEditFields(), present: present)
                    if model.selectedVMID == id { model.selectVM(nil) }
                    model.refresh()
                    dismiss()
                    return
                case .unmount(let tag, let target):
                    var fields = VMEditFields()
                    fields.tag = tag; fields.target = target
                    message = try await client.editVM(.unmount, id: id, stack: stack, fields: fields, present: present)
                }
            } catch { self.error = error.localizedDescription }
            refresh()
        }
    }
}
