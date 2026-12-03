import SupervisorKit
import SwiftUI

struct ImageResourceView: View {
    @Environment(\.language) private var l
    let model: ImageResourceModel
    @State private var selection = "ubuntu-latest"
    @State private var tag = "v1"
    @State private var replacement: ImageOperation?

    private var alias: String {
        let aliases = model.inventory?.aliases ?? []
        return aliases.contains(selection) ? selection : aliases.first ?? ""
    }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 18) {
                PageHeader(title: "Images", symbol: "externaldrive",
                           detail: l("Laden, anpassen, versiegeln. Aus einem versiegelten Image entstehen VMs.",
                                     "Pull, bake, seal. VMs are cloned from a sealed image.")) {
                    Button(l("Aktualisieren", "Refresh"), systemImage: "arrow.clockwise") {
                        Task { await model.reload() }
                    }
                    .accessibilityIdentifier("images.refresh")
                    .disabled(model.loading)
                }
                .padding(.horizontal, -20).padding(.vertical, -8)
                if let error = model.inventoryError {
                    Label(error.text(l), systemImage: "exclamationmark.triangle")
                        .foregroundStyle(.orange).textSelection(.enabled)
                }
                if let inventory = model.inventory {
                    actions(inventory)
                    if model.operation != nil { job }
                    local(inventory)
                } else if model.loading {
                    ProgressView(l("Image-Katalog wird geladen …", "Loading image catalog…"))
                }
            }
            .padding(20)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .task { await model.reload() }
        .alert(l("Image-Tag ersetzen?", "Replace image tag?"), isPresented: Binding(
            get: { replacement != nil }, set: { if !$0 { replacement = nil } }
        ), presenting: replacement) { operation in
            Button(l("Abbrechen", "Cancel"), role: .cancel) {}
                .accessibilityIdentifier("images.replacement.cancel")
            Button(l("Ersetzen", "Replace"), role: .destructive) { model.start(operation, confirmed: true) }
                .accessibilityIdentifier("images.replacement.confirm")
        } message: { operation in
            Text(l("\(operation.action.title) ersetzt die vorhandenen Artefakte für \(operation.target).", "\(operation.action.title) will replace the existing artifacts for \(operation.target)."))
        }
    }

    private func actions(_ inventory: ImageInventory) -> some View {
        GroupBox(l("Katalog", "Catalog")) {
            VStack(alignment: .leading, spacing: 10) {
                if inventory.aliases.isEmpty {
                    Text(l("Der Supervisor meldet keine Image-Aliase.", "The supervisor reported no image aliases.")).foregroundStyle(.secondary)
                } else {
                    HStack {
                        Picker("Image", selection: Binding(get: { alias }, set: { selection = $0 })) {
                            ForEach(inventory.aliases, id: \.self) { name in Text(name).tag(name) }
                        }
                        .accessibilityIdentifier("images.alias")
                        actionButton(.pull)
                    }
                    if let entry = inventory.catalog.first(where: { $0.alias == alias || $0.aliases?.contains(alias) == true }) {
                        Text("\(entry.distribution) · \(entry.release)").foregroundStyle(.secondary)
                    }
                    if inventory.local(alias) != nil {
                        HStack {
                            TextField("Tag", text: $tag)
                                .textFieldStyle(.roundedBorder)
                                .frame(maxWidth: 180)
                                .accessibilityIdentifier("images.tag")
                            actionButton(.bake)
                            actionButton(.seal)
                            actionButton(.rebake)
                        }
                        if !ImageResourceModel.validTag(tag.trimmingCharacters(in: .whitespacesAndNewlines)) {
                            Text(l("Ein Tag hat 1–64 ASCII-Zeichen, beginnt mit Buchstabe oder Ziffer und erlaubt Punkt, Unterstrich und Bindestrich.", "Use 1–64 ASCII characters. Start with a letter or digit. Dots, underscores and hyphens are also allowed."))
                                .font(.caption).foregroundStyle(.secondary)
                        }
                    }
                }
            }
            .padding(6)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    private func actionButton(_ action: ImageAction) -> some View {
        let offer = model.proposal(action, alias: alias, tag: tag)
        return Button(action.title) {
            guard let offer else { return }
            if offer.replacesTag { replacement = offer }
            else { model.start(offer) }
        }
        .disabled(offer == nil)
        .accessibilityIdentifier("images." + action.rawValue)
    }

    private func local(_ inventory: ImageInventory) -> some View {
        GroupBox(l("Lokale Images", "Local images")) {
            VStack(alignment: .leading, spacing: 10) {
                if inventory.images.isEmpty {
                    Text(l("Noch keine lokalen Images.", "No local images yet.")).foregroundStyle(.secondary)
                }
                ForEach(inventory.images) { image in
                    VStack(alignment: .leading, spacing: 4) {
                        HStack {
                            Text(image.alias).font(.headline)
                            if let architecture = image.architecture { Text(architecture).foregroundStyle(.secondary) }
                        }
                        if let path = image.path {
                            Text(path).font(.caption.monospaced()).textSelection(.enabled)
                        }
                        if image.tags?.isEmpty != false {
                            Text(image.sealed == true ? l("Versiegelt", "Sealed") : image.baked == true ? l("Gebacken", "Baked") : l("Heruntergeladen", "Downloaded"))
                                .font(.caption).foregroundStyle(.secondary)
                        }
                        ForEach(image.tags ?? []) { pin in
                            HStack {
                                Button(pin.tag) { selection = image.alias; tag = pin.tag }
                                    .help(l("\(image.alias)@\(pin.tag) auswählen", "Select \(image.alias)@\(pin.tag)"))
                                Text(pin.sealed ? l("Versiegelt", "Sealed") : pin.baked ? l("Gebacken", "Baked") : l("Lokal", "Local"))
                                if let agent = pin.agent_version { Text("Agent \(agent)").foregroundStyle(.secondary) }
                                if pin.sealed, let host = inventory.summary?.host_agent_version, pin.agent_version != host {
                                    Text(l("Host-Agent \(host)", "Host agent \(host)")).foregroundStyle(.secondary)
                                }
                            }
                            .font(.caption)
                        }
                    }
                    .accessibilityElement(children: .contain)
                    .accessibilityIdentifier("images.local." + image.alias)
                    Divider()
                }
                if let path = inventory.summary?.images_dir {
                    Text(path).font(.caption.monospaced()).foregroundStyle(.secondary).textSelection(.enabled)
                }
            }
            .padding(6)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    @ViewBuilder private var job: some View {
        if let operation = model.operation, let state = model.runState {
            GroupBox(l("Image-Job", "Image job")) {
                VStack(alignment: .leading, spacing: 8) {
                    HStack {
                        Text("\(operation.action.title) · \(operation.target)").font(.headline)
                        Spacer()
                        if model.busy { ProgressView().controlSize(.small) }
                        Text(state.label(l)).accessibilityIdentifier("images.job.status")
                    }
                    if let id = model.jobID {
                        LabeledContent(l("Job-ID", "Job ID")) { Text(id).textSelection(.enabled).accessibilityIdentifier("images.job.id") }
                    }
                    if let message = model.jobMessage {
                        Text(message.text(l))
                            .foregroundStyle(state == .failed || state == .unavailable ? Color.orange : .secondary)
                            .textSelection(.enabled)
                    }
                    if model.logMayHaveGap {
                        Text(l("Der Supervisor hält 500 Logzeilen vor. Ein älterer Abschnitt kann fehlen.", "The supervisor retains 500 log lines. Earlier output may be missing."))
                            .font(.caption).foregroundStyle(.secondary)
                    }
                    // A new job clears model.log while SwiftUI can still evaluate rows of its predecessor.
                    let lines = model.log
                    if !lines.isEmpty {
                        ScrollView {
                            LazyVStack(alignment: .leading, spacing: 2) {
                                ForEach(lines.indices, id: \.self) { index in
                                    Text(verbatim: lines[index]).font(.caption.monospaced()).textSelection(.enabled)
                                }
                            }
                            .frame(maxWidth: .infinity, alignment: .leading)
                        }
                        .defaultScrollAnchor(.bottom)
                        .frame(height: 155)
                        .accessibilityIdentifier("images.job.logs")
                    }
                }
                .padding(6)
            }
        }
    }
}
