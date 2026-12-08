import CoreGraphics
import SupervisorKit

/// Deterministic arrangement of the map: one lane per network in file order,
/// machines in columns, so the same project always looks the same.
struct TopologyMapLayout: Equatable {
    struct Lane: Equatable {
        let network: String
        let frame: CGRect
        /// Where a new machine would go.
        let slot: CGPoint
    }

    struct Card: Equatable {
        let vm: String
        let frame: CGRect
        /// Vertical connection of a machine with several networks.
        let trunk: ClosedRange<CGFloat>?
        /// Attachment points on the other lanes.
        let ports: [Port]
    }

    struct Port: Equatable {
        let network, ip: String
        let point: CGPoint
    }

    struct Link: Equatable {
        let route: String
        let center: CGPoint
        let pointsDown: Bool
        let isBroken: Bool
    }

    static let rail: CGFloat = 34
    static let header: CGFloat = 152
    static let card = CGSize(width: 152, height: 84)
    static let laneHeight: CGFloat = 112
    static let column: CGFloat = 170
    /// Room for "+" behind the last machine.
    static let slotWidth: CGFloat = 50
    static let linkHeight: CGFloat = 26
    static let linkWidth: CGFloat = 206
    private static let minimumGap: CGFloat = 18

    let top: CGRect
    private(set) var lanes: [Lane] = []
    private(set) var cards: [Card] = []
    private(set) var links: [Link] = []
    /// Machines that are in no known network.
    private(set) var loose: [Card] = []
    let addNetwork: CGRect
    let size: CGSize

    func frame(of element: TopologyElement) -> CGRect? {
        switch element {
        case .internet: top
        case .network(let name): lanes.first { $0.network == name }?.frame
        case .vm(let name): (cards + loose).first { $0.vm == name }?.frame
        case .route(let name): links.first { $0.route == name }.map {
            CGRect(x: $0.center.x - Self.linkWidth / 2, y: $0.center.y - Self.linkHeight / 2,
                   width: Self.linkWidth, height: Self.linkHeight)
        }
        case .policy: nil
        }
    }

    /// Smallest scroll that shows the target. A target larger than the view starts at its top left corner.
    static func scroll(to target: CGRect, visible: CGRect) -> CGPoint? {
        func offset(_ start: CGFloat, _ length: CGFloat, _ position: CGFloat, _ extent: CGFloat) -> CGFloat {
            if length > extent || start < position { return max(start, 0) }
            return max(position, start + length - extent)
        }
        let point = CGPoint(x: offset(target.minX, target.width, visible.minX, visible.width),
                            y: offset(target.minY, target.height, visible.minY, visible.height))
        return point == visible.origin ? nil : point
    }

    init(_ document: TopologyDocument, minimumWidth: CGFloat = 0) {
        let order = Dictionary(document.networks.enumerated().map { ($1.name, $0) }, uniquingKeysWith: { first, _ in first })
        // Connecting machines first; then each lane fills from the left.
        struct Place { let vm: TopologyDocument.VM; let lanes: ClosedRange<Int>; let home: Int; var column = 0 }
        var places: [Place] = document.vms.compactMap { vm in
            let indices = vm.nics.compactMap { order[$0.network] }
            guard let home = indices.first, let low = indices.min(), let high = indices.max() else { return nil }
            return Place(vm: vm, lanes: low...high, home: home)
        }
        var used: [Int: Set<Int>] = [:]
        for index in places.indices.sorted(by: { (places[$0].lanes.count > 1 ? 0 : 1, $0) < (places[$1].lanes.count > 1 ? 0 : 1, $1) }) {
            let column = (0...).first { column in places[index].lanes.allSatisfy { used[$0]?.contains(column) != true } }!
            places[index].column = column
            for lane in places[index].lanes { used[lane, default: []].insert(column) }
        }
        let columns = max((used.values.compactMap { $0.max() }.max() ?? -1) + 1, 1)
        let left = Self.rail + Self.header
        func slot(_ lane: Int) -> Int { (0...).first { used[lane]?.contains($0) != true }! }
        let width = max(left + CGFloat(columns) * Self.column + Self.slotWidth, minimumWidth)

        // Routes share the gap next to their first lane.
        struct Pending { let route: TopologyDocument.Route; let gap: Int; let column: CGFloat; let down, broken: Bool }
        var perGap: [Int: [Pending]] = [:]
        for route in document.routes {
            let from = order[route.from], to = order[route.to]
            let via = places.first { $0.vm.name == route.via }
            let attached = document.vm(route.via).map { $0.isRouter && $0.ip(on: route.from) != nil && $0.ip(on: route.to) != nil } ?? false
            guard let start = from ?? to else { continue }
            let end = to ?? start
            let gap = end > start ? start : max(start - 1, 0)
            let x = via.map { left + CGFloat($0.column) * Self.column + Self.column / 2 } ?? left + Self.column / 2
            perGap[gap, default: []].append(.init(route: route, gap: gap, column: x, down: end >= start, broken: !attached || from == nil || to == nil))
        }

        top = CGRect(x: 0, y: 0, width: width, height: 66)
        var y = top.maxY + 26
        var centers: [CGFloat] = []
        for (index, network) in document.networks.enumerated() {
            let frame = CGRect(x: Self.rail, y: y, width: width - Self.rail, height: Self.laneHeight)
            let free = slot(index)
            let slotX = left + CGFloat(free) * Self.column + (free < columns ? Self.column / 2 : Self.slotWidth / 2)
            lanes.append(Lane(network: network.name, frame: frame, slot: CGPoint(x: slotX, y: frame.midY)))
            centers.append(frame.midY)
            // Labels share a row unless they would touch.
            var rows: [[CGFloat]] = []
            for pending in perGap[index] ?? [] {
                let row = rows.firstIndex { $0.allSatisfy { abs($0 - pending.column) > Self.linkWidth } } ?? rows.count
                if row == rows.count { rows.append([]) }
                rows[row].append(pending.column)
                links.append(Link(route: pending.route.name,
                                  center: CGPoint(x: pending.column, y: frame.maxY + 9 + Self.linkHeight / 2 + CGFloat(row) * (Self.linkHeight + 4)),
                                  pointsDown: pending.down, isBroken: pending.broken))
            }
            let tallest = rows.count
            y = frame.maxY + (tallest == 0 ? Self.minimumGap : 18 + CGFloat(tallest) * (Self.linkHeight + 4) - 4)
        }
        for place in places {
            let x = left + CGFloat(place.column) * Self.column + Self.column / 2
            let frame = CGRect(x: x - Self.card.width / 2, y: centers[place.home] - Self.card.height / 2, width: Self.card.width, height: Self.card.height)
            let ports = place.vm.nics.compactMap { nic -> Port? in
                guard let lane = order[nic.network], lane != place.home else { return nil }
                return Port(network: nic.network, ip: nic.ip, point: CGPoint(x: x, y: centers[lane]))
            }
            let points = ports.map(\.point.y) + [centers[place.home]]
            cards.append(Card(vm: place.vm.name, frame: frame, trunk: ports.isEmpty ? nil : points.min()!...points.max()!, ports: ports))
        }
        let placed = Set(places.map(\.vm.name))
        for (index, vm) in document.vms.filter({ !placed.contains($0.name) }).enumerated() {
            loose.append(Card(vm: vm.name, frame: CGRect(x: left + CGFloat(index) * Self.column + (Self.column - Self.card.width) / 2, y: y, width: Self.card.width,
                                                         height: Self.card.height), trunk: nil, ports: []))
        }
        if !loose.isEmpty { y += Self.card.height + Self.minimumGap }
        addNetwork = CGRect(x: Self.rail, y: y, width: width - Self.rail, height: 46)
        let looseWidth = loose.last.map { $0.frame.maxX + 8 } ?? 0
        size = CGSize(width: max(width, looseWidth), height: addNetwork.maxY)
    }

    func card(_ vm: String) -> Card? { cards.first { $0.vm == vm } ?? loose.first { $0.vm == vm } }
    func lane(_ network: String) -> Lane? { lanes.first { $0.network == network } }
}

/// What belongs to an element; everything else is dimmed while it is highlighted.
struct TopologyFocus {
    private(set) var networks: Set<String> = []
    private(set) var vms: Set<String> = []
    private(set) var routes: Set<String> = []
    private(set) var internet = false

    init?(_ elements: Set<TopologyElement>, in document: TopologyDocument) {
        guard !elements.isEmpty else { return nil }
        for element in elements {
            switch element {
            case .internet:
                internet = true
                networks.formUnion(document.networks.filter(\.natEgress).map(\.name))
                vms.formUnion(document.entrances.compactMap(\.vm))
                for network in document.networks where document.access(from: network.name, to: "internet").state == .allowed { networks.insert(network.name) }
            case .network(let name):
                networks.insert(name)
                vms.formUnion(document.vms(on: name).map(\.name))
                for route in document.routes where route.from == name || route.to == name {
                    routes.insert(route.name)
                    networks.formUnion([route.from, route.to])
                }
                for rule in document.policies(of: name).flatMap(\.allow) where rule.to != "internet" { networks.insert(rule.to) }
                internet = internet || document.network(name)?.natEgress == true
            case .vm(let name):
                vms.insert(name)
                let vm = document.vm(name)
                networks.formUnion(vm?.nics.map(\.network) ?? [])
                vms.formUnion(vm?.dependsOn ?? [])
                routes.formUnion(document.routes.filter { $0.via == name }.map(\.name))
                internet = internet || document.entrances.contains { $0.vm == name }
            case .route(let name):
                guard let route = document.route(name) else { continue }
                routes.insert(name)
                networks.formUnion([route.from, route.to])
                vms.insert(route.via)
            case .policy(let name):
                guard let policy = document.policy(name) else { continue }
                networks.insert(policy.network)
                networks.formUnion(policy.allow.map(\.to))
                vms.formUnion(document.routers(for: policy).map(\.name))
                internet = internet || policy.allow.contains { $0.to == "internet" }
            }
        }
    }
}
