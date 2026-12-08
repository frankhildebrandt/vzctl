import Foundation

/// Declarative `spec.routes` entry: members of `from` reach `to` via router `via`.
public struct MemberRouteSpec: Equatable, Sendable {
    public let name: String
    public let from: String
    public let to: String
    public let via: String

    public init(name: String, from: String, to: String, via: String) {
        self.name = name
        self.from = from
        self.to = to
        self.via = via
    }

    /// Parses one `routes[]` item of a `route.apply` / `route.plan` request.
    public init(json: JSONValue) throws {
        guard case let .object(route) = json,
              case let .string(name)? = route["name"],
              case let .string(from)? = route["from"],
              case let .string(to)? = route["to"],
              case let .string(via)? = route["via"]
        else {
            throw RouteApplyError.invalid("invalid route: name, from, to and via are required")
        }
        self.init(name: name, from: from, to: to, via: via)
    }
}

public enum MemberRoutes {
    /// Desired static routes per member VM of `project`.
    ///
    /// Every VM in `memberVMs` attached to a project network gets an entry,
    /// possibly empty, so its guest can drop routes removed from the config.
    /// A route targets every member of `from` except the router itself and
    /// VMs already attached to `to`; the next hop is the router's `from` IP.
    public static func plan(
        project: String,
        specs: [MemberRouteSpec],
        networks: [NetworkRecord],
        attachments: [NetworkAttachmentRecord],
        memberVMs: Set<String>
    ) throws -> [String: [StaticRoute]] {
        let projectNetworks = networks.filter { $0.project == project }
        let projectNetworkIDs = Set(projectNetworks.map(\.id))
        var plan: [String: [StaticRoute]] = [:]
        for attachment in attachments
            where projectNetworkIDs.contains(attachment.networkID) && memberVMs.contains(attachment.vmID)
        {
            plan[attachment.vmID] = []
        }
        for spec in specs {
            let from = try network(named: spec.from, route: spec.name, in: projectNetworks)
            let to = try network(named: spec.to, route: spec.name, in: projectNetworks)
            let onFrom = attachments.filter { $0.networkID == from.id }
            guard let router = onFrom.first(where: {
                ForwardPolicy.matchesVia(vmID: $0.vmID, via: spec.via)
            }) else {
                throw RouteApplyError.invalid(
                    "route \(spec.name): via \(spec.via) is not attached to network \(spec.from)"
                )
            }
            let onTo = Set(attachments.filter { $0.networkID == to.id }.map(\.vmID))
            let route = StaticRoute(destination: to.cidr, via: router.ip)
            for member in onFrom where member.vmID != router.vmID
                && !onTo.contains(member.vmID) && plan[member.vmID]?.contains(route) == false
            {
                plan[member.vmID]?.append(route)
            }
        }
        return plan
    }

    /// Guest `member-routes` stdin: one "<destination> <via>" line per route.
    public static func guestInput(_ routes: [StaticRoute]) -> String {
        routes.map { "\($0.destination) \($0.via)\n" }.joined()
    }

    private static func network(
        named name: String, route: String, in networks: [NetworkRecord]
    ) throws -> NetworkRecord {
        let matches = networks.filter { $0.name == name }
        guard matches.count == 1, let network = matches.first else {
            throw RouteApplyError.invalid(
                matches.isEmpty
                    ? "route \(route): network \(name) not found"
                    : "route \(route): network \(name) is ambiguous"
            )
        }
        return network
    }
}
