import SupervisorKit
import SwiftUI

/// Image catalog and local images. Pull, bake, seal and rebake act on the
/// image selected in the catalog and live in the title bar.
struct ImageResourceView: View {
    @Environment(\.language) private var l
    @Environment(\.workspacePalette) private var palette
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
                PageHeader(title: "Images", symbol: WorkspaceSymbol.image,
                           detail: l("Laden, anpassen, versiegeln. Aus einem versiegelten Image entstehen VMs.",
                                     "Pull, bake, seal. VMs are cloned from a sealed image."))
                    .padding(.horizontal, -20).padding(.vertical, -8)
                if let error = model.inventoryError {
                    Label(error.text(l), systemImage: "exclamationmark.triangle")
                        .foregroundStyle(palette.warning).textSelection(.enabled)
                }
                if let inventory = model.inventory {
                    catalog(inventory)
                    if model.operation != nil { ImageJobPanel(model: model) }
                    ImageLocalList(inventory: inventory, selected: inventory.local(alias)?.alias) { image, pin in
                        selection = image
                        if let pin { tag = pin }
                    }
                } else if model.loading {
                    ProgressView(l("Image-Katalog wird geladen …", "Loading image catalog…"))
                }
            }
            .padding(20)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .background(palette.canvas)
        .toolbar { catalogActions }
        .polling { await model.reload(quietly: true) }
        .alert(l("Image-Tag ersetzen?", "Replace image tag?"), isPresented: Binding(
            get: { replacement != nil }, set: { if !$0 { replacement = nil } }
        ), presenting: replacement) { operation in
            Button(l("Abbrechen", "Cancel"), role: .cancel) {}
                .accessibilityIdentifier("images.replacement.cancel")
            Button(l("Ersetzen", "Replace"), role: .destructive) { model.start(operation, confirmed: true) }
                .accessibilityIdentifier("images.replacement.confirm")
        } message: { operation in
            Text(l("Die vorhandenen Artefakte für \(operation.target) werden ersetzt.",
                   "The existing artifacts for \(operation.target) will be replaced."))
        }
    }

    /// Image picker and tag of the catalog selection the title bar acts on.
    private func catalog(_ inventory: ImageInventory) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(l("Katalog", "Catalog")).font(.headline)
            Group {
                if inventory.aliases.isEmpty {
                    Text(l("Der Supervisor meldet keine Image-Aliase.", "The supervisor reported no image aliases."))
                        .foregroundStyle(palette.muted)
                } else {
                    Grid(alignment: .leadingFirstTextBaseline, horizontalSpacing: 14, verticalSpacing: 10) {
                        GridRow {
                            Text("Image").foregroundStyle(palette.muted)
                            HStack(spacing: 10) {
                                Picker("Image", selection: Binding(get: { alias }, set: { selection = $0 })) {
                                    ForEach(inventory.aliases, id: \.self) { name in Text(name).tag(name) }
                                }
                                .labelsHidden().fixedSize()
                                .accessibilityIdentifier("images.alias")
                                if let entry = inventory.catalog.first(where: { $0.alias == alias || $0.aliases?.contains(alias) == true }) {
                                    Text("\(entry.distribution) · \(entry.release)").foregroundStyle(palette.muted)
                                }
                            }
                        }
                        if inventory.local(alias) != nil { tagRow }
                    }
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .workspacePanel(padding: 14)
        }
    }

    @ViewBuilder private var tagRow: some View {
        GridRow {
            Text("Tag").foregroundStyle(palette.muted)
            TextField("Tag", text: $tag)
                .workspaceField()
                .frame(maxWidth: 180)
                .accessibilityIdentifier("images.tag")
        }
        if !ImageResourceModel.validTag(tag.trimmingCharacters(in: .whitespacesAndNewlines)) {
            GridRow {
                Color.clear.gridCellUnsizedAxes([.horizontal, .vertical])
                Text(l("Ein Tag hat 1–64 ASCII-Zeichen, beginnt mit Buchstabe oder Ziffer und erlaubt Punkt, Unterstrich und Bindestrich.", "Use 1–64 ASCII characters. Start with a letter or digit. Dots, underscores and hyphens are also allowed."))
                    .font(.caption).foregroundStyle(palette.muted)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
    }

    /// Pull, bake, seal and rebake of the catalog selection.
    @ToolbarContentBuilder private var catalogActions: some ToolbarContent {
        ToolbarSpacer(.fixed)
        ToolbarItemGroup {
            if model.busy { ProgressView().controlSize(.small) }
            ForEach(ImageAction.allCases, id: \.self, content: actionButton)
        }
    }

    private func actionButton(_ action: ImageAction) -> some View {
        let offer = model.proposal(action, alias: alias, tag: tag)
        let title = action.label(l)
        return Button(title + (offer?.replacesTag == true ? l(" …", "…") : ""), systemImage: action.symbol) {
            guard let offer else { return }
            if offer.replacesTag { replacement = offer } else { model.start(offer) }
        }
        .disabled(offer == nil)
        .help(offer.map { "\(title) · \($0.target)" } ?? title)
        .accessibilityIdentifier("images." + action.rawValue)
    }
}

extension ImageAction {
    func label(_ l: NativeLanguage) -> String {
        let german = switch self {
        case .pull: "Laden"
        case .bake: "Backen"
        case .seal: "Versiegeln"
        case .rebake: "Neu backen"
        }
        return l(german, title)
    }
}

private extension ImageAction {
    var symbol: String {
        switch self {
        case .pull: "arrow.down.circle"
        case .bake: "flame"
        case .seal: "checkmark.seal"
        case .rebake: "arrow.clockwise.circle"
        }
    }
}
