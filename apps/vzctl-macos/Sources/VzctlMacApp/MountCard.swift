import AppKit
import SupervisorKit
import SwiftUI

/// One shared folder: the host end, a connector that shows access and state,
/// and the mount point in the guest.
struct MountCard: View {
    @Environment(\.language) private var l
    @Environment(\.workspacePalette) private var palette
    let binding: MountBinding
    let guest: String
    let editable: Bool
    let unmount: () -> Void

    var body: some View {
        HStack(spacing: 14) {
            end(symbol: "folder.fill", caption: "Mac · " + binding.tag,
                path: binding.hostPath.map { MountBinding.displayPath($0) } ?? "—", full: binding.hostPath)
                .frame(minWidth: 150, maxWidth: 300, alignment: .leading)
            MountConnector(readOnly: binding.readOnly, color: color, flowing: binding.status == .active)
                .frame(minWidth: 90, maxWidth: .infinity)
            end(symbol: WorkspaceSymbol.vm, caption: guest, path: binding.target, full: binding.target)
                .frame(minWidth: 130, maxWidth: 240, alignment: .leading)
            statusPill
            actions
        }
        .padding(.horizontal, 14).padding(.vertical, 12)
        .background(palette.surface, in: RoundedRectangle(cornerRadius: 12))
        .overlay { RoundedRectangle(cornerRadius: 12).strokeBorder(palette.line).allowsHitTesting(false) }
        .contextMenu { menuItems }
        .accessibilityElement(children: .contain)
    }

    private var color: Color {
        switch binding.status {
        case .active: palette.accent
        case .pending: palette.warning
        case .undeclared: palette.muted
        }
    }

    private func end(symbol: String, caption: String, path: String, full: String?) -> some View {
        HStack(spacing: 9) {
            Image(systemName: symbol).font(.title3).foregroundStyle(color).frame(width: 24)
            VStack(alignment: .leading, spacing: 2) {
                Text(caption).font(.caption).foregroundStyle(palette.muted).lineLimit(1)
                Text(path).font(.body.monospaced().weight(.medium)).lineLimit(1).truncationMode(.middle)
                    .textSelection(.enabled).help(full ?? path)
            }
        }
    }

    private var statusPill: some View {
        let style: (String, String, Color) = switch binding.status {
        case .active: (l("Eingehängt", "Mounted"), "checkmark.circle", palette.positive)
        case .pending: (l("Nicht eingehängt", "Not mounted"), "clock", palette.warning)
        case .undeclared: (l("Nicht deklariert", "Not declared"), "questionmark.circle", palette.muted)
        }
        return WorkspaceStatusPill(title: style.0, symbol: style.1, color: style.2).fixedSize().help(statusHelp)
    }

    private var statusHelp: String {
        switch binding.status {
        case .active: l("Die VM meldet diesen Mount.", "The VM reports this mount.")
        case .pending: l("Deklariert, aber noch nicht aktiv. Wird beim nächsten Start oder Stack-Apply eingehängt.",
                         "Declared but not active yet. It is mounted on the next start or stack apply.")
        case .undeclared: l("Aktiv, fehlt aber in hypernetwork.config.yaml.", "Active, but missing from hypernetwork.config.yaml.")
        }
    }

    private var actions: some View {
        HStack(spacing: 2) {
            if let tag = binding.removableTag {
                Button(l("Aushängen …", "Unmount…"), systemImage: "eject", action: unmount)
                    .labelStyle(.iconOnly).help(l("Aushängen …", "Unmount…"))
                    .disabled(!editable)
                    .accessibilityIdentifier("vm.unmount." + tag)
            }
            Menu { menuItems } label: { Image(systemName: "ellipsis") }
                .menuIndicator(.hidden).fixedSize()
                .help(l("Weitere Aktionen", "More actions"))
                .accessibilityLabel(l("Weitere Aktionen", "More actions"))
        }
        .buttonStyle(.borderless)
    }

    @ViewBuilder private var menuItems: some View {
        if let path = binding.hostPath, FileManager.default.fileExists(atPath: path) {
            Button(l("Im Finder zeigen", "Show in Finder"), systemImage: "folder") {
                NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: path)])
            }
        }
        if let path = binding.hostPath {
            Button(l("Host-Pfad kopieren", "Copy host path"), systemImage: "doc.on.doc") { ProjectFolder.copy(path) }
        }
        Button(l("Gast-Pfad kopieren", "Copy guest path"), systemImage: "doc.on.doc") { ProjectFolder.copy(binding.target) }
        if binding.removableTag != nil {
            Divider()
            Button(l("Aushängen …", "Unmount…"), systemImage: "eject", role: .destructive, action: unmount).disabled(!editable)
        }
    }
}

/// Line from host to guest with an access badge. Read-write bindings point
/// both ways; active ones flow unless the user prefers reduced motion.
private struct MountConnector: View {
    @Environment(\.language) private var l
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    let readOnly: Bool
    let color: Color
    let flowing: Bool

    var body: some View {
        ZStack {
            FlowLine(color: color.opacity(0.8), flowing: flowing, animated: flowing && !reduceMotion)
            ArrowHeads(towardHost: !readOnly)
                .stroke(color, style: StrokeStyle(lineWidth: 1.5, lineCap: .round, lineJoin: .round))
            badge
        }
        .frame(height: 24)
    }

    private var badge: some View {
        Label(readOnly ? l("nur lesen", "read-only") : l("lesen + schreiben", "read + write"),
              systemImage: readOnly ? "lock.fill" : "pencil")
            .font(.caption.weight(.medium))
            .foregroundStyle(color)
            .padding(.horizontal, 8).padding(.vertical, 3)
            .background(.background, in: Capsule())
            .overlay { Capsule().strokeBorder(color.opacity(0.5)) }
            .fixedSize()
    }
}

/// Dashed connector whose dashes march toward the guest. The motion is a
/// repeating animation of the dash phase, so SwiftUI renders it without
/// re-evaluating views or layout on every frame.
private struct FlowLine: View {
    private static let period: CGFloat = 9
    let color: Color
    let flowing: Bool
    let animated: Bool
    @State private var phase: CGFloat = 0

    var body: some View {
        ConnectorLine()
            .stroke(color, style: StrokeStyle(lineWidth: 1.5, lineCap: .round,
                                              dash: flowing ? [5, 4] : [2, 4], dashPhase: phase))
            .onChange(of: animated, initial: true) { _, animated in
                if animated {
                    withAnimation(.linear(duration: 0.5).repeatForever(autoreverses: false)) { phase = -Self.period }
                } else {
                    withTransaction(Transaction(animation: nil)) { phase = 0 }
                }
            }
    }
}

private struct ConnectorLine: Shape {
    func path(in rect: CGRect) -> Path {
        Path { $0.move(to: CGPoint(x: rect.minX + 1, y: rect.midY)); $0.addLine(to: CGPoint(x: rect.maxX - 1, y: rect.midY)) }
    }
}

private struct ArrowHeads: Shape {
    let towardHost: Bool

    func path(in rect: CGRect) -> Path {
        var path = Path()
        arrow(&path, tip: CGPoint(x: rect.maxX - 1, y: rect.midY), direction: 1, size: 5)
        if towardHost { arrow(&path, tip: CGPoint(x: rect.minX + 1, y: rect.midY), direction: -1, size: 5) }
        return path
    }

    private func arrow(_ path: inout Path, tip: CGPoint, direction: CGFloat, size: CGFloat) {
        path.move(to: CGPoint(x: tip.x - direction * size, y: tip.y - size))
        path.addLine(to: tip)
        path.addLine(to: CGPoint(x: tip.x - direction * size, y: tip.y + size))
    }
}
