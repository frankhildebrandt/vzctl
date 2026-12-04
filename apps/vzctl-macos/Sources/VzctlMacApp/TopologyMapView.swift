import SupervisorKit
import SwiftUI

enum TopologyStyle {
    private static let lanes: [Color] = [.blue, .teal, .purple, .orange, .pink, .indigo, .mint, .brown]

    static func color(of network: String, in document: TopologyDocument) -> Color {
        document.networks.firstIndex { $0.name == network }.map { lanes[$0 % lanes.count] } ?? .gray
    }

    static func symbol(_ vm: TopologyDocument.VM) -> String {
        if vm.roles.contains("docker") { return "shippingbox" }
        return vm.isRouter ? "arrow.triangle.branch" : "desktopcomputer"
    }

    static func symbol(_ element: TopologyElement, in document: TopologyDocument?) -> String {
        switch element {
        case .internet: "globe"
        case .network: "network"
        case .vm(let name): document?.vm(name).map(symbol) ?? "desktopcomputer"
        case .route: "arrow.left.arrow.right"
        case .policy: "checkmark.shield"
        }
    }

    static func kind(_ element: TopologyElement, _ l: NativeLanguage) -> String {
        switch element {
        case .internet: "Internet"
        case .network: l("Netz", "Network")
        case .vm: "VM"
        case .route: "Route"
        case .policy: "Policy"
        }
    }

    static func ruleCount(_ network: String, in document: TopologyDocument, _ l: NativeLanguage) -> String {
        let policies = document.policies(of: network)
        guard !policies.isEmpty else { return l("keine Policy", "no policy") }
        let count = policies.reduce(0) { $0 + $1.allow.count }
        return "deny-all · " + (count == 1 ? l("1 Regel", "1 rule") : l("\(count) Regeln", "\(count) rules"))
    }

    static func internet(_ network: String, in document: TopologyDocument, _ l: NativeLanguage) -> String {
        let access = document.access(from: network, to: "internet")
        return switch access.state {
        case .direct: "NAT"
        case .allowed: l("Internet via ", "Internet via ") + Set(access.rules.flatMap(\.routers)).sorted().joined(separator: ", ")
        case .incomplete, .denied: l("ohne Internet", "no Internet")
        }
    }
}

extension ProjectVM {
    var topologyLabel: (NativeLanguage) -> String {
        { l in
            switch state {
            case "running": l("läuft", "running")
            case "stopped", "created": l("gestoppt", "stopped")
            default: state
            }
        }
    }
}

struct TopologyStateDot: View {
    let vm: ProjectVM
    @Environment(\.workspacePalette) private var palette
    @Environment(\.language) private var l

    var body: some View {
        let running = vm.state == "running"
        Circle()
            .fill(running ? palette.positive : .clear)
            .strokeBorder(running ? palette.positive : palette.muted, lineWidth: 1.5)
            .frame(width: 9, height: 9)
            .help(vm.topologyLabel(l))
            .accessibilityLabel(vm.topologyLabel(l))
    }
}

struct TopologyMapView: View {
    @Bindable var model: TopologyEditorModel
    let document: TopologyDocument
    let states: [String: ProjectVM]
    let openVM: (String) -> Void

    @Environment(\.workspacePalette) private var palette
    @Environment(\.language) private var l
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var hovered: TopologyElement?
    @State private var dropTarget: String?
    @State private var pinchStart: CGFloat?
    @State private var scroll = ScrollPosition(edge: .top)
    @State private var visible = CGRect.zero
    private let margin: CGFloat = 16

    var body: some View {
        GeometryReader { geometry in
            let view = geometry.size
            let base = TopologyMapLayout(document)
            let scale = scale(base.size, in: view)
            let layout = TopologyMapLayout(document, minimumWidth: view.width / scale - margin * 2)
            let focus = TopologyFocus(hovered.map { [$0] } ?? model.selection, in: document)
            ScrollView([.horizontal, .vertical]) {
                content(layout, focus)
                    .frame(width: layout.size.width, height: layout.size.height, alignment: .topLeading)
                    .padding(margin)
                    .scaleEffect(scale, anchor: .topLeading)
                    .frame(width: max((layout.size.width + margin * 2) * scale, view.width),
                           height: max((layout.size.height + margin * 2) * scale, view.height), alignment: .topLeading)
                    .background {
                        Color.clear.contentShape(Rectangle()).onTapGesture { model.clearSelection() }
                    }
            }
            .scrollIndicators(.automatic)
            .scrollPosition($scroll)
            .onScrollGeometryChange(for: CGRect.self) { $0.visibleRect } action: { visible = $1 }
            .onChange(of: model.selected) { show($1, layout, scale) }
            .simultaneousGesture(MagnifyGesture()
                .onChanged { value in
                    let start = pinchStart ?? model.effectiveZoom
                    pinchStart = start
                    model.setZoom(start * value.magnification)
                }
                .onEnded { _ in pinchStart = nil })
            .onChange(of: scale, initial: true) { model.effectiveZoom = scale }
        }
        .animation(reduceMotion ? nil : .easeOut(duration: 0.12), value: hovered)
        .animation(reduceMotion ? nil : .easeOut(duration: 0.12), value: model.selection)
    }

    private func scale(_ size: CGSize, in view: CGSize) -> CGFloat {
        if case let .scale(value) = model.zoom { return value }
        guard size.width > 0, size.height > 0, view.width > 0, view.height > 0 else { return 1 }
        let fit = min(view.width / (size.width + margin * 2), view.height / (size.height + margin * 2), 1)
        return max(fit, model.zoom == .fit ? TopologyEditorModel.zoomRange.lowerBound : 0.65)
    }

    /// Selecting in the inspector, by arrow key or by creating an element may land outside the viewport.
    private func show(_ element: TopologyElement?, _ layout: TopologyMapLayout, _ scale: CGFloat) {
        guard let frame = element.flatMap(layout.frame(of:)), visible.width > 0 else { return }
        let target = CGRect(x: frame.minX * scale, y: frame.minY * scale,
                            width: (frame.width + margin * 2) * scale, height: (frame.height + margin * 2) * scale)
        if let point = TopologyMapLayout.scroll(to: target, visible: visible) { scroll.scrollTo(point: point) }
    }

    private func state(_ vm: String) -> ProjectVM? {
        states[document.project + "/" + vm] ?? states[model.project.id + "/" + vm] ?? states[vm]
    }

    // MARK: Content

    /// Also used by tests: in-process accessibility ends at scroll views.
    func content(_ layout: TopologyMapLayout, _ focus: TopologyFocus?) -> some View {
        ZStack(alignment: .topLeading) {
            uplinks(layout, focus)
            internet(layout, focus)
            ForEach(layout.lanes, id: \.network) { lane in
                if let network = document.network(lane.network) { laneView(lane, network, focus) }
            }
            trunks(layout, focus)
            ForEach(layout.lanes, id: \.network) { addMachine($0) }
            ForEach(layout.links, id: \.route) { linkView($0, focus) }
            ForEach(layout.cards + layout.loose, id: \.vm) { card in
                if let vm = document.vm(card.vm) { cardView(card, vm, focus) }
            }
            addNetwork(layout.addNetwork)
        }
    }

    // Unfocused elements stay readable; 0.4 made ingress text illegible.
    private func dimmed(_ lit: Bool?) -> Double { lit == false ? 0.6 : 1 }

    private func internet(_ layout: TopologyMapLayout, _ focus: TopologyFocus?) -> some View {
        let selected = model.selection.contains(.internet)
        return HStack(spacing: 10) {
            Image(systemName: "globe").font(.title2).foregroundStyle(palette.accent)
            VStack(alignment: .leading, spacing: 1) {
                Text(l("Internet & dieser Mac", "Internet & this Mac")).font(.headline)
                Text(document.entrances.isEmpty ? l("Keine Zugänge von außen", "No inbound access")
                     : document.entrances.count == 1 ? l("1 Zugang", "1 entrance")
                     : l("\(document.entrances.count) Zugänge", "\(document.entrances.count) entrances"))
                    .font(.caption).foregroundStyle(palette.muted)
            }
            .fixedSize()
            Spacer(minLength: 8)
            entrances(focus)
        }
        .padding(.horizontal, 14)
        .frame(width: layout.top.width, height: layout.top.height)
        .background(palette.raised, in: RoundedRectangle(cornerRadius: 12))
        .overlay { RoundedRectangle(cornerRadius: 12).strokeBorder(selected ? palette.accent : palette.line, lineWidth: selected ? 2 : 1) }
        .contentShape(Rectangle())
        .onTapGesture { model.select(.internet) }
        .onHover { hover(.internet, $0) }
        .opacity(dimmed(focus?.internet))
        .accessibilityElement(children: .contain)
        .accessibilityLabel(l("Internet und dieser Mac", "Internet and this Mac"))
        .accessibilityIdentifier("topology.node.internet")
    }

    @ViewBuilder private func entrances(_ focus: TopologyFocus?) -> some View {
        let all = document.entrances
        ViewThatFits(in: .horizontal) {
            ForEach(Array((0...min(all.count, 6)).reversed()), id: \.self) { count in
                HStack(spacing: 6) {
                    ForEach(all.prefix(count)) { entrance in chip(entrance, focus) }
                    if count < all.count {
                        Menu("+\(all.count - count)") {
                            ForEach(all.dropFirst(count)) { entrance in
                                Button(entrance.label + " → " + target(entrance)) { if let vm = entrance.vm { model.reveal(.vm(vm)) } }
                            }
                        }
                        .menuStyle(.button).fixedSize()
                        .accessibilityLabel(l("\(all.count - count) weitere Zugänge", "\(all.count - count) more entrances"))
                    }
                }
            }
        }
    }

    private func target(_ entrance: TopologyDocument.Entrance) -> String {
        [entrance.vm, entrance.port.isEmpty ? nil : entrance.port].compactMap { $0 }.joined(separator: ":")
    }

    private func chip(_ entrance: TopologyDocument.Entrance, _ focus: TopologyFocus?) -> some View {
        Button { model.select(entrance.vm.map(TopologyElement.vm) ?? .internet) } label: {
            VStack(alignment: .leading, spacing: 0) {
                Label(entrance.label, systemImage: entrance.kind == .ingress ? "lock.shield" : "arrow.down.forward.circle")
                    .font(.caption.weight(.medium)).lineLimit(1).truncationMode(.middle)
                Text("→ " + target(entrance)).font(.caption2.monospaced()).foregroundStyle(palette.muted)
                    .lineLimit(1)
            }
            .frame(maxWidth: 172, alignment: .leading)
            .fixedSize(horizontal: false, vertical: true)
            .padding(.horizontal, 8).padding(.vertical, 4)
            .background(palette.surface, in: RoundedRectangle(cornerRadius: 8))
            .overlay { RoundedRectangle(cornerRadius: 8).strokeBorder(palette.line) }
        }
        .buttonStyle(.plain)
        .opacity(dimmed(focus.map { focus in entrance.vm.map(focus.vms.contains) ?? focus.internet }))
        .help(entrance.label + " → " + target(entrance))
        .accessibilityLabel(l("Zugang \(entrance.label) nach \(target(entrance))", "Entrance \(entrance.label) to \(target(entrance))"))
    }

    private func uplinks(_ layout: TopologyMapLayout, _ focus: TopologyFocus?) -> some View {
        Canvas { context, _ in
            let lanes = layout.lanes.filter { document.network($0.network)?.natEgress == true }
            guard let last = lanes.last else { return }
            let x = TopologyMapLayout.rail / 2
            var line = Path()
            line.move(to: CGPoint(x: x, y: layout.top.maxY))
            line.addLine(to: CGPoint(x: x, y: last.frame.midY))
            for lane in lanes {
                line.move(to: CGPoint(x: x, y: lane.frame.midY))
                line.addLine(to: CGPoint(x: lane.frame.minX - 2, y: lane.frame.midY))
                line.move(to: CGPoint(x: lane.frame.minX - 7, y: lane.frame.midY - 4))
                line.addLine(to: CGPoint(x: lane.frame.minX - 2, y: lane.frame.midY))
                line.addLine(to: CGPoint(x: lane.frame.minX - 7, y: lane.frame.midY + 4))
            }
            line.move(to: CGPoint(x: x - 4, y: layout.top.maxY + 7))
            line.addLine(to: CGPoint(x: x, y: layout.top.maxY + 2))
            line.addLine(to: CGPoint(x: x + 4, y: layout.top.maxY + 7))
            context.stroke(line, with: .color(palette.accent.opacity(focus?.internet == false ? 0.25 : 0.75)),
                           style: StrokeStyle(lineWidth: 1.5, lineCap: .round, lineJoin: .round))
        }
        .frame(width: TopologyMapLayout.rail, height: layout.size.height)
        .allowsHitTesting(false)
        .accessibilityHidden(true)
    }

    private func laneView(_ lane: TopologyMapLayout.Lane, _ network: TopologyDocument.Network, _ focus: TopologyFocus?) -> some View {
        let element = TopologyElement.network(network.name)
        let color = TopologyStyle.color(of: network.name, in: document)
        let selected = model.selection.contains(element)
        let targeted = dropTarget == network.name
        let problem = model.issues.first { $0.element == element && $0.severity < .info }
        return HStack(spacing: 0) {
            VStack(alignment: .leading, spacing: 3) {
                HStack(spacing: 5) {
                    Text(network.name).font(.headline).lineLimit(1)
                    if let problem { problemMark(problem) }
                }
                Text(network.cidr).font(.callout.monospaced()).lineLimit(1)
                Text([network.isDocker ? "Docker" : "vmnet", TopologyStyle.internet(network.name, in: document, l)].joined(separator: " · "))
                    .font(.caption).foregroundStyle(palette.muted).lineLimit(1)
                Label(TopologyStyle.ruleCount(network.name, in: document, l), systemImage: "checkmark.shield")
                    .font(.caption).foregroundStyle(palette.muted).lineLimit(1)
            }
            .padding(.leading, 14).padding(.trailing, 8)
            .frame(width: TopologyMapLayout.header, height: lane.frame.height, alignment: .leading)
            .background(color.opacity(0.11))
            .contentShape(Rectangle())
            .accessibilityElement(children: .ignore)
            .accessibilityAddTraits(selected ? [.isButton, .isSelected] : .isButton)
            .accessibilityLabel([l("Netz ", "Network ") + network.name, network.cidr, network.isDocker ? "Docker" : "vmnet",
                                 TopologyStyle.internet(network.name, in: document, l), TopologyStyle.ruleCount(network.name, in: document, l),
                                 problem?.message.text(l)].compactMap { $0 }.joined(separator: ", "))
            .accessibilityAction { model.reveal(element) }
            .accessibilityAction(named: l("Zugriff anzeigen", "Show access")) { model.reveal(element); model.view = .access }
            .accessibilityIdentifier("topology.node." + element.id)
            Spacer(minLength: 0)
        }
        .frame(width: lane.frame.width, height: lane.frame.height)
        .background(palette.surface)
        .overlay(alignment: .leading) { color.frame(width: 4) }
        .clipShape(RoundedRectangle(cornerRadius: 12))
        .overlay {
            RoundedRectangle(cornerRadius: 12)
                .strokeBorder(targeted || selected ? palette.accent : palette.line,
                              style: StrokeStyle(lineWidth: targeted || selected ? 2 : 1, dash: targeted ? [6, 4] : []))
        }
        .contentShape(Rectangle())
        .onTapGesture { tap(element) }
        .onHover { hover(element, $0) }
        .contextMenu { networkMenu(network.name) }
        .dropDestination(for: String.self) { items, _ in
            guard let vm = items.first.flatMap(Self.draggedVM), document.vm(vm) != nil, model.canEdit else { return false }
            guard document.vm(vm)?.nics.first?.network != network.name else { return false }
            model.drop = .init(vm: vm, network: network.name)
            return true
        } isTargeted: { over in
            if over { dropTarget = network.name } else if dropTarget == network.name { dropTarget = nil }
        }
        .opacity(dimmed(focus?.networks.contains(network.name)))
        .offset(x: lane.frame.minX, y: lane.frame.minY)
    }

    private static let dragPrefix = "vzctl-topology-vm:"
    private static func draggedVM(_ text: String) -> String? { text.hasPrefix(dragPrefix) ? String(text.dropFirst(dragPrefix.count)) : nil }

    private func trunks(_ layout: TopologyMapLayout, _ focus: TopologyFocus?) -> some View {
        Canvas { context, _ in
            for card in layout.cards {
                guard let trunk = card.trunk else { continue }
                let lit = focus.map { $0.vms.contains(card.vm) } ?? true
                var line = Path()
                // Stop at the card, which is translucent while dimmed.
                if trunk.lowerBound < card.frame.minY {
                    line.move(to: CGPoint(x: card.frame.midX, y: trunk.lowerBound))
                    line.addLine(to: CGPoint(x: card.frame.midX, y: card.frame.minY))
                }
                if trunk.upperBound > card.frame.maxY {
                    line.move(to: CGPoint(x: card.frame.midX, y: card.frame.maxY))
                    line.addLine(to: CGPoint(x: card.frame.midX, y: trunk.upperBound))
                }
                context.stroke(line, with: .color(palette.muted.opacity(lit ? 0.8 : 0.2)), style: StrokeStyle(lineWidth: 2.5, lineCap: .round))
            }
        }
        .frame(width: layout.size.width, height: layout.size.height)
        .allowsHitTesting(false)
        .accessibilityHidden(true)
    }

    private func linkView(_ link: TopologyMapLayout.Link, _ focus: TopologyFocus?) -> some View {
        let element = TopologyElement.route(link.route)
        let route = document.route(link.route)
        let selected = model.selection.contains(element)
        let text = route.map { "\($0.from) → \($0.to)" } ?? link.route
        let via = route.map { "via " + $0.via } ?? ""
        return HStack(spacing: 4) {
            Image(systemName: link.isBroken ? "exclamationmark.triangle.fill" : link.pointsDown ? "arrow.down" : "arrow.up")
                .foregroundStyle(link.isBroken ? palette.warning : palette.accent)
            Text(text).fontWeight(.medium)
            Text(via).foregroundStyle(palette.muted)
        }
        .font(.caption)
        .lineLimit(1)
        .padding(.horizontal, 9)
        .frame(height: TopologyMapLayout.linkHeight)
        .background(palette.raised, in: Capsule())
        .overlay { Capsule().strokeBorder(selected ? palette.accent : palette.line, lineWidth: selected ? 2 : 1) }
        .frame(maxWidth: TopologyMapLayout.linkWidth)
        .contentShape(Capsule())
        .onTapGesture { tap(element) }
        .onHover { hover(element, $0) }
        .contextMenu { deleteButton(element) }
        .opacity(dimmed(focus?.routes.contains(link.route)))
        .help(link.route + ": " + text + " " + via)
        .accessibilityElement(children: .ignore)
        .accessibilityAddTraits(selected ? [.isButton, .isSelected] : .isButton)
        .accessibilityLabel("Route \(link.route), \(text), \(via)")
        .accessibilityAction { model.reveal(element) }
        .accessibilityIdentifier("topology.node." + element.id)
        .position(link.center)
    }

    private func cardView(_ card: TopologyMapLayout.Card, _ vm: TopologyDocument.VM, _ focus: TopologyFocus?) -> some View {
        let element = TopologyElement.vm(vm.name)
        let selected = model.selection.contains(element)
        let color = vm.nics.first.map { TopologyStyle.color(of: $0.network, in: document) } ?? .gray
        let problem = model.issues.first { $0.element == element && $0.severity < .info }
        let opacity = dimmed(focus?.vms.contains(vm.name))
        let entered = document.entrances.contains { $0.vm == vm.name }
        let state = state(vm.name)
        // Separate statements: Swift 6.3 gives up on type-checking this as one expression.
        var spoken: [String] = [vm.name]
        spoken += vm.nics.map { "\($0.network) \($0.ip)" }
        spoken += vm.roles
        if let state { spoken.append(state.topologyLabel(l)) }
        if let problem { spoken.append(problem.message.text(l)) }
        return ZStack(alignment: .topLeading) {
            ForEach(card.ports, id: \.network) { port in
                HStack(spacing: 5) {
                    Circle().fill(TopologyStyle.color(of: port.network, in: document)).frame(width: 9, height: 9)
                    Text(port.ip).font(.caption.monospaced())
                }
                .padding(.horizontal, 9).frame(height: 24)
                .background(palette.surface, in: Capsule())
                .overlay { Capsule().strokeBorder(TopologyStyle.color(of: port.network, in: document).opacity(0.7), lineWidth: 1.5) }
                .fixedSize()
                .onTapGesture { tap(element) }
                .help("\(vm.name) · \(port.network) · \(port.ip)")
                .accessibilityHidden(true)
                .opacity(opacity)
                .position(port.point)
            }
            VStack(alignment: .leading, spacing: 4) {
                HStack(spacing: 6) {
                    Image(systemName: TopologyStyle.symbol(vm)).foregroundStyle(color).frame(width: 18)
                    Text(vm.name).font(.headline).lineLimit(1).truncationMode(.middle)
                    Spacer(minLength: 2)
                    if let problem { problemMark(problem) }
                    if let state { TopologyStateDot(vm: state) }
                }
                HStack(spacing: 5) {
                    Circle().fill(color).frame(width: 7, height: 7)
                    Text(vm.nics.first?.ip ?? "–").font(.caption.monospaced())
                }
                HStack(spacing: 4) {
                    if entered {
                        Image(systemName: "arrow.down.forward.circle").font(.caption).foregroundStyle(palette.accent)
                            .help(l("Von außen erreichbar", "Reachable from outside"))
                    }
                    Text(vm.roles.isEmpty ? vm.from : vm.roles.joined(separator: " · "))
                        .font(.caption).foregroundStyle(palette.muted).lineLimit(1)
                }
            }
            .padding(.horizontal, 11)
            .frame(width: card.frame.width, height: card.frame.height, alignment: .leading)
            .background(palette.surface, in: RoundedRectangle(cornerRadius: 10))
            .overlay { RoundedRectangle(cornerRadius: 10).strokeBorder(selected ? palette.accent : palette.line, lineWidth: selected ? 2.5 : 1) }
            .shadow(color: .black.opacity(0.10), radius: 3, y: 1)
            .contentShape(RoundedRectangle(cornerRadius: 10))
            .onTapGesture { tap(element) }
            .simultaneousGesture(TapGesture(count: 2).onEnded { openVM(vm.name) })
            .onHover { hover(element, $0) }
            .contextMenu { vmMenu(vm) }
            .draggable(Self.dragPrefix + vm.name) {
                Label(vm.name, systemImage: TopologyStyle.symbol(vm)).padding(8)
            }
            .help([vm.name, vm.cpus.map { "\($0) vCPU" }, vm.memory, vm.disk].compactMap { $0 }.joined(separator: " · "))
            .accessibilityElement(children: .ignore)
            .accessibilityAddTraits(selected ? [.isButton, .isSelected] : .isButton)
            .accessibilityLabel(spoken.joined(separator: ", "))
            .accessibilityAction { model.reveal(element) }
            .accessibilityAction(named: l("VM öffnen", "Open VM")) { openVM(vm.name) }
            .accessibilityIdentifier("topology.node." + element.id)
            .opacity(opacity)
            .offset(x: card.frame.minX, y: card.frame.minY)
        }
    }

    private func problemMark(_ issue: TopologyIssue) -> some View {
        Image(systemName: issue.severity == .error ? "exclamationmark.octagon.fill" : "exclamationmark.triangle.fill")
            .font(.caption)
            .foregroundStyle(issue.severity == .error ? palette.danger : palette.warning)
            .help(issue.message.text(l))
    }

    private func addMachine(_ lane: TopologyMapLayout.Lane) -> some View {
        Button { model.createVM(in: lane.network) } label: {
            Image(systemName: "plus")
                .font(.body.weight(.medium)).foregroundStyle(palette.muted)
                .frame(width: 32, height: 32)
                .background(palette.canvas, in: Circle())
                .overlay { Circle().strokeBorder(palette.line, style: StrokeStyle(lineWidth: 1, dash: [3, 3])) }
                .contentShape(Circle())
        }
        .buttonStyle(.plain)
        .disabled(!model.canEdit)
        .help(l("VM hier anlegen", "Create VM here"))
        .accessibilityLabel(l("VM in \(lane.network) anlegen", "Create VM in \(lane.network)"))
        .accessibilityIdentifier("topology.add.vm." + lane.network)
        .position(lane.slot)
    }

    private func addNetwork(_ frame: CGRect) -> some View {
        Button { model.createNetwork() } label: {
            Label(l("Netz", "Network"), systemImage: "plus")
                .foregroundStyle(palette.muted)
                .frame(width: frame.width, height: frame.height)
                .overlay { RoundedRectangle(cornerRadius: 12).strokeBorder(palette.line, style: StrokeStyle(lineWidth: 1, dash: [5, 4])) }
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .disabled(!model.canEdit)
        .accessibilityLabel(l("Netz anlegen", "Create network"))
        .accessibilityIdentifier("topology.add.net.lane")
        .offset(x: frame.minX, y: frame.minY)
    }

    // MARK: Interaction

    private func tap(_ element: TopologyElement) {
        model.select(element, extending: NSEvent.modifierFlags.contains(.command) || NSEvent.modifierFlags.contains(.shift))
    }

    private func hover(_ element: TopologyElement, _ inside: Bool) {
        if inside { hovered = element } else if hovered == element { hovered = nil }
    }

    @ViewBuilder private func networkMenu(_ name: String) -> some View {
        Button(l("VM hier anlegen", "Create VM here")) { model.createVM(in: name) }
        Button(l("Router hier anlegen", "Create router here")) { model.createVM(in: name, roles: ["router"]) }
        Button(l("Docker-Host hier anlegen", "Create Docker host here")) { model.createVM(in: name, roles: ["docker", "router"]) }
        Divider()
        Button(l("Zugriff anzeigen", "Show access")) { model.reveal(.network(name)); model.view = .access }
        Button(l("Umbenennen", "Rename")) { model.reveal(.network(name)); model.focusName() }
        Divider()
        deleteButton(.network(name))
    }

    @ViewBuilder private func vmMenu(_ vm: TopologyDocument.VM) -> some View {
        Button(l("VM öffnen", "Open VM")) { openVM(vm.name) }
        TopologyAttachMenu(model: model, document: document, vm: vm)
        Button(l("Umbenennen", "Rename")) { model.reveal(.vm(vm.name)); model.focusName() }
        Divider()
        deleteButton(.vm(vm.name))
    }

    private func deleteButton(_ element: TopologyElement) -> some View {
        Button(l("Löschen …", "Delete…"), role: .destructive) { model.requestDeletion([element]) }.disabled(!model.canEdit)
    }
}

/// Connects a machine to another network, or moves it there.
struct TopologyAttachMenu: View {
    let model: TopologyEditorModel
    let document: TopologyDocument
    let vm: TopologyDocument.VM
    @Environment(\.language) private var l

    var body: some View {
        let free = document.networks.filter { vm.ip(on: $0.name) == nil }
        Menu(l("Netz anschließen", "Attach network")) {
            ForEach(free) { network in Button(network.name) { model.change { try $0.attach(vm.name, to: network.name) } } }
        }
        .disabled(free.isEmpty || !model.canEdit)
        if let home = vm.nics.first?.network, vm.nics.count == 1 {
            Menu(l("Verschieben nach", "Move to")) {
                ForEach(free) { network in Button(network.name) { model.change { try $0.reassign(vm.name, from: home, to: network.name) } } }
            }
            .disabled(free.isEmpty || !model.canEdit)
        }
    }
}
