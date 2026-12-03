import SupervisorKit
import SwiftUI

struct ImageResourceView: View {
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
                HStack {
                    Text("Images").font(.title.bold())
                    Spacer()
                    Button("Aktualisieren", systemImage: "arrow.clockwise") {
                        Task { await model.reload() }
                    }
                    .accessibilityIdentifier("images.refresh")
                    .disabled(model.loading)
                }
                if let error = model.inventoryError {
                    Label(error, systemImage: "exclamationmark.triangle")
                        .foregroundStyle(.orange).textSelection(.enabled)
                }
                if let inventory = model.inventory {
                    actions(inventory)
                    if model.operation != nil { job }
                    local(inventory)
                } else if model.loading {
                    ProgressView("Image-Katalog wird geladen …")
                }
            }
            .padding()
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .task { await model.reload() }
        .alert("Image-Tag ersetzen?", isPresented: Binding(
            get: { replacement != nil }, set: { if !$0 { replacement = nil } }
        ), presenting: replacement) { operation in
            Button("Abbrechen", role: .cancel) {}
                .accessibilityIdentifier("images.replacement.cancel")
            Button("Ersetzen", role: .destructive) { model.start(operation, confirmed: true) }
                .accessibilityIdentifier("images.replacement.confirm")
        } message: { operation in
            Text("\(operation.action.title) ersetzt die vorhandenen Artefakte für \(operation.target).")
        }
    }

    private func actions(_ inventory: ImageInventory) -> some View {
        GroupBox("Katalog") {
            VStack(alignment: .leading, spacing: 10) {
                if inventory.aliases.isEmpty {
                    Text("Der Supervisor meldet keine Image-Aliase.").foregroundStyle(.secondary)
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
                            Text("Ein Tag hat 1–64 ASCII-Zeichen, beginnt mit Buchstabe oder Ziffer und erlaubt Punkt, Unterstrich und Bindestrich.")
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
        GroupBox("Lokale Images") {
            VStack(alignment: .leading, spacing: 10) {
                if inventory.images.isEmpty {
                    Text("Noch keine lokalen Images.").foregroundStyle(.secondary)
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
                            Text(image.sealed == true ? "Versiegelt" : image.baked == true ? "Gebacken" : "Heruntergeladen")
                                .font(.caption).foregroundStyle(.secondary)
                        }
                        ForEach(image.tags ?? []) { pin in
                            HStack {
                                Button(pin.tag) { selection = image.alias; tag = pin.tag }
                                    .help("\(image.alias)@\(pin.tag) auswählen")
                                Text(pin.sealed ? "Versiegelt" : pin.baked ? "Gebacken" : "Lokal")
                                if let agent = pin.agent_version { Text("Agent \(agent)").foregroundStyle(.secondary) }
                                if pin.sealed, let host = inventory.summary?.host_agent_version, pin.agent_version != host {
                                    Text("Host-Agent \(host)").foregroundStyle(.secondary)
                                }
                            }
                            .font(.caption)
                        }
                    }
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
            GroupBox("Image-Job") {
                VStack(alignment: .leading, spacing: 8) {
                    HStack {
                        Text("\(operation.action.title) · \(operation.target)").font(.headline)
                        Spacer()
                        if model.busy { ProgressView().controlSize(.small) }
                        Text(state.rawValue).accessibilityIdentifier("images.job.status")
                    }
                    if let id = model.jobID {
                        LabeledContent("Job-ID") { Text(id).textSelection(.enabled).accessibilityIdentifier("images.job.id") }
                    }
                    if let message = model.jobMessage {
                        Text(message)
                            .foregroundStyle(state == .failed || state == .unavailable ? Color.orange : .secondary)
                            .textSelection(.enabled)
                    }
                    if model.logMayHaveGap {
                        Text("Der Supervisor hält 500 Logzeilen vor. Ein älterer Abschnitt kann fehlen.")
                            .font(.caption).foregroundStyle(.secondary)
                    }
                    if !model.log.isEmpty {
                        ScrollView {
                            LazyVStack(alignment: .leading, spacing: 2) {
                                ForEach(model.log.indices, id: \.self) { index in
                                    Text(verbatim: model.log[index]).font(.caption.monospaced()).textSelection(.enabled)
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
