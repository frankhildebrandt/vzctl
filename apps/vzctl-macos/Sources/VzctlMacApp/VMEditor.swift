import SupervisorKit
import SwiftUI
import UniformTypeIdentifiers

enum VMEditorMode: String, Identifiable {
    case create, resources, replace, mount

    func label(_ l: NativeLanguage) -> String {
        switch self {
        case .create: l("VM erstellen", "Create VM")
        case .resources: l("Ressourcen ändern", "Change resources")
        case .replace: l("VM ersetzen", "Replace VM")
        case .mount: l("Mount hinzufügen", "Add mount")
        }
    }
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
    @Environment(\.language) private var l
    let mode: VMEditorMode
    let vmID: String?
    let stack: VMStack?
    let inspection: VMInspection?
    /// Host folder or project volume a new mount starts with, e.g. after a drop.
    var initialSource: String?
    let submit: (String, VMEditFields) async throws -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var key = ""
    @State private var project = ""
    @State private var image = ""
    @State private var disk = "8"
    @State private var cpus = "2"
    @State private var memory = "1024"
    @State private var graphics = false
    @State private var network = ""
    @State private var roles = ""
    @State private var password = ""
    @State private var source = ""
    @State private var target = ""
    @State private var tag = ""
    @State private var readOnly = false
    @State private var choosing = false
    @State private var confirming = false
    @State private var busy = false
    @State private var error: NativeMessage?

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
        guard let n = UInt32(cpus), n > 0, VMEditFields.acceptsMemory(memory) else { return false }
        return mode == .resources || (!image.isEmpty && VMEditFields.acceptsDisk(declared ? disk : disk + "G"))
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text(mode.label(l)).font(.title2.bold())
            if let vmID { Text(vmID).font(.headline.monospaced()) }
            if declared { Text(l("Projektdatei · hypernetwork.config.yaml", "Project file · hypernetwork.config.yaml")).foregroundStyle(.secondary) }
            Form {
                if mode == .create {
                    TextField(l("VM-Name", "VM name"), text: $key).accessibilityIdentifier("vm.editor.name")
                    if let stack { LabeledContent(l("Projekt", "Project"), value: stack.config.project) }
                    else { TextField(l("Projekt (optional)", "Project (optional)"), text: $project) }
                }
                if mode == .mount {
                    if declared {
                        Picker(l("Projekt-Volume", "Project volume"), selection: $source) {
                            Text(l("Volume wählen", "Choose a volume")).tag("")
                            ForEach((stack?.config.volumes.keys.sorted() ?? []), id: \.self) { Text($0).tag($0) }
                        }
                        if let path = stack?.config.volumes[source] {
                            Text(path).font(.caption.monospaced()).foregroundStyle(.secondary).truncationMode(.middle).lineLimit(1)
                        }
                        if stack?.config.volumes.isEmpty == true {
                            Text(l("Zuerst ein Volume unter spec.volumes im Projekt anlegen.", "First add a volume under spec.volumes in the project."))
                        }
                    } else {
                        LabeledContent(l("Host-Verzeichnis", "Host directory")) {
                            HStack {
                                TextField(l("Host-Verzeichnis", "Host directory"), text: $source,
                                          prompt: Text(l("/Pfad/zum/Ordner", "/path/to/folder")))
                                    .labelsHidden()
                                    .accessibilityIdentifier("vm.editor.source")
                                Button(l("Wählen …", "Choose…")) { choosing = true }
                                    .accessibilityIdentifier("vm.editor.choose")
                            }
                        }
                        TextField("Tag (optional)", text: $tag)
                            .accessibilityIdentifier("vm.editor.tag")
                    }
                    TextField(l("Ziel im Gast", "Guest mount point"), text: $target, prompt: Text(l("/mnt/daten", "/mnt/data"))).accessibilityIdentifier("vm.editor.target")
                    MountReadOnlyCheckbox(isOn: $readOnly)
                } else {
                    if mode != .resources {
                        if declared {
                            Picker(l("Image im Projekt", "Project image"), selection: $image) {
                                ForEach(stack?.config.images ?? [], id: \.self) { Text($0).tag($0) }
                            }
                        } else {
                            TextField(l("Versiegeltes Image", "Sealed image"), text: $image, prompt: Text(l("Alias oder Dateipfad", "Alias or file path")))
                                .accessibilityIdentifier("vm.editor.image")
                        }
                        TextField(declared ? l("Disk-Größe (z. B. 8G)", "Disk size (e.g. 8G)") : l("Disk-Größe (GiB)", "Disk size (GiB)"), text: $disk)
                            .accessibilityIdentifier("vm.editor.disk")
                    }
                    TextField("vCPUs", text: $cpus).accessibilityIdentifier("vm.editor.cpus")
                    TextField(l("Arbeitsspeicher (MiB oder Größe)", "Memory (MiB or size)"), text: $memory)
                        .accessibilityIdentifier("vm.editor.memory")
                    Toggle(isOn: $graphics) {
                        Text(l("Grafische Konsole", "Graphical display"))
                        Text(l("Ab dem nächsten Start verfügbar. Desktop im Gast separat installieren.",
                               "Available on next boot. Install a desktop separately in the guest."))
                    }
                    .accessibilityIdentifier("vm.editor.graphics")
                    if mode == .create || (mode == .replace && !declared) {
                        if declared {
                            Picker(l("Netzwerk", "Network"), selection: $network) {
                                ForEach(stack?.config.networks ?? [], id: \.self) { Text($0).tag($0) }
                            }
                        } else {
                            TextField(l("Netzwerk (optional)", "Network (optional)"), text: $network)
                            SecureField(l("Root-Passwort (optional)", "Root password (optional)"), text: $password)
                        }
                        TextField(l("Rollen (kommagetrennt)", "Roles (comma-separated)"), text: $roles, prompt: Text("docker, router"))
                    }
                }
            }
            .formStyle(.grouped)
            if let error { Label(error.text(l), systemImage: "exclamationmark.triangle").textSelection(.enabled) }
            HStack {
                Spacer()
                Button(l("Abbrechen", "Cancel")) { dismiss() }.keyboardShortcut(.cancelAction).accessibilityIdentifier("vm.editor.cancel")
                Button(mode == .resources ? l("Speichern", "Save") : mode.label(l)) {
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
            graphics = declared ? declaration?.graphics ?? false : inspection?.configuredGraphics ?? false
            disk = declaration?.disk ?? (declared ? "8G" : "8")
            image = declaration?.from ?? (declared ? stack?.config.images.first ?? "" : "ubuntu-latest")
            network = declared ? stack?.config.networks.first ?? "" : ""
            if declared, mode == .mount { source = stack?.config.volumes.keys.sorted().first ?? "" }
            if mode == .mount, let initialSource {
                source = initialSource
                target = MountBinding.suggestedTarget(for: initialSource)
            }
            roles = inspection?.roles.joined(separator: ", ") ?? ""
        }
        .fileImporter(isPresented: $choosing, allowedContentTypes: [.folder]) { result in
            guard case .success(let url) = result else { return }
            source = url.path
            if target.isEmpty { target = MountBinding.suggestedTarget(for: url.path) }
        }
        .sheet(isPresented: $confirming) {
            ConfirmationSheet(id: "vm.confirm", title: l("VM ersetzen?", "Replace VM?"), message: l("\(id) erhält eine neue Definition. ", "\(id) will receive a new definition. ") +
                (inspection?.vm.present == true ? l("Eine laufende VM wird zuerst heruntergefahren. Das bisherige Bundle und seine Daten werden gelöscht. ",
                                                    "If running, the VM will shut down first. The existing bundle and its data will be deleted. ") : "") +
                (declared ? l("Der nächste Stack-Apply legt die VM an.", "The next stack apply will create the VM.") : l("Die neue VM wird aus dem angegebenen Image erstellt.", "The VM will be created from the specified image.")),
                action: l("Ersetzen", "Replace"), accept: save)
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
            values.graphics = graphics
            if mode != .resources {
                values.from = image
                if declared { values.disk = disk } else { values.diskGib = Int(disk) }
            }
            if mode == .create || (mode == .replace && !declared) {
                values.network = network.isEmpty ? nil : network
                values.roles = roles.split(separator: ",").map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
                values.rootPassword = password.isEmpty ? nil : password
                if !declared, project.isEmpty, !id.contains("/"), values.roles?.contains("docker") == true {
                    error = NativeMessage("Die Docker-Rolle benötigt ein Projekt.", "The Docker role requires a project.")
                    return
                }
            }
        }
        busy = true
        error = nil
        Task {
            defer { busy = false }
            do { try await submit(id, values); dismiss() }
            catch { self.error = NativeMessage(error) }
        }
    }
}

struct MountReadOnlyCheckbox: View {
    @Environment(\.language) private var l
    @Binding var isOn: Bool

    var body: some View {
        Toggle(l("Schreibgeschützt", "Read-only"), isOn: $isOn)
            .toggleStyle(.checkbox)
            .accessibilityIdentifier("vm.editor.read-only")
    }
}
