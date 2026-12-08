import SupervisorKit
import SwiftUI

enum TopologyAccessStyle {
    static func symbol(_ state: TopologyAccess.State) -> String {
        switch state {
        case .direct: "arrow.left.arrow.right.circle.fill"
        case .allowed: "checkmark.circle.fill"
        case .incomplete: "exclamationmark.triangle.fill"
        case .denied: "nosign"
        }
    }

    static func color(_ state: TopologyAccess.State, _ palette: WorkspacePalette) -> Color {
        switch state {
        case .direct: palette.accent
        case .allowed: palette.positive
        case .incomplete: palette.warning
        case .denied: palette.muted
        }
    }

    static func title(_ access: TopologyAccess, _ l: NativeLanguage) -> String {
        switch access.state {
        case .direct: access.target == "internet" ? l("Offen (NAT)", "Open (NAT)") : l("Direkt", "Direct")
        case .allowed: l("Erlaubt", "Allowed")
        case .incomplete: l("Unvollständig", "Incomplete")
        case .denied: l("Gesperrt", "Blocked")
        }
    }

    static func lines(_ access: TopologyAccess, _ l: NativeLanguage) -> [String] {
        switch access.state {
        case .direct: return [access.target == "internet" ? l("alle Protokolle", "all protocols") : l("gleiches Netz", "same network")]
        case .denied: return [access.routers.isEmpty ? (access.target == "internet" ? l("isoliert", "isolated") : l("kein Router", "no router")) : l("keine Regel", "no rule")]
        case .allowed, .incomplete:
            let rules = access.rules.map(\.rule.summary)
            let routers = Set(access.rules.flatMap(\.routers)).sorted()
            let via = access.state == .incomplete ? (routers.count > 1 ? l("via fehlt", "via missing") : l("kein Router", "no router"))
                : "via " + routers.joined(separator: ", ")
            return (rules.count > 2 ? Array(rules.prefix(1)) + [l("+\(rules.count - 1) weitere", "+\(rules.count - 1) more")] : rules) + [via]
        }
    }
}

/// Who may reach whom, and why.
struct TopologyAccessView: View {
    @Bindable var model: TopologyEditorModel
    let document: TopologyDocument
    @Environment(\.workspacePalette) private var palette
    @Environment(\.language) private var l
    private let spacing: CGFloat = 6

    private var targets: [String] { document.networks.map(\.name) + ["internet"] }

    var body: some View {
        if document.networks.isEmpty {
            ContentUnavailableView {
                Label(l("Noch keine Netze", "No networks yet"), systemImage: "checkerboard.shield")
            } actions: {
                Button(l("Netz anlegen", "Create network")) { model.createNetwork() }
            }
        } else {
            GeometryReader { geometry in
                let narrow = geometry.size.width < 560
                let padding: CGFloat = narrow ? 12 : 20
                let headerWidth: CGFloat = narrow ? 92 : 108
                let free = geometry.size.width - padding * 2 - headerWidth - CGFloat(targets.count) * spacing
                let width = min(max(free / CGFloat(targets.count), 86), 190)
                ScrollView([.horizontal, .vertical]) {
                    VStack(alignment: .leading, spacing: 12) {
                        VStack(alignment: .leading, spacing: 2) {
                            Text(l("Wer darf wen erreichen?", "Who may reach whom?")).font(.title3.weight(.semibold))
                            Text(l("Zeile = Quelle, Spalte = Ziel. Eine Zelle anklicken, um Regeln zu ändern.",
                                   "Row = source, column = target. Click a cell to change its rules."))
                                .font(.callout).foregroundStyle(palette.muted)
                        }
                        Grid(horizontalSpacing: spacing, verticalSpacing: spacing) {
                            GridRow {
                                Text(l("von ↓  nach →", "from ↓  to →")).font(.caption).foregroundStyle(palette.muted)
                                    .frame(width: headerWidth, alignment: .leading)
                                ForEach(targets, id: \.self) { header($0).frame(width: width) }
                            }
                            ForEach(document.networks) { network in
                                GridRow {
                                    source(network, headerWidth)
                                    ForEach(targets, id: \.self) { cell(network.name, $0, width) }
                                }
                            }
                        }
                    }
                    .padding(padding)
                    .frame(minWidth: geometry.size.width, minHeight: geometry.size.height, alignment: .topLeading)
                }
            }
        }
    }

    private func header(_ name: String) -> some View {
        HStack(spacing: 5) {
            if name == "internet" { Image(systemName: "globe").foregroundStyle(palette.accent) }
            else { Circle().fill(TopologyStyle.color(of: name, in: document)).frame(width: 8, height: 8) }
            Text(name == "internet" ? "Internet" : name).font(.headline).lineLimit(1).minimumScaleFactor(0.75)
        }
        .padding(.vertical, 4)
        .accessibilityElement(children: .combine)
    }

    private func source(_ network: TopologyDocument.Network, _ headerWidth: CGFloat) -> some View {
        Button { model.select(.network(network.name)) } label: {
            VStack(alignment: .leading, spacing: 2) {
                header(network.name)
                Text(network.cidr).font(.caption.monospaced()).foregroundStyle(palette.muted).lineLimit(1).minimumScaleFactor(0.8)
            }
            .frame(width: headerWidth, alignment: .leading)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(l("Quelle \(network.name), \(network.cidr)", "Source \(network.name), \(network.cidr)"))
    }

    private func cell(_ source: String, _ target: String, _ width: CGFloat) -> some View {
        let access = document.access(from: source, to: target)
        let pair = TopologyEditorModel.Pair(source: source, target: target)
        let selected = model.pair == pair
        let related = model.selection.contains(.network(source)) || model.selection.contains(.network(target))
        let color = TopologyAccessStyle.color(access.state, palette)
        let title = TopologyAccessStyle.title(access, l)
        let lines = TopologyAccessStyle.lines(access, l)
        let fill: Color = access.state == .denied ? palette.surface.opacity(0.55) : color.opacity(0.10)
        let border: Color = if selected { palette.accent } else if related { palette.accent.opacity(0.5) }
            else if access.state == .incomplete { color } else { palette.line }
        let value = (access.rules.map(\.rule.summary) + [access.reason.text(l)]).joined(separator: ", ")
        let help = ([access.reason.text(l)] + access.rules.map(\.rule.summary)).joined(separator: "\n")
        return Button { model.inspectorVisible = true; model.pair = pair } label: {
            VStack(alignment: .leading, spacing: 3) {
                Label(title, systemImage: TopologyAccessStyle.symbol(access.state))
                    .font(.callout.weight(.semibold)).foregroundStyle(color).lineLimit(1).minimumScaleFactor(0.65)
                ForEach(lines, id: \.self) { line in
                    Text(line).font(.caption).foregroundStyle(access.state == .denied ? palette.muted : palette.ink).lineLimit(1).minimumScaleFactor(0.8)
                }
                Spacer(minLength: 0)
            }
            .padding(9)
            .frame(width: width, height: 88, alignment: .topLeading)
            .background(fill, in: RoundedRectangle(cornerRadius: 9))
            .background(palette.surface, in: RoundedRectangle(cornerRadius: 9))
            .overlay {
                RoundedRectangle(cornerRadius: 9)
                    .strokeBorder(border, lineWidth: selected ? 2.5 : 1)
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .help(help)
        .accessibilityLabel("\(source) → \(target == "internet" ? "Internet" : target): \(title)")
        .accessibilityValue(value)
        .accessibilityAddTraits(selected ? .isSelected : [])
        .accessibilityIdentifier("topology.cell.\(source).\(target)")
    }
}
