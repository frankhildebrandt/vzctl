import AppKit
import SupervisorKit
import SwiftUI

/// Local images in one panel. A row click selects the image in the catalog,
/// a tag chip selects image and tag; path actions live in the menus.
struct ImageLocalList: View {
    @Environment(\.language) private var l
    @Environment(\.workspacePalette) private var palette
    let inventory: ImageInventory
    let selected: String?
    let select: (_ alias: String, _ tag: String?) -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(l("Lokale Images", "Local images")).font(.headline)
            VStack(alignment: .leading, spacing: 0) {
                if inventory.images.isEmpty {
                    Text(l("Noch keine lokalen Images.", "No local images yet."))
                        .foregroundStyle(palette.muted).padding(14)
                }
                ForEach(inventory.images) { image in
                    ImageLocalRow(image: image, hostAgent: inventory.summary?.host_agent_version,
                                  selected: image.alias == selected, select: select)
                    if image.id != inventory.images.last?.id { Divider().overlay(palette.line) }
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .workspacePanel(padding: 0)
            if let root = inventory.summary?.images_dir {
                Text(verbatim: MountBinding.displayPath(root))
                    .font(.caption.monospaced()).foregroundStyle(palette.muted)
                    .lineLimit(1).truncationMode(.middle).textSelection(.enabled)
                    .help(root)
            }
        }
    }
}

/// Name, architecture, state and tags of one local image.
private struct ImageLocalRow: View {
    @Environment(\.language) private var l
    @Environment(\.workspacePalette) private var palette
    let image: ImageInventory.Local
    let hostAgent: String?
    let selected: Bool
    let select: (_ alias: String, _ tag: String?) -> Void

    var body: some View {
        HStack(alignment: .top, spacing: 12) {
            Image(systemName: WorkspaceSymbol.image).font(.title3).foregroundStyle(palette.accent)
                .frame(width: 24).accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 5) {
                HStack(spacing: 8) {
                    Text(image.alias).font(.headline)
                    if let architecture = image.architecture { Text(architecture).foregroundStyle(palette.muted) }
                }
                if let path = image.path {
                    Text(verbatim: MountBinding.displayPath(path))
                        .font(.caption.monospaced()).foregroundStyle(palette.muted)
                        .lineLimit(1).truncationMode(.middle).help(path)
                }
                if let tags = image.tags, !tags.isEmpty { chips(tags) }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            statePill
            Menu { menuItems } label: { Image(systemName: "ellipsis").foregroundStyle(palette.muted) }
                .menuIndicator(.hidden).buttonStyle(.borderless).fixedSize()
                .help(l("Weitere Aktionen", "More actions"))
                .accessibilityLabel(l("Weitere Aktionen", "More actions"))
        }
        .padding(.horizontal, 14).padding(.vertical, 11)
        .background(selected ? palette.accent.opacity(0.08) : .clear)
        .contentShape(Rectangle())
        .onTapGesture { select(image.alias, nil) }
        .contextMenu { menuItems }
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("images.local." + image.alias)
    }

    /// Highest state of the image or any of its tags.
    private var statePill: some View {
        let pins = image.tags ?? []
        let style: (String, String, Color) =
            if image.sealed == true || pins.contains(where: \.sealed) { (l("Versiegelt", "Sealed"), "checkmark.seal", palette.positive) }
            else if image.baked == true || pins.contains(where: \.baked) { (l("Gebacken", "Baked"), "flame", palette.accent) }
            else { (l("Heruntergeladen", "Downloaded"), "arrow.down.circle", palette.muted) }
        return WorkspaceStatusPill(title: style.0, symbol: style.1, color: style.2).fixedSize()
    }

    private func chips(_ tags: [ImageInventory.Tag]) -> some View {
        HStack(spacing: 6) {
            ForEach(tags) { pin in
                Button { select(image.alias, pin.tag) } label: { chip(pin) }
                    .buttonStyle(.plain)
                    .help(chipHelp(pin))
            }
        }
    }

    private func chip(_ pin: ImageInventory.Tag) -> some View {
        HStack(spacing: 4) {
            Image(systemName: pin.sealed ? "checkmark.seal" : pin.baked ? "flame" : "circle.dashed")
                .foregroundStyle(pin.sealed ? palette.positive : pin.baked ? palette.accent : palette.muted)
            Text(pin.tag).font(.caption.monospaced().weight(.medium)).foregroundStyle(palette.ink)
            if let agent = pin.agent_version { Text("Agent \(agent)").foregroundStyle(palette.muted) }
            if outdated(pin) { Image(systemName: "arrow.up.circle").foregroundStyle(palette.muted) }
        }
        .font(.caption)
        .padding(.horizontal, 8).padding(.vertical, 3)
        .background(palette.raised, in: Capsule())
        .overlay { Capsule().strokeBorder(palette.line).allowsHitTesting(false) }
    }

    private func outdated(_ pin: ImageInventory.Tag) -> Bool {
        pin.sealed && hostAgent != nil && pin.agent_version != hostAgent
    }

    private func chipHelp(_ pin: ImageInventory.Tag) -> String {
        let state = pin.sealed ? l("Versiegelt", "Sealed") : pin.baked ? l("Gebacken", "Baked") : l("Lokal", "Local")
        var parts = [l("\(image.alias)@\(pin.tag) auswählen", "Select \(image.alias)@\(pin.tag)"), state]
        if outdated(pin), let hostAgent { parts.append(l("Host-Agent \(hostAgent)", "Host agent \(hostAgent)")) }
        return parts.joined(separator: " · ")
    }

    @ViewBuilder private var menuItems: some View {
        Button(l("Im Katalog auswählen", "Select in catalog"), systemImage: "checkmark.circle") { select(image.alias, nil) }
        if let path = image.path {
            Divider()
            Button(l("Pfad kopieren", "Copy path"), systemImage: "doc.on.doc") { ProjectFolder.copy(path) }
            if FileManager.default.fileExists(atPath: path) {
                Button(l("Im Finder zeigen", "Show in Finder"), systemImage: "folder") {
                    NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: path)])
                }
            }
        }
    }
}
