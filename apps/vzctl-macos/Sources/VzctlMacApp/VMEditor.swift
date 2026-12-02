import SupervisorKit
import SwiftUI

struct VMConfirmation: View {
    let title: String
    let message: String
    let action: String
    let accept: () -> Void
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            Text(title).font(.headline)
            Text(message).fixedSize(horizontal: false, vertical: true)
            HStack {
                Spacer()
                Button("Abbrechen") { dismiss() }
                    .keyboardShortcut(.cancelAction)
                    .accessibilityIdentifier("vm.confirm.cancel")
                Button(action, role: .destructive) { dismiss(); accept() }
                    .accessibilityIdentifier("vm.confirm.accept")
            }
        }
        .padding(20)
        .frame(width: 380)
    }
}

enum VMEditorMode: String, Identifiable {
    case create = "VM erstellen"
    case resources = "Ressourcen ändern"
    case replace = "VM ersetzen"
    case mount = "Mount hinzufügen"
    var id: Self { self }

    var action: VMEditAction {
        switch self {
        case .create: .create
        case .resources: .resources
        case .replace: .replace
        case .mount: .mount
        }
    }
}

struct VMEditor: View {
    let mode: VMEditorMode
    let vmID: String?
    let stack: VMStack?
    let inspection: VMInspection?
    let submit: (String, VMEditFields) async throws -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var key = ""
    @State private var project = ""
    @State private var image = ""
    @State private var disk = "8"
    @State private var cpus = "2"
    @State private var memory = "1024"
    @State private var network = ""
    @State private var roles = ""
    @State private var password = ""
    @State private var source = ""
    @State private var target = ""
    @State private var tag = ""
    @State private var readOnly = false
    @State private var confirming = false
    @State private var busy = false
    @State private var error: String?

    private var declaration: VMDeclaration? {
        vmID.flatMap { stack?.config.vms[String($0.split(separator: "/").last ?? "")] }
    }
    private var declared: Bool { mode == .create ? stack != nil : declaration != nil }
    private var id: String {
        if let vmID { return vmID }
        let namespace = stack?.config.project ?? project
        return namespace.isEmpty ? key : namespace + "/" + key
    }
    private var valid: Bool {
        guard id.components(separatedBy: "/").allSatisfy(SupervisorClient.validVMName),
              mode != .create || SupervisorClient.validVMName(key) else { return false }
        if mode == .mount { return !source.isEmpty && target.hasPrefix("/") }
        guard let n = UInt32(cpus), n > 0, !memory.isEmpty else { return false }
        return mode == .resources || (!image.isEmpty && (declared ? !disk.isEmpty : (Int(disk) ?? 0) > 0))
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text(mode.rawValue).font(.title2.bold())
            if let vmID { Text(vmID).font(.headline.monospaced()) }
            if declared { Text("Projektdatei · hypernetwork.config.yaml").foregroundStyle(.secondary) }
            Form {
                if mode == .create {
                    TextField("VM-Name", text: $key).accessibilityIdentifier("vm.editor.name")
                    if let stack { LabeledContent("Projekt", value: stack.config.project) }
                    else { TextField("Projekt (optional)", text: $project) }
                }
                if mode == .mount {
                    if declared {
                        Picker("Projekt-Volume", selection: $source) {
                            Text("Volume wählen").tag("")
                            ForEach((stack?.config.volumes.keys.sorted() ?? []), id: \.self) { Text($0).tag($0) }
                        }
                        if stack?.config.volumes.isEmpty == true {
                            Text("Zuerst ein Volume unter spec.volumes im Projekt anlegen.")
                        }
                    } else {
                        TextField("Host-Verzeichnis", text: $source, prompt: Text("/Pfad/zum/Ordner"))
                        TextField("Tag (optional)", text: $tag)
                    }
                    TextField("Ziel im Gast", text: $target, prompt: Text("/mnt/daten")).accessibilityIdentifier("vm.editor.target")
                    Toggle("Schreibgeschützt", isOn: $readOnly)
                } else {
                    if mode != .resources {
                        if declared {
                            Picker("Image im Projekt", selection: $image) {
                                ForEach(stack?.config.images ?? [], id: \.self) { Text($0).tag($0) }
                            }
                        } else {
                            TextField("Versiegeltes Image", text: $image, prompt: Text("Alias oder Dateipfad"))
                        }
                        TextField(declared ? "Disk-Größe (z. B. 8G)" : "Disk-Größe (GiB)", text: $disk)
                    }
                    TextField("vCPUs", text: $cpus).accessibilityIdentifier("vm.editor.cpus")
                    TextField("Arbeitsspeicher (MiB oder Größe)", text: $memory)
                    if mode == .create || (mode == .replace && !declared) {
                        if declared {
                            Picker("Netzwerk", selection: $network) {
                                ForEach(stack?.config.networks ?? [], id: \.self) { Text($0).tag($0) }
                            }
                        } else {
                            TextField("Netzwerk (optional)", text: $network)
                            SecureField("Root-Passwort (optional)", text: $password)
                        }
                        TextField("Rollen (kommagetrennt)", text: $roles, prompt: Text("docker, router"))
                    }
                }
            }
            .formStyle(.grouped)
            if let error { Label(error, systemImage: "exclamationmark.triangle").textSelection(.enabled) }
            HStack {
                Spacer()
                Button("Abbrechen") { dismiss() }.keyboardShortcut(.cancelAction).accessibilityIdentifier("vm.editor.cancel")
                Button(mode == .resources ? "Speichern" : mode.rawValue) {
                    if mode == .replace { confirming = true } else { save() }
                }
                .keyboardShortcut(.defaultAction)
                .disabled(!valid)
                .accessibilityIdentifier("vm.editor.save")
            }
        }
        .padding(20)
        .frame(width: 440)
        .frame(minHeight: 320, maxHeight: 570)
        .disabled(busy)
        .interactiveDismissDisabled(busy)
        .onAppear {
            cpus = String(declaration?.cpus ?? inspection?.cpus ?? 2)
            memory = declaration?.memory ?? String(inspection?.memoryMiB ?? 1024)
            disk = declaration?.disk ?? (declared ? "8G" : "8")
            image = declaration?.from ?? (declared ? stack?.config.images.first ?? "" : "ubuntu-latest")
            network = declared ? stack?.config.networks.first ?? "" : ""
            if declared, mode == .mount { source = stack?.config.volumes.keys.sorted().first ?? "" }
            roles = inspection?.roles.joined(separator: ", ") ?? ""
        }
        .sheet(isPresented: $confirming) {
            VMConfirmation(title: "VM ersetzen?", message: "\(id) erhält eine neue Definition. " +
                (inspection?.vm.present == true ? "Das bisherige Bundle und seine Daten werden gelöscht. " : "") +
                (declared ? "Der nächste Stack-Apply legt die VM an." : "Die neue VM wird aus dem angegebenen Image erstellt."),
                action: "Ersetzen", accept: save)
        }
    }

    private func save() {
        guard !busy, valid else { return }
        var values = VMEditFields()
        if mode == .mount {
            values.source = source
            values.target = target
            values.tag = tag.isEmpty ? nil : tag
            values.readOnly = readOnly
        } else {
            values.cpus = Int(cpus)
            values.memory = memory
            if mode != .resources {
                values.from = image
                if declared { values.disk = disk } else { values.diskGib = Int(disk) }
            }
            if mode == .create || (mode == .replace && !declared) {
                values.network = network.isEmpty ? nil : network
                values.roles = roles.split(separator: ",").map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
                values.rootPassword = password.isEmpty ? nil : password
                if !declared, project.isEmpty, !id.contains("/"), values.roles?.contains("docker") == true {
                    error = "Die Docker-Rolle benötigt ein Projekt."
                    return
                }
            }
        }
        busy = true
        error = nil
        Task {
            defer { busy = false }
            do { try await submit(id, values); dismiss() }
            catch { self.error = error.localizedDescription }
        }
    }
}
